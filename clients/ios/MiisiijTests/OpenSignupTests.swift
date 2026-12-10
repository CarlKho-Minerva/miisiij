import XCTest
@testable import Miisiij

/// Starting without an invitation: what the first screen offers, the suggested family name, and the
/// engine's refusal sentences.
final class OpenSignupTests: XCTestCase {
    private func info(_ json: String) throws -> ServerInfo {
        try JSONDecoder().decode(ServerInfo.self, from: Data(json.utf8))
    }

    // MARK: The first screen

    func testOpenServerOffersANewFamily() throws {
        let door = SignupDoor.from(.success(try info(#"{"name":"miisiij","protocol":1,"open_signup":true}"#)))
        XCTAssertEqual(door, .open)
        XCTAssertTrue(door.offersNewFamily)
        XCTAssertTrue(door.firstScreenSentence.hasPrefix("Start a family of your own"))
    }

    func testClosedServerKeepsTheInvitationScreen() throws {
        let door = SignupDoor.from(.success(try info(#"{"name":"miisiij","protocol":1,"open_signup":false}"#)))
        XCTAssertEqual(door, .closed)
        XCTAssertFalse(door.offersNewFamily)
        XCTAssertTrue(door.firstScreenSentence.hasPrefix("Miisiij has no sign-up page."))
    }

    func testOlderServerWithoutTheFieldReadsAsClosed() throws {
        let decoded = try info(#"{"name":"miisiij","protocol":1,"version":"0.1.0","max_blob_bytes":104857600,"calls_enabled":true,"push":{"apns":false,"fcm":false}}"#)
        XCTAssertNil(decoded.openSignup)
        XCTAssertEqual(SignupDoor.from(.success(decoded)), .closed)
    }

    func testUnreachableServerReadsAsClosed() {
        let door = SignupDoor.from(.failure(EngineError(code: "network", message: "connection refused")))
        XCTAssertEqual(door, .closed)
        XCTAssertFalse(door.offersNewFamily)
        XCTAssertEqual(door.firstScreenSentence, SignupDoor.closed.firstScreenSentence)
    }

    func testBeforeTheAnswerTheScreenIsTheInvitationOne() {
        XCTAssertFalse(SignupDoor.unknown.offersNewFamily)
        XCTAssertEqual(SignupDoor.unknown.firstScreenSentence, SignupDoor.closed.firstScreenSentence)
    }

    func testFirstScreenSentencesArePlain() {
        for door in [SignupDoor.open, .closed] {
            let text = door.firstScreenSentence
            XCTAssertFalse(text.contains("!"))
            XCTAssertFalse(text.contains("\u{2014}"))
            XCTAssertFalse(text.contains("\u{2013}"))
            XCTAssertTrue(text.hasSuffix("."))
        }
    }

    // MARK: The suggested family name

    func testSuggestionUsesTheSurname() {
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "Ana Reyes"), "The Reyes family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "  Maria  Clara  Santos "), "The Santos family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "Jose Rizal Jr."), "The Rizal family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "Mary O'Brien"), "The O'Brien family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "Kim Ji-woo"), "The Ji-woo family")
    }

    func testSuggestionWithoutASurnameIsFamily() {
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "Lola"), "Family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: ""), "Family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "   "), "Family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "Ana B"), "Family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "Ana 2"), "Family")
        XCTAssertEqual(FamilyWording.suggestedFamilyName(displayName: "Papa \u{1F600}"), "Family")
    }

    // MARK: How a family's name reads

    func testFamilyNamesReadAsFamilies() {
        XCTAssertTrue(FamilyWording.isFamily("The Reyes family"))
        XCTAssertTrue(FamilyWording.isFamily("Family"))
        XCTAssertFalse(FamilyWording.isFamily("Cousins"))
        XCTAssertFalse(FamilyWording.isFamily("Familyfun"))
        XCTAssertEqual(FamilyWording.codeTitle("The Reyes family"), "The Reyes family code")
        XCTAssertEqual(FamilyWording.codeTitle("Reyes family"), "The Reyes family code")
        XCTAssertEqual(FamilyWording.codeTitle("Family"), "The family code")
        XCTAssertEqual(FamilyWording.groupPhrase("The Reyes family"), "the Reyes family")
        XCTAssertEqual(FamilyWording.groupPhrase("Cousins"), "Cousins")
        XCTAssertEqual(FamilyWording.waitingToJoin(groupName: "The Reyes family", inviterName: "Ana"),
                       "You will be added to the Reyes family as soon as Ana's phone is online.")
    }

    // MARK: The engine's sentences, shown as they are

    func testRefusalSentencesComeFromTheEngine() {
        let sentences = [
            "signup_closed": "This server is not taking new families right now. Ask someone who uses it for an invitation.",
            "signup_full": "This server is full and is not taking new families. Ask someone who uses it for an invitation.",
            "signup_limited": "Too many new accounts were made from this network today. Try again tomorrow, or ask someone who uses this server for an invitation.",
            "account_storage_full": "Your attachment storage on this server is full. Attachments are removed 30 days after they are sent, which makes room again.",
        ]
        for (code, sentence) in sentences {
            XCTAssertEqual(EngineError(code: code, message: sentence).sentence, sentence, code)
        }
        XCTAssertTrue(SignupDoor.isRefusal("signup_closed"))
        XCTAssertTrue(SignupDoor.isRefusal("signup_full"))
        XCTAssertTrue(SignupDoor.isRefusal("signup_limited"))
        XCTAssertFalse(SignupDoor.isRefusal("username_taken"))
        XCTAssertFalse(SignupDoor.isRefusal("account_storage_full"))
    }
}
