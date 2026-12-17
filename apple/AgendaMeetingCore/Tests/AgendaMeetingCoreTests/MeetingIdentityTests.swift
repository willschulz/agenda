import CryptoKit
import Foundation
import XCTest

@testable import AgendaMeetingCore

/// Shared-meeting identities and key envelopes (stage 0: library only).
/// In-memory stores; the Keychain isn't touched.
final class MeetingIdentityTests: XCTestCase {
    private func fixedIdentity(_ seed: UInt8) throws -> MeetingIdentity {
        try MeetingIdentity(rawRepresentation: Data([1] + [UInt8](repeating: seed, count: 32)
            + [UInt8](repeating: seed &+ 1, count: 32)))
    }

    // MARK: Identity

    func testFingerprintAndIDAreStable() throws {
        let identity = try fixedIdentity(7)
        // Pinned: a change here means every user's fingerprint changes.
        XCTAssertEqual(identity.fingerprint, "8c9f 429d 8466 99de f1bd")
        XCTAssertEqual(identity.id, "_oEsEvOrTOasXbaaw1L5Bg")
        let card = try identity.card()
        XCTAssertEqual(card.fingerprint, identity.fingerprint)
        XCTAssertEqual(card.id, identity.id)
        let reloaded = try MeetingIdentity(rawRepresentation: identity.rawRepresentation)
        XCTAssertEqual(reloaded.fingerprint, identity.fingerprint)
        XCTAssertNotEqual(MeetingIdentity().fingerprint, MeetingIdentity().fingerprint)
    }

