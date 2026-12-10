import AVFoundation
import Foundation
import os

// MARK: - Tap collector (audio thread to main actor)

/// Collects level statistics from the input tap on the real-time audio thread and hands them to the
/// main actor when it polls. Also holds the short loopback recording. Thread-safe through an
/// unfair lock; the audio thread only holds it for a few hundred nanoseconds per buffer.
final class TapCollector: Sendable {
    struct Recording: Sendable {
        var samples: [Float]
        var capacity: Int
        var sampleRate: Double
        var isFull: Bool { samples.count >= capacity }
    }

    struct Drained: Sendable {
        var stats: [LevelMath.Stats]
        var totalBuffers: Int
        var lastBufferUptime: TimeInterval?
    }

    private struct State: Sendable {
        var pending: [LevelMath.Stats] = []
        var totalBuffers = 0
        var lastBufferUptime: TimeInterval?
        var recording: Recording?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Called on the audio thread for every tap buffer.
    func ingest(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        let now = ProcessInfo.processInfo.systemUptime
        guard let channels = buffer.floatChannelData, frames > 0 else {
            state.withLock {
                $0.totalBuffers += 1
                $0.lastBufferUptime = now
            }
            return
        }
        var perChannel: [LevelMath.Stats] = []
        let channelCount = Int(buffer.format.channelCount)
        perChannel.reserveCapacity(channelCount)
        for channel in 0..<channelCount {
            perChannel.append(LevelMath.stats(UnsafeBufferPointer(start: channels[channel], count: frames)))
        }
        // Loudest channel wins for metering, so a mono microphone on a stereo bus still shows.
        let loudest = perChannel.max { $0.rms < $1.rms } ?? .empty
        let combined = LevelMath.Stats(rms: loudest.rms, peak: perChannel.map(\.peak).max() ?? 0,
                                       frameCount: frames, allZero: perChannel.allSatisfy(\.allZero),
                                       clipped: perChannel.contains(where: \.clipped))
        let firstChannel = UnsafeBufferPointer(start: channels[0], count: frames)
        // withLockUnchecked: the closure reads a raw buffer pointer, which is not Sendable. That is
        // safe here because the closure runs synchronously, inside this call, before the buffer is
        // handed back to the engine.
        state.withLockUnchecked { state in
            state.totalBuffers += 1
            state.lastBufferUptime = now
            if state.pending.count < 256 { state.pending.append(combined) }
            // Mutate in place through optional chaining; copying the recording out first would copy
            // the whole sample array on every buffer.
            if let room = state.recording.map({ $0.capacity - $0.samples.count }), room > 0 {
                state.recording?.samples.append(contentsOf: firstChannel.prefix(room))
            }
        }
    }

    func drain() -> Drained {
        state.withLock { state in
            let result = Drained(stats: state.pending, totalBuffers: state.totalBuffers,
                                 lastBufferUptime: state.lastBufferUptime)
            state.pending.removeAll(keepingCapacity: true)
            return result
        }
    }

    func resetCounters() {
        state.withLock {
            $0.pending.removeAll()
            $0.lastBufferUptime = nil
        }
    }

    func startRecording(seconds: Double, sampleRate: Double) {
        let capacity = max(1, Int(seconds * sampleRate))
        var samples: [Float] = []
        samples.reserveCapacity(capacity)
        let recording = Recording(samples: samples, capacity: capacity, sampleRate: sampleRate)
        state.withLock { $0.recording = recording }
    }

    /// Fraction recorded so far, or `nil` when no recording is in progress.
    func recordingProgress() -> Double? {
        state.withLock { state in
            state.recording.map { Double($0.samples.count) / Double($0.capacity) }
        }
    }

    /// Removes and returns the recording.
    func takeRecording() -> Recording? {
        state.withLock { state in
            let recording = state.recording
            state.recording = nil
            return recording
        }
    }
}

// MARK: - Speaker test tone

/// The speaker test: left, then right, then both, each a short tone with soft edges.
enum ToneSequence {
    enum Side: String, Sendable { case left, right, both }

    struct Segment: Sendable, Equatable {
        var side: Side
        var frequency: Double
        var start: Double
        var duration: Double
    }

    static let toneDuration = 0.7
    static let gap = 0.25
    static let amplitude: Float = 0.3
    static let fade = 0.015

    static let segments: [Segment] = {
        var start = 0.0
        var result: [Segment] = []
        for (side, frequency) in [(Side.left, 660.0), (.right, 880.0), (.both, 550.0)] {
            result.append(Segment(side: side, frequency: frequency, start: start, duration: toneDuration))
            start += toneDuration + gap
        }
        return result
    }()

    static var totalDuration: Double {
        guard let last = segments.last else { return 0 }
        return last.start + last.duration
    }

    static func segment(at elapsed: Double) -> Segment? {
        segments.first { elapsed >= $0.start && elapsed < $0.start + $0.duration }
    }

    /// The samples for both channels. Pure, so it can be tested.
    static func samples(sampleRate: Double) -> (left: [Float], right: [Float]) {
        let frameCount = Int(totalDuration * sampleRate)
        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)
        let fadeFrames = max(1, Int(fade * sampleRate))
        for segment in segments {
            let first = Int(segment.start * sampleRate)
            let count = Int(segment.duration * sampleRate)
            for index in 0..<count where first + index < frameCount {
                let envelope = Float(min(1, Double(min(index, count - 1 - index)) / Double(fadeFrames)))
                let value = amplitude * envelope
                    * Float(sin(2 * Double.pi * segment.frequency * Double(index) / sampleRate))
                if segment.side != .right { left[first + index] = value }
                if segment.side != .left { right[first + index] = value }
            }
        }
        return (left, right)
    }
}

