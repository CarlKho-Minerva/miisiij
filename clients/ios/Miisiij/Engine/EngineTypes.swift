import Foundation

// Typed views of the engine's JSON, exactly as docs/ENGINE_API.md describes them. Every field the
// engine may leave out or set to null is optional here, so a newer engine never breaks decoding.

/// An error the engine returned (`{"err": {"code", "message"}}`), or one the host raised itself.
struct EngineError: Error, Sendable, Equatable, LocalizedError {
    var code: String
    var message: String

    var errorDescription: String? { sentence }

    /// What to show a person. The engine's message is already a plain sentence for most codes;
    /// a few codes get the host's own wording because the action they need is the host's.
    var sentence: String {
        switch code {
        case "network": return "Miisiij cannot reach the server right now. It will keep trying."
        case "unauthorized": return "This device was signed out."
        case "storage": return "The data on this phone could not be read or written. Restart Miisiij."
        case "username_taken": return "That username is taken. Try another one."
        case "invite_invalid": return "That invitation is not valid any more. Ask for a new one."
        case "rate_limited": return "Too many tries in a short time. Wait a minute and try again."
        case "too_large": return "That file is too large to send."
        default:
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "Something went wrong (\(code))." }
            let first = trimmed.prefix(1).uppercased() + trimmed.dropFirst()
            return first.hasSuffix(".") ? first : first + "."
        }
    }

    static func host(_ message: String) -> EngineError { EngineError(code: "host", message: message) }
}

/// The engine's byte encoding: base64url without padding (`-` and `_`, no `=`). Decoding also
/// accepts standard base64, so attachments sent by older app versions still read.
enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var standard = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "=", with: "")
        let remainder = standard.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { standard += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: standard)
    }
}

/// Decodes a JSON `null` (the result of most engine calls that only act).
struct Nothing: Decodable, Sendable, Equatable {
    init() {}
    init(from decoder: Decoder) throws {}
}

struct Account: Codable, Sendable, Equatable {
    var userID: String
    var username: String
    var displayName: String
    var deviceID: String
    var deviceName: String
    var server: String
    var readReceipts: Bool

    enum CodingKeys: String, CodingKey {
        case userID = "user_id", username, displayName = "display_name", deviceID = "device_id"
        case deviceName = "device_name", server, readReceipts = "read_receipts"
    }
}

struct ServerInfo: Codable, Sendable, Equatable {
    struct Push: Codable, Sendable, Equatable {
        var apns: Bool?
        var fcm: Bool?
    }
    var name: String?
    var `protocol`: Int?
    var version: String?
    var maxBlobBytes: Int?
    var callsEnabled: Bool?
    var push: Push?
    /// True only while the server lets a person start without an invitation. An older server
    /// leaves it out, which reads as false.
    var openSignup: Bool?
    /// The largest message backup this server keeps for one account, in bytes. 0, or left out by an
    /// older server, means it keeps no message backups.
    var maxArchiveBytes: Int64?

    /// Whether this server keeps message backups at all.
    var keepsMessageBackups: Bool { (maxArchiveBytes ?? 0) > 0 }

    enum CodingKeys: String, CodingKey {
        case name, `protocol`, version, maxBlobBytes = "max_blob_bytes", callsEnabled = "calls_enabled", push
        case openSignup = "open_signup", maxArchiveBytes = "max_archive_bytes"
    }
}

struct PersonRef: Codable, Sendable, Equatable, Hashable {
    var userID: String
    var username: String
    var displayName: String

    enum CodingKeys: String, CodingKey {
        case userID = "user_id", username, displayName = "display_name"
    }
}

struct InviteInfo: Codable, Sendable, Equatable {
    var valid: Bool
    var inviter: PersonRef?
}

struct InviteCreated: Codable, Sendable, Equatable {
    var code: String
    var url: String
}

struct LinkStart: Codable, Sendable, Equatable { var payload: String }
struct LinkPoll: Codable, Sendable, Equatable { var done: Bool }
struct LinkApproved: Codable, Sendable, Equatable {
    var deviceID: String
    enum CodingKeys: String, CodingKey { case deviceID = "device_id" }
}

struct DeviceInfo: Codable, Sendable, Equatable, Identifiable {
    var deviceID: String
    var name: String
    var createdAt: Int64?
    var current: Bool

    var id: String { deviceID }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id", name, createdAt = "created_at", current
    }
}

struct RecoveryKit: Codable, Sendable, Equatable { var kit: String }

struct UserLookup: Codable, Sendable, Equatable {
    var userID: String
    var username: String
    var displayName: String
    var identityChanged: Bool
    var verified: Bool
    var devices: Int?

