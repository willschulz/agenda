import AgendaMeetingCore
import AgendaMeetingPipeline
import XCTest
@testable import Agenda

/// Sensitive meetings on the iPhone: the mark lives on the meeting, follows
/// it into its transcript (the payload the Mac files), and is one notion
/// with a shared meeting's Sensitive.
@MainActor
final class SensitiveMeetingsTests: XCTestCase {
    private var created: [String] = []

    override func tearDown() async throws {
        for id in created { MeetingFiles.delete(id) }
    }

    private func readyMeeting(_ library: MeetingLibrary, sensitive: Bool = false) -> StoredMeeting {
        let (meeting, _) = library.beginRecording(title: "Hiring", projectStableID: "p-1", projectName: "P",
                                                  attendees: [], expectedSpeakers: 2, sensitive: sensitive)
        created.append(meeting.id)
        library.updateDraft(meeting.id) {
            $0.transcript = SharedMeetingsTests.transcript(owner: 0, name: "Avery", sessionID: "s-\(meeting.id)")
            $0.phase = .ready
        }
        return library.meeting(meeting.id)!
    }

    private func payloadJSON(_ meeting: StoredMeeting) throws -> [String: Any] {
        let payload = MeetingCloudRecord.Payload(transcript: try XCTUnwrap(meeting.transcript), markdown: "# x")
        let data = try MeetingCloudRecord.encoder().encode(payload)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try XCTUnwrap(object?["transcript"] as? [String: Any])
    }

    /// A meeting never marked sends exactly what it sent before the mark
    /// existed.
    func testAnUnmarkedMeetingIsUnchanged() throws {
        let library = MeetingLibrary()
        let meeting = readyMeeting(library)
        library.edit(meeting.id) { $0.title = "Hiring, renamed" }
        let stored = try XCTUnwrap(library.meeting(meeting.id))
        XCTAssertNil(stored.sensitive)
        XCTAssertFalse(stored.isSensitive)
        // The payload has no key at all: exactly what an iPhone without the
        // feature sends.
        XCTAssertNil(try payloadJSON(stored)["sensitive"])
        XCTAssertFalse(MeetingDraft().sensitive)
        // Stored meetings written before the field decode as unmarked.
        let old = try MeetingFiles.encoder().encode(stored)
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        dict.removeValue(forKey: "sensitive")
        let decoded = try MeetingFiles.decoder().decode(StoredMeeting.self,
                                                        from: JSONSerialization.data(withJSONObject: dict))
        XCTAssertNil(decoded.sensitive)
    }

