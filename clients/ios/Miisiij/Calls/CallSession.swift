import AVFoundation
import Foundation
import LiveKit
import Network
import Observation
import UIKit

/// One person on the call screen.
struct CallParticipant: Identifiable, Equatable {
    var id: String { identity }
    var identity: String
    var userID: String
    var name: String
    /// Whether this LiveKit participant's user is a member of the conversation. Others are shown as
    /// an unknown participant and their media is never shown.
    var isMember: Bool
    var audioMuted: Bool
    var hasAudio: Bool
    var isSpeaking: Bool
    var videoTrack: VideoTrack?
    /// Media is shown only once its frames decrypt.
    var videoDecrypts: Bool
    var audioDecrypts: Bool
    var decryptFailures: Int
    var heartbeat: Heartbeat?
    var heartbeatAt: Date?

    static func == (lhs: CallParticipant, rhs: CallParticipant) -> Bool {
        lhs.identity == rhs.identity && lhs.name == rhs.name && lhs.isMember == rhs.isMember
            && lhs.audioMuted == rhs.audioMuted && lhs.hasAudio == rhs.hasAudio && lhs.isSpeaking == rhs.isSpeaking
            && lhs.videoTrack === rhs.videoTrack && lhs.videoDecrypts == rhs.videoDecrypts
            && lhs.audioDecrypts == rhs.audioDecrypts && lhs.decryptFailures == rhs.decryptFailures
            && lhs.heartbeat == rhs.heartbeat && lhs.heartbeatAt == rhs.heartbeatAt
    }
}

/// A short line on the call screen saying what just happened.
struct CallNotice: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var at = Date()
    var isProblem = false
}

/// One call: the LiveKit room with end-to-end encryption required, the microphone first and the
/// camera second, the 2-second health and heartbeat loop, and the state the call screen shows.
@MainActor
@Observable
final class CallSession {
    enum Phase: Equatable {
        /// Incoming, not answered yet.
        case ringing
        /// Outgoing, waiting for the other side.
        case calling
        case connecting
        /// Connected to the room, confirming encryption. Not shown as connected yet.
        case securing
        case connected
        case reconnecting
        case ended(String)

        var isEnded: Bool {
            if case .ended = self { return true }
            return false
        }

        var isLive: Bool {
            switch self {
            case .connected, .reconnecting: return true
            default: return false
            }
        }
    }

    enum Direction: String, Codable { case outgoing, incoming }

    let uuid: UUID
    private(set) var callID: String
    let convID: String
    let title: String
    let isGroup: Bool
    let direction: Direction
    let memberNames: [String: String]
    private(set) var video: Bool
    var phase: Phase
    private(set) var e2eeVerified = false
    private(set) var e2eeProblem: String?
    private(set) var connectedAt: Date?
    private(set) var micMutedByYou = false
    private(set) var onHold = false
    private(set) var cameraOn = false
    private(set) var cameraFront = true
    private(set) var screenSharing = false
    private(set) var participants: [CallParticipant] = []
    private(set) var activeSpeaker: String?
    private(set) var figures = CallHealthFigures()
    private(set) var micState: LocalMicState = .on
    private(set) var hearing: HearingVerdict = .fine
    private(set) var notices: [CallNotice] = []
    private(set) var reconnectCount = 0
    private(set) var localVideoTrack: LocalVideoTrack?
    private(set) var firstAudioAt: Date?
    private(set) var firstVideoAt: Date?
    private(set) var acceptedAt: Date?
    var showHealthPanel = false
    /// Voice protection: 0 is off, 1 to 3 trade video for voice (see VoiceProtection).
    private(set) var protectionLevel = 0
    /// Debug builds' sample call (screenshots): shows a still picture in place of remote video.
    /// Always false in a real call.
    private(set) var debugSampleVideo = false
    /// Debug builds' sample call: a fixed level for the rings. Nil in a real call.
    @ObservationIgnored private(set) var debugSampleLevel: Float?
    /// Debug builds' sample call: no room, no engine, nothing sent.
    @ObservationIgnored private(set) var isDebugSample = false
    private(set) var localCameraPausedByProtection = false

    @ObservationIgnored private(set) var room: Room?
    @ObservationIgnored private var keyProvider: BaseKeyProvider?
    @ObservationIgnored private var currentKeyIndex = -1
    @ObservationIgnored private var identity: String?
    @ObservationIgnored private let energy = EnergyMeter()
    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var previousSample: StatsSample?
    @ObservationIgnored private var sentPacketHistory: [(at: TimeInterval, packets: UInt64)] = []
    @ObservationIgnored private var remoteEnergy: [String: EnergyWatch] = [:]
    @ObservationIgnored private var delegateBridge: RoomBridge?
    @ObservationIgnored private var ended = false
    @ObservationIgnored private var roomReady = false
    @ObservationIgnored private var peerGoneTask: Task<Void, Never>?
    @ObservationIgnored private var live = false
    @ObservationIgnored private var answered = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathSignature: String?
    @ObservationIgnored private var protectionSamples: [ProtectionSample] = []
    @ObservationIgnored private var protectionChangedAt: TimeInterval?
    @ObservationIgnored private var protectionBusy = false
    @ObservationIgnored private var cameraReducedByProtection = false
    @ObservationIgnored private var lastRouteChangeSeen: Date?
    @ObservationIgnored private var lastSpokenHearing: String?
    @ObservationIgnored private var e2eeDeadline: Task<Void, Never>?
    @ObservationIgnored private var memberMediaEverDecrypted = false
    @ObservationIgnored let recorder: CallRecorder
    @ObservationIgnored private weak var audio: AudioRouteManager?

