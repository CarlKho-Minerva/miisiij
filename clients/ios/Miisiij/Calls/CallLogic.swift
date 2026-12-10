import Foundation

// Pure call logic with no LiveKit, CallKit or UI: unit-tested in MiisiijTests/CallLogicTests.swift.

// MARK: - Heartbeat

/// What a side says about its own microphone in the heartbeat.
enum MicReport: String, Codable, Sendable, Equatable {
    /// Publishing and hearing sound.
    case on
    /// Muted by the person.
    case muted
    /// Blocked: muted by iOS, an interruption, or no permission.
    case blocked
    /// On, but the microphone delivers no sound energy.
    case silent
}

/// The data-channel heartbeat, topic `miisiij.hb`, sent every 2 seconds by both the iOS and the web
/// client: `{"v":1,"rx_audio_age_ms":<number>,"mic":"on|muted|blocked|silent"}`.
/// `rx_audio_age_ms` is how long ago the sender last received audio energy from the other side.
struct Heartbeat: Codable, Sendable, Equatable {
    static let topic = "miisiij.hb"
    static let interval: TimeInterval = 2

    var v: Int = 1
    var rxAudioAgeMs: Int
    var mic: MicReport

    enum CodingKeys: String, CodingKey {
        case v, rxAudioAgeMs = "rx_audio_age_ms", mic
    }

    init(rxAudioAgeMs: Int, mic: MicReport) {
        self.rxAudioAgeMs = max(0, rxAudioAgeMs)
        self.mic = mic
    }

    func encoded() -> Data {
        // Built by hand so the key order is fixed and the output is exactly the documented shape.
        Data("{\"v\":1,\"rx_audio_age_ms\":\(rxAudioAgeMs),\"mic\":\"\(mic.rawValue)\"}".utf8)
    }

    /// Accepts version 1 only, tolerates extra fields and a fractional age, and rejects anything else.
    static func decode(_ data: Data) -> Heartbeat? {
        guard data.count <= 512,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["v"] as? NSNumber)?.intValue == 1,
              let age = (object["rx_audio_age_ms"] as? NSNumber)?.doubleValue, age.isFinite, age >= 0,
              let micRaw = object["mic"] as? String, let mic = MicReport(rawValue: micRaw) else { return nil }
        return Heartbeat(rxAudioAgeMs: Int(min(age, Double(Int32.max))), mic: mic)
    }
}

// MARK: - Local microphone state

enum LocalMicState: Equatable, Sendable {
    case on
    case mutedByYou
    /// iOS muted it: an interruption, the system input mute, or a deactivated session.
    case mutedBySystem(String)
    case noPermission
    /// No published microphone track, or the track ended.
    case notSending
    /// Publishing, but no sound energy for this many seconds.
    case silent(seconds: Int)

    var report: MicReport {
        switch self {
        case .on: return .on
        case .mutedByYou: return .muted
        case .mutedBySystem, .noPermission, .notSending: return .blocked
        case .silent: return .silent
        }
    }

    /// The microphone line on the call screen.
    var sentence: String {
        switch self {
        case .on: return "Your microphone is on."
        case .mutedByYou: return "You muted your microphone."
        case .mutedBySystem(let why): return "iOS muted your microphone. \(why)"
        case .noPermission: return "Miisiij is not allowed to use the microphone."
        case .notSending: return "Your microphone is not sending."
        case .silent(let seconds): return "No sound from your microphone for \(seconds) seconds."
        }
    }
}

// MARK: - "They cannot hear you"

struct RemoteHearing: Equatable, Sendable {
    var name: String
    /// The latest heartbeat from this person, and how old it is.
    var heartbeat: Heartbeat?
    var heartbeatAge: TimeInterval?
}

struct HearingInput: Equatable, Sendable {
    var mic: LocalMicState
    var connected: Bool
    var reconnecting: Bool
    /// Whether our outgoing audio packet counter rose in the last few seconds.
    var sendingPackets: Bool
    var remotes: [RemoteHearing]
}

enum HearingFix: String, Equatable, Sendable {
    case unmute
    case openSettings
    case reapplyAudio
    case restartMicrophone
}

enum HearingVerdict: Equatable, Sendable {
    /// Nothing says the other side cannot hear.
    case fine
    /// Someone cannot hear you: the sentence says who and why, `fix` names the button.
    case cannotHear(sentence: String, fix: HearingFix?)
}

enum HearingDecider {
    /// A peer that has not received our audio energy for this long cannot hear us.
    static let remoteSilenceThresholdMs = 6_000
    /// Heartbeats older than this are not trusted.
    static let heartbeatStaleAfter: TimeInterval = 7

