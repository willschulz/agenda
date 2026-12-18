import CryptoKit
import Foundation
import XCTest

@testable import AgendaMeetingCore

/// Stage 3: shared meetings of three to six people, the host's device as
/// the hub. A `Room` routes messages the way the apps do (guest <-> host
/// only, a message to someone not linked is dropped) so the protocol can be
/// driven through admissions, dropped links, relaunches and removals.
final class SharedMeetingGroupTests: XCTestCase {
    let meetingID = "session-3"
    let t0 = SharedMeetingFixtures.t0

    /// The host and its guests, and what each has received.
    final class Room {
        let hostID: MeetingIdentity
        var hub: SharedMeetingHub
        var members: [String: SharedMeetingMember] = [:]
        var names: [String: String] = [:]
        var linked: Set<String> = []
        var hostGot: [SharedTranscript] = []
        var got: [String: [SharedTranscript]] = [:]
        var hostNotices: [SharedMeetingNotice] = []
        var notices: [String: [SharedMeetingNotice]] = [:]
        var hostFinished = false
        var finished: Set<String> = []
        var invite: SharedMeetingInvite
        let hostStore = MemorySharedMeetingPairingStore()
        var stores: [String: MemorySharedMeetingPairingStore] = [:]
        var spool: SharedMeetingSpool
        /// Every chunk the host relayed (to check it's passed on unchanged).
        var relayed: [SharedTranscriptChunk] = []
        private var queue: [(toHub: Bool, member: String, message: SharedMeetingMessage)] = []

        init(meetingID: String, hostName: String = "Avery", sensitivity: SharedMeetingSensitivity = .normal,
             spool: SharedMeetingSpool = MemorySharedMeetingSpool(), now: Date = Date()) throws {
            hostID = MeetingIdentity()
            self.spool = spool
            hub = try SharedMeetingHub(identity: hostID, name: hostName, meetingID: meetingID, localRef: "host-local",
                                       sensitivity: sensitivity, store: hostStore, spool: spool, now: now)
            invite = try hub.makeInvite(now: now)
        }

        @discardableResult
        func join(_ name: String, identity: MeetingIdentity = MeetingIdentity(),
                  sensitivity: SharedMeetingSensitivity? = nil, onlyFromNow: Bool = false,
                  now: Date = Date()) throws -> String {
            let store = MemorySharedMeetingPairingStore()
            let scanned = try SharedMeetingInvite(encoded: invite.encoded)
            let member = SharedMeetingMember(identity: identity, name: name, invite: scanned, localRef: "local-\(name)",
                                             sensitivity: sensitivity, store: store)
            guard case .hello(let hello) = try member.consent(now: now) else { throw MeetingTrustError.malformed("hello") }
            let pending = try hub.review(hello, now: now)
            let (welcome, result) = try hub.admit(pending, onlyFromNow: onlyFromNow, now: now)
            members[identity.id] = member
            stores[identity.id] = store
            names[identity.id] = name
            linked.insert(identity.id)
            queue.append((false, identity.id, welcome))
            fromHub(result)
            try pump()
            return identity.id
        }

        func fromHub(_ result: SharedMeetingHubResult) {
            hostGot += result.transcripts
            hostNotices += result.notices
            if result.finished { hostFinished = true }
            for out in result.outgoing {
                if case .chunk(let chunk) = out.message, chunk.senderID != hostID.id { relayed.append(chunk) }
                queue.append((false, out.to, out.message))
            }
        }

        func fromMember(_ id: String, _ result: SharedMeetingMemberResult) {
            got[id, default: []] += result.transcripts
            notices[id, default: []] += result.notices
            if result.finished { finished.insert(id) }
            for message in result.outgoing { queue.append((true, id, message)) }
        }

        /// Delivers everything queued (and what it causes) over the links
        /// that are up; messages for people not linked are dropped.
        func pump() throws {
            var steps = 0
            while !queue.isEmpty {
                steps += 1
                guard steps < 100_000 else { throw MeetingTrustError.malformed("no end") }
                let (toHub, id, message) = queue.removeFirst()
                guard linked.contains(id) else { continue }
                if toHub {
                    guard !hostFinished else { continue }
                    fromHub(try hub.receive(message, from: id))
                } else if let member = members[id] {
                    fromMember(id, try member.receive(message))
                }
            }
        }

        func drop(_ id: String) {
            linked.remove(id)
            hub.linkClosed(id)
            members[id]?.linkClosed()
        }

        /// A guest comes back: it opens the link with its status.
        func reconnect(_ id: String) throws {
            linked.insert(id)
            queue.append((true, id, try members[id]!.status()))
            try pump()
        }

