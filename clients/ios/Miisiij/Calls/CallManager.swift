import AVFoundation
import CallKit
import Foundation
import LiveKit
import Observation
import PushKit
import UIKit

enum LiveKitVersion {
    static var string: String { LiveKitSDK.version }
}

/// Runs calls: CallKit both ways, PushKit wake-ups, the engine's call methods and events, and the one
/// `CallSession` at a time. Owns the order in which call audio starts:
///
/// 1. Before connecting, LiveKit's automatic audio-session configuration is off and its audio engine
///    is held off (`AudioManager.setEngineAvailability(.none)`).
/// 2. `AudioRouteManager.prepareForCall` sets the category for the chosen profile WITHOUT activating.
/// 3. CallKit activates the session and calls `provider(_:didActivate:)`. Only then does
///    `AudioRouteManager.callAudioActivated` apply the route, and only after that is the engine
///    allowed to start (`setEngineAvailability(.default)`).
/// 4. `provider(_:didDeactivate:)` holds the engine off again.
@MainActor
@Observable
final class CallManager: NSObject {
    private(set) var session: CallSession?
    var isCallScreenPresented = false
    /// A sentence about the last call that could not start or ended badly, shown on the call screen
    /// or as a banner.
    var lastProblem: String?
    let diagnostics = CallDiagnosticsStore()

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let audio: AudioRouteManager
    @ObservationIgnored private let provider: CXProvider
    @ObservationIgnored private let controller = CXCallController()
    @ObservationIgnored private var pushRegistry: PKPushRegistry?
    @ObservationIgnored private var voipToken: Data?
    /// Incoming calls that are ringing, by CallKit UUID.
    @ObservationIgnored private var ringing: [UUID: CallView] = [:]
    /// Calls CallKit was told about because of a VoIP push, waiting for the engine's ring.
    @ObservationIgnored private var pushPlaceholders: [UUID: Date] = [:]
    @ObservationIgnored private var engineObserver = CallEngineObserver()
    /// The simulator's call service ends every app call at once ("Disconnecting call because there
    /// wont be a UI to host the call"), so there, and only there, calls run without CallKit.
    #if targetEnvironment(simulator)
    @ObservationIgnored private var callKitWorks = false
    #else
    @ObservationIgnored private var callKitWorks = true
    #endif
    @ObservationIgnored private var rotating = false
    @ObservationIgnored private var prepareTasks: [UUID: Task<Void, Never>] = [:]

    init(model: AppModel, audio: AudioRouteManager) {
        self.model = model
        self.audio = audio
        provider = CXProvider(configuration: Self.providerConfiguration())
        super.init()
        provider.setDelegate(self, queue: nil)
        Self.configureLiveKitAudio(observer: engineObserver)
        engineObserver.onStep = { [weak self] step, uptime in
            Task { @MainActor in self?.session?.recorder.audioStep(step, atUptime: uptime) }
        }
        model.addEventObserver { [weak self] events in self?.handle(events) }
        model.onReady = { [weak self] in self?.registerForPush() }
        if !model.isRunningTests { startPushRegistry() }
    }

    private static func providerConfiguration() -> CXProviderConfiguration {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = true
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        // Calls stay out of the phone's Recents, which syncs through iCloud.
        configuration.includesCallsInRecents = false
        return configuration
    }

    /// LiveKit must not touch the audio session or start its engine by itself (see the type comment).
    private static func configureLiveKitAudio(observer: CallEngineObserver) {
        let manager = AudioManager.shared
        manager.audioSession.isAutomaticConfigurationEnabled = false
        manager.audioSession.isAutomaticDeactivationEnabled = false
        // Our observer first, to timestamp the engine's steps; then LiveKit's own chain.
        observer.next = manager.audioSession
        manager.set(engineObservers: [observer, manager.audioSession, manager.mixer])
        try? manager.setEngineAvailability(.none)
    }

    // MARK: Starting calls

