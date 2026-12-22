import XCTest

/// Plays all of Learn Agenda the way a person would, on the sample board,
/// doing what each step asks on the control it rings. A stand-in Mac
/// (`-AgendaPreviewMacConfirms`) confirms each change a moment later.
///
/// Fails when a step's control isn't on screen, a step never completes,
/// the card covers the ringed control (or a popover, a short sheet, or the
/// keyboard), or a ring pulses on a step that only points. Every step is
/// screenshotted (attachments `<nn>-<chapter>.<step>`) to read the copy
/// against the screen. **A new step that needs more than a tap on its
/// ring, or Next, needs a case in `act(_:)`.**
///
/// Set AGENDA_UITEST_SHOTS to a folder to also write the screenshots there.
final class TutorialWalkthroughUITests: XCTestCase {
    private var app: XCUIApplication!
    private var shot = 0
    /// What the board on screen holds: the preview board by default, the
    /// sample board (Try a sample board) in `testWholeTutorialOnTheSampleBoard`.
    private var pinchText = "Review iOS board on physical iPhone"
    private var firstProjectName = "Agenda"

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

    func testWholeTutorial() throws {
        app.launchArguments += ["-UITestTutorialReset"]
        // TUTORIAL_START_CHAPTER plays one chapter (for iterating on it).
        let only = ProcessInfo.processInfo.environment["TUTORIAL_START_CHAPTER"] ?? ""
        if !only.isEmpty { app.launchArguments += ["-UITestTutorialChapter", only] }
        app.launch()
        try playTour(only: only)
    }

    /// Shared meetings (Labs): its chapter is offered only with the switch
    /// on, and plays on the board and in Meetings.
    func testSharedMeetingsChapter() throws {
        app.launchArguments += ["-UITestTutorialReset", "-agenda.labs.sharedMeetings", "YES",
                                "-UITestTutorialChapter", "shared-meetings"]
        app.launch()
        try playTour(only: "shared-meetings")
        XCTAssertFalse(any("tutorial.card").exists, "the chapter ended")
    }

    /// Sensitive meetings (Labs): offered only with its switch on; marks the
    /// New meeting screen's Sensitive row.
    func testSensitiveMeetingsChapter() throws {
        app.launchArguments += ["-UITestTutorialReset", "-agenda.labs.sensitiveMeetings", "YES",
                                "-UITestTutorialChapter", "sensitive-meetings"]
        app.launch()
        try playTour(only: "sensitive-meetings")
        XCTAssertFalse(any("tutorial.card").exists, "the chapter ended")
    }

    /// Calendar (Labs): its chapter is offered only with the switch on, and
    /// plays on this week, the calendar sheet and a todo's date menu.
    func testCalendarChapter() throws {
        app.launchArguments += ["-UITestTutorialReset", "-agenda.labs.calendar", "YES",
                                "-UITestTutorialChapter", "calendar"]
        app.launch()
        try playTour(only: "calendar")
        XCTAssertFalse(any("tutorial.card").exists, "the chapter ended")
    }

    /// The same tour on Try a sample board, as someone without a Mac (an
    /// App Store reviewer, say) would play it: no preview data, an empty
    /// board waiting for the Mac, then the sample and its own stand-in Mac.
    func testWholeTutorialOnTheSampleBoard() throws {
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = nil
        app.launchArguments.removeAll { $0 == "-AgendaPreviewMacConfirms" || $0 == "YES" }
        app.launchArguments += ["-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES", "-UITestTutorialReset"]
        pinchText = "Tap a todo's circle to start it, and again to finish it"
        firstProjectName = "Getting Started"
        app.launch()
        let tryIt = app.buttons["try-sample-board"]
        XCTAssertTrue(tryIt.waitForExistence(timeout: 15), "Try a sample board on the waiting screen")
        tryIt.tap()
        XCTAssertTrue(any("sample-board-banner").waitForExistence(timeout: 10))
        try playTour(only: "")
    }

