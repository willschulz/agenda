import AgendaMeetingCore
import CryptoKit
import Network
import XCTest
@testable import Agenda

/// Shared meetings (Labs) on the iPhone, in the simulator: three people's
/// phones, each with its own meetings library and identity, meet over the
/// real local-network link (TLS-PSK on loopback), the host's phone passing
/// each guest's sealed transcript on to the others, and each files the
/// others' transcripts as more recordings of the same meeting.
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
        XCTAssertFalse(files.contains("shared-relay"))
        XCTAssertNil(library.meeting(meeting.id)?.transcript?.sharedSensitivity)

        // A meeting left unfinished (say, from before the switch was turned
        // off some other way) is neither resumed nor touched, and deleting
        // a meeting doesn't reach for the store.
        let store = MemorySharedMeetingPairingStore()
        let hub = try SharedMeetingHub(identity: MeetingIdentity(), name: "Avery", meetingID: "s",
                                       localRef: meeting.id)
        try store.save(hub.pairing)
        library.shared.pairingStore = store
        library.shared.resumePending()
        XCTAssertEqual(library.shared.phase, .idle)
        XCTAssertNil(library.shared.joinPort)
        XCTAssertTrue(library.shared.resumePorts.isEmpty)
        library.shared.forget(localMeetingID: meeting.id)
        XCTAssertEqual(try store.all(), [hub.pairing], "off: the store is left alone")
    }

    // MARK: Three phones

    /// One person's phone: its library, identity and pairing store (kept so
    /// a "relaunched" phone can reuse them), and the meeting it records.
    @MainActor
    private struct Phone {
        var library: MeetingLibrary
        let identity: MemoryParticipantIdentityStore
        let pairings: MemorySharedMeetingPairingStore
        let meeting: StoredMeeting
        let name: String
        let owner: Int
        var shared: SharedMeetingController { library.shared }
    }

    private struct Room {
        var host: Phone
        var guests: [Phone]
        let sessionID: String
        var everyone: [Phone] { [host] + guests }
    }

    private func phone(_ name: String, owner: Int, title: String, session: String?) -> Phone {
        let library = MeetingLibrary()
        let identity = MemoryParticipantIdentityStore(), pairings = MemorySharedMeetingPairingStore()
        configure(library.shared, identity, pairings)
        let (meeting, _) = library.beginRecording(title: title, projectStableID: nil, projectName: nil,
                                                  attendees: [], expectedSpeakers: 3, joiningSession: session)
        created.append(meeting.id)
        // A live recording gets its session id from the live link; here it's set by hand.
        library.updateDraft(meeting.id) { $0.sessionID = session ?? UUID().uuidString }
        return Phone(library: library, identity: identity, pairings: pairings,
                     meeting: library.meeting(meeting.id)!, name: name, owner: owner)
    }

    private func configure(_ shared: SharedMeetingController, _ identity: ParticipantIdentityStore,
                           _ pairings: SharedMeetingPairingStore) {
        shared.identityStore = identity
        shared.pairingStore = pairings
        shared.advertise = false
        shared.retryDelays = [0.2]
    }

    /// Avery hosts; Blake, then Casey, scan the code and are let in.
    private func room(sensitivity: SharedMeetingSensitivity = .normal,
                      caseyAsks: SharedMeetingSensitivity? = nil, caseyOnlyFromNow: Bool = false) async throws -> Room {
        UserDefaults.standard.set(true, forKey: SharedMeetingsLab.key)
        let host = phone("Avery", owner: 0, title: "Survey results", session: nil)
        let sessionID = try XCTUnwrap(host.library.meeting(host.meeting.id)?.sessionID)
        host.shared.startHosting(localMeetingID: host.meeting.id, sessionID: sessionID, name: "Avery",
                                 sensitivity: sensitivity)
        XCTAssertEqual(host.shared.phase, .hosting)
        try await waitUntil("host listening") { host.shared.joinPort != nil }
        let joinPort = try XCTUnwrap(host.shared.joinPort)
        let invite = try SharedMeetingController.read(code: try XCTUnwrap(host.shared.invite?.encoded))
        XCTAssertEqual(invite.hostName, "Avery")
        var guests: [Phone] = []
        for (index, name) in ["Blake", "Casey"].enumerated() {
            let guest = phone(name, owner: index + 1, title: "\(name)’s notes", session: invite.meetingID)
            guest.shared.endpointOverride = .hostPort(host: "127.0.0.1", port: .init(rawValue: joinPort)!)
            guest.shared.join(invite, localMeetingID: guest.meeting.id, name: name,
                              sensitivity: name == "Casey" ? caseyAsks : nil)
            XCTAssertEqual(guest.shared.phase, .waitingForHost)
            try await waitUntil("\(name) asks to join") { host.shared.approvals.contains { $0.name == name } }
            let approval = try XCTUnwrap(host.shared.approvals.first { $0.name == name })
            XCTAssertEqual(approval.fingerprint, guest.shared.myFingerprint, "the host compares this code")
            host.shared.approve(approval.id, onlyFromNow: name == "Casey" && caseyOnlyFromNow)
            try await waitUntil("\(name) joined") { guest.shared.phase == .joined }
            guests.append(guest)
        }
        try await waitUntil("everyone sees three people") {
            ([host] + guests).allSatisfy { $0.shared.people.count == 3 }
        }
        lastRoom = Room(host: host, guests: guests, sessionID: sessionID)
        return lastRoom!
    }

    private func transcribe(_ phone: Phone, sessionID: String) {
        phone.library.updateDraft(phone.meeting.id) {
            $0.transcript = Self.transcript(owner: phone.owner, name: phone.name, sessionID: sessionID)
            $0.phase = .ready
        }
    }

    /// What `phone` filed from the others, beside its own meeting. (In
    /// tests every "phone" shares one folder, so match the title.)
    private func filed(_ phone: Phone, sessionID: String) -> [StoredMeeting] {
        phone.library.meetings.filter {
            $0.sessionID == sessionID && $0.transcript?.recordedOn == "shared" && $0.id != phone.meeting.id
                && $0.title.hasPrefix(phone.library.meeting(phone.meeting.id)?.displayTitle ?? phone.meeting.title)
        }
    }

    /// Points a guest at the host's reconnect service for the key it holds.
    private func aim(_ guest: Phone, at host: Phone) async throws {
        try await waitUntil("reconnect service") {
            guard let epoch = guest.shared.currentEpoch else { return false }
            return host.shared.resumePorts[epoch] != nil
        }
        let port = host.shared.resumePorts[guest.shared.currentEpoch!]!
        guest.shared.endpointOverride = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
    }

    func testThreePhonesShareAMeetingEndToEnd() async throws {
        let r = try await room()
        let (host, blake, casey) = (r.host, r.guests[0], r.guests[1])
        XCTAssertEqual(blake.shared.notice, "Casey joined", "everyone is told who joined")
        XCTAssertEqual(host.shared.people.map(\.name), ["Avery", "Blake", "Casey"])
        XCTAssertEqual(casey.shared.people.map(\.name), ["Avery", "Blake", "Casey"])
        for phone in r.everyone {
            let consent = MeetingFiles.folder(phone.meeting.id).appendingPathComponent("shared-consent.json")
            let log = try MeetingFiles.decoder().decode([SharedMeetingConsent].self, from: Data(contentsOf: consent))
            XCTAssertEqual(log.map(\.name), ["Avery", "Blake", "Casey"], phone.name)
            XCTAssertEqual(log.map(\.role), ["host", "guest", "guest"])
        }

        // Each phone finishes transcribing its own recording, in any order.
        transcribe(blake, sessionID: r.sessionID)
        transcribe(host, sessionID: r.sessionID)
        transcribe(casey, sessionID: r.sessionID)
        try await waitUntil("everyone has everyone's") { r.everyone.allSatisfy { $0.shared.phase == .finished } }
        try await waitUntil("pairings wiped") { r.everyone.allSatisfy { (try? $0.pairings.all().isEmpty) == true } }

        for phone in r.everyone {
            let others = filed(phone, sessionID: r.sessionID)
            created += others.map(\.id)
            let names = Set(others.compactMap { $0.transcript?.sharedBy })
            XCTAssertEqual(names, Set(["Avery", "Blake", "Casey"]).subtracting([phone.name]), phone.name)
            for other in others {
                XCTAssertEqual(other.phase, .ready)
                XCTAssertTrue(other.title.hasSuffix("(\(other.transcript!.sharedBy!)’s recording)"))
                XCTAssertNil(other.archiveAudioFile, "no audio crossed")
                XCTAssertFalse(other.transcript?.notes.contains("private") ?? true)
                XCTAssertEqual(other.transcript?.speakers.first { $0.labelSource == "participant" }?.label,
                               other.transcript?.sharedBy)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: SharedMeetingController.spoolFolder(host.meeting.id).path)
                       && !((try? FileManager.default.contentsOfDirectory(
                           atPath: SharedMeetingController.spoolFolder(host.meeting.id).path)) ?? []).isEmpty,
                       "nothing left in the host's relay folder")
    }

    func testAJoinerCanMakeItSensitiveAndOnlyGetFromNow() async throws {
        let r = try await room(caseyAsks: .sensitive, caseyOnlyFromNow: true)
        let (host, blake, casey) = (r.host, r.guests[0], r.guests[1])
        for phone in r.everyone { XCTAssertEqual(phone.shared.sensitivity, .sensitive, phone.name) }
        XCTAssertNotNil(casey.shared.people.first { $0.name == "Casey" }?.from, "only from when Casey joined")
        for phone in r.everyone { transcribe(phone, sessionID: r.sessionID) }
        try await waitUntil("finished") { r.everyone.allSatisfy { $0.shared.phase == .finished } }
        for phone in r.everyone {
            XCTAssertEqual(phone.library.meeting(phone.meeting.id)?.transcript?.sharedSensitivity, "sensitive",
                           "\(phone.name)'s own recording carries the mark to its Mac")
            let others = filed(phone, sessionID: r.sessionID)
            created += others.map(\.id)
            XCTAssertEqual(others.count, 2)
            XCTAssertTrue(others.allSatisfy { $0.transcript?.sharedSensitivity == "sensitive" })
        }
        // Casey's copies start when Casey was let in (after the recordings
        // began), so they're shorter than Blake's.
        let blakeGot = filed(blake, sessionID: r.sessionID).first { $0.transcript?.sharedBy == "Avery" }
        let caseyGot = filed(casey, sessionID: r.sessionID).first { $0.transcript?.sharedBy == "Avery" }
        XCTAssertNotNil(blakeGot)
        XCTAssertNotNil(caseyGot)
        XCTAssertGreaterThan(caseyGot!.startedAt, blakeGot!.startedAt)
        XCTAssertLessThan(caseyGot!.transcript!.wordCount, blakeGot!.transcript!.wordCount)
        _ = host
    }

    func testALinkDropsThenTheyFinishLater() async throws {
        let r = try await room()
        let (host, blake, casey) = (r.host, r.guests[0], r.guests[1])
        // Blake walks out before anyone has transcribed.
        try await aim(blake, at: host)
        blake.shared.dropLinkForTesting()
        try await waitUntil("Blake waiting") { blake.shared.phase == .waitingToSwap || blake.shared.phase == .joined }
        transcribe(host, sessionID: r.sessionID)
        transcribe(casey, sessionID: r.sessionID)
        // Blake keeps dialing, gets back in, catches up, and transcribes.
        try await waitUntil("Blake got the others'") {
            blake.shared.people.filter { !$0.isMe && $0.receivedTheirs }.count == 2
        }
        transcribe(blake, sessionID: r.sessionID)
        try await waitUntil("finished") { r.everyone.allSatisfy { $0.shared.phase == .finished } }
        for phone in r.everyone {
            let others = filed(phone, sessionID: r.sessionID)
            created += others.map(\.id)
            XCTAssertEqual(others.count, 2, phone.name)
        }
    }

    func testTheHostRelaunchesThenTheyFinish() async throws {
        var r = try await room()
        let (blake, casey) = (r.guests[0], r.guests[1])
        // Blake and the host transcribe; Casey isn't done yet; then the
        // host's app is quit (its recording already stopped), holding
        // Blake's copy for Casey. (An app quit mid-recording with no audio
        // ends with a failed recording, and the others stop waiting for it.)
        transcribe(blake, sessionID: r.sessionID)
        transcribe(r.host, sessionID: r.sessionID)
        try await waitUntil("host got Blake's") {
            r.host.shared.people.first { $0.name == "Blake" }?.receivedTheirs == true
        }
        r.host.shared.reset()
        XCTAssertEqual(try r.host.pairings.all().count, 1, "kept across the quit")

        // Relaunched: a new library, the same identity and pairing store.
        let relaunched = MeetingLibrary()
        configure(relaunched.shared, r.host.identity, r.host.pairings)
        relaunched.shared.resumePending()
        XCTAssertEqual(relaunched.shared.phase, .hosting)
        XCTAssertEqual(relaunched.shared.localMeetingID, r.host.meeting.id)
        r.host.library = relaunched
        for guest in [blake, casey] { try await aim(guest, at: r.host) }

        lastRoom = r
        transcribe(casey, sessionID: r.sessionID)
        try await waitUntil("finished") { r.everyone.allSatisfy { $0.shared.phase == .finished } }
        for phone in r.everyone {
            let others = filed(phone, sessionID: r.sessionID)
            created += others.map(\.id)
            XCTAssertEqual(others.count, 2, "\(phone.name): filed once each, not again after the relaunch")
        }
    }

    func testTheHostRemovesSomeoneThenEndsForEveryone() async throws {
        let r = try await room()
        let (host, blake, casey) = (r.host, r.guests[0], r.guests[1])
        let caseyID = try XCTUnwrap(host.shared.people.first { $0.name == "Casey" }?.id)
        host.shared.remove(caseyID)
        try await waitUntil("Casey told") {
            if case .over = casey.shared.phase { return true }
            return false
        }
        XCTAssertTrue(try casey.pairings.all().isEmpty)
        XCTAssertNotNil(casey.library.meeting(casey.meeting.id), "Casey's own meeting stays")
        try await waitUntil("Blake sees two") { blake.shared.people.count == 2 }
        XCTAssertEqual(blake.shared.notice, "Casey left the meeting")
        XCTAssertEqual(host.shared.notice, "You removed Casey")

        // Anything Blake shares now never reaches Casey.
        transcribe(blake, sessionID: r.sessionID)
        try await waitUntil("host got Blake's") {
            host.shared.people.first { $0.name == "Blake" }?.receivedTheirs == true
        }
        host.shared.endForEveryone()
        guard case .over = host.shared.phase else { return XCTFail("host: \(host.shared.phase)") }
        try await waitUntil("Blake told") {
            if case .over = blake.shared.phase { return true }
            return false
        }
        XCTAssertTrue(try host.pairings.all().isEmpty)
        XCTAssertTrue(try blake.pairings.all().isEmpty)
        XCTAssertTrue(filed(casey, sessionID: r.sessionID).isEmpty)
        created += r.everyone.flatMap { filed($0, sessionID: r.sessionID) }.map(\.id)
    }

    func testAGuestStopsWaitingWhileApart() async throws {
        let r = try await room()
        let (host, blake) = (r.host, r.guests[0])
        XCTAssertFalse(blake.shared.canStopWaiting, "linked: nothing to stop waiting for")
        // Blake's app is quit while apart from the host (its pairing stays).
        blake.shared.reset()
        try await waitUntil("host sees Blake gone") { host.shared.people.first { $0.name == "Blake" }?.linked == false }
        blake.shared.endpointOverride = .hostPort(host: "127.0.0.1", port: 9) // nobody there
        blake.shared.resumePending()
        XCTAssertEqual(blake.shared.phase, .waitingToSwap)
        XCTAssertTrue(blake.shared.canStopWaiting)
        blake.shared.stopWaiting()
        guard case .over = blake.shared.phase else { return XCTFail("\(blake.shared.phase)") }
        XCTAssertTrue(try blake.pairings.all().isEmpty)
        XCTAssertNotNil(blake.library.meeting(blake.meeting.id), "own meeting stays")
        // Off: no button.
        UserDefaults.standard.removeObject(forKey: SharedMeetingsLab.key)
        XCTAssertFalse(blake.shared.canStopWaiting)
    }

    func testDeletingTheMeetingOrTurningTheSwitchOffWipesThePairing() async throws {
        let r = try await room()
        let (host, blake) = (r.host, r.guests[0])
        blake.library.delete(blake.meeting.id)
        XCTAssertEqual(blake.shared.phase, .idle)
        XCTAssertTrue(try blake.pairings.all().isEmpty)
        host.shared.turnedOff()
        XCTAssertTrue(try host.pairings.all().isEmpty)
        XCTAssertEqual(host.shared.phase, .idle)
    }

    // MARK: Helpers

    /// Each phone's phase and what it knows of the others (for failures).
    private var lastRoom: Room?

    private func describe(_ room: Room?) -> String {
        guard let room else { return "" }
        return room.everyone.map { phone in
            "\(phone.name): \(phone.shared.phase) " + phone.shared.people.map {
                "[\($0.name) got:\($0.receivedTheirs) mine:\($0.hasMine) linked:\($0.linked) done:\($0.done) empty:\($0.empty)]"
            }.joined(separator: " ")
        }.joined(separator: " | ")
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out: \(what) -- \(describe(lastRoom))") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private static let script: [(Int, String)] = [
        (0, "thanks for making time today we should go through the survey results"),
        (1, "sure the main effect holds up but the subgroup estimates are noisy"),
        (2, "the panel data agree with that so the appendix can carry the subgroups"),
        (0, "then keep the subgroups in the appendix and lead with the main figure"),
        (1, "agreed I can redo the figure this week with the new colors"),
        (2, "and I will write the summary for the group by friday"),
    ]

    /// D2: another person's recording stays part of this meeting: a later
    /// change to the meeting's title or project applies to it too, and it
    /// is named after its person.
    func testSharedRecordingFollowsTheMeetingsTitleAndProject() throws {
        let library = MeetingLibrary()
        let (local, _) = library.beginRecording(title: "Survey results", projectStableID: "p-1",
                                                projectName: "Project one", attendees: [], expectedSpeakers: 2)
        created.append(local.id)
        let session = UUID().uuidString
        library.updateDraft(local.id) { $0.sessionID = session }
        library.updateDraft(local.id) {
            $0.transcript = Self.transcript(owner: 0, name: "Avery", sessionID: session)
            $0.phase = .ready
        }
        let shared = SharedTranscript(transcript: Self.transcript(owner: 1, name: "Blake", sessionID: session),
                                      meetingID: session, senderID: "blake-id", senderName: "Blake")
        let filed = library.addSharedRecording(shared, alongside: library.meeting(local.id)!, sessionID: session)
        created.append(filed)
        XCTAssertEqual(library.meeting(filed)?.title, "Survey results (Blake’s recording)")
        XCTAssertEqual(library.meeting(filed)?.transcript?.sharedBy, "Blake")
        let revision = library.meeting(filed)?.revision ?? 0

        library.edit(local.id) {
            $0.title = "Survey results, final"
            $0.projectStableID = "p-2"
            $0.projectName = "Project two"
        }
        let followed = try XCTUnwrap(library.meeting(filed))
        XCTAssertEqual(followed.title, "Survey results, final (Blake’s recording)")
        XCTAssertEqual(followed.projectStableID, "p-2")
        XCTAssertEqual(followed.transcript?.title, "Survey results, final (Blake’s recording)")
        XCTAssertEqual(followed.transcript?.projectStableID, "p-2")
        XCTAssertGreaterThan(followed.revision, revision, "resent to the Mac with the change")
        // Editing the shared recording itself doesn't move the meeting.
        library.edit(filed) { $0.title = "Renamed copy" }
        XCTAssertEqual(library.meeting(local.id)?.title, "Survey results, final")
    }

    /// What one phone transcribed: its owner named, the others "Speaker N".
    static func transcript(owner: Int, name: String, sessionID: String) -> MeetingTranscript {
        let keys = (0..<3).map { "P\(owner)-\($0)" }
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
        var number = 1
        let speakers = (0..<3).map { index -> MeetingSpeaker in
            if index == owner {
                return MeetingSpeaker(key: keys[index], label: name, isOwner: true, labelSource: "voice-profile")
            }
            number += 1
            return MeetingSpeaker(key: keys[index], label: "Speaker \(number)")
        }
        var transcript = MeetingTranscript(
            meetingID: "m-\(owner)", title: "t", startedAt: Date().addingTimeInterval(-20),
            durationSeconds: t, attendees: ["private attendee"], speakers: speakers,
            turns: turns, notes: "private notes",
            engine: MeetingEngineInfo(transcription: "test", locale: "en_US"), sessionID: sessionID,
            recordedOn: "iphone")
        transcript.words = words
        return transcript
    }
}
