import XCTest

/// The Mac's AI usage on the phone: the usage-limit dials at the lower
/// right and the AI usage panel (sample usage, Debug builds only).
final class UsageUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += ["-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
    }

    func testDialsShowDetailsAndSwipeAway() {
        let dock = app.buttons["pace-dock"]
        XCTAssertTrue(dock.waitForExistence(timeout: 3))
        XCTAssertTrue(dock.label.contains("5-hour limit 62% used"), dock.label)
        shot("dock")
        dock.tap()
        let details = app.descendants(matching: .any)["pace-details"].firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 2))
        XCTAssertTrue(app.staticTexts["5-hour limit"].exists)
        shot("dock-details")
        dock.tap()
        XCTAssertTrue(waitForAbsence(details))

        dock.swipeRight()
        let tab = app.descendants(matching: .any)["pace-dock-tab"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 2))
        XCTAssertTrue(waitForAbsence(dock))
        shot("dock-away")
        tab.tap()
        XCTAssertTrue(dock.waitForExistence(timeout: 2))
    }

    func testDialsStayAwayAfterRelaunch() {
        app.buttons["pace-dock"].swipeRight()
        XCTAssertTrue(app.descendants(matching: .any)["pace-dock-tab"].firstMatch.waitForExistence(timeout: 2))
        app.terminate()
        app.launchArguments.removeAll { $0 == "-AgendaResetBoardState" || $0 == "YES" }
        app.launchArguments += ["-AgendaNoPulse", "YES"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["pace-dock-tab"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["pace-dock"].exists)
    }

    func testUsagePanelFromTheHeader() {
        app.buttons["agenda-options"].tap()
        let open = app.buttons["open-usage"]
        XCTAssertTrue(open.waitForExistence(timeout: 2))
        open.tap()
        let total = app.staticTexts["usage-total"]
        XCTAssertTrue(total.waitForExistence(timeout: 3))
        XCTAssertTrue(total.label.hasPrefix("$"), total.label)
        XCTAssertTrue(app.descendants(matching: .any)["usage-row-1"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Unattributed"].exists)
        shot("panel-30")
        let thirty = total.label
        app.buttons["90 days"].tap()
        XCTAssertTrue(waitForChange(total, from: thirty))
        shot("panel-90")
        app.buttons["Done"].tap()
        XCTAssertTrue(waitForAbsence(total))
    }

    private func waitForChange(_ element: XCUIElement, from label: String) -> Bool {
        let predicate = NSPredicate(format: "label != %@", label)
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: 3
        ) == .completed
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout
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