    static func decide(_ input: HearingInput) -> HearingVerdict {
        let who = names(input.remotes.map(\.name))
        guard input.connected || input.reconnecting else { return .fine }
        switch input.mic {
        case .mutedByYou:
            return .cannotHear(sentence: "\(who) can't hear you. You muted your microphone.", fix: .unmute)
        case .noPermission:
            return .cannotHear(sentence: "\(who) can't hear you. Microphone access for Miisiij is off in Settings.", fix: .openSettings)
        case .mutedBySystem(let why):
            return .cannotHear(sentence: "\(who) can't hear you. Your microphone is muted by iOS. \(why)", fix: .reapplyAudio)
        case .notSending:
            return .cannotHear(sentence: "\(who) can't hear you. Your microphone stopped sending.", fix: .restartMicrophone)
        case .silent(let seconds) where seconds >= 5:
            return .cannotHear(sentence: "\(who) can't hear you. Your microphone has sent no sound for \(seconds) seconds.", fix: .reapplyAudio)
        case .on, .silent:
            break
        }
        if input.reconnecting {
            return .cannotHear(sentence: "\(who) can't hear you right now. The connection is being restored.", fix: nil)
        }
        if !input.sendingPackets {
            return .cannotHear(sentence: "\(who) can't hear you. Your audio is not leaving this phone.", fix: .restartMicrophone)
        }
        let deaf = input.remotes.filter { remote in
            guard let beat = remote.heartbeat, let age = remote.heartbeatAge, age <= heartbeatStaleAfter else { return false }
            return beat.rxAudioAgeMs >= remoteSilenceThresholdMs
        }
        if !deaf.isEmpty {
            let seconds = (deaf.compactMap { $0.heartbeat?.rxAudioAgeMs }.max() ?? 0) / 1000
            return .cannotHear(sentence: "\(names(deaf.map(\.name))) can't hear you. Nothing from your microphone has reached them for \(seconds) seconds.",
                               fix: .restartMicrophone)
        }
        return .fine
    }

    static func names(_ list: [String]) -> String {
        let clean = list.filter { !$0.isEmpty }
        switch clean.count {
        case 0: return "The other person"
        case 1: return clean[0]
        case 2: return "\(clean[0]) and \(clean[1])"
        default: return "\(clean[0]) and \(clean.count - 1) others"
        }
    }
}

// MARK: - Statistics

/// Cumulative counters read from WebRTC statistics at one moment. Plain numbers so the derivation
/// can be tested without LiveKit.
struct StatsSample: Equatable, Sendable, Codable {
    var at: TimeInterval
    var roundTripTime: Double?
    var audioJitter: Double?
    var audioPacketsReceived: UInt64 = 0
    var audioPacketsLost: Int64 = 0
    var audioBytesReceived: UInt64 = 0
    var audioConcealedSamples: UInt64 = 0
    var audioTotalSamplesReceived: UInt64 = 0
    var audioTotalEnergyReceived: Double = 0
    var audioPacketsSent: UInt64 = 0
    var audioBytesSent: UInt64 = 0
    var outboundFractionLost: Double?
    var videoBytesReceived: UInt64 = 0
    var videoBytesSent: UInt64 = 0
    var videoPacketsReceived: UInt64 = 0
    var videoPacketsLost: Int64 = 0
    var videoFramesDecoded: UInt64 = 0
    var videoFreezeCount: UInt64 = 0
    var videoWidth: Int?
    var videoHeight: Int?
    var videoFPS: Double?
    var outboundLimitedByBandwidth = false
    var audioCodec: String?
    var videoCodec: String?
    /// "host", "srflx", "prflx" or "relay".
    var candidateType: String?
    /// "udp" or "tcp".
    var candidateProtocol: String?
    var localAudioEnergy: Double = 0
    /// WebRTC's estimate of the outgoing bandwidth, in bit/s.
    var availableOutgoingBitrate: Double?
}

/// What the health panel shows, derived from two samples.
struct CallHealthFigures: Equatable, Sendable, Codable {
    var roundTripMs: Int?
    var jitterMs: Int?
    var lossInPercent: Double?
    var lossOutPercent: Double?
    var bitrateInKbps: Int?
    var bitrateOutKbps: Int?
    var audioCodec: String?
    var videoCodec: String?
    var resolution: String?
    var fps: Int?
    var freezes: UInt64 = 0
    var concealedPercent: Double?
    var path: String?
    var quality: ConnectionHealthLevel = .good
    var videoReduced = false
}