        func share(_ id: String, _ transcript: SharedTranscript) throws {
            if id == hostID.id { fromHub(try hub.prepare(transcript)) } else { fromMember(id, try members[id]!.prepare(transcript)) }
            try pump()
        }
    }

    // MARK: Helpers

    private func transcript(_ owner: Int, _ name: String, id: String, delay: Double = 0) -> SharedTranscript {
        let (recording, levels) = SharedMeetingFixtures.threeVoices(owner: owner, ownerName: name, delay: delay)
        return SharedTranscript(transcript: recording, meetingID: meetingID, senderID: id, senderName: name,
                                levels: levels)
    }

    /// Big enough to need several chunks.
    private func big(_ owner: Int, _ name: String, id: String) -> SharedTranscript {
        var shared = transcript(owner, name, id: id)
        shared.levels = Data((0..<600_000).map { UInt8($0 % 90) })
        return shared
    }

    private func threePeople(now: Date = Date()) throws -> (Room, String, String) {
        let room = try Room(meetingID: meetingID, now: now)
        let blake = try room.join("Blake", now: now)
        let casey = try room.join("Casey", now: now)
        return (room, blake, casey)
    }

    // MARK: Everyone gets everyone's

    func testThreePeopleEachGetEveryoneElsesTranscript() throws {
        let (room, blake, casey) = try threePeople()
        let host = room.hostID.id
        XCTAssertEqual(room.hub.roster.members.map(\.name), ["Avery", "Blake", "Casey"])
        XCTAssertEqual(room.notices[blake], [.joined(name: "Casey")], "Blake was told Casey joined")
        XCTAssertEqual(room.hostNotices, [.joined(name: "Blake"), .joined(name: "Casey")])

        let shares = [host: transcript(0, "Avery", id: host), blake: transcript(1, "Blake", id: blake, delay: 0.4),
                      casey: transcript(2, "Casey", id: casey, delay: 0.8)]
        try room.share(blake, shares[blake]!)
        try room.share(casey, shares[casey]!)
        XCTAssertFalse(room.finished.contains(blake), "the host's transcript isn't ready yet")
        try room.share(host, shares[host]!)

        XCTAssertEqual(Set(room.hostGot.map(\.senderID)), [blake, casey])
        XCTAssertEqual(Set(room.got[blake]!.map(\.senderID)), [host, casey])
        XCTAssertEqual(Set(room.got[casey]!.map(\.senderID)), [host, blake])
        for (id, received) in room.got {
            for copy in received { XCTAssertEqual(copy, shares[copy.senderID], "\(id) got an exact copy") }
        }
        XCTAssertEqual(room.finished, [blake, casey])
        XCTAssertTrue(room.hostFinished)
        // Every pairing record and the spool are gone.
        XCTAssertEqual(try room.hostStore.all(), [])
        XCTAssertEqual(try room.stores[blake]!.all(), [])
        XCTAssertTrue((room.spool as! MemorySharedMeetingSpool).isEmpty)
        // The host relayed guests' copies unchanged: each still verifies
        // as its sender's, and is addressed to the other guest.
        XCTAssertFalse(room.relayed.isEmpty)
        for chunk in room.relayed {
            XCTAssertNotEqual(chunk.recipientID, host)
            XCTAssertTrue(chunk.verify(from: try room.members[chunk.senderID]!.identity.card()))
        }

        // Each person's Mac combines the three into one transcript naming all three.
        for (id, name) in [(blake, "Blake"), (casey, "Casey")] {
            let owner = id == blake ? 1 : 2
            let (own, levels) = SharedMeetingFixtures.threeVoices(owner: owner, ownerName: name, delay: owner == 1 ? 0.4 : 0.8)
            let inputs = [MeetingCombineInput(recordingID: "own", device: "This iPhone", startedAt: own.startedAt,
                                              words: own.words ?? [], wordSpeakers: shares[id]!.wordSpeakers,
                                              speakers: own.speakers, separated: true, levels: levels)]
                + room.got[id]!.map { $0.combineInput(device: "\($0.senderName)'s recording") }
            let combined = MeetingCombiner.combine(inputs, title: "Shared")
            XCTAssertEqual(Set(combined.speakers.map(\.label)), ["Avery", "Blake", "Casey"], name)
        }
    }