    /// Called when the room ends by itself (disconnected for good, encryption failure).
    @ObservationIgnored var onFailed: ((String) -> Void)?
    /// Called when a participant left a group call; the manager decides who rotates the key.
    @ObservationIgnored var onParticipantLeft: (() -> Void)?
    /// Asks the manager to change the mute state through CallKit, so the system UI agrees.
    @ObservationIgnored var requestMute: ((Bool) -> Void)?
    /// Every 30 seconds, the record so far, so it survives the app being closed mid-call.
    @ObservationIgnored var onCheckpoint: ((CallDiagnosticsRecord) -> Void)?
    @ObservationIgnored private var tickCount = 0

    init(uuid: UUID, callID: String, convID: String, title: String, isGroup: Bool, direction: Direction,
         video: Bool, memberNames: [String: String], audio: AudioRouteManager) {
        self.uuid = uuid
        self.callID = callID
        self.convID = convID
        self.title = title
        self.isGroup = isGroup
        self.direction = direction
        self.video = video
        self.memberNames = memberNames
        self.audio = audio
        phase = direction == .incoming ? .ringing : .calling
        recorder = CallRecorder(direction: direction.rawValue, video: video, group: isGroup)
    }

    // MARK: Connecting

    /// Connects and goes live: the caller's path, and the plain answer path.
    func connect(_ view: CallView) async throws {
        try await connectRoom(view)
        try await goLive()
    }

    /// Connects to the room with the engine's call view and confirms encryption, but publishes
    /// nothing. Call audio stays off until CallKit activates the session. Used on its own while an
    /// incoming call is still ringing ("Answering fast" in docs/ENGINE_API.md): a device never
    /// publishes before the person accepts.
    func connectRoom(_ view: CallView) async throws {
        guard let urlString = view.url, let token = view.token, let identity = view.identity else {
            throw EngineError.host("The server did not send what the call needs to connect.")
        }
        guard Self.isAllowedCallURL(urlString) else {
            throw EngineError.host("The call server address is not secure, so the call was not connected.")
        }
        guard !view.key.isEmpty else {
            throw EngineError.host("The call has no encryption key, so it was not connected.")
        }
        self.identity = identity
        callID = view.callID
        recorder.mark("connect started")
        if phase != .ringing { phase = .connecting }

        // The shared key is the engine's key text, passed as a string exactly as the web client
        // passes it to ExternalE2EEKeyProvider.setKey(string). Default ratchet salt and derivation.
        let keyProvider = BaseKeyProvider(options: KeyProviderOptions(sharedKey: true))
        keyProvider.setKey(key: view.key, index: Int32(view.keyIndex))
        currentKeyIndex = view.keyIndex
        self.keyProvider = keyProvider

        let roomOptions = RoomOptions(
            defaultCameraCaptureOptions: CameraCaptureOptions(position: .front, dimensions: .h720_169, fps: 30),
            defaultScreenShareCaptureOptions: ScreenShareCaptureOptions(useBroadcastExtension: false),
            defaultAudioCaptureOptions: AudioCaptureOptions(echoCancellation: true, autoGainControl: true,
                                                            noiseSuppression: true, highpassFilter: true),
            defaultVideoPublishOptions: VideoPublishOptions(simulcast: true, degradationPreference: .maintainFramerate),
            // Opus DTX and RED on; audio gets the high bitrate and network priority, so when the
            // network degrades WebRTC cuts video first and keeps the voice.
            defaultAudioPublishOptions: AudioPublishOptions(
                encoding: AudioEncoding(maxBitrate: 32_000, bitratePriority: .high, networkPriority: .high),
                dtx: true, red: true),
            // Adaptive stream is off: the SDK refuses per-track quality settings while it is on,
            // and voice protection needs them (see VoiceProtection). Dynacast stays on.
            adaptiveStream: false,
            dynacast: true,
            encryptionOptions: EncryptionOptions(keyProvider: keyProvider, encryptionType: .gcm),
            reportRemoteTrackStatistics: true,
            singlePeerConnection: false)
        let connectOptions = ConnectOptions(autoSubscribe: true, isDscpEnabled: true, enableMicrophone: false)

        let bridge = RoomBridge(session: self)
        delegateBridge = bridge
        let room = Room(delegate: bridge, connectOptions: connectOptions, roomOptions: roomOptions)
        self.room = room
        AudioManager.shared.add(localAudioRenderer: energy)

        try await room.connect(url: urlString, token: token)
        recorder.mark("room connected")
        if phase != .ringing { phase = .securing }

        // Encryption must be on before anything is published or shown as connected.
        guard let manager = room.e2eeManager, manager.frameEncryptionType == .gcm else {
            await failEncryption("The call server connected, but end-to-end encryption could not be turned on. The call was not connected.")
            throw EngineError.host("End-to-end encryption could not be turned on.")
        }
        roomReady = true
        startWatchingNetwork()
    }

