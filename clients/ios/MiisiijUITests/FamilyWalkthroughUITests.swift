import XCTest

/// The family-code walkthrough on real simulators against a real server, one step per test so a
/// host script can run each step on the simulator it belongs to (and the call's two sides at the
/// same time). Also makes the App Store screenshots. Every step is skipped unless its settings are
/// given as TEST_RUNNER_ variables:
///
///   MIISIIJ_W_CODE, _USER, _NAME      onboard by typing an invitation code (no server typed)
///   MIISIIJ_W_USER, _NAME             onboard from a link the host already opened (simctl openurl)
///   MIISIIJ_W_CHAT, _TEXT, _EXPECT    open a conversation, send a text, wait for a reply
///   MIISIIJ_W_CHAT, _CALL_SECONDS     call, or answer, and stay in the call
///   MIISIIJ_W_SHOTS                   folder for screenshots, when a step takes them
///   MIISIIJ_W_DELETE                  delete the account through Settings
final class FamilyWalkthroughUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: Steps

    /// The owner types the invitation code (the server is left to the default), registers, starts a
    /// family group with only themselves, lands on its code, and copies the link for the host.
    func testW1OwnerStartsFamily() throws {
        guard let code = env["MIISIIJ_W_CODE"], let user = env["MIISIIJ_W_USER"], let name = env["MIISIIJ_W_NAME"] else {
            throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_CODE, _USER and _NAME.")
        }
        let app = XCUIApplication()
        app.launch()
        tap(app.buttons["Paste an invitation link"])
        tap(app.buttons["I have a code instead"])
        XCTAssertFalse(app.textFields["Server address"].exists, "no server field unless Advanced is opened")
        type(code, into: app.textFields["Invitation code"])
        if let server = env["MIISIIJ_W_SERVER"] {
            // Rehearsals against a local server only; the real walkthrough leaves the default.
            tap(app.buttons["Advanced"])
            type(server, into: app.textFields["Server address"])
        }
        tap(app.buttons["Continue"])
        tap(app.buttons["Join"], timeout: 20)
        register(app, user: user, name: name)

        tap(app.buttons["Start a family group"], timeout: 30)
        XCTAssertEqual(app.textFields["Group name"].value as? String, "Family")
        tap(app.buttons["Start the group"])
        XCTAssertTrue(app.staticTexts["The family code"].waitForExistence(timeout: 30), "goes straight to the family code")
        let validity = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Anyone who scans this code joins the family. It works for 10 people'")).firstMatch
        XCTAssertTrue(validity.waitForExistence(timeout: 5))
        shot("05-family-code")
        tap(app.buttons["Copy link"])
        sleep(1)
    }

    /// Someone new, after the host opened the family link with `simctl openurl`: the invitation is
    /// already open, they register, and the app opens the family as soon as it arrives.
    func testW2JoinFromOpenedLink() throws {
        guard env["MIISIIJ_W_CODE"] == nil, let user = env["MIISIIJ_W_USER"], let name = env["MIISIIJ_W_NAME"] else {
            throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_USER and _NAME, without _CODE.")
        }
        // iOS asks "Open in Miisiij?" for a miisiij:// link opened from outside; a person taps Open.
        let open = springboard.buttons["Open"]
        if open.waitForExistence(timeout: 5) { open.tap() }
        let app = XCUIApplication()
        _ = app.wait(for: .runningForeground, timeout: 15)
        let invited = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'invited you.'")).firstMatch
        XCTAssertTrue(invited.waitForExistence(timeout: 30), "the opened link shows who invited")
        if let inviter = env["MIISIIJ_W_INVITER"] {
            // A one-person invitation: no group, and the conversation with the inviter is listed.
            tap(app.buttons["Join"])
            register(app, user: user, name: name)
            shot("ipad-after-join")
            XCTAssertTrue(row(inviter, in: app).waitForExistence(timeout: 60), "the conversation with the inviter starts at once")
            return
        }
        let group = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'you are added to their group'")).firstMatch
        XCTAssertTrue(group.exists, "the invitation says the person joins a group")
        tap(app.buttons["Join"])
        register(app, user: user, name: name)
        let header = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Family.'")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 90), "the family group opens once the owner's phone lets them in")
    }

    /// Where a reviewer finds Report and Block: the conversation's details. Opens each dialog,
    /// checks its words, and cancels; "Write the report" is pressed to reach the email step.
    func testW8ReportAndBlockAreReachable() throws {
        guard let chat = env["MIISIIJ_W_SAFETY"] else { throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_SAFETY.") }
        let app = XCUIApplication()
        app.launch()
        open(chat, in: app)
        // The header (avatar, name, subtitle) opens details; its label is the name, then the subtitle if any.
        tap(app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", chat, chat + ".")).firstMatch)
        for _ in 0..<4 where !app.buttons["Report \(chat)"].exists { app.swipeUp() }
        shot("safety-section")
        XCTAssertTrue(app.buttons["Block \(chat)"].exists)
        XCTAssertTrue(app.buttons["Report and block \(chat)"].exists)

        tap(app.buttons["Report \(chat)"])
        let explanation = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'nothing from the conversation is attached'")).firstMatch
        XCTAssertTrue(explanation.waitForExistence(timeout: 5), "the report dialog says nothing is attached")
        shot("report-dialog")
        tap(app.buttons["Write the report"])
        // No mail account in a simulator: the app says where to write instead (or a mail app opens).
        let fallback = app.alerts["Send the report by email"]
        if fallback.waitForExistence(timeout: 8) {
            XCTAssertTrue(fallback.staticTexts.matching(NSPredicate(format: "label CONTAINS 'carl@themildlyusefulcompany.com'")).firstMatch.exists)
            shot("report-fallback")
            fallback.buttons["OK"].tap()
        }
        app.activate()

        tap(app.buttons["Block \(chat)"])
        let confirmation = app.staticTexts["You will not get messages or calls from \(chat). They are not told."]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5), "the block confirmation says exactly what happens")
        shot("block-dialog")
        // On iPhone the dialog has Cancel; on iPad it is a popover that a tap outside dismisses.
        if app.buttons["Cancel"].exists {
            app.buttons["Cancel"].tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap()
        }
        XCTAssertTrue(app.buttons["Block \(chat)"].waitForExistence(timeout: 5), "nobody was blocked")
    }

    /// Opens a conversation by title, optionally sends a text, optionally waits for a text.
    func testW3Message() throws {
        guard let chat = env["MIISIIJ_W_CHAT"], env["MIISIIJ_W_TEXT"] != nil || env["MIISIIJ_W_EXPECT"] != nil else {
            throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_CHAT and _TEXT or _EXPECT.")
        }
        let app = XCUIApplication()
        app.launch()   // from the conversation list
        open(chat, in: app)
        if let text = env["MIISIIJ_W_TEXT"] {
            let composer = app.textViews["Message"].exists ? app.textViews["Message"] : app.textFields["Message"]
            type(text, into: composer)
            tap(app.buttons["Send"])
            XCTAssertTrue(bubble(text, in: app).waitForExistence(timeout: 15), "the sent message shows")
        }
        if let expected = env["MIISIIJ_W_EXPECT"] {
            XCTAssertTrue(bubble(expected, in: app).waitForExistence(timeout: 60), "the other side's message arrives")
        }
        sleep(2)
        shot("chat")
    }

    /// Places a voice call from a conversation and stays in it.
    func testW4Call() throws {
        guard let chat = env["MIISIIJ_W_CHAT"], let seconds = env["MIISIIJ_W_CALL_SECONDS"].flatMap(Double.init) else {
            throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_CHAT and _CALL_SECONDS.")
        }
        let app = XCUIApplication()
        app.launch()   // from the conversation list
        open(chat, in: app)
        tap(app.buttons["Start a voice call"])
        denyMicrophone()
        waitForEncryptedCall(app)
        Thread.sleep(forTimeInterval: 4)
        shot("04-call")
        let details = app.buttons["Connection details"]
        if details.exists {
            details.tap()
            sleep(1)
            shot("call-details")
            details.tap()
        }
        Thread.sleep(forTimeInterval: seconds)
        tap(app.buttons["Hang up"])
        sleep(4)
    }

    /// Answers the next incoming call and stays until the other side hangs up.
    func testW5Answer() throws {
        guard env["MIISIIJ_W_ANSWER"] != nil else { throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_ANSWER.") }
        let app = XCUIApplication()
        app.activate()
        tap(app.buttons["Answer"], timeout: 90)
        denyMicrophone()
        waitForEncryptedCall(app)
        shot("answer")
        // The caller hangs up; the call screen goes away by itself.
        let hangUp = app.buttons["Hang up"]
        let deadline = Date().addingTimeInterval(120)
        while hangUp.exists, Date() < deadline { sleep(1) }
        XCTAssertFalse(hangUp.exists, "the call ended when the caller hung up")
    }

    /// The store screenshots that are not taken during the steps above.
    func testW6StoreScreens() throws {
        guard env["MIISIIJ_W_SHOTS"] != nil, let direct = env["MIISIIJ_W_DIRECT"] else {
            throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_SHOTS and _DIRECT.")
        }
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(row("Family", in: app).waitForExistence(timeout: 30))
        sleep(3)
        shot("01-conversations")
        open("Family", in: app)
        sleep(3)
        shot("02-family-chat")
        tap(app.buttons["Back"])   // the chat header's round back button
        open(direct, in: app)
        sleep(4)
        shot("03-direct-chat")
        tap(app.buttons["Back"])   // the chat header's round back button
        tap(app.buttons["Settings"])
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Privacy and security'")).firstMatch)
        sleep(2)
        shot("06-privacy")
    }

    /// Deletes the account through Settings: the gear, "Delete my account", then the confirmation.
    func testW7DeleteAccount() throws {
        guard env["MIISIIJ_W_DELETE"] != nil else { throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_DELETE.") }
        let app = XCUIApplication()
        app.launch()
        tap(app.buttons["Settings"], timeout: 30)
        // At the bottom of Settings; on a small screen it is below the fold.
        for _ in 0..<4 where !app.buttons["Delete my account"].exists { app.swipeUp() }
        tap(app.buttons["Delete my account"])
        let sheet = app.sheets.firstMatch.exists ? app.sheets.firstMatch : app
        tap(sheet.buttons["Delete my account"].firstMatch)
        XCTAssertTrue(app.buttons["Scan a code"].waitForExistence(timeout: 30), "back at the start, with no account")
    }

    /// After deleting accounts: each username must no longer be found on the server.
    func testW9DeletedUsernamesAreGone() throws {
        guard let names = env["MIISIIJ_W_GONE"]?.split(separator: ",").map(String.init), !names.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_MIISIIJ_W_GONE.")
        }
        let app = XCUIApplication()
        app.launch()
        tap(app.buttons["New conversation or invitation"], timeout: 30)
        tap(app.buttons["New conversation"])
        let field = app.textFields["Username"]
        for name in names {
            tap(field)
            if let current = field.value as? String, !current.isEmpty, current != "Username" {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
            }
            field.typeText(name)
            tap(app.buttons["Find"])
            let problem = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Problem:'")).firstMatch
            XCTAssertTrue(problem.waitForExistence(timeout: 20), "\(name) is not found any more")
            print("GONE-CHECK \(name): \(problem.label)")
            XCTAssertFalse(app.buttons["Start conversation"].exists, "\(name) must not be found")
        }
        shot("gone-check")
    }

    // MARK: Helpers

    private func register(_ app: XCUIApplication, user: String, name: String) {
        type(user, into: app.textFields["Username"])
        tap(app.buttons["Continue"])
        type(name, into: app.textFields["Your name"])
        tap(app.buttons["Create my account"])
        // Right after joining, iOS asks about notifications once.
        let alert = springboard.alerts.matching(NSPredicate(format: "label CONTAINS[c] 'notifications'")).firstMatch
        if alert.waitForExistence(timeout: 15) { alert.buttons["Allow"].tap() }
    }

    private func row(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title + ".")).firstMatch
    }

    private func open(_ title: String, in app: XCUIApplication) {
        tap(row(title, in: app), timeout: 30)
    }

    private func bubble(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// The simulated iPhone asks for the microphone; "Don't Allow" keeps it from asking the Mac.
    private func denyMicrophone() {
        let alert = springboard.alerts.matching(NSPredicate(format: "label CONTAINS[c] 'microphone'")).firstMatch
        if alert.waitForExistence(timeout: 6) {
            alert.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch.tap()
        }
    }

    private func waitForEncryptedCall(_ app: XCUIApplication) {
        let encrypted = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'This call is end-to-end encrypted.'")).firstMatch
        XCTAssertTrue(encrypted.waitForExistence(timeout: 60), "the call screen says encrypted only after encryption is confirmed")
        let timer = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Call time'")).firstMatch
        XCTAssertTrue(timer.waitForExistence(timeout: 60), "the call shows as connected")
    }

    private func tap(_ element: XCUIElement, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        if !element.waitForExistence(timeout: timeout) {
            // Say what was on screen instead, so a failure explains itself.
            shot("missing-element")
            print("SCREEN-AT-FAILURE\n" + XCUIApplication().debugDescription)
        }
        XCTAssertTrue(element.exists, "missing: \(element)", file: file, line: line)
        element.tap()
    }

    private func type(_ text: String, into field: XCUIElement) {
        tap(field)
        field.typeText(text)
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = env["MIISIIJ_W_SHOTS"] {
            try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
    }
}