    enum CodingKeys: String, CodingKey {
        case userID = "user_id", username, displayName = "display_name"
        case identityChanged = "identity_changed", verified, devices
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userID = try c.decode(String.self, forKey: .userID)
        username = try c.decode(String.self, forKey: .username)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        identityChanged = try c.decodeIfPresent(Bool.self, forKey: .identityChanged) ?? false
        verified = try c.decodeIfPresent(Bool.self, forKey: .verified) ?? false
        // `devices` may be a count or a list, depending on the engine version.
        if let count = try? c.decodeIfPresent(Int.self, forKey: .devices) {
            devices = count
        } else if let list = try? c.decodeIfPresent([JSONValue].self, forKey: .devices) {
            devices = list.count
        } else {
            devices = nil
        }
    }

    init(userID: String, username: String, displayName: String, identityChanged: Bool, verified: Bool, devices: Int?) {
        self.userID = userID
        self.username = username
        self.displayName = displayName
        self.identityChanged = identityChanged
        self.verified = verified
        self.devices = devices
    }
}

struct Contact: Codable, Sendable, Equatable, Identifiable {
    var userID: String
    var username: String
    var displayName: String
    var verified: Bool
    var firstSeen: Int64?
    /// Whether this person is blocked on this account (`contacts.block`). Older engines leave it out.
    var blocked: Bool? = nil

    var id: String { userID }
    var name: String { displayName.isEmpty ? username : displayName }
    var isBlocked: Bool { blocked == true }

    enum CodingKeys: String, CodingKey {
        case userID = "user_id", username, displayName = "display_name", verified, firstSeen = "first_seen", blocked
    }
}

struct SafetyNumber: Codable, Sendable, Equatable { var digits: String }

struct ConvCreated: Codable, Sendable, Equatable {
    var convID: String
    enum CodingKeys: String, CodingKey { case convID = "conv_id" }
}

struct ConvDevices: Codable, Sendable, Equatable {
    struct Device: Codable, Sendable, Equatable {
        var userID: String
        var deviceID: String
        var name: String?
        enum CodingKeys: String, CodingKey { case userID = "user_id", deviceID = "device_id", name }
    }
    var epoch: Int64?
    var devices: [Device]
}

struct Member: Codable, Sendable, Equatable, Hashable {
    var userID: String
    var name: String
    var me: Bool

    enum CodingKeys: String, CodingKey { case userID = "user_id", name, me }
}

struct ConversationView: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var kind: String
    var title: String
    var peer: String?
    var peerVerified: Bool
    var members: [Member]
    var last: MessageView?
    var lastTS: Int64
    var unread: Int
    var muted: Bool
    var disappearSecs: Int
    var left: Bool
    var blocked: String?
    /// A direct conversation whose other person this account has blocked.
    var peerBlocked: Bool
    /// Came back from the message backup, and the people in it have not let this device back in yet.
    /// `left` is true as well, so sending is refused.
    var restored: Bool

    var isGroup: Bool { kind == "group" }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, peer, peerVerified = "peer_verified", members, last, lastTS = "last_ts"
        case unread, muted, disappearSecs = "disappear_secs", left, blocked, peerBlocked = "peer_blocked", restored
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "direct"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        peer = try c.decodeIfPresent(String.self, forKey: .peer)
        peerVerified = try c.decodeIfPresent(Bool.self, forKey: .peerVerified) ?? false
        members = try c.decodeIfPresent([Member].self, forKey: .members) ?? []
        last = try c.decodeIfPresent(MessageView.self, forKey: .last)
        lastTS = try c.decodeIfPresent(Int64.self, forKey: .lastTS) ?? 0
        unread = try c.decodeIfPresent(Int.self, forKey: .unread) ?? 0
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        disappearSecs = try c.decodeIfPresent(Int.self, forKey: .disappearSecs) ?? 0
        left = try c.decodeIfPresent(Bool.self, forKey: .left) ?? false
        blocked = try c.decodeIfPresent(String.self, forKey: .blocked)
        peerBlocked = try c.decodeIfPresent(Bool.self, forKey: .peerBlocked) ?? false
        restored = try c.decodeIfPresent(Bool.self, forKey: .restored) ?? false
    }

    init(id: String, kind: String, title: String, peer: String? = nil, peerVerified: Bool = false,
         members: [Member] = [], last: MessageView? = nil, lastTS: Int64 = 0, unread: Int = 0,
         muted: Bool = false, disappearSecs: Int = 0, left: Bool = false, blocked: String? = nil,
         peerBlocked: Bool = false, restored: Bool = false) {
        self.peerBlocked = peerBlocked
        self.restored = restored
        self.id = id
        self.kind = kind
        self.title = title
        self.peer = peer
        self.peerVerified = peerVerified
        self.members = members
        self.last = last
        self.lastTS = lastTS
        self.unread = unread
        self.muted = muted
        self.disappearSecs = disappearSecs
        self.left = left
        self.blocked = blocked
    }

    /// Everyone but me, by name.
    var otherMembers: [Member] { members.filter { !$0.me } }
}