    private func playTour(only: String) throws {
        if only.isEmpty {
            let start = app.buttons["tutorial.offer.start"]
            XCTAssertTrue(start.waitForExistence(timeout: 15), "the first-run offer did not appear")
            sleep(1)
            snap("offer")
            touch(start)
        }

        var stepsDone = 0
        var chaptersDone = 0
        var lastStep = ""
        var repeats = 0
        while true {
            let card = any("tutorial.card")
            guard card.waitForExistence(timeout: 8) else { break }  // the tour ended
            if any("tutorial.arriving").exists {
                usleep(400_000)
                continue
            }
            if any("tutorial.chapterDone").exists {
                chaptersDone += 1
                sleep(1)
                snap("chapter-done-\(chaptersDone)")
                let stop = app.buttons["tutorial.stop"]
                touch(!only.isEmpty && stop.exists ? stop : app.buttons["tutorial.continue"])
                sleep(1)
                continue
            }
            let stepElement = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'tutorial.step.'")).firstMatch
            guard stepElement.waitForExistence(timeout: 5) else {
                XCTFail("the card shows no step")
                return
            }
            let step = String(stepElement.identifier.dropFirst("tutorial.step.".count))
            if step == lastStep {
                repeats += 1
                snap("\(step)-still-waiting-\(repeats)")
                XCTAssertLessThan(repeats, 3, "step \(step) never completed")
            } else {
                repeats = 0
                lastStep = step
                try settle(step)
                // A step that only waited for the Mac has moved on by itself.
                if !any("tutorial.step.\(step)").exists { continue }
            }
            try act(step)
            stepsDone += 1
            XCTAssertLessThan(stepsDone, 120, "the tour looped")
            let gone = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"),
                object: any("tutorial.step.\(step)")
            )
            _ = XCTWaiter().wait(for: [gone], timeout: 10)
        }
        snap("finished")
        if only.isEmpty {
            XCTAssertEqual(chaptersDone, 7, "every chapter should finish")
            XCTAssertGreaterThan(stepsDone, 25)
        }
    }

    /// Dismissing the offer is for good; Settings › Learn Agenda has the
    /// chapter map and starts any chapter.
    func testOfferDismissedAndChapterMap() {
        app.launchArguments += ["-UITestTutorialReset"]
        app.launch()
        let dismiss = app.buttons["tutorial.offer.dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 15))
        dismiss.tap()
        XCTAssertTrue(waitForAbsence(any("tutorial.offer")))

        // Relaunch without the reset: still gone.
        app.terminate()
        app.launchArguments.removeAll { $0 == "-UITestTutorialReset" }
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 15))
        sleep(1)
        XCTAssertFalse(any("tutorial.offer").exists, "a dismissed offer came back")

        app.buttons["agenda-options"].tap()
        XCTAssertTrue(app.buttons["open-settings"].waitForExistence(timeout: 3))
        app.buttons["open-settings"].tap()
        let learn = any("settings-learn-agenda")
        // On a small phone the row is below the fold: scroll to it.
        _ = app.buttons["settings-done"].waitForExistence(timeout: 5)
        for _ in 0..<4 where !learn.exists {
            app.swipeUp()
        }
        XCTAssertTrue(learn.waitForExistence(timeout: 5))
        snap("settings-learn-row")
        learn.tap()
        XCTAssertTrue(any("tutorial.chapter.board").waitForExistence(timeout: 5))
        XCTAssertTrue(any("tutorial.map.resume").exists)
        snap("chapter-map")
        // A small phone shows part of the map: scroll down it.
        for id in ["board", "todos", "menu", "details", "search", "project", "settings"] {
            let row = any("tutorial.chapter.\(id)")
            for _ in 0..<3 where !row.exists { app.swipeUp() }
            XCTAssertTrue(row.exists, id)
        }
        XCTAssertFalse(any("tutorial.chapter.shared-meetings").exists, "a Labs chapter shows only with its switch on")
        XCTAssertFalse(any("tutorial.chapter.sensitive-meetings").exists, "a Labs chapter shows only with its switch on")
        XCTAssertFalse(any("tutorial.chapter.calendar").exists, "a Labs chapter shows only with its switch on")
        let search = any("tutorial.chapter.search")
        for _ in 0..<3 where !(search.exists && search.isHittable) { app.swipeDown() }
        search.tap()
        let first = any("tutorial.step.search.more")
        XCTAssertTrue(first.waitForExistence(timeout: 8), "Replay should start the chosen chapter")
        snap("replay-search")
        touch(app.buttons["tutorial.menu"])
        XCTAssertTrue(app.buttons["tutorial.exit"].waitForExistence(timeout: 3))
        snap("card-menu")
        touch(app.buttons["tutorial.exit"])
        XCTAssertTrue(waitForAbsence(any("tutorial.card")))
    }

    // MARK: - Checks on each step

    /// Waits for the ring to settle and the Mac to confirm, screenshots the
    /// step, and checks the card against what it must not cover.
    private func settle(_ step: String) throws {
        usleep(1_200_000)
        let waiting = any("tutorial.waitingForMac")
        if waiting.exists {
            snap("\(step)-waiting-for-mac")
            XCTAssertEqual(any("tutorial.target").value as? String, "steady",
                           "\(step): the ring must hold still while the Mac confirms")
            XCTAssertTrue(waitForAbsence(waiting, timeout: 15), "\(step): the Mac never confirmed")
            usleep(800_000)
            if !any("tutorial.step.\(step)").exists { return }
        }
        snap(step)
        XCTAssertFalse(any("tutorial.anchorMissing").exists, "\(step): its control is not on screen")

        let card = any("tutorial.card").frame
        let target = any("tutorial.target")
        if target.exists {
            let overlap = card.intersection(target.frame)
            XCTAssertTrue(overlap.isNull || overlap.width * overlap.height < 1,
                          "\(step): the card \(card) covers the ring \(target.frame)")
            let pulse = target.value as? String
            if app.buttons["tutorial.next"].exists {
                XCTAssertEqual(pulse, "steady", "\(step) only points, so its ring must not pulse")
            } else if !Self.outsideTouchSteps.contains(step) {
                XCTAssertEqual(pulse, "pulse", "\(step) waits for a tap on its ring, which should pulse")
            }
        }
        let clear = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tutorial.keepClear.'"))
        for index in 0..<clear.count {
            let frame = clear.element(boundBy: index).frame
            let overlap = card.intersection(frame)
            XCTAssertTrue(overlap.isNull || overlap.width * overlap.height < 1,
                          "\(step): the card covers a popover or sheet at \(frame)")
        }
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists, keyboard.frame.height > 0 {
            XCTAssertLessThanOrEqual(card.maxY, keyboard.frame.minY + 1, "\(step): the card is under the keyboard")
        }
    }

    private static let outsideTouchSteps: Set<String> = ["board.zoom-out", "board.day-detail"]

    // MARK: - What each step asks for

    private func act(_ step: String) throws {
        if app.buttons["tutorial.next"].exists {
            touch(app.buttons["tutorial.next"])
            return
        }
        switch step {
        case "board.zoom-out":
            // High on the card: a pinch whose finger lifts over "Later…"
            // toggles that list (the board's pinch doesn't cancel the tap).
            app.staticTexts[pinchText].pinch(withScale: 0.45, velocity: -1.5)
        case "board.day-detail":
            // Outside the popover and the card, in the board's margin.
            let card = any("tutorial.card").frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: 6, dy: card.maxY + 20)).tap()
        case "todos.add", "menu.add", "details.add", "calendar.add":
            let field = app.textFields["add-todo-\(firstProjectName)"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            touch(field)
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "keyboard")
            sleep(1)
            snap("\(step)-typing")
            try settleKeyboard(step)
            let text = ["todos.add": "Water the plants", "menu.add": "Call the bank",
                        "details.add": "Renew passport", "calendar.add": "Book the dentist"][step]!
            app.typeText(text + "\n")
        case "menu.to-later":
            press(any("tutorial.target"), seconds: 1.0)
            let move = app.buttons["Move to Later"]
            XCTAssertTrue(move.waitForExistence(timeout: 4), "the todo's menu")
            snap("\(step)-menu")
            touch(move)
        case "details.open":
            press(any("tutorial.target"), seconds: 1.0)
            let details = app.buttons["Details…"]
            XCTAssertTrue(details.waitForExistence(timeout: 4), "the todo's menu")
            snap("\(step)-menu")
            touch(details)
        case "calendar.plan":
            press(any("tutorial.target"), seconds: 1.0)
            let date = app.buttons["Date"]
            XCTAssertTrue(date.waitForExistence(timeout: 4), "the todo's menu")
            snap("\(step)-menu")
            touch(date)
            let today = app.buttons["Today"]
            XCTAssertTrue(today.waitForExistence(timeout: 4), "the Date menu")
            snap("\(step)-date-menu")
            touch(today)
        case "details.deadline":
            let toggle = app.switches["Deadline"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 4))
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        case "sensitive-meetings.mark":
            let toggle = app.switches["meeting-sensitive"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 4))
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        case "search.type":
            app.typeText("review")
        case "settings.refresh":
            // Pull the board down from high on it, clear of the card at the bottom.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.1,
                       thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)))
        default:
            // A step that waits for the Mac asks nothing of the person.
            if !any("tutorial.doThis").exists && !any("tutorial.waitingForMac").exists {
                return
            }
            let target = any("tutorial.target")
            XCTAssertTrue(target.waitForExistence(timeout: 5), "\(step): no ring to tap")
            touch(target)
        }
    }

    /// While the keyboard is up, the card stays above it and off the field.
    private func settleKeyboard(_ step: String) throws {
        let card = any("tutorial.card").frame
        let keyboard = app.keyboards.firstMatch.frame
        XCTAssertLessThanOrEqual(card.maxY, keyboard.minY + 1, "\(step): the card is under the keyboard")
        let target = any("tutorial.target")
        if target.exists {
            let overlap = card.intersection(target.frame)
            XCTAssertTrue(overlap.isNull || overlap.width * overlap.height < 1,
                          "\(step): with the keyboard up the card covers the field")
        }
    }

    // MARK: - Helpers

    private func any(_ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// A real touch at the element's centre. XCUITest calls anything under
    /// the tour's window "not hittable", though touches in the ring pass
    /// through to it, so tap by coordinate the way a finger does.
    private func touch(_ element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func press(_ element: XCUIElement, seconds: TimeInterval) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: seconds)
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval = 4) -> Bool {
        XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)],
            timeout: timeout
        ) == .completed
    }

    private func snap(_ name: String) {
        shot += 1
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = String(format: "%02d-%@", shot, name)
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["AGENDA_UITEST_SHOTS"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("\(attachment.name ?? name).png")
            try? screenshot.pngRepresentation.write(to: url)
        }
    }
}
