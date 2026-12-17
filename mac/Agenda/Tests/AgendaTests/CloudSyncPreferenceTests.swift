import XCTest
@testable import Agenda

final class CloudSyncPreferenceTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var directory: URL!

    override func setUpWithError() throws {
        suiteName = "CloudSyncPreferenceTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    func testNewInstallDefaultsOffAndSavesIt() {
        XCTAssertFalse(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
        XCTAssertEqual(defaults.object(forKey: CloudSyncPreference.key) as? Bool, false)
    }

    func testEmptyCloudFolderStillCountsAsNew() {
        // The folder itself is created by code that runs before any sync.
        XCTAssertFalse(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
    }

    func testMacThatSyncedBeforeDefaultsOn() throws {
        try Data("{}".utf8).write(to: directory.appendingPathComponent("engine-state.json"))
        XCTAssertTrue(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
        XCTAssertEqual(defaults.object(forKey: CloudSyncPreference.key) as? Bool, true)
    }

    func testMeetingsOnlySyncAlsoCounts() throws {
        try Data().write(to: directory.appendingPathComponent("meetings-change-token.data"))
        XCTAssertTrue(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
    }

    func testDefaultIsWrittenOnceAndThenStable() throws {
        XCTAssertFalse(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
        // Sync state appearing later doesn't flip a saved choice.
        try Data("{}".utf8).write(to: directory.appendingPathComponent("engine-state.json"))
        XCTAssertFalse(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
    }

    func testUserChoiceWinsOverSyncState() throws {
        try Data("{}".utf8).write(to: directory.appendingPathComponent("engine-state.json"))
        XCTAssertTrue(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
        CloudSyncPreference.save(false, defaults: defaults)
        XCTAssertFalse(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
        CloudSyncPreference.save(true, defaults: defaults)
        XCTAssertTrue(CloudSyncPreference.resolve(defaults: defaults, cloudDirectory: directory))
    }
}
