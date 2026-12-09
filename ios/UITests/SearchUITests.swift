import XCTest

/// Search from the header, over the sample board (Debug builds only).
/// Set AGENDA_UITEST_SHOTS to a folder to also save a screenshot per step.
final class SearchUITests: XCTestCase {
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

    func testSearchFindsTodosAndOpensDetails() {
        openSearch()
        let field = app.textFields["search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Type to search your todos."].exists)
        shot("empty")

        // Focused on open: typing goes straight into the field.
        app.typeText("review")
        let firstHit = result("tool-1")
        XCTAssertTrue(firstHit.waitForExistence(timeout: 3))
        // Any word, in text or notes; completed todos are left out.
        XCTAssertTrue(result("agenda-1").exists)
        XCTAssertTrue(result("grant-1").exists)
        shot("results")

        // Two words: a todo matching either one is found, but completed
        // todos stay out until asked for.
        app.buttons["search-clear"].tap()
        app.typeText("chapter zzz")
        XCTAssertTrue(app.staticTexts["No matching todos found."].waitForExistence(timeout: 3))

        let toggle = app.switches["search-include-completed"]
        XCTAssertTrue(toggle.exists)
        // The switch itself, at the row's trailing end.
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(waitFor(toggle, "value == '1'"), "\(toggle.value ?? "nil")")
        let completed = result("done-parent-0")
        XCTAssertTrue(completed.waitForExistence(timeout: 3))
        XCTAssertTrue(completed.label.contains("Ship the coding manual"), completed.label)
        XCTAssertTrue(completed.label.contains("completed"), completed.label)
        shot("include-completed")

        // A note match says why it was found.
        app.buttons["search-clear"].tap()
        app.typeText("conflicts")
        let noteHit = result("agenda-2")
        XCTAssertTrue(noteHit.waitForExistence(timeout: 3))
        XCTAssertTrue(noteHit.label.contains("resolve on the Mac"), noteHit.label)
        shot("note-match")

        // Tapping a result opens its details, over the results.
        noteHit.tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 3))
        shot("details")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(result("agenda-2").waitForExistence(timeout: 3))

        app.buttons["search-done"].tap()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 3))
    }

    func testNoMatches() {
        openSearch()
        app.typeText("zzzqqq")
        XCTAssertTrue(app.staticTexts["No matching todos found."].waitForExistence(timeout: 3))
        shot("no-matches")
    }

    // MARK: Helpers

    private func openSearch() {
        app.buttons["agenda-options"].tap()
        let search = app.buttons["open-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        XCTAssertTrue(app.textFields["search-field"].waitForExistence(timeout: 3))
        // Focus lands just after the sheet comes up.
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        XCTAssertEqual(
            XCTWaiter().wait(
                for: [XCTNSPredicateExpectation(predicate: focused, object: app.textFields["search-field"])],
                timeout: 3
            ),
            .completed
        )
    }

    private func waitFor(_ element: XCUIElement, _ format: String) -> Bool {
        XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)],
            timeout: 3
        ) == .completed
    }

    private func result(_ id: String) -> XCUIElement {
        app.buttons["search-result-\(id)"]
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["AGENDA_UITEST_SHOTS"] {
            let style = ProcessInfo.processInfo.environment["AGENDA_UITEST_STYLE"].map { "-\($0)" } ?? ""
            let url = URL(fileURLWithPath: folder)
                .appendingPathComponent("SearchUITests-\(name)\(style).png")
            try? screenshot.pngRepresentation.write(to: url)
        }
    }
}
