import CryptoKit
import Foundation
import XCTest

@testable import AgendaMeetingCore

/// The shared-meeting protocol without a network: QR invite, consent,
/// handshake, sealed transcripts, and every refusal.
final class SharedMeetingSessionTests: XCTestCase {
    private let hostID = MeetingIdentity()
    private let guestID = MeetingIdentity()
    private let meetingID = "session-1"

    private func setUp(now: Date = Date()) throws -> (SharedMeetingInvite, SharedMeetingHost, SharedMeetingGuest) {
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery", now: now)
        let scanned = try SharedMeetingInvite(encoded: invite.encoded)
        return (invite, try SharedMeetingHost(identity: hostID, name: "Avery", invite: invite),
                SharedMeetingGuest(identity: guestID, name: "Blake", invite: scanned))
    }

    private func hello(_ message: SharedMeetingMessage) -> SharedMeetingMessage.Hello {
        guard case .hello(let hello) = message else { fatalError("not a hello") }
        return hello
    }

    private func welcome(_ message: SharedMeetingMessage) -> SharedMeetingMessage.Welcome {
        guard case .welcome(let welcome) = message else { fatalError("not a welcome") }
        return welcome
    }

    private func chunks(_ messages: [SharedMeetingMessage]) -> [SharedTranscriptChunk] {
        messages.compactMap { if case .chunk(let c) = $0 { return c } else { return nil } }
    }

    /// Joined host and guest.
    private func joined() throws -> (SharedMeetingHost, SharedMeetingGuest) {
        let (_, host, guest) = try setUp()
        let pending = try host.review(hello(try guest.consent()))
        try guest.receive(welcome(try host.admit(pending)))
        return (host, guest)
    }