// MARK: - The engine host

/// Owns the AVAudioEngine: input tap for metering and loopback recording, and a player node for the
/// speaker test and loopback playback. Rebuilt from scratch after a media-services reset.
@MainActor
final class AudioPipeline {
    private(set) var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    let collector = TapCollector()
    private(set) var tapInstalled = false
    private(set) var rebuildCount = 0
    private(set) var voiceProcessingEnabled = false
    private var configurationObserver: NSObjectProtocol?

    /// Called on the main actor when the engine reports a configuration change (it has stopped).
    var onConfigurationChange: (() -> Void)?

    init() {
        attachPlayer()
        observeConfigurationChanges()
    }

    var isRunning: Bool { engine.isRunning }

    /// The microphone hardware format as the engine sees it. Sample rate 0 means no input.
    var inputHardwareFormat: AVAudioFormat { engine.inputNode.inputFormat(forBus: 0) }

    func start() throws {
        if !tapInstalled { installTap() }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    func stop() {
        player.stop()
        engine.stop()
    }

    /// Re-installs the tap with whatever format the hardware has now and restarts.
    func restartAfterConfigurationChange() throws {
        removeTap()
        collector.resetCounters()
        try start()
    }

    /// Throws away the engine and builds a new one, as Apple's QA1749 asks after a media-services
    /// reset, and as the Rebuild button does.
    func rebuild() throws {
        stop()
        removeTap()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        attachPlayer()
        observeConfigurationChanges()
        rebuildCount += 1
        collector.resetCounters()
        if voiceProcessingEnabled {
            try engine.inputNode.setVoiceProcessingEnabled(true)
        }
    }

    /// Turns on Apple's voice processing (echo cancellation, gain control) on the input, the way a
    /// call does. The engine has to be stopped to change it.
    func setVoiceProcessing(_ enabled: Bool) throws {
        let wasRunning = engine.isRunning
        stop()
        removeTap()
        try engine.inputNode.setVoiceProcessingEnabled(enabled)
        voiceProcessingEnabled = enabled
        if wasRunning { try start() }
    }

    func health(sessionSampleRate: Double, buffersPerSecond: Double, lastBufferAge: Double?) -> PipelineHealth {
        let input = engine.inputNode.outputFormat(forBus: 0)
        let output = engine.outputNode.outputFormat(forBus: 0)
        return PipelineHealth(engineRunning: engine.isRunning, tapInstalled: tapInstalled,
                              buffersPerSecond: buffersPerSecond, lastBufferAge: lastBufferAge,
                              hardwareSampleRate: sessionSampleRate,
                              engineInputSampleRate: input.sampleRate,
                              engineOutputSampleRate: output.sampleRate,
                              engineInputChannels: Int(input.channelCount),
                              voiceProcessingEnabled: voiceProcessingEnabled,
                              rebuildCount: rebuildCount)
    }

    // MARK: Speaker test and loopback

    /// Plays the left, right, both sequence through the current output.
    func playToneSequence() throws {
        let hardwareRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let rate = hardwareRate > 0 ? hardwareRate : 48_000
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw PipelineError.formatUnavailable
        }
        let (left, right) = ToneSequence.samples(sampleRate: rate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left.count)),
              let channels = buffer.floatChannelData else {
            throw PipelineError.formatUnavailable
        }
        buffer.frameLength = AVAudioFrameCount(left.count)
        left.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: left.count) }
        right.withUnsafeBufferPointer { channels[1].update(from: $0.baseAddress!, count: right.count) }
        try play(buffer)
    }

    /// Plays mono samples (the loopback recording) through the current output.
    func playMono(_ samples: [Float], sampleRate: Double) throws {
        guard !samples.isEmpty,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channels = buffer.floatChannelData else {
            throw PipelineError.formatUnavailable
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: samples.count) }
        try play(buffer)
    }

    func stopPlayback() {
        player.stop()
    }

    enum PipelineError: LocalizedError {
        case formatUnavailable
        case noInput

        var errorDescription: String? {
            switch self {
            case .formatUnavailable: return "the audio format could not be created"
            case .noInput: return "there is no microphone input"
            }
        }
    }

    // MARK: Private

    private func play(_ buffer: AVAudioPCMBuffer) throws {
        player.stop()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: buffer.format)
        try start()
        player.scheduleBuffer(buffer, at: nil, options: [.interrupts], completionHandler: nil)
        player.play()
    }

    private func attachPlayer() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: nil)
    }

    private func installTap() {
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let busFormat = input.outputFormat(forBus: 0)
        // With no microphone (or no permission on some systems) the format is empty; installing a
        // tap with it would raise an exception, so the lab reports "no input" instead.
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              busFormat.sampleRate > 0, busFormat.channelCount > 0 else {
            tapInstalled = false
            return
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: busFormat,
                         block: Self.makeTapBlock(collector: collector))
        tapInstalled = true
    }

    private func removeTap() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    /// Built outside the main actor so the block is not main-actor isolated: it runs on the
    /// real-time audio thread.
    private nonisolated static func makeTapBlock(collector: TapCollector) -> AVAudioNodeTapBlock {
        { buffer, _ in collector.ingest(buffer) }
    }

    private func observeConfigurationChanges() {
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // The engine has stopped itself; the old tap format may no longer match.
                self.removeTap()
                self.onConfigurationChange?()
            }
        }
    }
}
