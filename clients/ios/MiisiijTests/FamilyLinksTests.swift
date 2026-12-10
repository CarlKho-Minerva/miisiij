import XCTest
@testable import Miisiij

final class FamilyLinksTests: XCTestCase {
    // MARK: Both fragment forms, with and without a group token

    func testHTTPSLinkWithInviterOnly() {
        let link = InviteLink.parse("https://miisiij.carl.selfhost.imbue.com/i/abcd2345#u7f3a")
        XCTAssertEqual(link, InviteLink(server: "https://miisiij.carl.selfhost.imbue.com", code: "abcd2345",
                                        inviterUserID: "u7f3a", groupToken: nil))
    }

    func testHTTPSLinkWithGroupToken() {
        let link = InviteLink.parse("https://miisiij.carl.selfhost.imbue.com/i/abcd2345#u7f3a.0a1b2c3d4e5f60718293a4b5c6d7e8f9")
        XCTAssertEqual(link?.inviterUserID, "u7f3a")
        XCTAssertEqual(link?.groupToken, "0a1b2c3d4e5f60718293a4b5c6d7e8f9") // gitleaks:allow (a made-up test token)
        XCTAssertEqual(link?.code, "abcd2345")
    }

    func testSchemeLinkWithAndWithoutToken() {
        XCTAssertEqual(InviteLink.parse("miisiij://i/abc?server=chat.example.org#u42.beef"),
                       InviteLink(server: "chat.example.org", code: "abc", inviterUserID: "u42", groupToken: "beef"))
        XCTAssertEqual(InviteLink.parse("miisiij://i/abc?server=chat.example.org#u42"),
                       InviteLink(server: "chat.example.org", code: "abc", inviterUserID: "u42", groupToken: nil))
    }

    func testLinkWithoutFragmentHasNeitherPart() {
        let link = InviteLink.parse("https://chat.example.org/i/abc")
        XCTAssertNil(link?.inviterUserID)
        XCTAssertNil(link?.groupToken)
    }

    func testFragmentEdgeCases() {
        XCTAssertTrue(InviteLink.splitFragment(nil) == (nil, nil))
        XCTAssertTrue(InviteLink.splitFragment("") == (nil, nil))
        XCTAssertTrue(InviteLink.splitFragment("u1.") == ("u1", nil))
        XCTAssertTrue(InviteLink.splitFragment(".tok") == (nil, "tok"))
        XCTAssertTrue(InviteLink.splitFragment("u1.tok") == ("u1", "tok"))
    }

    func testLinkTextRoundTrips() {
        let raw = "https://miisiij.carl.selfhost.imbue.com/i/abc#u1.tok"
        XCTAssertEqual(InviteLink.parse(raw)?.text, raw)
        XCTAssertEqual(InviteLink.parse(InviteLink.parse(raw)!.text), InviteLink.parse(raw))
    }

    // MARK: Universal links

    func testUniversalLinkFromURL() throws {
        let url = try XCTUnwrap(URL(string: "https://miisiij.carl.selfhost.imbue.com/i/abcd2345#u7f3a.beef"))
        let link = UniversalLink.invitation(from: url)
        XCTAssertEqual(link?.server, "https://miisiij.carl.selfhost.imbue.com")
        XCTAssertEqual(link?.inviterUserID, "u7f3a")
        XCTAssertEqual(link?.groupToken, "beef")
    }

    func testUniversalLinkIgnoresOtherPagesAndSchemes() throws {
        XCTAssertNil(UniversalLink.invitation(from: try XCTUnwrap(URL(string: "https://miisiij.carl.selfhost.imbue.com/"))))
        XCTAssertNil(UniversalLink.invitation(from: try XCTUnwrap(URL(string: "https://miisiij.carl.selfhost.imbue.com/about"))))
        XCTAssertNil(UniversalLink.invitation(from: try XCTUnwrap(URL(string: "mailto:a@b.c"))))
        XCTAssertNotNil(UniversalLink.invitation(from: try XCTUnwrap(URL(string: "miisiij://i/abc?server=x.org#u1"))))
    }

    // MARK: The default server

