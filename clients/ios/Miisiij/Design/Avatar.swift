import CryptoKit
import Foundation
import SwiftUI

/// The avatar colours: twelve flat colours from tokens.md, in an order chosen so that neighbours
/// look different. White initials on every one.
enum AvatarPalette {
    /// The palette's twelve colours (Theme.avatarColours), in the order newcomers receive them.
    static var colours: [UInt32] { Theme.avatarColours }

    /// The colour this device shows for `seed`.
    @MainActor
    static func colour(for seed: String) -> Color {
        Color(uiColor: UIColor(hex: colours[AvatarColours.shared.index(for: seed)]))
    }

    /// One letter for a one-word name ("Lola" is L), first and last initials for more ("Tito Ben" is TB).
    static func monogram(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0.isWhitespace })
            .compactMap { word in word.first { $0.isLetter || $0.isNumber } }
        guard let first = words.first else { return "" }
        if words.count >= 2, let last = words.last {
            return (String(first) + String(last)).uppercased()
        }
        return String(first).uppercased()
    }
}

/// This device's lasting colour list. The first time it sees someone (its own account included),
/// they get the least-used colour, the earliest in the palette's order when several are equally
/// unused; after that their colour never changes. So the first five people are terracotta, cobalt,
/// green, rose and ochre, and a family of up to twelve never shares a colour.
///
/// The list reveals no user ids: each entry is keyed by an HMAC-SHA256 of the id under a random key
/// made once per install and kept only in this phone's Keychain. The app has no encrypted store for
/// local settings (the engine's store holds messages only), so the list lives in UserDefaults.
@MainActor
final class AvatarColours {
    static let shared = AvatarColours(defaults: .standard, key: AvatarColours.installKey())

    /// v2: the ordered palette. v1 (a colour preferred from the id's hash) never shipped and is
    /// dropped, not migrated.
    static let storageKey = "AvatarColourMap.v2"
    private let defaults: UserDefaults
    private let key: SymmetricKey
    /// HMAC tag (hex) to colour index.
    private var map: [String: Int]
    /// Raw seed to index, for this run only, so drawing does not recompute the HMAC.
    private var cache: [String: Int] = [:]

    init(defaults: UserDefaults, key: SymmetricKey) {
        self.defaults = defaults
        self.key = key
        defaults.removeObject(forKey: "AvatarColourMap.v1")
        self.map = (defaults.dictionary(forKey: Self.storageKey) as? [String: Int]) ?? [:]
    }

    func index(for seed: String) -> Int {
        if let known = cache[seed] { return known }
        let tag = tag(for: seed)
        let chosen: Int
        if let stored = map[tag], AvatarPalette.colours.indices.contains(stored) {
            chosen = stored
        } else {
            chosen = leastUsed()
            map[tag] = chosen
            defaults.set(map, forKey: Self.storageKey)
        }
        cache[seed] = chosen
        return chosen
    }

    /// The least-used colour, the earliest in the order on a tie.
    private func leastUsed() -> Int {
        let count = AvatarPalette.colours.count
        var uses = [Int](repeating: 0, count: count)
        for value in map.values where value >= 0 && value < count { uses[value] += 1 }
        let least = uses.min() ?? 0
        return uses.firstIndex(of: least) ?? 0
    }

    private func tag(for seed: String) -> String {
        let normalised = seed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mac = HMAC<SHA256>.authenticationCode(for: Data(normalised.utf8), using: key)
        return Data(mac).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The per-install key, made once and kept in the Keychain. If the Keychain cannot be read, a
    /// key for this run only: colours stay stable while the app runs, and nothing is written that
    /// could reveal an id.
    private static func installKey() -> SymmetricKey {
        if let data = try? StorageKey.loadOrCreate(account: "avatar-colours") {
            return SymmetricKey(data: data)
        }
        return SymmetricKey(size: .bits256)
    }
}

/// One person's avatar: a flat colour circle and their initials in white.
struct Avatar: View {
    /// The stable user id (or conversation id for a group's own avatar).
    let seed: String
    let name: String
    var size: CGFloat = 48
    /// Shown instead of initials when there is no name, or for a group with nobody in it yet.
    var symbol: String?

