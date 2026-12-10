import XCTest
@testable import Agenda

/// The iPhone half of the crypto-shredding trial follows the Mac's switch:
/// off by default, nothing sealed or written while off.
final class MeetingShadowPhoneTests: XCTestCase {
    private var saved: Any?

    override func setUp() {
        saved = UserDefaults.standard.object(forKey: MeetingShadowPhone.trialDefaultsKey)
        UserDefaults.standard.removeObject(forKey: MeetingShadowPhone.trialDefaultsKey)
    }

    override func tearDown() {
        UserDefaults.standard.set(saved, forKey: MeetingShadowPhone.trialDefaultsKey)
    }

    func testOffByDefaultAndNothingIsSealedWhileOff() throws {
        XCTAssertFalse(MeetingShadowPhone.trialOn)
        XCTAssertFalse(MeetingShadowPhone.isActive)
        let payload = FileManager.default.temporaryDirectory.appendingPathComponent("payload-\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: payload)
        defer { try? FileManager.default.removeItem(at: payload) }
        XCTAssertNil(MeetingShadowPhone.sealPayload(meetingID: "off-test", payloadURL: payload))
    }

    func testTheSwitchIsRemembered() {
        MeetingShadowPhone.setTrialOn(true)
        XCTAssertTrue(MeetingShadowPhone.trialOn)
        MeetingShadowPhone.setTrialOn(false)
        XCTAssertFalse(MeetingShadowPhone.isActive)
    }
}
