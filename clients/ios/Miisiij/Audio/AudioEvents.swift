import Foundation

/// A port reference stored in the event history. Holds no UID: the history is persisted to disk,
/// and only the kind and name are needed to explain what happened.
struct PortRef: Codable, Sendable, Equatable, Hashable {
    var kind: PortKind
    var name: String

    init(kind: PortKind, name: String) {
        self.kind = kind
        self.name = name
    }

    init(_ port: PortSnapshot) {
        self.init(kind: port.kind, name: port.name)
    }

    var displayName: String { kind.isBuiltIn ? kind.plainName : name }
}

struct RouteRef: Codable, Sendable, Equatable {
    var inputs: [PortRef]
    var outputs: [PortRef]

    init(inputs: [PortRef], outputs: [PortRef]) {
        self.inputs = inputs
        self.outputs = outputs
    }

    init(_ route: RouteSnapshot) {
        self.init(inputs: route.inputs.map(PortRef.init), outputs: route.outputs.map(PortRef.init))
    }

    var plainDescription: String {
        let input = inputs.first?.displayName ?? "no microphone"
        let output = outputs.first?.displayName ?? "no output"
        return "\(input) into \(output)"
    }
}

/// One thing that happened to the audio system.
struct AudioEvent: Codable, Sendable, Equatable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case routeChange
        case interruptionBegan
        case interruptionEnded
        case mediaServicesLost
        case mediaServicesReset
        case silenceSecondaryAudio
        case availableInputsChanged
        case appBackground
        case appForeground
        case profileApplied
        case recovery
        case engine
        case permission
        case error
        case test
        case probe
    }

    var id: UUID
    var date: Date
    var kind: Kind
    /// One plain sentence.
    var title: String
    /// Optional extra detail, still in plain words.
    var detail: String?
    var previousRoute: RouteRef?
    var newRoute: RouteRef?
    /// The raw numeric reason iOS gave, kept for the export.
    var rawReason: UInt?
    /// Devices named in `title` or `detail` that are not in either route, so the export sanitiser
    /// knows to replace their names too.
    var mentioned: [PortRef]?

    init(id: UUID = UUID(), date: Date = Date(), kind: Kind, title: String, detail: String? = nil,
         previousRoute: RouteRef? = nil, newRoute: RouteRef? = nil, rawReason: UInt? = nil,
         mentioned: [PortRef]? = nil) {
        self.id = id
        self.date = date
        self.kind = kind
        self.title = title
        self.detail = detail
        self.previousRoute = previousRoute
        self.newRoute = newRoute
        self.rawReason = rawReason
        self.mentioned = mentioned
    }
}

// MARK: - Decoding iOS reasons into words

/// Decodes `AVAudioSession.RouteChangeReason` raw values into plain words.
/// Values come from AVAudioSessionTypes.h in the iOS 26.5 SDK. Value 5 is not defined there.
enum RouteChangeReasonDecoder {
    static func describe(rawValue: UInt) -> String {
        switch rawValue {
        case 0: return "The route changed and iOS did not say why."
        case 1: return "A new audio device became available."
        case 2: return "An audio device was disconnected."
        case 3: return "The audio setup changed, so iOS picked the route again."
        case 4: return "The output was overridden, for example to the speaker."
        case 6: return "The phone woke from sleep."
        case 7: return "iOS found no route that fits the current setup."
        case 8: return "A device stayed the same but its configuration changed, for example which microphone on it is used."
        default: return "The route changed for a reason this version of the lab does not know (code \(rawValue))."
        }
    }

    static func shortName(rawValue: UInt) -> String {
        switch rawValue {
        case 0: return "unknown"
        case 1: return "newDeviceAvailable"
        case 2: return "oldDeviceUnavailable"
        case 3: return "categoryChange"
        case 4: return "override"
        case 6: return "wakeFromSleep"
        case 7: return "noSuitableRouteForCategory"
        case 8: return "routeConfigurationChange"
        default: return "undocumented(\(rawValue))"
        }
    }

    /// Reasons after which the Automatic setup should look at the devices again.
    static func devicesChanged(rawValue: UInt) -> Bool {
        rawValue == 1 || rawValue == 2 || rawValue == 6 || rawValue == 7
    }
}

/// Decodes interruption notifications into words.
enum InterruptionDecoder {
    /// `AVAudioSession.InterruptionType`: 1 began, 0 ended.
    static func title(typeRaw: UInt, reasonRaw: UInt?, shouldResume: Bool) -> String {
        if typeRaw == 1 {
            return "Audio was interrupted. " + reason(reasonRaw)
        }
        return shouldResume
            ? "The interruption ended and iOS says audio may resume."
            : "The interruption ended. iOS did not say audio should resume, so the lab waited for you."
    }

    /// `AVAudioSession.InterruptionReason`, present only on began events (iOS 14.5 and later).
    static func reason(_ raw: UInt?) -> String {
        guard let raw else { return "iOS did not give a reason." }
        switch raw {
        case 0: return "Another app's audio took over, such as a phone call, FaceTime or an alarm."
        case 1: return "The app was suspended by iOS."
        case 2: return "The built-in microphone was muted by the hardware."
        case 3: return "The app's scene went to the background."
        case 4: return "The audio device in use was disconnected."
        case 5: return "The device was taken off or locked."
        default: return "iOS gave a reason this version of the lab does not know (code \(raw))."
        }
    }
}

// MARK: - The event history

/// Keeps the last `capacity` events in memory and on disk.
struct AudioEventLog: Sendable {
    static let defaultCapacity = 200

    let capacity: Int
    private(set) var events: [AudioEvent] = []

    init(capacity: Int = AudioEventLog.defaultCapacity, events: [AudioEvent] = []) {
        self.capacity = max(1, capacity)
        self.events = Array(events.suffix(self.capacity))
    }

    /// Oldest first.
    mutating func append(_ event: AudioEvent) {
        events.append(event)
        if events.count > capacity {
            events.removeFirst(events.count - capacity)
        }
    }

    mutating func removeAll() { events.removeAll() }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(events)
    }

    static func decode(_ data: Data, capacity: Int = AudioEventLog.defaultCapacity) throws -> AudioEventLog {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return AudioEventLog(capacity: capacity, events: try decoder.decode([AudioEvent].self, from: data))
    }
}

/// Where the event history lives on disk: Application Support, excluded from backups.
enum AudioEventStore {
    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("AudioLab", isDirectory: true)
            .appendingPathComponent("audio-events.json")
    }

    static func load() -> (log: AudioEventLog, error: String?) {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return (AudioEventLog(), nil) }
        do {
            return (try AudioEventLog.decode(try Data(contentsOf: url)), nil)
        } catch {
            return (AudioEventLog(), "The saved audio history could not be read, so the lab started a new one. (\(error.localizedDescription))")
        }
    }

    static func save(_ data: Data) throws {
        var url = fileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
