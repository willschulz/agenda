import XCTest

/// Joining a recording another device is making. The simulator has no
/// iCloud, so `-AgendaFakeJoinableSession` (DEBUG only) stands in for a Mac
/// recording "Weekly sync", a one-on-one with Alex.
final class MeetingJoinUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(fakeSession: Bool, extra: [String] = []) {
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        // Unsigned simulator builds have no iCloud entitlement.
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += [
            "-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES",
            "-AgendaOpenMeetings", "YES", "-AgendaResetMeetings", "YES",
            "-AgendaMeetingSamples", "YES",
        ]
        if fakeSession { app.launchArguments += ["-AgendaFakeJoinableSession", "YES"] }
        app.launchArguments += extra
        app.launch()
    }

    func testJoinReplacesRecordWhileAnotherDeviceRecords() {
        launch(fakeSession: true)
        let join = app.buttons["join-recording"]
        XCTAssertTrue(join.waitForExistence(timeout: 10))
        XCTAssertTrue(join.isHittable)
        XCTAssertEqual(join.label, "Join the recording on Studio Mac")
        let summary = app.staticTexts["join-summary"]
        XCTAssertTrue(summary.exists)
        XCTAssertTrue(summary.label.contains("Studio Mac"))
        XCTAssertTrue(summary.label.contains("Weekly sync"))
        // Record is still there, but as the small "Record separately".
        let separately = app.buttons["record-meeting"]
        XCTAssertTrue(separately.exists)
        XCTAssertEqual(separately.label, "Record separately")
        XCTAssertLessThan(separately.frame.height, join.frame.height / 2)
        XCTAssertFalse(app.staticTexts["record-summary"].exists)
        shot("join")
    }

    func testOtherSessionsAreOfferedAsLinks() {
        launch(fakeSession: true, extra: ["-AgendaFakeJoinableCount", "2"])
        XCTAssertTrue(app.buttons["join-recording"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Join Spare iPhone’s recording instead"].exists)
        shot("join-two")
    }

    func testJoiningRecordsTheSharedMeeting() {
        launch(fakeSession: true)
        let join = app.buttons["join-recording"]
        XCTAssertTrue(join.waitForExistence(timeout: 10))
        allowMicrophone()
        join.tap()
        // A harmless tap (top edge) lets the monitor answer a permission alert.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04)).tap()
        let stop = app.buttons["stop-recording"]
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        let timer = app.staticTexts["recording-timer"]
        XCTAssertTrue(timer.exists)
        // The clock moves on its own, with nothing else on screen changing.
        XCTAssertTrue(waitForLabelChange(timer, from: timer.label))
        // The shared title, mode and participants came along.
        XCTAssertTrue(app.staticTexts["Weekly sync"].exists)
        XCTAssertTrue(app.buttons["recording-details"].label.contains("Alex"))
        XCTAssertTrue(app.staticTexts["recording-hint"].label.contains("other person"))
        shot("joined-recording")

        stop.tap()
        let confirm = app.buttons["Stop and transcribe"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 5))
        // Back on Meetings, the other device is still recording: Join again.
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(join.waitForExistence(timeout: 5))
    }

    func testWithoutAnotherDeviceRecordIsTheBigButton() {
        launch(fakeSession: false)
        let record = app.buttons["record-meeting"]
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        XCTAssertTrue(record.isHittable)
        XCTAssertEqual(record.label, "Record a meeting")
        XCTAssertFalse(app.buttons["join-recording"].exists)
        XCTAssertTrue(app.staticTexts["record-summary"].exists)
    }

    private func waitForLabelChange(_ element: XCUIElement, from label: String) -> Bool {
        let changed = expectation(for: NSPredicate(format: "label != %@", label), evaluatedWith: element)
        return XCTWaiter().wait(for: [changed], timeout: 4) == .completed
    }

    private func allowMicrophone() {
        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            let allow = alert.buttons["Allow"]
            guard allow.exists else { return false }
            allow.tap()
            return true
        }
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
