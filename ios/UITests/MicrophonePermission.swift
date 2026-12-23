import XCTest

extension XCUIApplication {
    /// Taps a control that starts a recording and allows the microphone if
    /// iOS asks, whenever its alert appears. Returns whether `started`, a
    /// view of the recording screen, showed up.
    ///
    /// The alert is answered directly, not by an interruption monitor: a
    /// monitor runs only at the next tap, which can come before the alert.
    /// Since iOS 27 the alert also has its Allow button twice, one inside
    /// the other, so asking for the one button named "Allow" fails.
    func tapToRecord(
        _ control: XCUIElement, started: XCUIElement, timeout: TimeInterval = 15
    ) -> Bool {
        control.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            .alerts.buttons["Allow"].firstMatch
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if allow.exists { allow.tap() }
            if started.waitForExistence(timeout: 0.5) { return true }
        }
        return false
    }
}
