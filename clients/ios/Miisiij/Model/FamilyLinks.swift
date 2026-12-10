import Foundation

// Pure logic for family codes, scanned codes and the default server: no UI and no engine, so it is
// unit-tested in MiisiijTests/FamilyLinksTests.swift.

// MARK: - The default server

enum DefaultServer {
    /// The server a person reaches when nothing names another one: a typed invitation code, adding a
    /// device, or restoring a recovery kit. A parent must never have to type a server address.
    static let host = "miisiij.carl.selfhost.imbue.com"

    /// The server a person reaches by default. Release builds always use `host`. Debug builds only:
    /// `-MiisiijDefaultServer <url>` points it at a local server for the simulator tests.
    static var server: String {
        #if DEBUG
        if let debug = UserDefaults.standard.string(forKey: "MiisiijDefaultServer"), !debug.isEmpty { return debug }
        #endif
        return host
    }

    /// The server to use: what the person typed under Advanced, or the default when they typed nothing.
    static func resolve(_ typed: String?) -> String {
        let text = typed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? server : text
    }

    /// An invitation from what was typed into the code field. A whole link pasted there is read as a
    /// link (it names its own server); a bare code goes to the server under Advanced, or the default.
    static func invitation(typedCode: String, typedServer: String?) -> InviteLink? {
        let code = typedCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return nil }
        if let link = InviteLink.parse(code), code.contains("/") { return link }
        guard !code.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "#" }) else { return nil }
        return InviteLink(server: resolve(typedServer), code: code, inviterUserID: nil)
    }
}

// MARK: - Universal links

enum UniversalLink {
    /// The invitation in a link that opened the app: a universal link
    /// (`https://<server>/i/<code>#...`) or the `miisiij://` scheme. Anything else is not for us.
    static func invitation(from url: URL) -> InviteLink? {
        guard let scheme = url.scheme?.lowercased(), ["https", "http", "miisiij"].contains(scheme) else { return nil }
        return InviteLink.parse(url.absoluteString)
    }
}

// MARK: - What a scanned code is

enum ScannedCode: Equatable {
    /// An invitation link, with or without a group token.
    case invitation(InviteLink)
    /// The code a new device shows so an existing one can add it to the account.
    case deviceLink(String)
    /// Something that is not a Miisiij code.
    case unknown

    static let deviceLinkPrefix = "miisiij-link:"

    static func classify(_ raw: String) -> ScannedCode {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix(deviceLinkPrefix), text.count > deviceLinkPrefix.count {
            return .deviceLink(text)
        }
        if let link = InviteLink.parse(text) { return .invitation(link) }
        return .unknown
    }
}

/// What the app does with a code, depending on whether this iPhone already has an account.
enum ScanAction: Equatable {
    /// No account yet: open the invitation in onboarding.
    case onboard(InviteLink)
    /// Signed in, a family code: ask to be let into the group, and connect to the inviter.
    case joinGroup(InviteLink)
    /// Signed in, a one-person invitation: start the conversation with the inviter.
    case connect(InviteLink)
    /// Signed in, a device code: confirm and add that device to this account.
    case approveDevice(String)
    /// A sentence to show instead.
    case explain(String)

    static func decide(_ code: ScannedCode, signedIn: Bool, myUserID: String? = nil) -> ScanAction {
        switch code {
        case .unknown:
            return .explain("That is not a Miisiij code. Ask the person who invited you to show their family code again.")
        case .deviceLink(let payload):
            return signedIn
                ? .approveDevice(payload)
                : .explain("That code is for adding a device to an account that already exists. To set up this iPhone, scan a family code or an invitation instead.")
        case .invitation(let link):
            guard signedIn else { return .onboard(link) }
            guard let inviter = link.inviterUserID, !inviter.isEmpty else {
                return .explain("That invitation is for someone new to Miisiij. You already have an account on this iPhone.")
            }
            if let myUserID, inviter == myUserID {
                return .explain("That is your own code. Show it to the person you want to add.")
            }
            return link.groupToken == nil ? .connect(link) : .joinGroup(link)
        }
    }
}

// MARK: - Wording

enum FamilyWording {
    /// A group titled Family, or named for a family ("The Reyes family"), reads as a family.
    static func isFamily(_ title: String) -> Bool {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isPlainFamily(clean) || clean.hasSuffix(" family")
    }

    private static func isPlainFamily(_ clean: String) -> Bool {
        clean == "family" || clean == "the family" || clean == "our family"
    }

