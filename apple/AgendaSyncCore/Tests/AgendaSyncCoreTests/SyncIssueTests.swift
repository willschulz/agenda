import CloudKit
import XCTest
@testable import AgendaSyncCore

final class SyncIssueTests: XCTestCase {
    func testNetworkErrorsAreOffline() {
        XCTAssertEqual(AgendaSyncIssue.classify(CKError(.networkUnavailable)), .offline)
        XCTAssertEqual(AgendaSyncIssue.classify(CKError(.networkFailure)), .offline)
        XCTAssertEqual(AgendaSyncIssue.classify(URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(AgendaSyncIssue.classify(URLError(.networkConnectionLost)), .offline)
        XCTAssertEqual(
            AgendaSyncIssue.classify(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
            ),
            .offline
        )
        // Bridged from NSError, as CloudKit callbacks often deliver them.
        XCTAssertEqual(
            AgendaSyncIssue.classify(
                NSError(
                    domain: CKError.errorDomain,
                    code: CKError.Code.networkUnavailable.rawValue
                )
            ),
            .offline
        )
        XCTAssertTrue(AgendaSyncIssue.offline.isQuiet)
    }

    func testBusyServiceIsQuietButDistinct() {
        for code in [CKError.Code.serviceUnavailable, .zoneBusy, .requestRateLimited] {
            XCTAssertEqual(AgendaSyncIssue.classify(CKError(code)), .serviceUnavailable)
        }
        XCTAssertTrue(AgendaSyncIssue.serviceUnavailable.isQuiet)
    }

    func testNotSignedInIsNotOffline() {
        let issue = AgendaSyncIssue.classify(CKError(.notAuthenticated))
        XCTAssertEqual(issue, .notSignedIn)
        XCTAssertFalse(issue.isQuiet)
        XCTAssertEqual(AgendaSyncIssue.forAccountStatus(.noAccount), .notSignedIn)
        XCTAssertEqual(
            AgendaSyncIssue.forAccountStatus(.temporarilyUnavailable),
            .accountNeedsAttention
        )
        XCTAssertEqual(AgendaSyncIssue.forAccountStatus(.restricted), .accountNeedsAttention)
        XCTAssertEqual(AgendaSyncIssue.forAccountStatus(.couldNotDetermine), .offline)
        XCTAssertNil(AgendaSyncIssue.forAccountStatus(.available))
    }

    func testStorageFullAndRealFailuresStayVisible() {
        XCTAssertEqual(AgendaSyncIssue.classify(CKError(.quotaExceeded)), .storageFull)
        XCTAssertEqual(AgendaSyncIssue.classify(CKError(.invalidArguments)), .failed)
        XCTAssertEqual(AgendaSyncIssue.classify(CKError(.permissionFailure)), .failed)
        XCTAssertEqual(AgendaSyncIssue.classify(URLError(.badServerResponse)), .failed)
        XCTAssertEqual(AgendaSyncIssue.classify(CocoaError(.fileReadCorruptFile)), .failed)
        XCTAssertFalse(AgendaSyncIssue.storageFull.isQuiet)
        XCTAssertFalse(AgendaSyncIssue.failed.isQuiet)
    }

    func testCancellationIsIgnored() {
        XCTAssertEqual(AgendaSyncIssue.classify(CKError(.operationCancelled)), .cancelled)
        XCTAssertEqual(AgendaSyncIssue.classify(CancellationError()), .cancelled)
    }

    func testPartialFailureTakesTheMostSeriousPart() {
        let id1 = CKRecord.ID(recordName: "a")
        let id2 = CKRecord.ID(recordName: "b")
        let offlineOnly = CKError(
            .partialFailure,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    id1: CKError(.networkFailure),
                    id2: CKError(.networkUnavailable),
                ],
            ]
        )
        XCTAssertEqual(AgendaSyncIssue.classify(offlineOnly), .offline)
        let mixed = CKError(
            .partialFailure,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    id1: CKError(.networkFailure),
                    id2: CKError(.quotaExceeded),
                ],
            ]
        )
        XCTAssertEqual(AgendaSyncIssue.classify(mixed), .storageFull)
        XCTAssertEqual(AgendaSyncIssue.classify(CKError(.partialFailure)), .failed)
    }

    func testTrackerShowsOfflineQuietlyAndClearsOnRecovery() {
        var tracker = AgendaSyncIssueTracker()
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertNil(tracker.notice(at: start))

        tracker.report(.offline, at: start)
        XCTAssertEqual(tracker.notice(at: start), .offline)
        XCTAssertFalse(AgendaSyncNotice.offline.isProblem)
        // No system error text on screen for an expected condition.
        XCTAssertFalse(AgendaSyncNotice.offline.message.contains("CloudKit"))

        // Offline stays quiet however long it lasts.
        XCTAssertEqual(tracker.notice(at: start.addingTimeInterval(86_400)), .offline)

        tracker.clear()
        XCTAssertNil(tracker.issue)
        XCTAssertNil(tracker.notice(at: start))
    }

    func testTrackerIgnoresCancellationsAndRealFailures() {
        var tracker = AgendaSyncIssueTracker()
        let now = Date()
        tracker.report(.cancelled, at: now)
        tracker.report(.failed, at: now)
        XCTAssertNil(tracker.issue)

        tracker.report(.offline, at: now)
        tracker.report(.failed, at: now)
        XCTAssertEqual(tracker.issue, .offline)
    }

    func testServiceOutageShowsOnlyOnceItLasts() {
        var tracker = AgendaSyncIssueTracker()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let threshold = AgendaSyncIssueTracker.serviceOutageNoticeAfter

        tracker.report(.serviceUnavailable, at: start)
        XCTAssertNil(tracker.notice(at: start.addingTimeInterval(threshold - 1)))

        // Repeated reports don't restart the clock.
        tracker.report(.serviceUnavailable, at: start.addingTimeInterval(threshold - 30))
        XCTAssertEqual(tracker.notice(at: start.addingTimeInterval(threshold)), .serviceDown)
        XCTAssertTrue(AgendaSyncNotice.serviceDown.isProblem)

        // A different condition restarts it.
        tracker.report(.offline, at: start.addingTimeInterval(threshold + 1))
        tracker.report(.serviceUnavailable, at: start.addingTimeInterval(threshold + 2))
        XCTAssertNil(tracker.notice(at: start.addingTimeInterval(threshold + 3)))
    }

    func testAccountProblemsAreActionableNotices() {
        var tracker = AgendaSyncIssueTracker()
        let now = Date()
        tracker.report(.notSignedIn, at: now)
        XCTAssertEqual(tracker.notice(at: now), .notSignedIn)
        XCTAssertTrue(AgendaSyncNotice.notSignedIn.isProblem)
        XCTAssertTrue(AgendaSyncNotice.notSignedIn.message.contains("Sign in"))

        tracker.report(.storageFull, at: now)
        XCTAssertEqual(tracker.notice(at: now), .storageFull)
        XCTAssertTrue(AgendaSyncNotice.storageFull.isProblem)

        tracker.report(.accountNeedsAttention, at: now)
        XCTAssertEqual(tracker.notice(at: now), .accountNeedsAttention)
    }
}
