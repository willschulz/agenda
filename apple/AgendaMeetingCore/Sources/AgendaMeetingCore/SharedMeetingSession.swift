import CryptoKit
import Foundation

// The shared-meeting protocol (stage 3: up to six people), independent of
// how bytes travel (`SharedMeetingLink` carries it over the local network).
// The host's device is the hub: guests link only to it, and it relays each
// guest's transcripts to the others unchanged. `SharedMeetingHub` and
// `SharedMeetingMember` are the two state machines; this file holds what
// both use: consent, the signed roster, the messages, and sealing.
// See SHARED_MEETINGS.md ("Stage 3") for the flow and the trust model.

/// How sensitive a shared meeting is. Chosen by the host in the invitation;
/// a joiner may agree to a stricter one, which raises the meeting for
/// everyone. It never goes down.
public enum SharedMeetingSensitivity: String, Codable, Comparable, Sendable, CaseIterable {
    case normal
    case sensitive

    private var rank: Int { self == .normal ? 0 : 1 }
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}

/// How a person got the join code: scanned the QR code on the host's
/// screen, or received a code the host sent by AirDrop. Known to the host
/// from which code the joiner's proof answers, not from the joiner's word.
public enum SharedMeetingArrival: String, Codable, Sendable {
    case qr
    case airdrop
}

/// One person's signed agreement to a shared meeting's terms, kept by
/// every participant as the meeting's consent log.
public struct SharedMeetingConsent: Codable, Equatable, Sendable {
    /// What is agreed: transcripts (words, timings, levels) go to everyone
    /// on the meeting's list, including people the host lets in later, who
    /// may receive the whole meeting; audio and board data never travel.
    public static let currentTerms = "transcripts-only-v2"

    public let meetingID: String
    public let participant: MeetingParticipantCard
    public let name: String
    /// "host" or "guest".
    public let role: String
    /// The sensitivity this person agreed to (signed).
    public let sensitivity: SharedMeetingSensitivity
    public let terms: String
    public let consentedAt: Date
    public let signature: Data

    static func fields(meetingID: String, signingKey: Data, name: String, role: String,
                       sensitivity: SharedMeetingSensitivity, terms: String, consentedAt: Date) -> [Data] {
        [Data(meetingID.utf8), signingKey, Data(name.utf8), Data(role.utf8), Data(sensitivity.rawValue.utf8),
         Data(terms.utf8), MeetingTrust.uint64(UInt64(max(0, consentedAt.timeIntervalSince1970 * 1000).rounded()))]
    }

    var fields: [Data] {
        Self.fields(meetingID: meetingID, signingKey: participant.signingKey, name: name, role: role,
                    sensitivity: sensitivity, terms: terms, consentedAt: consentedAt)
    }

    /// As decoded (tests build tampered ones with it).
    init(meetingID: String, participant: MeetingParticipantCard, name: String, role: String,
         sensitivity: SharedMeetingSensitivity, terms: String, consentedAt: Date, signature: Data) {
        self.meetingID = meetingID
        self.participant = participant
        self.name = name
        self.role = role
        self.sensitivity = sensitivity
        self.terms = terms
        self.consentedAt = consentedAt
        self.signature = signature
    }

    public init(meetingID: String, identity: MeetingIdentity, name: String, role: String,
                sensitivity: SharedMeetingSensitivity = .normal, consentedAt: Date = Date()) throws {
        self.meetingID = meetingID
        participant = try identity.card()
        self.name = String(name.prefix(40))
        self.role = role
        self.sensitivity = sensitivity
        terms = Self.currentTerms
        // Millisecond precision, the same on every end after encoding.
        self.consentedAt = Date(timeIntervalSince1970: (consentedAt.timeIntervalSince1970 * 1000).rounded() / 1000)
        signature = try identity.sign(purpose: .consent, fields: Self.fields(
            meetingID: meetingID, signingKey: participant.signingKey, name: self.name, role: role,
            sensitivity: sensitivity, terms: Self.currentTerms, consentedAt: self.consentedAt))
    }

    /// Signed by its participant, for `meetingID`, in `role`, on the current terms.
    public func isValid(meetingID expected: String, role expectedRole: String) -> Bool {
        meetingID == expected && role == expectedRole && terms == Self.currentTerms && !name.isEmpty
            && MeetingTrust.verify(signature: signature, purpose: .consent, fields: fields,
                                   signingKey: participant.signingKey)
    }
}