    func testFingerprintFormat() {
        let fingerprint = MeetingIdentity().fingerprint
        XCTAssertNotNil(fingerprint.range(of: #"^[0-9a-f]{4}( [0-9a-f]{4}){4}$"#, options: .regularExpression))
    }

    func testIdentityRawRepresentationRejectsJunk() {
        XCTAssertThrowsError(try MeetingIdentity(rawRepresentation: Data()))
        XCTAssertThrowsError(try MeetingIdentity(rawRepresentation: Data([2] + [UInt8](repeating: 0, count: 64))))
        XCTAssertThrowsError(try MeetingIdentity(rawRepresentation: Data([1, 2, 3])))
    }

    func testMemoryStoreKeepsOneIdentity() throws {
        let store = MemoryParticipantIdentityStore()
        XCTAssertNil(try store.identity())
        let first = try store.createIdentity()
        XCTAssertEqual(try store.createIdentity().fingerprint, first.fingerprint)
        XCTAssertEqual(try store.identity()?.fingerprint, first.fingerprint)
        XCTAssertTrue(try store.deleteIdentity())
        XCTAssertFalse(try store.deleteIdentity())
        XCTAssertNotEqual(try store.createIdentity().fingerprint, first.fingerprint)
    }

    func testCardRoundTripsAndRejectsSwappedAgreementKey() throws {
        let alice = MeetingIdentity()
        let card = try alice.card()
        XCTAssertEqual(try MeetingParticipantCard(encoded: card.encoded), card)
        XCTAssertTrue(card.encoded.hasPrefix("AGID1."))
        XCTAssertEqual(card.encoded.count, 177)
        let json = try JSONEncoder().encode(card)
        XCTAssertEqual(try JSONDecoder().decode(MeetingParticipantCard.self, from: json), card)

        // Someone pairs Alice's signing key with their own agreement key.
        let mallory = MeetingIdentity()
        XCTAssertThrowsError(try MeetingParticipantCard(
            signingKey: card.signingKey, agreementKey: mallory.agreementPublicKey, signature: card.signature)
        ) { XCTAssertEqual($0 as? MeetingTrustError, .badSignature) }
        XCTAssertThrowsError(try MeetingParticipantCard(encoded: "AGID2." + card.encoded.dropFirst(6)))
    }

    func testSignaturesAreBoundToPurposeAndFields() throws {
        let alice = MeetingIdentity()
        let fields = [Data("a".utf8), Data("bc".utf8)]
        let signature = try alice.sign(purpose: .join, fields: fields)
        XCTAssertTrue(MeetingTrust.verify(signature: signature, purpose: .join, fields: fields,
                                          signingKey: alice.signingPublicKey))
        XCTAssertFalse(MeetingTrust.verify(signature: signature, purpose: .card, fields: fields,
                                           signingKey: alice.signingPublicKey))
        // Length prefixes: "a"+"bc" is not "ab"+"c".
        XCTAssertFalse(MeetingTrust.verify(signature: signature, purpose: .join,
                                           fields: [Data("ab".utf8), Data("c".utf8)],
                                           signingKey: alice.signingPublicKey))
        XCTAssertFalse(MeetingTrust.verify(signature: signature, purpose: .join, fields: fields,
                                           signingKey: MeetingIdentity().signingPublicKey))
    }

    func testJoinProofIsBoundToMeetingAndNonce() throws {
        let joiner = MeetingIdentity()
        let card = try joiner.card()
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let proof = try joiner.joinProof(meetingID: "m1", sessionNonce: nonce)
        XCTAssertTrue(MeetingTrust.verifyJoin(proof: proof, card: card, meetingID: "m1", sessionNonce: nonce))
        XCTAssertFalse(MeetingTrust.verifyJoin(proof: proof, card: card, meetingID: "m2", sessionNonce: nonce))
        XCTAssertFalse(MeetingTrust.verifyJoin(proof: proof, card: card, meetingID: "m1", sessionNonce: Data(nonce.reversed())))
        XCTAssertFalse(MeetingTrust.verifyJoin(proof: proof, card: try MeetingIdentity().card(),
                                               meetingID: "m1", sessionNonce: nonce))
    }

    func testTrustedRecordRoundTrips() throws {
        let card = try MeetingIdentity().card()
        let record = TrustedParticipantRecord(card: card, displayName: "Laptop", trustedAt: Date(timeIntervalSince1970: 1000))
        let decoded = try JSONDecoder().decode(TrustedParticipantRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded, record)
        XCTAssertEqual(decoded.id, card.id)
        XCTAssertEqual(decoded.fingerprint, card.fingerprint)
    }

    // MARK: Envelopes

    private let host = MeetingIdentity()
    private let guest = MeetingIdentity()

    @available(macOS 14.0, iOS 17.0, *)
    private func wrapped(_ grant: MeetingKeyGrant, to recipient: MeetingIdentity? = nil) throws -> MeetingKeyEnvelope {
        try MeetingKeyEnvelope.wrap(grant, host: host, to: (recipient ?? guest).card())
    }

    @available(macOS 14.0, iOS 17.0, *)
    private func assertRefused(_ envelope: MeetingKeyEnvelope, _ expected: MeetingTrustError,
                               as identity: MeetingIdentity? = nil, meetingID: String = "meeting-1",
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let hostCard = try host.card()
        XCTAssertThrowsError(try envelope.unwrap(as: identity ?? guest, from: hostCard, meetingID: meetingID),
                             file: file, line: line) {
            XCTAssertEqual($0 as? MeetingTrustError, expected, file: file, line: line)
        }
    }

    private func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    func testEnvelopeRoundTrip() throws {
        guard #available(macOS 14.0, iOS 17.0, *) else { throw XCTSkip("HPKE needs macOS 14 / iOS 17") }
        let ring = MeetingKeyRing(meetingID: "meeting-1")
        let grant = ring.rotate()
        let envelope = try wrapped(grant)
        // Survives JSON transport.
        let decoded = try JSONDecoder().decode(MeetingKeyEnvelope.self, from: JSONEncoder().encode(envelope))
        XCTAssertEqual(decoded, envelope)
        let opened = try decoded.unwrap(as: guest, from: host.card(), meetingID: "meeting-1")
        XCTAssertEqual(opened.epoch, 1)
        XCTAssertEqual(opened.meetingID, "meeting-1")
        XCTAssertEqual(bytes(opened.key), bytes(grant.key))
        XCTAssertEqual(opened.keyName, "s-meeting-1-e1")
    }

    func testWrongRecipientFails() throws {
        guard #available(macOS 14.0, iOS 17.0, *) else { throw XCTSkip("HPKE needs macOS 14 / iOS 17") }
        let envelope = try wrapped(MeetingKeyRing(meetingID: "meeting-1").rotate())
        try assertRefused(envelope, .wrongRecipient, as: MeetingIdentity())

        // Even relabelled to the eavesdropper's key, it neither verifies
        // nor (if the signature were skipped) decrypts.
        let eve = MeetingIdentity()
        let relabelled = MeetingKeyEnvelope(
            format: envelope.format, meetingID: envelope.meetingID, epoch: envelope.epoch,
            hostSigningKey: envelope.hostSigningKey, recipientAgreementKey: eve.agreementPublicKey,
            encapsulatedKey: envelope.encapsulatedKey, ciphertext: envelope.ciphertext, signature: envelope.signature)
        try assertRefused(relabelled, .badSignature, as: eve)
    }

    func testTamperedEnvelopeFails() throws {
        guard #available(macOS 14.0, iOS 17.0, *) else { throw XCTSkip("HPKE needs macOS 14 / iOS 17") }
        let e = try wrapped(MeetingKeyRing(meetingID: "meeting-1").rotate())
        var ciphertext = e.ciphertext
        ciphertext[ciphertext.startIndex] ^= 1
        var enc = e.encapsulatedKey
        enc[enc.startIndex] ^= 1
        var signature = e.signature
        signature[signature.startIndex + 3] ^= 1
        for tampered in [
            MeetingKeyEnvelope(format: e.format, meetingID: e.meetingID, epoch: e.epoch, hostSigningKey: e.hostSigningKey,
                               recipientAgreementKey: e.recipientAgreementKey, encapsulatedKey: e.encapsulatedKey,
                               ciphertext: ciphertext, signature: e.signature),
            MeetingKeyEnvelope(format: e.format, meetingID: e.meetingID, epoch: e.epoch, hostSigningKey: e.hostSigningKey,
                               recipientAgreementKey: e.recipientAgreementKey, encapsulatedKey: enc,
                               ciphertext: e.ciphertext, signature: e.signature),
            MeetingKeyEnvelope(format: e.format, meetingID: e.meetingID, epoch: e.epoch, hostSigningKey: e.hostSigningKey,
                               recipientAgreementKey: e.recipientAgreementKey, encapsulatedKey: e.encapsulatedKey,
                               ciphertext: e.ciphertext, signature: signature),
        ] {
            try assertRefused(tampered, .badSignature)
        }
        let otherFormat = MeetingKeyEnvelope(
            format: "AGKE2", meetingID: e.meetingID, epoch: e.epoch, hostSigningKey: e.hostSigningKey,
            recipientAgreementKey: e.recipientAgreementKey, encapsulatedKey: e.encapsulatedKey,
            ciphertext: e.ciphertext, signature: e.signature)
        try assertRefused(otherFormat, .unsupportedVersion("AGKE2"))
        try assertRefused(e, .wrongMeeting, meetingID: "meeting-2")
    }

    func testWrongHostSignatureFails() throws {
        guard #available(macOS 14.0, iOS 17.0, *) else { throw XCTSkip("HPKE needs macOS 14 / iOS 17") }
        // An impostor wraps a key of their own choosing to the guest.
        let impostor = MeetingIdentity()
        let forged = try MeetingKeyEnvelope.wrap(MeetingKeyRing(meetingID: "meeting-1").rotate(),
                                                 host: impostor, to: guest.card())
        try assertRefused(forged, .wrongHost)
        // ... and claims to be the real host while signing with their own key.
        let claimed = MeetingKeyEnvelope(
            format: forged.format, meetingID: forged.meetingID, epoch: forged.epoch,
            hostSigningKey: host.signingPublicKey, recipientAgreementKey: forged.recipientAgreementKey,
            encapsulatedKey: forged.encapsulatedKey, ciphertext: forged.ciphertext, signature: forged.signature)
        try assertRefused(claimed, .badSignature)
    }

    func testEpochRotationAndReplay() throws {
        guard #available(macOS 14.0, iOS 17.0, *) else { throw XCTSkip("HPKE needs macOS 14 / iOS 17") }
        let hostRing = MeetingKeyRing(meetingID: "meeting-1")
        let first = try wrapped(hostRing.rotate())
        let second = try wrapped(hostRing.rotate())
        XCTAssertEqual(second.epoch, 2)
        let hostCard = try host.card()

        let guestRing = MeetingKeyRing(meetingID: "meeting-1")
        XCTAssertTrue(try guestRing.accept(first.unwrap(as: guest, from: hostCard, meetingID: "meeting-1")))
        XCTAssertTrue(try guestRing.accept(second.unwrap(as: guest, from: hostCard, meetingID: "meeting-1")))
        XCTAssertEqual(guestRing.currentEpoch, 2)
        XCTAssertEqual(bytes(guestRing.current!.key), bytes(hostRing.current!.key))
        // Re-sent current envelope: harmless.
        XCTAssertFalse(try guestRing.accept(second.unwrap(as: guest, from: hostCard, meetingID: "meeting-1")))

        // Replaying the epoch-1 envelope: still opens (it is genuine), but
        // the ring refuses to go back to it.
        let replayed = try first.unwrap(as: guest, from: hostCard, meetingID: "meeting-1")
        XCTAssertThrowsError(try guestRing.accept(replayed)) {
            XCTAssertEqual($0 as? MeetingTrustError, .staleEpoch(current: 2, offered: 1))
        }
        // Relabelling the old envelope as epoch 3 breaks the signature.
        let relabelled = MeetingKeyEnvelope(
            format: first.format, meetingID: first.meetingID, epoch: 3, hostSigningKey: first.hostSigningKey,
            recipientAgreementKey: first.recipientAgreementKey, encapsulatedKey: first.encapsulatedKey,
            ciphertext: first.ciphertext, signature: first.signature)
        try assertRefused(relabelled, .badSignature)
        // A different key claiming the current epoch is refused.
        let conflicting = MeetingKeyGrant(meetingID: "meeting-1", epoch: 2, key: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try guestRing.accept(conflicting)) {
            XCTAssertEqual($0 as? MeetingTrustError, .epochConflict(2))
        }
        // After a restart the persisted epoch still blocks the replay.
        let restarted = MeetingKeyRing(meetingID: "meeting-1", currentEpoch: 2)
        XCTAssertThrowsError(try restarted.accept(replayed))
        XCTAssertFalse(try restarted.accept(second.unwrap(as: guest, from: hostCard, meetingID: "meeting-1")))
        XCTAssertNotNil(restarted.key(epoch: 2))
        // Grants for another meeting don't enter this ring.
        XCTAssertThrowsError(try guestRing.accept(MeetingKeyRing(meetingID: "meeting-9").rotate())) {
            XCTAssertEqual($0 as? MeetingTrustError, .wrongMeeting)
        }
    }

    func testKeyNamesAreDistinctPerEpochAndFromTheTrial() {
        XCTAssertEqual(MeetingKeyGrant.keyName(meetingID: "a b/c", epoch: 3), "s-a_b_c-e3")
        XCTAssertNotEqual(MeetingKeyGrant.keyName(meetingID: "x", epoch: 1),
                          MeetingKeyGrant.keyName(meetingID: "x", epoch: 2))
        XCTAssertNotEqual(MeetingKeyGrant.keyName(meetingID: "x", epoch: 1), MeetingShadow.keyName(meetingID: "x"))
    }

    /// An AGSH1 shadow the host sealed with the meeting key opens on the
    /// participant after unwrapping, and not with another epoch's key.
    func testShadowSealedWithMeetingKeyOpensAfterUnwrap() throws {
        guard #available(macOS 14.0, iOS 17.0, *) else { throw XCTSkip("HPKE needs macOS 14 / iOS 17") }
        let hostRoot = FileManager.default.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: hostRoot) }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)

