import AgendaMeetingCore
import XCTest
@testable import Agenda

/// Meetings never sent to the Mac are deleted on the iPhone at
/// max(30, days after review) days, only while the Mac has shredding on,
/// with a warning first and never while busy or waiting to be sent.
final class MeetingUnsentShredTests: XCTestCase {
    private let day: TimeInterval = 86_400
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var saved: Any?

    override func setUp() {
        saved = UserDefaults.standard.object(forKey: MeetingUnsentShred.defaultsKey)
        UserDefaults.standard.removeObject(forKey: MeetingUnsentShred.defaultsKey)
    }

    override func tearDown() {
        UserDefaults.standard.set(saved, forKey: MeetingUnsentShred.defaultsKey)
    }

    private func meeting(daysAgo: Double, phase: StoredMeeting.Phase = .ready, project: String? = nil,
                         sent: Int = 0, at: Date? = nil) -> StoredMeeting {
        var upload = StoredMeeting.Upload()
        upload.revisionSent = sent
        return StoredMeeting(
            id: "unsent-shred-\(UUID().uuidString)", title: "T",
            startedAt: (at ?? now).addingTimeInterval(-daysAgo * day), durationSeconds: 60,
            projectStableID: project, projectName: nil, attendees: [], expectedSpeakers: nil,
            bookmarks: [MeetingBookmark(time: 12, label: "Slide")], notes: "typed",
            phase: phase, failure: nil, workingAudioFile: "recording.wav", archiveAudioFile: "audio.m4a",
            artifacts: nil, transcript: nil, revision: 1, upload: upload
        )
    }

    /// Heard long ago, so the notice period is over.
    private func policy(enabled: Bool = true, days: Int) -> MeetingUnsentShred.Policy {
        .init(enabled: enabled, daysAfterReview: days, noticeFrom: now.addingTimeInterval(-365 * day))
    }

    func testAgeIsTheLaterOfThirtyDaysAndTheMacsSetting() {
        XCTAssertFalse(MeetingUnsentShred.isDue(meeting(daysAgo: 59), policy: policy(days: 60), now: now))
        XCTAssertTrue(MeetingUnsentShred.isDue(meeting(daysAgo: 61), policy: policy(days: 60), now: now))
        // A short setting still keeps 30 days.
        XCTAssertFalse(MeetingUnsentShred.isDue(meeting(daysAgo: 29), policy: policy(days: 7), now: now))
        XCTAssertTrue(MeetingUnsentShred.isDue(meeting(daysAgo: 31), policy: policy(days: 0), now: now))
    }

    func testNothingWithoutTheMacsSettingOn() {
        let old = meeting(daysAgo: 400)
        XCTAssertFalse(MeetingUnsentShred.isDue(old, policy: nil, now: now))  // never heard
        XCTAssertFalse(MeetingUnsentShred.isDue(old, policy: policy(enabled: false, days: 7), now: now))
        XCTAssertNil(MeetingUnsentShred.warning(old, policy: nil, now: now))
    }

    func testBusySentOrWaitingMeetingsAreNeverDeleted() {
        let p = policy(days: 7)
        for phase in [StoredMeeting.Phase.recording, .recorded, .transcribing, .separatingSpeakers] {
            XCTAssertFalse(MeetingUnsentShred.isDue(meeting(daysAgo: 90, phase: phase), policy: p, now: now), "\(phase)")
        }
        // A project chosen and not yet sent: waiting to be sent.
        XCTAssertFalse(MeetingUnsentShred.isDue(meeting(daysAgo: 90, project: "p1"), policy: p, now: now))
        // Sent once: the Mac has it and shreds it itself.
        XCTAssertFalse(MeetingUnsentShred.isDue(meeting(daysAgo: 90, sent: 1), policy: p, now: now))
        // Being sent or processed right now.
        let busy = meeting(daysAgo: 90)
        XCTAssertFalse(MeetingUnsentShred.isDue(busy, policy: p, now: now, busyID: busy.id))
        // Failed processing never reaches the Mac either.
        XCTAssertTrue(MeetingUnsentShred.isDue(meeting(daysAgo: 90, phase: .failed), policy: p, now: now))
        XCTAssertTrue(MeetingUnsentShred.isDue(meeting(daysAgo: 90), policy: p, now: now))
    }

