import XCTest

/// A real walk through the app on a simulator, against the local server: onboarding with an
/// invitation link typed into the field, a message, then a voice call to the peer.
/// Needs TEST_RUNNER_MIISIIJ_UI_INVITE (an invitation link from the peer) and, optionally,
/// TEST_RUNNER_MIISIIJ_UI_SHOTS (a folder for screenshots) and TEST_RUNNER_MIISIIJ_UI_CALL_SECONDS.
final class OnboardingWalkthroughUITests: XCTestCase {
    private var shots: String?

    private func shot(_ app: XCUIApplication, _ name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots {
            try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: shots).appendingPathComponent("\(name).png"))
        }
    }

    func testOnboardMessageAndCall() throws {
        let env = ProcessInfo.processInfo.environment
        guard let invite = env["MIISIIJ_UI_INVITE"] else { throw XCTSkip("Set TEST_RUNNER_MIISIIJ_UI_INVITE.") }
        shots = env["MIISIIJ_UI_SHOTS"]
        let callSeconds = Double(env["MIISIIJ_UI_CALL_SECONDS"] ?? "20") ?? 20
        let username = "nico" + String(Int(Date().timeIntervalSince1970) % 100_000)

        let app = XCUIApplication()
        app.launch()

        app.buttons["Paste an invitation link"].tap()
        let linkField = app.textFields["Invitation link"]
        XCTAssertTrue(linkField.waitForExistence(timeout: 5))
        linkField.tap()
        linkField.typeText(invite)
        shot(app, "03-invitation-link")
        app.buttons["Continue"].tap()

        XCTAssertTrue(app.staticTexts["mira invited you."].waitForExistence(timeout: 15), "the inviter is shown")
        shot(app, "04-invited-by")
        app.buttons["Join"].tap()

        let usernameField = app.textFields["Username"]
        XCTAssertTrue(usernameField.waitForExistence(timeout: 5))
        usernameField.tap()
        usernameField.typeText(username)
        shot(app, "05-username")
        app.buttons["Continue"].tap()

        let nameField = app.textFields["Your name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.tap()
        nameField.typeText("Nico")
        shot(app, "06-display-name")
        app.buttons["Create my account"].tap()

        // Right after joining, iOS asks about notifications once.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let notificationsAlert = springboard.alerts.matching(NSPredicate(format: "label CONTAINS[c] 'notifications'")).firstMatch
        if notificationsAlert.waitForExistence(timeout: 8) { notificationsAlert.buttons["Allow"].tap() }

        // Registered, and the conversation with the inviter exists at once.
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'mira'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the conversation with the inviter appears")
        sleep(2)
        shot(app, "07-conversations")
        row.tap()

        let composer = app.textViews["Message"].exists ? app.textViews["Message"] : app.textFields["Message"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        composer.tap()
        composer.typeText("Kumusta. This is the iPhone app.")
        app.buttons["Send"].tap()
        let bubble = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Kumusta. This is the iPhone app.'")).firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10), "the sent message shows")
        sleep(3)
        shot(app, "08-chat")

        app.buttons["Start a voice call"].tap()
        // The simulated iPhone asks for the microphone the first time. "Don't Allow" keeps the
        // simulator from asking the Mac for its microphone; the call still connects, receive-only.
        let microphoneAlert = springboard.alerts.matching(NSPredicate(format: "label CONTAINS[c] 'microphone'")).firstMatch
        if microphoneAlert.waitForExistence(timeout: 5) {
            microphoneAlert.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch.tap()
        }
        let encrypted = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'end-to-end encrypted'")).firstMatch
        let connected = encrypted.waitForExistence(timeout: 30)
        shot(app, "09-call")
        XCTAssertTrue(connected, "the call shows End-to-end encrypted, which it does only after the room confirms encryption")
        let timer = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Call time'")).firstMatch
        XCTAssertTrue(timer.waitForExistence(timeout: 20), "the caller shows the call as connected once the engine says the other side answered")
        // Keep the call up so the host can read call-diag.json and the LiveKit room.
        Thread.sleep(forTimeInterval: callSeconds)
        if app.buttons["Connection details"].exists { app.buttons["Connection details"].tap() }
        sleep(2)
        shot(app, "10-call-details")
        app.buttons["Hang up"].tap()
        sleep(3)
        shot(app, "11-after-call")
    }
}