    /// Publishes the microphone first, then the camera, and starts the 2-second loop. For an incoming
    /// call this runs only after the person accepted.
    func goLive() async throws {
        guard let room, roomReady, !live else { return }
        live = true
        if phase == .ringing { phase = .securing }
        do {
            let publication = try await room.localParticipant.setMicrophone(enabled: !micMutedByYou)
            if let publication, publication.encryptionType != .gcm {
                await failEncryption("The microphone could not be published with end-to-end encryption. The call was not connected.")
                throw EngineError.host("The microphone track is not encrypted.")
            }
            recorder.mark("microphone published")
        } catch let error as EngineError {
            throw error
        } catch {
            note("Your microphone could not be started: \(error.localizedDescription). The call stays open.", problem: true)
            recorder.error("microphone publish failed")
        }
        e2eeVerified = true
        recorder.e2eeVerified()
        if direction == .outgoing, !answered {
            // The caller waits for the engine's `phase: "active"`, not for someone to appear.
            phase = .calling
        } else {
            becomeConnected()
        }
        if video { await setCamera(true) }
        startTicking()
        refreshParticipants()
    }

    /// The engine says the call is active (the other side accepted).
    func markAnswered() {
        answered = true
        if live, phase == .calling || phase == .connecting || phase == .securing { becomeConnected() }
    }

    private func becomeConnected() {
        phase = .connected
        if connectedAt == nil {
            connectedAt = Date()
            recorder.mark("connected")
        }
    }

    var isPrepared: Bool { roomReady && !live }

    /// Whether any media from a member really arrived and decrypted. Sent to `call.end` as
    /// `connected`, so a call that was accepted but never carried sound is logged as failed.
    var mediaFlowed: Bool {
        CallMedia.flowed(firstAudio: firstAudioAt, firstVideo: firstVideoAt,
                         memberMediaDecrypted: memberMediaEverDecrypted)
    }

    /// Leaves a prepared room without ending the call, when preparing failed half way.
    func dropRoom() async {
        let room = self.room
        self.room = nil
        roomReady = false
        pathMonitor?.cancel()
        pathMonitor = nil
        AudioManager.shared.remove(localAudioRenderer: energy)
        await room?.disconnect()
    }

    private func failEncryption(_ sentence: String) async {
        e2eeProblem = sentence
        recorder.error("encryption not confirmed")
        await room?.disconnect()
        room = nil
    }

