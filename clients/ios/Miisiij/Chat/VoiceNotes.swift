import AVFoundation
import Foundation
import Observation

/// Records a voice message: AAC in an .m4a file, 44.1 kHz mono, with a loudness value every
/// 50 ms for the waveform. The audio session is set up through AudioRouteManager.
@MainActor
@Observable
final class VoiceRecorder {
    enum State: Equatable {
        case idle
        case preparing
        case recording
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var elapsed: TimeInterval = 0
    /// The last few loudness values, for the live meter beside the timer.
    private(set) var recentLevels: [UInt8] = []

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var levels: [UInt8] = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private weak var audio: AudioRouteManager?
    /// Set when the finger lifts before recording has started, so the start can be abandoned.
    @ObservationIgnored private var cancelledEarly = false

    /// The shortest message worth sending.
    static let minimumDuration: TimeInterval = 0.6

    func start(audio: AudioRouteManager) async {
        guard state == .idle || state.isFailed else { return }
        self.audio = audio
        cancelledEarly = false
        state = .preparing
        elapsed = 0
        levels = []
        recentLevels = []

        switch AVAudioApplication.shared.recordPermission {
        case .denied:
            state = .failed("Miisiij is not allowed to use the microphone. Turn it on in Settings, then try again.")
            return
        case .undetermined:
            let granted = await AVAudioApplication.requestRecordPermission()
            // The person had to answer a prompt, so their finger is no longer on the button.
            state = granted ? .idle : .failed("Miisiij is not allowed to use the microphone, so it cannot record.")
            return
        default:
            break
        }

        if let failure = await audio.prepareForVoiceNote(recording: true) {
            audio.endVoiceNote()
            state = .failed(failure)
            return
        }
        guard !cancelledEarly else {
            audio.endVoiceNote()
            state = .idle
            return
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            AVEncoderBitRateKey: 48_000,
        ]
        do {
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            guard recorder.record() else {
                audio.endVoiceNote()
                state = .failed("The microphone did not start. Another app or a call may be using it.")
                return
            }
            self.recorder = recorder
            fileURL = url
            state = .recording
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sampleLevel() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } catch {
            audio.endVoiceNote()
            state = .failed("The recording could not start: \(error.localizedDescription)")
        }
    }

    private func sampleLevel() {
        guard let recorder, recorder.isRecording else { return }
        recorder.updateMeters()
        let byte = MediaMath.waveformByte(dB: recorder.averagePower(forChannel: 0))
        levels.append(byte)
        recentLevels.append(byte)
        if recentLevels.count > 24 { recentLevels.removeFirst(recentLevels.count - 24) }
        elapsed = recorder.currentTime
    }

    /// Stops and returns the finished message, or nil when it was too short or failed.
    func finish() -> PreparedAttachment? {
        guard state == .recording, let recorder, let url = fileURL else {
            cancel()
            return nil
        }
        let duration = recorder.currentTime
        recorder.stop()
        tearDown()
        defer { try? FileManager.default.removeItem(at: url) }
        guard duration >= Self.minimumDuration, let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return PreparedAttachment(data: data, mime: "audio/mp4", name: "Voice message.m4a",
                                  durationMS: Int((duration * 1000).rounded()), voice: true,
                                  waveform: MediaMath.downsample(levels))
    }

    /// Throws the recording away.
    func cancel() {
        cancelledEarly = true
        recorder?.stop()
        recorder?.deleteRecording()
        if let url = fileURL { try? FileManager.default.removeItem(at: url) }
        tearDown()
    }

    func clearFailure() {
        if state.isFailed { state = .idle }
    }

    private func tearDown() {
        timer?.invalidate()
        timer = nil
        recorder = nil
        fileURL = nil
        if state == .recording || state == .preparing { state = .idle }
        audio?.endVoiceNote()
    }
}

extension VoiceRecorder.State {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Plays one voice message at a time, with scrubbing. Shared by every voice bubble in a chat.
@MainActor
@Observable
final class VoicePlayer {
    private(set) var playingID: String?
    private(set) var loadingID: String?
    private(set) var progress: Double = 0
    private(set) var isPlaying = false
    var error: String?

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private weak var audio: AudioRouteManager?
    @ObservationIgnored private var delegate: Delegate?

    func isCurrent(_ id: String) -> Bool { playingID == id }

    /// Plays `id` from the given position (0...1), loading its bytes first.
    func play(id: String, from position: Double? = nil, audio: AudioRouteManager,
              load: @escaping () async throws -> Data) async {
        if playingID == id, let player {
            if let position { player.currentTime = position * player.duration }
            await resume()
            return
        }
        stop()
        self.audio = audio
        loadingID = id
        defer { if loadingID == id { loadingID = nil } }
        do {
            let data = try await load()
            guard loadingID == id else { return }
            if let failure = await audio.prepareForVoiceNote(recording: false) {
                audio.endVoiceNote()
                error = failure
                return
            }
            let player = try AVAudioPlayer(data: data)
            let delegate = Delegate { [weak self] in
                Task { @MainActor in self?.finished() }
            }
            player.delegate = delegate
            self.delegate = delegate
            player.prepareToPlay()
            if let position { player.currentTime = position * player.duration }
            self.player = player
            playingID = id
            progress = position ?? 0
            player.play()
            isPlaying = true
            startTimer()
        } catch {
            audio.endVoiceNote()
            self.error = "The voice message could not be played: \(error.localizedDescription)"
        }
    }

    private func resume() async {
        guard let player, let audio else { return }
        if !isPlaying {
            if let failure = await audio.prepareForVoiceNote(recording: false) {
                error = failure
                return
            }
            player.play()
            isPlaying = true
            startTimer()
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        timer?.invalidate()
        timer = nil
        audio?.endVoiceNote()
    }

    /// Moves the play position of the current message without starting it.
    func seek(id: String, to position: Double) {
        guard playingID == id, let player else { return }
        player.currentTime = min(max(0, position), 1) * player.duration
        progress = min(max(0, position), 1)
    }

    func stop() {
        player?.stop()
        player = nil
        delegate = nil
        timer?.invalidate()
        timer = nil
        if playingID != nil { audio?.endVoiceNote() }
        playingID = nil
        isPlaying = false
        progress = 0
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let player = self.player, player.duration > 0 else { return }
                self.progress = player.currentTime / player.duration
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func finished() {
        stop()
    }

    private final class Delegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
        let onFinish: @Sendable () -> Void
        init(onFinish: @escaping @Sendable () -> Void) { self.onFinish = onFinish }
        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { onFinish() }
        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { onFinish() }
    }
}
