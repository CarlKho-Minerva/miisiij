import Foundation

// Pure chat logic with no UI and no engine: unit-tested in MiisiijTests/ChatLogicTests.swift.

// MARK: - System notices

enum SystemNotice {
    /// Turns a system message's tag into one plain sentence. `sender` did it, `text` names the user it
    /// was done to (or carries a number for timers and calls), `subjectName` is that user's name.
    static func sentence(for message: MessageView, myUserID: String?) -> String {
        let actorIsMe = message.mine || (myUserID != nil && message.sender == myUserID)
        let actor = actorIsMe ? "You" : name(message.senderName)
        let subjectIsMe = myUserID != nil && message.text == myUserID
        let subject = subjectIsMe ? "you" : name(message.subjectName ?? "")
        switch message.system ?? "" {
        case "member_added":
            return "\(actor) added \(subject)."
        case "member_removed":
            return "\(actor) removed \(subject)."
        case "member_left":
            return actorIsMe ? "You left." : "\(actor) left."
        case "removed":
            return actorIsMe ? "You were removed from this conversation." : "\(actor) removed you from this conversation."
        case "device_added":
            return actorIsMe ? "You added a new device." : "\(actor) added a new device. Their safety number is the same."
        case "device_removed":
            return actorIsMe ? "You removed a device." : "\(actor) removed a device."
        case "timer_changed":
            let seconds = Int(message.text) ?? 0
            if seconds <= 0 {
                return "\(actor) turned off disappearing messages."
            }
            return "\(actor) set messages to disappear after \(DisappearingTimer.label(seconds: seconds))."
        case "call_missed", "call_missed_video":
            let kind = message.system == "call_missed_video" ? "video call" : "call"
            // The sender of a missed-call notice is the caller.
            return actorIsMe ? "Your \(kind) was missed." : "You missed a \(kind) from \(actor)."
        case "call_ended", "call_ended_video":
            let kind = message.system == "call_ended_video" ? "Video call" : "Call"
            let duration = Int(message.text).map { CallDuration.spoken(milliseconds: $0) }
            return duration.map { "\(kind) ended after \($0)." } ?? "\(kind) ended."
        case "call_unanswered", "call_unanswered_video":
            let kind = message.system == "call_unanswered_video" ? "video call" : "call"
            return actorIsMe ? "Nobody answered your \(kind)." : "\(actor) called. Nobody answered this \(kind)."
        case "call_failed":
            // Accepted, but the sound never got through.
            return "The call could not connect."
        case "call_failed_video":
            return "The video call could not connect."
        default:
            // A tag this version does not know. Its text may be an id or a number, never a sentence.
            return "Something changed in this conversation."
        }
    }

    private static func name(_ raw: String) -> String {
        raw.isEmpty ? "Someone" : raw
    }
}

enum DisappearingTimer {
    /// The choices offered in the timer menu, in seconds. 0 is off.
    static let choices: [Int] = [0, 300, 3600, 28_800, 86_400, 604_800, 2_419_200]

    static func label(seconds: Int) -> String {
        switch seconds {
        case ..<1: return "off"
        case 1..<60: return seconds == 1 ? "1 second" : "\(seconds) seconds"
        case 60..<3600:
            let m = seconds / 60
            return m == 1 ? "1 minute" : "\(m) minutes"
        case 3600..<86_400:
            let h = seconds / 3600
            return h == 1 ? "1 hour" : "\(h) hours"
        case 86_400..<604_800:
            let d = seconds / 86_400
            return d == 1 ? "1 day" : "\(d) days"
        default:
            let w = seconds / 604_800
            return w == 1 ? "1 week" : "\(w) weeks"
        }
    }
}

enum CallDuration {
    /// "2 minutes 5 seconds", "45 seconds", "1 hour 3 minutes".
    static func spoken(milliseconds: Int) -> String {
        let total = max(0, milliseconds / 1000)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        func unit(_ n: Int, _ word: String) -> String { n == 1 ? "1 \(word)" : "\(n) \(word)s" }
        if h > 0 { return m > 0 ? "\(unit(h, "hour")) \(unit(m, "minute"))" : unit(h, "hour") }
        if m > 0 { return s > 0 ? "\(unit(m, "minute")) \(unit(s, "second"))" : unit(m, "minute") }
        return unit(s, "second")
    }

