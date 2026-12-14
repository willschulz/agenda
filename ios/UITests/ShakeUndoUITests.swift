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
        // The move is still waiting for the Mac, so the undo is held for it.
        XCTAssertTrue(app.staticTexts["Moving it back once your Mac confirms the move"]
            .waitForExistence(timeout: 3))
        shot("undo-move-waits")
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
        XCTAssertTrue(app.staticTexts["Moving it back once your Mac confirms the move"]
            .waitForExistence(timeout: 3))
        // The stand-in Mac confirms the move after 8 s; the held undo goes
        // out then, and the parent is back on the main list with its sub-items.
        XCTAssertTrue(parent.waitForExistence(timeout: 15))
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

    private func undoButton() -> XCUIElement {
        let undo = app.alerts.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "no undo alert after shaking")
        return undo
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
