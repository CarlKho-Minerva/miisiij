import Foundation
import UIKit

/// The technical record of one call, kept on this phone. It holds timings, the health series every
/// 2 seconds, route changes, reconnects and errors. It never holds message text, names or ids of
/// people, audio or video. Device names are replaced by generic ones ("Bluetooth headset 1") with the
/// same sanitiser the Audio Lab export uses.
struct CallDiagnosticsRecord: Codable, Identifiable, Equatable, Sendable {
    static let schema = "miisiij.call.diagnostics/1"

    struct Step: Codable, Equatable, Sendable {
        var step: String
        /// Milliseconds since the record started.
        var atMs: Int
    }

    struct Sample: Codable, Equatable, Sendable {
        var atS: Double
        var figures: CallHealthFigures
        var mic: String
        var hearing: String?
    }

    struct RouteChange: Codable, Equatable, Sendable {
        var atS: Double
        var from: RouteRef?
        var to: RouteRef
        var reason: String
    }

    struct Timed: Codable, Equatable, Sendable {
        var atS: Double
        var text: String
    }

    struct Timings: Codable, Equatable, Sendable {
        var acceptToConnectedMs: Int?
        var acceptToFirstAudioMs: Int?
        var acceptToFirstVideoMs: Int?
        var acceptToEncryptionConfirmedMs: Int?
    }

    var schema = CallDiagnosticsRecord.schema
    /// A random id for this record only. Not the call id, so a record cannot be matched to a call.
    var id = UUID()
    var startedAt: Date
    var endedAt: Date?
    var direction: String
    var video: Bool
    var group: Bool
    var outcome: String?
    var verdict: String = ""
    var app: DiagnosticsReport.AppInfo
    var device: DiagnosticsReport.DeviceInfo
    var engineVersion: String
    var liveKitVersion: String
    var encryptionConfirmed = false
    var decryptFailures = 0
    var audioProfile: String?
    var audioDecision: String?
    var timings = Timings()
    /// The order of the audio steps: category set, CallKit activation, engine start. Used to check
    /// that call audio never starts before iOS activates the session.
    var audioOrder: [Step] = []
    var steps: [Step] = []
    var samples: [Sample] = []
    var routeChanges: [RouteChange] = []
    var reconnects: [Timed] = []
    var events: [Timed] = []
    var errors: [Timed] = []

    func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> CallDiagnosticsRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return try decoder.decode(CallDiagnosticsRecord.self, from: data)
    }

    /// The one-line verdict for the list. Pure, so it is unit-tested.
    static func verdict(for record: CallDiagnosticsRecord) -> String {
        if !record.encryptionConfirmed {
            if record.errors.contains(where: { $0.text.contains("encryption") }) {
                return "Not connected: encryption could not be confirmed."
            }
            return record.outcome.map { "Not connected (\($0))." } ?? "Not connected."
        }
        if record.decryptFailures > 0 { return "Connected, but some media could not be decrypted." }
        let cannotHear = record.samples.filter { $0.hearing != nil }.count
        if cannotHear >= 3 { return "Connected. The other side could not hear you for about \(cannotHear * 2) seconds." }
        if record.timings.acceptToFirstAudioMs == nil { return "Connected, but no audio arrived from the other side." }
        let poor = record.samples.filter { $0.figures.quality == .poor || $0.figures.quality == .reconnecting }.count
        if !record.reconnects.isEmpty {
            return "Worked, with \(record.reconnects.filter { $0.text == "reconnecting" }.count) reconnect\(record.reconnects.count == 2 ? "" : "s")."
        }
        if poor * 3 > max(1, record.samples.count) { return "Worked, on a poor network." }
        return "Worked."
    }

    /// Checks the audio order: the engine never starts before CallKit activated the session. Pure.
    static func audioOrderIsValid(_ steps: [Step]) -> Bool {
        var activated = false
        for step in steps {
            switch step.step {
            case "callkit didActivate", "self-managed activation": activated = true
            case "callkit didDeactivate": activated = false
            case "engine willEnable", "engine willStart", "engine availability on",
                 "engine availability on (output only, no microphone access)":
                if !activated { return false }
            default: break
            }
        }
        return true
    }
}

/// Builds a record while the call runs. Main actor.
@MainActor
final class CallRecorder {
    private(set) var record: CallDiagnosticsRecord
    private let startUptime = ProcessInfo.processInfo.systemUptime
    private var acceptedUptime: TimeInterval?
    private var aliases = DiagnosticsSanitizer.AliasTable()

    init(direction: String, video: Bool, group: Bool) {
        let info = Bundle.main.infoDictionary
        record = CallDiagnosticsRecord(
            startedAt: Date(), direction: direction, video: video, group: group,
            app: .init(version: info?["CFBundleShortVersionString"] as? String ?? "unknown",
                       build: info?["CFBundleVersion"] as? String ?? "unknown"),
            device: .init(model: CallRecorder.hardwareModel(), systemName: UIDevice.current.systemName,
                          systemVersion: UIDevice.current.systemVersion),
            engineVersion: EngineHost.engineVersionString, liveKitVersion: CallKitConstants.liveKitVersion)
    }