    var body: some View {
        let letters = AvatarPalette.monogram(name)
        ZStack {
            Circle().fill(AvatarPalette.colour(for: seed))
            if let symbol = symbol ?? (letters.isEmpty ? "person.fill" : nil) {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.40, weight: .medium))
                    .foregroundStyle(Color.white)
            } else {
                Text(letters)
                    .font(.system(size: size * (letters.count > 1 ? 0.36 : 0.42), weight: .medium))
                    .foregroundStyle(Color.white)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .padding(size * 0.08)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A group's avatar: three overlapping circles (one on top, two below), each with a page-coloured
/// ring so they read apart.
struct GroupAvatar: View {
    let seed: String
    /// (user id, name), at most three are drawn.
    let members: [(id: String, name: String)]
    var size: CGFloat = 48

    var body: some View {
        let shown = Array(members.prefix(3))
        let small = size * 0.5
        ZStack(alignment: .topLeading) {
            switch shown.count {
            case 0:
                Avatar(seed: seed, name: "", size: size, symbol: "person.2.fill")
            case 1:
                Avatar(seed: shown[0].id, name: shown[0].name, size: size)
            case 2:
                ringed(shown[0], size * 0.62)
                ringed(shown[1], size * 0.62).offset(x: size * 0.38, y: size * 0.38)
            default:
                ringed(shown[0], small).offset(x: size * 0.25, y: size * 0.02)
                ringed(shown[1], small).offset(x: size * 0.02, y: size * 0.46)
                ringed(shown[2], small).offset(x: size * 0.48, y: size * 0.46)
            }
        }
        .frame(width: size, height: size, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    /// A small avatar with a 1.5 pt page-coloured ring.
    private func ringed(_ member: (id: String, name: String), _ side: CGFloat) -> some View {
        Avatar(seed: member.id, name: member.name, size: side)
            .background(Circle().fill(Theme.Page.background).padding(-1.5))
    }
}

/// The avatar for a conversation: the other person, or a group's cluster.
struct ConversationAvatar: View {
    let conversation: ConversationView
    var size: CGFloat = 48

    var body: some View {
        if conversation.isGroup {
            GroupAvatar(seed: conversation.id, members: Self.clusterMembers(conversation), size: size)
        } else {
            Avatar(seed: Self.personSeed(conversation), name: ConversationNames.title(conversation), size: size)
        }
    }

    /// The other members first (by name), then me, so the cluster shows the family.
    static func clusterMembers(_ conversation: ConversationView) -> [(id: String, name: String)] {
        let others = conversation.otherMembers.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let me = conversation.members.filter(\.me)
        return (others + me).map { (id: $0.userID, name: $0.name) }
    }

    /// The other person's user id: the same colour they have everywhere else.
    static func personSeed(_ conversation: ConversationView) -> String {
        conversation.peer ?? conversation.otherMembers.first?.userID ?? conversation.id
    }
}

/// The name a conversation is shown with.
enum ConversationNames {
    static func title(_ conversation: ConversationView) -> String {
        if !conversation.title.isEmpty { return conversation.title }
        let names = conversation.otherMembers.map(\.name).filter { !$0.isEmpty }
        return names.isEmpty ? "Conversation" : names.joined(separator: ", ")
    }
}

#Preview("Avatars") {
    HStack(spacing: 12) {
        Avatar(seed: "u-lola", name: "Lola")
        Avatar(seed: "u-ben", name: "Tito Ben")
        GroupAvatar(seed: "g1", members: [("a", "Mama"), ("b", "Papa"), ("c", "Lola")])
        GroupAvatar(seed: "g2", members: [])
    }
    .padding()
    .miiPage()
}
