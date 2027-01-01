import XCTest

/// How the board shows sync conditions (Debug builds, sample board). The
/// simulator has no Airplane Mode, so `-AgendaPreviewSyncIssue` plays them.
/// Set AGENDA_UITEST_SHOTS to a folder to save screenshots, and
/// AGENDA_UITEST_APPEARANCE to light or dark to pick the appearance.
final class SyncNoticeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += ["-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES"]
        // The cloud mark normally waits two minutes; here it shows at once.
        app.launchArguments += ["-AgendaPendingMarkAfter", "0"]
        // As on a phone past its first run: no Learn Agenda offer at the bottom.
        app.launchArguments += ["-agenda.tutorial.offerDismissed", "YES"]
        if let appearance = ProcessInfo.processInfo.environment["AGENDA_UITEST_APPEARANCE"] {
            app.launchArguments += ["-AgendaAppearance", appearance]
        }
    }

    private func launch(_ issue: String, extra: [String] = []) {
        app.launchArguments += ["-AgendaPreviewSyncIssue", issue] + extra
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
    }

    func testOfflineIsTheHeaderButtonAlone() {
        launch("offline", extra: ["-AgendaPreviewReconnectAfter", "16"])
        let button = app.buttons["agenda-offline"]
        XCTAssertTrue(button.waitForExistence(timeout: 3))
        // No line of text in the header, and no warning.
        XCTAssertFalse(app.descendants(matching: .any)["agenda-sync-notice"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Offline.")
        ).firstMatch.exists)
        // The header's "…" still opens the buttons.
        XCTAssertEqual(app.buttons["agenda-options"].label, "Show header buttons")
        shot("offline-nothing-pending")

        // The first change made offline gets a brief note; its row a clock.
        app.buttons["check-agenda-6"].tap()
        XCTAssertTrue(app.staticTexts["Saved on this iPhone until you're back online."]
            .waitForExistence(timeout: 3))
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.exists)
        shot("offline-first-change-note")
        XCTAssertTrue(waitForAbsence(
            app.staticTexts["Saved on this iPhone until you're back online."], timeout: 5
        ))
        XCTAssertTrue(button.exists)
        // No system error text (the sample board has a todo that mentions
        // CloudKit, so look only for a message that starts with it).
        XCTAssertFalse(app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "CloudKit")
        ).firstMatch.exists)
        shot("offline-with-pending-change")

        // Tapping the button explains.
        button.tap()
        let explanation = app.descendants(matching: .any)["agenda-offline-explanation"].firstMatch
        XCTAssertTrue(explanation.waitForExistence(timeout: 3))
        XCTAssertTrue(explanation.label.contains("1 change is saved on this iPhone"))
        shot("offline-explained")
        // Tap away to close it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
        XCTAssertTrue(waitForAbsence(explanation, timeout: 3))

        // Back online: the button goes; the row's clock stays until the
        // Mac confirms.
        XCTAssertTrue(waitForAbsence(button, timeout: 25))
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.exists)
        shot("back-online")
    }

    func testOfflineButtonStaysWithTheHeaderButtonsOut() {
        launch("offline")
        XCTAssertTrue(app.buttons["agenda-offline"].waitForExistence(timeout: 3))
        app.buttons["agenda-options"].tap()
        XCTAssertTrue(app.buttons["open-settings"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["agenda-offline"].isHittable)
        shot("offline-header-open")
    }

    func testNotSignedInIsShownPlainly() {
        launch("notSignedIn")
        let notice = app.descendants(matching: .any)["agenda-sync-notice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3))
        XCTAssertTrue(notice.label.hasPrefix("Not signed in to iCloud"))
        XCTAssertFalse(app.buttons["agenda-offline"].exists)
        shot("not-signed-in")
    }

    func testStorageFullIsShown() {
        launch("storageFull")
        let notice = app.descendants(matching: .any)["agenda-sync-notice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3))
        XCTAssertTrue(notice.label.hasPrefix("iCloud storage is full"))
        shot("storage-full")
    }

    func testLongOutageIsShown() {
        launch("serviceDown")
        let notice = app.descendants(matching: .any)["agenda-sync-notice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3))
        XCTAssertTrue(notice.label.hasPrefix("iCloud has been unavailable"))
        shot("service-down")
    }

    func testAccountNeedsAttentionIsShown() {
        launch("accountNeedsAttention")
        let notice = app.descendants(matching: .any)["agenda-sync-notice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3))
        XCTAssertTrue(notice.label.hasPrefix("iCloud needs attention"))
        shot("account-needs-attention")
    }

    func testRealFailureStaysVisible() {
        launch("failed")
        let notice = app.descendants(matching: .any)["agenda-sync-notice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3))
        XCTAssertEqual(notice.label, "CloudKit save failed: The record could not be saved.")
        shot("real-failure")
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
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
            let appearance = ProcessInfo.processInfo.environment["AGENDA_UITEST_APPEARANCE"] ?? "auto"
            let url = URL(fileURLWithPath: folder)
                .appendingPathComponent("SyncNotice-\(name)-\(appearance).png")
            try? screenshot.pngRepresentation.write(to: url)
        }
    }
}
