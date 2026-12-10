import Foundation

// Pure rules and wording for blocking and reporting people: no UI and no engine, so they are
// unit-tested in MiisiijTests/BlockAndReportTests.swift.

enum Support {
    /// Where reports and questions go. Shown in About and used for "Report".
    static let email = "carl@themildlyusefulcompany.com"
}

// MARK: - Reports

/// The email a report opens. It carries only who is reported and a place for the reporter's own
/// words: messages are end-to-end encrypted, so nothing from the conversation is attached.
struct ReportMail: Equatable {
    static let subject = "Miisiij report"
    static let describeLine = "Please describe the problem here:"

    var username: String
    var userID: String

    var recipient: String { Support.email }
    var subject: String { Self.subject }

    var body: String {
        """
        \(Self.describeLine)



        The person I am reporting:
        Username: \(username)
        User id: \(userID)
        """
    }

    /// A `mailto:` link with the same recipient, subject and body, for when Mail is not set up.
    var mailtoURL: URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = recipient
        components.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        // URLComponents leaves "+" alone, which mail apps read as a space; spaces become %20.
        return components.url
    }

    /// What the person reads before the email opens.
    static func explanation(name: String) -> String {
        "This opens an email to the people who make Miisiij with \(name)'s username. Messages are end-to-end encrypted, so nothing from the conversation is attached. If you want to show what they sent, paste it into the email yourself."
    }
}

// MARK: - Blocking

enum BlockRules {
    static func blockTitle(_ name: String) -> String { "Block \(name)" }
    static func unblockTitle(_ name: String) -> String { "Unblock \(name)" }
    static func reportTitle(_ name: String) -> String { "Report \(name)" }
    static func reportAndBlockTitle(_ name: String) -> String { "Report and block \(name)" }

    /// The confirmation, word for word.
    static func blockConfirmation(_ name: String) -> String {
        "You will not get messages or calls from \(name). They are not told."
    }

    /// Whether a person can be blocked or reported from here: never yourself, and only someone
    /// with a user id.
    static func canAct(on userID: String?, me: String?) -> Bool {
        guard let userID, !userID.isEmpty else { return false }
        return userID != me
    }

    /// Whether this conversation can be written to. A direct conversation with a blocked person is
    /// refused by the engine until they are unblocked, so the composer says so instead.
    static func canSend(in conversation: ConversationView) -> Bool {
        !(conversation.kind == "direct" && conversation.peerBlocked) && !conversation.left && conversation.blocked == nil
    }

    /// Whether the conversation list shows this conversation. Direct conversations with blocked
    /// people leave the list (the engine's `conv.list` does the same); groups stay.
    static func listed(_ conversation: ConversationView) -> Bool {
        !(conversation.kind == "direct" && conversation.peerBlocked)
    }

    /// The people on the Blocked people screen, by name.
    static func blockedPeople(_ contacts: [Contact]) -> [Contact] {
        contacts.filter(\.isBlocked).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