    func testEveryAdmissionStartsANewEpochAndRosterVersion() throws {
        let room = try Room(meetingID: meetingID)
        XCTAssertEqual(room.hub.currentEpoch, 1)
        let blake = try room.join("Blake")
        XCTAssertEqual(room.hub.currentEpoch, 2)
        XCTAssertEqual(room.hub.roster.version, 2)
        try room.join("Casey")
        XCTAssertEqual(room.hub.currentEpoch, 3)
        XCTAssertEqual(room.hub.roster.version, 3)
        XCTAssertEqual(room.members[blake]!.currentEpoch, 3, "Blake got the new key")
        XCTAssertEqual(room.members[blake]!.roster?.version, 3)
        // A later joiner never holds a key used before it arrived.
        let casey = room.hub.roster.members[2].id
        XCTAssertNil(room.members[casey]!.channel.ring.key(epoch: 2))
    }

    // MARK: Codes

    func testOneCodeAdmitsEachPersonOnceUpToSix() throws {
        let room = try Room(meetingID: meetingID)
        let blake = MeetingIdentity()
        try room.join("Blake", identity: blake)
        // Blake again (a fresh hello): already in.
        let again = SharedMeetingMember(identity: blake, name: "Blake", invite: room.invite, localRef: "x")
        guard case .hello(let hello) = try again.consent() else { return XCTFail() }
        XCTAssertThrowsError(try room.hub.review(hello)) { XCTAssertEqual($0 as? MeetingTrustError, .notAdmitted) }
        // The same hello can't be used twice.
        let dana = SharedMeetingMember(identity: MeetingIdentity(), name: "Dana", invite: room.invite, localRef: "y")
        guard case .hello(let danaHello) = try dana.consent() else { return XCTFail() }
        let pending = try room.hub.review(danaHello)
        _ = try room.hub.admit(pending)
        XCTAssertThrowsError(try room.hub.admit(pending))
        XCTAssertThrowsError(try room.hub.review(danaHello))
        for name in ["Eli", "Fay", "Gus"] { try room.join(name) }
        XCTAssertEqual(room.hub.roster.members.count, 6)
        XCTAssertThrowsError(try room.join("Hal"), "six at most")
        // Closing the code spends it.
        room.hub.closeInvite()
        let late = SharedMeetingMember(identity: MeetingIdentity(), name: "Ivy", invite: room.invite, localRef: "z")
        guard case .hello(let lateHello) = try late.consent() else { return XCTFail() }
        XCTAssertThrowsError(try room.hub.review(lateHello)) { XCTAssertEqual($0 as? MeetingTrustError, .expired) }
    }

    func testAnExpiredCodeOrAnotherCodesProofIsRefused() throws {
        let now = Date()
        let room = try Room(meetingID: meetingID, now: now)
        let old = room.invite
        _ = try room.hub.makeInvite(now: now)
        let guest = SharedMeetingMember(identity: MeetingIdentity(), name: "Blake", invite: old, localRef: "x")
        guard case .hello(let hello) = try guest.consent(now: now) else { return XCTFail() }
        XCTAssertThrowsError(try room.hub.review(hello, now: now)) { XCTAssertEqual($0 as? MeetingTrustError, .badSignature) }
        let fresh = try room.hub.makeInvite(now: now)
        let late = SharedMeetingMember(identity: MeetingIdentity(), name: "Casey", invite: fresh, localRef: "y")
        guard case .hello(let lateHello) = try late.consent(now: now) else { return XCTFail() }
        XCTAssertThrowsError(try room.hub.review(lateHello, now: now.addingTimeInterval(16 * 60))) {
            XCTAssertEqual($0 as? MeetingTrustError, .expired)
        }
    }

    func testAirDropCodeRecordsHowThePersonArrived() throws {
        let room = try Room(meetingID: meetingID)
        try room.join("Blake")
        room.invite = try room.hub.makeInvite(arrival: .airdrop)
        try room.join("Casey")
        XCTAssertEqual(room.hub.roster.members.map(\.arrival), [nil, .qr, .airdrop])
        XCTAssertEqual(room.hub.people().map(\.arrival), [nil, .qr, .airdrop])
        // What the code says is signed into the roster everyone sees.
        let blake = room.hub.roster.members[1].id
        XCTAssertEqual(room.members[blake]!.roster?.members.map(\.arrival), [nil, .qr, .airdrop])
    }

    // MARK: Late joiners

