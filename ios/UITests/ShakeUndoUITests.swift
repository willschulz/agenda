import Darwin
import XCTest

/// Shake to undo on the sample board (Debug builds only). No Mac answers in
/// preview, so each undo here takes back a change still waiting for the Mac.
/// Set AGENDA_UITEST_SHOTS to a folder to also save a screenshot per step.
final class ShakeUndoUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += ["-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES"]
        // The cloud mark normally waits two minutes; here it shows at once.
        app.launchArguments += ["-AgendaPendingMarkAfter", "0"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
    }

    func testShakeUndoesADelete() {
        delete("Write the release notes")
        XCTAssertTrue(waitForAbsence(app.staticTexts["Write the release notes"]))
        shake()
        let undo = undoButton()
        shot("undo-delete-alert")
        XCTAssertTrue(app.alerts.firstMatch.label.contains("Delete “Write the release notes”"),
                      app.alerts.firstMatch.label)
        undo.tap()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 3))
        // Back, waiting for the Mac to restore it.
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.waitForExistence(timeout: 3))
        shot("undo-delete-restored")

        // Shake again: redo puts the delete back.
        shake()
        let redo = app.alerts.buttons["Redo"]
        XCTAssertTrue(redo.waitForExistence(timeout: 5))
        shot("redo-delete-alert")
        redo.tap()
        XCTAssertTrue(waitForAbsence(app.staticTexts["Write the release notes"]))
    }

    func testARestoredTodoStartsWithoutWaiting() {
        delete("Write the release notes")
        XCTAssertTrue(waitForAbsence(app.staticTexts["Write the release notes"]))
        shake()
        undoButton().tap()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 3))
        // The Mac hasn't brought it back (none answers in preview), yet it
        // starts and finishes at once.
        let check = app.buttons["check-agenda-6"]
        XCTAssertTrue(check.waitForExistence(timeout: 3))
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Complete"))
        XCTAssertFalse(app.staticTexts["Waiting for your Mac to confirm the last change"].exists)
        shot("restored-then-started")
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Reopen"))
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.exists)
        // Shaking again undoes the completion, not the restore.
        shake()
        let undo = undoButton()
        XCTAssertTrue(app.alerts.firstMatch.label.contains("Complete"), app.alerts.firstMatch.label)
        undo.tap()
        XCTAssertTrue(waitForLabel(check, "Complete"))
        shot("restored-undo-complete")
    }

    func testShakeUndoesADeleteWithSubItems() {
        app.buttons["subitems-agenda-2"].tap()
        XCTAssertTrue(app.staticTexts["Conflict and deletion safety"].waitForExistence(timeout: 2))
        delete("Harden broad CloudKit editing")
        XCTAssertTrue(waitForAbsence(app.staticTexts["Conflict and deletion safety"]))
        shake()
        undoButton().tap()
        XCTAssertTrue(app.staticTexts["Harden broad CloudKit editing"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Conflict and deletion safety"].waitForExistence(timeout: 3))
    }

    func testShakeUndoesACompletion() {
        let check = app.buttons["check-agenda-6"]
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Complete"))
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Reopen"))
        shake()
        let undo = undoButton()
        shot("undo-complete-alert")
        XCTAssertTrue(app.alerts.firstMatch.label.contains("Complete"), app.alerts.firstMatch.label)
        undo.tap()
        shot("undo-complete-after")
        // Back in progress, as it was before the completion.
        XCTAssertTrue(waitForLabel(check, "Complete"))
        shake()
        undoButton().tap()
        XCTAssertTrue(waitForLabel(check, "Start working"))
    }

    func testShakeUndoesATextEdit() {
        app.staticTexts["Write the release notes"].tap()
        let field = app.descendants(matching: .any)["todo-text-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.typeText(" for 1.0\n")
        XCTAssertTrue(app.staticTexts["Write the release notes for 1.0"].waitForExistence(timeout: 3))
        shake()
        undoButton().tap()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 3))
    }

    func testShakeUndoesMoveToLater() {
        app.staticTexts["Write the release notes"].press(forDuration: 1.0)
        let move = app.buttons["Move to Later"]
        XCTAssertTrue(move.waitForExistence(timeout: 3))
        move.tap()
        XCTAssertTrue(waitForAbsence(app.staticTexts["Write the release notes"]))
        shake()
        let undo = undoButton()
        XCTAssertTrue(app.alerts.firstMatch.label.contains("Move"), app.alerts.firstMatch.label)
        undo.tap()
        // The move is still waiting for the Mac; the undo shows at once
        // anyway, held on the phone until the Mac has the move.
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 3))
        XCTAssertTrue(waitForLabel(app.buttons["later-agenda"], "Later, 2 todos"))
        shot("undo-move-at-once")
    }

    /// The real-iPhone case (Agenda todo 2634): undo a move, then drag
    /// another todo straight away. Neither waits for the Mac.
    func testUndoAMoveThenDragAtOnce() {
        app.terminate()
        app.launchArguments += ["-AgendaPreviewMacConfirms", "YES"]
        app.launch()
        let notes = app.staticTexts["Write the release notes"]
        let review = app.staticTexts["Review iOS board on physical iPhone"]
        XCTAssertTrue(notes.waitForExistence(timeout: 10))
        notes.press(forDuration: 1.0)
        let move = app.buttons["Move to Later"]
        XCTAssertTrue(move.waitForExistence(timeout: 3))
        move.tap()
        XCTAssertTrue(waitForAbsence(notes))
        shake()
        undoButton().tap()
        XCTAssertTrue(notes.waitForExistence(timeout: 3), "the undo shows at once")
        // Drag it to the top straight away.
        drag(notes, above: review)
        XCTAssertTrue(waitUntil { notes.frame.minY < review.frame.minY }, "the drag shows at once")
        XCTAssertFalse(app.staticTexts["Wait for the current structure change to finish."].exists)
        shot("undo-then-drag")
        // The stand-in Mac confirms each change 8 s after it; the board stays.
        _ = XCTWaiter.wait(for: [expectation(description: "Mac confirms")], timeout: 20)
        XCTAssertTrue(notes.frame.minY < review.frame.minY)
        XCTAssertEqual(app.buttons["later-agenda"].label, "Later, 2 todos")
        shot("undo-then-drag-confirmed")
    }

    func testDragTwiceQuickly() {
        let notes = app.staticTexts["Write the release notes"]
        let review = app.staticTexts["Review iOS board on physical iPhone"]
        let harden = app.staticTexts["Harden broad CloudKit editing"]
        drag(notes, above: review)
        XCTAssertTrue(waitUntil { notes.frame.minY < review.frame.minY })
        // No Mac answers in preview: the first move is still on its way.
        drag(harden, above: notes)
        XCTAssertTrue(waitUntil { harden.frame.minY < notes.frame.minY }, "the second drag shows at once")
        XCTAssertTrue(notes.frame.minY < review.frame.minY)
        shot("drag-twice")
    }

    func testAnUndoMadeBeforeTheMacConfirmsGoesOutWhenItDoes() {
        // Agenda todo 2634: shaking a few seconds after Move to Later, before
        // the Mac's answer arrived, used to send nothing at all.
        app.terminate()
        app.launchArguments += ["-AgendaPreviewMacConfirms", "YES"]
        app.launch()
        let parent = app.staticTexts["Harden broad CloudKit editing"]
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.press(forDuration: 1.0)
        let move = app.buttons["Move to Later"]
        XCTAssertTrue(move.waitForExistence(timeout: 3))
        move.tap()
        // Parked: gone from the main list (the Later list is collapsed).
        XCTAssertTrue(waitForAbsence(parent))
        shake()
        undoButton().tap()
        // Back at once; the undo goes out once the stand-in Mac has
        // confirmed the move (8 s), and the parent stays, with its sub-items.
        XCTAssertTrue(parent.waitForExistence(timeout: 3))
        _ = XCTWaiter.wait(for: [expectation(description: "Mac confirms")], timeout: 20)
        XCTAssertTrue(parent.exists)
        XCTAssertTrue(waitForLabel(app.buttons["later-agenda"], "Later, 2 todos"))
        app.buttons["subitems-agenda-2"].tap()
        XCTAssertTrue(app.staticTexts["Conflict and deletion safety"].waitForExistence(timeout: 3))
        shot("undo-move-after-confirm")
    }

    func testShakeUndoesADetailsSheetEdit() {
        app.staticTexts["Write the release notes"].press(forDuration: 1.0)
        let details = app.buttons["Details…"]
        XCTAssertTrue(details.waitForExistence(timeout: 3))
        details.tap()
        let flagged = app.switches["Flagged"]
        XCTAssertTrue(flagged.waitForExistence(timeout: 3))
        flagged.switches.firstMatch.tap()
        app.buttons["Save"].tap()
        XCTAssertTrue(waitForAbsence(flagged))
        shake()
        let undo = undoButton()
        XCTAssertTrue(app.alerts.firstMatch.label.contains("Flag “Write the release notes”"),
                      app.alerts.firstMatch.label)
        undo.tap()
        // Open the sheet again: the flag is off.
        app.staticTexts["Write the release notes"].press(forDuration: 1.0)
        XCTAssertTrue(details.waitForExistence(timeout: 3))
        details.tap()
        XCTAssertTrue(flagged.waitForExistence(timeout: 3))
        XCTAssertEqual(flagged.value as? String, "0")
    }

    func testShakeUndoesAMoveOnceTheMacHasIt() {
        // A stand-in Mac that confirms each change a few seconds later.
        app.terminate()
        app.launchArguments += ["-AgendaPreviewMacConfirms", "YES"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
        app.staticTexts["Write the release notes"].press(forDuration: 1.0)
        let move = app.buttons["Move to Later"]
        XCTAssertTrue(move.waitForExistence(timeout: 3))
        move.tap()
        XCTAssertTrue(waitForLabel(app.buttons["later-agenda"], "Later, 3 todos"))
        // The stand-in Mac confirms 8 s after a change (the Later list is
        // collapsed, so its clock isn't on screen to wait for).
        _ = XCTWaiter.wait(for: [expectation(description: "Mac confirms")], timeout: 10)
        shake()
        undoButton().tap()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 3))
        XCTAssertTrue(waitForLabel(app.buttons["later-agenda"], "Later, 2 todos"))
        shot("undo-move-back")
    }

    // MARK: Helpers

    private func delete(_ text: String) {
        app.staticTexts[text].press(forDuration: 1.0)
        let delete = app.buttons["Delete…"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        delete.tap()
        let confirm = app.alerts.buttons["Delete"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.tap()
    }

    /// What Device › Shake does in the Simulator.
    private func shake() {
        // notify_post isn't in Swift's Darwin module; look it up.
        typealias NotifyPost = @convention(c) (UnsafePointer<CChar>) -> UInt32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "notify_post") else {
            return XCTFail("notify_post unavailable")
        }
        _ = unsafeBitCast(symbol, to: NotifyPost.self)("com.apple.UIKit.SimulatorShake")
    }

    /// Onto the top edge of a row: just above it. (Its middle makes a sub-item.)
    private func drag(_ row: XCUIElement, above target: XCUIElement) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(
            forDuration: 0.6,
            thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0)),
            withVelocity: .slow, thenHoldForDuration: 0.6
        )
    }

    private func undoButton() -> XCUIElement {
        let undo = app.alerts.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "no undo alert after shaking")
        return undo
    }

    private func waitUntil(timeout: TimeInterval = 4, _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)],
            timeout: timeout
        ) == .completed
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
            timeout: timeout
        ) == .completed
    }

    private func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 6) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
            timeout: timeout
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
