import XCTest

/// Shared meetings (Labs) across three simulators: run `testPhones` on
/// simulators whose names contain "Host", "Guest" and "Guest2" at once (one
/// xcodebuild, a `-destination` each), with
/// `TEST_RUNNER_AGENDA_SHARED_RENDEZVOUS=<empty folder>` (the host writes its
/// join code there, as the others would scan it) and
/// `TEST_RUNNER_AGENDA_SHARED_AUDIO=<folder>` holding host.wav, guest.wav,
/// guest2.wav (the meeting as each phone hears it, its owner loudest) and
/// enroll_A.wav, enroll_B.wav, enroll_C.wav (each owner's voice sample: a
/// voice profile is required to share). Skipped otherwise.
///
/// If the guests sit at "Waiting for … to let you in", the Mac is probably on
/// a VPN or socket filter that holds traffic to its own LAN address (seen
/// with a corporate VPN client): add `TEST_RUNNER_AGENDA_SHARED_LOOPBACK=1`
/// so the guests dial the host's port on loopback (the host writes it to
/// port.txt in the rendezvous folder; DEBUG builds only).
///
/// The host (Avery) lets Blake in for the whole meeting and Casey (who asks
/// for Sensitive) only from now, stops, and waits until everyone has
/// everyone's transcript. When several UI-test runners won't run at once (a
/// busy Mac), run only the host here and launch each guest app directly on
/// its simulator with DEBUG arguments: `-agenda.labs.sharedMeetings YES
/// -AgendaOpenMeetings YES -AgendaMeetingEnrollFixture <enroll_B.wav>
/// -AgendaMeetingOwner Blake -AgendaSharedJoinCodeFile <folder>/code.txt
/// -AgendaSharedJoinName Blake -AgendaStopRecordingAfter 60
/// -AgendaRecordingFixtureAudio <guest.wav>` (Casey: `enroll_C.wav`,
/// `guest2.wav`, `-AgendaSharedJoinSensitive YES`). Add
/// `-AgendaSharedDropLinkAfter 8` to a guest to drop its link once after
/// joining: it must find the host's reconnect service and finish.
final class SharedMeetingPhonesUITests: XCTestCase {
    private var app: XCUIApplication!
    private var rendezvous: URL?
    private enum Role: String { case host, guest, guest2 }
    private var role: Role = .host

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["AGENDA_SHARED_RENDEZVOUS"], let audio = env["AGENDA_SHARED_AUDIO"] else {
            throw XCTSkip("Needs three simulators; see the class comment.")
        }
        let device = env["SIMULATOR_DEVICE_NAME"] ?? ""
        role = device.contains("Guest2") ? .guest2 : device.contains("Guest") ? .guest : .host
        // `TEST_RUNNER_AGENDA_SHARED_ROLE=host|guest|guest2` overrides the
        // name (a renamed simulator keeps its old name until it reboots).
        if let forced = env["AGENDA_SHARED_ROLE"].flatMap(Role.init(rawValue:)) { role = forced }
        rendezvous = URL(fileURLWithPath: folder)
        let (voice, owner) = [Role.host: ("A", "Avery"), .guest: ("B", "Blake"), .guest2: ("C", "Casey")][role]!
        app = XCUIApplication()
        app.launchEnvironment["AGENDA_PREVIEW_DATA"] = "1"
        app.launchEnvironment["AGENDA_DISABLE_CLOUDKIT"] = "1"
        app.launchArguments += [
            "-AgendaResetBoardState", "YES", "-AgendaNoPulse", "YES",
            "-AgendaOpenMeetings", "YES", "-AgendaResetMeetings", "YES",
            "-agenda.labs.sharedMeetings", "YES",
            "-AgendaMeetingEnrollFixture", "\(audio)/enroll_\(voice).wav", "-AgendaMeetingOwner", owner,
            "-AgendaRecordingFixtureAudio", "\(audio)/\(role.rawValue).wav",
        ]
        if env["AGENDA_SHARED_LOOPBACK"] != nil {
            // The Mac's VPN or socket filter can swallow simulator traffic to
            // its LAN address: guests dial the host's port on loopback.
            app.launchArguments += ["-AgendaSharedPortFile", "\(folder)/port.txt"]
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

    func testPhones() throws {
        switch role {
        case .host: try hostPhone()
        case .guest: try guestPhone(name: "Blake", sensitive: false)
        case .guest2: try guestPhone(name: "Casey", sensitive: true)
        }
    }

    private func hostPhone() throws {
        let record = app.buttons["record-meeting"]
        XCTAssertTrue(record.waitForExistence(timeout: 30))
        record.tap()
        nudge()
        XCTAssertTrue(app.buttons["stop-recording"].waitForExistence(timeout: 10))

        app.buttons["shared-invite"].tap()
        let name = app.textFields["shared-host-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10), "a voice profile is needed first")
        enter("Avery", into: name)
        shot("01-host-start")
        app.buttons["shared-show-code"].tap()
        XCTAssertTrue(app.images["shared-qr"].waitForExistence(timeout: 5))
        let code = app.staticTexts["shared-code-text"]
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        shot("02-host-code")
        try code.label.write(to: rendezvous!.appendingPathComponent("code.txt"), atomically: true, encoding: .utf8)

        // Whoever asks first gets the whole meeting; the second only from now.
        // `TEST_RUNNER_AGENDA_SHARED_GUESTS=Casey` (say) runs with fewer
        // phones when the Mac won't boot three simulators.
        let expected = (ProcessInfo.processInfo.environment["AGENDA_SHARED_GUESTS"] ?? "Blake,Casey")
            .split(separator: ",").map(String.init)
        var admitted: [String] = []
        for index in 0..<expected.count {
            let approve = app.buttons["shared-approve"]
            XCTAssertTrue(approve.waitForExistence(timeout: 900), "nobody asked to join")
            let asking = app.staticTexts.containing(NSPredicate(format: "label ENDSWITH %@", " wants to join"))
                .firstMatch.label.replacingOccurrences(of: " wants to join", with: "")
            shot("0\(3 + index * 2)-host-approve-\(asking)")
            if index == 0 { approve.tap() } else { app.buttons["shared-approve-from-now"].tap() }
            admitted.append(asking)
            XCTAssertTrue(app.descendants(matching: .any)["shared-person-\(asking)"].waitForExistence(timeout: 15))
            shot("0\(4 + index * 2)-host-people")
        }
        XCTAssertEqual(Set(admitted), Set(expected))
        app.buttons["Close"].firstMatch.tap()

        let banner = app.descendants(matching: .any)["shared-meeting-banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor(banner, contains: "shared with", timeout: 20), banner.label)
        // Casey asked for Sensitive: letting her in makes it Sensitive for all.
        if expected.contains("Casey") {
            XCTAssertTrue(waitFor(banner, contains: "Sensitive", timeout: 20), banner.label)
        }
        shot("07-host-recording-shared")
        sleep(10)
        stopAndTranscribe()
        let detailBanner = app.descendants(matching: .any)["shared-meeting-banner"]
        XCTAssertTrue(detailBanner.waitForExistence(timeout: 30))
        shot("08-host-waiting")
        XCTAssertTrue(waitFor(detailBanner, contains: "Transcripts shared", timeout: 900), detailBanner.label)
        shot("09-host-finished")
        backToMeetings(expecting: expected.map { "\($0)’s recording" }, shot: "10-host-meetings")
    }

    private func guestPhone(name: String, sensitive: Bool) throws {
        let join = app.buttons["join-shared-meeting"]
        XCTAssertTrue(join.waitForExistence(timeout: 30))
        // Casey waits for Blake, so the host meets them in a known order.
        let first = (ProcessInfo.processInfo.environment["AGENDA_SHARED_GUESTS"] ?? "Blake")
            .split(separator: ",").first.map(String.init)
        let wait = name == first ? "code.txt" : "blake-joined.txt"
        let file = rendezvous!.appendingPathComponent(wait)
        let deadline = Date().addingTimeInterval(900)
        while !FileManager.default.fileExists(atPath: file.path) {
            XCTAssertLessThan(Date(), deadline, "never got \(wait)")
            sleep(1)
        }
        let code = try String(contentsOf: rendezvous!.appendingPathComponent("code.txt"), encoding: .utf8)
        join.tap()
        let field = app.textFields["shared-code-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "a voice profile is needed first")
        field.tap()
        field.typeText(code)
        app.buttons["shared-use-code"].tap()
        let nameField = app.textFields["shared-guest-name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Join Avery’s meeting?"].exists)
        enter(name, into: nameField)
        if app.keyboards.count > 0 { nameField.typeText("\n") }
        if sensitive {
            // Tap the switch itself: the row's middle is its label.
            let toggle = app.switches["shared-guest-sensitive"].firstMatch
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            XCTAssertEqual(toggle.value as? String, "1", "Sensitive should be on")
        }
        shot("\(name)-1-consent")
        app.buttons["shared-agree"].tap()
        nudge()
        XCTAssertTrue(app.buttons["stop-recording"].waitForExistence(timeout: 10))
        let banner = app.descendants(matching: .any)["shared-meeting-banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        shot("\(name)-2-waiting")
        XCTAssertTrue(waitFor(banner, contains: "shared with", timeout: 600), banner.label)
        if sensitive { XCTAssertTrue(waitFor(banner, contains: "Sensitive", timeout: 20), banner.label) }
        if name == "Blake" {
            try "".write(to: rendezvous!.appendingPathComponent("blake-joined.txt"), atomically: true, encoding: .utf8)
            // Told when Casey joins.
            XCTAssertTrue(app.descendants(matching: .any)["shared-notice"].waitForExistence(timeout: 600))
        }
        shot("\(name)-3-recording-shared")
        sleep(6)
        stopAndTranscribe()
        let detailBanner = app.descendants(matching: .any)["shared-meeting-banner"]
        XCTAssertTrue(detailBanner.waitForExistence(timeout: 30))
        XCTAssertTrue(waitFor(detailBanner, contains: "Transcripts shared", timeout: 900), detailBanner.label)
        shot("\(name)-4-finished")
        let guests = (ProcessInfo.processInfo.environment["AGENDA_SHARED_GUESTS"] ?? "Blake,Casey")
            .split(separator: ",").map(String.init)
        let others = (["Avery"] + guests).filter { $0 != name }.map { "\($0)’s recording" }
        backToMeetings(expecting: others, shot: "\(name)-5-meetings")
    }

    private func backToMeetings(expecting titles: [String], shot name: String) {
        app.navigationBars.buttons.element(boundBy: 0).tap()
        sleep(2)
        app.swipeUp()   // the list starts below the record button
        sleep(1)
        shot(name)
        for title in titles {
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
                .waitForExistence(timeout: 15), title)
        }
    }

    private func stopAndTranscribe() {
        app.buttons["stop-recording"].tap()
        let confirm = app.buttons["Stop and transcribe"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
    }

    /// Lets the interruption monitor answer a permission alert.
    /// The name may already be filled in from the voice profile: replace it.
    private func enter(_ text: String, into field: XCUIElement) {
        if (field.value as? String) == text { return }
        field.tap()
        let current = (field.value as? String) ?? ""
        if !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(text)
    }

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