struct Attachment: Codable, Sendable, Equatable, Hashable {
    var blobID: String
    var key: String
    var sha256: String
    var size: Int
    var mime: String
    var name: String?
    var width: Int?
    var height: Int?
    var durationMS: Int?
    var voice: Bool?
    var waveform: String?
    var thumb: String?

    enum CodingKeys: String, CodingKey {
        case blobID = "blob_id", key, sha256, size, mime, name, width, height
        case durationMS = "duration_ms", voice, waveform, thumb
    }

    var isVoice: Bool { voice == true }
    var isImage: Bool { mime.hasPrefix("image/") }
    var isVideo: Bool { mime.hasPrefix("video/") }
    var thumbData: Data? { thumb.flatMap(Base64URL.decode) }
    var waveformBytes: [UInt8] { waveform.flatMap(Base64URL.decode).map { [UInt8]($0) } ?? [] }

    /// The engine's own JSON for this attachment, for `attachmentDownload` and `msg.send`.
    func jsonObject() throws -> Any {
        let data = try JSONEncoder().encode(self)
        return try JSONSerialization.jsonObject(with: data)
    }
}

struct MessageView: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var convID: String
    var kind: String
    var sender: String
    var senderName: String
    var mine: Bool
    var ts: Int64
    var text: String
    var replyTo: String?
    var attachments: [Attachment]
    var reactions: [String: [String]]
    var edited: Bool
    var deleted: Bool
    var state: String
    var deliveredTo: [String]
    var readBy: [String]
    var expireSecs: Int
    var expiresAt: Int64?
    var system: String?
    var subjectName: String?
    var read: Bool

    var isSystem: Bool { kind == "system" }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(ts) / 1000) }

    enum CodingKeys: String, CodingKey {
        case id, convID = "conv_id", kind, sender, senderName = "sender_name", mine, ts, text
        case replyTo = "reply_to", attachments, reactions, edited, deleted, state
        case deliveredTo = "delivered_to", readBy = "read_by", expireSecs = "expire_secs"
        case expiresAt = "expires_at", system, subjectName = "subject_name", read
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        convID = try c.decodeIfPresent(String.self, forKey: .convID) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "text"
        sender = try c.decodeIfPresent(String.self, forKey: .sender) ?? ""
        senderName = try c.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        mine = try c.decodeIfPresent(Bool.self, forKey: .mine) ?? false
        ts = try c.decodeIfPresent(Int64.self, forKey: .ts) ?? 0
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        replyTo = try c.decodeIfPresent(String.self, forKey: .replyTo)
        attachments = try c.decodeIfPresent([Attachment].self, forKey: .attachments) ?? []
        reactions = try c.decodeIfPresent([String: [String]].self, forKey: .reactions) ?? [:]
        edited = try c.decodeIfPresent(Bool.self, forKey: .edited) ?? false
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "received"
        deliveredTo = try c.decodeIfPresent([String].self, forKey: .deliveredTo) ?? []
        readBy = try c.decodeIfPresent([String].self, forKey: .readBy) ?? []
        expireSecs = try c.decodeIfPresent(Int.self, forKey: .expireSecs) ?? 0
        expiresAt = try c.decodeIfPresent(Int64.self, forKey: .expiresAt)
        system = try c.decodeIfPresent(String.self, forKey: .system)
        subjectName = try c.decodeIfPresent(String.self, forKey: .subjectName)
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? true
    }

    init(id: String, convID: String, kind: String = "text", sender: String = "", senderName: String = "",
         mine: Bool = false, ts: Int64, text: String = "", replyTo: String? = nil, attachments: [Attachment] = [],
         reactions: [String: [String]] = [:], edited: Bool = false, deleted: Bool = false, state: String = "received",
         deliveredTo: [String] = [], readBy: [String] = [], expireSecs: Int = 0, expiresAt: Int64? = nil,
         system: String? = nil, subjectName: String? = nil, read: Bool = true) {
        self.id = id
        self.convID = convID
        self.kind = kind
        self.sender = sender
        self.senderName = senderName
        self.mine = mine
        self.ts = ts
        self.text = text
        self.replyTo = replyTo
        self.attachments = attachments
        self.reactions = reactions
        self.edited = edited
        self.deleted = deleted
        self.state = state
        self.deliveredTo = deliveredTo
        self.readBy = readBy
        self.expireSecs = expireSecs
        self.expiresAt = expiresAt
        self.system = system
        self.subjectName = subjectName
        self.read = read
    }
}