/// Who is in a shared meeting, signed by the host: every member's card and
/// own signed consent, how each arrived, and from when each receives the
/// others' transcripts. Sent to everyone on every change, with a rising
/// version. A member checks the host's signature and each consent, that
/// versions only rise and that sensitivity never drops. Guests can't
/// compare fingerprints with each other: they rely on the host's approval.
public struct SharedMeetingRoster: Codable, Equatable, Sendable {
    public struct Member: Codable, Equatable, Sendable {
        public let consent: SharedMeetingConsent
        /// How they got the code; nil for the host.
        public let arrival: SharedMeetingArrival?
        /// Unix milliseconds: they receive only words said from then on
        /// (the host chose "Only from now" when letting them in). Nil: the
        /// whole meeting (the default; catching up is a feature).
        public let from: Int64?

        public var card: MeetingParticipantCard { consent.participant }
        public var id: String { consent.participant.id }
        public var name: String { consent.name }
        public var isHost: Bool { consent.role == "host" }
        public var fromDate: Date? { from.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } }

        public init(consent: SharedMeetingConsent, arrival: SharedMeetingArrival?, from: Int64?) {
            self.consent = consent
            self.arrival = arrival
            self.from = from
        }

        var fields: [Data] {
            [consent.signature, consent.participant.signingKey, consent.participant.agreementKey,
             Data((arrival?.rawValue ?? "").utf8), from.map { MeetingTrust.uint64(UInt64(max(0, $0))) } ?? Data()]
        }
    }

    public let meetingID: String
    public let version: UInt32
    public let epoch: UInt32
    public let sensitivity: SharedMeetingSensitivity
    /// Everyone taking part now, the host first.
    public let members: [Member]
    /// People who stopped sharing or were removed: nothing more goes to or
    /// comes from them.
    public let gone: [String]
    /// Members who have no transcript to send (their recording or its
    /// transcription failed), so nobody waits for one.
    public let empty: [String]
    public let signature: Data

    public var host: Member { members[0] }
    public var guests: [Member] { Array(members.dropFirst()) }
    public func member(_ id: String) -> Member? { members.first { $0.id == id } }
    public func contains(_ id: String) -> Bool { members.contains { $0.id == id } }

    static func fields(meetingID: String, version: UInt32, epoch: UInt32, sensitivity: SharedMeetingSensitivity,
                       members: [Member], gone: [String], empty: [String]) -> [Data] {
        var out: [Data] = [Data(meetingID.utf8), MeetingTrust.uint32(version), MeetingTrust.uint32(epoch),
                           Data(sensitivity.rawValue.utf8), MeetingTrust.uint32(UInt32(members.count))]
        for member in members { out += member.fields }
        out.append(MeetingTrust.uint32(UInt32(gone.count)))
        out += gone.map { Data($0.utf8) }
        out.append(MeetingTrust.uint32(UInt32(empty.count)))
        out += empty.map { Data($0.utf8) }
        return out
    }

    var fields: [Data] {
        Self.fields(meetingID: meetingID, version: version, epoch: epoch, sensitivity: sensitivity,
                    members: members, gone: gone, empty: empty)
    }

    /// The host signs a roster.
    init(meetingID: String, version: UInt32, epoch: UInt32, sensitivity: SharedMeetingSensitivity,
         members: [Member], gone: [String], empty: [String], host: MeetingIdentity) throws {
        self.meetingID = meetingID
        self.version = version
        self.epoch = epoch
        self.sensitivity = sensitivity
        self.members = members
        self.gone = gone
        self.empty = empty
        signature = try host.sign(purpose: .roster, fields: Self.fields(
            meetingID: meetingID, version: version, epoch: epoch, sensitivity: sensitivity,
            members: members, gone: gone, empty: empty))
    }

    /// Signed by `host` for `meetingID`: the host first and only once,
    /// every member's consent valid (guests as guests) and no stricter
    /// than the roster, no one listed twice, at most six people.
    public func verify(host: MeetingParticipantCard, meetingID expected: String) throws {
        guard meetingID == expected else { throw MeetingTrustError.wrongMeeting }
        guard let first = members.first, first.isHost, first.card.isSameParticipant(as: host) else {
            throw MeetingTrustError.wrongHost
        }
        guard MeetingTrust.verify(signature: signature, purpose: .roster, fields: fields,
                                  signingKey: host.signingKey) else { throw MeetingTrustError.badSignature }
        guard members.count <= SharedMeetingInvite.maxCapacity,
              Set(members.map(\.id)).count == members.count,
              Set(gone).isDisjoint(with: members.map(\.id)) else { throw MeetingTrustError.malformed("roster") }
        for (index, member) in members.enumerated() {
            guard member.consent.isValid(meetingID: meetingID, role: index == 0 ? "host" : "guest") else {
                throw MeetingTrustError.consentRequired
            }
            guard member.consent.sensitivity <= sensitivity else { throw MeetingTrustError.malformed("sensitivity") }
        }
    }

    /// Whether `newer` may replace this roster: same meeting, a higher
    /// version, an epoch that doesn't go back, sensitivity that doesn't drop.
    public func accepts(_ newer: SharedMeetingRoster) -> Bool {
        newer.meetingID == meetingID && newer.version > version && newer.epoch >= epoch
            && newer.sensitivity >= sensitivity && Set(gone).isSubset(of: newer.gone)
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
        public let roster: SharedMeetingRoster
    }

    /// Host -> member: a new roster, and with it the key for a new epoch
    /// (wrapped to this member) when the epoch moved.
    public struct Update: Codable, Equatable, Sendable {
        public let roster: SharedMeetingRoster
        public let envelope: MeetingKeyEnvelope?
    }

    /// Someone's part ends. Signed by `by`: the member itself (`done`,
    /// `stopped`), or the host (`removed` someone, `ended` for everyone).
    public struct Depart: Codable, Equatable, Sendable {
        public enum Reason: String, Codable, Sendable {
            /// Holds everything it expected and the host has its copies.
            case done
            /// Stopped sharing (Stop sharing, Stop waiting, delete, switch off).
            case stopped
            /// The host removed this member.
            case removed
            /// The host ended the meeting for everyone.
            case ended
        }

        public let meetingID: String
        public let participantID: String
        public let by: String
        public let reason: Reason
        public let signature: Data

        static func fields(meetingID: String, participantID: String, by: String, reason: Reason) -> [Data] {
            [Data(meetingID.utf8), Data(participantID.utf8), Data(by.utf8), Data(reason.rawValue.utf8)]
        }

        var fields: [Data] { Self.fields(meetingID: meetingID, participantID: participantID, by: by, reason: reason) }

        static func make(meetingID: String, participantID: String, reason: Reason,
                         signer: MeetingIdentity) throws -> Depart {
            Depart(meetingID: meetingID, participantID: participantID, by: signer.id, reason: reason,
                   signature: try signer.sign(purpose: .depart, fields: fields(
                       meetingID: meetingID, participantID: participantID, by: signer.id, reason: reason)))
        }

        func verify(signer: MeetingParticipantCard) -> Bool {
            by == signer.id && MeetingTrust.verify(signature: signature, purpose: .depart, fields: fields,
                                                   signingKey: signer.signingKey)
        }
    }

    /// A member has no transcript to send (its recording or transcription
    /// failed), so the others needn't wait for one. Signed by the member.
    public struct Empty: Codable, Equatable, Sendable {
        public let meetingID: String
        public let participantID: String
        public let signature: Data

        static func fields(meetingID: String, participantID: String) -> [Data] {
            [Data(meetingID.utf8), Data(participantID.utf8)]
        }
    }

    /// What one side holds of one sealed copy (sender -> recipient): all of
    /// it, or the pieces of the transfer under way.
    public struct Holding: Codable, Equatable, Sendable {
        public let sender: String
        public let recipient: String
        public let complete: Bool
        public let transfer: String
        public let pieces: [UInt32]

        var fields: [Data] {
            [Data(sender.utf8), Data(recipient.utf8), Data([complete ? 1 : 0]), Data(transfer.utf8),
             pieces.reduce(into: Data()) { $0.append(MeetingTrust.uint32($1)) }]
        }
    }

    /// Either side, at the start of every link and again whenever it
    /// finishes taking a copy: what it holds, so the other sends only what
    /// is missing. A member lists the copies addressed to it; the host
    /// lists, for this member, what it holds of the member's copies.
    public struct Resume: Codable, Equatable, Sendable {
        public let meetingID: String
        public let participantID: String
        /// The newest epoch the sender holds.
        public let epoch: UInt32
        /// The newest roster version the sender holds.
        public let rosterVersion: UInt32
        public let holdings: [Holding]
        public let signature: Data

        static func fields(meetingID: String, participantID: String, epoch: UInt32, rosterVersion: UInt32,
                           holdings: [Holding]) -> [Data] {
            var out = [Data(meetingID.utf8), Data(participantID.utf8), MeetingTrust.uint32(epoch),
                       MeetingTrust.uint32(rosterVersion), MeetingTrust.uint32(UInt32(holdings.count))]
            for holding in holdings { out += holding.fields }
            return out
        }

        var fields: [Data] {
            Self.fields(meetingID: meetingID, participantID: participantID, epoch: epoch,
                        rosterVersion: rosterVersion, holdings: holdings)
        }

        static func make(meetingID: String, epoch: UInt32, rosterVersion: UInt32, holdings: [Holding],
                         signer: MeetingIdentity) throws -> Resume {
            Resume(meetingID: meetingID, participantID: signer.id, epoch: epoch, rosterVersion: rosterVersion,
                   holdings: holdings, signature: try signer.sign(purpose: .resume, fields: fields(
                       meetingID: meetingID, participantID: signer.id, epoch: epoch, rosterVersion: rosterVersion,
                       holdings: holdings)))
        }

        func verify(signer: MeetingParticipantCard) -> Bool {
            participantID == signer.id && MeetingTrust.verify(signature: signature, purpose: .resume,
                                                              fields: fields, signingKey: signer.signingKey)
        }
    }

    /// Guest -> host: who I am, proof I have this code, my consent.
    case hello(Hello)
    /// Host -> new member: the host's consent, the meeting key, the roster.
    case welcome(Welcome)
    /// Host -> guest: not admitted.
    case declined
    case update(Update)
    case chunk(SharedTranscriptChunk)
    case depart(Depart)
    case empty(Empty)
    case resume(Resume)
}