    /// "0:05", "12:34", "1:02:03" for the call timer.
    static func clock(seconds: Int) -> String {
        let total = max(0, seconds)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Grouping and day separators

/// One row in the chat transcript.
enum ChatRow: Identifiable, Equatable {
    case day(id: String, label: String)
    case notice(MessageView)
    case message(MessageView, position: BubblePosition, showSender: Bool)

    var id: String {
        switch self {
        case .day(let id, _): return "day-" + id
        case .notice(let m): return m.id
        case .message(let m, _, _): return m.id
        }
    }
}

/// Where a bubble sits in a run of messages from one sender, so corners and spacing can follow.
enum BubblePosition: Equatable {
    case single, first, middle, last
}

enum MessageGrouping {
    /// Messages from one sender less than this far apart share a group.
    static let groupGap: TimeInterval = 5 * 60

    static func rows(for messages: [MessageView], isGroup: Bool, calendar: Calendar = .current,
                     now: Date = Date(), locale: Locale = .current) -> [ChatRow] {
        var rows: [ChatRow] = []
        var lastDay: DateComponents?
        // Indices of the messages in the current run (text messages only).
        var run: [Int] = []
        var pending: [(MessageView, Bool)] = []

        func flushRun() {
            for (offset, item) in pending.enumerated() {
                let position: BubblePosition
                if pending.count == 1 { position = .single }
                else if offset == 0 { position = .first }
                else if offset == pending.count - 1 { position = .last }
                else { position = .middle }
                rows.append(.message(item.0, position: position, showSender: item.1))
            }
            pending.removeAll()
            run.removeAll()
        }

        for (index, message) in messages.enumerated() {
            let day = calendar.dateComponents([.year, .month, .day], from: message.date)
            if day != lastDay {
                flushRun()
                lastDay = day
                rows.append(.day(id: "\(day.year ?? 0)-\(day.month ?? 0)-\(day.day ?? 0)",
                                 label: dayLabel(message.date, calendar: calendar, now: now, locale: locale)))
            }
            if message.isSystem {
                flushRun()
                rows.append(.notice(message))
                continue
            }
            if let previous = pending.last?.0,
               previous.sender == message.sender,
               message.date.timeIntervalSince(previous.date) < groupGap {
                pending.append((message, false))
            } else {
                flushRun()
                pending.append((message, isGroup && !message.mine))
            }
            run.append(index)
        }
        flushRun()
        return rows
    }

    static func dayLabel(_ date: Date, calendar: Calendar = .current, now: Date = Date(), locale: Locale = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "EEEEdMMMM" : "EEEEdMMMMyyyy")
        return formatter.string(from: date)
    }
}

// MARK: - Relative time for the conversation list

enum RelativeTime {
    static func short(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min" }
        // Under six hours: "1 h", "3 h", as in the design. Older times today show the clock.
        if seconds < 6 * 3600 { return "\(Int(seconds / 3600)) h" }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.timeStyle = .short
            formatter.dateStyle = .none
        } else if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                                     to: calendar.startOfDay(for: now)).day, days < 7 {
            if days == 1 { return "Yesterday" }
            formatter.setLocalizedDateFormatFromTemplate("EEEE")
        } else {
            formatter.dateStyle = .short
            formatter.timeStyle = .none
        }
        return formatter.string(from: date)
    }
}

// MARK: - Message previews

enum MessagePreview {
    /// One line for the conversation list and for notifications.
    static func line(for message: MessageView?, myUserID: String?) -> String {
        guard let message else { return "No messages yet." }
        if message.deleted { return message.mine ? "You deleted a message." : "This message was deleted." }
        if message.isSystem { return SystemNotice.sentence(for: message, myUserID: myUserID) }
        let prefix = message.mine ? "You: " : ""
        if !message.text.isEmpty { return prefix + message.text }
        if let attachment = message.attachments.first {
            if attachment.isVoice { return prefix + "Voice message" }
            if attachment.isImage { return prefix + "Photo" }
            if attachment.isVideo { return prefix + "Video" }
            return prefix + (attachment.name ?? "File")
        }
        return prefix + "Message"
    }
}

// MARK: - Links and server addresses

struct InviteLink: Equatable, Sendable {
    var server: String
    var code: String
    var inviterUserID: String?
    /// The group token of a family code (`#<inviter>.<token>`). Nil for a one-person invitation.
    var groupToken: String? = nil

    /// Splits a link's fragment into the inviter's user id and, for a group link, its token:
    /// `<inviter>` or `<inviter>.<token>`. The fragment is never sent to the server.
    static func splitFragment(_ fragment: String?) -> (inviter: String?, token: String?) {
        guard let fragment = fragment?.trimmingCharacters(in: .whitespacesAndNewlines), !fragment.isEmpty else {
            return (nil, nil)
        }
        guard let dot = fragment.firstIndex(of: ".") else { return (fragment, nil) }
        let inviter = String(fragment[..<dot])
        let token = String(fragment[fragment.index(after: dot)...])
        return (inviter.isEmpty ? nil : inviter, token.isEmpty ? nil : token)
    }