struct MessagePage: Codable, Sendable, Equatable {
    var messages: [MessageView]
    var more: Bool
}

struct SentMessage: Codable, Sendable, Equatable { var id: String }

// MARK: - Message backup (archive.*)

/// `archive.status`, and the answer to `archive.set_enabled`.
struct ArchiveStatus: Codable, Sendable, Equatable {
    var enabled: Bool
    /// Unix milliseconds of the last successful backup, or nil when there has been none.
    var lastSuccess: Int64?
    /// Bytes this device last stored on the server.
    var size: Int64
    /// The engine's sentence from the last failed attempt.
    var lastError: String?
    var due: Bool
    /// The sentence shown while backups are on.
    var notice: String

    enum CodingKeys: String, CodingKey {
        case enabled, lastSuccess = "last_success", size, lastError = "last_error", due, notice
    }

    init(enabled: Bool, lastSuccess: Int64? = nil, size: Int64 = 0, lastError: String? = nil, due: Bool = false,
         notice: String = "") {
        self.enabled = enabled
        self.lastSuccess = lastSuccess
        self.size = size
        self.lastError = lastError
        self.due = due
        self.notice = notice
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        lastSuccess = try c.decodeIfPresent(Int64.self, forKey: .lastSuccess)
        size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        due = try c.decodeIfPresent(Bool.self, forKey: .due) ?? false
        notice = try c.decodeIfPresent(String.self, forKey: .notice) ?? ""
    }

    var lastSuccessDate: Date? { lastSuccess.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } }
}

struct ArchiveDue: Codable, Sendable, Equatable { var due: Bool }

/// `archive.backup_now`.
struct ArchiveBackup: Codable, Sendable, Equatable {
    var uploaded: Bool
    var message: String
    var size: Int64
    var conversations: Int
    var messages: Int
}

/// `archive.restore`.
struct ArchiveRestore: Codable, Sendable, Equatable {
    var found: Bool
    var conversations: Int
    var messages: Int
    var alreadyPresent: Int

    enum CodingKeys: String, CodingKey {
        case found, conversations, messages, alreadyPresent = "already_present"
    }
}

struct SyncWS: Codable, Sendable, Equatable {
    var url: String
    var token: String
}

struct SyncRun: Codable, Sendable, Equatable { var received: Int? }

struct DiagInfo: Codable, Sendable, Equatable {
    var engine: String?
    var `protocol`: Int?
    var conversations: Int?
    var messages: Int?
    var outbox: Int?
    var pendingCommits: Int?
    var undecryptable: Int?
    var lastSeq: Int64?
    var ackedSeq: Int64?

    enum CodingKeys: String, CodingKey {
        case engine, `protocol`, conversations, messages, outbox, pendingCommits = "pending_commits"
        case undecryptable, lastSeq = "last_seq", ackedSeq = "acked_seq"
    }
}

struct CallView: Codable, Sendable, Equatable {
    var callID: String
    var convID: String
    var video: Bool
    /// The media key exactly as the engine encodes it (base64url text). It is handed to LiveKit's
    /// shared-key provider as this string, never decoded here. It is never logged or written down.
    var key: String
    var keyIndex: Int
    var fromUser: String
    var startedTS: Int64
    var phase: String
    var ended: String?
    var joined: Bool
    var url: String?
    var token: String?
    var room: String?
    var identity: String?

    enum CodingKeys: String, CodingKey {
        case callID = "call_id", convID = "conv_id", video, key, keyIndex = "key_index", fromUser = "from_user"
        case startedTS = "started_ts", phase, ended, joined, url, token, room, identity
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        callID = try c.decode(String.self, forKey: .callID)
        convID = try c.decodeIfPresent(String.self, forKey: .convID) ?? ""
        video = try c.decodeIfPresent(Bool.self, forKey: .video) ?? false
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        keyIndex = try c.decodeIfPresent(Int.self, forKey: .keyIndex) ?? 0
        fromUser = try c.decodeIfPresent(String.self, forKey: .fromUser) ?? ""
        startedTS = try c.decodeIfPresent(Int64.self, forKey: .startedTS) ?? 0
        phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? "ringing"
        ended = try c.decodeIfPresent(String.self, forKey: .ended)
        joined = try c.decodeIfPresent(Bool.self, forKey: .joined) ?? false
        url = try c.decodeIfPresent(String.self, forKey: .url)
        token = try c.decodeIfPresent(String.self, forKey: .token)
        room = try c.decodeIfPresent(String.self, forKey: .room)
        identity = try c.decodeIfPresent(String.self, forKey: .identity)
    }