    private func shared(by identity: MeetingIdentity, owner: Int, name: String) -> SharedTranscript {
        let (transcript, levels) = SharedMeetingFixtures.recording(owner: owner, ownerName: name)
        return SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: identity.id,
                                senderName: name, levels: levels)
    }

    // MARK: Invite (QR)

    func testInviteRoundTripsAndFitsAQRCode() throws {
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery")
        let text = invite.encoded
        XCTAssertTrue(text.hasPrefix("AGJN1."))
        XCTAssertLessThan(text.count, 600)
        let back = try SharedMeetingInvite(encoded: text)
        XCTAssertEqual(back, try SharedMeetingInvite(
            meetingID: invite.meetingID, host: invite.host, hostName: invite.hostName, nonce: invite.nonce,
            linkSecret: invite.linkSecret, serviceName: invite.serviceName,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(Int64(invite.expiresAt.timeIntervalSince1970)))))
        XCTAssertEqual(back.linkKey.withUnsafeBytes { Data($0) }, invite.linkKey.withUnsafeBytes { Data($0) })
        XCTAssertEqual(back.host.fingerprint, hostID.fingerprint)
    }

    func testInviteRejectsJunkAndTamperedHostCard() throws {
        XCTAssertThrowsError(try SharedMeetingInvite(encoded: "hello"))
        XCTAssertThrowsError(try SharedMeetingInvite(encoded: "AGJN2.abc")) {
            XCTAssertEqual($0 as? MeetingTrustError, .unsupportedVersion("AGJN2"))
        }
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery")
        // Swap in another identity's agreement key: the card no longer verifies.
        let other = try MeetingIdentity().card()
        let json = MeetingTrust.base64URLDecode(String(invite.encoded.dropFirst(6)))!
        var object = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        let card = try MeetingParticipantCard(encoded: object["h"] as! String)
        let forged = "AGID1." + MeetingTrust.base64URLEncode(card.signingKey + other.agreementKey + card.signature)
        object["h"] = forged
        let tampered = "AGJN1." + MeetingTrust.base64URLEncode(try JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try SharedMeetingInvite(encoded: tampered))
    }

    func testHostMustOwnTheInvite() throws {
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery")
        XCTAssertThrowsError(try SharedMeetingHost(identity: guestID, name: "Blake", invite: invite)) {
            XCTAssertEqual($0 as? MeetingTrustError, .wrongHost)
        }
    }

    // MARK: Handshake and consent

    func testHandshakeLogsBothConsentsAndSharesOneKey() throws {
        let (_, host, guest) = try setUp()
        XCTAssertEqual(guest.state, .scanned)
        let pending = try host.review(hello(try guest.consent()))
        XCTAssertEqual(pending.name, "Blake")
        XCTAssertEqual(pending.fingerprint, guestID.fingerprint)
        XCTAssertEqual(guest.state, .waiting)
        try guest.receive(welcome(try host.admit(pending)))
        XCTAssertEqual(guest.state, .joined)
        XCTAssertEqual(host.currentEpoch, 1)
        XCTAssertEqual(guest.currentEpoch, 1)
        XCTAssertEqual(host.consentLog.map(\.role), ["host", "guest"])
        XCTAssertEqual(guest.consentLog.map(\.role), ["host", "guest"])
        XCTAssertEqual(host.consentLog.map(\.name), ["Avery", "Blake"])
        for consent in host.consentLog {
            XCTAssertTrue(consent.isValid(meetingID: meetingID, role: consent.role))
            XCTAssertEqual(consent.terms, SharedMeetingConsent.currentTerms)
        }
        // A consent record survives encoding and still verifies.
        let data = try JSONEncoder().encode(host.consentLog[1])
        XCTAssertTrue(try JSONDecoder().decode(SharedMeetingConsent.self, from: data)
            .isValid(meetingID: meetingID, role: "guest"))
    }

    func testNothingIsExchangedBeforeBothConsent() throws {
        let (_, host, guest) = try setUp()
        let mine = shared(by: guestID, owner: 1, name: "Blake")
        // Guest hasn't agreed yet.
        XCTAssertThrowsError(try guest.seal(mine)) { XCTAssertEqual($0 as? MeetingTrustError, .consentRequired) }
        // Host has nobody admitted.
        XCTAssertThrowsError(try host.seal(shared(by: hostID, owner: 0, name: "Avery"))) {
            XCTAssertEqual($0 as? MeetingTrustError, .consentRequired)
        }
        // Guest agreed, host hasn't approved: still nothing.
        let pending = try host.review(hello(try guest.consent()))
        XCTAssertThrowsError(try guest.seal(mine)) { XCTAssertEqual($0 as? MeetingTrustError, .consentRequired) }
        XCTAssertThrowsError(try host.seal(shared(by: hostID, owner: 0, name: "Avery")))
        // Even a correctly sealed chunk from an unadmitted guest is refused.
        let outsider = SharedMeetingChannel(meetingID: meetingID, identity: guestID)
        _ = outsider.ring.rotate()
        let forged = chunks(try outsider.seal(mine))
        XCTAssertThrowsError(try host.receive(forged[0])) { XCTAssertEqual($0 as? MeetingTrustError, .notAdmitted) }
        _ = pending
    }

    func testHelloWithoutValidConsentIsRefused() throws {
        let (_, host, guest) = try setUp()
        let good = hello(try guest.consent())
        // Consent signed by someone else.
        let wrongSigner = try SharedMeetingConsent(meetingID: meetingID, identity: MeetingIdentity(), name: "Blake", role: "guest")
        XCTAssertThrowsError(try host.review(.init(card: good.card, proof: good.proof, consent: wrongSigner))) {
            XCTAssertEqual($0 as? MeetingTrustError, .consentRequired)
        }
        // Consent for another meeting, or in the host's role.
        let otherMeeting = try SharedMeetingConsent(meetingID: "other", identity: guestID, name: "Blake", role: "guest")
        XCTAssertThrowsError(try host.review(.init(card: good.card, proof: good.proof, consent: otherMeeting)))
        let asHost = try SharedMeetingConsent(meetingID: meetingID, identity: guestID, name: "Blake", role: "host")
        XCTAssertThrowsError(try host.review(.init(card: good.card, proof: good.proof, consent: asHost)))
    }

    func testJoinProofMustAnswerThisCodesNonce() throws {
        let (_, host, guest) = try setUp()
        let good = hello(try guest.consent())
        let stale = try guestID.joinProof(meetingID: meetingID, sessionNonce: Data(repeating: 1, count: 16))
        XCTAssertThrowsError(try host.review(.init(card: good.card, proof: stale, consent: good.consent))) {
            XCTAssertEqual($0 as? MeetingTrustError, .badSignature)
        }
    }

    func testCodeIsOneTimeAndExpires() throws {
        let (_, host, guest) = try setUp()
        let first = try host.review(hello(try guest.consent()))
        _ = try host.admit(first)
        // A second person with the same code (or a replayed hello) is refused.
        let second = SharedMeetingGuest(identity: MeetingIdentity(), name: "Casey", invite: host.invite)
        XCTAssertThrowsError(try host.review(hello(try second.consent()))) {
            XCTAssertEqual($0 as? MeetingTrustError, .expired)
        }
        XCTAssertThrowsError(try host.admit(first)) { XCTAssertEqual($0 as? MeetingTrustError, .expired) }

        let past = Date().addingTimeInterval(-SharedMeetingInvite.defaultLifetime - 1)
        let (_, oldHost, oldGuest) = try setUp(now: past)
        XCTAssertThrowsError(try oldGuest.consent()) { XCTAssertEqual($0 as? MeetingTrustError, .expired) }
        let late = SharedMeetingGuest(identity: guestID, name: "Blake", invite: oldHost.invite)
        XCTAssertThrowsError(try oldHost.review(hello(try late.consent(now: past)))) {
            XCTAssertEqual($0 as? MeetingTrustError, .expired)
        }
    }

    func testGuestRefusesAWelcomeFromAnyoneButTheCodesHost() throws {
        let (_, host, guest) = try setUp()
        let pending = try host.review(hello(try guest.consent()))
        // An impostor makes its own invite for the same meeting and admits the guest.
        let impostorID = MeetingIdentity()
        let impostorInvite = try SharedMeetingInvite.make(meetingID: meetingID, host: impostorID, hostName: "Avery")
        let impostor = try SharedMeetingHost(identity: impostorID, name: "Avery", invite: impostorInvite)
        let fake = welcome(try impostor.admit(pending))
        XCTAssertThrowsError(try guest.receive(fake)) { XCTAssertEqual($0 as? MeetingTrustError, .consentRequired) }
        // The impostor's envelope with the real host's consent: wrong host.
        let real = welcome(try host.admit(pending))
        XCTAssertThrowsError(try guest.receive(.init(consent: real.consent, envelope: fake.envelope))) {
            XCTAssertEqual($0 as? MeetingTrustError, .wrongHost)
        }
        XCTAssertEqual(guest.state, .waiting)
        try guest.receive(real)
        XCTAssertEqual(guest.state, .joined)
    }

    // MARK: Sealed transcripts

    func testTranscriptsTravelBothWaysAndCarryNoBoardData() throws {
        let (host, guest) = try joined()
        let fromGuest = shared(by: guestID, owner: 1, name: "Blake")
        let fromHost = shared(by: hostID, owner: 0, name: "Avery")
        var got: SharedTranscript?
        for chunk in chunks(try guest.seal(fromGuest)) { got = try host.receive(chunk) ?? got }
        XCTAssertEqual(got, fromGuest)
        got = nil
        for chunk in chunks(try host.seal(fromHost)) { got = try guest.receive(chunk) ?? got }
        XCTAssertEqual(got, fromHost)

        // What's shared: words, timings, speakers, levels. Nothing else.
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fromGuest)) as! [String: Any]
        XCTAssertEqual(Set(json.keys), ["format", "meetingID", "senderID", "senderName", "startedAt", "durationSeconds",
                                        "words", "wordSpeakers", "speakers", "separated", "levels", "levelRate"])
        let text = String(decoding: try JSONEncoder().encode(fromGuest), as: UTF8.self)
        for secret in ["private", "Private", "Someone typed", "bookmark", "audio"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
        // The other person keeps only a neutral label.
        XCTAssertEqual(fromGuest.speakers.map(\.label).sorted(), ["Blake", "Speaker 2"])
    }

    func testWithoutAVoiceProfileTheLoudestVoiceIsTheSender() {
        var (transcript, levels) = SharedMeetingFixtures.recording(owner: 1, ownerName: "Blake")
        for index in transcript.speakers.indices {
            transcript.speakers[index].isOwner = false
            transcript.speakers[index].label = "Speaker \(index + 1)"
        }
        let shared = SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: guestID.id,
                                      senderName: "Blake", levels: levels)
        XCTAssertEqual(shared.speakers.first { $0.isSender }?.key, "G1")
        XCTAssertEqual(shared.speakers.first { $0.isSender }?.label, "Blake")
        // Without levels (or with no clear difference), nobody is named.
        let flat = SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: guestID.id,
                                    senderName: "Blake", levels: [])
        XCTAssertFalse(flat.speakers.contains { $0.isSender })
    }

    func testFiledTranscriptKeepsWordSpacingForBareTokens() {
        // Some recognizers emit "Thanks", "for" with no leading spaces.
        var (transcript, _) = SharedMeetingFixtures.recording(owner: 1, ownerName: "Blake")
        transcript.words = transcript.words?.map {
            MeetingWord(text: $0.text.trimmingCharacters(in: .whitespaces), start: $0.start, end: $0.end)
        }
        let filed = SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: guestID.id, senderName: "Blake")
            .meetingTranscript(sessionID: "s", title: "t", locale: "en_US")
        XCTAssertEqual(filed.turns.first?.text, SharedMeetingFixtures.script[0].text)
        XCTAssertEqual(filed.recordedOn, "shared")
        XCTAssertEqual(filed.turns.count, 4)
    }

    func testLargeTranscriptIsSplitAndReassembled() throws {
        let (host, guest) = try joined()
        var big = shared(by: guestID, owner: 1, name: "Blake")
        big.levels = Data(repeating: 0xEC, count: 360_000) // an hour at 100 frames a second
        let pieces = chunks(try guest.seal(big))
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertEqual(Set(pieces.map(\.transfer)).count, 1)
        XCTAssertEqual(pieces.map(\.seq), Array(1...UInt64(pieces.count)))
        // The link is ordered; a piece arriving after a newer one is refused.
        XCTAssertNil(try host.receive(pieces[1]))
        XCTAssertThrowsError(try host.receive(pieces[0])) { XCTAssertEqual($0 as? MeetingTrustError, .replayed(1)) }
        let (host2, guest2) = try joined()
        var got: SharedTranscript?
        for chunk in chunks(try guest2.seal(big)) { got = try host2.receive(chunk) ?? got }
        XCTAssertEqual(got, big)
        _ = host
    }

    func testReplayedChunkIsRefused() throws {
        let (host, guest) = try joined()
        let chunk = chunks(try guest.seal(shared(by: guestID, owner: 1, name: "Blake")))[0]
        XCTAssertNotNil(try host.receive(chunk))
        XCTAssertThrowsError(try host.receive(chunk)) { XCTAssertEqual($0 as? MeetingTrustError, .replayed(chunk.seq)) }
    }

    func testTamperedChunksAreRefused() throws {
        let (host, guest) = try joined()
        let chunk = chunks(try guest.seal(shared(by: guestID, owner: 1, name: "Blake")))[0]
        func altered(epoch: UInt32? = nil, seq: UInt64? = nil, meeting: String? = nil, sealed: Data? = nil,
                     sender: String? = nil) -> SharedTranscriptChunk {
            SharedTranscriptChunk(meetingID: meeting ?? chunk.meetingID, epoch: epoch ?? chunk.epoch,
                                  senderID: sender ?? chunk.senderID, seq: seq ?? chunk.seq, transfer: chunk.transfer,
                                  index: chunk.index, count: chunk.count, sealed: sealed ?? chunk.sealed,
                                  signature: chunk.signature)
        }
        var flipped = chunk.sealed
        flipped[flipped.count / 2] ^= 0x01
        XCTAssertThrowsError(try host.receive(altered(sealed: flipped))) { XCTAssertEqual($0 as? MeetingTrustError, .badSignature) }
        XCTAssertThrowsError(try host.receive(altered(seq: chunk.seq + 5))) { XCTAssertEqual($0 as? MeetingTrustError, .badSignature) }
        XCTAssertThrowsError(try host.receive(altered(meeting: "other"))) { XCTAssertEqual($0 as? MeetingTrustError, .wrongMeeting) }
        XCTAssertThrowsError(try host.receive(altered(sender: hostID.id))) { XCTAssertEqual($0 as? MeetingTrustError, .notAdmitted) }
        // Untouched, it still opens: refusals didn't advance anything.
        XCTAssertNotNil(try host.receive(chunk))
    }

    func testWrongKeyIsRefused() throws {
        let (host, guest) = try joined()
        // The guest's identity signs, but the content is sealed under a key
        // the host never issued (a re-signed chunk from another session).
        let rogue = SharedMeetingChannel(meetingID: meetingID, identity: guestID)
        _ = rogue.ring.rotate()
        let chunk = chunks(try rogue.seal(shared(by: guestID, owner: 1, name: "Blake")))[0]
        XCTAssertThrowsError(try host.receive(chunk)) { XCTAssertEqual($0 as? MeetingTrustError, .decryptFailed) }
        _ = guest
    }

    // MARK: Leaving

    func testLeavingRevokesFutureEpochs() throws {
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery")
        let host = try SharedMeetingHost(identity: hostID, name: "Avery", invite: invite)
        let guest = SharedMeetingGuest(identity: guestID, name: "Blake", invite: invite)
        try guest.receive(welcome(try host.admit(try host.review(hello(try guest.consent())))))
        let epoch1Key = try XCTUnwrap(host.channel.ring.key(epoch: 1))
        let early = chunks(try guest.seal(shared(by: guestID, owner: 1, name: "Blake")))

        guard case .leave(let leave) = try guest.leave() else { return XCTFail("no leave") }
        // A forged leave (someone else's signature) is refused.
        let forged = SharedMeetingMessage.Leave(meetingID: meetingID, participantID: guestID.id,
                                                signature: try hostID.sign(purpose: .leave, fields: [Data(meetingID.utf8), Data(guestID.id.utf8)]))
        XCTAssertThrowsError(try host.receive(forged)) { XCTAssertEqual($0 as? MeetingTrustError, .badSignature) }
        let rekeys = try host.receive(leave)
        XCTAssertTrue(rekeys.isEmpty, "nobody else is left to rekey")
        XCTAssertEqual(host.currentEpoch, 2)
        XCTAssertTrue(host.guests.isEmpty)

        // The leaver can't seal or open anything more...
        XCTAssertThrowsError(try guest.seal(shared(by: guestID, owner: 1, name: "Blake"))) { XCTAssertEqual($0 as? MeetingTrustError, .left) }
        // ...what they sent before leaving is refused now...
        XCTAssertThrowsError(try host.receive(early[0])) { XCTAssertEqual($0 as? MeetingTrustError, .notAdmitted) }
        // ...and the old key doesn't open anything sealed in the new epoch
        // (sealed for someone admitted after the leaver).
        let other = MeetingIdentity()
        _ = try host.enroll(.init(card: try other.card(), consent: try SharedMeetingConsent(
            meetingID: meetingID, identity: other, name: "Casey", role: "guest")))
        let sealedLater = chunks(try host.seal(shared(by: hostID, owner: 0, name: "Avery")))[0]
        XCTAssertEqual(sealedLater.epoch, 2)
        XCTAssertThrowsError(try sealedLater.open(with: epoch1Key)) { XCTAssertEqual($0 as? MeetingTrustError, .decryptFailed) }
        XCTAssertNoThrow(try sealedLater.open(with: XCTUnwrap(host.channel.ring.key(epoch: 2))))
    }

    func testRemainingGuestsGetTheNewEpoch() throws {
        let (host, guest) = try joined()
        // A second guest, admitted through a second code for the same meeting.
        let other = MeetingIdentity()
        let card = try other.card()
        let consent = try SharedMeetingConsent(meetingID: meetingID, identity: other, name: "Casey", role: "guest")
        _ = try host.enroll(.init(card: card, consent: consent))
        let rekeys = try host.remove(card.id)
        XCTAssertEqual(rekeys.map(\.guestID), [guestID.id])
        guard case .rekey(let envelope) = rekeys[0].message else { return XCTFail("no rekey") }
        try guest.receive(rekey: envelope)
        XCTAssertEqual(guest.currentEpoch, 2)
        // The old envelope replayed afterwards is refused.
        XCTAssertThrowsError(try guest.receive(rekey: try MeetingKeyEnvelope.wrap(
            MeetingKeyGrant(meetingID: meetingID, epoch: 1, key: SymmetricKey(size: .bits256)), host: hostID, to: try guestID.card())))
        var got: SharedTranscript?
        for chunk in chunks(try host.seal(shared(by: hostID, owner: 0, name: "Avery"))) { got = try guest.receive(chunk) ?? got }
        XCTAssertNotNil(got)
    }
}
