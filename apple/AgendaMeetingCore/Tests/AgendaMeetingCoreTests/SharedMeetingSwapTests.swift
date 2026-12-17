import CryptoKit
import Foundation
import XCTest

@testable import AgendaMeetingCore

/// Stage 2, without a network: two phones that joined finish the swap over
/// several links (a dropped link, a relaunch), resending only what's
/// missing, and every refusal (replays, after leaving, an expired pairing).
final class SharedMeetingSwapTests: XCTestCase {
    private let hostID = MeetingIdentity()
    private let guestID = MeetingIdentity()
    private let meetingID = "session-swap"

    private struct Pair {
        let host: SharedMeetingSwap
        let guest: SharedMeetingSwap
        let hostStore: MemorySharedMeetingPairingStore
        let guestStore: MemorySharedMeetingPairingStore
    }

    /// Joined over the stage-1 handshake, then each side's pairing.
    private func joined(now: Date = Date()) throws -> Pair {
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery", now: now)
        let host = try SharedMeetingHost(identity: hostID, name: "Avery", invite: invite)
        let guest = SharedMeetingGuest(identity: guestID, name: "Blake", invite: try SharedMeetingInvite(encoded: invite.encoded))
        guard case .hello(let hello) = try guest.consent(now: now) else { throw MeetingTrustError.malformed("hello") }
        guard case .welcome(let welcome) = try host.admit(try host.review(hello, now: now), now: now) else {
            throw MeetingTrustError.malformed("welcome")
        }
        try guest.receive(welcome)
        let hostStore = MemorySharedMeetingPairingStore(), guestStore = MemorySharedMeetingPairingStore()
        let hostPairing = try host.pairing(with: guestID.id, localRef: "host-local", now: now)
        let guestPairing = try guest.pairing(localRef: "guest-local", now: now)
        XCTAssertEqual(hostPairing.peerName, "Blake")
        XCTAssertEqual(guestPairing.peerName, "Avery")
        XCTAssertEqual(hostPairing.serviceName, guestPairing.serviceName, "both derive the same reconnect name")
        XCTAssertNotEqual(hostPairing.serviceName, invite.serviceName)
        XCTAssertEqual(hostPairing.resumeKey.withUnsafeBytes { Data($0) }, guestPairing.resumeKey.withUnsafeBytes { Data($0) })
        XCTAssertNotEqual(hostPairing.resumeKey.withUnsafeBytes { Data($0) }, invite.linkKey.withUnsafeBytes { Data($0) })
        return Pair(host: try SharedMeetingSwap(pairing: hostPairing, identity: hostID, store: hostStore, now: now),
                    guest: try SharedMeetingSwap(pairing: guestPairing, identity: guestID, store: guestStore, now: now),
                    hostStore: hostStore, guestStore: guestStore)
    }