    /// "the family", "the Reyes family", or the group's own name, for the middle of a sentence.
    static func groupPhrase(_ title: String?) -> String {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return "the group" }
        let lower = title.lowercased()
        if isPlainFamily(lower) { return "the family" }
        if lower.hasPrefix("the ") { return "the " + title.dropFirst(4) }
        if lower.hasSuffix(" family") { return "the " + title }
        return title
    }

    /// The heading of the QR screen: "The family code", "The Reyes family code", or "The code for Cousins".
    static func codeTitle(_ title: String) -> String {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if isPlainFamily(clean) { return "The family code" }
        let phrase = groupPhrase(title)
        if isFamily(title) { return phrase.prefix(1).uppercased() + phrase.dropFirst() + " code" }
        return "The code for \(phrase)"
    }

    /// The name offered for a new family, built from the person's own name: "The Reyes family"
    /// when the name has a surname, otherwise "Family".
    static func suggestedFamilyName(displayName: String) -> String {
        let suffixes: Set<String> = ["jr", "sr", "ii", "iii", "iv"]
        var words = displayName.split(whereSeparator: { $0.isWhitespace }).map {
            $0.trimmingCharacters(in: .punctuationCharacters)
        }.filter { !$0.isEmpty }
        while let last = words.last, words.count > 1, suffixes.contains(last.lowercased()) { words.removeLast() }
        guard words.count >= 2, let surname = words.last, surname.count >= 2,
              surname.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "'" }) else { return "Family" }
        return "The \(surname) family"
    }

    /// "Anyone who scans this code joins the family. It works for 10 people and stops working on
    /// Wednesday, 16 December."
    static func codeValidity(groupTitle: String, uses: Int, expires: Date,
                             calendar: Calendar = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEEdMMMM")
        let people = uses == 1 ? "1 person" : "\(uses) people"
        return "Anyone who scans this code joins \(groupPhrase(groupTitle)). It works for \(people) and stops working on \(formatter.string(from: expires))."
    }

    /// What a person sees after asking to join with a family code, until the group arrives.
    static func waitingToJoin(groupName: String?, inviterName: String?) -> String {
        let inviter = inviterName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let phone = (inviter?.isEmpty == false) ? "\(inviter!)'s phone" : "the phone of the person who invited you"
        return "You will be added to \(groupPhrase(groupName)) as soon as \(phone) is online."
    }
}

// MARK: - Starting without an invitation

/// Whether the default server lets a person start a family of their own (open sign-up). Until the
/// server answers, and when it cannot be reached or says no, the first screen is the invitation-only one.
enum SignupDoor: Equatable {
    case unknown
    case open
    case closed

    static func from(_ answer: Result<ServerInfo, Error>) -> SignupDoor {
        switch answer {
        case .success(let info): return info.openSignup == true ? .open : .closed
        case .failure: return .closed
        }
    }

    var offersNewFamily: Bool { self == .open }

    /// The sentence under the wordmark on the first screen, true in both states.
    var firstScreenSentence: String {
        offersNewFamily
            ? "Start a family of your own, or join one with a code or an invitation link. Your keys are made on this iPhone, and the server never sees them."
            : "Miisiij has no sign-up page. Someone in your family shows you their code or sends you an invitation link, or you add this iPhone from a device of your own."
    }

    /// The registration refusals that mean the door shut; the engine's sentence is shown as it is.
    static func isRefusal(_ code: String) -> Bool {
        code == "signup_closed" || code == "signup_full" || code == "signup_limited"
    }
}

// MARK: - A server the person runs

/// What the first screen's "I run my own server" learns from that server's `server.info`.
enum OwnServerCheck: Equatable {
    /// The door is open: start a new family there.
    case open
    /// It answered, and it takes new people only by invitation.
    case needsInvitation
    /// No answer, or not an answer a Miisiij server gives.
    case unreachable

    static func from(_ answer: Result<ServerInfo, Error>) -> OwnServerCheck {
        switch answer {
        case .success(let info): return info.openSignup == true ? .open : .needsInvitation
        case .failure: return .unreachable
        }
    }

    /// The sentence under the address field, for the two outcomes that stay on this screen.
    var sentence: String? {
        switch self {
        case .open: return nil
        case .needsInvitation: return "This server needs an invitation. Ask someone who uses it to send you one."
        case .unreachable: return "Miisiij could not reach a Miisiij server at that address. Check the address and your connection, then try again."
        }
    }
}

// MARK: - Calls

enum CallMedia {
    /// Whether media really flowed in a call: sound arrived, a video frame was decoded, or a member's
    /// track decrypted. When it never did, `call.end` gets `connected: false` and the conversation
    /// says the call could not connect instead of giving a duration.
    static func flowed(firstAudio: Date?, firstVideo: Date?, memberMediaDecrypted: Bool) -> Bool {
        firstAudio != nil || firstVideo != nil || memberMediaDecrypted
    }
}