    var isEnded: Bool { phase == "ended" }
}

/// An event from the engine. Unknown kinds decode as `.unknown` and are ignored.
enum EngineEvent: Decodable, Sendable, Equatable {
    case convUpdated(convID: String)
    case convRemoved(convID: String)
    case msgAdded(convID: String, id: String)
    case msgUpdated(convID: String, id: String)
    case msgRemoved(convID: String, id: String)
    case typing(convID: String, userID: String, on: Bool)
    case callIncoming(CallView)
    case callUpdated(CallView)
    case identityChanged(username: String, oldUserID: String, newUserID: String)
    case securityNotice(convID: String, code: String, detail: String)
    case contactUpdated(userID: String)
    case devicesChanged(userID: String)
    case signedOut
    case storageFailed(message: String)
    case undecryptable(convID: String)
    case unknown(String)

    private enum Keys: String, CodingKey {
        case t, convID = "conv_id", id, userID = "user_id", on, call, username
        case oldUserID = "old_user_id", newUserID = "new_user_id", code, detail, message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let t = try c.decode(String.self, forKey: .t)
        func s(_ key: Keys) -> String { (try? c.decodeIfPresent(String.self, forKey: key)) ?? "" }
        switch t {
        case "conv_updated": self = .convUpdated(convID: s(.convID))
        case "conv_removed": self = .convRemoved(convID: s(.convID))
        case "msg_added": self = .msgAdded(convID: s(.convID), id: s(.id))
        case "msg_updated": self = .msgUpdated(convID: s(.convID), id: s(.id))
        case "msg_removed": self = .msgRemoved(convID: s(.convID), id: s(.id))
        case "typing":
            self = .typing(convID: s(.convID), userID: s(.userID),
                           on: (try? c.decodeIfPresent(Bool.self, forKey: .on)) ?? false)
        case "call_incoming": self = .callIncoming(try c.decode(CallView.self, forKey: .call))
        case "call_updated": self = .callUpdated(try c.decode(CallView.self, forKey: .call))
        case "identity_changed":
            self = .identityChanged(username: s(.username), oldUserID: s(.oldUserID), newUserID: s(.newUserID))
        case "security_notice": self = .securityNotice(convID: s(.convID), code: s(.code), detail: s(.detail))
        case "contact_updated": self = .contactUpdated(userID: s(.userID))
        case "devices_changed": self = .devicesChanged(userID: s(.userID))
        case "signed_out": self = .signedOut
        case "storage_failed": self = .storageFailed(message: s(.message))
        case "undecryptable": self = .undecryptable(convID: s(.convID))
        default: self = .unknown(t)
        }
    }
}

/// A minimal JSON value, used where the engine's shape varies.
enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

// MARK: - Parsing the engine's answer

enum EngineResponse {
    /// Splits `{"ok": ..., "events": [...], "pending": bool}` or `{"err": ..., "events": [...]}` into the result's raw
    /// JSON bytes (or the error) and the events. Pure, so it is unit-tested.
    static func parse(_ text: String) -> (result: Result<Data, EngineError>, events: [EngineEvent], pending: Bool) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
            return (.failure(EngineError(code: "host", message: "The engine sent an answer the app could not read.")), [], false)
        }
        let pending = (object["pending"] as? Bool) ?? false
        var events: [EngineEvent] = []
        if let raw = object["events"] as? [Any] {
            for item in raw {
                guard let itemData = try? JSONSerialization.data(withJSONObject: item),
                      let event = try? JSONDecoder().decode(EngineEvent.self, from: itemData) else { continue }
                events.append(event)
            }
        }
        if let err = object["err"] as? [String: Any] {
            return (.failure(EngineError(code: err["code"] as? String ?? "unknown",
                                         message: err["message"] as? String ?? "")), events, pending)
        }
        let ok = object["ok"] ?? NSNull()
        let okData = (try? JSONSerialization.data(withJSONObject: ok, options: [.fragmentsAllowed])) ?? Data("null".utf8)
        return (.success(okData), events, pending)
    }

    static func decode<R: Decodable>(_ type: R.Type, from data: Data) throws -> R {
        if R.self == Nothing.self { return Nothing() as! R }
        do {
            return try JSONDecoder().decode(R.self, from: data)
        } catch {
            throw EngineError(code: "host", message: "The engine's answer did not have the expected shape: \(error)")
        }
    }
}
