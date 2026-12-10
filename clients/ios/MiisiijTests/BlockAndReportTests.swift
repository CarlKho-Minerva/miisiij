import XCTest
@testable import Miisiij

final class BlockAndReportTests: XCTestCase {
    // MARK: The report email

    func testReportMailCarriesOnlyWhoAndAPlaceToDescribe() {
        let mail = ReportMail(username: "tito.ben", userID: "u9f3a")
        XCTAssertEqual(mail.recipient, "carl@themildlyusefulcompany.com")
        XCTAssertEqual(mail.subject, "Miisiij report")
        XCTAssertEqual(mail.body, """
        Please describe the problem here:



        The person I am reporting:
        Username: tito.ben
        User id: u9f3a
        """)
    }

    func testReportMailtoLinkIsEncoded() throws {
        let url = try XCTUnwrap(ReportMail(username: "a b", userID: "u1").mailtoURL)
        XCTAssertTrue(url.absoluteString.hasPrefix("mailto:carl@themildlyusefulcompany.com?subject=Miisiij%20report&body="))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.queryItems?.first { $0.name == "body" }?.value,
                       ReportMail(username: "a b", userID: "u1").body)
    }

    func testReportExplanationSaysNothingIsAttached() {
        let text = ReportMail.explanation(name: "Tito Ben")
        XCTAssertTrue(text.contains("end-to-end encrypted"))
        XCTAssertTrue(text.contains("nothing from the conversation is attached"))
        XCTAssertTrue(text.contains("Tito Ben"))
    }

    // MARK: Blocking rules

    func testBlockWording() {
        XCTAssertEqual(BlockRules.blockTitle("Tito Ben"), "Block Tito Ben")
        XCTAssertEqual(BlockRules.unblockTitle("Tito Ben"), "Unblock Tito Ben")
        XCTAssertEqual(BlockRules.blockConfirmation("Tito Ben"),
                       "You will not get messages or calls from Tito Ben. They are not told.")
    }

    func testNobodyBlocksThemselves() {
        XCTAssertFalse(BlockRules.canAct(on: "u1", me: "u1"))
        XCTAssertFalse(BlockRules.canAct(on: nil, me: "u1"))
        XCTAssertFalse(BlockRules.canAct(on: "", me: "u1"))
        XCTAssertTrue(BlockRules.canAct(on: "u2", me: "u1"))
    }

    func testBlockedDirectConversationLeavesTheListAndRefusesSending() {
        let blocked = ConversationView(id: "c1", kind: "direct", title: "Tito Ben", peer: "u2", peerBlocked: true)
        let open = ConversationView(id: "c2", kind: "direct", title: "Mama", peer: "u3")
        let group = ConversationView(id: "c3", kind: "group", title: "Family", peerBlocked: true)
        XCTAssertFalse(BlockRules.listed(blocked))
        XCTAssertFalse(BlockRules.canSend(in: blocked))
        XCTAssertTrue(BlockRules.listed(open))
        XCTAssertTrue(BlockRules.canSend(in: open))
        // Groups stay, even with a blocked person in them.
        XCTAssertTrue(BlockRules.listed(group))
        XCTAssertTrue(BlockRules.canSend(in: group))
    }

    func testPeerBlockedDecodesAndDefaultsToFalse() throws {
        let with = try JSONDecoder().decode(ConversationView.self,
                                            from: Data(#"{"id":"c","kind":"direct","peer_blocked":true}"#.utf8))
        XCTAssertTrue(with.peerBlocked)
        let without = try JSONDecoder().decode(ConversationView.self, from: Data(#"{"id":"c"}"#.utf8))
        XCTAssertFalse(without.peerBlocked)
    }

    func testBlockedPeopleListComesFromContacts() throws {
        let json = #"""
        [{"user_id":"u2","username":"tito.ben","display_name":"Tito Ben","verified":false,"blocked":true},
         {"user_id":"u3","username":"mama","display_name":"Mama","verified":true,"blocked":false},
         {"user_id":"u4","username":"ana","display_name":"Ana","verified":false,"blocked":true},
         {"user_id":"u5","username":"papa","display_name":"Papa","verified":false}]
        """#
        let contacts = try JSONDecoder().decode([Contact].self, from: Data(json.utf8))
        XCTAssertEqual(BlockRules.blockedPeople(contacts).map(\.username), ["ana", "tito.ben"])
        XCTAssertFalse(contacts[3].isBlocked)
    }
}