    func testLateJoinerGetsTheWholeMeetingByDefaultOrOnlyFromNow() throws {
        let start = t0
        let room = try Room(meetingID: meetingID, now: start)
        let host = room.hostID.id
        let blake = try room.join("Blake", now: start)
        // Casey arrives 6 s in, whole meeting (default); Dana 10 s in, only from then.
        let casey = try room.join("Casey", now: start.addingTimeInterval(6))
        let dana = try room.join("Dana", onlyFromNow: true, now: start.addingTimeInterval(10))
        XCTAssertNil(room.hub.roster.member(casey)?.from)
        XCTAssertEqual(room.hub.roster.member(dana)?.fromDate, start.addingTimeInterval(10))

        let hostShare = transcript(0, "Avery", id: host)
        let blakeShare = transcript(1, "Blake", id: blake)
        try room.share(host, hostShare)
        try room.share(blake, blakeShare)

        let caseyGot = room.got[casey]!.first { $0.senderID == host }!
        XCTAssertEqual(caseyGot, hostShare, "caught up on the whole meeting")
        let danaGot = room.got[dana]!.first { $0.senderID == host }!
        XCTAssertEqual(danaGot.startedAt, start.addingTimeInterval(10))
        XCTAssertLessThan(danaGot.words.count, hostShare.words.count)
        XCTAssertFalse(danaGot.words.isEmpty)
        XCTAssertTrue(danaGot.words.allSatisfy { $0.start >= 0 })
        let firstKept = hostShare.words.first { $0.start >= 10 }!
        XCTAssertEqual(danaGot.words.first?.text, firstKept.text)
        XCTAssertEqual(danaGot.levels.count, hostShare.levels.count - 1000)
        // Blake's copy for Dana is trimmed the same way, by Blake.
        let danaFromBlake = room.got[dana]!.first { $0.senderID == blake }!
        XCTAssertEqual(danaFromBlake.startedAt, start.addingTimeInterval(10))
        // Dana can't widen it: `from` is in the roster the host signed.
        XCTAssertEqual(room.members[dana]!.roster?.member(dana)?.from, Int64(start.addingTimeInterval(10).timeIntervalSince1970 * 1000))
    }

    func testTrimmingDropsSpeakersWithNothingLeftAndKeepsTheWholeWhenEarlier() {
        let share = transcript(0, "Avery", id: "a")
        XCTAssertEqual(share.trimmed(from: nil), share)
        XCTAssertEqual(share.trimmed(from: share.startedAt.addingTimeInterval(-5)), share)
        let late = share.trimmed(from: share.startedAt.addingTimeInterval(share.durationSeconds + 1))
        XCTAssertTrue(late.words.isEmpty)
        XCTAssertTrue(late.speakers.isEmpty)
        XCTAssertEqual(late.durationSeconds, 0)
    }

    // MARK: Sensitivity

    func testAJoinerCanMakeTheMeetingStricterNeverLess() throws {
        let room = try Room(meetingID: meetingID)
        let blake = try room.join("Blake")
        XCTAssertEqual(room.hub.roster.sensitivity, .normal)
        let casey = try room.join("Casey", sensitivity: .sensitive)
        XCTAssertEqual(room.hub.roster.sensitivity, .sensitive)
        XCTAssertTrue(room.hostNotices.contains(.raisedSensitivity))
        XCTAssertTrue(room.notices[blake]!.contains(.raisedSensitivity))
        try room.share(blake, transcript(1, "Blake", id: blake))
        XCTAssertEqual(room.got[casey]?.first?.sensitivity, .sensitive, "every copy is marked")

        // An invite made now is Sensitive, and a joiner can't agree to less.
        let invite = try room.hub.makeInvite()
        XCTAssertEqual(invite.sensitivity, .sensitive)
        let less = SharedMeetingMember(identity: MeetingIdentity(), name: "Dana", invite: invite, localRef: "d",
                                       sensitivity: .normal)
        XCTAssertEqual(less.sensitivity, .sensitive)

        // A roster that lowers it is refused by members.
        let lowered = try SharedMeetingRoster(
            meetingID: meetingID, version: room.hub.roster.version + 1, epoch: room.hub.roster.epoch,
            sensitivity: .normal, members: room.hub.roster.members.map {
                .init(consent: $0.consent, arrival: $0.arrival, from: $0.from)
            }, gone: [], empty: [], host: room.hostID)
        XCTAssertThrowsError(try room.members[blake]!.receive(.update(.init(roster: lowered, envelope: nil))))
    }

    // MARK: The roster

