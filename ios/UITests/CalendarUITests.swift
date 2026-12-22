import XCTest

/// Calendar (an iPhone Labs switch): off, the board is as before; on, this
/// week replaces the dots, a tap opens the month with the day's circle and
/// list, and each todo has one date button. The preview board plans a few
/// todos (PreviewData.swift) and a stand-in Mac confirms changes.
/// Set AGENDA_UITEST_SHOTS to a folder to also save a screenshot per step.
final class CalendarUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += [
            "-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES",
            "-AgendaPreviewMacConfirms", "YES",
        ]
    }

    /// Off (the default): the dots, the deadline clock, no Date in the menu,
    /// though the preview board has planned todos.
    func testCalendarOffUnchanged() {
        launch()
        XCTAssertTrue(any("progress-dots").exists)
        XCTAssertFalse(any("calendar-week").exists)
        XCTAssertFalse(any("date-agenda-6").exists, "no date button")
        XCTAssertFalse(any("date-paper-1").exists, "a planned day shows nothing")
        XCTAssertTrue(app.staticTexts["Tomorrow"].exists || any("Due Tomorrow").exists,
                      "the deadline clock as before")
        shot("off-board")
        press(app.staticTexts["Write the release notes"])
        XCTAssertTrue(app.buttons["Details…"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Date"].exists, "no Date in the menu")
        shot("off-menu")
        app.buttons["Details…"].tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 4))
        for _ in 0..<4 where !app.switches["Deadline"].firstMatch.exists { app.swipeUp() }
        XCTAssertTrue(app.switches["Deadline"].firstMatch.exists)
        XCTAssertFalse(any("details-plan-day").exists, "no planned day in Details")
        shot("off-details")
    }

    func testCalendarOnWeekMonthAndDayList() {
        app.launchArguments += ["-agenda.labs.calendar", "YES"]
        launch()
        XCTAssertTrue(any("calendar-week").exists)
        XCTAssertFalse(any("progress-dots").exists, "the week takes the dots' place")
        // Planned today with a deadline tomorrow: one button for both.
        let both = any("date-agenda-6")
        XCTAssertTrue(both.exists)
        XCTAssertEqual(both.label, "Planned for Today; Deadline: Tomorrow")
        shot("on-board")

        let today = any("calendar-day-\(Self.today)")
        XCTAssertTrue(today.exists)
        today.tap()
        XCTAssertTrue(any("calendar-sheet").waitForExistence(timeout: 4))
        XCTAssertTrue(any("calendar-ring").exists)
        shot("on-calendar-opened")
        XCTAssertTrue(any("calendar-check-paper-1").exists, "planned and open")
        XCTAssertTrue(any("calendar-check-agenda-4").exists, "planned and finished today")
        shot("on-calendar")

        // Take one off the day, tick another off.
        any("calendar-remove-agenda-6").tap()
        XCTAssertTrue(waitForAbsence(any("calendar-check-agenda-6")))
        any("calendar-check-paper-1").tap()
        XCTAssertTrue(waitForLabel(any("calendar-check-paper-1"), "Mark not done"))
        shot("on-calendar-after")
        any("calendar-done").tap()
        XCTAssertTrue(waitForAbsence(any("calendar-sheet")))
        // Taken off its day, agenda-6 keeps its deadline on the same button.
        XCTAssertTrue(waitForLabel(any("date-agenda-6"), "Deadline: Tomorrow"))
    }

    func testPlanFromTheMenuAndTheDateButton() {
        app.launchArguments += ["-agenda.labs.calendar", "YES"]
        launch()
        // Not planned, no deadline: no button on the row; Date in its menu.
        let text = app.staticTexts["Rerun models with new weights"]
        XCTAssertFalse(any("date-paper-3").exists)
        press(text)
        let date = app.buttons["Date"]
        XCTAssertTrue(date.waitForExistence(timeout: 4))
        date.tap()
        XCTAssertTrue(app.buttons["Tomorrow"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Set a Deadline…"].exists, "the deadline in the same menu")
        shot("plan-menu")
        app.buttons["Tomorrow"].tap()
        let button = any("date-paper-3")
        XCTAssertTrue(button.waitForExistence(timeout: 4))
        XCTAssertTrue(waitForLabel(button, "Planned for Tomorrow"))
        shot("planned-tomorrow")

        // The row's button opens the same menu: pick another day.
        button.tap()
        XCTAssertTrue(app.buttons["Take Off the Day"].waitForExistence(timeout: 4))
        app.buttons["Pick a Day…"].firstMatch.tap()
        XCTAssertTrue(any("date-pick").waitForExistence(timeout: 4))
        shot("pick-a-day")
        // It opens on the todo's day: saving keeps it.
        any("date-pick-save").tap()
        XCTAssertTrue(waitForAbsence(any("date-pick")))
        XCTAssertTrue(waitForLabel(button, "Planned for Tomorrow"))
        button.tap()
        XCTAssertTrue(app.buttons["Today"].waitForExistence(timeout: 4))
        app.buttons["Today"].tap()
        XCTAssertTrue(waitForLabel(button, "Planned for Today"))

        // Details has the day too, beside the deadline.
        press(text)
        XCTAssertTrue(app.buttons["Details…"].waitForExistence(timeout: 4))
        app.buttons["Details…"].tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 4))
        let plan = any("details-plan-day")
        for _ in 0..<4 where !plan.exists { app.swipeUp() }
        shot("details-day")
        XCTAssertTrue(plan.exists)
    }

    func testLabsSwitchInSettings() {
        // No launch argument: one would pin the switch (the argument domain
        // wins over what the toggle writes). -AgendaResetBoardState clears it.
        launch()
        app.buttons["agenda-options"].tap()
        XCTAssertTrue(app.buttons["open-settings"].waitForExistence(timeout: 3))
        app.buttons["open-settings"].tap()
        let labs = any("settings-labs")
        for _ in 0..<4 where !labs.isHittable { app.swipeUp() }
        labs.tap()
        let toggle = app.switches["labs-calendar"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        XCTAssertFalse(any("labs-calendar-show-me").exists)
        shot("labs-off")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(any("labs-calendar-show-me").waitForExistence(timeout: 3))
        shot("labs-on")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["settings-done"].tap()
        XCTAssertTrue(any("calendar-week").waitForExistence(timeout: 4))
        XCTAssertFalse(any("progress-dots").exists)
    }

    // MARK: Helpers

    private static var today: String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func launch() {
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 15))
    }

    private func any(_ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func press(_ element: XCUIElement) {
        element.press(forDuration: 1.0)
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)],
            timeout: timeout
        ) == .completed
    }

    private func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 6) -> Bool {
        XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)],
            timeout: timeout
        ) == .completed
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "calendar-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["AGENDA_UITEST_SHOTS"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("calendar-\(name).png")
            try? screenshot.pngRepresentation.write(to: url)
        }
    }
}
