import XCTest

/// Shared meetings (Labs) across two simulators: run `testTwoPhones` on two
/// simulators at once (one xcodebuild, two `-destination`s), one whose name
/// contains "Host" and one whose name contains "Guest", with
/// `TEST_RUNNER_AGENDA_SHARED_RENDEZVOUS=<empty folder>` (the host writes
/// its join code there, as the guest would scan it). Skipped otherwise.
///
/// When two UI-test runners won't run at once (a busy Mac), run only the
/// host here and launch the guest app directly on the second simulator
/// with DEBUG arguments: `-agenda.labs.sharedMeetings YES
/// -AgendaSharedJoinCodeFile <folder>/code.txt -AgendaSharedJoinName Blake
/// -AgendaStopRecordingAfter 45 -AgendaRecordingFixtureAudio <guest.wav>`.
/// Both record for real (the simulator's microphone), approve each other,
/// stop, transcribe and swap transcripts over the local network. Add
/// `-AgendaSharedDropLinkAfter 8` to the guest to drop the link once after
/// joining: it must find the host's reconnect service and finish the swap
/// (stage 2; the guest logs "shared meetings: linked (guest)").
final class SharedMeetingTwoPhoneUITests: XCTestCase {
    private var app: XCUIApplication!
    private var rendezvous: URL?

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let folder = ProcessInfo.processInfo.environment["AGENDA_SHARED_RENDEZVOUS"] else {
            throw XCTSkip("Needs two simulators; see the class comment.")
        }
        rendezvous = URL(fileURLWithPath: folder)
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += [
            "-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES",
            "-AgendaOpenMeetings", "YES", "-AgendaResetMeetings", "YES",
            "-agenda.labs.sharedMeetings", "YES",
        ]
        // Optional: `TEST_RUNNER_AGENDA_SHARED_AUDIO=<folder>` with host.wav and
        // guest.wav, a known conversation each phone "records" in place of
        // the simulator's silent microphone.
        if let audio = ProcessInfo.processInfo.environment["AGENDA_SHARED_AUDIO"] {
            let role = (ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? "").contains("Guest") ? "guest" : "host"
            app.launchArguments += ["-AgendaRecordingFixtureAudio", "\(audio)/\(role).wav"]
        }
        addUIInterruptionMonitor(withDescription: "Permissions") { alert in
            for label in ["Allow", "OK", "Allow While Using App"] where alert.buttons[label].exists {
                alert.buttons[label].tap()
                return true
            }
            return false
        }
        app.launch()
    }

    func testTwoPhones() throws {
        let device = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        if device.contains("Host") { try hostPhone() } else if device.contains("Guest") { try guestPhone() } else {
            throw XCTSkip("Name the simulators … Host and … Guest.")
        }
    }

    private func hostPhone() throws {
        let record = app.buttons["record-meeting"]
        XCTAssertTrue(record.waitForExistence(timeout: 15))
        record.tap()
        nudge()
        XCTAssertTrue(app.buttons["stop-recording"].waitForExistence(timeout: 10))

        app.buttons["shared-invite"].tap()
        let name = app.textFields["shared-host-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Avery")
        app.buttons["shared-show-code"].tap()
        XCTAssertTrue(app.images["shared-qr"].waitForExistence(timeout: 5))
        let code = app.staticTexts["shared-code-text"]
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        shot("1-host-code")
        try code.label.write(to: rendezvous!.appendingPathComponent("code.txt"), atomically: true, encoding: .utf8)

        let approve = app.buttons["shared-approve"]
        XCTAssertTrue(approve.waitForExistence(timeout: 900), "nobody asked to join")
        XCTAssertTrue(app.staticTexts["Blake wants to join"].exists)
        shot("3-host-approve")
        approve.tap()

        let banner = app.descendants(matching: .any)["shared-meeting-banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor(banner, contains: "shared with Blake", timeout: 20))
        shot("5-host-recording-shared")
        sleep(6)
        stopAndTranscribe()
        let detailBanner = app.descendants(matching: .any)["shared-meeting-banner"]
        XCTAssertTrue(detailBanner.waitForExistence(timeout: 20))
        XCTAssertTrue(waitFor(detailBanner, contains: "swapped", timeout: 900), detailBanner.label)
        shot("7-host-swapped")
    }

    private func guestPhone() throws {
        let join = app.buttons["join-shared-meeting"]
        XCTAssertTrue(join.waitForExistence(timeout: 15))
        let file = rendezvous!.appendingPathComponent("code.txt")
        let deadline = Date().addingTimeInterval(900)
        while !FileManager.default.fileExists(atPath: file.path) {
            XCTAssertLessThan(Date(), deadline, "the host never showed a code")
            sleep(1)
        }
        let code = try String(contentsOf: file, encoding: .utf8)
        join.tap()
        let field = app.textFields["shared-code-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(code)
        app.buttons["shared-use-code"].tap()
        let name = app.textFields["shared-guest-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Join Avery’s meeting?"].exists)
        name.tap()
        name.typeText("Blake\n")
        shot("2-guest-consent")
        app.buttons["shared-agree"].tap()
        nudge()
        XCTAssertTrue(app.buttons["stop-recording"].waitForExistence(timeout: 10))
        let banner = app.descendants(matching: .any)["shared-meeting-banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        shot("4-guest-waiting")
        XCTAssertTrue(waitFor(banner, contains: "shared with Avery", timeout: 600), banner.label)
        shot("6-guest-recording-shared")
        sleep(4)
        stopAndTranscribe()
        let detailBanner = app.descendants(matching: .any)["shared-meeting-banner"]
        XCTAssertTrue(detailBanner.waitForExistence(timeout: 20))
        XCTAssertTrue(waitFor(detailBanner, contains: "swapped", timeout: 900), detailBanner.label)
        shot("8-guest-swapped")
        // Back on Meetings: the host's transcript is filed as its own recording.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Avery’s recording")).firstMatch
            .waitForExistence(timeout: 10))
        shot("9-guest-meetings")
    }

    private func stopAndTranscribe() {
        app.buttons["stop-recording"].tap()
        let confirm = app.buttons["Stop and transcribe"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
    }

    /// Lets the interruption monitor answer a permission alert.
    private func nudge() {
        sleep(1)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04)).tap()
    }

    private func waitFor(_ element: XCUIElement, contains text: String, timeout: TimeInterval) -> Bool {
        let match = expectation(for: NSPredicate(format: "label CONTAINS %@", text), evaluatedWith: element)
        return XCTWaiter().wait(for: [match], timeout: timeout) == .completed
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["AGENDA_UITEST_SHOTS"] {
            try? screenshot.pngRepresentation.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("shared-\(name).png"))
        }
    }
}
