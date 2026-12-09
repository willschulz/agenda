import AgendaMeetingCore
import AgendaMeetingPipeline
import XCTest
@testable import Agenda

/// "Just me" recordings: dictation or notes with nobody else in the room.
final class MeetingJustMeTests: XCTestCase {
    private let words = [
        MeetingWord(text: " Buy", start: 0.2, end: 0.5),
        MeetingWord(text: " milk.", start: 0.5, end: 1.0),
        MeetingWord(text: " Email", start: 6.0, end: 6.4),
        MeetingWord(text: " the", start: 6.4, end: 6.5),
        MeetingWord(text: " team.", start: 6.5, end: 7.0),
    ]

    private func request(expectedSpeakers: Int?) -> MeetingProcessingRequest {
        MeetingProcessingRequest(
            meetingID: "m1",
            audioURL: URL(fileURLWithPath: "/nonexistent/recording.wav"),
            title: "Note",
            startedAt: Date(timeIntervalSince1970: 0),
            durationSeconds: 8,
            expectedSpeakers: expectedSpeakers,
            ownerLabel: "Sam",
            ownerProfile: nil
        )
    }

    func testJustMeSkipsSpeakerSeparation() async {
        let artifacts = MeetingProcessingArtifacts(
            words: words, transcriptionEngine: "test", locale: "en_US",
            diarization: MeetingDiarization(
                segments: [MeetingSpeakerSegment(speakerKey: "S1", start: 0, end: 7)],
                clusterEmbeddings: [:], engine: "old"
            ),
            diarizationError: "old error"
        )
        // The audio file doesn't exist: running the models would fail and
        // record an error. Just me must not touch them.
        let result = await MeetingProcessor().separateSpeakers(request(expectedSpeakers: 1), artifacts: artifacts)
        XCTAssertNil(result.diarization)
        XCTAssertNil(result.diarizationError)
        XCTAssertEqual(result.words, words)
    }

    func testJustMeTranscriptIsAllTheOwnersWithoutAVoiceProfile() {
        let artifacts = MeetingProcessingArtifacts(words: words, transcriptionEngine: "test", locale: "en_US")
        let transcript = MeetingProcessor.assemble(request(expectedSpeakers: 1), artifacts: artifacts)
        XCTAssertEqual(transcript.speakers.map(\.label), ["Sam"])
        XCTAssertTrue(transcript.speakers[0].isOwner)
        XCTAssertEqual(Set(transcript.turns.map(\.speakerKey)), [MeetingSpeakerLabeler.ownerOnlyKey])
        XCTAssertEqual(transcript.turns.map(\.text), ["Buy milk.", "Email the team."])
        XCTAssertEqual(transcript.warnings, [])
        XCTAssertEqual(transcript.engine.diarization, "none (just me)")
        XCTAssertGreaterThan(transcript.speakers[0].speakingSeconds, 0)
    }

    func testGroupWithoutDiarizationStillSaysUnknown() {
        // Unchanged behaviour for the other modes.
        let artifacts = MeetingProcessingArtifacts(words: words, transcriptionEngine: "test", locale: "en_US")
        let transcript = MeetingProcessor.assemble(request(expectedSpeakers: nil), artifacts: artifacts)
        XCTAssertEqual(transcript.speakers.map(\.label), ["Unknown speaker"])
        XCTAssertFalse(transcript.speakers[0].isOwner)
    }

    func testModeDefaultsToOneOnOneAndFollowsParticipants() {
        var draft = MeetingDraft()
        XCTAssertEqual(draft.mode, .oneOnOne)
        XCTAssertEqual(draft.expectedSpeakers, 2)

        draft.add("Alex")
        draft.select(.justMe)
        XCTAssertEqual(draft.expectedSpeakers, 1)
        XCTAssertEqual(draft.attendees, [], "Just me has no other participants")

        draft.add("Alex")
        XCTAssertEqual(draft.mode, .oneOnOne)
        draft.select(.justMe)
        draft.add("Alex")
        draft.add("Robin")
        XCTAssertEqual(draft.mode, .group)
        XCTAssertNil(draft.expectedSpeakers)
    }

    func testJustMeTitleReadsAsANote() {
        let date = Date(timeIntervalSince1970: 1_765_000_000)
        let note = MeetingDraft.resolvedTitle("", attendees: [], startedAt: date, expectedSpeakers: 1)
        let meeting = MeetingDraft.resolvedTitle("", attendees: [], startedAt: date, expectedSpeakers: 2)
        XCTAssertTrue(note.hasPrefix("Note "), note)
        XCTAssertTrue(meeting.hasPrefix("Meeting "), meeting)
        XCTAssertEqual(note.dropFirst(5), meeting.dropFirst(8))
        XCTAssertTrue(MeetingDraft.isGenerated(note, attendees: [], startedAt: date, expectedSpeakers: 1))
        XCTAssertFalse(MeetingDraft.isGenerated(note, attendees: [], startedAt: date, expectedSpeakers: 2))
        XCTAssertEqual(
            MeetingDraft.resolvedTitle("Shopping", attendees: [], startedAt: date, expectedSpeakers: 1),
            "Shopping"
        )
        XCTAssertEqual(MeetingMode(expectedSpeakers: 1), .justMe)
        XCTAssertEqual(MeetingMode(expectedSpeakers: nil), .group)
        XCTAssertEqual(MeetingMode(expectedSpeakers: 4), .group)
    }
}
