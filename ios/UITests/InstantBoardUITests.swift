import XCTest

/// Dragging and adding where you want it, with no Mac to answer: every
/// change has to show at once and leave the rest of the board alone.
/// Set AGENDA_UITEST_SHOTS to a folder to also save a screenshot per step.
final class InstantBoardUITests: XCTestCase {
    private var app: XCUIApplication!

    private var review: XCUIElement { app.staticTexts["Review iOS board on physical iPhone"] }
    private var harden: XCUIElement { app.staticTexts["Harden broad CloudKit editing"] }
    private var notes: XCUIElement { app.staticTexts["Write the release notes"] }

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += ["-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES"]
        app.launch()
        XCTAssertTrue(notes.waitForExistence(timeout: 10))
    }

    func testDragOneRowDown() {
        // Onto the lower part of the very next row: used to do nothing.
        drag(review, to: harden, dy: 0.5, below: 35)
        XCTAssertTrue(waitUntil { self.harden.frame.minY < self.review.frame.minY })
        XCTAssertTrue(review.frame.minY < notes.frame.minY)
        XCTAssertEqual(review.frame.minX, harden.frame.minX, accuracy: 2, "beside it, not under it")
        XCTAssertFalse(app.images["Waiting for the Mac"].exists, "no marks for an ordinary change")
        shot("one-down")
    }

    func testDragToTheEnd() {
        drag(review, to: notes, dy: 0.5, below: 28)
        shot("to-end")
        XCTAssertTrue(waitUntil { self.notes.frame.minY < self.review.frame.minY })
        XCTAssertEqual(review.frame.minX, notes.frame.minX, accuracy: 2, "beside it, not under it")
        shot("to-end")
    }

    func testDragOntoTheMiddleMakesASubItem() {
        drag(notes, to: review, dy: 0.5)
        XCTAssertTrue(app.buttons["subitems-agenda-1"].waitForExistence(timeout: 3))
        XCTAssertTrue(notes.exists, "its new parent is open")
        shot("nested")
    }

    func testDragRightAfterAddingWithTheKeyboardUp() {
        let field = app.textFields["add-todo-Agenda"]
        field.tap()
        field.typeText("Buy stamps\n")
        let stamps = app.staticTexts["Buy stamps"]
        XCTAssertTrue(stamps.waitForExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays for the next one")
        drag(stamps, to: review, dy: 0.95)
        XCTAssertTrue(waitUntil { self.review.frame.minY < stamps.frame.minY }, "shows with the keyboard up")
        XCTAssertFalse(app.images["Waiting for the Mac"].exists)
        shot("keyboard-up")
    }

    func testAddSeveralBelow() {
        menu(review, "Add Below")
        let field = app.descendants(matching: .any)["inline-add-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        shot("blank-row")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.typeText("First\n")
        XCTAssertTrue(app.staticTexts["First"].waitForExistence(timeout: 3))
        app.typeText("Second\n")
        let first = app.staticTexts["First"], second = app.staticTexts["Second"]
        XCTAssertTrue(second.waitForExistence(timeout: 3))
        XCTAssertTrue(review.frame.minY < first.frame.minY)
        XCTAssertTrue(first.frame.minY < second.frame.minY)
        XCTAssertTrue(second.frame.minY < harden.frame.minY)
        shot("two-below")
        app.typeText("\n")
        XCTAssertTrue(waitUntil { !field.exists }, "an empty row closes")
    }

    func testAddSubItems() {
        menu(notes, "Add Sub-item")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.typeText("Collect changes\n")
        app.typeText("Draft it")
        // A tap elsewhere saves the text and closes the row.
        app.staticTexts["Agenda"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Collect changes"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Draft it"].waitForExistence(timeout: 3))
        let more = app.buttons["add-sub-item-agenda-6"]
        XCTAssertTrue(more.waitForExistence(timeout: 3))
        shot("sub-items")
        more.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.typeText("Send it\n\n")
        XCTAssertTrue(app.staticTexts["Send it"].waitForExistence(timeout: 3))
    }

    func testDragNearTheBottomEdgeScrolls() {
        let before = harden.frame.minY
        let start = review.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.96))
        start.press(forDuration: 0.6, thenDragTo: edge, withVelocity: .slow, thenHoldForDuration: 4)
        shot("edge-scrolled")
        XCTAssertTrue(!harden.exists || harden.frame.minY < before - 30, "the board scrolled")
    }

    // MARK: Helpers

    /// `below`: points past that spot. A todo's text is only the top of its
    /// row when it has a second line (a deadline, sub-items).
    private func drag(
        _ from: XCUIElement, to target: XCUIElement, dy: CGFloat, below: CGFloat = 0
    ) {
        let start = from.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        let end = target.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: dy))
            .withOffset(CGVector(dx: 0, dy: below))
        start.press(forDuration: 0.6, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.6)
    }

    private func menu(_ row: XCUIElement, _ name: String) {
        row.press(forDuration: 1.0)
        let item = app.buttons[name]
        XCTAssertTrue(item.waitForExistence(timeout: 3))
        shot("menu")
        item.tap()
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: @escaping () -> Bool) -> Bool {
        let done = expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)
        return XCTWaiter.wait(for: [done], timeout: timeout) == .completed
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let folder = ProcessInfo.processInfo.environment["AGENDA_UITEST_SHOTS"] else { return }
        try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: folder)
            .appendingPathComponent("instant-\(name).png"))
    }
}
