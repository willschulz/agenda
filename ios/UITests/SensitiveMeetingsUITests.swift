import XCTest

/// Sensitive meetings (iPhone Labs): the switch in Meetings › Settings ›
/// Labs, the Sensitive row in a meeting's details, and the list's label.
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

    /// Off (the default): no Sensitive row anywhere.
    func testOffShowsNothing() {
        app.launchArguments += ["-agenda.labs.sensitiveMeetings", "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["record-meeting"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.switches["meeting-sensitive"].exists)
        app.swipeUp()
        let past = app.staticTexts["Weekly sync"]
        XCTAssertTrue(past.waitForExistence(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["meeting-sensitive-label"].exists)
        past.tap()
        XCTAssertTrue(app.buttons["meeting-participants"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.switches["meeting-sensitive"].exists)
    }

    /// Turned on in Labs; marking a past meeting labels it in the list, and
    /// unmarking takes the label away.
    func testMarkAndUnmarkAMeeting() {
        app.launch()
        XCTAssertTrue(app.buttons["record-meeting"].waitForExistence(timeout: 10))
        app.buttons["Meeting settings"].tap()
        let lab = app.switches["labs-sensitive-meetings"]
        for _ in 0..<6 where !(lab.exists && lab.isHittable) { app.swipeUp() }
        XCTAssertTrue(lab.exists)
        lab.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["labs-sensitive-meetings-show-me"].waitForExistence(timeout: 3))
        shot("labs")
        app.navigationBars["Meeting settings"].buttons["Done"].tap()
        XCTAssertTrue(waitForAbsence(app.navigationBars["Meeting settings"]))

        // The New meeting details offer it now.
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

        // Switch it off again, so the simulator's other tests start as usual.
        app.buttons["Meeting settings"].tap()
        for _ in 0..<6 where !(lab.exists && lab.isHittable) { app.swipeUp() }
        lab.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(waitForAbsence(app.buttons["labs-sensitive-meetings-show-me"]))
        app.navigationBars["Meeting settings"].buttons["Done"].tap()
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
