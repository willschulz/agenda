import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

@MainActor
final class SyncNoticeTests: XCTestCase {
    func testOfflineSaveFailureIsQuietNotAnError() async {
        let store = MobileAgendaStore(inMemory: true)

        await store.reportSyncIssue(.offline, detail: "The Internet connection appears to be offline.")

        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.syncNotice, .offline)
        XCTAssertFalse(store.syncNotice?.isProblem ?? true)
    }

    func testRecoveryClearsTheOfflineState() async {
        let store = MobileAgendaStore(inMemory: true)
        await store.reportSyncIssue(.offline, detail: "offline")

        store.clearSyncIssue()

        XCTAssertNil(store.syncNotice)
    }

    func testNotSignedInStaysVisible() async {
        let store = MobileAgendaStore(inMemory: true)

        await store.reportSyncIssue(.notSignedIn, detail: "not authenticated")

        XCTAssertEqual(store.syncNotice, .notSignedIn)
        XCTAssertTrue(store.syncNotice?.isProblem ?? false)
    }

    func testRealSaveFailureStillReachesLastError() async {
        let store = MobileAgendaStore(inMemory: true)

        await store.reportSyncError("CloudKit save failed: bad record")
        store.noteSyncIssue(.failed, detail: "bad record")

        XCTAssertEqual(store.lastError, "CloudKit save failed: bad record")
        XCTAssertNil(store.syncNotice)
    }

    func testLongServiceOutageBecomesANotice() {
        let store = MobileAgendaStore(inMemory: true)

        store.noteSyncIssue(.serviceUnavailable, detail: "busy", now: Date())
        XCTAssertNil(store.syncNotice)

        store.noteSyncIssue(
            .offline, detail: "offline", now: Date()
        )
        store.noteSyncIssue(
            .serviceUnavailable,
            detail: "busy",
            now: Date().addingTimeInterval(
                -AgendaSyncIssueTracker.serviceOutageNoticeAfter - 1
            )
        )
        XCTAssertEqual(store.syncNotice, .serviceDown)
    }

    func testOfflineExplanationCountsWhatIsWaiting() {
        XCTAssertTrue(AgendaOfflineExplanation.detail(pending: 0).hasPrefix("Changes you make stay"))
        XCTAssertTrue(AgendaOfflineExplanation.detail(pending: 1).hasPrefix("1 change is saved"))
        XCTAssertTrue(AgendaOfflineExplanation.detail(pending: 3).hasPrefix("3 changes are saved"))
    }

    func testStatusTextNamesTheCondition() {
        XCTAssertTrue(MobileSyncController.statusText(for: .offline).hasPrefix("Offline"))
        XCTAssertTrue(MobileSyncController.statusText(for: .notSignedIn).hasPrefix("Not signed in"))
        XCTAssertFalse(MobileSyncController.statusText(for: .failed).hasPrefix("Offline"))
    }

    func testMissingZoneOrManifestMeansMacHasNotPublished() {
        XCTAssertTrue(MobileSyncController.isNotPublishedYet(CKError(.zoneNotFound)))
        XCTAssertTrue(MobileSyncController.isNotPublishedYet(CKError(.unknownItem)))
        XCTAssertFalse(MobileSyncController.isNotPublishedYet(CKError(.networkUnavailable)))
    }
}