    private var nowS: Double { ((ProcessInfo.processInfo.systemUptime - startUptime) * 10).rounded() / 10 }
    private var nowMs: Int { Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000) }
    private func sinceAcceptMs() -> Int? {
        acceptedUptime.map { Int((ProcessInfo.processInfo.systemUptime - $0) * 1000) }
    }

    func accepted() {
        if acceptedUptime == nil { acceptedUptime = ProcessInfo.processInfo.systemUptime }
        mark("accepted")
    }

    func mark(_ step: String) {
        record.steps.append(.init(step: step, atMs: nowMs))
        if step == "connected", record.timings.acceptToConnectedMs == nil { record.timings.acceptToConnectedMs = sinceAcceptMs() }
    }

    func audioStep(_ step: String, atUptime: TimeInterval? = nil) {
        let at = atUptime.map { Int(($0 - startUptime) * 1000) } ?? nowMs
        record.audioOrder.append(.init(step: step, atMs: at))
    }

    func e2eeVerified() {
        record.encryptionConfirmed = true
        record.timings.acceptToEncryptionConfirmedMs = sinceAcceptMs()
    }

    func firstAudio() { if record.timings.acceptToFirstAudioMs == nil { record.timings.acceptToFirstAudioMs = sinceAcceptMs() } }
    func firstVideo() { if record.timings.acceptToFirstVideoMs == nil { record.timings.acceptToFirstVideoMs = sinceAcceptMs() } }
    func decryptFailure() { record.decryptFailures += 1 }
    func reconnect(_ kind: String) { record.reconnects.append(.init(atS: nowS, text: kind)) }

    /// Technical sentences only. Never pass names of people or message text here.
    func event(_ text: String) { record.events.append(.init(atS: nowS, text: aliases.scrub(text))) }
    func error(_ text: String) { record.errors.append(.init(atS: nowS, text: aliases.scrub(text))) }

    func audio(profile: ProfileID, decision: String?) {
        record.audioProfile = profile.rawValue
        record.audioDecision = decision.map { aliases.scrub($0) }
    }

    func routeChange(_ change: CallRouteChange) {
        let refs = (change.previous.map { $0.inputs + $0.outputs } ?? []) + change.now.inputs + change.now.outputs
        for ref in refs { aliases.register(kind: ref.kind, name: ref.name) }
        func alias(_ route: RouteRef?) -> RouteRef? {
            route.map { RouteRef(inputs: $0.inputs.map { PortRef(kind: $0.kind, name: aliases.alias(kind: $0.kind, name: $0.name)) },
                                 outputs: $0.outputs.map { PortRef(kind: $0.kind, name: aliases.alias(kind: $0.kind, name: $0.name)) }) }
        }
        record.routeChanges.append(.init(atS: nowS, from: alias(change.previous), to: alias(change.now) ?? change.now,
                                         reason: RouteChangeReasonDecoder.shortName(rawValue: change.reasonRaw)))
    }

    func sample(figures: CallHealthFigures, mic: String, hearing: String?, at _: TimeInterval) {
        record.samples.append(.init(atS: nowS, figures: figures, mic: mic, hearing: hearing))
        // A long call keeps the last 30 minutes of samples (900 at one per 2 seconds).
        if record.samples.count > 900 { record.samples.removeFirst(record.samples.count - 900) }
    }

    /// A copy for saving while the call still runs, so a record survives the app being closed.
    func snapshot() -> CallDiagnosticsRecord {
        var copy = record
        copy.outcome = "still running when last saved"
        copy.verdict = CallDiagnosticsRecord.verdict(for: copy)
        return copy
    }

    func finish(outcome: String) -> CallDiagnosticsRecord {
        record.outcome = outcome
        record.endedAt = Date()
        record.verdict = CallDiagnosticsRecord.verdict(for: record)
        return record
    }

    private static func hardwareModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// Keeps the last 30 call records in Application Support (excluded from backup).
@MainActor
@Observable
final class CallDiagnosticsStore {
    static let keep = 30
    private(set) var records: [CallDiagnosticsRecord] = []
    @ObservationIgnored private let directory: URL

    init(directory: URL = CallDiagnosticsStore.defaultDirectory) {
        self.directory = directory
        load()
    }

    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CallDiagnostics", isDirectory: true)
    }

    func load() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        records = files.filter { $0.pathExtension == "json" }
            .compactMap { try? Data(contentsOf: $0) }
            .compactMap { try? CallDiagnosticsRecord.decode($0) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func save(_ record: CallDiagnosticsRecord) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var dir = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            try record.jsonData().write(to: directory.appendingPathComponent("\(record.id.uuidString).json"),
                                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // Keeping diagnostics must never break a call; the record simply is not kept.
        }
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
            return
        }
        records.insert(record, at: 0)
        if records.count > Self.keep {
            for old in records[Self.keep...] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(old.id.uuidString).json"))
            }
            records = Array(records.prefix(Self.keep))
        }
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id.uuidString).json"))
        records.removeAll { $0.id == id }
    }

    func deleteAll() {
        for record in records { delete(record.id) }
    }

    func record(_ id: UUID) -> CallDiagnosticsRecord? { records.first { $0.id == id } }
}

/// Uploads one diagnostics document to the server, only when the person taps the button.
enum DiagnosticsUploader {
    struct Uploaded: Decodable, Sendable { var id: String; var expires_at: UInt64? }

    static func upload(_ data: Data, host: EngineHost, server: String) async throws -> String {
        let ws = try await host.call("sync.ws", as: SyncWS.self)
        guard case .success(let base) = ServerAddress.normalize(server, allowInsecure: ServerAddress.allowsInsecure),
              let url = URL(string: base + "/v1/diagnostics") else {
            throw EngineError.host("The server address is not valid.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(ws.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        request.timeoutInterval = 30
        let (body, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw EngineError.host("The server did not answer.") }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["message"] as? String
            throw EngineError.host(message ?? "The server refused the report (HTTP \(http.statusCode)).")
        }
        return (try? JSONDecoder().decode(Uploaded.self, from: body).id) ?? ""
    }
}

enum CallKitConstants {
    /// The LiveKit Swift SDK version this build links (`LiveKitSDK.version`).
    static var liveKitVersion: String { LiveKitVersion.string }
}