    func testRosterMustBeTheHostsAndCarryEachMembersOwnConsent() throws {
        let (room, blake, _) = try threePeople()
        let roster = room.hub.roster
        XCTAssertNoThrow(try roster.verify(host: room.hostID.card(), meetingID: meetingID))
        // Someone else signing it.
        let mallory = MeetingIdentity()
        XCTAssertThrowsError(try roster.verify(host: mallory.card(), meetingID: meetingID)) {
            XCTAssertEqual($0 as? MeetingTrustError, .wrongHost)
        }
        // The host can't add a member who didn't consent: a consent signed
        // by someone else's key under a new member's card fails.
        let fake = MeetingIdentity()
        let forged = try SharedMeetingConsent(meetingID: meetingID, identity: room.hostID, name: "Zed", role: "guest")
        let swapped = SharedMeetingConsent(meetingID: forged.meetingID, participant: try fake.card(), name: forged.name,
                                           role: forged.role, sensitivity: forged.sensitivity, terms: forged.terms,
                                           consentedAt: forged.consentedAt, signature: forged.signature)
        let padded = try SharedMeetingRoster(
            meetingID: meetingID, version: roster.version + 1, epoch: roster.epoch, sensitivity: roster.sensitivity,
            members: roster.members + [.init(consent: swapped, arrival: .qr, from: nil)], gone: [], empty: [],
            host: room.hostID)
        XCTAssertThrowsError(try padded.verify(host: room.hostID.card(), meetingID: meetingID)) {
            XCTAssertEqual($0 as? MeetingTrustError, .consentRequired)
        }
        XCTAssertThrowsError(try room.members[blake]!.receive(.update(.init(roster: padded, envelope: nil))))
        // An older roster is ignored.
        let before = room.members[blake]!.roster
        _ = try room.members[blake]!.receive(.update(.init(roster: roster, envelope: nil)))
        XCTAssertEqual(room.members[blake]!.roster, before)
    }

    // MARK: Sealing

    func testACopyOnlyOpensForItsRecipientAndCantBeAltered() throws {
        let (room, blake, casey) = try threePeople()
        room.drop(casey)
        try room.share(blake, transcript(1, "Blake", id: blake))
        let spooled = room.spool.chunks(sender: blake, recipient: casey)
        XCTAssertFalse(spooled.isEmpty, "kept for Casey while away")
        let chunk = spooled[0]
        // Addressed to Casey: the host can't open it, and Blake's own
        // channel refuses it too.
        XCTAssertThrowsError(try room.hub.channel.open(chunk, from: room.members[blake]!.identity.card())) {
            XCTAssertEqual($0 as? MeetingTrustError, .wrongRecipient)
        }
        // Re-addressing or altering it breaks the sender's signature.
        let redirected = SharedTranscriptChunk(
            meetingID: chunk.meetingID, epoch: chunk.epoch, senderID: chunk.senderID, recipientID: room.hostID.id,
            seq: chunk.seq, transfer: chunk.transfer, index: chunk.index, count: chunk.count, sealed: chunk.sealed,
            signature: chunk.signature)
        XCTAssertThrowsError(try room.hub.channel.open(redirected, from: room.members[blake]!.identity.card())) {
            XCTAssertEqual($0 as? MeetingTrustError, .badSignature)
        }
        var flipped = chunk.sealed
        flipped[flipped.count - 1] ^= 1
        let altered = SharedTranscriptChunk(
            meetingID: chunk.meetingID, epoch: chunk.epoch, senderID: chunk.senderID, recipientID: chunk.recipientID,
            seq: chunk.seq, transfer: chunk.transfer, index: chunk.index, count: chunk.count, sealed: flipped,
            signature: chunk.signature)
        XCTAssertThrowsError(try room.members[casey]!.receive(.chunk(altered)))
        // The host refuses to relay an altered copy.
        XCTAssertThrowsError(try room.hub.receive(.chunk(altered), from: blake))
        // Claiming to be someone else on Blake's link is refused.
        XCTAssertThrowsError(try room.hub.receive(.chunk(chunk), from: casey))
    }

    func testReplaysAreRefusedAndDuplicatesIgnored() throws {
        let (room, blake, _) = try threePeople()
        let host = room.hostID.id
        let member = room.members[blake]!
        let copy = try room.hub.channel.seal(transcript(0, "Avery", id: host), for: blake)
        XCTAssertNotNil(try member.channel.open(copy[0], from: room.hostID.card()))
        // The same transcript again (an old transfer) is refused.
        XCTAssertThrowsError(try member.channel.open(copy[0], from: room.hostID.card())) {
            XCTAssertEqual($0 as? MeetingTrustError, .replayed(copy[0].seq))
        }
        // Several pieces: a duplicate piece is ignored, a gap can be filled.
        let parts = try room.hub.channel.seal(big(0, "Avery", id: host), for: blake)
        XCTAssertGreaterThan(parts.count, 2)
        XCTAssertNil(try member.channel.open(parts[1], from: room.hostID.card()))
        XCTAssertNil(try member.channel.open(parts[1], from: room.hostID.card()))
        XCTAssertNil(try member.channel.open(parts[0], from: room.hostID.card()), "gap filled")
        var done: SharedTranscript?
        for part in parts.dropFirst(2) { done = try member.channel.open(part, from: room.hostID.card()) ?? done }
        XCTAssertNotNil(done)
    }

