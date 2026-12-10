import Foundation
import MiisiijCore
import Security

/// Owns one Rust engine. Engine calls run on two serial background lanes (instant and network, see
/// docs/ENGINE_API.md "Two lanes"), never the main thread. Events from every call are handed to the main actor.
///
/// The store lives in Application Support (protected until first unlock, excluded from backup), and
/// its 32-byte storage key lives in the Keychain with `AfterFirstUnlockThisDeviceOnly`, so a call can
/// be answered from the lock screen after the phone has been unlocked once since it started.
final class EngineHost: @unchecked Sendable {
    let storeURL: URL
    private let engine: MiisiijEngine
    /// The instant lane: reads, `sync.push` and the writes that only queue work. About a millisecond.
    private let instantQueue: DispatchQueue
    /// The network lane: everything that talks to the server. The engine is safe to call from
    /// both lanes at once, so a slow network never delays showing a message.
    private let networkQueue: DispatchQueue
    /// Coalesced `sync.flush`: at most one running and one waiting.
    private let flushState = FlushState()

    /// Called on the main actor with every batch of events, in order.
    @MainActor private var listeners: [UUID: @MainActor ([EngineEvent]) -> Void] = [:]

    private init(engine: MiisiijEngine, storeURL: URL, label: String) {
        self.engine = engine
        self.storeURL = storeURL
        self.instantQueue = DispatchQueue(label: "com.themildlyusefulcompany.miisiij.engine.\(label).instant", qos: .userInitiated)
        self.networkQueue = DispatchQueue(label: "com.themildlyusefulcompany.miisiij.engine.\(label).network", qos: .userInitiated)
    }

    // MARK: Opening

    enum OpenError: Error, LocalizedError {
        case keychain(OSStatus)
        case directory(String)
        case engine(String)

        var errorDescription: String? {
            switch self {
            case .keychain(let status):
                return "The key that protects this phone's messages could not be read from the Keychain (error \(status))."
            case .directory(let message):
                return "The folder for this phone's messages could not be prepared: \(message)."
            case .engine(let message):
                return "The message store could not be opened: \(message)."
            }
        }
    }