        let hostRing = MeetingKeyRing(meetingID: "meeting-1")
        let grant = hostRing.rotate()
        let transcript = Data("Speaker 1: hello\nSpeaker 2: hi\n".utf8)
        let sha = SHA256.hash(data: transcript).map { String(format: "%02x", $0) }.joined()
        let shadow = MeetingShadow(root: hostRoot, keyName: grant.keyName)
        let sealedDigest = try shadow.seal(
            [.init(name: "field/transcript", sha256: sha, size: transcript.count, source: .data(transcript))],
            key: grant.key)

        let opened = try wrapped(grant).unwrap(as: guest, from: host.card(), meetingID: "meeting-1")
        let guestView = MeetingShadow(root: hostRoot, keyName: opened.keyName)
        XCTAssertEqual(try guestView.verify(key: opened.key), sealedDigest)
        let entries = try guestView.index(key: opened.key)
        var plain = Data()
        try MeetingShadowFormat.open(guestView.folder.appendingPathComponent("blobs/\(entries[0].blob).sealed"),
                                     key: opened.key, keyName: opened.keyName, blob: entries[0].blob) { plain.append($0) }
        XCTAssertEqual(plain, transcript)

        let next = hostRing.rotate()
        XCTAssertThrowsError(try guestView.verify(key: next.key))
    }
}
