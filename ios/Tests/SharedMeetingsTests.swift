import AgendaMeetingCore
import CryptoKit
import Network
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

        // Stage 2: a swap left waiting (say, from before the switch was
        // turned off some other way) is neither resumed nor touched, and
        // deleting a meeting doesn't reach for the store.
        let store = MemorySharedMeetingPairingStore()
        let pairing = try SharedMeetingPairing(
            meetingID: "s", role: "guest", me: MeetingIdentity().id, myName: "Blake",
            peer: try MeetingIdentity().card(), peerName: "Avery",
            grant: MeetingKeyGrant(meetingID: "s", epoch: 1, key: SymmetricKey(size: .bits256)), localRef: meeting.id)
        try store.save(pairing)
        library.shared.pairingStore = store
        library.shared.resumePending()
        XCTAssertEqual(library.shared.phase, .idle)
        XCTAssertNil(library.shared.listeningPort)
        library.shared.forget(localMeetingID: meeting.id)
        XCTAssertEqual(try store.all(), [pairing], "off: the store is left alone")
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

    // MARK: Swapping later (stage 2)

    /// Two phones joined and recording, each with its own identity and
    /// pairing store (kept so a "relaunched" phone can reuse them).
    private struct Joined {
        let hostPhone: MeetingLibrary, guestPhone: MeetingLibrary
        let hostMeeting: StoredMeeting, guestMeeting: StoredMeeting
        let sessionID: String
        let hostIdentity: MemoryParticipantIdentityStore, guestIdentity: MemoryParticipantIdentityStore
        let hostPairings: MemorySharedMeetingPairingStore, guestPairings: MemorySharedMeetingPairingStore
    }

    private func joinedPhones() async throws -> Joined {
        UserDefaults.standard.set(true, forKey: SharedMeetingsLab.key)
        let hostPhone = MeetingLibrary(), guestPhone = MeetingLibrary()
        let sessionID = UUID().uuidString
        let hostIdentity = MemoryParticipantIdentityStore(), guestIdentity = MemoryParticipantIdentityStore()
        let hostPairings = MemorySharedMeetingPairingStore(), guestPairings = MemorySharedMeetingPairingStore()
        configure(hostPhone.shared, hostIdentity, hostPairings)
        configure(guestPhone.shared, guestIdentity, guestPairings)
        let host = hostPhone.shared, guest = guestPhone.shared
        let (hostMeeting, _) = hostPhone.beginRecording(title: "Later", projectStableID: nil, projectName: nil,
                                                        attendees: [], expectedSpeakers: 2)
        created.append(hostMeeting.id)
        hostPhone.updateDraft(hostMeeting.id) { $0.sessionID = sessionID }
        host.startHosting(localMeetingID: hostMeeting.id, sessionID: sessionID, name: "Avery")
        try await waitUntil("host listening") { host.listeningPort != nil }
        let joinPort = try XCTUnwrap(host.listeningPort)
        guest.endpointOverride = .hostPort(host: "127.0.0.1", port: .init(rawValue: joinPort)!)
        let invite = try SharedMeetingController.read(code: try XCTUnwrap(host.invite?.encoded))
        let (guestMeeting, _) = guestPhone.beginRecording(title: "Meeting with Avery", projectStableID: nil,
                                                          projectName: nil, attendees: ["Avery"],
                                                          expectedSpeakers: 2, joiningSession: invite.meetingID)
        created.append(guestMeeting.id)
        guestPhone.updateDraft(guestMeeting.id) { $0.sessionID = invite.meetingID }
        guest.join(invite, localMeetingID: guestMeeting.id, name: "Blake")
        try await waitUntil("asked to approve") { if case .approving = host.phase { return true }; return false }
        host.approve()
        try await waitUntil("both connected") { host.phase == .connected && guest.phase == .connected }
        // The host now listens on its reconnect service instead.
        try await waitUntil("reconnect listener") { (host.listeningPort ?? joinPort) != joinPort }
        pointGuest(guest, at: host)
        XCTAssertEqual(try hostPairings.all().count, 1)
        XCTAssertEqual(try guestPairings.all().count, 1)
        return Joined(hostPhone: hostPhone, guestPhone: guestPhone, hostMeeting: hostMeeting,
                      guestMeeting: guestMeeting, sessionID: sessionID, hostIdentity: hostIdentity,
                      guestIdentity: guestIdentity, hostPairings: hostPairings, guestPairings: guestPairings)
    }

    private func configure(_ shared: SharedMeetingController, _ identity: ParticipantIdentityStore,
                           _ pairings: SharedMeetingPairingStore) {
        shared.identityStore = identity
        shared.pairingStore = pairings
        shared.advertise = false
        shared.retryDelays = [0.2]
    }

    private func pointGuest(_ guest: SharedMeetingController, at host: SharedMeetingController) {
        if let port = host.listeningPort {
            guest.endpointOverride = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
        }
    }

    private func transcribe(_ phone: MeetingLibrary, _ meeting: StoredMeeting, owner: Int, name: String, sessionID: String) {
        phone.updateDraft(meeting.id) {
            $0.transcript = Self.transcript(owner: owner, name: name, sessionID: sessionID)
            $0.phase = .ready
        }
    }

    /// What `phone` filed from the other person, beside its own `meeting`.
    /// (In tests both "phones" share one folder, so a relaunched library
    /// also loads the other's filed copy: match the title.)
    private func filed(_ phone: MeetingLibrary, besides meeting: StoredMeeting, sessionID: String) -> [StoredMeeting] {
        phone.meetings.filter {
            $0.sessionID == sessionID && $0.transcript?.recordedOn == "shared" && $0.id != meeting.id
                && $0.title.hasPrefix(meeting.title)
        }
    }

    func testLinkDropsThenTheySwapLater() async throws {
        let j = try await joinedPhones()
        let host = j.hostPhone.shared, guest = j.guestPhone.shared

        // The phones move apart before either has transcribed.
        guest.dropLinkForTesting()
        try await waitUntil("both waiting") {
            host.phase == .waitingToSwap || guest.phase == .waitingToSwap
        }
        // The host transcribes while apart; nothing is lost.
        transcribe(j.hostPhone, j.hostMeeting, owner: 0, name: "Avery", sessionID: j.sessionID)
        // The guest keeps dialing and gets back in; then it transcribes.
        try await waitUntil("guest got the host's transcript") { guest.receivedTranscript }
        transcribe(j.guestPhone, j.guestMeeting, owner: 1, name: "Blake", sessionID: j.sessionID)
        try await waitUntil("swapped") { host.phase == .finished && guest.phase == .finished }
        try await waitUntil("host saw the guest leave") { (try? j.hostPairings.all().isEmpty) == true }

        let fromGuest = filed(j.hostPhone, besides: j.hostMeeting, sessionID: j.sessionID)
        let fromHost = filed(j.guestPhone, besides: j.guestMeeting, sessionID: j.sessionID)
        created += (fromGuest + fromHost).map(\.id)
        XCTAssertEqual(fromGuest.count, 1)
        XCTAssertEqual(fromHost.count, 1)
        XCTAssertTrue(try j.guestPairings.all().isEmpty, "pairing wiped after the swap")
    }

    func testRelaunchThenSwap() async throws {
        let j = try await joinedPhones()
        // The guest transcribes and sends; then both apps are quit before
        // the host has transcribed.
        transcribe(j.guestPhone, j.guestMeeting, owner: 1, name: "Blake", sessionID: j.sessionID)
        try await waitUntil("host got the guest's transcript") { j.hostPhone.shared.receivedTranscript }
        j.hostPhone.shared.reset()
        j.guestPhone.shared.reset()
        XCTAssertEqual(try j.hostPairings.all().count, 1, "kept across the quit")
        XCTAssertEqual(try j.guestPairings.all().count, 1)

        // Relaunched: new libraries, same identities and pairing stores.
        let hostPhone = MeetingLibrary(), guestPhone = MeetingLibrary()
        configure(hostPhone.shared, j.hostIdentity, j.hostPairings)
        configure(guestPhone.shared, j.guestIdentity, j.guestPairings)
        hostPhone.shared.resumePending()
        XCTAssertEqual(hostPhone.shared.phase, .waitingToSwap)
        XCTAssertEqual(hostPhone.shared.localMeetingID, j.hostMeeting.id)
        try await waitUntil("reconnect listener") { hostPhone.shared.listeningPort != nil }
        pointGuest(guestPhone.shared, at: hostPhone.shared)
        guestPhone.shared.resumePending()
        XCTAssertEqual(guestPhone.shared.peerName, "Avery")
        try await waitUntil("relinked") { hostPhone.shared.phase == .connected }

        // The host finally transcribes; the swap completes.
        transcribe(hostPhone, j.hostMeeting, owner: 0, name: "Avery", sessionID: j.sessionID)
        try await waitUntil("swapped") {
            hostPhone.shared.phase == .finished && guestPhone.shared.phase == .finished
        }
        try await waitUntil("pairings wiped") {
            (try? j.hostPairings.all().isEmpty) == true && (try? j.guestPairings.all().isEmpty) == true
        }
        let fromGuest = filed(hostPhone, besides: j.hostMeeting, sessionID: j.sessionID)
        let fromHost = filed(guestPhone, besides: j.guestMeeting, sessionID: j.sessionID)
        created += (fromGuest + fromHost).map(\.id)
        XCTAssertEqual(fromGuest.count, 1, "filed once, not again after the relaunch")
        XCTAssertEqual(fromHost.count, 1)
    }

    func testStoppingWhileApartWipesThePairing() async throws {
        let j = try await joinedPhones()
        j.guestPhone.shared.dropLinkForTesting()
        try await waitUntil("waiting") { j.guestPhone.shared.phase == .waitingToSwap }
        // Deleting the meeting on the guest stops sharing it and wipes its pairing.
        j.guestPhone.delete(j.guestMeeting.id)
        XCTAssertEqual(j.guestPhone.shared.phase, .idle)
        XCTAssertTrue(try j.guestPairings.all().isEmpty)
        // Turning the switch off on the host wipes every pairing there.
        j.hostPhone.shared.turnedOff()
        XCTAssertTrue(try j.hostPairings.all().isEmpty)
        XCTAssertEqual(j.hostPhone.shared.phase, .idle)
    }

    func testStopWaitingWhileApartWipesThePairingAndKeepsTheTranscript() async throws {
        let j = try await joinedPhones()
        let host = j.hostPhone.shared, guest = j.guestPhone.shared
        XCTAssertFalse(host.canStopWaiting, "linked: nothing to stop waiting for")
        // The guest's app is quit while the phones are apart (its pairing stays).
        guest.dropLinkForTesting()
        try await waitUntil("host waiting") { host.phase == .waitingToSwap }
        guest.reset()
        transcribe(j.hostPhone, j.hostMeeting, owner: 0, name: "Avery", sessionID: j.sessionID)
        XCTAssertTrue(host.canStopWaiting)

        host.stopWaiting()
        XCTAssertEqual(host.phase, .idle)
        XCTAssertNil(host.listeningPort, "stopped listening")
        XCTAssertTrue(try j.hostPairings.all().isEmpty, "pairing wiped")
        let own = try XCTUnwrap(j.hostPhone.meeting(j.hostMeeting.id))
        XCTAssertNotNil(own.transcript, "own transcript stays")
        XCTAssertNil(own.shreddedAt)
        // Relaunching doesn't bring the swap back.
        host.resumePending()
        XCTAssertEqual(host.phase, .idle)

        // The guest, relaunched and still apart, can stop waiting too.
        guest.resumePending()
        XCTAssertEqual(guest.phase, .waitingToSwap)
        XCTAssertTrue(guest.canStopWaiting)
        guest.stopWaiting()
        XCTAssertEqual(guest.phase, .idle)
        XCTAssertTrue(try j.guestPairings.all().isEmpty)
    }

    func testStopWaitingWhileLinkedTellsTheOtherPhone() async throws {
        let j = try await joinedPhones()
        let host = j.hostPhone.shared, guest = j.guestPhone.shared
        // Linked: the signed leave goes across, and the other phone wipes
        // its pairing and says the person stopped sharing.
        host.stopWaiting()
        XCTAssertTrue(try j.hostPairings.all().isEmpty)
        try await waitUntil("guest heard the leave") {
            if case .failed = guest.phase { return true }
            return false
        }
        XCTAssertTrue(try j.guestPairings.all().isEmpty)
        XCTAssertNotNil(j.guestPhone.meeting(j.guestMeeting.id), "the guest's own meeting stays")
    }

    func testStopWaitingIsLabsOnly() async throws {
        let j = try await joinedPhones()
        let host = j.hostPhone.shared, guest = j.guestPhone.shared
        guest.dropLinkForTesting()
        try await waitUntil("host waiting") { host.phase == .waitingToSwap }
        guest.reset()
        XCTAssertTrue(host.canStopWaiting)
        UserDefaults.standard.removeObject(forKey: SharedMeetingsLab.key)
        XCTAssertFalse(host.canStopWaiting, "switch off: no button")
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