/// The four-dot scale, kept as a Codable mirror of `ConnectionHealth` for the diagnostics record.
enum ConnectionHealthLevel: Int, Codable, Sendable, Equatable {
    case reconnecting = 0, poor, weak, good, excellent
}

enum StatsDeriver {
    static func figures(previous: StatsSample?, current: StatsSample, reconnecting: Bool) -> CallHealthFigures {
        var f = CallHealthFigures()
        f.roundTripMs = current.roundTripTime.map { Int(($0 * 1000).rounded()) }
        f.jitterMs = current.audioJitter.map { Int(($0 * 1000).rounded()) }
        f.audioCodec = current.audioCodec
        f.videoCodec = current.videoCodec
        if let w = current.videoWidth, let h = current.videoHeight, w > 0, h > 0 { f.resolution = "\(w)×\(h)" }
        f.fps = current.videoFPS.map { Int($0.rounded()) }
        f.freezes = current.videoFreezeCount
        f.path = pathDescription(type: current.candidateType, transport: current.candidateProtocol)
        if current.audioTotalSamplesReceived > 0 {
            f.concealedPercent = Double(current.audioConcealedSamples) / Double(current.audioTotalSamplesReceived) * 100
        }
        f.lossOutPercent = current.outboundFractionLost.map { $0 * 100 }
        if let previous {
            let dt = current.at - previous.at
            if dt > 0.2 {
                let inBytes = Double(current.audioBytesReceived &+ current.videoBytesReceived)
                    - Double(previous.audioBytesReceived &+ previous.videoBytesReceived)
                let outBytes = Double(current.audioBytesSent &+ current.videoBytesSent)
                    - Double(previous.audioBytesSent &+ previous.videoBytesSent)
                if inBytes >= 0 { f.bitrateInKbps = Int((inBytes * 8 / dt / 1000).rounded()) }
                if outBytes >= 0 { f.bitrateOutKbps = Int((outBytes * 8 / dt / 1000).rounded()) }
            }
            let received = Double(current.audioPacketsReceived + current.videoPacketsReceived)
                - Double(previous.audioPacketsReceived + previous.videoPacketsReceived)
            let lost = Double(current.audioPacketsLost + current.videoPacketsLost)
                - Double(previous.audioPacketsLost + previous.videoPacketsLost)
            if received + lost > 0, lost >= 0 { f.lossInPercent = lost / (received + lost) * 100 }
        }
        f.videoReduced = current.outboundLimitedByBandwidth
        f.quality = reconnecting ? .reconnecting : classify(f)
        return f
    }

    static func classify(_ f: CallHealthFigures) -> ConnectionHealthLevel {
        let loss = max(f.lossInPercent ?? 0, f.lossOutPercent ?? 0)
        let rtt = f.roundTripMs ?? 0
        let jitter = f.jitterMs ?? 0
        if loss >= 10 || rtt >= 800 || jitter >= 100 { return .poor }
        if loss >= 4 || rtt >= 400 || jitter >= 50 { return .weak }
        if loss >= 1 || rtt >= 200 || jitter >= 30 { return .good }
        return .excellent
    }

    static func pathDescription(type: String?, transport: String?) -> String? {
        guard let type else { return nil }
        let route: String
        switch type {
        case "relay": route = "Relayed through the server"
        case "host": route = "Direct, same network"
        case "srflx", "prflx": route = "Direct"
        default: route = type
        }
        guard let transport else { return route }
        return "\(route), \(transport.uppercased())"
    }

    /// The one sentence beside the four dots.
    static func sentence(level: ConnectionHealthLevel, videoReduced: Bool, videoOn: Bool) -> String {
        switch level {
        case .reconnecting: return "Reconnecting. The call stays open while the connection is restored."
        case .poor:
            return videoOn ? "Poor network. Video may freeze. Voice comes first." : "Poor network. Voice may break up."
        case .weak:
            if videoOn, videoReduced { return "Weak network. Video reduced. Voice quality protected." }
            return "Weak network. Voice quality protected."
        case .good: return "Good connection."
        case .excellent: return "Excellent connection."
        }
    }
}

/// Seconds since the last moment a cumulative energy counter rose. Feeds `rx_audio_age_ms`.
struct EnergyWatch: Equatable, Sendable {
    private(set) var lastEnergy: Double = 0
    private(set) var lastRiseAt: TimeInterval?
    let startedAt: TimeInterval

    init(startedAt: TimeInterval) { self.startedAt = startedAt }

    mutating func ingest(totalEnergy: Double, at now: TimeInterval) {
        if totalEnergy > lastEnergy + 1e-9 { lastRiseAt = now }
        lastEnergy = max(lastEnergy, totalEnergy)
    }

