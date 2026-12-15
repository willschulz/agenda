import AgendaMeetingCore
import XCTest
@testable import Agenda

/// Which meetings the iPhone keeps checking on until the Mac files them.
final class MeetingAwaitingMacTests: XCTestCase {
    private func meeting(revision: Int = 1, sent: Int = 0, filed: Int = 0,
                         macError: String? = nil, sendError: String? = nil) -> StoredMeeting {
        var upload = StoredMeeting.Upload()
        upload.revisionSent = sent
        upload.filedRevision = filed
        upload.macError = macError
        upload.sendError = sendError
        return StoredMeeting(
            id: "awaiting-\(UUID().uuidString)", title: "T", startedAt: Date(), durationSeconds: 60,
            projectStableID: "p", projectName: nil, attendees: [], expectedSpeakers: nil,
            bookmarks: [], notes: "", phase: .ready, failure: nil,
            workingAudioFile: nil, archiveAudioFile: nil,
            artifacts: nil, transcript: nil, revision: revision, upload: upload
        )
    }

    func testSentAndNotYetFiledIsAwaited() {
        XCTAssertTrue(meeting(sent: 1).isAwaitingMac)
        // An update sent after the first filing waits again.
        XCTAssertTrue(meeting(revision: 2, sent: 2, filed: 1).isAwaitingMac)
    }

    func testNothingToWaitFor() {
        XCTAssertFalse(meeting().isAwaitingMac)                       // never sent
        XCTAssertFalse(meeting(sent: 1, filed: 1).isAwaitingMac)      // filed
        XCTAssertFalse(meeting(revision: 2, sent: 1, filed: 1).isAwaitingMac)  // edited, not re-sent yet
        XCTAssertFalse(meeting(sent: 1, macError: "disk full").isAwaitingMac)  // the Mac reported a problem
        XCTAssertFalse(meeting(sent: 1, sendError: "offline").isAwaitingMac)
    }
}
