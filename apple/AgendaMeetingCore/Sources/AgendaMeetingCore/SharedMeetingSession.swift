import CryptoKit
import Foundation

// The shared-meeting protocol, independent of how bytes travel
// (`SharedMeetingLink` carries it over the local network). Host and guest
// are state machines: each message in is checked, each message out is
// built here, and nothing is sealed or opened before both people have
// consented. See SHARED_MEETINGS.md for the flow and the trust model.

/// One person's signed agreement to a shared meeting's terms, kept by
/// every participant as the meeting's consent log.
public struct SharedMeetingConsent: Codable, Equatable, Sendable {
    /// What is agreed: transcripts (words, timings, levels) are shared with
    /// the people in this meeting; audio and board data never are.
    public static let currentTerms = "transcripts-only-v1"

    public let meetingID: String
    public let participant: MeetingParticipantCard
    public let name: String
    /// "host" or "guest".
    public let role: String
    public let terms: String
    public let consentedAt: Date
    public let signature: Data

    static func fields(meetingID: String, signingKey: Data, name: String, role: String, terms: String,
                       consentedAt: Date) -> [Data] {
        [Data(meetingID.utf8), signingKey, Data(name.utf8), Data(role.utf8), Data(terms.utf8),
         MeetingTrust.uint64(UInt64(max(0, consentedAt.timeIntervalSince1970 * 1000).rounded()))]
    }

    var fields: [Data] {
        Self.fields(meetingID: meetingID, signingKey: participant.signingKey, name: name, role: role,
                    terms: terms, consentedAt: consentedAt)
    }

    public init(meetingID: String, identity: MeetingIdentity, name: String, role: String,
                consentedAt: Date = Date()) throws {
        self.meetingID = meetingID
        participant = try identity.card()
        self.name = name
        self.role = role
        terms = Self.currentTerms
        // Millisecond precision, the same on both ends after encoding.
        self.consentedAt = Date(timeIntervalSince1970: (consentedAt.timeIntervalSince1970 * 1000).rounded() / 1000)
        signature = try identity.sign(purpose: .consent, fields: Self.fields(
            meetingID: meetingID, signingKey: participant.signingKey, name: name, role: role,
            terms: Self.currentTerms, consentedAt: self.consentedAt))
    }

    /// Signed by its participant, for `meetingID`, in `role`, on the current terms.
    public func isValid(meetingID expected: String, role expectedRole: String) -> Bool {
        meetingID == expected && role == expectedRole && terms == Self.currentTerms
            && MeetingTrust.verify(signature: signature, purpose: .consent, fields: fields,
                                   signingKey: participant.signingKey)
    }
}

@available(macOS 14.0, iOS 17.0, *)
public enum SharedMeetingMessage: Codable, Equatable, Sendable {
    public struct Hello: Codable, Equatable, Sendable {
        public let card: MeetingParticipantCard
        public let proof: Data
        public let consent: SharedMeetingConsent
    }

    public struct Welcome: Codable, Equatable, Sendable {
        public let consent: SharedMeetingConsent
        public let envelope: MeetingKeyEnvelope
    }

    public struct Leave: Codable, Equatable, Sendable {
        public let meetingID: String
        public let participantID: String
        public let signature: Data

        static func fields(meetingID: String, participantID: String) -> [Data] {
            [Data(meetingID.utf8), Data(participantID.utf8)]
        }
    }

    /// Either side, at the start of every link after joining (and again
    /// whenever it finishes receiving): what it holds of the other's
    /// transcript, so the other resends only what's missing. Signed by its
    /// sender; see `SharedMeetingSwap`.
    public struct Resume: Codable, Equatable, Sendable {
        public let meetingID: String
        public let participantID: String
        public let epoch: UInt32
        /// The other's whole transcript has arrived.
        public let complete: Bool
        /// Otherwise, the transfer under way and the pieces of it held.
        public let transfer: String
        public let pieces: [UInt32]
        public let signature: Data

