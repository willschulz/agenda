import AgendaMeetingCore
import AgendaMeetingPipeline
import XCTest
@testable import Agenda

/// The project, participants and notes stay editable while a meeting is
/// being transcribed; finishing a stage must not bring back the old values.
@MainActor
final class MeetingEditDuringProcessingTests: XCTestCase {
    private var id = ""

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: MeetingFiles.folder(id))
    }

    func testEditsMadeWhileTheModelsRunAreKept() async throws {
        id = "edit-during-processing-\(UUID().uuidString)"
        let folder = MeetingFiles.folder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 64).write(to: folder.appendingPathComponent("recording.wav"))
        try MeetingFiles.save(StoredMeeting(
            id: id, title: "", startedAt: Date(), durationSeconds: 60,
            projectStableID: nil, projectName: nil, attendees: [], expectedSpeakers: nil,
            bookmarks: [], notes: "", phase: .recorded, failure: nil,
            workingAudioFile: "recording.wav", archiveAudioFile: nil,
            artifacts: nil, transcript: nil, revision: 1, upload: .init()
        ))

        let library = MeetingLibrary()
        library.reload()
        let words = [MeetingWord(text: "hello", start: 0, end: 0.5)]
        let artifacts = MeetingProcessingArtifacts(words: words, transcriptionEngine: "test", locale: "en-US")
        // Each stage edits the meeting the way the detail screen would while
        // that stage is running.
        library.stagesForTesting = .init(
            transcribe: { _ in
                await MainActor.run {
                    library.edit(self.id) {
                        $0.projectStableID = "project-a"
                        $0.projectName = "Project A"
                    }
                }
                return artifacts
            },
            separateSpeakers: { _, artifacts in
                await MainActor.run {
                    library.edit(self.id) { $0.attendees = ["Ana"] }
                }
                return artifacts
            }
        )
        await library.process(id)

        let stored = try XCTUnwrap(library.meeting(id))
        XCTAssertEqual(stored.phase, .ready)
        XCTAssertEqual(stored.projectStableID, "project-a")
        XCTAssertEqual(stored.projectName, "Project A")
        XCTAssertEqual(stored.attendees, ["Ana"])
        XCTAssertEqual(stored.transcript?.projectStableID, "project-a")
        XCTAssertEqual(stored.transcript?.attendees, ["Ana"])
        // And what's on disk, which a relaunch reads.
        let reloaded = MeetingFiles.loadAll().first { $0.id == id }
        XCTAssertEqual(reloaded?.projectStableID, "project-a")
        XCTAssertEqual(reloaded?.attendees, ["Ana"])
    }
}