    func testDefaultServerWhenNothingTyped() {
        XCTAssertEqual(DefaultServer.resolve(nil), "miisiij.carl.selfhost.imbue.com")
        XCTAssertEqual(DefaultServer.resolve("   "), "miisiij.carl.selfhost.imbue.com")
        XCTAssertEqual(DefaultServer.resolve(" chat.example.org "), "chat.example.org")
    }

    func testTypedCodeUsesDefaultServer() {
        let link = DefaultServer.invitation(typedCode: " abcdefghijklmnopqrstuvwxyz ", typedServer: "")
        XCTAssertEqual(link, InviteLink(server: "miisiij.carl.selfhost.imbue.com", code: "abcdefghijklmnopqrstuvwxyz",
                                        inviterUserID: nil))
        XCTAssertEqual(try ServerAddress.normalize(link!.server, allowInsecure: false).get(),
                       "https://miisiij.carl.selfhost.imbue.com")
    }

    func testTypedCodeUsesAdvancedServer() {
        XCTAssertEqual(DefaultServer.invitation(typedCode: "abc", typedServer: "chat.example.org")?.server, "chat.example.org")
    }

    func testWholeLinkTypedIntoCodeFieldKeepsItsServerAndToken() {
        let link = DefaultServer.invitation(typedCode: "https://chat.example.org/i/abc#u1.tok", typedServer: "")
        XCTAssertEqual(link, InviteLink(server: "https://chat.example.org", code: "abc", inviterUserID: "u1", groupToken: "tok"))
    }

    func testTypedCodeRejectsNonsense() {
        XCTAssertNil(DefaultServer.invitation(typedCode: "", typedServer: nil))
        XCTAssertNil(DefaultServer.invitation(typedCode: "two words", typedServer: nil))
    }

    // MARK: The scan-result classifier

    func testClassifierRecognisesEachKind() {
        XCTAssertEqual(ScannedCode.classify("miisiij-link:eyJhIjoxfQ"), .deviceLink("miisiij-link:eyJhIjoxfQ"))
        XCTAssertEqual(ScannedCode.classify(" https://x.org/i/abc#u1.tok\n"),
                       .invitation(InviteLink(server: "https://x.org", code: "abc", inviterUserID: "u1", groupToken: "tok")))
        XCTAssertEqual(ScannedCode.classify("https://x.org/i/abc"),
                       .invitation(InviteLink(server: "https://x.org", code: "abc", inviterUserID: nil)))
        XCTAssertEqual(ScannedCode.classify("https://example.com/menu"), .unknown)
        XCTAssertEqual(ScannedCode.classify("miisiij-link:"), .unknown)
        XCTAssertEqual(ScannedCode.classify("WIFI:S:home;T:WPA;P:secret;;"), .unknown)
    }

    func testScanActionSignedOut() {
        let family = InviteLink(server: "https://x.org", code: "abc", inviterUserID: "u1", groupToken: "tok")
        XCTAssertEqual(ScanAction.decide(.invitation(family), signedIn: false), .onboard(family))
        if case .explain = ScanAction.decide(.deviceLink("miisiij-link:x"), signedIn: false) {} else {
            XCTFail("a device code cannot set up a new iPhone")
        }
        if case .explain = ScanAction.decide(.unknown, signedIn: false) {} else { XCTFail() }
    }

    func testScanActionSignedIn() {
        let family = InviteLink(server: "https://x.org", code: "abc", inviterUserID: "u1", groupToken: "tok")
        let personal = InviteLink(server: "https://x.org", code: "abc", inviterUserID: "u1")
        let anonymous = InviteLink(server: "https://x.org", code: "abc", inviterUserID: nil)
        XCTAssertEqual(ScanAction.decide(.invitation(family), signedIn: true, myUserID: "u9"), .joinGroup(family))
        XCTAssertEqual(ScanAction.decide(.invitation(personal), signedIn: true, myUserID: "u9"), .connect(personal))
        XCTAssertEqual(ScanAction.decide(.deviceLink("miisiij-link:x"), signedIn: true), .approveDevice("miisiij-link:x"))
        if case .explain = ScanAction.decide(.invitation(anonymous), signedIn: true) {} else { XCTFail() }
        // Your own family code does nothing to your own account.
        XCTAssertEqual(ScanAction.decide(.invitation(family), signedIn: true, myUserID: "u1"),
                       .explain("That is your own code. Show it to the person you want to add."))
    }