        static func fields(meetingID: String, participantID: String, epoch: UInt32, complete: Bool,
                           transfer: String, pieces: [UInt32]) -> [Data] {
            [Data(meetingID.utf8), Data(participantID.utf8), MeetingTrust.uint32(epoch), Data([complete ? 1 : 0]),
             Data(transfer.utf8), pieces.reduce(into: Data()) { $0.append(MeetingTrust.uint32($1)) }]
        }

        var fields: [Data] {
            Self.fields(meetingID: meetingID, participantID: participantID, epoch: epoch, complete: complete,
                        transfer: transfer, pieces: pieces)
        }
    }

    /// Guest -> host: who I am, proof I scanned this code, my consent.
    case hello(Hello)
    /// Host -> guest: the host's consent and the meeting key.
    case welcome(Welcome)
    /// Host -> guest: not admitted.
    case declined
    /// Host -> remaining guests: the key for a new epoch.
    case rekey(MeetingKeyEnvelope)
    case chunk(SharedTranscriptChunk)
    case leave(Leave)
    case resume(Resume)
}

/// Sealing and opening transcripts, with replay protection. Shared by host
/// and guest.
@available(macOS 14.0, iOS 17.0, *)
final class SharedMeetingChannel {
    let meetingID: String
    let identity: MeetingIdentity
    let ring: MeetingKeyRing
    private(set) var nextSeq: UInt64
    private(set) var lastSeq: [String: UInt64]
    private var partial: [String: (sender: String, count: UInt32, pieces: [UInt32: Data])] = [:]
    /// The transfer each sender started last.
    private var latestTransfer: [String: String] = [:]

    /// `nextSeq` and `lastSeq` carry on from a stored pairing after a
    /// relaunch, so sequence numbers keep rising across it.
    init(meetingID: String, identity: MeetingIdentity, nextSeq: UInt64 = 1, lastSeq: [String: UInt64] = [:]) {
        self.meetingID = meetingID
        self.identity = identity
        self.nextSeq = max(1, nextSeq)
        self.lastSeq = lastSeq
        ring = MeetingKeyRing(meetingID: meetingID)
    }

    /// The transfer from `senderID` under way, and the pieces of it held.
    func held(from senderID: String) -> (transfer: String, pieces: [UInt32])? {
        guard let transfer = latestTransfer[senderID], let entry = partial[transfer] else { return nil }
        return (transfer, entry.pieces.keys.sorted())
    }

    func seal(_ transcript: SharedTranscript) throws -> [SharedMeetingMessage] {
        guard let grant = ring.current else { throw MeetingTrustError.consentRequired }
        guard transcript.meetingID == meetingID, transcript.senderID == identity.id else {
            throw MeetingTrustError.wrongMeeting
        }
        let plain = try Self.encoder.encode(transcript)
        let size = SharedTranscriptChunk.pieceSize
        let count = max(1, (plain.count + size - 1) / size)
        guard count <= SharedTranscriptChunk.maxChunks else { throw MeetingTrustError.malformed("transcript too large") }
        let transfer = UUID().uuidString
        return try (0..<count).map { index in
            let piece = plain.subdata(in: (index * size)..<min(plain.count, (index + 1) * size))
            defer { nextSeq += 1 }
            return .chunk(try SharedTranscriptChunk.seal(
                piece: piece, grant: grant, sender: identity, seq: nextSeq, transfer: transfer,
                index: UInt32(index), count: UInt32(count)))
        }
    }