    func testTurningOnOrShorteningGivesNoticeFirst() {
        let setting = MeetingCloudRecord.ShredSetting(enabled: true, daysAfterReview: 60)
        let first = MeetingUnsentShred.updated(nil, heard: setting, now: now)
        XCTAssertEqual(first.noticeFrom, now)
        let old = meeting(daysAgo: 400)
        XCTAssertFalse(MeetingUnsentShred.isDue(old, policy: first, now: now.addingTimeInterval(2 * day)))
        XCTAssertEqual(MeetingUnsentShred.warning(old, policy: first, now: now), "Deleted in 3 days unless sent to the Mac")
        XCTAssertTrue(MeetingUnsentShred.isDue(old, policy: first, now: now.addingTimeInterval(3 * day)))
        // Hearing the same again keeps the notice where it was.
        let later = now.addingTimeInterval(10 * day)
        XCTAssertEqual(MeetingUnsentShred.updated(first, heard: setting, now: later).noticeFrom, now)
        // Longer: no new notice. Shorter: a new one.
        XCTAssertEqual(MeetingUnsentShred.updated(first, heard: .init(enabled: true, daysAfterReview: 90), now: later).noticeFrom, now)
        XCTAssertEqual(MeetingUnsentShred.updated(first, heard: .init(enabled: true, daysAfterReview: 30), now: later).noticeFrom, later)
        // Off, then on again: a new one.
        let off = MeetingUnsentShred.updated(first, heard: .init(enabled: false, daysAfterReview: 60), now: later)
        XCTAssertFalse(off.enabled)
        let again = later.addingTimeInterval(day)
        XCTAssertEqual(MeetingUnsentShred.updated(off, heard: setting, now: again).noticeFrom, again)
    }

    func testWarningShowsInTheLastWeek() {
        let p = policy(days: 60)
        XCTAssertNil(MeetingUnsentShred.warning(meeting(daysAgo: 50), policy: p, now: now))
        XCTAssertEqual(MeetingUnsentShred.warning(meeting(daysAgo: 55), policy: p, now: now),
                       "Deleted in 5 days unless sent to the Mac")
        XCTAssertEqual(MeetingUnsentShred.warning(meeting(daysAgo: 59.5), policy: p, now: now),
                       "Deleted within a day unless sent to the Mac")
        XCTAssertNil(MeetingUnsentShred.warning(meeting(daysAgo: 55, project: "p1"), policy: p, now: now))
    }

    func testThePolicyIsRemembered() {
        XCTAssertNil(MeetingUnsentShred.load())
        MeetingUnsentShred.heard(.init(enabled: true, daysAfterReview: 60), now: now)
        XCTAssertEqual(MeetingUnsentShred.load(), .init(enabled: true, daysAfterReview: 60, noticeFrom: now))
    }

    /// End to end through the library: the raw files go and a stub stays,
    /// as when the Mac reports a meeting shredded.
    @MainActor
    func testTheLibraryDeletesRawFilesAndKeepsAStub() throws {
        let real = Date()
        var due = meeting(daysAgo: 90, at: real)
        let young = meeting(daysAgo: 5, at: real)
        let folder = MeetingFiles.folder(due.id)
        defer { MeetingFiles.delete(due.id); MeetingFiles.delete(young.id) }
        for name in ["recording.wav", "audio.m4a", "payload.json"] {
            try Data("raw".utf8).write(to: folder.appendingPathComponent(name))
        }
        try Data("raw".utf8).write(to: MeetingFiles.folder(young.id).appendingPathComponent("audio.m4a"))
        try MeetingFiles.save(due)
        try MeetingFiles.save(young)

        let library = MeetingLibrary()
        // Before hearing anything: nothing happens.
        library.shredUnsent(now: real)
        XCTAssertNil(library.meeting(due.id)?.shreddedAt)
        library.heardShredSetting(.init(enabled: true, daysAfterReview: 60), now: real.addingTimeInterval(-30 * day))
        library.shredUnsent(now: real)

        due = try XCTUnwrap(library.meeting(due.id))
        XCTAssertNotNil(due.shreddedAt)
        XCTAssertTrue(due.shreddedUnsent)
        XCTAssertEqual(due.notes, "")
        XCTAssertTrue(due.bookmarks.isEmpty)
        XCTAssertNil(due.archiveAudioFile)
        XCTAssertNil(due.workingAudioFile)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(left, ["meeting.json"])
        let onDisk = try MeetingFiles.decoder().decode(
            StoredMeeting.self, from: Data(contentsOf: folder.appendingPathComponent("meeting.json")))
        XCTAssertNotNil(onDisk.shreddedAt)
        XCTAssertEqual(onDisk.notes, "")
        XCTAssertTrue(MeetingFiles.excludedFromBackup(onDisk))

        XCTAssertNil(library.meeting(young.id)?.shreddedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: MeetingFiles.folder(young.id).appendingPathComponent("audio.m4a").path))
    }
}