    // MARK: Wording

    func testWaitingSentence() {
        XCTAssertEqual(FamilyWording.waitingToJoin(groupName: "Family", inviterName: "Mama"),
                       "You will be added to the family as soon as Mama's phone is online.")
        XCTAssertEqual(FamilyWording.waitingToJoin(groupName: nil, inviterName: "Papa"),
                       "You will be added to the group as soon as Papa's phone is online.")
        XCTAssertEqual(FamilyWording.waitingToJoin(groupName: "Cousins", inviterName: nil),
                       "You will be added to Cousins as soon as the phone of the person who invited you is online.")
    }

    func testCodeScreenWording() {
        XCTAssertEqual(FamilyWording.codeTitle("Family"), "The family code")
        XCTAssertEqual(FamilyWording.codeTitle(" family "), "The family code")
        XCTAssertEqual(FamilyWording.codeTitle("Cousins"), "The code for Cousins")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let expires = Date(timeIntervalSince1970: 1_797_379_200) // 16 December 2026, a Wednesday
        let sentence = FamilyWording.codeValidity(groupTitle: "Family", uses: 10, expires: expires,
                                                  calendar: calendar, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(sentence, "Anyone who scans this code joins the family. It works for 10 people and stops working on Wednesday, December 16.")
        XCTAssertTrue(FamilyWording.codeValidity(groupTitle: "X", uses: 1, expires: expires, calendar: calendar)
            .contains("works for 1 person"))
    }

    // MARK: Calls

    func testCallFailedNotices() {
        let failed = MessageView(id: "1", convID: "c", kind: "system", sender: "u2", senderName: "Papa", ts: 0,
                                 text: "4000", system: "call_failed")
        XCTAssertEqual(SystemNotice.sentence(for: failed, myUserID: "u1"), "The call could not connect.")
        let video = MessageView(id: "2", convID: "c", kind: "system", sender: "u1", mine: true, ts: 0,
                                text: "4000", system: "call_failed_video")
        XCTAssertEqual(SystemNotice.sentence(for: video, myUserID: "u1"), "The video call could not connect.")
        XCTAssertEqual(MessagePreview.line(for: failed, myUserID: "u1"), "The call could not connect.")
    }

    func testMediaFlowedDecidesConnectedFlag() {
        XCTAssertFalse(CallMedia.flowed(firstAudio: nil, firstVideo: nil, memberMediaDecrypted: false))
        XCTAssertTrue(CallMedia.flowed(firstAudio: Date(), firstVideo: nil, memberMediaDecrypted: false))
        XCTAssertTrue(CallMedia.flowed(firstAudio: nil, firstVideo: Date(), memberMediaDecrypted: false))
        XCTAssertTrue(CallMedia.flowed(firstAudio: nil, firstVideo: nil, memberMediaDecrypted: true))
    }
}

final class Base64URLTests: XCTestCase {
    func testEncodesTheEngineWay() {
        XCTAssertEqual(Base64URL.encode(Data([0, 128, 255])), "AID_")
        XCTAssertEqual(Base64URL.encode(Data([251, 255])), "-_8")
        XCTAssertEqual(Base64URL.encode(Data()), "")
    }

    func testDecodesBothAlphabetsWithOrWithoutPadding() {
        XCTAssertEqual(Base64URL.decode("AID_"), Data([0, 128, 255]))
        XCTAssertEqual(Base64URL.decode("AID/"), Data([0, 128, 255]))
        XCTAssertEqual(Base64URL.decode("-_8"), Data([251, 255]))
        XCTAssertEqual(Base64URL.decode("+/8="), Data([251, 255]))
        XCTAssertNil(Base64URL.decode("A"))
    }

    func testAttachmentReadsEngineWaveformAndThumb() throws {
        let json = #"{"blob_id":"b","key":"k","sha256":"s","size":1,"mime":"audio/mp4","voice":true,"waveform":"AID_","thumb":"-_8"}"#
        let attachment = try JSONDecoder().decode(Attachment.self, from: Data(json.utf8))
        XCTAssertEqual(attachment.waveformBytes, [0, 128, 255])
        XCTAssertEqual(attachment.thumbData, Data([251, 255]))
    }
}
