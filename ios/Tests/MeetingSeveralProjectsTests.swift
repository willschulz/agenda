import AgendaMeetingCore
import XCTest
@testable import Agenda

/// A meeting can be about several projects; the first stays in the field
/// older Macs read.
final class MeetingSeveralProjectsTests: XCTestCase {
    func testFirstProjectStaysInTheSingleField() {
        var draft = MeetingDraft()
        draft.projectIDs = ["a", "b", "c"]
        XCTAssertEqual(draft.projectID, "a")
        XCTAssertEqual(draft.moreProjectIDs, ["b", "c"])
        draft.projectIDs = []
        XCTAssertNil(draft.projectID)
        XCTAssertEqual(draft.moreProjectIDs, [])
    }

    func testStoredMeetingAndTranscriptCarryEveryProject() throws {
        var meeting = StoredMeeting(
            id: "several", title: "T", startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 60,
            projectStableID: nil, projectName: nil, attendees: [], expectedSpeakers: nil,
            bookmarks: [], notes: "", phase: .ready, failure: nil,
            workingAudioFile: nil, archiveAudioFile: nil,
            artifacts: nil, transcript: nil, revision: 1, upload: .init()
        )
        meeting.projectStableIDs = ["a", "b"]
        XCTAssertEqual(meeting.projectStableID, "a")
        XCTAssertEqual(meeting.moreProjectStableIDs, ["b"])
        meeting.projectStableIDs = ["a"]
        XCTAssertNil(meeting.moreProjectStableIDs)

        // A meeting stored before several projects could be chosen.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(meeting)) as! [String: Any]
        json.removeValue(forKey: "moreProjectStableIDs")
        let old = try JSONDecoder().decode(StoredMeeting.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.projectStableIDs, ["a"])

        // The transcript the Mac files names the further projects.
        var transcript = MeetingTranscript(
            meetingID: "several", title: "T", startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 60,
            projectStableID: "a", engine: MeetingEngineInfo(transcription: "test", locale: "en-US")
        )
        transcript.moreProjectStableIDs = ["b"]
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(transcript)) as! [String: Any]
        XCTAssertEqual(encoded["moreProjectStableIDs"] as? [String], ["b"])
    }
}
