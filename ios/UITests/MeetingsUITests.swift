import XCTest

/// The Meetings screen: Record first, optional details, past meetings below.
final class MeetingsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        // Unsigned simulator builds have no iCloud entitlement.
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += [
            "-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES",
            "-AgendaOpenMeetings", "YES", "-AgendaResetMeetings", "YES",
            "-AgendaMeetingSamples", "YES",
        ]
        app.launch()
        XCTAssertTrue(app.buttons["record-meeting"].waitForExistence(timeout: 10))
    }

    func testRecordComesFirstAndPastMeetingsFollow() {
        let record = app.buttons["record-meeting"]
        XCTAssertTrue(record.isHittable)
        let summary = app.staticTexts["record-summary"]
        XCTAssertTrue(summary.label.hasPrefix("Meeting "))
        shot("home")
        // Past meetings sit below the fold, under Record and the details.
        let past = app.staticTexts["Weekly sync"]
        XCTAssertFalse(past.exists && past.isHittable)
        app.swipeUp()
        XCTAssertTrue(past.waitForExistence(timeout: 3))
    }

    func testPillsAndNamesFillTheDetails() {
        // Most frequent earlier participants come first.
        let alex = app.buttons["person-Alex"]
        XCTAssertTrue(alex.exists)
        alex.tap()
        XCTAssertEqual(alex.value as? String, "In this meeting")
        XCTAssertEqual(app.staticTexts["record-summary"].label, "Meeting with Alex")

        let field = app.textFields["meeting-add-person"]
        field.tap()
        field.typeText("Robin\n")
        XCTAssertTrue(app.buttons["person-Robin"].waitForExistence(timeout: 2))
        XCTAssertEqual(app.staticTexts["record-summary"].label, "Meeting with Alex, Robin")
        // Two other people: no longer a one-on-one.
        XCTAssertTrue(app.buttons["Group"].isSelected)

        alex.tap()
        XCTAssertEqual(app.staticTexts["record-summary"].label, "Meeting with Robin")

        let title = app.textFields["meeting-title"]
        title.tap()
        title.typeText("Budget check-in")
        XCTAssertEqual(app.staticTexts["record-summary"].label, "Budget check-in")
        shot("details")
    }

    func testSeveralProjectsCanBeChosen() {
        app.buttons["meeting-project"].tap()
        let annotation = app.buttons["Annotation Tool"].firstMatch
        XCTAssertTrue(annotation.waitForExistence(timeout: 3))
        annotation.tap()
        // The picker stays open, so a second project can be added.
        let grant = app.buttons["Grant Renewal"].firstMatch
        XCTAssertTrue(grant.waitForExistence(timeout: 2))
        grant.tap()
        shot("projects-picker")
        app.navigationBars["Projects"].buttons["Done"].tap()
        XCTAssertTrue(waitFor(app.buttons["meeting-project"], labelContains: "Annotation Tool, Grant Renewal"))
        XCTAssertTrue(waitFor(app.staticTexts["record-summary"], labelContains: "Annotation Tool, Grant Renewal"))
        shot("projects-chosen")

        // Tapping one again removes it.
        app.buttons["meeting-project"].tap()
        XCTAssertTrue(annotation.waitForExistence(timeout: 2))
        annotation.tap()
        app.navigationBars["Projects"].buttons["Done"].tap()
        XCTAssertTrue(waitFor(app.staticTexts["record-summary"], labelContains: "Grant Renewal"))
        XCTAssertFalse(app.staticTexts["record-summary"].label.contains("Annotation Tool"))
    }

    func testJustMeIsANoteToYourself() {
        XCTAssertTrue(app.buttons["One-on-one"].isSelected, "One-on-one stays the default")
        let alex = app.buttons["person-Alex"]
        alex.tap()
        XCTAssertEqual(alex.value as? String, "In this meeting")

        // Just me clears the other participants and titles the recording a note.
        app.buttons["Just me"].tap()
        XCTAssertTrue(app.buttons["Just me"].isSelected)
        XCTAssertEqual(alex.value as? String, "")
        XCTAssertTrue(app.staticTexts["record-summary"].label.hasPrefix("Note "))
        // The footer sits under the Sensitive row: scroll to it.
        let footer = app.staticTexts["meeting-mode-footer"]
        for _ in 0..<3 where !footer.exists { app.swipeUp() }
        XCTAssertTrue(footer.label.contains("Just you"))
        shot("just-me")
        for _ in 0..<3 where !app.staticTexts["record-summary"].isHittable { app.swipeDown() }

        // Adding someone makes it a one-on-one again.
        alex.tap()
        XCTAssertTrue(app.buttons["One-on-one"].isSelected)
        XCTAssertEqual(app.staticTexts["record-summary"].label, "Meeting with Alex")
        app.buttons["Just me"].tap()

        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            let allow = alert.buttons["Allow"]
            guard allow.exists else { return false }
            allow.tap()
            return true
        }
        app.buttons["record-meeting"].tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04)).tap()
        let hint = app.staticTexts["recording-hint"]
        XCTAssertTrue(hint.waitForExistence(timeout: 8))
        XCTAssertFalse(hint.label.contains("other person"))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Note '")).firstMatch.exists)
        shot("just-me-recording")
    }

    func testParticipantsCanBeAddedAfterwards() {
        app.swipeUp()
        let past = app.staticTexts["Weekly sync"]
        XCTAssertTrue(past.waitForExistence(timeout: 3))
        past.tap()
        let people = app.buttons["meeting-participants"]
        XCTAssertTrue(people.waitForExistence(timeout: 3))
        people.tap()
        let jordan = app.buttons["person-Jordan"]
        XCTAssertTrue(jordan.waitForExistence(timeout: 3))
        jordan.tap()
        shot("participants-after")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(waitFor(people, labelContains: "Jordan"))
    }

    func testRecordStartsAtOnceAndDetailsCanBeAddedWhileRecording() {
        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            let allow = alert.buttons["Allow"]
            guard allow.exists else { return false }
            allow.tap()
            return true
        }
        app.buttons["record-meeting"].tap()
        // A harmless tap (top edge) lets the monitor answer a permission alert.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04)).tap()
        let details = app.buttons["recording-details"]
        XCTAssertTrue(details.waitForExistence(timeout: 8))
        XCTAssertTrue(details.label.contains("Add details"))
        details.tap()
        let sheet = app.collectionViews["details-sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let sam = sheet.buttons["person-Sam"]
        XCTAssertTrue(sam.waitForExistence(timeout: 3))
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hittable == true"), object: sam)], timeout: 5) == .completed)
        sam.tap()
        shot("recording-details")
        app.buttons["details-done"].tap()
        XCTAssertTrue(waitFor(details, labelContains: "Sam"))
        XCTAssertTrue(app.staticTexts["Meeting with Sam"].waitForExistence(timeout: 3))
        shot("recording")
    }

    private func waitFor(_ element: XCUIElement, labelContains part: String) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@", part)
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
            timeout: 5
        ) == .completed
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["AGENDA_UITEST_SHOTS"] {
            let url = URL(fileURLWithPath: folder)
                .appendingPathComponent("\(String(describing: type(of: self)))-\(name).png")
            try? screenshot.pngRepresentation.write(to: url)
        }
    }
}