    nonisolated static func isAllowedCallURL(_ text: String) -> Bool {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), url.host != nil else { return false }
        if scheme == "wss" || scheme == "https" { return true }
        #if DEBUG
        return scheme == "ws" || scheme == "http"
        #else
        return false
        #endif
    }

    /// A newer key from the engine (`call_updated` or `call.rotate_key`).
    func updateKey(_ view: CallView) {
        guard view.keyIndex > currentKeyIndex, !view.key.isEmpty, let keyProvider else { return }
        keyProvider.setKey(key: view.key, index: Int32(view.keyIndex))
        currentKeyIndex = view.keyIndex
        recorder.event("media key rotated to index \(view.keyIndex)")
    }

    /// The engine's id for this call, as soon as `call.start` returns.
    func adopt(callID: String) {
        if self.callID.isEmpty { self.callID = callID }
    }

    func markAccepted() {
        acceptedAt = acceptedAt ?? Date()
        if direction == .incoming { answered = true }
        recorder.accepted()
        if phase == .ringing { phase = .connecting }
    }

    // MARK: Controls

    /// Called from CallKit's mute action, so the system call UI and this screen always agree.
    func applyMute(_ muted: Bool) async {
        micMutedByYou = muted
        guard let room else { return }
        do {
            try await room.localParticipant.setMicrophone(enabled: !muted && !onHold)
        } catch {
            note("Could not \(muted ? "mute" : "unmute") the microphone: \(error.localizedDescription).", problem: true)
        }
        tick()
    }

    func applyHold(_ held: Bool) async {
        onHold = held
        if let room {
            _ = try? await room.localParticipant.setMicrophone(enabled: !held && !micMutedByYou)
        }
        note(held ? "The call is on hold." : "The call is back from hold.")
    }

    func setCamera(_ on: Bool) async {
        guard let room else { return }
        do {
            let publication = try await room.localParticipant.setCamera(enabled: on)
            cameraOn = on
            if on { video = true }
            localVideoTrack = on ? publication?.track as? LocalVideoTrack : nil
            if on, let publication, publication.encryptionType != .gcm {
                // Never send unencrypted video.
                _ = try? await room.localParticipant.setCamera(enabled: false)
                cameraOn = false
                localVideoTrack = nil
                note("The camera could not be encrypted, so it was turned off.", problem: true)
            } else if on {
                firstVideoSent()
            }
        } catch {
            cameraOn = false
            localVideoTrack = nil
            note("The camera could not start: \(error.localizedDescription). Voice continues.", problem: true)
            recorder.error("camera failed")
        }
    }

    func flipCamera() async {
        guard let capturer = localVideoTrack?.capturer as? CameraCapturer else { return }
        do {
            _ = try await capturer.switchCameraPosition()
            cameraFront.toggle()
        } catch {
            note("Could not switch cameras: \(error.localizedDescription).", problem: true)
        }
    }

    func setScreenShare(_ on: Bool) async {
        guard let room else { return }
        do {
            let publication = try await room.localParticipant.setScreenShare(enabled: on)
            if on, let publication, publication.encryptionType != .gcm {
                _ = try? await room.localParticipant.setScreenShare(enabled: false)
                screenSharing = false
                note("Screen sharing could not be encrypted, so it was stopped.", problem: true)
                return
            }
            screenSharing = on
            note(on ? "You are sharing what Miisiij shows. Other apps are not shared." : "You stopped sharing your screen.")
        } catch {
            screenSharing = false
            note("Screen sharing could not start: \(error.localizedDescription).", problem: true)
        }
    }

    /// Republishes only the microphone track, when it ended or the other side gets nothing.
    func restartMicrophone() async {
        guard let room else { return }
        note("Restarting your microphone. The call stays open.")
        recorder.event("microphone republished")
        if let publication = room.localParticipant.localAudioTracks.first {
            try? await room.localParticipant.unpublish(publication: publication)
        }
        do {
            try await room.localParticipant.setMicrophone(enabled: !micMutedByYou && !onHold)
            note("Your microphone was restarted.")
        } catch {
            note("Your microphone could not be restarted: \(error.localizedDescription).", problem: true)
        }
    }

    /// Republishes only the camera track.
    func restartCamera() async {
        guard let room, cameraOn else { return }
        if let publication = room.localParticipant.localVideoTracks.first(where: { $0.source == .camera }) {
            try? await room.localParticipant.unpublish(publication: publication)
        }
        await setCamera(true)
    }

    func disconnect() async {
        guard !ended else { return }
        ended = true
        stopTicking()
        pathMonitor?.cancel()
        pathMonitor = nil
        e2eeDeadline?.cancel()
        AudioManager.shared.remove(localAudioRenderer: energy)
        recorder.mark("disconnected")
        let room = self.room
        self.room = nil
        await room?.disconnect()
        localVideoTrack = nil
        participants = []
    }

    // MARK: Room events (from RoomBridge, on the main actor)

    fileprivate func roomReconnecting() {
        guard phase.isLive || phase == .securing else { return }
        phase = .reconnecting
        reconnectCount += 1
        recorder.reconnect("reconnecting")
        note("Reconnecting. The call stays open.")
    }

    fileprivate func roomReconnected() {
        guard phase == .reconnecting else { return }
        phase = .connected
        recorder.reconnect("reconnected")
        note("Reconnected.")
    }

    fileprivate func roomDisconnected(_ error: LiveKitError?) {
        guard !ended, room != nil else { return }
        let sentence = error.map { "The call connection closed: \($0.localizedDescription)." } ?? "The call connection closed."
        recorder.error("room disconnected")
        onFailed?(sentence)
    }

    fileprivate func participantLeft() {
        refreshParticipants()
        if isGroup {
            onParticipantLeft?()
        } else if participants.isEmpty, phase.isLive {
            // A one-to-one call whose other side vanished without hanging up (app closed, phone
            // off). Wait 30 seconds for them to come back, then end the call and say why.
            note("\(title) dropped out of the call. Waiting for them to come back.", problem: true)
            recorder.event("the other side left the room without hanging up")
            peerGoneTask?.cancel()
            peerGoneTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled, self.participants.isEmpty, !self.ended else { return }
                self.onFailed?("The connection to \(self.title) was lost, so the call ended.")
            }
        }
    }

    fileprivate func e2eeStateChanged(publicationSid: String, state: E2EEState) {
        guard let room else { return }
        let failed = state == .decryption_failed || state == .missing_key || state == .internal_error
        if room.localParticipant.trackPublications.values.contains(where: { $0.sid.stringValue == publicationSid }) {
            if state == .encryption_failed || state == .internal_error {
                note("Your audio could not be encrypted. Nothing unencrypted was sent.", problem: true)
                recorder.error("local encryption failed")
            }
            return
        }
        for (_, participant) in room.remoteParticipants {
            guard let publication = participant.trackPublications.values.first(where: { $0.sid.stringValue == publicationSid }),
                  let identity = participant.identity?.stringValue,
                  let index = participants.firstIndex(where: { $0.identity == identity }) else { continue }
            if publication.kind == .video {
                participants[index].videoDecrypts = state == .ok || state == .key_ratcheted
            } else {
                participants[index].audioDecrypts = state == .ok || state == .key_ratcheted
            }
            if participants[index].isMember, state == .ok || state == .key_ratcheted { memberMediaEverDecrypted = true }
            if failed {
                participants[index].decryptFailures += 1
                recorder.decryptFailure()
                note("\(participants[index].name)'s \(publication.kind == .video ? "video" : "audio") could not be decrypted.", problem: true)
            }
        }
    }

    fileprivate func receivedData(_ data: Data, topic: String, from identity: String?) {
        guard topic == Heartbeat.topic, let identity, let beat = Heartbeat.decode(data),
              let index = participants.firstIndex(where: { $0.identity == identity }) else { return }
        participants[index].heartbeat = beat
        participants[index].heartbeatAt = Date()
    }

    fileprivate func speakersChanged(_ identities: [String]) {
        activeSpeaker = identities.first { $0 != identity }
        refreshParticipants()
    }

    fileprivate func refreshParticipants() {
        guard let room else { return }
        if !room.remoteParticipants.isEmpty { peerGoneTask?.cancel(); peerGoneTask = nil }
        var list: [CallParticipant] = []
        for (_, remote) in room.remoteParticipants {
            guard let identity = remote.identity?.stringValue else { continue }
            let userID = String(identity.split(separator: ":").first ?? "")
            let existing = participants.first { $0.identity == identity }
            let isMember = memberNames[userID] != nil
            let audioPublication = remote.audioTracks.first
            let videoPublication = remote.videoTracks.first { $0.source == .screenShareVideo }
                ?? remote.videoTracks.first { $0.source == .camera }
            let videoTrack = (videoPublication?.isMuted == false) ? videoPublication?.track as? VideoTrack : nil
            list.append(CallParticipant(
                identity: identity, userID: userID,
                name: isMember ? (memberNames[userID] ?? "Someone") : "Unknown participant",
                isMember: isMember,
                audioMuted: audioPublication?.isMuted ?? true,
                hasAudio: audioPublication?.track != nil,
                isSpeaking: remote.isSpeaking,
                videoTrack: isMember ? videoTrack : nil,
                videoDecrypts: existing?.videoDecrypts ?? false,
                audioDecrypts: existing?.audioDecrypts ?? false,
                decryptFailures: existing?.decryptFailures ?? 0,
                heartbeat: existing?.heartbeat,
                heartbeatAt: existing?.heartbeatAt))
        }
        list.sort { $0.identity < $1.identity }
        if list != participants { participants = list }
    }

    /// All identities in the room including mine, for deciding who rotates the key.
    func roomIdentities() -> [String] {
        guard let room else { return [] }
        var ids = room.remoteParticipants.values.compactMap { $0.identity?.stringValue }
        if let identity { ids.append(identity) }
        return ids
    }

    var myIdentity: String? { identity }

    /// How loud the other people are right now, 0 to 1, as LiveKit measures it from the server's
    /// speaker updates. Read by the call screen's rings a few times a second.
    func remoteAudioLevel() -> Float {
        if let debugSampleLevel { return debugSampleLevel }
        guard let room else { return 0 }
        var loudest: Float = 0
        for participant in room.remoteParticipants.values {
            loudest = max(loudest, participant.audioLevel)
        }
        return loudest
    }

    #if DEBUG
    /// Debug builds only: turns this session into a healthy sample call for screenshots, with no
    /// room, no engine call and no microphone. Never reachable in Release.
    func applyDebugSample(ringing: Bool, video: Bool, connectedSecondsAgo: Int, level: Float,
                          remote: [(userID: String, name: String)]) {
        isDebugSample = true
        debugSampleVideo = video && !ringing
        debugSampleLevel = level
        if ringing {
            phase = .ringing
            return
        }
        phase = .connected
        e2eeVerified = true
        connectedAt = Date().addingTimeInterval(-TimeInterval(connectedSecondsAgo))
        micState = .on
        hearing = .fine
        cameraOn = video
        var health = CallHealthFigures()
        health.quality = .excellent
        figures = health
        participants = remote.map { person in
            CallParticipant(identity: "\(person.userID):sample", userID: person.userID, name: person.name, isMember: true,
                            audioMuted: false, hasAudio: true, isSpeaking: false, videoTrack: nil,
                            videoDecrypts: video, audioDecrypts: true, decryptFailures: 0,
                            heartbeat: nil, heartbeatAt: nil)
        }
    }
    #endif

    // MARK: The 2-second loop

    private func startTicking() {
        stopTicking()
        let timer = Timer(timeInterval: Heartbeat.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
        tick()
    }

    private func stopTicking() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    func tick() {
        guard let room, !ended else { return }
        refreshParticipants()
        let now = ProcessInfo.processInfo.systemUptime
        let sample = collectSample(room: room, now: now)
        figures = StatsDeriver.figures(previous: previousSample, current: sample, reconnecting: phase == .reconnecting)
        previousSample = sample

        sentPacketHistory.append((now, sample.audioPacketsSent))
        sentPacketHistory.removeAll { now - $0.at > 6.5 }
        let sending: Bool = {
            guard let first = sentPacketHistory.first, now - first.at >= 3.5 else { return true }
            return sample.audioPacketsSent > first.packets
        }()

        micState = currentMicState(room: room)
        let remotes = participants.filter(\.isMember).map { participant in
            RemoteHearing(name: participant.name, heartbeat: participant.heartbeat,
                          heartbeatAge: participant.heartbeatAt.map { Date().timeIntervalSince($0) })
        }
        hearing = HearingDecider.decide(HearingInput(mic: micState, connected: phase == .connected,
                                                     reconnecting: phase == .reconnecting,
                                                     sendingPackets: sending || micState != .on, remotes: remotes))
        sendHeartbeats(room: room, now: now)
        noteRouteChangeIfAny()
        protect(sample: sample, now: now)
        tickCount += 1
        if tickCount % 15 == 0 { onCheckpoint?(recorder.snapshot()) }
        recorder.sample(figures: figures, mic: micState.report.rawValue, hearing: hearingCode, at: now)
        #if DEBUG
        DebugCallDiag.write(session: self, sample: sample)
        #endif
    }

    private var hearingCode: String? {
        switch hearing {
        case .fine: return nil
        case .cannotHear(_, let fix): return "cannot_hear:" + (fix?.rawValue ?? "none") + ":" + micState.report.rawValue
        }
    }

    private func currentMicState(room: Room) -> LocalMicState {
        if AVAudioApplication.shared.recordPermission == .denied { return .noPermission }
        if micMutedByYou || onHold { return .mutedByYou }
        if AVAudioApplication.shared.isInputMuted { return .mutedBySystem("The app's microphone input is muted.") }
        if let audio, let callAudio = Optional(audio.call) {
            if callAudio.interrupted {
                return .mutedBySystem(callAudio.lastInterruption ?? "Another call or app interrupted the audio.")
            }
            if callAudio.phase == .deactivated {
                return .mutedBySystem("iOS has not handed the call its audio.")
            }
            if callAudio.phase == .prepared, let connectedAt, Date().timeIntervalSince(connectedAt) > 4 {
                return .mutedBySystem("iOS has not handed the call its audio yet.")
            }
        }
        guard let publication = room.localParticipant.localAudioTracks.first,
              let track = publication.track, track.trackState != .stopped else { return .notSending }
        let reading = energy.read()
        guard let connectedAt else { return .on }
        let since = Date().timeIntervalSince(connectedAt)
        if reading.buffers == 0 {
            return since >= 3 ? .silent(seconds: Int(since)) : .on
        }
        if let gap = reading.secondsSinceBuffer, gap >= 3 { return .silent(seconds: Int(gap)) }
        if let zero = reading.secondsSinceNonZero, zero >= 3 { return .silent(seconds: Int(zero)) }
        if reading.secondsSinceNonZero == nil, since >= 3 { return .silent(seconds: Int(since)) }
        return .on
    }

    private func sendHeartbeats(room: Room, now: TimeInterval) {
        let mic = micState.report
        for participant in participants {
            let watch = remoteEnergy[participant.identity] ?? EnergyWatch(startedAt: now)
            let beat = Heartbeat(rxAudioAgeMs: watch.ageMs(at: now), mic: mic)
            let options = DataPublishOptions(destinationIdentities: [Participant.Identity(from: participant.identity)],
                                             topic: Heartbeat.topic, reliable: false)
            Task { try? await room.localParticipant.publish(data: beat.encoded(), options: options) }
        }
    }

    private func noteRouteChangeIfAny() {
        guard let change = audio?.call.lastRouteChange, change.at != lastRouteChangeSeen else { return }
        lastRouteChangeSeen = change.at
        recorder.routeChange(change)
        if let sentence = change.sentence { note(sentence) }
    }

    private func firstVideoSent() {}

    private func collectSample(room: Room, now: TimeInterval) -> StatsSample {
        var sample = StatsSample(at: now)
        var anyStats: TrackStatistics?
        if let local = room.localParticipant.localAudioTracks.first?.track, let stats = local.statistics {
            anyStats = stats
            for out in stats.outboundRtpStream {
                sample.audioPacketsSent &+= out.packetsSent ?? 0
                sample.audioBytesSent &+= out.bytesSent ?? 0
            }
            sample.outboundFractionLost = stats.remoteInboundRtpStream.first?.fractionLost
            if let codec = stats.codec.first?.mimeType { sample.audioCodec = Self.codecName(codec) }
        }
        for publication in room.localParticipant.localVideoTracks {
            guard let stats = publication.track?.statistics else { continue }
            anyStats = anyStats ?? stats
            for out in stats.outboundRtpStream {
                sample.videoBytesSent &+= out.bytesSent ?? 0
                if out.qualityLimitationReason == .bandwidth { sample.outboundLimitedByBandwidth = true }
            }
        }
        for (_, remote) in room.remoteParticipants {
            guard let identity = remote.identity?.stringValue else { continue }
            var watch = remoteEnergy[identity] ?? EnergyWatch(startedAt: now)
            for publication in remote.audioTracks {
                guard let stats = publication.track?.statistics else { continue }
                anyStats = anyStats ?? stats
                for inbound in stats.inboundRtpStream {
                    sample.audioPacketsReceived &+= inbound.packetsReceived ?? 0
                    sample.audioPacketsLost += inbound.packetsLost ?? 0
                    sample.audioBytesReceived &+= inbound.bytesReceived ?? 0
                    sample.audioConcealedSamples &+= inbound.concealedSamples ?? 0
                    sample.audioTotalSamplesReceived &+= inbound.totalSamplesReceived ?? 0
                    let energy = inbound.totalAudioEnergy ?? 0
                    sample.audioTotalEnergyReceived += energy
                    watch.ingest(totalEnergy: energy, at: now)
                    if let jitter = inbound.jitter { sample.audioJitter = max(sample.audioJitter ?? 0, jitter) }
                    if energy > 0, firstAudioAt == nil {
                        firstAudioAt = Date()
                        recorder.firstAudio()
                    }
                }
                if sample.audioCodec == nil, let codec = stats.codec.first?.mimeType { sample.audioCodec = Self.codecName(codec) }
            }
            remoteEnergy[identity] = watch
            for publication in remote.videoTracks {
                guard let stats = publication.track?.statistics else { continue }
                for inbound in stats.inboundRtpStream {
                    sample.videoPacketsReceived &+= inbound.packetsReceived ?? 0
                    sample.videoPacketsLost += inbound.packetsLost ?? 0
                    sample.videoBytesReceived &+= inbound.bytesReceived ?? 0
                    sample.videoFramesDecoded &+= UInt64(inbound.framesDecoded ?? 0)
                    sample.videoFreezeCount &+= UInt64(inbound.freezeCount ?? 0)
                    if let w = inbound.frameWidth { sample.videoWidth = Int(w) }
                    if let h = inbound.frameHeight { sample.videoHeight = Int(h) }
                    if let fps = inbound.framesPerSecond { sample.videoFPS = fps }
                    if (inbound.framesDecoded ?? 0) > 0, firstVideoAt == nil {
                        firstVideoAt = Date()
                        recorder.firstVideo()
                    }
                }
                if let codec = stats.codec.first(where: { $0.mimeType?.hasPrefix("video/") == true })?.mimeType {
                    sample.videoCodec = Self.codecName(codec)
                }
            }
        }
        if let stats = anyStats {
            let pair = stats.iceCandidatePair.first { $0.nominated == true } ?? stats.iceCandidatePair.first
            sample.availableOutgoingBitrate = pair?.availableOutgoingBitrate
            sample.roundTripTime = pair?.currentRoundTripTime
                ?? stats.remoteInboundRtpStream.first?.roundTripTime
            sample.candidateType = stats.localIceCandidate?.candidateType?.rawValue
            sample.candidateProtocol = stats.localIceCandidate?.protocol
        }
        return sample
    }

    private static func codecName(_ mime: String) -> String {
        let name = mime.split(separator: "/").last.map(String.init) ?? mime
        return name.lowercased() == "opus" ? "Opus" : name.uppercased()
    }

    // MARK: Voice protection

    private func protect(sample: StatsSample, now: TimeInterval) {
        guard phase == .connected, !protectionBusy else { return }
        protectionSamples.append(ProtectionSample(at: now, roundTripMs: figures.roundTripMs,
                                                  concealedPercent: figures.concealedPercent,
                                                  lossOutPercent: figures.lossOutPercent,
                                                  availableOutKbps: sample.availableOutgoingBitrate.map { Int($0 / 1000) }))
        protectionSamples.removeAll { now - $0.at > 16 }
        let decision = VoiceProtection.decide(samples: protectionSamples, level: protectionLevel,
                                              lastChangeAt: protectionChangedAt, now: now)
        if protectionLevel > 0 { applyIncomingVideoLimits() }
        guard decision != .hold else { return }
        protectionBusy = true
        protectionChangedAt = now
        let uplink = VoiceProtection.uplinkIsTheProblem(protectionSamples)
        Task {
            if decision == .stepUp {
                await stepUp(to: protectionLevel + 1, uplinkIsTheProblem: uplink)
            } else {
                await stepDown(from: protectionLevel)
            }
            protectionBusy = false
        }
    }

    private func stepUp(to level: Int, uplinkIsTheProblem: Bool) async {
        protectionLevel = level
        recorder.event("voice protection step \(level) on")
        switch level {
        case 1:
            applyIncomingVideoLimits()
        case 2:
            if cameraOn, let room {
                cameraReducedByProtection = true
                await republishCamera(room: room, low: true)
            }
        default:
            applyIncomingVideoLimits()
            if uplinkIsTheProblem, cameraOn, let publication = room?.localParticipant.localVideoTracks.first(where: { $0.source == .camera }) {
                try? await publication.mute()
                localCameraPausedByProtection = true
            }
        }
        if let sentence = VoiceProtection.sentence(level: level, localCameraPaused: localCameraPausedByProtection) {
            note(sentence)
        }
    }

    private func stepDown(from level: Int) async {
        protectionLevel = level - 1
        recorder.event("voice protection step \(level) off")
        switch level {
        case 3:
            if localCameraPausedByProtection, let publication = room?.localParticipant.localVideoTracks.first(where: { $0.source == .camera }) {
                try? await publication.unmute()
            }
            localCameraPausedByProtection = false
            applyIncomingVideoLimits()
            note("The network is better. Video is back, at reduced quality for now.")
        case 2:
            if cameraReducedByProtection, cameraOn, let room {
                await republishCamera(room: room, low: false)
            }
            cameraReducedByProtection = false
            note("The network is better. Your video quality is going back up.")
        default:
            applyIncomingVideoLimits()
            note("The network is better. Video is back to full quality.")
        }
    }

    /// Level 1 and up: incoming camera video at the lowest layer and 15 fps. Level 3: paused.
    /// Level 0: full quality. Calls are no-ops when a setting already holds.
    private func applyIncomingVideoLimits() {
        guard let room else { return }
        let level = protectionLevel
        for remote in room.remoteParticipants.values {
            for case let publication as RemoteTrackPublication in remote.videoTracks where publication.source == .camera && publication.isSubscribed {
                Task {
                    try? await publication.set(enabled: level < 3)
                    if level >= 1 {
                        try? await publication.set(videoQuality: .low)
                        try? await publication.set(preferredFPS: 15)
                    } else {
                        try? await publication.set(videoQuality: .high)
                        try? await publication.set(preferredFPS: 30)
                    }
                }
            }
        }
    }

    /// Re-publishes only the camera, at a low encoding or back at the normal one. Audio is untouched.
    private func republishCamera(room: Room, low: Bool) async {
        if let publication = room.localParticipant.localVideoTracks.first(where: { $0.source == .camera }) {
            try? await room.localParticipant.unpublish(publication: publication)
        }
        let capture = CameraCaptureOptions(position: cameraFront ? .front : .back,
                                           dimensions: low ? .h360_169 : .h720_169, fps: low ? 15 : 30)
        let publish = low
            ? VideoPublishOptions(encoding: VideoEncoding(maxBitrate: 200_000, maxFps: 15), simulcast: false,
                                  degradationPreference: .maintainFramerate)
            : VideoPublishOptions(simulcast: true, degradationPreference: .maintainFramerate)
        do {
            let publication = try await room.localParticipant.setCamera(enabled: true, captureOptions: capture, publishOptions: publish)
            localVideoTrack = publication?.track as? LocalVideoTrack
            if let publication, publication.encryptionType != .gcm {
                _ = try? await room.localParticipant.setCamera(enabled: false)
                cameraOn = false
                localVideoTrack = nil
            }
        } catch {
            note("The camera could not be adjusted: \(error.localizedDescription). Voice continues.", problem: true)
        }
    }

    // MARK: Network changes

    /// When the phone's network path changes (Wi-Fi to cellular and back, or a new address), the
    /// SDK only reconnects by itself after connectivity was lost and came back. A switch without a
    /// gap would wait for ICE to time out, so this asks the SDK for its quick reconnect (an ICE
    /// restart) at once.
    private func startWatchingNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = Self.pathSignature(path)
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.networkPathChanged(signature: signature, satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "com.themildlyusefulcompany.miisiij.call-path"))
        pathMonitor = monitor
    }

    nonisolated static func pathSignature(_ path: NWPath) -> String {
        let used = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
        return used.map { "\($0.type)-\($0.index)" }.joined(separator: ",") + (path.isExpensive ? "-expensive" : "")
    }

    private func networkPathChanged(signature: String, satisfied: Bool) {
        defer { lastPathSignature = signature }
        guard let previous = lastPathSignature, previous != signature, satisfied, let room,
              phase == .connected || phase == .reconnecting || phase == .calling else { return }
        recorder.event("network path changed; quick reconnect requested")
        note("Your network changed. Moving the call to the new network.")
        Task {
            do {
                try await room.debug_simulate(scenario: .quickReconnect)
            } catch {
                recorder.error("quick reconnect after a network change failed")
            }
        }
    }

    // MARK: Notices

    func note(_ text: String, problem: Bool = false) {
        notices.append(CallNotice(text: text, isProblem: problem))
        if notices.count > 6 { notices.removeFirst(notices.count - 6) }
        let id = notices.last?.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(problem ? 10 : 6))
            self?.notices.removeAll { $0.id == id }
        }
    }

    // MARK: Debug data for the cross-client test

    #if DEBUG
    func debugRemoteFigures() -> [[String: Any]] {
        guard let room else { return [] }
        return room.remoteParticipants.values.map { remote in
            var packets: UInt64 = 0
            var energy: Double = 0
            var frames: UInt64 = 0
            for publication in remote.audioTracks {
                for inbound in publication.track?.statistics?.inboundRtpStream ?? [] {
                    packets &+= inbound.packetsReceived ?? 0
                    energy += inbound.totalAudioEnergy ?? 0
                }
            }
            for publication in remote.videoTracks {
                for inbound in publication.track?.statistics?.inboundRtpStream ?? [] {
                    frames &+= UInt64(inbound.framesDecoded ?? 0)
                }
            }
            let identity = remote.identity?.stringValue ?? ""
            let failures = participants.first { $0.identity == identity }?.decryptFailures ?? 0
            return ["identity": identity, "audio_packets_received": packets, "audio_energy": energy,
                    "video_frames_decoded": frames, "decrypt_failures": failures]
        }
    }

    func debugLocalPacketsSent() -> UInt64 {
        guard let room else { return 0 }
        var packets: UInt64 = 0
        for publication in room.localParticipant.localAudioTracks {
            for out in publication.track?.statistics?.outboundRtpStream ?? [] { packets &+= out.packetsSent ?? 0 }
        }
        return packets
    }

    var debugConnectionState: String {
        guard let room else { return "disconnected" }
        switch room.connectionState {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .reconnecting: return "reconnecting"
        case .connected: return "connected"
        case .disconnecting: return "disconnecting"
        }
    }

    var debugAudioPhase: String { audio?.call.phase.rawValue ?? "none" }

    var debugE2EEEnabled: Bool {
        guard let manager = room?.e2eeManager else { return false }
        return e2eeVerified && manager.frameEncryptionType == .gcm
    }
    #endif
}