    // MARK: Links dropping, relaunching

    func testDroppedLinksAndARelaunchedHostFinishWithOnlyWhatIsMissing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("spool-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let room = try Room(meetingID: meetingID, spool: FileSharedMeetingSpool(folder: folder))
        let host = room.hostID.id
        let blake = try room.join("Blake")
        let casey = try room.join("Casey")
        // Casey walks out; Blake's big transcript is sent, half of it
        // before Blake's link drops too.
        room.drop(casey)
        let blakeShare = big(1, "Blake", id: blake)
        let result = try room.members[blake]!.prepare(blakeShare)
        let chunks = result.outgoing.compactMap { m -> SharedTranscriptChunk? in
            if case .chunk(let c) = m { return c } else { return nil }
        }
        // Part of Casey's copy, whatever order the recipients go out in
        // (by id, and ids are random).
        let forCasey = chunks.filter { $0.recipientID == casey }
        XCTAssertGreaterThan(forCasey.count, 2)
        for chunk in forCasey.prefix(2) { room.fromHub(try room.hub.receive(.chunk(chunk), from: blake)) }
        room.drop(blake)
        try room.pump()

        // The host's app quits and comes back: the pairing and the spool
        // (on disk) are picked up again.
        let stored = try XCTUnwrap(try room.hostStore.pairing(meetingID: meetingID))
        room.spool = FileSharedMeetingSpool(folder: folder)
        room.hub = try SharedMeetingHub(restoring: stored, identity: room.hostID, store: room.hostStore, spool: room.spool)
        XCTAssertEqual(room.hub.roster.members.count, 3)
        let heldBefore = room.spool.chunks(sender: blake, recipient: casey).count
        XCTAssertGreaterThan(heldBefore, 0, "the half Blake sent for Casey survived the relaunch")

        // Blake comes back and sends only what the host lacks.
        var sentAgain = 0
        let blakeStatus = try room.members[blake]!.status()
        room.linked.insert(blake)
        let answer = try room.hub.receive(blakeStatus, from: nil)
        XCTAssertEqual(answer.linkMember, blake)
        room.fromHub(answer)
        try room.pump()
        sentAgain = room.spool.chunks(sender: blake, recipient: casey).count - heldBefore
        XCTAssertGreaterThan(sentAgain, 0)
        XCTAssertTrue(room.spool.isComplete(sender: blake, recipient: casey))

        // The host shares; Casey returns and catches up on both.
        try room.share(host, transcript(0, "Avery", id: host))
        try room.reconnect(casey)
        try room.share(casey, transcript(2, "Casey", id: casey))
        XCTAssertEqual(Set(room.got[casey]!.map(\.senderID)), [host, blake])
        XCTAssertEqual(room.got[casey]!.first { $0.senderID == blake }, blakeShare)
        XCTAssertEqual(Set(room.got[blake]!.map(\.senderID)), [host, casey])
        XCTAssertTrue(room.hostFinished)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        XCTAssertEqual(left, [], "nothing left in the spool")
    }

    func testAGuestRelaunchesThenFinishes() throws {
        let (room, blake, casey) = try threePeople()
        let host = room.hostID.id
        try room.share(host, transcript(0, "Avery", id: host))
        room.drop(blake)
        // Blake's app quits; the pairing comes back from its store.
        let stored = try XCTUnwrap(try room.stores[blake]!.pairing(meetingID: meetingID))
        XCTAssertEqual(stored.received, [host])
        let identity = room.members[blake]!.identity
        room.members[blake] = try SharedMeetingMember(restoring: stored, identity: identity, store: room.stores[blake]!)
        try room.reconnect(blake)
        try room.share(blake, transcript(1, "Blake", id: blake))
        try room.share(casey, transcript(2, "Casey", id: casey))
        XCTAssertEqual(Set(room.got[blake]!.map(\.senderID)), [host, casey])
        XCTAssertEqual(room.got[blake]!.filter { $0.senderID == host }.count, 1, "never taken twice")
        XCTAssertTrue(room.hostFinished)
    }

    func testAGuestThatMissedAKeyChangeGetsItOnReconnect() throws {
        let room = try Room(meetingID: meetingID)
        let blake = try room.join("Blake")
        room.drop(blake)
        let casey = try room.join("Casey")
        XCTAssertEqual(room.members[blake]!.currentEpoch, 2, "away during Casey's admission")
        XCTAssertEqual(room.hub.pairing.listeningEpochs, [3, 2], "the host listens on Blake's old epoch too")
        try room.reconnect(blake)
        XCTAssertEqual(room.members[blake]!.currentEpoch, 3)
        XCTAssertEqual(room.members[blake]!.roster?.members.map(\.id).contains(casey), true)
        XCTAssertEqual(room.notices[blake]?.contains(.joined(name: "Casey")), true)
        XCTAssertEqual(room.hub.pairing.listeningEpochs, [3])
    }