    /// The retired Labs switches: whatever an iPhone stored for them is
    /// removed at launch, other settings are left alone, and doing it twice
    /// is harmless.
    func testRetiredLabSwitchesAreForgotten() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RetiredLabsTests"))
        defaults.removePersistentDomain(forName: "RetiredLabsTests")
        defer { defaults.removePersistentDomain(forName: "RetiredLabsTests") }
        defaults.set(true, forKey: "agenda.labs.sharedMeetings")
        defaults.set("odd", forKey: "agenda.labs.sensitiveMeetings")
        defaults.set(true, forKey: "agenda.labs.calendar")
        RetiredLabs.forget(defaults)
        RetiredLabs.forget(defaults)
        XCTAssertNil(defaults.object(forKey: "agenda.labs.sharedMeetings"))
        XCTAssertNil(defaults.object(forKey: "agenda.labs.sensitiveMeetings"))
        XCTAssertTrue(defaults.bool(forKey: "agenda.labs.calendar"), "Calendar is still a Labs switch")
    }

    func testMarkedBeforeRecordingTravelsInThePayload() throws {
        let library = MeetingLibrary()
        let meeting = readyMeeting(library, sensitive: true)
        XCTAssertEqual(meeting.sensitive, true)
        // Any edit copies the meeting's fields into its transcript.
        library.edit(meeting.id) { $0.notes = "x" }
        let stored = try XCTUnwrap(library.meeting(meeting.id))
        XCTAssertTrue(stored.isSensitive)
        XCTAssertEqual(try payloadJSON(stored)["sensitive"] as? Bool, true)
    }

    func testMarkedAfterSendingIsResentAndUnmarkingSaysSo() throws {
        let library = MeetingLibrary()
        let meeting = readyMeeting(library)
        library.updateDraft(meeting.id) { $0.upload.revisionSent = $0.revision }
        XCTAssertFalse(library.meeting(meeting.id)!.needsSending)

        library.edit(meeting.id) { $0.setSensitive(true) }
        var stored = try XCTUnwrap(library.meeting(meeting.id))
        XCTAssertTrue(stored.needsSending, "marking after sending sends an update")
        XCTAssertEqual(try payloadJSON(stored)["sensitive"] as? Bool, true)

        library.edit(meeting.id) { $0.setSensitive(false) }
        stored = try XCTUnwrap(library.meeting(meeting.id))
        XCTAssertFalse(stored.isSensitive)
        XCTAssertEqual(try payloadJSON(stored)["sensitive"] as? Bool, false, "the Mac hears the unmark")
    }

    func testUnmarkingANeverMarkedMeetingChangesNothing() {
        var meeting = StoredMeeting(id: "x", title: "", startedAt: Date(), durationSeconds: 0,
                                    projectStableID: nil, projectName: nil, attendees: [], expectedSpeakers: nil,
                                    bookmarks: [], notes: "", phase: .ready, revision: 1, upload: .init())
        meeting.setSensitive(false)
        XCTAssertNil(meeting.sensitive)
    }

    func testMarkSurvivesTranscriptionAndRelabelling() async throws {
        let id = "sensitive-processing-\(UUID().uuidString)"
        created.append(id)
        let folder = MeetingFiles.folder(id)
        try Data(count: 64).write(to: folder.appendingPathComponent("recording.wav"))
        var meeting = StoredMeeting(
            id: id, title: "", startedAt: Date(), durationSeconds: 60,
            projectStableID: nil, projectName: nil, attendees: [], expectedSpeakers: nil,
            bookmarks: [], notes: "", phase: .recorded, failure: nil,
            workingAudioFile: "recording.wav", archiveAudioFile: nil,
            artifacts: nil, transcript: nil, revision: 1, upload: .init()
        )
        meeting.sensitive = true
        try MeetingFiles.save(meeting)
        let library = MeetingLibrary()
        library.reload()
        let words = [MeetingWord(text: "hello", start: 0, end: 0.5)]
        let artifacts = MeetingProcessingArtifacts(words: words, transcriptionEngine: "test", locale: "en-US")
        library.stagesForTesting = .init(transcribe: { _ in artifacts }, separateSpeakers: { _, a in a })
        await library.process(id)
        XCTAssertEqual(library.meeting(id)?.transcript?.sensitive, true)
        library.updateDraft(id) { $0.transcript?.sharedSensitivity = "sensitive" }
        library.relabel(id)
        XCTAssertEqual(library.meeting(id)?.transcript?.sensitive, true)
        XCTAssertEqual(library.meeting(id)?.transcript?.sharedSensitivity, "sensitive",
                       "relabelling keeps a shared meeting's Sensitive")
    }

    /// One notion: a shared meeting marked Sensitive counts as sensitive,
    /// and the transcripts others shared into a marked meeting follow it.
    func testSharedSensitivityAndSharedRecordingsFollow() throws {
        let library = MeetingLibrary()
        let local = readyMeeting(library)
        let session = try XCTUnwrap(local.transcript?.sessionID)
        library.updateDraft(local.id) { $0.sessionID = session }
        let shared = SharedTranscript(
            transcript: SharedMeetingsTests.transcript(owner: 1, name: "Blake", sessionID: session),
            meetingID: session, senderID: "blake-id", senderName: "Blake")
        let filed = library.addSharedRecording(shared, alongside: library.meeting(local.id)!, sessionID: session)
        created.append(filed)
        XCTAssertNil(library.meeting(filed)?.sensitive)

        library.edit(local.id) { $0.setSensitive(true) }
        XCTAssertEqual(library.meeting(filed)?.sensitive, true)
        XCTAssertEqual(library.meeting(filed)?.transcript?.sensitive, true)
        library.edit(local.id) { $0.setSensitive(false) }
        XCTAssertEqual(library.meeting(filed)?.sensitive, false)

        library.editTranscript(local.id) { $0.sharedSensitivity = "sensitive" }
        let stored = try XCTUnwrap(library.meeting(local.id))
        XCTAssertTrue(stored.isSensitive)
        XCTAssertTrue(stored.sharedSensitive)
    }

    func testOlderPayloadWithoutTheFieldDecodes() throws {
        let meeting = readyMeeting(MeetingLibrary())
        var json = try payloadJSON(meeting)
        json.removeValue(forKey: "sensitive")
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertNil(try decoder.decode(MeetingTranscript.self, from: data).sensitive)
    }
}