/// A message for one member (the hub sends to many).
@available(macOS 14.0, iOS 17.0, *)
public struct SharedMeetingOutgoing: Equatable, Sendable {
    public let to: String
    public let message: SharedMeetingMessage
}

/// Something people should be told about ("Casey joined").
public enum SharedMeetingNotice: Equatable, Sendable {
    case joined(name: String)
    case stopped(name: String)
    case removed(name: String)
    /// The meeting became Sensitive (a joiner asked for it).
    case raisedSensitivity
    /// This device was removed by the host.
    case youWereRemoved
    /// The host ended the meeting for everyone.
    case ended
}

/// Sealing and opening this device's copies, with replay protection.
@available(macOS 14.0, iOS 17.0, *)
final class SharedMeetingChannel {
    let meetingID: String
    let identity: MeetingIdentity
    let ring: MeetingKeyRing
    private(set) var nextSeq: UInt64
    /// Highest sequence number taken from each sender.
    private(set) var lastSeq: [String: UInt64]
    /// Highest sequence number of a copy that finished arriving, per
    /// sender: what is kept across a relaunch. (A half-received transfer is
    /// lost on relaunch and resent with the same numbers, so its numbers
    /// mustn't be stored.)
    private(set) var floors: [String: UInt64]
    private var partial: [String: (sender: String, count: UInt32, pieces: [UInt32: Data])] = [:]
    /// The transfer each sender started last (to this device).
    private var latestTransfer: [String: String] = [:]

