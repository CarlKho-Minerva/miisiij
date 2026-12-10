import CryptoKit
import XCTest
@testable import Miisiij

@MainActor
final class AvatarColourTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private let key = SymmetricKey(data: Data(repeating: 7, count: 32))

    override func setUp() async throws {
        suiteName = "AvatarColourTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func people(_ count: Int, prefix: String = "user") -> [String] {
        (0..<count).map { "\(prefix)-\($0)-\(UUID().uuidString)" }
    }

    func testTwelvePeopleGetTwelveDifferentColours() {
        let colours = AvatarColours(defaults: defaults, key: key)
        let indices = people(12).map { colours.index(for: $0) }
        XCTAssertEqual(Set(indices).count, 12)
    }

    func testColoursSurviveARelaunch() {
        let ids = people(20)
        let first = AvatarColours(defaults: defaults, key: key)
        let before = ids.map { first.index(for: $0) }
        let relaunched = AvatarColours(defaults: defaults, key: key)
        // Ask in a different order: an assignment must come from the stored list, not the order.
        let after = Dictionary(uniqueKeysWithValues: ids.reversed().map { ($0, relaunched.index(for: $0)) })
        XCTAssertEqual(before, ids.map { after[$0]! })
    }

    func testNewPeopleNeverMoveSomeoneElse() {
        let colours = AvatarColours(defaults: defaults, key: key)
        let family = people(5, prefix: "family")
        let before = family.map { colours.index(for: $0) }
        _ = people(30, prefix: "newcomer").map { colours.index(for: $0) }
        XCTAssertEqual(before, family.map { colours.index(for: $0) })
        let relaunched = AvatarColours(defaults: defaults, key: key)
        XCTAssertEqual(before, family.map { relaunched.index(for: $0) })
    }

    func testFirstFiveAreTerracottaCobaltGreenRoseOchre() {
        let colours = AvatarColours(defaults: defaults, key: key)
        // The first five take the first five colours in the palette's order (in palette 1:
        // terracotta, cobalt, green, rose, ochre; in clay: terracotta, dusty blue, sage, clay rose, ochre).
        XCTAssertEqual(people(5).map { colours.index(for: $0) }, [0, 1, 2, 3, 4])
        XCTAssertEqual(AvatarPalette.colours.count, 12)
    }

    func testThirteenthPersonSharesTheFirstColourOnly() {
        let colours = AvatarColours(defaults: defaults, key: key)
        _ = people(12).map { colours.index(for: $0) }
        XCTAssertEqual(colours.index(for: "late-\(UUID().uuidString)"), 0)
    }

    func testStoredListHoldsNoUserIDs() {
        let colours = AvatarColours(defaults: defaults, key: key)
        let ids = people(6)
        ids.forEach { _ = colours.index(for: $0) }
        let stored = defaults.dictionary(forKey: AvatarColours.storageKey) ?? [:]
        XCTAssertEqual(stored.count, 6)
        for id in ids {
            XCTAssertFalse(stored.keys.contains { $0.contains(id.lowercased()) || $0.contains(id) })
        }
    }

    func testRelativeTimeShowsHoursForTheLastSix() {
        let now = Date()
        XCTAssertEqual(RelativeTime.short(now.addingTimeInterval(-20), now: now), "now")
        XCTAssertEqual(RelativeTime.short(now.addingTimeInterval(-120), now: now), "2 min")
        XCTAssertEqual(RelativeTime.short(now.addingTimeInterval(-3_700), now: now), "1 h")
        XCTAssertEqual(RelativeTime.short(now.addingTimeInterval(-3 * 3_600 - 60), now: now), "3 h")
    }
}

final class MessageTimesTests: XCTestCase {
    private func message(_ id: String, at seconds: Int64) -> MessageView {
        MessageView(id: id, convID: "c", kind: "text", sender: "u1", senderName: "Lola",
                    mine: false, ts: seconds * 1000, text: "Hello", system: nil, subjectName: nil)
    }

    func testOnlyTheLastAndThoseBeforeAPauseShowTheTime() {
        let messages = [message("a", at: 0), message("b", at: 30), message("c", at: 90),
                        message("d", at: 90 + 6 * 60), message("e", at: 90 + 6 * 60 + 10)]
        XCTAssertEqual(MessageTimes.shown(messages), ["c", "e"])
        XCTAssertEqual(MessageTimes.shown([]), [])
    }
}
