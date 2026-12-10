import XCTest

/// Design screenshots and the swipe-back check, driven by a plan so one run can visit many screens.
/// Skipped unless TEST_RUNNER_MIISIIJ_D_PLAN is given. Settings (as TEST_RUNNER_ variables):
///
///   MIISIIJ_D_ARGS    launch arguments, separated by "|" (for example the Debug sample-call hook)
///   MIISIIJ_D_SHOTS   folder the screenshots are written to
///   MIISIIJ_D_ATTACH  set to drive the app as it is running instead of relaunching it
///   MIISIIJ_D_PLAN    steps separated by "|":
///       shot:<name>        take a screenshot
///       open:<title>       tap the conversation row whose label starts with "<title>."
///       tap:<label>        tap the button with that accessibility label
///       press:<prefix>     tap the button whose label starts with the text
///       field:<label>=<t>  type into the text field with that label (or the multi-line field)
///       switch:<label>     flip the switch with that label
///       value:<label>      print the value of the element with that label to the log
///       scroll             swipe up once
///       dismiss            swipe down (closes a sheet)
///       type:<text>        type into the message field
///       wait:<seconds>     pause
///       swipeback          swipe from the left edge, as a person going back does
///       expect:<label>     fail unless an element with that label (or starting with it) appears
///       absent:<label>     fail if a button with that label shows within three seconds
///       await:<text>       wait up to five minutes for an element whose label contains it
///       allow              answer the notifications question with Allow, if it is showing
///       maybe:<label>      tap a button with that label in the app or a system alert, if one appears
///       dump               print the screen's elements to the log
///       alert:<label>      tap the button with that label inside an alert or action sheet
final class DesignScreensUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() {
        continueAfterFailure = false
    }

    func testD1FollowPlan() throws {
        guard let plan = env["MIISIIJ_D_PLAN"] else { throw XCTSkip("Set TEST_RUNNER_MIISIIJ_D_PLAN.") }
        let app = XCUIApplication()
        if let args = env["MIISIIJ_D_ARGS"], !args.isEmpty {
            app.launchArguments = args.split(separator: "|").map(String.init)
        }
        if let attach = env["MIISIIJ_D_ATTACH"], !attach.isEmpty {
            // Drive the app as it is (a call already ringing or running), without relaunching it.
            app.activate()
        } else {
            app.launch()
        }
        for step in plan.split(separator: "|").map(String.init) {
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            let verb = parts[0]
            let value = parts.count > 1 ? parts[1] : ""
            switch verb {
            case "shot":
                shot(value)
            case "open":
                let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", value + ".")).firstMatch
                tap(row, timeout: 30)
            case "tap":
                tap(app.buttons[value].firstMatch, timeout: 15)
            case "press":
                // A button whose label starts with the text (settings rows carry a subtitle).
                tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", value)).firstMatch, timeout: 15)
            case "scroll":
                app.swipeUp()
                Thread.sleep(forTimeInterval: 0.6)
            case "dismiss":
                app.swipeDown(velocity: .fast)
                Thread.sleep(forTimeInterval: 0.8)
            case "field":
                // field:<label>=<text>: type into the text field with that label.
                let pair = value.split(separator: "=", maxSplits: 1).map(String.init)
                let single = app.textFields[pair[0]]
                let field = single.waitForExistence(timeout: 5) ? single : app.textViews[pair[0]]
                tap(field, timeout: 15)
                field.typeText(pair.count > 1 ? pair[1] : "")
            case "switch":
                let toggle = app.switches[value].firstMatch
                if !toggle.waitForExistence(timeout: 15) { shot("missing-element") }
                XCTAssertTrue(toggle.exists, "missing switch \(value)")
                // The switch sits at the trailing end of its row.
                toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
                Thread.sleep(forTimeInterval: 0.6)
            case "value":
                // The element with that label that carries a value (not a title with the same words).
                let matches = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", value))
                XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 15), "expected \(value) on screen")
                let values = matches.allElementsBoundByIndex.compactMap { $0.value as? String }.filter { !$0.isEmpty }
                print("ELEMENT-VALUE \(value): \(values.first ?? "")")
            case "type":
                let field = app.textViews["Message"].exists ? app.textViews["Message"] : app.textFields["Message"]
                tap(field)
                field.typeText(value)
            case "wait":
                Thread.sleep(forTimeInterval: Double(value) ?? 1)
            case "swipeback":
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: end)
                Thread.sleep(forTimeInterval: 1)
            case "expect":
                let element = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", value, value + ".")).firstMatch
                XCTAssertTrue(element.waitForExistence(timeout: 15), "expected \(value) on screen")
            case "absent":
                let button = app.buttons[value].firstMatch
                XCTAssertFalse(button.waitForExistence(timeout: 3), "\(value) should not be on screen")
            case "await":
                // Long waits for seeded data: up to five minutes.
                let element = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@ OR label CONTAINS %@", value, value + ".", value)).firstMatch
                XCTAssertTrue(element.waitForExistence(timeout: 300), "\(value) never appeared")
            case "maybe":
                let mine = app.buttons[value].firstMatch
                let system = springboard.buttons[value].firstMatch
                if mine.waitForExistence(timeout: 5) { mine.tap() } else if system.exists { system.tap() }
                Thread.sleep(forTimeInterval: 0.6)
            case "alert":
                let inAlert = app.alerts.buttons[value].firstMatch
                let inSheet = app.sheets.buttons[value].firstMatch
                if inAlert.waitForExistence(timeout: 10) { inAlert.tap() } else { tap(inSheet, timeout: 5) }
                Thread.sleep(forTimeInterval: 0.6)
            case "dump":
                print("SCREEN-DUMP\n" + app.debugDescription)
            case "allow":
                let alert = springboard.alerts.matching(NSPredicate(format: "label CONTAINS[c] 'notifications'")).firstMatch
                if alert.waitForExistence(timeout: 8) { alert.buttons["Allow"].tap() }
            default:
                XCTFail("unknown step \(step)")
            }
        }
    }

    private func tap(_ element: XCUIElement, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        if !element.waitForExistence(timeout: timeout) {
            shot("missing-element")
            print("SCREEN-AT-FAILURE\n" + XCUIApplication().debugDescription)
        }
        XCTAssertTrue(element.exists, "missing: \(element)", file: file, line: line)
        element.tap()
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = env["MIISIIJ_D_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
    }
}
