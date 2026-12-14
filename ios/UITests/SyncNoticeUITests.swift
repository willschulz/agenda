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
        if let appearance = ProcessInfo.processInfo.environment["AGENDA_UITEST_APPEARANCE"] {
            app.launchArguments += ["-AgendaAppearance", appearance]
        }
    }

    private func launch(_ issue: String, extra: [String] = []) {
        app.launchArguments += ["-AgendaPreviewSyncIssue", issue] + extra
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 10))
    }

    func testOfflineIsQuietAndClearsWhenBackOnline() {
        launch("offline", extra: ["-AgendaPreviewReconnectAfter", "14"])
        let offline = app.descendants(matching: .any)["agenda-offline-notice"].firstMatch
        // Nothing waiting to send: being offline needs no message at all.
        XCTAssertFalse(offline.exists)
        XCTAssertFalse(app.descendants(matching: .any)["agenda-sync-notice"].firstMatch.exists)
        shot("offline-nothing-pending")

        let check = app.buttons["check-agenda-6"]
        check.tap()
        XCTAssertTrue(offline.waitForExistence(timeout: 6))
        XCTAssertTrue(offline.label.hasPrefix("Offline. Changes will sync"))
        // No system error text (the sample board has a todo that mentions
        // CloudKit, so look only for a message that starts with it).
        XCTAssertFalse(app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "CloudKit")
        ).firstMatch.exists)
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.exists)
        shot("offline-with-pending-change")

        // Back online: the line goes; the row's clock stays until the Mac
        // confirms.
        XCTAssertTrue(waitForAbsence(offline, timeout: 25))
        XCTAssertTrue(app.images["Waiting for the Mac"].firstMatch.exists)
        shot("back-online")
    }

    func testNotSignedInIsShownPlainly() {
        launch("notSignedIn")
        let notice = app.descendants(matching: .any)["agenda-sync-notice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3))
        XCTAssertTrue(notice.label.hasPrefix("Not signed in to iCloud"))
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

    func testRealFailureStaysVisible() {
        launch("failed")
        XCTAssertTrue(app.staticTexts["CloudKit save failed: The record could not be saved."]
            .waitForExistence(timeout: 3))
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
