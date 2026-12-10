import AVFoundation
import Foundation
import Observation
import UIKit

/// The published state of the audio path: one value the UI (and later the call screen) reads.
struct AudioRouteSnapshot: Sendable, Equatable {
    var session: AudioSessionState
    var pipeline: PipelineHealth
    var activeProfile: ProfileID
    var automaticDecision: AutomaticDecision?
    /// The request actually applied (for Automatic, the concrete profile's request).
    var appliedRequest: SessionRequest
    var verification: VerificationResult?
    var signal: SignalState
    var summary: HealthSummary
    var explanations: [RouteExplanation]
    var probedBluetooth: [PortRef]?
    var isRunning: Bool
    /// True while a setup is being applied and iOS has not yet handed over the audio hardware.
    var isSettingUp: Bool = false
    var isRecovering: Bool
    var lastError: String?

    static let initial = AudioRouteSnapshot(
        session: .empty(), pipeline: .idle, activeProfile: .automatic, automaticDecision: nil,
        appliedRequest: AudioProfile.surveyRequest, verification: nil, signal: .waitingForFirstBuffer,
        summary: HealthSummary(headline: "The audio lab is not running.", health: .poor),
        explanations: [], probedBluetooth: nil, isRunning: false, isRecovering: false, lastError: nil)
}

/// The live microphone level, updated about 15 times a second.
struct MeterReading: Sendable, Equatable {
    var rmsDB: Float = LevelMath.floorDB
    var peakDB: Float = LevelMath.floorDB
    /// Peak held for a moment and then falling, so short sounds stay visible.
    var peakHoldDB: Float = LevelMath.floorDB
    var clippedRecently = false
}

enum SpeakerTestState: Sendable, Equatable {
    case idle
    case playing(side: ToneSequence.Side)
    case pausedBetweenTones
    case finished(monoOutput: Bool)
    case failed(String)
}

enum MicrophoneTestState: Sendable, Equatable {
    case idle
    case recording(progress: Double)
    case playing
    case finished(String)
    case failed(String)
}

/// The reusable audio-session layer. Applies a call-audio profile, reads back what iOS actually did,
/// watches every route change, interruption and media-services event, recovers on its own, runs the
/// meter and the speaker and microphone tests, and builds the diagnostics export.
///
/// Main-actor isolated. No SwiftUI: the UI observes it through the Observation framework.
@MainActor
@Observable
final class AudioRouteManager {

    // MARK: Published state

    private(set) var snapshot = AudioRouteSnapshot.initial
    private(set) var meter = MeterReading()
    private(set) var events: [AudioEvent] = []
    private(set) var speakerTest = SpeakerTestState.idle
    private(set) var microphoneTest = MicrophoneTestState.idle
    /// While a call owns the audio session: what the call asked for and what iOS granted.
    private(set) var call = CallAudioState()

    // MARK: Private state

    @ObservationIgnored private let session = AVAudioSession.sharedInstance()
    @ObservationIgnored private let pipeline = AudioPipeline()
    @ObservationIgnored private let worker = AudioSessionWorker()
    /// Serialises profile applications: each one waits for the previous to finish.
    @ObservationIgnored private var applyTask: Task<Void, Never>?
    /// Set while a setup is being applied, with the time it started (system uptime).
    @ObservationIgnored private var applyingSince: TimeInterval?
    @ObservationIgnored private var slowActivationLogged = false
    /// Changes on every start and stop, so work that finishes late can tell it is stale.
    @ObservationIgnored private var runGeneration = 0
    @ObservationIgnored private var log: AudioEventLog
    @ObservationIgnored private var watchdog = SignalWatchdog()
    @ObservationIgnored private var sessionActive = false
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var isRecovering = false
    @ObservationIgnored private var activeProfile = ProfileID.automatic
    @ObservationIgnored private var automaticDecision: AutomaticDecision?
    @ObservationIgnored private var appliedRequest = AudioProfile.surveyRequest
    @ObservationIgnored private var appliedRule = AudioProfile.profile(.automatic).rule
    @ObservationIgnored private var requirementProblem: VerificationResult?
    @ObservationIgnored private var probedBluetooth: [PortRef]?
    @ObservationIgnored private var lastError: String?
    @ObservationIgnored private var signal = SignalState.waitingForFirstBuffer
    @ObservationIgnored private var bufferTimes: [(time: TimeInterval, total: Int)] = []
    @ObservationIgnored private var lastBufferUptime: TimeInterval?
    @ObservationIgnored private var lastClipUptime: TimeInterval?
    @ObservationIgnored private var peakHold: (db: Float, at: TimeInterval) = (LevelMath.floorDB, 0)
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var reapplyTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var speakerTestStartedAt: TimeInterval?
    @ObservationIgnored private var microphoneTestPlaybackEndsAt: TimeInterval?
    @ObservationIgnored private var microphoneTestSummary = ""

