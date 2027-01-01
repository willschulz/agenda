import Darwin
import XCTest

/// Drives the board in a simulator with the sample board (Debug builds only).
/// Set AGENDA_UITEST_SHOTS to a folder to also save a screenshot per step.
final class BoardUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        // Unsigned simulator builds have no iCloud entitlement.
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += ["-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES"]
        // The cloud mark normally waits two minutes; here it shows at once.
        app.launchArguments += ["-AgendaPendingMarkAfter", "0"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
    }

    func testLaterItemsStayInTheirOwnList() {
        XCTAssertFalse(app.staticTexts["Try a calendar view"].exists)
        let later = app.buttons["later-agenda"]
        XCTAssertTrue(later.exists)
        XCTAssertEqual(later.label, "Later, 2 todos")
        later.tap()
        XCTAssertTrue(app.staticTexts["Try a calendar view"].waitForExistence(timeout: 2))
        shot("later-open")
        later.tap()
        XCTAssertTrue(waitForAbsence(app.staticTexts["Try a calendar view"]))
    }

    func testCheckCyclesOpenInProgressComplete() {
        // No Mac answers in preview (as if it were asleep): each tap still
        // takes, and the row keeps its clock until the Mac has them all.
        let check = app.buttons["check-agenda-6"]
        XCTAssertEqual(check.label, "Start working")
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Complete"))
        shot("in-progress")
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Reopen"))
        shot("completed-while-mac-away")
        XCTAssertFalse(app.staticTexts["Waiting for your Mac to confirm the last change"].exists)
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.exists)
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Start working"))
    }

    func testNewTodoStartsAndCompletesWithoutWaiting() {
        // Added with no Mac to answer (as if it were asleep or away): it
        // can be started and finished at once, and keeps its clock.
        let field = app.textFields["add-todo-Agenda"]
        field.tap()
        field.typeText("Buy stamps\n")
        XCTAssertTrue(app.staticTexts["Buy stamps"].waitForExistence(timeout: 3))
        let check = app.buttons.matching(
            NSPredicate(format: "identifier MATCHES 'check-[0-9a-f]{8}-.*'")
        ).firstMatch
        XCTAssertTrue(check.waitForExistence(timeout: 3))
        XCTAssertEqual(check.label, "Start working")
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Complete"))
        shot("new-todo-started")
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Reopen"))
        shot("new-todo-completed")
        XCTAssertFalse(app.staticTexts["New todo — waiting for your Mac to add it"].exists)
        XCTAssertFalse(app.staticTexts["Waiting for your Mac to confirm the last change"].exists)
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.exists)
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Start working"))
    }

    func testOlderMacStillTakesOneChangeAtATime() {
        app.terminate()
        app.launchArguments += ["-AgendaPreviewOldMac", "YES"]
        app.launch()
        let check = app.buttons["check-agenda-6"]
        XCTAssertTrue(check.waitForExistence(timeout: 10))
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Complete"))
        check.tap()
        XCTAssertTrue(app.staticTexts["Waiting for your Mac to confirm the last change"]
            .waitForExistence(timeout: 2))
        XCTAssertEqual(check.label, "Complete")
    }

    // MARK: The long-press menu while a change waits for the Mac

    /// A new todo the Mac hasn't added: every action is offered and works.
    func testMenuOnANewTodoOffersEverythingAndItWorks() {
        addTodo("Buy stamps")
        menu(on: "Buy stamps")
        for name in ["Complete", "Move to Later", "Edit Text", "Details…", "Delete…"] {
            XCTAssertTrue(item(name).exists, "\(name) missing")
            XCTAssertTrue(item(name).isEnabled, "\(name) dimmed")
        }
        shot("menu-new-todo")
        item("Move to Later").tap()
        XCTAssertTrue(waitForAbsence(app.staticTexts["Buy stamps"]))
        XCTAssertTrue(waitForLabel(app.buttons["later-agenda"], "Later, 3 todos"))

        addTodo("Buy envelopes")
        delete("Buy envelopes")
        XCTAssertTrue(waitForAbsence(app.staticTexts["Buy envelopes"]))
    }

    /// A todo brought back with shake to undo, not yet back on the Mac.
    func testMenuOnARestoredTodoOffersEverythingAndItWorks() {
        delete("Write the release notes")
        XCTAssertTrue(waitForAbsence(app.staticTexts["Write the release notes"]))
        shake()
        let undo = app.alerts.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.tap()
        let back = app.staticTexts["Write the release notes"].waitForExistence(timeout: 10)
        if !back { shot("restored-missing") }
        XCTAssertTrue(back)
        menu(on: "Write the release notes")
        for name in ["Complete", "Move Up", "Move to Later", "Details…", "Delete…"] {
            XCTAssertTrue(item(name).exists, "\(name) missing")
            XCTAssertTrue(item(name).isEnabled, "\(name) dimmed")
        }
        shot("menu-restored-todo")
        item("Move to Later").tap()
        XCTAssertTrue(waitForLabel(app.buttons["later-agenda"], "Later, 3 todos"))
    }

    /// Moved, the move still on its way: everything is offered.
    func testMenuWhileAMoveIsPending() {
        menu(on: "Write the release notes")
        item("Move Up").tap()
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.waitForExistence(timeout: 3))
        menu(on: "Write the release notes")
        for name in ["Complete", "Move Up", "Move Down", "Indent", "Move to Later", "Delete…"] {
            XCTAssertTrue(item(name).exists, "\(name) missing")
            XCTAssertTrue(item(name).isEnabled, "\(name) dimmed")
        }
        shot("menu-pending-move")
        item("Complete").tap()
        XCTAssertTrue(waitForLabel(app.buttons["check-agenda-6"], "Reopen"))
    }

    /// An older Mac takes one change to a todo at a time: the status
    /// actions show, dimmed, under why. Moving and deleting still work.
    func testOlderMacMenuDimsStatusAndSaysWhy() {
        app.terminate()
        app.launchArguments += ["-AgendaPreviewOldMac", "YES"]
        app.launch()
        let check = app.buttons["check-agenda-6"]
        XCTAssertTrue(check.waitForExistence(timeout: 10))
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Complete"))
        menu(on: "Write the release notes")
        XCTAssertTrue(app.staticTexts["Status changes: once your Mac has the last one"].exists)
        XCTAssertTrue(item("Complete").exists)
        XCTAssertFalse(item("Complete").isEnabled)
        XCTAssertTrue(item("Move to Later").isEnabled)
        XCTAssertTrue(item("Delete…").isEnabled)
        shot("menu-older-mac")
        item("Move to Later").tap()
        XCTAssertTrue(waitForLabel(app.buttons["later-agenda"], "Later, 3 todos"))
    }

    /// Screenshots of the pending mark and the menus in dark mode.
    func testPendingStatesInDarkMode() {
        app.terminate()
        app.launchArguments += ["-AgendaAppearance", "dark"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
        app.buttons["check-agenda-6"].tap()
        addTodo("Buy stamps")
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.waitForExistence(timeout: 3))
        shot("pending-rows-dark")
        menu(on: "Buy stamps")
        shot("menu-new-todo-dark")
        item("Move Down").tap()
        menu(on: "Write the release notes")
        shot("menu-pending-move-dark")
        item("Details…").tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Saved on this iPhone; on its way to your Mac."].exists)
        shot("details-pending-dark")
    }

    /// The todo's number from the Mac: in the menu (to copy, as on the Mac
    /// board) and at the top right of Todo Details.
    func testTodoNumberInMenuAndDetails() {
        todoNumberShots(suffix: "light")
        app.terminate()
        app.launchArguments += ["-AgendaAppearance", "dark"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
        todoNumberShots(suffix: "dark")
    }

    private func todoNumberShots(suffix: String) {
        menu(on: "Write the release notes")
        let copy = app.collectionViews.buttons
            .matching(NSPredicate(format: "label BEGINSWITH 'Copy Task #'")).firstMatch
        XCTAssertTrue(copy.exists)
        // Digits only, as on the Mac: never "#1,234".
        XCTAssertNotNil(copy.label.range(of: "^Copy Task #[0-9]+$", options: .regularExpression), copy.label)
        let copyLabel = copy.label
        shot("number-menu-\(suffix)")
        item("Details…").tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 3))
        let number = app.staticTexts["todo-number"]
        XCTAssertTrue(number.exists)
        XCTAssertEqual(
            "Copy Task #" + number.label.replacingOccurrences(of: "Task ", with: ""),
            copyLabel
        )
        shot("number-details-\(suffix)")
        app.navigationBars["Todo Details"].buttons["Cancel"].tap()
    }

    func testPendingStatesInLightMode() {
        app.buttons["check-agenda-6"].tap()
        addTodo("Buy stamps")
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.waitForExistence(timeout: 3))
        shot("pending-rows-light")
        // The menu also puts the keyboard away.
        menu(on: "Buy stamps")
        item("Move Down").tap()
        menu(on: "Write the release notes")
        item("Details…").tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Saved on this iPhone; on its way to your Mac."].exists)
        shot("details-pending-light")
    }

    /// An item of the open long-press menu.
    private func item(_ name: String) -> XCUIElement {
        app.collectionViews.buttons[name].firstMatch
    }

    private func addTodo(_ text: String) {
        let field = app.textFields["add-todo-Agenda"]
        field.tap()
        field.typeText(text + "\n")
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 3))
    }

    private func menu(on text: String) {
        app.staticTexts[text].press(forDuration: 1.0)
        XCTAssertTrue(item("Details…").waitForExistence(timeout: 3))
    }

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
        typealias NotifyPost = @convention(c) (UnsafePointer<CChar>) -> UInt32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "notify_post") else {
            return XCTFail("notify_post unavailable")
        }
        _ = unsafeBitCast(symbol, to: NotifyPost.self)("com.apple.UIKit.SimulatorShake")
    }

    func testDetailsStayEditableWhileAChangeIsPending() {
        let check = app.buttons["check-agenda-6"]
        check.tap()
        XCTAssertTrue(waitForLabel(check, "Complete"))
        app.staticTexts["Write the release notes"].press(forDuration: 1.0)
        let details = app.buttons["Details…"]
        XCTAssertTrue(details.waitForExistence(timeout: 3))
        details.tap()
        let flagged = app.switches["Flagged"]
        XCTAssertTrue(flagged.waitForExistence(timeout: 3))
        XCTAssertTrue(flagged.isEnabled)
        shot("details-while-pending")
    }

    func testTapTextEditsInPlace() {
        app.staticTexts["Write the release notes"].tap()
        let field = app.descendants(matching: .any)["todo-text-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        shot("editing")
        field.typeText(" for 1.0\n")
        XCTAssertTrue(app.staticTexts["Write the release notes for 1.0"].waitForExistence(timeout: 3))
    }

    func testAddTodoFromCardHeader() {
        let field = app.textFields["add-todo-Agenda"]
        field.tap()
        field.typeText("Buy stamps\n")
        XCTAssertTrue(app.staticTexts["Buy stamps"].waitForExistence(timeout: 3))
        shot("added")
    }

    func testLongPressMenuMovesToLater() {
        app.staticTexts["Write the release notes"].press(forDuration: 1.0)
        let move = app.buttons["Move to Later"]
        XCTAssertTrue(move.waitForExistence(timeout: 3))
        shot("menu")
        move.tap()
        XCTAssertTrue(waitForAbsence(app.staticTexts["Write the release notes"]))
        XCTAssertTrue(waitForLabel(app.buttons["later-agenda"], "Later, 3 todos"))
    }

    func testSubItemsExpand() {
        XCTAssertFalse(app.staticTexts["Conflict and deletion safety"].exists)
        app.buttons["subitems-agenda-2"].tap()
        XCTAssertTrue(app.staticTexts["Conflict and deletion safety"].waitForExistence(timeout: 2))
        // Completed sub-items stay for a day, struck through, as on the Mac.
        XCTAssertTrue(app.staticTexts["Held-deletion review sheet"].exists)
        shot("subitems")
    }

    func testPinchZoomsOutAndTapZoomsBackIn() {
        let board = app.scrollViews.firstMatch
        let agendaCard = app.otherElements["card-Agenda"]
        let before = agendaCard.frame.width
        // Pinch over a card: a pinch over the whole board starts at the
        // screen's bottom edge, where the system's home gesture takes it.
        _ = board
        agendaCard.pinch(withScale: 0.45, velocity: -1.5)
        shot("zoomed-out")
        let after = agendaCard.frame.width
        XCTAssertLessThan(after, before * 0.8, "cards should shrink")
        // In the overview a tap zooms in to the card instead of acting on it.
        app.otherElements["card-Agenda"].tap()
        sleep(1)
        shot("zoomed-back")
        XCTAssertEqual(app.otherElements["card-Agenda"].frame.width, before, accuracy: 2)
        XCTAssertEqual(app.buttons["check-agenda-6"].label, "Start working",
                       "the overview tap must not change a todo")
    }

    func testPinchZoomIn() {
        let board = app.scrollViews.firstMatch
        let before = app.otherElements["card-Agenda"].frame.width
        board.pinch(withScale: 1.6, velocity: 1.5)
        sleep(1)
        shot("zoomed-in")
        let after = app.otherElements["card-Agenda"].frame.width
        XCTAssertGreaterThan(after, before * 1.1)
        XCTAssertLessThanOrEqual(after, before * 1.31)
    }

    /// The closest zoom frames one card: equal margins on both sides, and
    /// swiping the row brings the next card into the same frame.
    func testMaxZoomFramesOneCard() {
        let screen = app.windows.firstMatch.frame
        app.otherElements["card-Agenda"].pinch(withScale: 4, velocity: 3)
        sleep(1)
        shot("max-zoom")
        let card = app.otherElements["card-Agenda"].frame
        XCTAssertEqual(card.minX, screen.maxX - card.maxX, accuracy: 2)
        XCTAssertLessThan(card.minX, 30)

        let next = app.otherElements["card-Survey Methods Paper"]
        app.staticTexts["Write the release notes"].swipeLeft()
        sleep(1)
        shot("max-zoom-next")
        XCTAssertEqual(next.frame.minX, card.minX, accuracy: 2)
    }

    /// In landscape the board runs under the side safe areas: rows reach the
    /// screen's far edge (a swipe that starts there scrolls the row), while
    /// the first card still rests clear of the camera.
    func testLandscapeBoardFillsTheScreen() {
        app.terminate()
        app.launchArguments += ["-AgendaPreviewBulk", "1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        sleep(2)
        shot("landscape")
        let window = app.windows.firstMatch
        let screen = window.frame
        XCTAssertGreaterThan(screen.width, screen.height)
        let card = app.otherElements["card-Agenda"]
        let before = card.frame
        XCTAssertGreaterThan(before.minX, 50)

        let y = (before.minY + 60) / screen.height
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: (screen.width - 20) / screen.width, dy: y))
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: y))
        edge.press(forDuration: 0.05, thenDragTo: left)
        sleep(1)
        shot("landscape-swiped")
        XCTAssertLessThan(card.frame.minX, before.minX - 100)
    }

    func testHeaderButtonsHideUntilMore() {
        let more = app.buttons["agenda-options"]
        XCTAssertFalse(app.buttons["open-meetings"].exists)
        XCTAssertFalse(app.buttons["open-search"].exists)
        shot("header-closed")
        more.tap()
        shot("header-opening")
        for id in ["open-meetings", "open-search", "open-usage", "open-settings"] {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 2), id)
        }
        sleep(1)
        shot("header-open")
        // Today's dot stays in view beside the buttons.
        XCTAssertLessThan(app.descendants(matching: .any)["progress-dots"].firstMatch.frame.minX + 40, app.buttons["open-meetings"].frame.minX)
        // Syncing is automatic: no sync button.
        XCTAssertFalse(app.buttons["sync-now"].exists)
        app.buttons["open-search"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["search-field"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["open-search"].exists)
        app.buttons["search-done"].tap()
        more.tap()
        XCTAssertTrue(app.buttons["open-search"].waitForExistence(timeout: 2))
        more.tap()
        XCTAssertTrue(waitForAbsence(app.buttons["open-search"]))
    }

    func testSettingsPaneChangesTheMacsSettings() {
        app.buttons["agenda-options"].tap()
        XCTAssertTrue(app.buttons["open-settings"].waitForExistence(timeout: 2))
        app.buttons["open-settings"].tap()
        sleep(1)
        shot("settings")
        XCTAssertTrue(shows("8 pts"))
        XCTAssertTrue(shows("1.5 pts/day"))
        // Stepping shows at once and goes to the Mac when it pauses.
        app.buttons["setting-daily-goal-Increment"].tap()
        app.buttons["setting-daily-goal-Increment"].tap()
        XCTAssertTrue(shows("10 pts"))
        XCTAssertTrue(shows("Sending to the Mac…"))
        // The retire time steps through useful values rather than by the hour.
        app.buttons["setting-retire-hours-Increment"].tap()
        XCTAssertTrue(shows("36 hours"))
        // Points off: the labels count tasks.
        app.switches["setting-points-enabled"].switches.firstMatch.tap()
        XCTAssertTrue(shows("Daily goal"))
        XCTAssertTrue(shows("10 tasks"))
        shot("settings-changed")
        app.swipeUp()
        XCTAssertTrue(shows("On the Mac") || shows("ON THE MAC"))
        shot("settings-mac")
        app.buttons["settings-done"].tap()
        XCTAssertTrue(waitForAbsence(app.buttons["settings-done"]))
    }

    func testTopOfMindRowHasNoTitle() {
        XCTAssertTrue(any("row-header-in_development").waitForExistence(timeout: 5))
        XCTAssertFalse(any("row-header-top_of_mind").exists)
        XCTAssertFalse(app.staticTexts["Top of Mind"].exists)
        shot("rows")
    }

    func testDragOntoLaterParksTodo() {
        let row = app.staticTexts["Write the release notes"]
        let later = app.buttons["later-agenda"]
        row.press(forDuration: 0.6, thenDragTo: later, withVelocity: .slow,
                  thenHoldForDuration: 0.6)
        shot("after-drag")
        XCTAssertTrue(waitForLabel(later, "Later, 3 todos", timeout: 5))
        shot("dragged-to-later")
    }

    func testDetailsSheetShowsNotes() {
        app.staticTexts["Harden broad CloudKit editing"].press(forDuration: 1.0)
        app.buttons["Details…"].tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 3))
        // A button: tapping a note edits it.
        XCTAssertTrue(app.buttons[
            "Conflicts resolve on the Mac; the phone shows them as Needs Review."
        ].waitForExistence(timeout: 2))
        shot("details")
        app.buttons["Cancel"].tap()
    }

    func testAddAndRewriteANote() {
        let todo = app.staticTexts["Harden broad CloudKit editing"]
        let old = "Conflicts resolve on the Mac; the phone shows them as Needs Review."
        todo.press(forDuration: 1.0)
        app.buttons["Details…"].tap()
        let add = app.descendants(matching: .any)["details-add-note"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 3))
        add.tap()
        add.typeText("Call them first")
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", old)).firstMatch.tap()
        let field = app.descendants(matching: .any)["details-note-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.typeText(" Checked.")
        shot("notes-editing")
        app.buttons["Save"].tap()
        XCTAssertTrue(todo.waitForExistence(timeout: 3))
        todo.press(forDuration: 1.0)
        app.buttons["Details…"].tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 3))
        let label = { (text: String) in
            self.app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        }
        XCTAssertTrue(label("Call them first").waitForExistence(timeout: 3))
        XCTAssertTrue(label("Checked.").exists)
        shot("notes-saved")
        app.buttons["Cancel"].tap()
    }

    func testDetailsSheetShowsBrief() {
        openBriefSheet()
        shot("brief-light")
        let buttons = app.descendants(matching: .any).matching(identifier: "todo-brief-link")
        XCTAssertEqual(buttons.count, 2)
        XCTAssertTrue(buttons["Open the test plan"].exists)
        XCTAssertTrue(buttons["Release notes draft"].exists)
        // A file: link can't open on iOS: its label shows as text, no button.
        XCTAssertFalse(buttons["Local screenshots"].exists)
        app.buttons["Cancel"].tap()
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        openBriefSheet()
        sleep(1)
        shot("brief-dark")
        app.buttons["Cancel"].tap()
        // A todo without a brief shows no brief box.
        app.staticTexts["Harden broad CloudKit editing"].press(forDuration: 1.0)
        app.buttons["Details…"].tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["todo-brief"].exists)
        app.buttons["Cancel"].tap()
    }

    private func openBriefSheet() {
        app.staticTexts["Review iOS board on physical iPhone"].press(forDuration: 1.0)
        app.buttons["Details…"].tap()
        XCTAssertTrue(app.navigationBars["Todo Details"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.descendants(matching: .any)["todo-brief"].waitForExistence(timeout: 2))
    }

    func testProjectSheet() {
        app.buttons["project-context-Agenda"].tap()
        XCTAssertTrue(app.staticTexts["Make active work visible without adding friction."]
            .waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["project-record-meeting"].exists)
        shot("project-sheet")
    }

    func testDarkModeBoardAndOverview() {
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        app.buttons["subitems-agenda-2"].tap()
        app.buttons["check-paper-3"].tap()
        sleep(1)
        shot("dark")
        app.otherElements["card-Agenda"].pinch(withScale: 0.5, velocity: -1.5)
        sleep(1)
        shot("dark-overview")
    }

    // MARK: Ending an edit

    func testTapAwayEndsEditingAndSaves() {
        app.staticTexts["Write the release notes"].tap()
        let field = app.descendants(matching: .any)["todo-text-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        field.typeText(" today")
        // Dead space: under the first row's short card, away from any control.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.55)).tap()
        XCTAssertTrue(waitForAbsence(app.keyboards.firstMatch))
        XCTAssertFalse(field.exists)
        XCTAssertTrue(app.staticTexts["Write the release notes today"].waitForExistence(timeout: 3))
        shot("tap-away-saved")
    }

    func testAddButtonKeepsTypingForTheNextTodo() {
        let field = app.textFields["add-todo-Agenda"]
        field.tap()
        field.typeText("First new todo")
        app.buttons["Add todo"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["First new todo"].waitForExistence(timeout: 3))
        sleep(1)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
    }

    // MARK: Progress dots and running

    private func dayKey(daysAgo: Int) -> String {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    /// The most recent weekday at least `from` days ago.
    private func weekdayKey(from: Int) -> String {
        var days = from
        while Calendar.current.isDateInWeekend(
            Calendar.current.date(byAdding: .day, value: -days, to: Date())!
        ) { days += 1 }
        return dayKey(daysAgo: days)
    }

    func testHeaderShowsDotsInsteadOfTitle() {
        XCTAssertTrue(any("progress-dots").waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Agenda"].firstMatch.isHittable
            && app.staticTexts["Agenda"].firstMatch.frame.minY < 100)
        let today = any("progress-dot-\(dayKey(daysAgo: 0))")
        XCTAssertTrue(today.exists)
        XCTAssertTrue(today.label.contains("today"))
        // Today is leftmost.
        let yesterday = any("progress-dot-\(dayKey(daysAgo: 1))")
        XCTAssertLessThan(today.frame.midX, yesterday.frame.midX)
    }

    func testTapDotShowsThatDaysAccomplishments() {
        let day = any("progress-dot-\(dayKey(daysAgo: 2))")
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        day.tap()
        XCTAssertTrue(any("day-detail").waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Finished “Ship the coding manual” "]
            .exists || app.staticTexts.containing(
                NSPredicate(format: "label CONTAINS 'Ship the coding manual'")
            ).firstMatch.exists)
        app.buttons["day-project-Annotation Tool"].tap()
        XCTAssertTrue(app.staticTexts["Manual chapter 1"].waitForExistence(timeout: 2))
        shot("day-detail")
    }

    func testDoubleTapDotMarksDayOff() {
        let key = weekdayKey(from: 1)
        let day = any("progress-dot-\(key)")
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        XCTAssertTrue(day.label.contains("workday"))
        day.doubleTap()
        XCTAssertTrue(waitForLabelContains(day, "day off"))
        shot("day-off")
        // Pending until the Mac confirms: a second change waits.
        day.doubleTap()
        XCTAssertTrue(app.staticTexts["Waiting for your Mac to confirm the last change to this day"]
            .waitForExistence(timeout: 3))
    }

    func testHolidayFromTheMacShowsAsDayOff() {
        // The preview's Mac marks one past weekday as a holiday.
        let key = weekdayKey(from: 4)
        let day = any("progress-dot-\(key)")
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        XCTAssertTrue(day.label.contains("day off"))
    }

    func testRunningTodoShowsLikeTheMac() {
        let text = app.staticTexts["Rerun models with new weights"]
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertTrue((text.value as? String ?? "").contains("an agent is working on it"))
        shot("running")
    }

    private func any(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    private func waitForLabelContains(_ element: XCUIElement, _ part: String) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@", part)
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
            timeout: 6
        ) == .completed
    }

    // MARK: Helpers

    /// Whether anything on screen reads `text`, in its label or its value
    /// (a stepper's or switch's text merges into one element).
    private func shows(_ text: String, timeout: TimeInterval = 3) -> Bool {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text))
            .firstMatch.waitForExistence(timeout: timeout)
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