    /// Parses `https://<server>/i/<code>#<inviter>` and `miisiij://i/<code>?server=<host>#<inviter>`,
    /// each also with `#<inviter>.<token>` for a group. Accepts surrounding whitespace and a link
    /// pasted inside other text.
    static func parse(_ raw: String) -> InviteLink? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .first(where: { $0.contains("/i/") || $0.hasPrefix("miisiij:") }) ?? trimmed
        guard let components = URLComponents(string: candidate), let scheme = components.scheme?.lowercased() else { return nil }
        let (inviter, token) = splitFragment(components.fragment)
        if scheme == "miisiij" {
            // miisiij://i/<code>?server=<host>  -> host is "i", path is "/<code>"
            guard components.host?.lowercased() == "i" else { return nil }
            let code = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !code.isEmpty, !code.contains("/"),
                  let server = components.queryItems?.first(where: { $0.name == "server" })?.value,
                  !server.isEmpty else { return nil }
            return InviteLink(server: server, code: code, inviterUserID: inviter, groupToken: token)
        }
        guard scheme == "https" || scheme == "http", let host = components.host, !host.isEmpty else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, let index = parts.lastIndex(of: "i"), index + 1 < parts.count else { return nil }
        let code = parts[index + 1]
        guard !code.isEmpty else { return nil }
        var server = "\(scheme)://\(host)"
        if let port = components.port { server += ":\(port)" }
        // A server installed under a path prefix keeps it.
        let prefix = parts[..<index].joined(separator: "/")
        if !prefix.isEmpty { server += "/" + prefix }
        return InviteLink(server: server, code: code, inviterUserID: inviter, groupToken: token)
    }

    /// The link as text again, for showing in a field.
    var text: String {
        var fragment = inviterUserID ?? ""
        if let groupToken, !fragment.isEmpty { fragment += "." + groupToken }
        let base = server.lowercased().hasPrefix("http") ? server : "https://" + server
        return "\(base)/i/\(code)" + (fragment.isEmpty ? "" : "#\(fragment)")
    }
}

enum ServerAddress {
    /// Normalises a typed server address. `host`, `host:port` and `https://` URLs are accepted.
    /// Plain `http://` is accepted only when `allowInsecure` is true (Debug builds, for the
    /// development server); Release builds talk to servers over HTTPS only.
    static func normalize(_ raw: String, allowInsecure: Bool) -> Result<String, EngineError> {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty else { return .failure(.host("Type the server address.")) }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") {
            guard allowInsecure else {
                return .failure(.host("This server address uses plain http. Miisiij only connects to servers over https."))
            }
            return .success(text)
        }
        if !lower.hasPrefix("https://") { text = "https://" + text }
        guard let url = URL(string: text), url.host != nil else {
            return .failure(.host("That does not look like a server address."))
        }
        return .success(text)
    }

    static var allowsInsecure: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}

// MARK: - Safety numbers

enum SafetyNumberFormat {
    /// Splits the engine's digits into twelve groups of five. Whitespace in the input is ignored.
    static func groups(_ digits: String) -> [String] {
        let clean = digits.filter(\.isNumber)
        var groups: [String] = []
        var current = ""
        for character in clean {
            current.append(character)
            if current.count == 5 {
                groups.append(current)
                current = ""
            }
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }
}

// MARK: - Reactions

enum Reactions {
    static let quick = ["👍", "❤️", "😂", "😮", "😢", "🙏"]

    /// Reactions grouped by emoji with counts, ordered by count then first appearance in `quick`.
    static func summary(_ reactions: [String: [String]], myUserID: String?) -> [(emoji: String, count: Int, mine: Bool)] {
        var counts: [String: (Int, Bool)] = [:]
        for (user, emojis) in reactions {
            for emoji in emojis {
                let current = counts[emoji] ?? (0, false)
                counts[emoji] = (current.0 + 1, current.1 || user == myUserID)
            }
        }
        return counts.map { (emoji: $0.key, count: $0.value.0, mine: $0.value.1) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                let li = quick.firstIndex(of: lhs.emoji) ?? Int.max
                let ri = quick.firstIndex(of: rhs.emoji) ?? Int.max
                return li == ri ? lhs.emoji < rhs.emoji : li < ri
            }
    }
}

// MARK: - Delivery state

enum DeliveryState: Equatable {
    case sending, sent, delivered, read, failed

    static func of(_ message: MessageView, otherMemberCount: Int) -> DeliveryState {
        switch message.state {
        case "sending": return .sending
        case "failed": return .failed
        default:
            let others = max(1, otherMemberCount)
            if message.readBy.count >= others { return .read }
            if message.deliveredTo.count >= others { return .delivered }
            return .sent
        }
    }

    var words: String {
        switch self {
        case .sending: return "Sending"
        case .sent: return "Sent"
        case .delivered: return "Delivered"
        case .read: return "Read"
        case .failed: return "Not sent"
        }
    }
}