    /// A transcript big enough to need several chunks (a long level
    /// envelope).
    private func big(by identity: MeetingIdentity, owner: Int, name: String) -> SharedTranscript {
        let (transcript, _) = SharedMeetingFixtures.recording(owner: owner, ownerName: name)
        return SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: identity.id, senderName: name,
                                levels: (0..<600_000).map { Float(-($0 % 90)) })
    }

    private func status(_ swap: SharedMeetingSwap) throws -> SharedMeetingMessage.Resume {
        guard case .resume(let status) = try swap.status() else { throw MeetingTrustError.malformed("status") }
        return status
    }

    private func chunks(_ messages: [SharedMeetingMessage]) -> [SharedTranscriptChunk] {
        messages.compactMap { if case .chunk(let c) = $0 { return c } else { return nil } }
    }

    /// Delivers `messages` (chunks) to `to`; returns the transcript if one completed.
    private func deliver(_ messages: [SharedMeetingMessage], to: SharedMeetingSwap) throws -> SharedTranscript? {
        var done: SharedTranscript?
        for chunk in chunks(messages) { if let t = try to.receive(chunk) { done = t } }
        return done
    }

    func testDropMidExchangeThenResumeSendsOnlyWhatIsMissing() throws {
        let pair = try joined()
        let hostShare = big(by: hostID, owner: 0, name: "Avery")
        let guestShare = big(by: guestID, owner: 1, name: "Blake")

        // Link 1: statuses, then the host's transcript is ready; only two
        // of its pieces cross before the link drops.
        XCTAssertTrue(try pair.host.receive(try status(pair.guest)).isEmpty, "nothing ready yet")
        XCTAssertTrue(try pair.guest.receive(try status(pair.host)).isEmpty)
        let first = try pair.host.prepare(hostShare)
        XCTAssertGreaterThanOrEqual(first.count, 4)
        XCTAssertNil(try deliver(Array(first.prefix(2)), to: pair.guest))
        pair.host.linkClosed()
        pair.guest.linkClosed()

        // Link 2: the guest says which pieces it holds; the host sends the rest only.
        let guestStatus = try status(pair.guest)
        XCTAssertFalse(guestStatus.complete)
        XCTAssertEqual(guestStatus.pieces, [0, 1])
        let rest = try pair.host.receive(guestStatus)
        XCTAssertEqual(chunks(rest).map(\.index), Array(2..<UInt32(first.count)))
        XCTAssertTrue(pair.host.pending().isEmpty, "nothing sent twice on one link")
        XCTAssertEqual(try deliver(rest, to: pair.guest), hostShare)
        XCTAssertTrue(pair.guest.pairing.received)
        XCTAssertFalse(pair.host.pairing.delivered)
        XCTAssertTrue(try pair.host.receive(try status(pair.guest)).isEmpty)
        XCTAssertTrue(pair.host.pairing.delivered, "a complete status is the receipt")

        // The guest's transcript the other way, on the same link.
        XCTAssertTrue(try pair.guest.receive(try status(pair.host)).isEmpty)
        XCTAssertEqual(try deliver(try pair.guest.prepare(guestShare), to: pair.host), guestShare)
        _ = try pair.guest.receive(try status(pair.host))
        XCTAssertTrue(pair.host.pairing.isDone)
        XCTAssertTrue(pair.guest.pairing.isDone)

        // Done: the guest leaves; both pairings are wiped.
        guard case .leave(let leave) = try pair.guest.leave() else { return XCTFail() }
        try pair.host.receive(leave)
        XCTAssertTrue(try pair.hostStore.all().isEmpty)
        XCTAssertTrue(try pair.guestStore.all().isEmpty)
        XCTAssertTrue(pair.host.outbox.isEmpty)
    }

    func testRelaunchThenResume() throws {
        let pair = try joined()
        let hostShare = big(by: hostID, owner: 0, name: "Avery")
        _ = try pair.host.receive(try status(pair.guest))
        let first = try pair.host.prepare(hostShare)
        XCTAssertNil(try deliver(Array(first.prefix(2)), to: pair.guest))

        // The guest's app is relaunched: its pairing comes back from the
        // store; the pieces it held in memory are gone.
        let storedGuest = try XCTUnwrap(try pair.guestStore.pairing(meetingID: meetingID))
        let guest2 = try SharedMeetingSwap(pairing: storedGuest, identity: guestID, store: pair.guestStore)
        pair.host.linkClosed()
        let fresh = try status(guest2)
        XCTAssertTrue(fresh.pieces.isEmpty)
        let all = try pair.host.receive(fresh)
        XCTAssertEqual(all.count, first.count, "everything again, same chunks")
        XCTAssertEqual(try deliver(all, to: guest2), hostShare)

        // Now the host is relaunched before learning it was delivered: it
        // reseals with sequence numbers that keep rising.
        let storedHost = try XCTUnwrap(try pair.hostStore.pairing(meetingID: meetingID))
        XCTAssertEqual(storedHost.nextSeq, UInt64(first.count) + 1)
        let host2 = try SharedMeetingSwap(pairing: storedHost, identity: hostID, store: pair.hostStore)
        XCTAssertTrue(try host2.receive(try status(guest2)).isEmpty, "complete: nothing resent")
        XCTAssertTrue(host2.pairing.delivered)
        XCTAssertTrue(try host2.prepare(hostShare).isEmpty, "never resealed once delivered")

        // The guest relaunched again after receiving: the transcript isn't
        // taken twice.
        let guest3 = try SharedMeetingSwap(pairing: try XCTUnwrap(try pair.guestStore.pairing(meetingID: meetingID)),
                                           identity: guestID, store: pair.guestStore)
        XCTAssertTrue(guest3.pairing.received)
        XCTAssertThrowsError(try guest3.receive(chunks(first)[0])) {
            XCTAssertEqual($0 as? MeetingTrustError, .replayed(1))
        }
    }

    func testSenderRelaunchReseals() throws {
        let pair = try joined()
        let hostShare = big(by: hostID, owner: 0, name: "Avery")
        _ = try pair.host.receive(try status(pair.guest))
        let first = chunks(try pair.host.prepare(hostShare))
        XCTAssertNil(try deliver(first.prefix(2).map { .chunk($0) }, to: pair.guest))

        // The host relaunches (outbox gone) and reseals: a new transfer with
        // later sequence numbers, which the guest takes in full.
        let host2 = try SharedMeetingSwap(pairing: try XCTUnwrap(try pair.hostStore.pairing(meetingID: meetingID)),
                                          identity: hostID, store: pair.hostStore)
        XCTAssertTrue(try host2.receive(try status(pair.guest)).isEmpty)
        let again = chunks(try host2.prepare(hostShare))
        XCTAssertEqual(again.count, first.count)
        XCTAssertNotEqual(again[0].transfer, first[0].transfer)
        XCTAssertGreaterThan(again[0].seq, first.last!.seq)
        XCTAssertEqual(try deliver(again.map { .chunk($0) }, to: pair.guest), hostShare)
    }

    func testDuplicatesAndReplaysAreRefused() throws {
        let pair = try joined()
        let hostShare = big(by: hostID, owner: 0, name: "Avery")
        _ = try pair.host.receive(try status(pair.guest))
        let all = chunks(try pair.host.prepare(hostShare))
        XCTAssertNil(try pair.guest.receive(all[0]))
        XCTAssertThrowsError(try pair.guest.receive(all[0])) {
            XCTAssertEqual($0 as? MeetingTrustError, .replayed(all[0].seq))
        }
        for chunk in all.dropFirst() { _ = try pair.guest.receive(chunk) }
        XCTAssertTrue(pair.guest.pairing.received)
        XCTAssertThrowsError(try pair.guest.receive(all.last!)) {
            XCTAssertEqual($0 as? MeetingTrustError, .replayed(all.last!.seq))
        }

        // Statuses: from the wrong person, tampered, or for another epoch.
        let good = try status(pair.guest)
        XCTAssertThrowsError(try pair.guest.receive(good)) { XCTAssertEqual($0 as? MeetingTrustError, .notAdmitted) }
        let tampered = SharedMeetingMessage.Resume(
            meetingID: good.meetingID, participantID: good.participantID, epoch: good.epoch, complete: false,
            transfer: good.transfer, pieces: good.pieces, signature: good.signature)
        XCTAssertThrowsError(try pair.host.receive(tampered)) { XCTAssertEqual($0 as? MeetingTrustError, .badSignature) }
        XCTAssertFalse(pair.host.pairing.delivered)
        let fields = SharedMeetingMessage.Resume.fields(meetingID: meetingID, participantID: guestID.id, epoch: 2,
                                                        complete: true, transfer: "", pieces: [])
        let otherEpoch = SharedMeetingMessage.Resume(
            meetingID: meetingID, participantID: guestID.id, epoch: 2, complete: true, transfer: "", pieces: [],
            signature: try guestID.sign(purpose: .resume, fields: fields))
        XCTAssertThrowsError(try pair.host.receive(otherEpoch)) {
            XCTAssertEqual($0 as? MeetingTrustError, .staleEpoch(current: 1, offered: 2))
        }
        // A status signature never passes as another purpose's.
        XCTAssertFalse(MeetingTrust.verify(signature: good.signature, purpose: .leave, fields: good.fields,
                                           signingKey: try guestID.card().signingKey))
    }

    func testChunksForARevokedEpochAreRefused() throws {
        let pair = try joined()
        // A chunk sealed under epoch 2 (as after a rekey the guest never got).
        let grant = MeetingKeyGrant(meetingID: meetingID, epoch: 2, key: SymmetricKey(size: .bits256))
        let chunk = try SharedTranscriptChunk.seal(piece: Data("x".utf8), grant: grant, sender: hostID, seq: 9,
                                                   transfer: "t", index: 0, count: 1)
        XCTAssertThrowsError(try pair.guest.receive(chunk)) {
            XCTAssertEqual($0 as? MeetingTrustError, .staleEpoch(current: 1, offered: 2))
        }
    }

    func testNothingAfterLeaving() throws {
        let pair = try joined()
        let guestShare = big(by: guestID, owner: 1, name: "Blake")
        let hostShare = big(by: hostID, owner: 0, name: "Avery")
        _ = try pair.guest.receive(try status(pair.host))
        let theirs = chunks(try pair.guest.prepare(guestShare))
        _ = try pair.host.receive(try status(pair.guest))
        let mine = chunks(try pair.host.prepare(hostShare))

        // The guest stops sharing midway.
        guard case .leave(let leave) = try pair.guest.leave() else { return XCTFail() }
        XCTAssertTrue(try pair.guestStore.all().isEmpty, "wiped on leaving")
        XCTAssertThrowsError(try pair.guest.receive(mine[0])) { XCTAssertEqual($0 as? MeetingTrustError, .left) }
        XCTAssertThrowsError(try pair.guest.status()) { XCTAssertEqual($0 as? MeetingTrustError, .left) }

        // A forged leave (signed by the host itself) isn't taken.
        let forged = SharedMeetingMessage.Leave(
            meetingID: meetingID, participantID: guestID.id,
            signature: try hostID.sign(purpose: .leave, fields: SharedMeetingMessage.Leave.fields(
                meetingID: meetingID, participantID: guestID.id)))
        XCTAssertThrowsError(try pair.host.receive(forged)) { XCTAssertEqual($0 as? MeetingTrustError, .badSignature) }

        try pair.host.receive(leave)
        XCTAssertTrue(try pair.hostStore.all().isEmpty, "wiped when the other leaves")
        XCTAssertThrowsError(try pair.host.receive(theirs[0])) { XCTAssertEqual($0 as? MeetingTrustError, .left) }
        XCTAssertThrowsError(try pair.host.prepare(hostShare)) { XCTAssertEqual($0 as? MeetingTrustError, .left) }
    }

    func testExpiredPairingIsRefusedAndWiped() throws {
        let then = Date().addingTimeInterval(-(SharedMeetingPairing.lifetime + 60))
        let pair = try joined(now: then)
        let stored = try XCTUnwrap(try pair.guestStore.pairing(meetingID: meetingID))
        XCTAssertTrue(stored.isExpired())
        XCTAssertThrowsError(try SharedMeetingSwap(pairing: stored, identity: guestID, store: pair.guestStore)) {
            XCTAssertEqual($0 as? MeetingTrustError, .expired)
        }
        XCTAssertTrue(try pair.guestStore.all().isEmpty)

        // One already in use stops when its time runs out.
        XCTAssertThrowsError(try pair.host.receive(try status(pair.guest), now: Date())) {
            XCTAssertEqual($0 as? MeetingTrustError, .expired)
        }
        XCTAssertTrue(try pair.hostStore.all().isEmpty)

        // purgeExpired drops old records, keeps current ones.
        let store = MemorySharedMeetingPairingStore()
        try store.save(stored)
        XCTAssertTrue(store.purgeExpired().isEmpty)
        XCTAssertTrue(try store.all().isEmpty)
        try store.save(try joined().host.pairing)
        XCTAssertEqual(store.purgeExpired().map(\.localRef), ["host-local"])
    }

    func testPairingIsBoundToItsIdentity() throws {
        let pair = try joined()
        XCTAssertThrowsError(try SharedMeetingSwap(pairing: pair.guest.pairing, identity: hostID)) {
            XCTAssertEqual($0 as? MeetingTrustError, .wrongRecipient)
        }
        // The stored form round-trips, key included, and holds no transcript.
        let data = try JSONEncoder().encode(pair.guest.pairing)
        XCTAssertEqual(try JSONDecoder().decode(SharedMeetingPairing.self, from: data), pair.guest.pairing)
        XCTAssertLessThan(data.count, 2048)
    }

    func testKeychainStoreRefusesWithoutAKeychainOrRoundTrips() throws {
        // `swift test` can't use the Data Protection keychain: the store
        // says so instead of falling back to the login keychain.
        let store = KeychainSharedMeetingPairingStore()
        guard store.probe() == .ok else { return }
        let pair = try joined()
        try store.save(pair.guest.pairing)
        XCTAssertEqual(try store.pairing(meetingID: meetingID), pair.guest.pairing)
        try store.delete(meetingID: meetingID)
        XCTAssertNil(try store.pairing(meetingID: meetingID))
    }
}