    /// Checks `chunk` from `sender` (an admitted participant) and returns
    /// the transcript once its last piece has arrived. Checks, in order:
    /// format, meeting, sender, signature, epoch, sequence, decryption.
    func open(_ chunk: SharedTranscriptChunk, from sender: MeetingParticipantCard) throws -> SharedTranscript? {
        guard chunk.format == SharedTranscriptChunk.currentFormat else {
            throw MeetingTrustError.unsupportedVersion(chunk.format)
        }
        guard chunk.meetingID == meetingID else { throw MeetingTrustError.wrongMeeting }
        guard chunk.senderID == sender.id else { throw MeetingTrustError.notAdmitted }
        guard chunk.verify(from: sender) else { throw MeetingTrustError.badSignature }
        guard chunk.epoch == ring.currentEpoch, let key = ring.key(epoch: chunk.epoch) else {
            throw MeetingTrustError.staleEpoch(current: ring.currentEpoch, offered: chunk.epoch)
        }
        guard chunk.seq > lastSeq[sender.id, default: 0] else { throw MeetingTrustError.replayed(chunk.seq) }
        guard chunk.count >= 1, chunk.count <= SharedTranscriptChunk.maxChunks, chunk.index < chunk.count else {
            throw MeetingTrustError.malformed("chunk index")
        }
        let piece = try chunk.open(with: key)
        lastSeq[sender.id] = chunk.seq
        if latestTransfer[sender.id] != chunk.transfer {
            // A fresh transfer (resealed after the sender relaunched):
            // drop what was held of the old one.
            if let old = latestTransfer[sender.id] { partial[old] = nil }
            latestTransfer[sender.id] = chunk.transfer
        }
        var entry = partial[chunk.transfer] ?? (sender.id, chunk.count, [:])
        guard entry.sender == sender.id, entry.count == chunk.count else { throw MeetingTrustError.malformed("transfer") }
        entry.pieces[chunk.index] = piece
        guard entry.pieces.count == Int(entry.count) else {
            partial[chunk.transfer] = entry
            return nil
        }
        partial[chunk.transfer] = nil
        let plain = (0..<entry.count).reduce(into: Data()) { $0.append(entry.pieces[$1]!) }
        guard let transcript = try? JSONDecoder().decode(SharedTranscript.self, from: plain),
              transcript.format == SharedTranscript.currentFormat,
              transcript.meetingID == meetingID, transcript.senderID == sender.id,
              transcript.wordSpeakers.count == transcript.words.count
        else { throw MeetingTrustError.malformed("shared transcript") }
        return transcript
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

/// The host's side: shows the invite, approves a guest, hands out keys.
@available(macOS 14.0, iOS 17.0, *)
public final class SharedMeetingHost {
    public struct PendingGuest: Equatable, Sendable {
        public let card: MeetingParticipantCard
        public let consent: SharedMeetingConsent
        public var name: String { consent.name }
        public var fingerprint: String { card.fingerprint }
    }

    public let invite: SharedMeetingInvite
    public let name: String
    public private(set) var consentLog: [SharedMeetingConsent] = []
    /// Admitted guests by participant id.
    public private(set) var guests: [String: MeetingParticipantCard] = [:]
    private var nonceUsed = false
    let channel: SharedMeetingChannel
    public var meetingID: String { invite.meetingID }
    public var currentEpoch: UInt32 { channel.ring.currentEpoch }

    public init(identity: MeetingIdentity, name: String, invite: SharedMeetingInvite) throws {
        guard try identity.card().isSameParticipant(as: invite.host) else { throw MeetingTrustError.wrongHost }
        self.invite = invite
        self.name = name
        channel = SharedMeetingChannel(meetingID: invite.meetingID, identity: identity)
    }

    /// Checks a guest's hello before asking the host to approve it.
    public func review(_ hello: SharedMeetingMessage.Hello, now: Date = Date()) throws -> PendingGuest {
        guard !nonceUsed, !invite.isExpired(at: now) else { throw MeetingTrustError.expired }
        guard MeetingTrust.verifyJoin(proof: hello.proof, card: hello.card, meetingID: meetingID,
                                      sessionNonce: invite.nonce) else { throw MeetingTrustError.badSignature }
        guard hello.consent.participant.isSameParticipant(as: hello.card),
              hello.consent.isValid(meetingID: meetingID, role: "guest") else { throw MeetingTrustError.consentRequired }
        return PendingGuest(card: hello.card, consent: hello.consent)
    }

    /// The host approves `guest` (that is the host's own consent): returns
    /// the welcome to send. The code's nonce is spent.
    public func admit(_ guest: PendingGuest, now: Date = Date()) throws -> SharedMeetingMessage {
        guard !nonceUsed else { throw MeetingTrustError.expired }
        nonceUsed = true
        return try enroll(guest, now: now)
    }

    /// Admits without spending a code (a later stage's "show another code"
    /// will use it; tests use it for a second guest).
    func enroll(_ guest: PendingGuest, now: Date = Date()) throws -> SharedMeetingMessage {
        let consent = try SharedMeetingConsent(meetingID: meetingID, identity: channel.identity, name: name,
                                               role: "host", consentedAt: now)
        if !consentLog.contains(where: { $0.role == "host" }) { consentLog.append(consent) }
        consentLog.append(guest.consent)
        guests[guest.card.id] = guest.card
        let grant = channel.ring.current ?? channel.ring.rotate()
        let envelope = try MeetingKeyEnvelope.wrap(grant, host: channel.identity, to: guest.card)
        return .welcome(.init(consent: consent, envelope: envelope))
    }

    /// What this phone keeps to finish swapping with `guestID` later
    /// (after a dropped link or a relaunch): see `SharedMeetingSwap`.
    /// `localRef` is the app's own id for its recording of the meeting.
    public func pairing(with guestID: String, localRef: String, now: Date = Date()) throws -> SharedMeetingPairing {
        guard let card = guests[guestID], let grant = channel.ring.current,
              let consent = consentLog.last(where: { $0.participant.isSameParticipant(as: card) })
        else { throw MeetingTrustError.notAdmitted }
        return try SharedMeetingPairing(meetingID: meetingID, role: "host", me: channel.identity.id, myName: name,
                                        peer: card, peerName: consent.name, grant: grant, localRef: localRef,
                                        createdAt: now)
    }

    public func seal(_ transcript: SharedTranscript) throws -> [SharedMeetingMessage] {
        guard !guests.isEmpty else { throw MeetingTrustError.consentRequired }
        return try channel.seal(transcript)
    }

    /// A transcript piece from a guest; the transcript once complete.
    public func receive(_ chunk: SharedTranscriptChunk) throws -> SharedTranscript? {
        guard let sender = guests[chunk.senderID] else { throw MeetingTrustError.notAdmitted }
        return try channel.open(chunk, from: sender)
    }

    /// A guest leaves: they're removed and a new epoch starts. Returns the
    /// rekey message for each guest still in the meeting.
    public func receive(_ leave: SharedMeetingMessage.Leave) throws -> [(guestID: String, message: SharedMeetingMessage)] {
        guard leave.meetingID == meetingID, let card = guests[leave.participantID] else { throw MeetingTrustError.notAdmitted }
        guard MeetingTrust.verify(signature: leave.signature, purpose: .leave,
                                  fields: SharedMeetingMessage.Leave.fields(meetingID: meetingID, participantID: card.id),
                                  signingKey: card.signingKey) else { throw MeetingTrustError.badSignature }
        return try remove(card.id)
    }

    /// Removes a guest (they left, or the host ended their part) and
    /// rotates the key so they can't read anything shared from now on.
    public func remove(_ guestID: String) throws -> [(guestID: String, message: SharedMeetingMessage)] {
        guests[guestID] = nil
        let grant = channel.ring.rotate()
        return try guests.values.map { ($0.id, .rekey(try MeetingKeyEnvelope.wrap(grant, host: channel.identity, to: $0))) }
    }
}

/// The guest's side, after scanning the host's code.
@available(macOS 14.0, iOS 17.0, *)
public final class SharedMeetingGuest {
    public enum State: Equatable, Sendable { case scanned, waiting, joined, declined, left }

    public let invite: SharedMeetingInvite
    public let name: String
    public private(set) var state: State = .scanned
    public private(set) var consentLog: [SharedMeetingConsent] = []
    let channel: SharedMeetingChannel
    public var meetingID: String { invite.meetingID }
    public var currentEpoch: UInt32 { channel.ring.currentEpoch }
    public var hostFingerprint: String { invite.host.fingerprint }

    public init(identity: MeetingIdentity, name: String, invite: SharedMeetingInvite) {
        self.invite = invite
        self.name = name
        channel = SharedMeetingChannel(meetingID: invite.meetingID, identity: identity)
    }

    /// The guest agrees on the consent screen: returns the hello to send.
    public func consent(now: Date = Date()) throws -> SharedMeetingMessage {
        guard state == .scanned else { throw MeetingTrustError.malformed("already asked to join") }
        guard !invite.isExpired(at: now) else { throw MeetingTrustError.expired }
        let consent = try SharedMeetingConsent(meetingID: meetingID, identity: channel.identity, name: name,
                                               role: "guest", consentedAt: now)
        consentLog = [consent]
        state = .waiting
        return .hello(.init(card: try channel.identity.card(),
                            proof: try channel.identity.joinProof(meetingID: meetingID, sessionNonce: invite.nonce),
                            consent: consent))
    }

    public func receive(_ welcome: SharedMeetingMessage.Welcome) throws {
        guard state == .waiting else { throw MeetingTrustError.consentRequired }
        guard welcome.consent.participant.isSameParticipant(as: invite.host),
              welcome.consent.isValid(meetingID: meetingID, role: "host") else { throw MeetingTrustError.consentRequired }
        let grant = try welcome.envelope.unwrap(as: channel.identity, from: invite.host, meetingID: meetingID)
        try channel.ring.accept(grant)
        consentLog.insert(welcome.consent, at: 0)
        state = .joined
    }

    /// What this phone keeps to finish swapping with the host later: see
    /// `SharedMeetingSwap`. Only once joined.
    public func pairing(localRef: String, now: Date = Date()) throws -> SharedMeetingPairing {
        guard state == .joined, let grant = channel.ring.current else { throw MeetingTrustError.consentRequired }
        return try SharedMeetingPairing(meetingID: meetingID, role: "guest", me: channel.identity.id, myName: name,
                                        peer: invite.host, peerName: invite.hostName, grant: grant,
                                        localRef: localRef, createdAt: now)
    }

    public func declined() {
        if state == .waiting { state = .declined }
    }

    public func receive(rekey envelope: MeetingKeyEnvelope) throws {
        guard state == .joined else { throw state == .left ? MeetingTrustError.left : MeetingTrustError.consentRequired }
        try channel.ring.accept(try envelope.unwrap(as: channel.identity, from: invite.host, meetingID: meetingID))
    }

    public func seal(_ transcript: SharedTranscript) throws -> [SharedMeetingMessage] {
        guard state == .joined else { throw state == .left ? MeetingTrustError.left : MeetingTrustError.consentRequired }
        return try channel.seal(transcript)
    }

    public func receive(_ chunk: SharedTranscriptChunk) throws -> SharedTranscript? {
        guard state == .joined else { throw state == .left ? MeetingTrustError.left : MeetingTrustError.consentRequired }
        return try channel.open(chunk, from: invite.host)
    }

    /// Leaves the meeting: returns the signed leave message. Nothing is
    /// sealed or opened afterwards.
    public func leave() throws -> SharedMeetingMessage {
        state = .left
        let id = channel.identity.id
        return .leave(.init(meetingID: meetingID, participantID: id,
                            signature: try channel.identity.sign(
                                purpose: .leave,
                                fields: SharedMeetingMessage.Leave.fields(meetingID: meetingID, participantID: id))))
    }
}

extension MeetingParticipantCard {
    /// Same keys. (Two cards of one identity can differ in their
    /// signature bytes: Ed25519 signatures here are randomized.)
    public func isSameParticipant(as other: MeetingParticipantCard) -> Bool {
        signingKey == other.signingKey && agreementKey == other.agreementKey
    }
}
