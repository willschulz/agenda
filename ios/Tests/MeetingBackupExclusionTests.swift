import XCTest
@testable import Agenda

/// Only meetings the Mac has filed (or shredded) leave this iPhone's
/// backups; one that never reached the Mac lives only here and stays in.
final class MeetingBackupExclusionTests: XCTestCase {
    private func meeting(revision: Int = 2, filed: Int = 0) -> StoredMeeting {
        var upload = StoredMeeting.Upload()
        upload.revisionSent = filed
        upload.filedRevision = filed
        return StoredMeeting(
            id: "backup-test-\(UUID().uuidString)", title: "T", startedAt: Date(), durationSeconds: 60,
            projectStableID: nil, projectName: nil, attendees: [], expectedSpeakers: nil, bookmarks: [],
            notes: "", phase: .ready, failure: nil, workingAudioFile: nil, archiveAudioFile: nil,
            artifacts: nil, transcript: nil, revision: revision, upload: upload
        )
    }

    private func excluded(_ id: String) throws -> Bool {
        let url = MeetingFiles.root.appendingPathComponent(id, isDirectory: true)
        return try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup ?? false
    }

    func testOnlyFiledOrShreddedMeetingsAreExcluded() throws {
        XCTAssertFalse(MeetingFiles.excludedFromBackup(meeting(filed: 0)))  // never sent
        XCTAssertFalse(MeetingFiles.excludedFromBackup(meeting(revision: 3, filed: 2)))  // edited since filing
        XCTAssertTrue(MeetingFiles.excludedFromBackup(meeting(revision: 2, filed: 2)))
        var shredded = meeting(filed: 0)
        shredded.shreddedAt = Date()
        XCTAssertTrue(MeetingFiles.excludedFromBackup(shredded))
    }

    func testSavingSetsTheFolderFlagAndTheRootStaysBackedUp() throws {
        var m = meeting(filed: 0)
        defer { MeetingFiles.delete(m.id) }
        try MeetingFiles.save(m)
        XCTAssertFalse(try excluded(m.id))
        m.upload.filedRevision = m.revision
        try MeetingFiles.save(m)
        XCTAssertTrue(try excluded(m.id))
        let root = try MeetingFiles.root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertNotEqual(root.isExcludedFromBackup, true)
    }
}