    init(meetingID: String, identity: MeetingIdentity, nextSeq: UInt64 = 1, lastSeq: [String: UInt64] = [:]) {
        self.meetingID = meetingID
        self.identity = identity
        self.nextSeq = max(1, nextSeq)
        self.lastSeq = lastSeq
        floors = lastSeq
        ring = MeetingKeyRing(meetingID: meetingID)
    }

    /// The transfer from `senderID` under way, and the pieces of it held.
    func held(from senderID: String) -> (transfer: String, pieces: [UInt32])? {
        guard let transfer = latestTransfer[senderID], let entry = partial[transfer] else { return nil }
        return (transfer, entry.pieces.keys.sorted())
    }

    /// Drops what was held of `senderID`'s copy (they left).
    func forget(sender senderID: String) {
        if let transfer = latestTransfer.removeValue(forKey: senderID) { partial[transfer] = nil }
    }

    /// One copy of `transcript` for `recipient`, sealed under the current
    /// epoch, addressed to it (`AGTX2`).
    func seal(_ transcript: SharedTranscript, for recipient: String) throws -> [SharedTranscriptChunk] {
        guard let grant = ring.current else { throw MeetingTrustError.consentRequired }
        guard transcript.meetingID == meetingID, transcript.senderID == identity.id else {
            throw MeetingTrustError.wrongMeeting
        }
        guard recipient != identity.id else { throw MeetingTrustError.wrongRecipient }
        let plain = try Self.encoder.encode(transcript)
        let size = SharedTranscriptChunk.pieceSize
        let count = max(1, (plain.count + size - 1) / size)
        guard count <= SharedTranscriptChunk.maxChunks else { throw MeetingTrustError.malformed("transcript too large") }
        let transfer = UUID().uuidString
        return try (0..<count).map { index in
            let piece = plain.subdata(in: (index * size)..<min(plain.count, (index + 1) * size))
            defer { nextSeq += 1 }
            return try SharedTranscriptChunk.seal(
                piece: piece, grant: grant, sender: identity, recipient: recipient, seq: nextSeq,
                transfer: transfer, index: UInt32(index), count: UInt32(count))
        }
    }