    init() {
        let loaded = AudioEventStore.load()
        log = loaded.log
        events = log.events
        if let error = loaded.error { record(.init(kind: .error, title: error)) }
        pipeline.onConfigurationChange = { [weak self] in self?.handleEngineConfigurationChange() }
        observeSystem()
    }

    // MARK: Lifecycle

    /// Starts the session, the engine and the meter. Asks for microphone permission the first time.
    func start() async {
        guard !isRunning else { return }
        guard call.phase == .off else {
            lastError = "The Audio Lab is paused while a call is using the audio."
            refresh()
            return
        }
        isRunning = true
        runGeneration += 1
        watchdog.reset()
        if AudioSessionReader.recordPermission() == .undetermined {
            let granted = await AVAudioApplication.requestRecordPermission()
            record(.init(kind: .permission,
                         title: granted ? "You allowed Miisiij to use the microphone."
                                        : "You did not allow Miisiij to use the microphone."))
        }
        guard isRunning else { return } // stopped while the permission prompt was up
        applyActiveProfile(reason: "The audio lab started.")
        startTimer()
        refresh()
    }

    /// Stops the engine and hands the audio hardware back to other apps.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        runGeneration += 1
        applyingSince = nil
        timer?.invalidate()
        timer = nil
        reapplyTask?.cancel()
        _ = pipeline.collector.takeRecording()
        pipeline.stop()
        speakerTestStartedAt = nil
        microphoneTestPlaybackEndsAt = nil
        speakerTest = .idle
        microphoneTest = .idle
        sessionActive = false
        record(.init(kind: .engine, title: "The audio lab stopped and released the microphone."))
        refresh()
        // Deactivate on the session queue, after any setup still in flight.
        let generation = runGeneration
        Task { [weak self, worker] in
            let outcome = await worker.setActive(false)
            guard let self, let failure = outcome.failure, self.runGeneration == generation else { return }
            // Deactivation fails while I/O is still running somewhere; worth recording, not alarming.
            self.record(.init(kind: .error, title: failure))
        }
    }

    /// Asks for microphone permission if iOS has not asked yet, then applies the setup again.
    func requestMicrophonePermission() async {
        guard AudioSessionReader.recordPermission() == .undetermined else {
            refresh()
            return
        }
        let granted = await AVAudioApplication.requestRecordPermission()
        record(.init(kind: .permission,
                     title: granted ? "You allowed Miisiij to use the microphone."
                                    : "You did not allow Miisiij to use the microphone."))
        applyActiveProfile(reason: "The setup was applied again after the permission answer.")
    }

    // MARK: Profiles and routing

    func apply(_ profile: ProfileID) {
        activeProfile = profile
        applyActiveProfile(reason: "You chose \(AudioProfile.profile(profile).title).")
    }

    /// Re-applies the current profile, as the recovery button does.
    func reapplyProfile() {
        applyActiveProfile(reason: "You asked to apply the setup again.")
    }

    func resetToAutomatic() {
        activeProfile = .automatic
        do {
            try session.setPreferredInput(nil)
            try session.overrideOutputAudioPort(.none)
        } catch {
            noteError(AudioErrorWords.describe(error, doing: "clear the manual choices"))
        }
        applyActiveProfile(reason: "You reset the setup to Automatic.")
    }

    /// Selects a specific input by UID, or clears the preference with `nil`.
    func selectInput(uid: String?) {
        do {
            let port = uid.flatMap { uid in session.availableInputs?.first { $0.uid == uid } }
            if uid != nil, port == nil {
                noteError("That microphone is no longer available.")
                return
            }
            try session.setPreferredInput(port)
            let ref = port.map { PortRef(AudioSessionReader.port($0)) }
            record(.init(kind: .profileApplied,
                         title: ref.map { "You picked \($0.displayName) as the microphone." }
                                ?? "You let iOS choose the microphone.",
                         mentioned: ref.map { [$0] }))
        } catch {
            noteError(AudioErrorWords.describe(error, doing: "switch the microphone"))
        }
        refresh()
    }

    /// Called when iOS 26's own microphone picker closes. iOS applies the choice itself, so the lab
    /// only reads back what is in use now.
    func noteSystemInputPickerClosed() {
        let input = AudioSessionReader.route(session.currentRoute).primaryInput
        record(.init(kind: .profileApplied,
                     title: "The iOS microphone picker closed. iOS is listening through \(input?.displayName ?? "no microphone").",
                     mentioned: input.map { [PortRef($0)] }))
        refresh()
    }

    /// Selects a data source (for example the front or bottom microphone) on an input port.
    func selectDataSource(portUID: String, dataSourceID: Int) {
        guard let port = session.availableInputs?.first(where: { $0.uid == portUID }),
              let source = port.dataSources?.first(where: { $0.dataSourceID.intValue == dataSourceID }) else {
            noteError("That microphone position is no longer available.")
            return
        }
        do {
            try port.setPreferredDataSource(source)
            try session.setPreferredInput(port)
            record(.init(kind: .profileApplied, title: "You picked the \(source.dataSourceName) microphone position."))
        } catch {
            noteError(AudioErrorWords.describe(error, doing: "switch the microphone position"))
        }
        refresh()
    }

    /// Sends output to the speaker (`true`) or back to the route's default (`false`).
    func setSpeakerOverride(_ speaker: Bool) {
        do {
            try session.overrideOutputAudioPort(speaker ? .speaker : .none)
            record(.init(kind: .profileApplied,
                         title: speaker ? "You sent sound to the speaker." : "You sent sound back to the normal output."))
        } catch {
            noteError(AudioErrorWords.describe(error, doing: speaker ? "switch to the speaker" : "leave the speaker"))
        }
        refresh()
    }

    func setVoiceProcessing(_ enabled: Bool) {
        do {
            try pipeline.setVoiceProcessing(enabled)
            record(.init(kind: .engine,
                         title: enabled ? "Call-style voice processing is on (echo cancellation and level control)."
                                        : "Call-style voice processing is off."))
        } catch {
            noteError("Could not change voice processing: \(error.localizedDescription).")
        }
        restartEngineIfNeeded()
        refresh()
    }

    // MARK: Recovery

    func reactivateSession() {
        Task { await activate(reason: "You reactivated the audio session.") }
    }

    private func activate(reason: String) async {
        let generation = runGeneration
        let outcome = await worker.setActive(true)
        guard runGeneration == generation, isRunning else { return }
        sessionActive = outcome.activated
        if let failure = outcome.failure {
            noteError(failure)
        } else {
            record(.init(kind: .recovery, title: reason))
        }
        restartEngineIfNeeded()
        refresh()
    }

    func rebuildEngine(reason: String = "You rebuilt the audio engine.") {
        isRecovering = true
        refresh()
        do {
            try pipeline.rebuild()
            record(.init(kind: .recovery, title: reason))
        } catch {
            noteError("Could not rebuild the audio engine: \(error.localizedDescription).")
        }
        watchdog.reset()
        isRecovering = false
        restartEngineIfNeeded()
        refresh()
    }

    /// Briefly allows Bluetooth hands-free and music output to see which Bluetooth headsets are
    /// connected, then puts the active setup back. Needed because iOS only lists Bluetooth headsets
    /// in `availableInputs` when the category options allow them.
    func checkForBluetoothEarbuds() {
        guard isRunning else { return }
        let generation = runGeneration
        let previous = applyTask
        applyTask = Task { [weak self, worker] in
            await previous?.value
            let result = await worker.probeBluetooth()
            guard let self, self.runGeneration == generation else { return }
            if let failure = result.failure {
                self.noteError(failure)
            } else {
                self.probedBluetooth = result.found
                self.record(.init(kind: .probe,
                                  title: result.found.isEmpty
                                    ? "The Bluetooth check found no Bluetooth headset connected to this phone."
                                    : "The Bluetooth check found \(result.found.map(\.displayName).joined(separator: ", ")) connected to this phone.",
                                  mentioned: result.found))
            }
            await self.performApply(reason: "The setup was put back after the Bluetooth check.")
        }
    }

    // MARK: Tests

    func runSpeakerTest() {
        guard isRunning else { return }
        do {
            try pipeline.playToneSequence()
            speakerTestStartedAt = ProcessInfo.processInfo.systemUptime
            speakerTest = .playing(side: .left)
            let output = snapshot.session.route.primaryOutput
            record(.init(kind: .test, title: "Speaker test started on \(output?.displayName ?? "the current output").",
                         mentioned: output.map { [PortRef($0)] }))
        } catch {
            speakerTest = .failed(AudioErrorWords.describe(error, doing: "play the test tones"))
            record(.init(kind: .error, title: AudioErrorWords.describe(error, doing: "play the test tones")))
        }
    }

    func runMicrophoneTest() {
        guard isRunning else { return }
        guard pipeline.tapInstalled, pipeline.isRunning else {
            microphoneTest = .failed("The microphone is not running, so there is nothing to record. Check the problems listed above.")
            return
        }
        let rate = pipeline.engine.inputNode.outputFormat(forBus: 0).sampleRate
        pipeline.collector.startRecording(seconds: 3, sampleRate: rate)
        microphoneTest = .recording(progress: 0)
        let input = snapshot.session.route.primaryInput
        record(.init(kind: .test, title: "Microphone test started: recording 3 seconds from \(input?.displayName ?? "the microphone").",
                     mentioned: input.map { [PortRef($0)] }))
    }

    // MARK: Voice messages

    @ObservationIgnored private var voiceNoteActive = false

    /// Sets the session up for recording or playing a voice message. Returns a sentence when it
    /// cannot (during a call, or iOS refused), nil when ready. Stops the Audio Lab if it runs.
    func prepareForVoiceNote(recording: Bool) async -> String? {
        guard call.phase == .off else { return "Voice messages are paused during a call." }
        if isRunning { stop() }
        // Speaker by default (the phone is held in front of you), headphones when connected.
        let request = SessionRequest(mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP],
                                     input: .systemChoice, outputOverride: .none)
        let outcome = await worker.configure(request)
        if let failure = outcome.failure {
            record(.init(kind: .error, title: failure))
            return failure
        }
        voiceNoteActive = true
        sessionActive = true
        record(.init(kind: .profileApplied,
                     title: recording ? "The audio was set up to record a voice message." : "The audio was set up to play a voice message."))
        refresh()
        return nil
    }

    func endVoiceNote() {
        guard voiceNoteActive else { return }
        voiceNoteActive = false
        sessionActive = false
        Task { [worker] in _ = await worker.setActive(false) }
        refresh()
    }

    // MARK: Calls

    /// Step 1 of a call, before CallKit activates the session: stop the lab if it runs and set the
    /// category, mode and options for `profile`. Does NOT activate the session.
    func prepareForCall(profile: ProfileID, video: Bool) async {
        if isRunning { stop() }
        voiceNoteActive = false
        call = CallAudioState(phase: .prepared, profile: profile, video: video)
        let request = profile == .automatic ? AudioProfile.surveyRequest : AudioProfile.profile(profile).request
        let outcome = await worker.setCategory(request)
        call.preparedAt = Date()
        if let failure = outcome.failure {
            call.lastError = failure
            record(.init(kind: .error, title: failure))
        } else {
            record(.init(kind: .profileApplied, title: "A call is starting. The audio category is set and waits for iOS to activate it.",
                         detail: "Asked iOS for: \(request.plainDescription)."))
        }
        refresh()
    }

    /// Step 2, from `provider(_:didActivate:)`: iOS activated the session for the call. Chooses the
    /// concrete setup (Automatic looks at what is connected now), applies it and verifies the route.
    func callAudioActivated() async {
        guard call.phase != .off else { return }
        call.phase = .active
        call.activatedAt = Date()
        call.interrupted = false
        sessionActive = true
        record(.init(kind: .recovery, title: "iOS activated the audio session for the call."))
        await applyCallRouting(reason: "The call setup was applied.")
    }

    /// The simulator only, where there is no CallKit to activate the session: activates it here,
    /// at the same point in the sequence where CallKit would. Never used on an iPhone.
    func activateForSelfManagedCall() async -> String? {
        guard call.phase == .prepared else { return nil }
        let outcome = await worker.setActive(true)
        if let failure = outcome.failure {
            record(.init(kind: .error, title: failure))
            return failure
        }
        return nil
    }

    /// From `provider(_:didDeactivate:)`.
    func callAudioDeactivated() {
        guard call.phase != .off else { return }
        call.phase = .deactivated
        sessionActive = false
        record(.init(kind: .engine, title: "iOS deactivated the call's audio session."))
        refresh()
    }

    /// The call is over. The session belongs to nobody until the lab or the next call asks for it.
    func endCallMode() {
        guard call.phase != .off else { return }
        callReapplyTask?.cancel()
        call = CallAudioState()
        sessionActive = false
        record(.init(kind: .engine, title: "The call ended and released the audio session."))
        refresh()
    }

    /// The person picked another setup on the call screen.
    func setCallProfile(_ profile: ProfileID) {
        guard call.phase != .off else { return }
        call.profile = profile
        guard call.phase == .active else { return }
        scheduleCallReapply(reason: "You chose \(AudioProfile.profile(profile).title) for this call.", delay: .zero)
    }

    /// Applies the call setup again, as the "Fix" button does when the route is wrong.
    func reapplyCallSetup() {
        scheduleCallReapply(reason: "You asked to apply the call setup again.", delay: .zero)
    }

    @ObservationIgnored private var callReapplyTask: Task<Void, Never>?

    private func scheduleCallReapply(reason: String, delay: Duration = .milliseconds(400)) {
        callReapplyTask?.cancel()
        callReapplyTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, self.call.phase == .active else { return }
            await self.applyCallRouting(reason: reason)
        }
    }

    private func applyCallRouting(reason: String) async {
        let available = (session.availableInputs ?? []).map(AudioSessionReader.port)
        let outputs = AudioSessionReader.route(session.currentRoute).outputs
        let resolved = CallProfileResolver.resolve(profile: call.profile, video: call.video,
                                                   availableInputs: available, outputs: outputs)
        let outcome = await worker.applyRouting(resolved.request)
        guard call.phase == .active else { return }
        call.decision = resolved.decision
        call.appliedRequest = resolved.request
        call.appliedRule = resolved.rule
        let profile = AudioProfile.profile(call.profile)
        let route = AudioSessionReader.route(session.currentRoute)
        if let failure = outcome.failure {
            call.lastError = failure
            call.verification = VerificationResult(verdict: .cannotApply, sentence: failure)
            record(.init(kind: .error, title: failure))
        } else {
            call.lastError = nil
            call.verification = ProfileVerifier.requirementProblem(
                for: profile, available: (session.availableInputs ?? []).map(AudioSessionReader.port))
                ?? ProfileVerifier.verify(resolved.rule, route: route)
            var detail = "Asked iOS for: \(resolved.request.plainDescription)."
            if let decision = resolved.decision { detail = decision.reason + " " + detail }
            record(.init(kind: .profileApplied, title: reason, detail: detail, newRoute: RouteRef(route)))
        }
        call.appliedCount += 1
        refresh()
    }

    // MARK: Diagnostics

    func diagnosticsReport(includeDeviceNames: Bool) -> DiagnosticsReport {
        let snapshot = self.snapshot
        let info = Bundle.main.infoDictionary
        let raw = DiagnosticsReport(
            generatedAt: Date(),
            includesDeviceNames: includeDeviceNames,
            app: .init(version: info?["CFBundleShortVersionString"] as? String ?? "unknown",
                       build: info?["CFBundleVersion"] as? String ?? "unknown"),
            device: .init(model: Self.hardwareModel(), systemName: UIDevice.current.systemName,
                          systemVersion: UIDevice.current.systemVersion),
            summary: snapshot.summary.headline,
            session: snapshot.session,
            pipeline: snapshot.pipeline,
            profile: .init(active: snapshot.activeProfile,
                           automaticChoice: snapshot.automaticDecision?.profile,
                           automaticReason: snapshot.automaticDecision?.reason,
                           request: snapshot.appliedRequest,
                           verification: snapshot.verification),
            signal: .init(sentence: snapshot.signal.sentence, rmsDBFS: meter.rmsDB, peakDBFS: meter.peakDB,
                          clippedRecently: meter.clippedRecently),
            explanations: snapshot.explanations,
            events: log.events)
        return DiagnosticsSanitizer.sanitize(raw, includeDeviceNames: includeDeviceNames,
                                             knownDevices: snapshot.probedBluetooth ?? [])
    }

    func clearHistory() {
        log.removeAll()
        events = []
        scheduleSave()
    }

    // MARK: - Applying a profile

    /// Queues an application of the active profile behind any that is still running.
    private func applyActiveProfile(reason: String) {
        guard isRunning else { return }
        let previous = applyTask
        applyTask = Task { [weak self] in
            await previous?.value
            await self?.performApply(reason: reason)
        }
    }

    private func performApply(reason: String) async {
        guard isRunning else { return }
        let generation = runGeneration
        let profile = AudioProfile.profile(activeProfile)
        lastError = nil
        requirementProblem = nil
        cancelTests(because: "The setup changed while the test was running. Run it again.")
        pipeline.stop()
        applyingSince = ProcessInfo.processInfo.systemUptime
        slowActivationLogged = false
        refresh()

        var request = profile.id == .automatic ? AudioProfile.surveyRequest : profile.request
        var rule = profile.rule
        var decision: AutomaticDecision?
        var outcome = await worker.configure(request)
        guard runGeneration == generation, isRunning else { return }

        if profile.id == .automatic, outcome.failure == nil {
            // The survey made every connected device visible; now pick and apply the concrete setup.
            let picked = ProfileSelector.automatic(
                availableInputs: (session.availableInputs ?? []).map(AudioSessionReader.port),
                outputs: AudioSessionReader.route(session.currentRoute).outputs)
            decision = picked
            if let concrete = picked.profile.map(AudioProfile.profile) {
                request = concrete.request
                rule = concrete.rule
                outcome = await worker.configure(request)
                guard runGeneration == generation, isRunning else { return }
            }
        }

        applyingSince = nil
        sessionActive = outcome.activated
        automaticDecision = decision
        appliedRequest = request
        appliedRule = rule
        if profile.id != .automatic {
            requirementProblem = ProfileVerifier.requirementProblem(
                for: profile, available: (session.availableInputs ?? []).map(AudioSessionReader.port))
        }
        if let failure = outcome.failure {
            noteError(failure)
        } else {
            var detail = "Asked iOS for: \(request.plainDescription)."
            if let decision { detail = decision.reason + " " + detail }
            record(.init(kind: .profileApplied, title: reason, detail: detail,
                         newRoute: RouteRef(AudioSessionReader.route(session.currentRoute))))
        }
        restartEngineIfNeeded()
        refresh()
    }

    private func cancelTests(because message: String) {
        if speakerTestStartedAt != nil {
            speakerTestStartedAt = nil
            speakerTest = .failed(message)
        }
        switch microphoneTest {
        case .recording, .playing:
            _ = pipeline.collector.takeRecording()
            microphoneTestPlaybackEndsAt = nil
            microphoneTest = .failed(message)
        default:
            break
        }
    }

    private func restartEngineIfNeeded() {
        guard isRunning, !pipeline.isRunning else { return }
        do {
            try pipeline.start()
            if !pipeline.tapInstalled {
                record(.init(kind: .engine, title: "The engine started, but iOS offered no microphone input to listen to."))
            }
        } catch {
            noteError("Could not start the audio engine: \(error.localizedDescription).")
        }
    }

    private func scheduleReapply(reason: String) {
        reapplyTask?.cancel()
        reapplyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.applyActiveProfile(reason: reason)
        }
    }

    // MARK: - System events

    private func observeSystem() {
        let center = NotificationCenter.default

        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let previousSnapshot = previous.map(AudioSessionReader.route)
            MainActor.assumeIsolated { self?.handleRouteChange(reason: reason, previous: previousSnapshot) }
        })

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            let reason = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? NSNumber)?.uintValue
            MainActor.assumeIsolated {
                self?.handleInterruption(typeRaw: type,
                                         shouldResume: options & AVAudioSession.InterruptionOptions.shouldResume.rawValue != 0,
                                         reasonRaw: reason)
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesLost() }
        })

        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        })

        observers.append(center.addObserver(forName: AVAudioSession.silenceSecondaryAudioHintNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? NSNumber)?.uintValue ?? 0
            MainActor.assumeIsolated {
                self?.record(.init(kind: .silenceSecondaryAudio,
                                   title: type == 1 ? "Another app started its main audio, such as music."
                                                    : "Another app stopped its main audio.",
                                   rawReason: type))
                self?.refresh()
            }
        })

        observers.append(center.addObserver(forName: AVAudioApplication.inputMuteStateChangeNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let muted = (note.userInfo?[AVAudioApplication.muteStateKey] as? NSNumber)?.boolValue ?? false
            MainActor.assumeIsolated {
                self?.record(.init(kind: .engine, title: muted ? "The app's microphone input was muted."
                                                              : "The app's microphone input was unmuted."))
                self?.refresh()
            }
        })

        if #available(iOS 26.0, *) {
            observers.append(center.addObserver(forName: AVAudioSession.availableInputsChangeNotification,
                                                object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.record(.init(kind: .availableInputsChanged, title: "The list of available microphones changed."))
                    self?.refresh()
                }
            })
        }

        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.record(.init(kind: .appBackground, title: "Miisiij went to the background."))
            }
        })

        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.record(.init(kind: .appForeground, title: "Miisiij came back to the foreground."))
                // Settings may have changed while away (permission, Bluetooth).
                self.restartEngineIfNeeded()
                self.refresh()
            }
        })
    }

    private func handleRouteChange(reason: UInt, previous: RouteSnapshot?) {
        let now = AudioSessionReader.route(session.currentRoute)
        let before = previous.map { RouteRef($0).plainDescription } ?? "unknown"
        record(.init(kind: .routeChange, title: RouteChangeReasonDecoder.describe(rawValue: reason),
                     detail: "Before: \(before). Now: \(RouteRef(now).plainDescription).",
                     previousRoute: previous.map(RouteRef.init), newRoute: RouteRef(now), rawReason: reason))
        if isRunning, RouteChangeReasonDecoder.devicesChanged(rawValue: reason) {
            // A device came or went: pick again (Automatic) or re-assert the preferred input.
            probedBluetooth = nil
            scheduleReapply(reason: "A device changed, so the setup was applied again.")
        }
        if call.phase == .active {
            call.lastRouteChange = CallRouteChange(previous: previous.map(RouteRef.init), now: RouteRef(now),
                                                   reasonRaw: reason, at: Date())
            if RouteChangeReasonDecoder.devicesChanged(rawValue: reason) {
                scheduleCallReapply(reason: "A device changed during the call, so the call setup was applied again.")
            }
        }
        restartEngineIfNeeded()
        refresh()
    }

    private func handleInterruption(typeRaw: UInt, shouldResume: Bool, reasonRaw: UInt?) {
        record(.init(kind: typeRaw == 1 ? .interruptionBegan : .interruptionEnded,
                     title: InterruptionDecoder.title(typeRaw: typeRaw, reasonRaw: reasonRaw, shouldResume: shouldResume),
                     rawReason: reasonRaw))
        if call.phase != .off {
            call.interrupted = typeRaw == 1
            call.lastInterruption = InterruptionDecoder.title(typeRaw: typeRaw, reasonRaw: reasonRaw, shouldResume: shouldResume)
        }
        if typeRaw == 1 {
            sessionActive = false
            cancelTests(because: "The test was cut off by an interruption.")
        } else if shouldResume, isRunning {
            reactivateAfterInterruption()
        }
        refresh()
    }

    private func reactivateAfterInterruption() {
        Task { await activate(reason: "The audio session was reactivated after the interruption.") }
    }

    private func handleMediaServicesLost() {
        isRecovering = true
        sessionActive = false
        record(.init(kind: .mediaServicesLost,
                     title: "The iOS media service stopped. Every app's audio is down until it restarts."))
        refresh()
    }

    private func handleMediaServicesReset() {
        record(.init(kind: .mediaServicesReset,
                     title: "The iOS media service restarted. The lab is rebuilding its session and engine."))
        // QA1749: every audio object is invalid now. Build a new engine and set the session again.
        do {
            try pipeline.rebuild()
        } catch {
            noteError("Could not rebuild the audio engine after the reset: \(error.localizedDescription).")
        }
        isRecovering = false
        watchdog.reset()
        if isRunning {
            applyActiveProfile(reason: "The setup was applied again after the media service restarted.")
        }
        if call.phase != .off {
            call.mediaServicesResets += 1
            scheduleCallReapply(reason: "The iOS media service restarted during the call, so the call setup was applied again.")
        }
        refresh()
    }

    private func handleEngineConfigurationChange() {
        record(.init(kind: .engine, title: "The audio hardware changed under the engine, so the lab restarted it."))
        guard isRunning else { return }
        do {
            try pipeline.restartAfterConfigurationChange()
        } catch {
            noteError("Could not restart the audio engine after the hardware changed: \(error.localizedDescription).")
        }
        refresh()
    }

    // MARK: - Polling

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let drained = pipeline.collector.drain()
        if let last = drained.lastBufferUptime { lastBufferUptime = last }

        // Buffers per second over a one-second window.
        bufferTimes.append((now, drained.totalBuffers))
        bufferTimes.removeAll { now - $0.time > 1.0 }

        // Meter.
        let batch = drained.stats.isEmpty ? nil : LevelMath.combine(drained.stats)
        if let batch {
            if batch.clipped { lastClipUptime = now }
            let rms = batch.rmsDB
            let peak = batch.peakDB
            if peak >= peakHold.db || now - peakHold.at > 1.2 {
                peakHold = (peak, now)
            } else {
                // Fall 20 dB per second after the hold.
                peakHold.db = max(peak, peakHold.db - 20.0 / 15.0)
            }
            meter = MeterReading(rmsDB: rms, peakDB: peak, peakHoldDB: peakHold.db,
                                 clippedRecently: lastClipUptime.map { now - $0 < 2 } ?? false)
        } else if !pipeline.isRunning, meter != MeterReading() {
            meter = MeterReading()
        }

        // Signal watchdog, only while the tap should be delivering.
        let previousSignal = signal
        if pipeline.isRunning, pipeline.tapInstalled {
            signal = watchdog.ingest(batch, at: now)
        } else {
            watchdog.reset()
            signal = .waitingForFirstBuffer
        }

        tickSpeakerTest(now: now)
        tickMicrophoneTest(now: now)

        if let since = applyingSince, now - since > 3, !slowActivationLogged {
            slowActivationLogged = true
            record(.init(kind: .engine,
                         title: "iOS has taken more than 3 seconds to hand over the audio hardware. Another app, a call or a device may be holding it."))
        }

        tickCount += 1
        if signal != previousSignal || tickCount % 15 == 0 { refresh() }
    }

    private func tickSpeakerTest(now: TimeInterval) {
        guard let started = speakerTestStartedAt else { return }
        let elapsed = now - started
        if elapsed >= ToneSequence.totalDuration {
            speakerTestStartedAt = nil
            let mono = snapshot.session.outputNumberOfChannels == 1
            speakerTest = .finished(monoOutput: mono)
        } else if let segment = ToneSequence.segment(at: elapsed) {
            if speakerTest != .playing(side: segment.side) { speakerTest = .playing(side: segment.side) }
        } else if speakerTest != .pausedBetweenTones {
            speakerTest = .pausedBetweenTones
        }
    }

    private func tickMicrophoneTest(now: TimeInterval) {
        switch microphoneTest {
        case .recording:
            guard let progress = pipeline.collector.recordingProgress() else { return }
            if progress >= 1, let recording = pipeline.collector.takeRecording() {
                let stats = LevelMath.stats(recording.samples)
                microphoneTestSummary = stats.allZero
                    ? "The recording was exact digital silence. The microphone is not delivering sound to the app."
                    : String(format: "Recorded 3 seconds. The loudest moment reached %.0f dBFS%@.",
                             stats.peakDB, stats.peakDB < -45 ? ", which is very quiet" : "")
                do {
                    try pipeline.playMono(recording.samples, sampleRate: recording.sampleRate)
                    microphoneTest = .playing
                    microphoneTestPlaybackEndsAt = now + Double(recording.samples.count) / recording.sampleRate
                } catch {
                    microphoneTest = .failed(AudioErrorWords.describe(error, doing: "play the recording back"))
                }
                // The samples go out of scope here; nothing is kept.
            } else {
                microphoneTest = .recording(progress: min(1, progress))
            }
        case .playing:
            if let ends = microphoneTestPlaybackEndsAt, now >= ends {
                microphoneTestPlaybackEndsAt = nil
                microphoneTest = .finished(microphoneTestSummary)
                record(.init(kind: .test, title: microphoneTestSummary))
            }
        default:
            break
        }
    }

    /// Reads iOS again and rebuilds the published snapshot.
    private func refresh() {
        let now = ProcessInfo.processInfo.systemUptime
        let state = AudioSessionReader.read(session, isActive: sessionActive)
        let window = bufferTimes
        var perSecond = 0.0
        if let first = window.first, let last = window.last, last.time > first.time {
            perSecond = Double(last.total - first.total) / (last.time - first.time)
        }
        let health = pipeline.health(sessionSampleRate: state.sampleRate, buffersPerSecond: perSecond,
                                     lastBufferAge: lastBufferUptime.map { now - $0 })
        let settingUp = applyingSince != nil
        // While a setup is still being applied the route is in flux, so judging it would be unfair:
        // no verdict, and only the explanations that do not depend on the route.
        let verification: VerificationResult? = isRunning && !settingUp
            ? (requirementProblem ?? ProfileVerifier.verify(appliedRule, route: state.route))
            : nil
        var explanations = RouteExplainer.explain(ExplainerInput(
            state: state, activeProfile: activeProfile, automaticDecision: automaticDecision,
            verification: verification, signal: signal, health: health, probedBluetooth: probedBluetooth))
        if settingUp { explanations = explanations.filter { $0.id.hasPrefix("permission") } }
        let summary: HealthSummary
        if !isRunning {
            summary = AudioRouteSnapshot.initial.summary
        } else if let since = applyingSince {
            let waited = Int(now - since)
            summary = HealthSummary(
                headline: waited >= 3
                    ? "Still waiting for iOS to hand over the audio hardware (\(waited) seconds). Another app, a call or a device may be holding it."
                    : "Setting up audio.",
                health: .reconnecting)
        } else {
            summary = HealthSummary.make(state: state, pipeline: health, signal: signal, verification: verification,
                                         isRecovering: isRecovering)
        }
        snapshot = AudioRouteSnapshot(
            session: state, pipeline: health, activeProfile: activeProfile, automaticDecision: automaticDecision,
            appliedRequest: appliedRequest, verification: verification, signal: signal, summary: summary,
            explanations: explanations, probedBluetooth: probedBluetooth, isRunning: isRunning,
            isSettingUp: settingUp, isRecovering: isRecovering, lastError: lastError)
    }

    // MARK: - Event history

    private func record(_ event: AudioEvent) {
        log.append(event)
        events = log.events
        scheduleSave()
    }

    private func noteError(_ message: String) {
        lastError = message
        record(.init(kind: .error, title: message))
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            let data: Data
            do {
                data = try self.log.encoded()
            } catch {
                self.lastError = "The audio history could not be saved: \(error.localizedDescription)."
                return
            }
            let failure: String? = await Task.detached(priority: .utility) {
                do {
                    try AudioEventStore.save(data)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let failure { self.lastError = "The audio history could not be saved: \(failure)." }
        }
    }

    private static func hardwareModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