    func startCall(conversationID: String, video: Bool) {
        guard session == nil else {
            lastProblem = "You are already in a call."
            return
        }
        guard let conversation = model.conversation(conversationID) else { return }
        if let blocked = conversation.blocked {
            lastProblem = blocked
            return
        }
        Task {
            if AVAudioApplication.shared.recordPermission == .undetermined {
                _ = await AVAudioApplication.requestRecordPermission()
            }
            if video, AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
            }
            let uuid = UUID()
            let session = makeSession(uuid: uuid, callID: "", conversation: conversation, direction: .outgoing, video: video)
            self.session = session
            isCallScreenPresented = true
            guard callKitWorks else {
                session.recorder.event("simulator: calls run without CallKit")
                await performStart(session: session, conversationID: conversationID, video: video)
                return
            }
            let handle = CXHandle(type: .generic, value: conversation.title)
            let action = CXStartCallAction(call: uuid, handle: handle)
            action.isVideo = video
            action.contactIdentifier = nil
            do {
                try await controller.request(CXTransaction(action: action))
            } catch {
                #if targetEnvironment(simulator)
                // The simulator has no CallKit service. Run the same steps without it, so calls can
                // be tested there; on an iPhone this path never runs.
                callKitWorks = false
                session.recorder.event("CallKit unavailable in the simulator; self-managed audio")
                await performStart(session: session, conversationID: conversationID, video: video)
                #else
                finish(session, outcome: "failed", problem: "iOS would not start the call: \(error.localizedDescription).")
                #endif
            }
        }
    }

    private func makeSession(uuid: UUID, callID: String, conversation: ConversationView?, direction: CallSession.Direction,
                             video: Bool) -> CallSession {
        var names: [String: String] = [:]
        for member in conversation?.members ?? [] where !member.me { names[member.userID] = member.name }
        let session = CallSession(uuid: uuid, callID: callID, convID: conversation?.id ?? "",
                                  title: conversation?.title ?? "Call", isGroup: conversation?.isGroup ?? false,
                                  direction: direction, video: video, memberNames: names, audio: audio)
        session.onFailed = { [weak self, weak session] sentence in
            guard let self, let session else { return }
            self.endFromApp(session, problem: sentence)
        }
        session.onParticipantLeft = { [weak self] in self?.rotateKeyIfLowest() }
        session.requestMute = { [weak self] muted in self?.setMuted(muted) }
        session.onCheckpoint = { [weak self] record in self?.diagnostics.save(record) }
        return session
    }

    /// CXStartCallAction, or the simulator path: engine `call.start`, prepare audio, connect.
    private func performStart(session: CallSession, conversationID: String, video: Bool) async {
        guard let host = model.host else { return }
        session.markAccepted()
        let profile = CallAudioPreference.profile
        await audio.prepareForCall(profile: profile, video: video)
        session.recorder.audioStep("category set without activation")
        session.recorder.audio(profile: profile, decision: nil)
        let view: CallView
        do {
            view = try await host.call("call.start", ["conv_id": conversationID, "video": video], as: CallView.self)
            session.adopt(callID: view.callID)
        } catch {
            finish(session, outcome: "failed", problem: (error as? EngineError)?.sentence ?? error.localizedDescription)
            return
        }
        if callKitWorks {
            provider.reportOutgoingCall(with: session.uuid, startedConnectingAt: Date())
        } else {
            await selfManagedActivation(session)
        }
        await connect(session, view: view)
        if callKitWorks, session.phase.isLive {
            provider.reportOutgoingCall(with: session.uuid, connectedAt: Date())
        }
    }

    private func connect(_ session: CallSession, view: CallView) async {
        do {
            try await session.connect(view)
            // The other side may have accepted while this side was still connecting.
            if session.direction == .outgoing,
               let current = try? await model.host?.call("call.get", ["call_id": view.callID], as: CallView?.self),
               current.phase == "active" {
                session.markAnswered()
            }
        } catch {
            let sentence = session.e2eeProblem ?? (error as? EngineError)?.sentence ?? error.localizedDescription
            // Technical text only: LiveKit's errors name the failure, never a person.
            session.recorder.error("connect failed: \(String(describing: error).prefix(300))")
            endFromApp(session, problem: sentence)
        }
    }

    /// The simulator only: what CallKit's activation does on a phone.
    private func selfManagedActivation(_ session: CallSession) async {
        if let failure = await audio.activateForSelfManagedCall() {
            session.note(failure, problem: true)
        }
        session.recorder.audioStep("self-managed activation")
        await audio.callAudioActivated()
        enableEngine(session)
    }

    private func enableEngine(_ session: CallSession) {
        // Without microphone access the engine still plays the other side, so the person hears
        // them; the call screen says why they cannot be heard.
        let micAllowed = AVAudioApplication.shared.recordPermission == .granted
        let availability = micAllowed ? AudioEngineAvailability.default
                                      : AudioEngineAvailability(isInputAvailable: false, isOutputAvailable: true)
        do {
            try AudioManager.shared.setEngineAvailability(availability)
            session.recorder.audioStep(micAllowed ? "engine availability on" : "engine availability on (output only, no microphone access)")
        } catch {
            session.note("Call audio could not start: \(error.localizedDescription).", problem: true)
            session.recorder.error("engine availability failed")
        }
    }

    private func disableEngine(_ session: CallSession?) {
        try? AudioManager.shared.setEngineAvailability(.none)
        session?.recorder.audioStep("engine availability off")
    }

    // MARK: Incoming

    private func handle(_ events: [EngineEvent]) {
        for event in events {
            switch event {
            case .callIncoming(let call):
                reportIncoming(call)
            case .callUpdated(let call):
                callUpdated(call)
            default:
                break
            }
        }
    }

    private func reportIncoming(_ call: CallView) {
        guard !call.isEnded else { return }
        if ringing.values.contains(where: { $0.callID == call.callID }) || session?.callID == call.callID { return }
        let conversation = model.conversation(call.convID)
        let caller = conversation?.members.first { $0.userID == call.fromUser }?.name ?? conversation?.title ?? "Someone"
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: conversation?.title ?? caller)
        update.localizedCallerName = conversation?.isGroup == true ? "\(caller) in \(conversation?.title ?? "a group")" : caller
        update.hasVideo = call.video
        update.supportsHolding = true
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false

        // A VoIP push already showed a call: attach this ring to it.
        if let (uuid, _) = pushPlaceholders.min(by: { $0.value < $1.value }) {
            pushPlaceholders[uuid] = nil
            ringing[uuid] = call
            provider.reportCall(with: uuid, updated: update)
            prepare(uuid: uuid, call: call)
            autoAnswerIfRequested(uuid)
            return
        }
        let uuid = UUID()
        ringing[uuid] = call
        #if targetEnvironment(simulator)
        if !callKitWorks {
            simulatorIncoming(uuid: uuid, call: call, reason: "no CallKit in the simulator")
            return
        }
        #endif
        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    #if targetEnvironment(simulator)
                    self.callKitWorks = false
                    self.simulatorIncoming(uuid: uuid, call: call, reason: error.localizedDescription)
                    #else
                    // iOS refused (Do Not Disturb, a blocked caller, or already in a phone call).
                    self.ringing[uuid] = nil
                    _ = error
                    #endif
                    return
                }
                self.prepare(uuid: uuid, call: call)
                self.autoAnswerIfRequested(uuid)
            }
        }
    }

    /// Answering fast: while CallKit rings, get the connection details with `call.prepare` and
    /// connect the room with encryption confirmed, publishing nothing and with call audio off.
    /// Accepting then only has to publish the microphone. If preparing fails, answering falls
    /// back to the plain `call.accept` path.
    private func prepare(uuid: UUID, call: CallView) {
        guard let host = model.host else { return }
        let session: CallSession
        if let existing = self.session, existing.uuid == uuid {
            session = existing
        } else if self.session == nil {
            session = makeSession(uuid: uuid, callID: call.callID, conversation: model.conversation(call.convID),
                                  direction: .incoming, video: call.video)
            self.session = session
        } else {
            return   // already in a call; CallKit shows the waiting call, answering connects plainly
        }
        prepareTasks[uuid] = Task {
            do {
                let view = try await host.call("call.prepare", ["call_id": call.callID], as: CallView.self)
                // An answer that arrives meanwhile waits for this task, then uses the prepared room.
                guard self.session === session, !session.phase.isEnded else { return }
                try await session.connectRoom(view)
                session.recorder.event("room prepared while ringing")
            } catch {
                session.recorder.event("preparing failed; answering will connect then")
                await session.dropRoom()
            }
        }
    }

    #if targetEnvironment(simulator)
    /// The simulator has no CallKit service: show the call screen to answer instead.
    private func simulatorIncoming(uuid: UUID, call: CallView, reason: String) {
        guard session == nil else { return }
        let session = makeSession(uuid: uuid, callID: call.callID, conversation: model.conversation(call.convID),
                                  direction: .incoming, video: call.video)
        session.recorder.event("simulator: calls run without CallKit")
        self.session = session
        isCallScreenPresented = true
        prepare(uuid: uuid, call: call)
        autoAnswerIfRequested(uuid)
    }
    #endif

    private func autoAnswerIfRequested(_ uuid: UUID) {
        #if DEBUG
        guard UserDefaults.standard.bool(forKey: "MiisiijAutoAnswer") else { return }
        answer(uuid)
        #endif
    }

    /// Answer from the in-app ringing screen (or the debug hook).
    func answer(_ uuid: UUID? = nil) {
        guard let uuid = uuid ?? session?.uuid ?? ringing.keys.first else { return }
        if callKitWorks {
            Task {
                do {
                    try await controller.request(CXTransaction(action: CXAnswerCallAction(call: uuid)))
                } catch {
                    lastProblem = "iOS would not answer the call: \(error.localizedDescription)."
                }
            }
        } else {
            Task { await performAnswer(uuid: uuid) }
        }
    }

    /// CXAnswerCallAction (or the simulator path): engine `call.accept`, prepare audio, connect.
    /// `beforeConnect` runs as soon as the category is set, so CallKit can activate the session
    /// while the room connects.
    private func performAnswer(uuid: UUID, beforeConnect: (() -> Void)? = nil) async {
        guard let call = ringing[uuid] else {
            beforeConnect?()
            return
        }
        ringing[uuid] = nil
        let session: CallSession
        if let existing = self.session, existing.uuid == uuid {
            session = existing
        } else {
            session = makeSession(uuid: uuid, callID: call.callID, conversation: model.conversation(call.convID),
                                  direction: .incoming, video: call.video)
            self.session = session
        }
        isCallScreenPresented = true
        session.markAccepted()
        let profile = CallAudioPreference.profile
        await audio.prepareForCall(profile: profile, video: call.video)
        session.recorder.audioStep("category set without activation")
        session.recorder.audio(profile: profile, decision: nil)
        beforeConnect?()
        guard let host = model.host else { return }
        if let task = prepareTasks.removeValue(forKey: uuid) { await task.value }
        if session.isPrepared {
            do {
                _ = try await host.call("call.accept", ["call_id": call.callID, "prepared": true], as: JSONValue.self)
                session.recorder.event("accepted a prepared call")
                if !callKitWorks { await selfManagedActivation(session) }
                try await session.goLive()
                return
            } catch {
                session.recorder.error("prepared accept failed; connecting plainly")
                await session.dropRoom()
            }
        }
        let view: CallView
        do {
            view = try await host.call("call.accept", ["call_id": call.callID], as: CallView.self)
        } catch {
            endFromApp(session, problem: (error as? EngineError)?.sentence ?? error.localizedDescription)
            return
        }
        if !callKitWorks { await selfManagedActivation(session) }
        await connect(session, view: view)
    }

    private func callUpdated(_ call: CallView) {
        #if DEBUG
        NSLog("MIISIIJ-DEBUG call_updated phase=%@ ended=%@ mine=%@", call.phase, call.ended ?? "-", session?.callID == call.callID ? "yes" : "no")
        #endif
        if let session, session.callID.isEmpty, session.direction == .outgoing, call.convID == session.convID,
           call.fromUser == model.account?.userID {
            session.adopt(callID: call.callID)
        }
        if let session, session.callID == call.callID {
            session.updateKey(call)
            if call.isEnded {
                let sentence: String
                switch call.ended {
                case "declined": sentence = "\(session.title) declined the call."
                case "missed": sentence = "\(session.title) did not answer."
                case "elsewhere": sentence = "The call was answered on another of your devices."
                default: sentence = "The call ended."
                }
                let reason: CXCallEndedReason
                if session.phase == .ringing {
                    reason = call.ended == "elsewhere" ? .answeredElsewhere : .unanswered
                    ringing[session.uuid] = nil
                } else {
                    reason = call.ended == "declined" ? .declinedElsewhere : .remoteEnded
                }
                endFromRemote(session, sentence: sentence, reason: reason)
            } else if call.phase == "active", session.direction == .outgoing {
                session.markAnswered()
            }
            return
        }
        // A ringing call that ended before it was answered (caller hung up, or answered elsewhere).
        if call.isEnded, let (uuid, _) = ringing.first(where: { $0.value.callID == call.callID }) {
            ringing[uuid] = nil
            let reason: CXCallEndedReason = call.ended == "elsewhere" ? .answeredElsewhere : .unanswered
            provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
        }
    }

    #if DEBUG
    /// Debug builds only: shows a healthy sample call with a conversation, for screenshots taken
    /// without a live microphone (DebugSampleCall). `presented` false leaves it as the floating tile.
    func showDebugSample(conversation: ConversationView, ringing: Bool, video: Bool, presented: Bool) {
        let session = makeSession(uuid: UUID(), callID: "", conversation: conversation,
                                  direction: ringing ? .incoming : .outgoing, video: video)
        let others = conversation.otherMembers.map { (userID: $0.userID, name: $0.name) }
        session.applyDebugSample(ringing: ringing, video: video, connectedSecondsAgo: 4 * 60 + 12, level: 0.25,
                                 remote: conversation.isGroup ? others : Array(others.prefix(1)))
        self.session = session
        isCallScreenPresented = presented
    }
    #endif

    // MARK: Controls from the call screen

    func setMuted(_ muted: Bool) {
        guard let session, !session.isDebugSample else { return }
        if callKitWorks {
            Task {
                do {
                    try await controller.request(CXTransaction(action: CXSetMutedCallAction(call: session.uuid, muted: muted)))
                } catch {
                    await session.applyMute(muted)
                }
            }
        } else {
            Task { await session.applyMute(muted) }
        }
    }

    func hangUp() {
        guard let session else { return }
        if session.isDebugSample {
            self.session = nil
            isCallScreenPresented = false
            return
        }
        session.recorder.event("hang up requested in the app")
        #if DEBUG
        NSLog("MIISIIJ-DEBUG hangUp called from: %@", Thread.callStackSymbols.prefix(12).joined(separator: " | "))
        #endif
        if callKitWorks {
            Task {
                do {
                    try await controller.request(CXTransaction(action: CXEndCallAction(call: session.uuid)))
                } catch {
                    await performEnd(session)
                    finish(session, outcome: "hangup", problem: nil)
                }
            }
        } else {
            Task {
                await performEnd(session)
                finish(session, outcome: "hangup", problem: nil)
            }
        }
    }

    /// Declines the ringing call shown in the app.
    func decline() { hangUp() }

    private func performEnd(_ session: CallSession) async {
        if !session.callID.isEmpty {
            // `connected: false` when no media ever flowed, so the log says the call failed.
            try? await model.host?.run("call.end", ["call_id": session.callID, "connected": session.mediaFlowed])
        }
        await session.disconnect()
    }

    /// Something in the app ended the call (encryption failure, connection lost for good).
    private func endFromApp(_ session: CallSession, problem: String) {
        Task {
            await performEnd(session)
            if callKitWorks { provider.reportCall(with: session.uuid, endedAt: Date(), reason: .failed) }
            finish(session, outcome: "failed", problem: problem)
        }
    }

    private func endFromRemote(_ session: CallSession, sentence: String, reason: CXCallEndedReason) {
        Task {
            await session.disconnect()
            if callKitWorks { provider.reportCall(with: session.uuid, endedAt: Date(), reason: reason) }
            finish(session, outcome: "ended by the other side", problem: nil, sentence: sentence)
        }
    }

    private func finish(_ session: CallSession, outcome: String, problem: String?, sentence: String? = nil) {
        guard self.session === session else { return }
        disableEngine(session)
        audio.endCallMode()
        session.phase = .ended(problem ?? sentence ?? "The call ended.")
        if let problem { lastProblem = problem }
        let record = session.recorder.finish(outcome: outcome)
        diagnostics.save(record)
        model.sync?.setKeepAlive(false, reason: "call")
        #if DEBUG
        DebugCallDiag.finish()
        #endif
        // Leave the ended state on screen for a moment so the person sees what happened.
        Task {
            try? await Task.sleep(for: .seconds(problem == nil ? 1.2 : 4))
            if self.session === session {
                self.session = nil
                self.isCallScreenPresented = false
            }
        }
    }

    // MARK: Group key rotation

    /// When someone leaves a group call, the participant with the lowest identity still in the
    /// room rotates the key (docs/ENGINE_API.md, "How a host runs a call", step 5).
    private func rotateKeyIfLowest() {
        guard let session, session.isGroup, !rotating, let me = session.myIdentity else { return }
        let lowest = session.roomIdentities().min()
        guard lowest == me, let host = model.host else { return }
        rotating = true
        Task {
            defer { rotating = false }
            do {
                let view = try await host.call("call.rotate_key", ["call_id": session.callID], as: CallView.self)
                session.updateKey(view)
            } catch {
                session.recorder.error("key rotation failed")
            }
        }
    }

    // MARK: Push

    private func startPushRegistry() {
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        pushRegistry = registry
    }

    private func registerForPush() {
        guard let token = voipToken, let host = model.host, model.phase == .ready else { return }
        let args = PushRegistration.arguments(voipToken: token, bundleID: Bundle.main.bundleIdentifier ?? "",
                                              environment: PushRegistration.environment)
        Task { try? await host.run("push.register", args) }
    }

    fileprivate func receivedVoIPToken(_ token: Data) {
        voipToken = token
        registerForPush()
    }

    /// iOS requires a CallKit report for every VoIP push, at once. The push carries only
    /// `{"miisiij":"call"}`; the ring itself comes from the engine after `sync.run`. If no ring
    /// arrives in 8 seconds, the shown call ends as missed.
    fileprivate func receivedVoIPPush(_ payload: [AnyHashable: Any], completion: @escaping () -> Void) {
        nonisolated(unsafe) let completion = completion
        let uuid = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "Miisiij")
        update.localizedCallerName = PushRegistration.isCallPayload(payload) ? "Incoming call" : "Miisiij"
        update.hasVideo = false
        pushPlaceholders[uuid] = Date()
        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] _ in
            Task { @MainActor in
                completion()
                guard let self else { return }
                if self.model.host == nil { await self.model.start() }
                self.model.sync?.wake()
                try? await Task.sleep(for: .seconds(8))
                if self.pushPlaceholders[uuid] != nil {
                    self.pushPlaceholders[uuid] = nil
                    self.provider.reportCall(with: uuid, endedAt: Date(), reason: .unanswered)
                }
            }
        }
    }
}

