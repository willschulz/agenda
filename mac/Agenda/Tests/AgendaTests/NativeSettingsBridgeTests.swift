import XCTest
@testable import Agenda

@MainActor
private final class FakeSettingsHost: NativeSettingsHost {
    var state = NativeSettingsState(
        version: "1.2.3", build: "45", localAddress: "http://127.0.0.1:8562/",
        syncAvailable: false, syncEnabled: false, syncStatus: nil,
        launchAtLoginAvailable: true, launchAtLogin: false,
        launchAtLoginMessage: "Disabled", launchAtLoginNeedsApproval: false,
        canCheckForUpdates: true
    )
    var performed: [NativeSettingsAction] = []

    func currentState() -> NativeSettingsState { state }
    func setCloudSync(_ enabled: Bool) {
        // Mirrors LocalServerController: a build that can't sync ignores it.
        if state.syncAvailable { state.syncEnabled = enabled }
    }
    func setLaunchAtLogin(_ enabled: Bool) { state.launchAtLogin = enabled }
    func perform(_ action: NativeSettingsAction) { performed.append(action) }
}

@MainActor
final class NativeSettingsBridgeTests: XCTestCase {
    func testStateReplyHasEveryFieldThePageReads() throws {
        let host = FakeSettingsHost()
        let result = NativeSettingsBridge.respond(to: ["action": "state"], host: host)
        XCTAssertNil(result.error)
        let reply = try XCTUnwrap(result.reply as? [String: Any])
        XCTAssertEqual(reply["version"] as? String, "1.2.3")
        XCTAssertEqual(reply["build"] as? String, "45")
        XCTAssertEqual(reply["localAddress"] as? String, "http://127.0.0.1:8562/")
        let sync = try XCTUnwrap(reply["sync"] as? [String: Any])
        XCTAssertEqual(sync["available"] as? Bool, false)
        XCTAssertTrue(sync["status"] is NSNull)
        let login = try XCTUnwrap(reply["launchAtLogin"] as? [String: Any])
        XCTAssertEqual(login["enabled"] as? Bool, false)
        XCTAssertEqual(login["message"] as? String, "Disabled")
        XCTAssertEqual(reply["canCheckForUpdates"] as? Bool, true)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(reply))
    }

    func testSyncSwitchGoesThroughWhenAvailable() throws {
        let host = FakeSettingsHost()
        host.state.syncAvailable = true
        let result = NativeSettingsBridge.respond(
            to: ["action": "setSync", "value": NSNumber(value: true)], host: host)
        let sync = try XCTUnwrap((result.reply as? [String: Any])?["sync"] as? [String: Any])
        XCTAssertEqual(sync["enabled"] as? Bool, true)
    }

    func testSyncSwitchDoesNothingInABuildThatCantSync() throws {
        let host = FakeSettingsHost()
        let result = NativeSettingsBridge.respond(
            to: ["action": "setSync", "value": NSNumber(value: true)], host: host)
        let sync = try XCTUnwrap((result.reply as? [String: Any])?["sync"] as? [String: Any])
        XCTAssertEqual(sync["available"] as? Bool, false)
        XCTAssertEqual(sync["enabled"] as? Bool, false)
    }

    func testLaunchAtLoginSwitch() throws {
        let host = FakeSettingsHost()
        _ = NativeSettingsBridge.respond(
            to: ["action": "setLaunchAtLogin", "value": NSNumber(value: true)], host: host)
        XCTAssertTrue(host.state.launchAtLogin)
    }

    func testSwitchNeedsARealBoolean() {
        let host = FakeSettingsHost()
        host.state.syncAvailable = true
        for value: Any in [NSNumber(value: 1), "true", NSNull()] {
            let result = NativeSettingsBridge.respond(
                to: ["action": "setSync", "value": value], host: host)
            XCTAssertNotNil(result.error)
        }
        XCTAssertFalse(host.state.syncEnabled)
    }

    func testActionsReachTheHost() {
        let host = FakeSettingsHost()
        for action in NativeSettingsAction.allCases {
            let result = NativeSettingsBridge.respond(to: ["action": action.rawValue], host: host)
            XCTAssertNil(result.error)
        }
        XCTAssertEqual(host.performed, NativeSettingsAction.allCases)
    }

    func testUnknownMessagesAreRefused() {
        let host = FakeSettingsHost()
        for body: Any in ["state", ["action": "deleteEverything"], ["value": true], 42] {
            let result = NativeSettingsBridge.respond(to: body, host: host)
            XCTAssertNil(result.reply)
            XCTAssertNotNil(result.error)
        }
        XCTAssertTrue(host.performed.isEmpty)
    }

    func testNoHostYetIsAnError() {
        let result = NativeSettingsBridge.respond(to: ["action": "state"], host: nil)
        XCTAssertNil(result.reply)
        XCTAssertNotNil(result.error)
    }

    func testReadingTheSwitchFromApiFeatures() {
        func read(_ json: String) -> Bool? {
            SettingsInOnePlaceSwitch.value(fromFeaturesResponse: Data(json.utf8))
        }
        XCTAssertEqual(read(#"{"features":[{"key":"settings_in_one_place","value":true}]}"#), true)
        XCTAssertEqual(read(#"{"features":[{"key":"settings_in_one_place","value":false}]}"#), false)
        XCTAssertEqual(read(#"{"features":[]}"#), false)
        XCTAssertNil(read("not json"))
    }
}
