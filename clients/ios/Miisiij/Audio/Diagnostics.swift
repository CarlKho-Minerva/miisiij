import Foundation

/// The exported diagnostics document. Contains the technical state and the event history; never
/// audio, never device UIDs, and device names only when the person leaves names switched on.
struct DiagnosticsReport: Codable, Sendable, Equatable {
    static let schema = "miisiij.audio-lab.diagnostics/1"

    struct AppInfo: Codable, Sendable, Equatable {
        var version: String
        var build: String
    }

    struct DeviceInfo: Codable, Sendable, Equatable {
        /// Hardware model identifier such as "iPhone18,2". Not personal.
        var model: String
        var systemName: String
        var systemVersion: String
    }

    struct ProfileInfo: Codable, Sendable, Equatable {
        var active: ProfileID
        var automaticChoice: ProfileID?
        var automaticReason: String?
        var request: SessionRequest
        var verification: VerificationResult?
    }

    struct SignalInfo: Codable, Sendable, Equatable {
        var sentence: String
        var rmsDBFS: Float
        var peakDBFS: Float
        var clippedRecently: Bool
    }

    var schema: String = DiagnosticsReport.schema
    var generatedAt: Date
    var includesDeviceNames: Bool
    var app: AppInfo
    var device: DeviceInfo
    var summary: String
    var session: AudioSessionState
    var pipeline: PipelineHealth
    var profile: ProfileInfo
    var signal: SignalInfo
    var explanations: [RouteExplanation]
    var events: [AudioEvent]

    func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf",
                                                                       negativeInfinity: "-inf", nan: "nan")
        return try encoder.encode(self)
    }
}

/// Removes UIDs always, and replaces personal device names with "<port type> <index>" unless the
/// person chose to include names. The index is stable within one export: the same device gets the
/// same alias everywhere in the document, including inside sentences and event history.
enum DiagnosticsSanitizer {
    /// - Parameter knownDevices: devices that may be named in sentences without being in any route,
    ///   such as the result of the Bluetooth check. Their names are replaced too.
    static func sanitize(_ report: DiagnosticsReport, includeDeviceNames: Bool,
                         knownDevices: [PortRef] = []) -> DiagnosticsReport {
        var report = report
        report.includesDeviceNames = includeDeviceNames

        // UIDs are removed in every case.
        report.session.preferredInputUID = nil
        report.session.route = stripUIDs(report.session.route)
        report.session.availableInputs = report.session.availableInputs.map(stripUID)

        guard !includeDeviceNames else { return report }

        var aliases = AliasTable()
        // Register in a fixed order so the numbering is deterministic.
        for port in report.session.route.inputs + report.session.route.outputs + report.session.availableInputs {
            aliases.register(kind: port.kind, name: port.name)
        }
        for event in report.events {
            for ref in (event.previousRoute.map { $0.inputs + $0.outputs } ?? [])
                + (event.newRoute.map { $0.inputs + $0.outputs } ?? [])
                + (event.mentioned ?? []) {
                aliases.register(kind: ref.kind, name: ref.name)
            }
        }
        for ref in knownDevices {
            aliases.register(kind: ref.kind, name: ref.name)
        }

        func port(_ port: PortSnapshot) -> PortSnapshot {
            var port = port
            port.name = aliases.alias(kind: port.kind, name: port.name)
            port.channels = port.channels.map { ChannelSnapshot(name: "Channel \($0.number + 1)", number: $0.number) }
            return port
        }
        func ref(_ ref: PortRef) -> PortRef {
            PortRef(kind: ref.kind, name: aliases.alias(kind: ref.kind, name: ref.name))
        }
        func routeRef(_ route: RouteRef?) -> RouteRef? {
            route.map { RouteRef(inputs: $0.inputs.map(ref), outputs: $0.outputs.map(ref)) }
        }

        report.session.route = RouteSnapshot(inputs: report.session.route.inputs.map(port),
                                             outputs: report.session.route.outputs.map(port))
        report.session.availableInputs = report.session.availableInputs.map(port)
        report.events = report.events.map { event in
            var event = event
            event.title = aliases.scrub(event.title)
            event.detail = event.detail.map(aliases.scrub)
            event.previousRoute = routeRef(event.previousRoute)
            event.newRoute = routeRef(event.newRoute)
            event.mentioned = event.mentioned.map { $0.map(ref) }
            return event
        }
        report.summary = aliases.scrub(report.summary)
        report.explanations = report.explanations.map { item in
            var item = item
            item.title = aliases.scrub(item.title)
            item.body = aliases.scrub(item.body)
            return item
        }
        if var verification = report.profile.verification {
            verification.sentence = aliases.scrub(verification.sentence)
            verification.problems = verification.problems.map(aliases.scrub)
            report.profile.verification = verification
        }
        report.profile.automaticReason = report.profile.automaticReason.map(aliases.scrub)
        report.signal.sentence = aliases.scrub(report.signal.sentence)
        return report
    }

    private static func stripUID(_ port: PortSnapshot) -> PortSnapshot {
        var port = port
        port.uid = nil
        return port
    }

    private static func stripUIDs(_ route: RouteSnapshot) -> RouteSnapshot {
        RouteSnapshot(inputs: route.inputs.map(stripUID), outputs: route.outputs.map(stripUID))
    }

    /// Maps (kind, name) to "<plain kind> <n>". Built-in ports keep their generic plain name,
    /// because "iPhone microphone" is not personal.
    struct AliasTable {
        private var aliases: [String: String] = [:]
        private var counters: [PortKind: Int] = [:]
        private var namesToReplace: [(name: String, alias: String)] = []

        private static func key(_ kind: PortKind, _ name: String) -> String { "\(kind.rawValue)\u{1F}\(name)" }

        mutating func register(kind: PortKind, name: String) {
            let key = Self.key(kind, name)
            guard aliases[key] == nil else { return }
            let alias: String
            if kind.isBuiltIn {
                alias = kind.plainName
            } else {
                let next = (counters[kind] ?? 0) + 1
                counters[kind] = next
                alias = "\(kind.plainName) \(next)"
            }
            aliases[key] = alias
            if !kind.isBuiltIn, !name.isEmpty, name != alias {
                namesToReplace.append((name, alias))
                // Longest names first, so "Nico's AirPods Pro" is replaced before "Nico's AirPods".
                namesToReplace.sort { $0.name.count > $1.name.count }
            }
        }

        func alias(kind: PortKind, name: String) -> String {
            aliases[Self.key(kind, name)] ?? kind.plainName
        }

        func scrub(_ text: String) -> String {
            var text = text
            for entry in namesToReplace {
                text = text.replacingOccurrences(of: entry.name, with: entry.alias)
            }
            return text
        }
    }
}