/// Receives LiveKit's delegate callbacks on its own threads and hands them to the session on the
/// main actor.
private final class RoomBridge: RoomDelegate, @unchecked Sendable {
    weak var session: CallSession?

    init(session: CallSession) { self.session = session }

    func roomIsReconnecting(_ room: Room) {
        Task { @MainActor [weak self] in self?.session?.roomReconnecting() }
    }

    func roomDidReconnect(_ room: Room) {
        Task { @MainActor [weak self] in self?.session?.roomReconnected() }
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor [weak self] in self?.session?.roomDisconnected(error) }
    }

    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor [weak self] in self?.session?.refreshParticipants() }
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        Task { @MainActor [weak self] in self?.session?.participantLeft() }
    }

    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in self?.session?.refreshParticipants() }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in self?.session?.refreshParticipants() }
    }

    func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        Task { @MainActor [weak self] in self?.session?.refreshParticipants() }
    }

    func room(_ room: Room, didUpdateSpeakingParticipants participants: [Participant]) {
        let identities = participants.compactMap { $0.identity?.stringValue }
        Task { @MainActor [weak self] in self?.session?.speakersChanged(identities) }
    }

    func room(_ room: Room, trackPublication: TrackPublication, didUpdateE2EEState state: E2EEState) {
        let sid = trackPublication.sid.stringValue
        Task { @MainActor [weak self] in self?.session?.e2eeStateChanged(publicationSid: sid, state: state) }
    }

    func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String, encryptionType: EncryptionType) {
        let identity = participant?.identity?.stringValue
        Task { @MainActor [weak self] in self?.session?.receivedData(data, topic: topic, from: identity) }
    }
}