    /// Opens (or creates) the engine in `directory`, with the storage key held under `keyAccount`.
    /// The app uses the defaults; tests pass their own directory and key account.
    static func open(directory: URL = EngineHost.defaultDirectory, keyAccount: String = "storage-key-v1",
                     label: String = "main") throws -> EngineHost {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            // New files inherit the directory's protection class; set it again in case the folder
            // already existed with another one.
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: directory.path)
            var dir = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
        } catch {
            throw OpenError.directory(error.localizedDescription)
        }
        let key = try StorageKey.loadOrCreate(account: keyAccount)
        let storeURL = directory.appendingPathComponent("miisiij.store")
        do {
            let engine = try MiisiijEngine.open(storePath: storeURL.path, storageKey: key)
            return EngineHost(engine: engine, storeURL: storeURL, label: label)
        } catch let error as MiisiijCore.EngineError {
            switch error {
            case .Failed(let message): throw OpenError.engine(message)
            }
        } catch {
            throw OpenError.engine(error.localizedDescription)
        }
    }

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Engine", isDirectory: true)
    }

    static var engineVersionString: String { MiisiijCore.engineVersion() }

    // MARK: Events

    @MainActor
    @discardableResult
    func addListener(_ listener: @escaping @MainActor ([EngineEvent]) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        return id
    }

    @MainActor
    func removeListener(_ id: UUID) {
        listeners[id] = nil
    }

    @MainActor
    private func dispatch(_ events: [EngineEvent]) {
        guard !events.isEmpty else { return }
        for listener in listeners.values { listener(events) }
    }

    // MARK: Calls

    /// Calls `method` with `args` (a JSON object) and decodes the result.
    func call<R: Decodable & Sendable>(_ method: String, _ args: Args = [:], as type: R.Type = R.self) async throws -> R {
        let argsJSON = try Self.encode(args.values)
        let lane = Self.isInstant(method) ? instantQueue : networkQueue
        let text: String = await withCheckedContinuation { continuation in
            lane.async { [engine] in
                continuation.resume(returning: engine.call(method: method, argsJson: argsJSON))
            }
        }
        let parsed = EngineResponse.parse(text)
        await dispatch(parsed.events)
        // The rule: any answer with pending work schedules one flush, except a flush's own answer
        // (the network is down; the 5-second tick retries).
        if parsed.pending, method != "sync.flush" { scheduleFlush() }
        switch parsed.result {
        case .success(let data): return try EngineResponse.decode(R.self, from: data)
        case .failure(let error): throw error
        }
    }

    /// For calls whose result is `null`.
    func run(_ method: String, _ args: Args = [:]) async throws {
        _ = try await call(method, args, as: Nothing.self)
    }

    /// Encrypts and uploads file bytes without base64.
    func upload(_ data: Data, meta: Args) async throws -> Attachment {
        let metaJSON = try Self.encode(meta.values)
        let text: String = await withCheckedContinuation { continuation in
            networkQueue.async { [engine] in
                continuation.resume(returning: engine.attachmentUpload(data: data, metaJson: metaJSON))
            }
        }
        let parsed = EngineResponse.parse(text)
        await dispatch(parsed.events)
        if parsed.pending { scheduleFlush() }
        switch parsed.result {
        case .success(let data): return try EngineResponse.decode(Attachment.self, from: data)
        case .failure(let error): throw error
        }
    }

    /// Downloads, verifies and decrypts an attachment. Not on either lane: a large download
    /// must not hold up messages and calls, and the engine is safe to call from several threads.
    func download(_ attachment: Attachment) async throws -> Data {
        let json = String(decoding: try JSONEncoder().encode(attachment), as: UTF8.self)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [engine] in
                do {
                    continuation.resume(returning: try engine.attachmentDownload(attachmentJson: json))
                } catch let error as MiisiijCore.EngineError {
                    switch error {
                    case .Failed(let message):
                        continuation.resume(throwing: EngineError(code: "download", message: message))
                    }
                } catch {
                    continuation.resume(throwing: EngineError(code: "download", message: error.localizedDescription))
                }
            }
        }
    }

    // MARK: Lanes and flushing

    /// Methods that only touch local state (docs/ENGINE_API.md, "Two lanes"). Everything else goes
    /// to the network lane.
    static let instantMethods: Set<String> = [
        "account.get", "conv.list", "conv.get", "conv.devices", "msg.list", "msg.get", "msg.search",
        "contacts.list", "contacts.get", "security.safety_number", "call.get", "call.list", "diag.info",
        "sync.ws", "sync.push", "msg.send", "msg.edit", "msg.delete", "msg.react", "conv.mark_read",
        "conv.set_muted", "conv.set_disappearing", "conv.rename", "security.set_verified",
        "security.accept_identity_change", "account.set_read_receipts", "devices.rename", "link.cancel", "archive.status", "archive.due",
    ]

    static func isInstant(_ method: String) -> Bool {
        instantMethods.contains(method) || method.hasPrefix("contacts.")
    }

    /// Asks for one `sync.flush` on the network lane. Requests that arrive while one runs collapse
    /// into a single follow-up run.
    func scheduleFlush() {
        guard flushState.request() else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runFlushes()
        }
    }

    private func runFlushes() async {
        repeat {
            let text: String = await withCheckedContinuation { continuation in
                networkQueue.async { [engine] in
                    continuation.resume(returning: engine.call(method: "sync.flush", argsJson: "{}"))
                }
            }
            await dispatch(EngineResponse.parse(text).events)
        } while flushState.finishedOneShouldRunAgain()
    }

    static func encode(_ args: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(args) else {
            throw EngineError(code: "bad_input", message: "The app built an invalid request.")
        }
        let data = try JSONSerialization.data(withJSONObject: args)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Coalescing for `sync.flush`: at most one running and one waiting.
final class FlushState: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var waiting = false

    /// True when the caller should start a flush loop; false when one is running (it will run once
    /// more for this request).
    func request() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if running { waiting = true; return false }
        running = true
        return true
    }

    /// Called after each flush. True when another request came in meanwhile.
    func finishedOneShouldRunAgain() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if waiting { waiting = false; return true }
        running = false
        return false
    }
}

/// Arguments for an engine call: a JSON object. Values must be JSON-compatible (String, numbers,
/// Bool, NSNull, arrays and dictionaries of those). Built from a dictionary literal.
struct Args: ExpressibleByDictionaryLiteral, @unchecked Sendable {
    var values: [String: Any]

    init(_ values: [String: Any]) { self.values = values }

    init(dictionaryLiteral elements: (String, Any)...) {
        var values: [String: Any] = [:]
        for (key, value) in elements { values[key] = value }
        self.values = values
    }

    subscript(key: String) -> Any? {
        get { values[key] }
        set { values[key] = newValue }
    }
}

/// The 32-byte key that unlocks the engine's store. Generated once with the system's secure random
/// generator and kept only in this phone's Keychain.
enum StorageKey {
    static let service = "com.themildlyusefulcompany.miisiij.store"

    static func loadOrCreate(account: String) throws -> Data {
        if let existing = try load(account: account) { return existing }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw EngineHost.OpenError.keychain(status) }
        let key = Data(bytes)
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: key,
        ]
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw EngineHost.OpenError.keychain(addStatus) }
        return key
    }

    static func load(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, data.count == 32 else { throw EngineHost.OpenError.keychain(errSecDecode) }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw EngineHost.OpenError.keychain(status)
        }
    }

    /// Removes a key. Used by tests to clean up their own key accounts.
    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