    /// Checks `chunk` from `sender` and returns the transcript once its
    /// last piece has arrived. Checks, in order: format, meeting, sender,
    /// recipient (this device), signature, key, sequence, decryption.
    ///
    /// Sequence: a new transfer must start above every number taken from
    /// that sender; a gap in the current transfer may be filled (pieces
    /// can arrive out of order through the host's relay), and a piece
    /// already held is ignored. Any epoch this device holds a key for is
    /// accepted: a copy sealed before someone else left is still meant for
    /// this device, and the sender is checked against the current roster.
    func open(_ chunk: SharedTranscriptChunk, from sender: MeetingParticipantCard) throws -> SharedTranscript? {
        guard chunk.format == SharedTranscriptChunk.currentFormat else {
            throw MeetingTrustError.unsupportedVersion(chunk.format)
        }
        guard chunk.meetingID == meetingID else { throw MeetingTrustError.wrongMeeting }
        guard chunk.senderID == sender.id else { throw MeetingTrustError.notAdmitted }
        guard chunk.recipientID == identity.id else { throw MeetingTrustError.wrongRecipient }
        guard chunk.verify(from: sender) else { throw MeetingTrustError.badSignature }
        guard let key = ring.key(epoch: chunk.epoch) else {
            throw MeetingTrustError.staleEpoch(current: ring.currentEpoch, offered: chunk.epoch)
        }
        guard chunk.count >= 1, chunk.count <= SharedTranscriptChunk.maxChunks, chunk.index < chunk.count else {
            throw MeetingTrustError.malformed("chunk index")
        }
        let last = lastSeq[sender.id, default: 0]
        let current = latestTransfer[sender.id]
        if chunk.transfer != current {
            guard chunk.seq > last else { throw MeetingTrustError.replayed(chunk.seq) }
        } else if let entry = partial[chunk.transfer], entry.pieces[chunk.index] != nil {
            return nil
        }
        let piece = try chunk.open(with: key)
        lastSeq[sender.id] = max(last, chunk.seq)
        if chunk.transfer != current {
            // A fresh transfer (resealed after the sender relaunched, or
            // after a key change): drop what was held of the old one.
            if let old = current { partial[old] = nil }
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
        latestTransfer[sender.id] = nil
        floors[sender.id] = lastSeq[sender.id]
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

extension MeetingParticipantCard {
    /// Same keys. (Two cards of one identity can differ in their
    /// signature bytes: Ed25519 signatures here are randomized.)
    public func isSameParticipant(as other: MeetingParticipantCard) -> Bool {
        signingKey == other.signingKey && agreementKey == other.agreementKey
    }
}
