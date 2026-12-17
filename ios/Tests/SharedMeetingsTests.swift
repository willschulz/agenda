import AgendaMeetingCore
import XCTest
@testable import Agenda

/// Shared meetings (Labs) on the iPhone, in the simulator: two people's
/// phones, each with its own meetings library and identity, meet over the
/// real local-network link (Bonjour + TLS-PSK), swap sealed transcripts,
/// and file the other's as another recording of the same meeting.
@MainActor
final class SharedMeetingsTests: XCTestCase {
    private var created: [String] = []

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: SharedMeetingsLab.key)
    }

    override func tearDown() async throws {
        for id in created { MeetingFiles.delete(id) }
        UserDefaults.standard.removeObject(forKey: SharedMeetingsLab.key)
    }

    // Swift test names are camelCase; this one keeps the switch's key so
    // the off test is easy to find (docs/features/shared_meetings.md).
    func test_shared_meetings_off_unchanged() async throws {
        XCTAssertFalse(SharedMeetingsLab.enabled, "off by default")
        let library = MeetingLibrary()
        XCTAssertEqual(library.shared.phase, .idle)
        XCTAssertFalse(library.shared.isActive)
        // A meeting recorded and transcribed as usual: nothing shared,
        // nothing extra stored, no other recording appears.
        let (meeting, _) = library.beginRecording(title: "Solo", projectStableID: nil, projectName: nil,
                                                  attendees: [], expectedSpeakers: nil)
        created.append(meeting.id)
        let before = library.meetings.count
        library.updateDraft(meeting.id) {
            $0.transcript = Self.transcript(owner: 0, name: "Avery", sessionID: "s")
            $0.phase = .ready
        }
        XCTAssertEqual(library.shared.phase, .idle)
        XCTAssertEqual(library.meetings.count, before)
        let files = try FileManager.default.contentsOfDirectory(atPath: MeetingFiles.folder(meeting.id).path)
        XCTAssertFalse(files.contains("shared-consent.json"))
    }

    func testTwoPhonesShareAMeetingEndToEnd() async throws {
        UserDefaults.standard.set(true, forKey: SharedMeetingsLab.key)
        let hostPhone = MeetingLibrary()
        let guestPhone = MeetingLibrary()
        hostPhone.shared.identityStore = MemoryParticipantIdentityStore()
        guestPhone.shared.identityStore = MemoryParticipantIdentityStore()
        let host = hostPhone.shared
        let guest = guestPhone.shared

        // Host is recording a meeting and shows the code.
        let (hostMeeting, _) = hostPhone.beginRecording(title: "Survey results", projectStableID: nil,
                                                        projectName: nil, attendees: [], expectedSpeakers: 2)
        created.append(hostMeeting.id)
        let sessionID = UUID().uuidString
        hostPhone.updateDraft(hostMeeting.id) { $0.sessionID = sessionID }
        host.startHosting(localMeetingID: hostMeeting.id, sessionID: sessionID, name: "Avery")
        XCTAssertEqual(host.phase, .inviting)
        let code = try XCTUnwrap(host.invite?.encoded)

        // Guest scans it (here: the text), agrees, starts recording.
        let invite = try SharedMeetingController.read(code: code)
        XCTAssertEqual(invite.hostName, "Avery")
        let (guestMeeting, _) = guestPhone.beginRecording(title: "Meeting with Avery", projectStableID: nil,
                                                          projectName: nil, attendees: ["Avery"],
                                                          expectedSpeakers: 2, joiningSession: invite.meetingID)
        created.append(guestMeeting.id)
        guestPhone.updateDraft(guestMeeting.id) { $0.sessionID = invite.meetingID }
        guest.join(invite, localMeetingID: guestMeeting.id, name: "Blake")
        XCTAssertEqual(guest.phase, .waitingForHost)

        // Host sees who wants in, with their code, and approves.
        try await waitUntil("host asked to approve") { if case .approving = host.phase { return true }; return false }
        guard case .approving(let name, let fingerprint) = host.phase else { return XCTFail() }
        XCTAssertEqual(name, "Blake")
        XCTAssertEqual(fingerprint, guest.myFingerprint)
        host.approve()
        try await waitUntil("both connected") { host.phase == .connected && guest.phase == .connected }
        XCTAssertTrue(host.isShared && guest.isShared)
        for meeting in [hostMeeting, guestMeeting] {
            let consent = MeetingFiles.folder(meeting.id).appendingPathComponent("shared-consent.json")
            let log = try MeetingFiles.decoder().decode([SharedMeetingConsent].self, from: Data(contentsOf: consent))
            XCTAssertEqual(log.map(\.name), ["Avery", "Blake"])
            XCTAssertEqual(log.map(\.role), ["host", "guest"])
        }

        // Each phone finishes transcribing its own recording.
        hostPhone.updateDraft(hostMeeting.id) {
            $0.transcript = Self.transcript(owner: 0, name: "Avery", sessionID: sessionID)
            $0.phase = .ready
        }
        guestPhone.updateDraft(guestMeeting.id) {
            $0.transcript = Self.transcript(owner: 1, name: "Blake", sessionID: sessionID)
            $0.phase = .ready
        }
        try await waitUntil("transcripts swapped") { host.phase == .finished && guest.phase == .finished }

        // Each phone filed the other's transcript beside its own.
        let fromGuest = try XCTUnwrap(hostPhone.meetings.first { $0.sessionID == sessionID && $0.id != hostMeeting.id })
        let fromHost = try XCTUnwrap(guestPhone.meetings.first { $0.sessionID == sessionID && $0.id != guestMeeting.id })
        created += [fromGuest.id, fromHost.id]
        XCTAssertEqual(fromGuest.phase, .ready)
        XCTAssertTrue(fromGuest.title.contains("Blake"))
        XCTAssertEqual(fromGuest.transcript?.recordedOn, "shared")
        XCTAssertNil(fromGuest.archiveAudioFile, "no audio crossed")
        XCTAssertEqual(fromGuest.transcript?.speakers.first { $0.labelSource == "participant" }?.label, "Blake")
        XCTAssertEqual(fromHost.transcript?.speakers.first { $0.labelSource == "participant" }?.label, "Avery")
        XCTAssertFalse(fromHost.transcript?.notes.contains("private") ?? true)

        // The Mac's combiner sees two devices and names both people.
        let own = try XCTUnwrap(hostPhone.meeting(hostMeeting.id)?.transcript)
        let mine = SharedTranscript(transcript: own, meetingID: sessionID, senderID: "me", senderName: "Avery")
        let input = MeetingCombineInput(recordingID: "own", device: "iPhone", startedAt: own.startedAt,
                                        words: mine.words, wordSpeakers: mine.wordSpeakers, speakers: own.speakers,
                                        separated: true)
        let theirs = try XCTUnwrap(fromGuest.transcript)
        let theirsShared = SharedTranscript(transcript: theirs, meetingID: sessionID, senderID: "them", senderName: "Blake")
        let other = MeetingCombineInput(recordingID: "theirs", device: "Blake's iPhone", startedAt: theirs.startedAt,
                                        words: theirsShared.words, wordSpeakers: theirsShared.wordSpeakers,
                                        speakers: theirs.speakers, separated: true)
        let combined = MeetingCombiner.combine([input, other], title: "Survey results")
        let labels = Dictionary(uniqueKeysWithValues: combined.speakers.map { ($0.key, $0.label) })
        XCTAssertEqual(combined.turns.map { labels[$0.speakerKey] ?? "?" }, ["Avery", "Blake", "Avery", "Blake"])
    }

    // MARK: Helpers

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out: \(what)") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private static let script: [(Int, String)] = [
        (0, "thanks for making time today we should go through the survey results"),
        (1, "sure the main effect holds up but the subgroup estimates are noisy"),
        (0, "then keep the subgroups in the appendix and lead with the main figure"),
        (1, "agreed I can redo the figure this week with the new colors"),
    ]

    /// What one phone transcribed: its owner named, the other "Speaker 2".
    static func transcript(owner: Int, name: String, sessionID: String) -> MeetingTranscript {
        let keys = owner == 0 ? ["A", "B"] : ["Y", "X"]
        var words: [MeetingWord] = []
        var turns: [MeetingTurn] = []
        var t = 0.5
        for (speaker, line) in script {
            let start = t
            for w in line.split(separator: " ") {
                words.append(MeetingWord(text: " " + w, start: t, end: t + 0.3))
                t += 0.4
            }
            turns.append(MeetingTurn(speakerKey: keys[speaker], start: start, end: t, text: line))
            t += 1
        }
        var transcript = MeetingTranscript(
            meetingID: "m-\(owner)", title: "t", startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            durationSeconds: t, attendees: ["private attendee"],
            speakers: [
                MeetingSpeaker(key: keys[owner], label: name, isOwner: true, labelSource: "voice-profile"),
                MeetingSpeaker(key: keys[1 - owner], label: "Speaker 2"),
            ],
            turns: turns, notes: "private notes",
            engine: MeetingEngineInfo(transcription: "test", locale: "en_US"), sessionID: sessionID,
            recordedOn: "iphone")
        transcript.words = words
        return transcript
    }
}
