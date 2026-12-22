import XCTest

/// Sensitive meetings on the iPhone: the Sensitive row on the New meeting
/// screen and in a meeting's details, and the list's label.
final class SensitiveMeetingsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += [
            "-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES",
            "-AgendaOpenMeetings", "YES", "-AgendaResetMeetings", "YES",
            "-AgendaMeetingSamples", "YES",
        ]
    }

    /// Marking a past meeting labels it in the list, and unmarking takes
    /// the label away. Meeting settings has no Labs any more.
    func testMarkAndUnmarkAMeeting() {
        app.launch()
        XCTAssertTrue(app.buttons["record-meeting"].waitForExistence(timeout: 10))
        app.buttons["Meeting settings"].tap()
        XCTAssertTrue(app.navigationBars["Meeting settings"].waitForExistence(timeout: 3))
        for _ in 0..<4 { app.swipeUp() }
        XCTAssertFalse(app.switches["labs-sensitive-meetings"].exists)
        XCTAssertFalse(app.switches["labs-shared-meetings"].exists)
        XCTAssertFalse(app.staticTexts["Labs"].exists, "no Labs heading in Meeting settings")
        shot("settings-bottom")
        app.navigationBars["Meeting settings"].buttons["Done"].tap()
        XCTAssertTrue(waitForAbsence(app.navigationBars["Meeting settings"]))

        // The New meeting details offer it.
        let draftToggle = app.switches["meeting-sensitive"]
        XCTAssertTrue(draftToggle.waitForExistence(timeout: 3))
        shot("new-meeting")

        app.swipeUp()
        let past = app.staticTexts["Weekly sync"]
        XCTAssertTrue(past.waitForExistence(timeout: 3))
        past.tap()
        let toggle = app.switches["meeting-sensitive"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 3))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["meeting-sensitive-note"].waitForExistence(timeout: 3))
        XCTAssertEqual(toggle.value as? String, "1")
        shot("meeting-marked")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let label = app.descendants(matching: .any)["meeting-sensitive-label"]
        XCTAssertTrue(label.waitForExistence(timeout: 3))
        shot("list-label")

        past.tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 3))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(past.waitForExistence(timeout: 3))
        XCTAssertFalse(label.exists)
    }

    private func waitForAbsence(_ element: XCUIElement) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: element)], timeout: 5) == .completed
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["AGENDA_UITEST_SHOTS"] {
            try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("sensitive-\(name).png"))
        }
    }
}
