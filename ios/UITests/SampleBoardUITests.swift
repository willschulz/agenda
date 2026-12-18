import XCTest

/// Try a sample board, from the Waiting for your Mac screen: it opens a
/// board marked as a sample, takes changes (a stand-in Mac confirms them),
/// and Exit goes back to the waiting screen with the sample gone.
///
/// Set AGENDA_UITEST_SHOTS to a folder to also write the screenshots there.
final class SampleBoardUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += ["-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES"]
    }

    func testTrySampleBoardLight() throws {
        try playSampleBoard(appearance: "light")
    }

    func testTrySampleBoardDark() throws {
        try playSampleBoard(appearance: "dark")
    }

    private func playSampleBoard(appearance: String) throws {
        app.launchArguments += ["-AgendaAppearance", appearance]
        app.launch()

        let tryIt = app.buttons["try-sample-board"]
        XCTAssertTrue(tryIt.waitForExistence(timeout: 15), "Try a sample board on the waiting screen")
        XCTAssertTrue(app.staticTexts["Waiting for your Mac"].exists)
        snap("\(appearance)-1-waiting")
        tryIt.tap()

        XCTAssertTrue(any("sample-board-banner").waitForExistence(timeout: 10), "the sample banner")
        XCTAssertTrue(app.staticTexts["Quarterly Report"].waitForExistence(timeout: 5))
        dismissTutorialOffer()
        sleep(1)
        snap("\(appearance)-2-sample-board")

        // Tick a todo: it shows at once and the stand-in Mac confirms it.
        let todo = app.staticTexts["Touch and hold a todo for its menu"]
        XCTAssertTrue(todo.waitForExistence(timeout: 5))
        todo.press(forDuration: 1.0)
        let details = app.buttons["Details…"]
        XCTAssertTrue(details.waitForExistence(timeout: 4), "the todo's menu")
        details.tap()
        sleep(1)
        snap("\(appearance)-3-todo-sheet")
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.waitForExistence(timeout: 3) { cancel.tap() }
        sleep(1)

        // Meetings aren't on the sample board: a note says why.
        app.buttons["agenda-options"].tap()
        XCTAssertTrue(app.buttons["open-meetings"].waitForExistence(timeout: 3))
        app.buttons["open-meetings"].tap()
        XCTAssertTrue(
            app.staticTexts["Meetings need Agenda for Mac, so the sample board has none."]
                .waitForExistence(timeout: 3)
        )
        app.buttons["agenda-options"].tap()

        // Exit: back to the waiting screen, the sample gone.
        app.buttons["sample-board-exit"].tap()
        XCTAssertTrue(tryIt.waitForExistence(timeout: 5), "back to the waiting screen")
        XCTAssertFalse(app.staticTexts["Quarterly Report"].exists)
    }

    func testChangesWorkAndExitDiscardsThem() throws {
        app.launch()
        let tryIt = app.buttons["try-sample-board"]
        XCTAssertTrue(tryIt.waitForExistence(timeout: 15))
        tryIt.tap()
        XCTAssertTrue(any("sample-board-banner").waitForExistence(timeout: 10))
        dismissTutorialOffer()

        let field = app.textFields["add-todo-Getting Started"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        app.typeText("Water the plants\n")
        XCTAssertTrue(app.staticTexts["Water the plants"].waitForExistence(timeout: 5), "added")

        app.buttons["sample-board-exit"].tap()
        XCTAssertTrue(tryIt.waitForExistence(timeout: 5))
        tryIt.tap()
        XCTAssertTrue(any("sample-board-banner").waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Quarterly Report"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Water the plants"].exists, "a fresh sample after Exit")
    }

    private func dismissTutorialOffer() {
        let dismiss = app.buttons["tutorial.offer.dismiss"]
        if dismiss.waitForExistence(timeout: 3) { dismiss.tap() }
    }

    private func any(_ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func snap(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["AGENDA_UITEST_SHOTS"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: url)
        }
    }
}