// MARK: - CallKit

extension CallManager: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            if let session { Task { await self.performEnd(session); self.finish(session, outcome: "reset", problem: "iOS reset its call service, so the call ended.") } }
            ringing.removeAll()
            pushPlaceholders.removeAll()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        nonisolated(unsafe) let action = action
        MainActor.assumeIsolated {
            guard let session, session.uuid == action.callUUID else { action.fail(); return }
            Task {
                // Fulfil once the category is set; CallKit then activates the session.
                await self.performStart(session: session, conversationID: session.convID, video: action.isVideo,
                                        fulfill: { action.fulfill() })
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        nonisolated(unsafe) let action = action
        MainActor.assumeIsolated {
            guard ringing[action.callUUID] != nil else { action.fail(); return }
            Task { await self.performAnswer(uuid: action.callUUID, beforeConnect: { action.fulfill() }) }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        nonisolated(unsafe) let action = action
        MainActor.assumeIsolated {
            session?.recorder.event("CallKit asked to end the call")
            if let session, session.uuid == action.callUUID {
                ringing[action.callUUID] = nil
                prepareTasks.removeValue(forKey: action.callUUID)?.cancel()
                Task {
                    await self.performEnd(session)
                    action.fulfill()
                    self.finish(session, outcome: "hangup", problem: nil)
                }
            } else if let call = ringing[action.callUUID] {
                // Declined from the system ringing screen.
                ringing[action.callUUID] = nil
                Task {
                    try? await self.model.host?.run("call.end", ["call_id": call.callID])
                    action.fulfill()
                }
            } else {
                pushPlaceholders[action.callUUID] = nil
                action.fulfill()
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        nonisolated(unsafe) let action = action
        MainActor.assumeIsolated {
            guard let session, session.uuid == action.callUUID else { action.fail(); return }
            Task {
                await session.applyMute(action.isMuted)
                action.fulfill()
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        nonisolated(unsafe) let action = action
        MainActor.assumeIsolated {
            guard let session, session.uuid == action.callUUID else { action.fail(); return }
            Task {
                await session.applyHold(action.isOnHold)
                action.fulfill()
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        let uptime = ProcessInfo.processInfo.systemUptime
        MainActor.assumeIsolated {
            guard let session else { return }
            session.recorder.audioStep("callkit didActivate", atUptime: uptime)
            model.sync?.setKeepAlive(true, reason: "call")
            Task {
                // Route first, then let the engine start: audio only ever starts inside an
                // activated session.
                await self.audio.callAudioActivated()
                session.recorder.audio(profile: self.audio.call.profile, decision: self.audio.call.decision?.reason)
                self.enableEngine(session)
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            session?.recorder.audioStep("callkit didDeactivate")
            disableEngine(session)
            audio.callAudioDeactivated()
        }
    }

    nonisolated func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        let kind = String(describing: type(of: action))
        MainActor.assumeIsolated {
            session?.recorder.error("CallKit timed out performing \(kind)")
        }
    }
}

extension CallManager {
    /// CXStartCallAction's work, fulfilling the action as soon as the category is set.
    fileprivate func performStart(session: CallSession, conversationID: String, video: Bool, fulfill: @escaping () -> Void) async {
        guard let host = model.host else { fulfill(); return }
        session.markAccepted()
        let profile = CallAudioPreference.profile
        await audio.prepareForCall(profile: profile, video: video)
        session.recorder.audioStep("category set without activation")
        session.recorder.audio(profile: profile, decision: nil)
        fulfill()
        provider.reportOutgoingCall(with: session.uuid, startedConnectingAt: Date())
        let view: CallView
        do {
            view = try await host.call("call.start", ["conv_id": conversationID, "video": video], as: CallView.self)
            session.adopt(callID: view.callID)
        } catch {
            endFromApp(session, problem: (error as? EngineError)?.sentence ?? error.localizedDescription)
            return
        }
        await connect(session, view: view)
        if session.phase.isLive { provider.reportOutgoingCall(with: session.uuid, connectedAt: Date()) }
    }
}

// MARK: - PushKit

extension CallManager: PKPushRegistryDelegate {
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        let token = pushCredentials.token
        MainActor.assumeIsolated { receivedVoIPToken(token) }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                                  for type: PKPushType, completion: @escaping () -> Void) {
        nonisolated(unsafe) let dictionary = payload.dictionaryPayload
        nonisolated(unsafe) let completion = completion
        MainActor.assumeIsolated { receivedVoIPPush(dictionary, completion: completion) }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {}
}

/// Pure push helpers, unit-tested.
enum PushRegistration {
    static var environment: String {
        #if DEBUG
        return "development"
        #else
        return "production"
        #endif
    }

    /// APNs tokens are sent to the server as lowercase hex.
    static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    static func arguments(voipToken: Data, bundleID: String, environment: String) -> Args {
        ["platform": "ios", "environment": environment, "apns_voip_token": hex(voipToken), "bundle_id": bundleID]
    }

    /// The server's call push is exactly `{"miisiij":"call"}`.
    static func isCallPayload(_ payload: [AnyHashable: Any]) -> Bool {
        (payload["miisiij"] as? String) == "call"
    }
}

/// Sits first in LiveKit's audio-engine observer chain and timestamps the engine's steps, so the
/// diagnostics record shows that the engine started only after CallKit activated the session.
final class CallEngineObserver: AudioEngineObserver, @unchecked Sendable {
    var next: (any AudioEngineObserver)?
    var onStep: (@Sendable (String, TimeInterval) -> Void)?

    func engineWillEnable(_ engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        onStep?("engine willEnable", ProcessInfo.processInfo.systemUptime)
        return next?.engineWillEnable(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0
    }

    func engineWillStart(_ engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        onStep?("engine willStart", ProcessInfo.processInfo.systemUptime)
        return next?.engineWillStart(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0
    }

    func engineDidStop(_ engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        onStep?("engine didStop", ProcessInfo.processInfo.systemUptime)
        return next?.engineDidStop(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0
    }
}