    // MARK: Leaving, removal

    func testRemovingSomeoneChangesTheKeyAndDropsTheirUndeliveredCopies() throws {
        let (room, blake, casey) = try threePeople()
        let host = room.hostID.id
        room.drop(casey)
        try room.share(blake, transcript(1, "Blake", id: blake))
        XCTAssertFalse(room.spool.chunks(sender: blake, recipient: casey).isEmpty)
        let epoch = room.hub.currentEpoch

        // The host removes Casey while Casey is away.
        room.fromHub(try room.hub.remove(casey))
        try room.pump()
        XCTAssertEqual(room.hub.currentEpoch, epoch + 1)
        XCTAssertTrue(room.spool.chunks(sender: blake, recipient: casey).isEmpty, "undelivered copy dropped")
        XCTAssertEqual(room.hub.roster.gone, [casey])
        XCTAssertEqual(room.hostNotices.last, .removed(name: "Casey"))
        XCTAssertEqual(room.notices[blake]?.last, .stopped(name: "Casey"))
        XCTAssertNil(room.members[casey]!.channel.ring.key(epoch: epoch + 1), "Casey never gets the new key")

        // Casey comes back: told it was removed, gets nothing.
        try room.reconnect(casey)
        XCTAssertEqual(room.members[casey]!.state, .removed)
        XCTAssertEqual(room.notices[casey]?.last, .youWereRemoved)
        XCTAssertEqual(room.got[casey] ?? [], [])
        XCTAssertEqual(try room.stores[casey]!.all(), [], "Casey's pairing wiped")

        // The others finish without waiting for Casey.
        try room.share(host, transcript(0, "Avery", id: host))
        XCTAssertEqual(room.got[blake]?.map(\.senderID), [host])
        XCTAssertTrue(room.finished.contains(blake))
        XCTAssertTrue(room.hostFinished)
    }

    func testRemovingSomeoneLinkedTellsThemAtOnce() throws {
        let (room, blake, casey) = try threePeople()
        room.fromHub(try room.hub.remove(casey))
        try room.pump()
        XCTAssertEqual(room.members[casey]!.state, .removed)
        XCTAssertEqual(room.notices[casey]?.last, .youWereRemoved)
        XCTAssertEqual(room.members[blake]!.roster?.members.count, 2)
        // A removed person can't come back with the same code.
        let again = SharedMeetingMember(identity: room.members[casey]!.identity, name: "Casey",
                                        invite: room.invite, localRef: "c2")
        guard case .hello(let hello) = try again.consent() else { return XCTFail() }
        XCTAssertThrowsError(try room.hub.review(hello)) { XCTAssertEqual($0 as? MeetingTrustError, .notAdmitted) }
    }

    func testStoppingSharingIsLikeRemovalButFinishingDoesNotChangeTheKey() throws {
        let (room, blake, casey) = try threePeople()
        let host = room.hostID.id
        let epoch = room.hub.currentEpoch
        // Casey stops sharing.
        room.fromMember(casey, SharedMeetingMemberResult(outgoing: [try room.members[casey]!.leave()]))
        try room.pump()
        XCTAssertEqual(room.hub.currentEpoch, epoch + 1)
        XCTAssertEqual(room.hostNotices.last, .stopped(name: "Casey"))
        XCTAssertEqual(room.notices[blake]?.last, .stopped(name: "Casey"))
        // Blake finishing (done) doesn't change the key.
        try room.share(host, transcript(0, "Avery", id: host))
        try room.share(blake, transcript(1, "Blake", id: blake))
        XCTAssertTrue(room.finished.contains(blake))
        XCTAssertEqual(room.hub.currentEpoch, epoch + 1)
    }

    func testSomeoneWithNothingToSendDoesNotHoldUpTheOthers() throws {
        let (room, blake, casey) = try threePeople()
        let host = room.hostID.id
        room.fromMember(casey, try room.members[casey]!.markEmpty())
        try room.pump()
        XCTAssertEqual(room.hub.roster.empty, [casey])
        try room.share(host, transcript(0, "Avery", id: host))
        try room.share(blake, transcript(1, "Blake", id: blake))
        XCTAssertEqual(Set(room.got[casey]!.map(\.senderID)), [host, blake], "they still receive")
        XCTAssertEqual(room.got[blake]!.map(\.senderID), [host])
        XCTAssertEqual(room.finished, [blake, casey])
        XCTAssertTrue(room.hostFinished)
    }