    func ageMs(at now: TimeInterval) -> Int {
        Int(((now - (lastRiseAt ?? startedAt)) * 1000).rounded())
    }
}

// MARK: - Voice protection

/// What one 2-second sample says about the network, for voice protection.
struct ProtectionSample: Equatable, Sendable {
    var at: TimeInterval
    var roundTripMs: Int?
    var concealedPercent: Double?
    var lossOutPercent: Double?
    /// WebRTC's estimate of what can be sent, in kbit/s.
    var availableOutKbps: Int?

    init(at: TimeInterval, roundTripMs: Int? = nil, concealedPercent: Double? = nil, lossOutPercent: Double? = nil,
         availableOutKbps: Int? = nil) {
        self.at = at
        self.roundTripMs = roundTripMs
        self.concealedPercent = concealedPercent
        self.lossOutPercent = lossOutPercent
        self.availableOutKbps = availableOutKbps
    }
}

enum ProtectionDecision: Equatable, Sendable {
    /// Take the next protective step.
    case stepUp
    /// Undo the last step.
    case stepDown
    case hold
}

/// Keeps the voice clear when the network weakens: steps 1 to 3 trade video for audio, and are
/// undone one at a time only after about 10 healthy seconds. Pure, so the table is unit-tested.
///
/// Level 0: nothing. 1: incoming camera video pinned to the lowest layer at 15 fps. 2: the camera this
/// phone sends is lowered. 3: incoming video paused, and this phone's camera paused when the uplink is
/// the problem. Audio is never touched.
enum VoiceProtection {
    static let maxLevel = 3
    /// At least this long between two steps up, so one bad moment is not over-corrected.
    static let stepUpSpacing: TimeInterval = 4
    /// Healthy this long before undoing a step, and at least this long since the last change.
    static let healthyToRestore: TimeInterval = 10

    static func isBad(_ sample: ProtectionSample, previous: ProtectionSample?) -> Bool {
        if let rtt = sample.roundTripMs, rtt > 400, let before = previous?.roundTripMs, rtt >= before { return true }
        if let rtt = sample.roundTripMs, rtt > 1000 { return true }
        if let concealed = sample.concealedPercent, concealed > 3 { return true }
        if let loss = sample.lossOutPercent, loss > 5 { return true }
        if let available = sample.availableOutKbps, available < 300 { return true }
        return false
    }

    static func isHealthy(_ sample: ProtectionSample) -> Bool {
        (sample.roundTripMs ?? 0) < 300
            && (sample.concealedPercent ?? 0) < 1.5
            && (sample.lossOutPercent ?? 0) < 2
            && (sample.availableOutKbps.map { $0 >= 500 } ?? true)
    }

    /// `samples` oldest first.
    static func decide(samples: [ProtectionSample], level: Int, lastChangeAt: TimeInterval?, now: TimeInterval) -> ProtectionDecision {
        guard let last = samples.last else { return .hold }
        let previous = samples.count >= 2 ? samples[samples.count - 2] : nil
        let sinceChange = lastChangeAt.map { now - $0 } ?? .infinity

        // Two bad samples in a row (about 4 seconds) step up, spaced out.
        if level < maxLevel, isBad(last, previous: previous), let previous,
           isBad(previous, previous: samples.count >= 3 ? samples[samples.count - 3] : nil),
           sinceChange >= stepUpSpacing {
            return .stepUp
        }
        // Every sample of the last 10 seconds healthy, and 10 seconds since the last change: step down.
        if level > 0, sinceChange >= healthyToRestore {
            let window = samples.filter { now - $0.at <= healthyToRestore }
            let coversWindow = (samples.first.map { now - $0.at >= healthyToRestore - 2.5 } ?? false)
            if coversWindow, !window.isEmpty, window.allSatisfy(isHealthy) { return .stepDown }
        }
        return .hold
    }

    /// Whether the problem is this phone's uplink, so pausing its own camera helps.
    static func uplinkIsTheProblem(_ samples: [ProtectionSample]) -> Bool {
        guard let last = samples.last else { return false }
        return (last.lossOutPercent ?? 0) > 5 || (last.availableOutKbps.map { $0 < 300 } ?? false)
    }

    /// What the call screen says at each level.
    static func sentence(level: Int, localCameraPaused: Bool) -> String? {
        switch level {
        case 1, 2: return "Weak network. Video reduced. Voice quality protected."
        case 3: return localCameraPaused ? "Video paused, yours too, to keep your voice clear." : "Video paused to keep your voice clear."
        default: return nil
        }
    }
}
