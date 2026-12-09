import XCTest

/// Work done while pinching a board the size of a real one. Not a
/// pass/fail check: compare the numbers (CPU time on a simulator; dropped
/// frames too on a device) before and after a change to
/// the board's zoom or layout. Run on its own:
/// `-only-testing:AgendaMobileUITests/BoardPinchPerformanceTests`.
final class BoardPinchPerformanceTests: XCTestCase {
    func testPinchHitchesOnALargeBoard() {
        let app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        // Unsigned simulator builds have no iCloud entitlement.
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += [
            "-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES",
            "-AgendaPreviewBulk", "40",
        ]
        app.launch()
        XCTAssertTrue(app.staticTexts["Write the release notes"].waitForExistence(timeout: 15))
        let board = app.scrollViews.firstMatch
        let pinch = XCTOSSignpostMetric(
            subsystem: "com.willschulz.Agenda.iOS", category: "Board", name: "pinch"
        )
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [pinch, XCTCPUMetric(application: app)], options: options) {
            board.pinch(withScale: 0.45, velocity: -0.6)
            board.pinch(withScale: 2.2, velocity: 0.6)
        }
    }
}
