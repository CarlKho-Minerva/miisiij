import XCTest
@testable import Miisiij

/// "I run my own server" on the first screen: the three outcomes of asking that server, and the
/// address rules it shares with the rest of the app.
final class OwnServerTests: XCTestCase {
    private func info(_ json: String) throws -> ServerInfo {
        try JSONDecoder().decode(ServerInfo.self, from: Data(json.utf8))
    }

    func testOpenDoorStartsANewFamily() throws {
        let check = OwnServerCheck.from(.success(try info(#"{"name":"miisiij","protocol":1,"open_signup":true}"#)))
        XCTAssertEqual(check, .open)
        XCTAssertNil(check.sentence, "an open door moves straight on to the new family")
    }

    func testShutDoorNeedsAnInvitation() throws {
        let check = OwnServerCheck.from(.success(try info(#"{"name":"miisiij","protocol":1,"open_signup":false}"#)))
        XCTAssertEqual(check, .needsInvitation)
        XCTAssertEqual(check.sentence, "This server needs an invitation. Ask someone who uses it to send you one.")
        // An older server leaves the field out: invitation only.
        XCTAssertEqual(OwnServerCheck.from(.success(try info(#"{"name":"miisiij","protocol":1}"#))), .needsInvitation)
    }

    func testNoAnswerCanBeTriedAgain() {
        for error in [EngineError(code: "network", message: "connection refused"),
                      EngineError(code: "host", message: "The engine's answer did not have the expected shape")] {
            let check = OwnServerCheck.from(.failure(error))
            XCTAssertEqual(check, .unreachable)
            XCTAssertEqual(check.sentence, "Miisiij could not reach a Miisiij server at that address. Check the address and your connection, then try again.")
        }
    }

    func testAddressRules() {
        XCTAssertEqual(try? ServerAddress.normalize("chat.example.org", allowInsecure: false).get(), "https://chat.example.org")
        XCTAssertEqual(try? ServerAddress.normalize("https://chat.example.org/", allowInsecure: false).get(), "https://chat.example.org")
        // Release builds connect over https only.
        guard case .failure = ServerAddress.normalize("http://chat.example.org", allowInsecure: false) else { return XCTFail() }
        guard case .failure = ServerAddress.normalize("   ", allowInsecure: false) else { return XCTFail() }
        XCTAssertEqual(try? ServerAddress.normalize("http://127.0.0.1:7500", allowInsecure: true).get(), "http://127.0.0.1:7500")
    }

    func testSentencesArePlain() {
        for check in [OwnServerCheck.needsInvitation, .unreachable] {
            let text = check.sentence ?? ""
            XCTAssertFalse(text.contains("!"))
            XCTAssertFalse(text.contains("\u{2014}"))
            XCTAssertFalse(text.contains("\u{2013}"))
            XCTAssertTrue(text.hasSuffix("."))
        }
    }
}