    func testEndingForEveryoneTellsLinkedGuestsAndWipesTheHost() throws {
        let (room, blake, casey) = try threePeople()
        room.drop(casey)
        room.fromHub(try room.hub.endForEveryone())
        XCTAssertTrue(room.hostFinished)
        try room.pump()
        XCTAssertEqual(room.members[blake]!.state, .ended)
        XCTAssertEqual(room.members[casey]!.state, .joined, "learns when its wait runs out")
        XCTAssertEqual(try room.hostStore.all(), [])
    }

    // MARK: Six

    func testSixPeople() throws {
        let room = try Room(meetingID: meetingID)
        var ids = [room.hostID.id]
        for name in ["Blake", "Casey", "Dana", "Eli", "Fay"] { ids.append(try room.join(name)) }
        for (index, id) in ids.enumerated() {
            try room.share(id, transcript(index % 3, room.names[id] ?? "Avery", id: id))
        }
        XCTAssertEqual(room.hostGot.count, 5)
        for id in ids.dropFirst() { XCTAssertEqual(room.got[id]?.count, 5, room.names[id]!) }
        XCTAssertEqual(room.finished.count, 5)
        XCTAssertTrue(room.hostFinished)
    }

    // MARK: Formats

    func testFormatsArePinned() throws {
        let (room, blake, _) = try threePeople()
        XCTAssertTrue(room.invite.encoded.hasPrefix("AGJN2."))
        XCTAssertLessThan(room.invite.encoded.count, 1024)
        XCTAssertEqual(room.hub.pairing.format, "agenda-shared-pairing-2")
        XCTAssertEqual(SharedTranscriptChunk.currentFormat, "AGTX2")
        XCTAssertEqual(SharedMeetingConsent.currentTerms, "transcripts-only-v2")
        let share = transcript(1, "Blake", id: blake)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(share)) as! [String: Any]
        XCTAssertEqual(Set(json.keys), ["format", "meetingID", "senderID", "senderName", "startedAt", "durationSeconds",
                                        "words", "wordSpeakers", "speakers", "separated", "levels", "levelRate",
                                        "sensitivity"])
        // The stored pairing round-trips and holds no transcript.
        let data = try JSONEncoder().encode(room.members[blake]!.pairing!)
        XCTAssertEqual(try JSONDecoder().decode(SharedMeetingPairing.self, from: data), room.members[blake]!.pairing!)
        XCTAssertLessThan(data.count, 12_000)
        XCTAssertNil(String(decoding: data, as: UTF8.self).range(of: "survey"))
        // Older codes say so.
        let old = "AGJN1." + room.invite.encoded.dropFirst(6)
        XCTAssertThrowsError(try SharedMeetingInvite(encoded: String(old))) {
            XCTAssertEqual($0 as? MeetingTrustError, .unsupportedVersion("AGJN1"))
        }
    }

    func testExpiredOrForeignPairingIsRefused() throws {
        let now = Date()
        let room = try Room(meetingID: meetingID, now: now)
        let blake = try room.join("Blake", now: now)
        let pairing = try XCTUnwrap(room.members[blake]!.pairing)
        XCTAssertThrowsError(try SharedMeetingMember(restoring: pairing, identity: MeetingIdentity())) {
            XCTAssertEqual($0 as? MeetingTrustError, .wrongRecipient)
        }
        XCTAssertThrowsError(try SharedMeetingHub(restoring: pairing, identity: room.members[blake]!.identity)) {
            XCTAssertEqual($0 as? MeetingTrustError, .wrongHost)
        }
        let store = room.stores[blake]!
        XCTAssertThrowsError(try SharedMeetingMember(restoring: pairing, identity: room.members[blake]!.identity,
                                                     store: store, now: now.addingTimeInterval(25 * 3600))) {
            XCTAssertEqual($0 as? MeetingTrustError, .expired)
        }
        XCTAssertEqual(try store.all(), [], "an expired record is wiped")
    }

    func testKeychainStoreRefusesWithoutAKeychainOrRoundTrips() throws {
        // `swift test` can't use the Data Protection keychain: the store
        // says so instead of falling back to the login keychain.
        let store = KeychainSharedMeetingPairingStore()
        guard store.probe() == .ok else { return }
        let room = try Room(meetingID: meetingID)
        try store.save(room.hub.pairing)
        XCTAssertEqual(try store.pairing(meetingID: meetingID), room.hub.pairing)
        try store.delete(meetingID: meetingID)
    }
}
