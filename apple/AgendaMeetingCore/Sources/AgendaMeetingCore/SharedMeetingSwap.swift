import CryptoKit
import Foundation
import Security

// Swapping later (stage 2): after two phones have joined a shared meeting,
// each keeps a small pairing record so that, if the link drops, an app is
// relaunched, or one phone finishes transcribing long after the other,
// they can find each other again on the local network and finish the swap.
// No relay, no iCloud. See SHARED_MEETINGS.md ("Stage 2").

/// What one phone keeps, per shared meeting, to finish the swap later: who
/// the other person is (their signed card), the meeting key it already
/// received or made, and how far the swap got. Stored in the keychain
/// (`KeychainSharedMeetingPairingStore`), on this device only, for at most
/// `lifetime`; wiped once the swap is done, on leaving, or when the
/// meeting is deleted or shredded.
public struct SharedMeetingPairing: Codable, Equatable, Sendable {
    public static let currentFormat = "agenda-shared-pairing-1"
    /// How long two phones have to finish swapping.
    public static let lifetime: TimeInterval = 24 * 60 * 60

    public let format: String
    /// The shared meeting (the host's session id).
    public let meetingID: String
    /// "host" or "guest": the host listens for the reconnect, the guest
    /// dials it.
    public let role: String
    /// This phone's participant id.
    public let me: String
    public let myName: String
    public let peer: MeetingParticipantCard
    public let peerName: String
    public let epoch: UInt32
    /// The meeting key of `epoch` (32 bytes).
    let key: Data
    /// The app's own id for its recording of this meeting.
    public let localRef: String
    public let createdAt: Date
    public let expiresAt: Date
    /// The next sequence number this phone seals with (so numbers keep
    /// rising across a relaunch).
    public internal(set) var nextSeq: UInt64 = 1
    /// The other's last sequence number taken, once its transcript is in.
    public internal(set) var peerFloor: UInt64 = 0
    /// The other's whole transcript has arrived here.
    public internal(set) var received = false
    /// The other said it has this phone's whole transcript.
    public internal(set) var delivered = false

    public var isDone: Bool { received && delivered }
    public var isHost: Bool { role == "host" }
    public func isExpired(at now: Date = Date()) -> Bool { now >= expiresAt }

    public init(meetingID: String, role: String, me: String, myName: String, peer: MeetingParticipantCard,
                peerName: String, grant: MeetingKeyGrant, localRef: String, createdAt: Date = Date(),
                lifetime: TimeInterval = lifetime) throws {
        guard grant.meetingID == meetingID, grant.epoch >= 1 else { throw MeetingTrustError.wrongMeeting }
        guard role == "host" || role == "guest" else { throw MeetingTrustError.malformed("role") }
        format = Self.currentFormat
        self.meetingID = meetingID
        self.role = role
        self.me = me
        self.myName = myName
        self.peer = peer
        self.peerName = peerName
        epoch = grant.epoch
        key = grant.key.withUnsafeBytes { Data($0) }
        self.localRef = localRef
        self.createdAt = createdAt
        expiresAt = createdAt.addingTimeInterval(lifetime)
    }

    var grant: MeetingKeyGrant { MeetingKeyGrant(meetingID: meetingID, epoch: epoch, key: SymmetricKey(data: key)) }

    /// The reconnect link's TLS pre-shared key: HKDF-SHA256 of the meeting
    /// key, bound to the meeting and epoch. Only the two people who joined
    /// hold the meeting key; the QR code's link secret plays no part.
    public var resumeKey: SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: key), salt: Data("agenda-shared-meeting-resume-v1".utf8),
            info: MeetingTrust.message(purpose: .resume, fields: [Data(meetingID.utf8), MeetingTrust.uint32(epoch)]),
            outputByteCount: 32)
    }

    /// The host's reconnect Bonjour name: `agenda-` + 12 hex digits derived
    /// from the meeting key, so it looks like any join code's name and
    /// can't be linked to this meeting's code by someone without the key.
    public var serviceName: String {
        let bytes = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: key), salt: Data("agenda-shared-meeting-resume-name-v1".utf8),
            info: Data(meetingID.utf8), outputByteCount: 6)
        return "agenda-" + bytes.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }
}

/// Where pairing records live. One per shared meeting, keyed by its id.
public protocol SharedMeetingPairingStore: AnyObject {
    func save(_ pairing: SharedMeetingPairing) throws
    func pairing(meetingID: String) throws -> SharedMeetingPairing?
    func all() throws -> [SharedMeetingPairing]
    func delete(meetingID: String) throws
}

extension SharedMeetingPairingStore {
    /// Deletes expired records (and unreadable ones); returns the rest.
    @discardableResult
    public func purgeExpired(now: Date = Date()) -> [SharedMeetingPairing] {
        guard let records = try? all() else { return [] }
        var kept: [SharedMeetingPairing] = []
        for record in records {
            if record.isExpired(at: now) || record.format != SharedMeetingPairing.currentFormat {
                try? delete(meetingID: record.meetingID)
            } else {
                kept.append(record)
            }
        }
        return kept
    }

    /// Deletes every record (the Labs switch turned off).
    public func deleteAll() {
        for record in (try? all()) ?? [] { try? delete(meetingID: record.meetingID) }
    }
}

/// Tests and simulators without a keychain.
public final class MemorySharedMeetingPairingStore: SharedMeetingPairingStore, @unchecked Sendable {
    private var records: [String: SharedMeetingPairing] = [:]
    private let lock = NSLock()

    public init() {}

    public func save(_ pairing: SharedMeetingPairing) throws {
        lock.lock(); defer { lock.unlock() }
        records[pairing.meetingID] = pairing
    }

    public func pairing(meetingID: String) throws -> SharedMeetingPairing? {
        lock.lock(); defer { lock.unlock() }
        return records[meetingID]
    }

    public func all() throws -> [SharedMeetingPairing] {
        lock.lock(); defer { lock.unlock() }
        return records.values.sorted { $0.createdAt < $1.createdAt }
    }

    public func delete(meetingID: String) throws {
        lock.lock(); defer { lock.unlock() }
        records[meetingID] = nil
    }
}

/// Pairing records in the Data Protection keychain: generic passwords,
/// service `Agenda shared meeting pairing`, account = meeting id, this
/// device only (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, not
/// synchronizable), so they never reach iCloud Keychain or a backup that
/// restores to another device. Like `KeychainParticipantIdentityStore`, it
/// never falls back to the login keychain.
public final class KeychainSharedMeetingPairingStore: SharedMeetingPairingStore, @unchecked Sendable {
    public static let service = "Agenda shared meeting pairing"
    public let accessGroup: String?

    public init(accessGroup: String? = nil) {
        self.accessGroup = accessGroup
    }

    private func base(_ account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    /// Whether this process can write to the Data Protection keychain:
    /// writes and deletes a probe item (a lookup alone can succeed in
    /// unsigned builds whose writes then fail).
    public func probe() -> KeychainMeetingKeyStore.Capability {
        let account = "probe-" + UUID().uuidString
        var item = base(account)
        item[kSecValueData as String] = Data([0])
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        SecItemDelete(base(account) as CFDictionary)
        switch status {
        case errSecSuccess: return .ok
        case errSecMissingEntitlement, errSecNoSuchKeychain, errSecInteractionNotAllowed: return .noKeychain
        default: return .error
        }
    }

    public func save(_ pairing: SharedMeetingPairing) throws {
        let data = try JSONEncoder().encode(pairing)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(base(pairing.meetingID) as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = base(pairing.meetingID)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrLabel as String] = Self.service
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw MeetingTrustError.keychain(added) }
        default:
            throw MeetingTrustError.keychain(status)
        }
    }

    public func pairing(meetingID: String) throws -> SharedMeetingPairing? {
        var query = base(meetingID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data else { throw MeetingTrustError.keychain(errSecDecode) }
            guard let record = try? JSONDecoder().decode(SharedMeetingPairing.self, from: data) else {
                try? delete(meetingID: meetingID)
                return nil
            }
            return record
        case errSecItemNotFound:
            return nil
        default:
            throw MeetingTrustError.keychain(status)
        }
    }

    public func all() throws -> [SharedMeetingPairing] {
        // Accounts first, then each record (returning data for many items
        // at once isn't allowed everywhere).
        var query = base()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            let items = out as? [[String: Any]] ?? []
            return try items.compactMap { $0[kSecAttrAccount as String] as? String }
                .compactMap { try pairing(meetingID: $0) }
                .sorted { $0.createdAt < $1.createdAt }
        case errSecItemNotFound:
            return []
        default:
            throw MeetingTrustError.keychain(status)
        }
    }

    public func delete(meetingID: String) throws {
        let status = SecItemDelete(base(meetingID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw MeetingTrustError.keychain(status) }
    }
}

/// Finishing one shared meeting's swap, over as many links as it takes.
/// Built from a pairing right after joining and again after a relaunch.
///
/// On every link, each side first sends `status()` (a signed `resume`:
/// whether it holds the other's whole transcript, else which pieces of the
/// transfer under way). The other answers with only the chunks missing
/// (`receive(_ status:)`). A completed transcript is answered with a fresh
/// status, which tells the sender it was delivered. Sequence numbers keep
/// rising across links and relaunches; once a transcript is in, every
/// further chunk is refused. Once a side leaves, nothing more is sealed or
/// opened and the pairing is wiped.
@available(macOS 14.0, iOS 17.0, *)
public final class SharedMeetingSwap {
    public private(set) var pairing: SharedMeetingPairing
    /// This phone's transcript, sealed (once ready): resent piece by piece
    /// as the other reports what it lacks.
    public private(set) var outbox: [SharedTranscriptChunk] = []
    public private(set) var left = false
    /// The other's latest status on the current link (`linkClosed` clears it).
    private var peerStatus: SharedMeetingMessage.Resume?
    /// Pieces already sent on the current link.
    private var sentOnLink: Set<UInt32> = []
    let channel: SharedMeetingChannel
    private let store: SharedMeetingPairingStore?

    public var meetingID: String { pairing.meetingID }
    public var peerName: String { pairing.peerName }
    public var hasTranscriptReady: Bool { !outbox.isEmpty }

    /// Refuses an expired pairing (and wipes it from `store`), or one made
    /// by another identity.
    public init(pairing: SharedMeetingPairing, identity: MeetingIdentity, store: SharedMeetingPairingStore? = nil,
                now: Date = Date()) throws {
        guard !pairing.isExpired(at: now) else {
            try? store?.delete(meetingID: pairing.meetingID)
            throw MeetingTrustError.expired
        }
        guard pairing.format == SharedMeetingPairing.currentFormat else {
            throw MeetingTrustError.unsupportedVersion(pairing.format)
        }
        guard pairing.me == identity.id else { throw MeetingTrustError.wrongRecipient }
        self.pairing = pairing
        self.store = store
        channel = SharedMeetingChannel(meetingID: pairing.meetingID, identity: identity, nextSeq: pairing.nextSeq,
                                       lastSeq: [pairing.peer.id: pairing.peerFloor])
        try channel.ring.accept(pairing.grant)
        try store?.save(pairing)
    }

    /// This phone's swap status, to send at the start of every link.
    public func status() throws -> SharedMeetingMessage {
        guard !left else { throw MeetingTrustError.left }
        let held = pairing.received ? nil : channel.held(from: pairing.peer.id)
        let fields = SharedMeetingMessage.Resume.fields(
            meetingID: pairing.meetingID, participantID: pairing.me, epoch: pairing.epoch,
            complete: pairing.received, transfer: held?.transfer ?? "", pieces: held?.pieces ?? [])
        return .resume(.init(meetingID: pairing.meetingID, participantID: pairing.me, epoch: pairing.epoch,
                             complete: pairing.received, transfer: held?.transfer ?? "",
                             pieces: held?.pieces ?? [],
                             signature: try channel.identity.sign(purpose: .resume, fields: fields)))
    }

    /// Seals this phone's transcript into the outbox (once). Returns the
    /// chunks to send now: those the other is known to lack on this link.
    public func prepare(_ transcript: SharedTranscript, now: Date = Date()) throws -> [SharedMeetingMessage] {
        try checkUsable(now: now)
        guard outbox.isEmpty, !pairing.delivered else { return pending() }
        outbox = try channel.seal(transcript).compactMap { if case .chunk(let c) = $0 { return c } else { return nil } }
        pairing.nextSeq = channel.nextSeq
        try store?.save(pairing)
        return pending()
    }

    /// The other's status: notes whether it has this phone's transcript and
    /// returns only the chunks it still lacks.
    public func receive(_ status: SharedMeetingMessage.Resume, now: Date = Date()) throws -> [SharedMeetingMessage] {
        try checkUsable(now: now)
        guard status.meetingID == pairing.meetingID else { throw MeetingTrustError.wrongMeeting }
        guard status.participantID == pairing.peer.id else { throw MeetingTrustError.notAdmitted }
        guard MeetingTrust.verify(signature: status.signature, purpose: .resume, fields: status.fields,
                                  signingKey: pairing.peer.signingKey) else { throw MeetingTrustError.badSignature }
        guard status.epoch == pairing.epoch else {
            throw MeetingTrustError.staleEpoch(current: pairing.epoch, offered: status.epoch)
        }
        peerStatus = status
        if status.complete, !pairing.delivered {
            pairing.delivered = true
            try store?.save(pairing)
        }
        return pending()
    }

    /// Chunks of the outbox the other lacks, by its latest status on this
    /// link, not yet sent on it. Empty before a status has arrived.
    public func pending() -> [SharedMeetingMessage] {
        guard !left, let status = peerStatus, !status.complete, !pairing.delivered, let first = outbox.first
        else { return [] }
        let held = status.transfer == first.transfer ? Set(status.pieces) : []
        let missing = outbox.filter { !held.contains($0.index) && !sentOnLink.contains($0.index) }
        sentOnLink.formUnion(missing.map(\.index))
        return missing.map { .chunk($0) }
    }

    /// A chunk from the other; the transcript once its last piece is in
    /// (recorded in the pairing, so it's never taken twice).
    public func receive(_ chunk: SharedTranscriptChunk, now: Date = Date()) throws -> SharedTranscript? {
        try checkUsable(now: now)
        guard !pairing.received else { throw MeetingTrustError.replayed(chunk.seq) }
        guard let transcript = try channel.open(chunk, from: pairing.peer) else { return nil }
        pairing.received = true
        pairing.peerFloor = channel.lastSeq[pairing.peer.id] ?? pairing.peerFloor
        try store?.save(pairing)
        return transcript
    }

    /// The link closed: the next one starts with fresh statuses.
    public func linkClosed() {
        peerStatus = nil
        sentOnLink = []
    }

    /// Leaves (the swap is done, or this person stopped sharing): the
    /// signed leave to send, if a link is up. The pairing is wiped.
    public func leave() throws -> SharedMeetingMessage {
        left = true
        forget()
        let fields = SharedMeetingMessage.Leave.fields(meetingID: pairing.meetingID, participantID: pairing.me)
        return .leave(.init(meetingID: pairing.meetingID, participantID: pairing.me,
                            signature: try channel.identity.sign(purpose: .leave, fields: fields)))
    }

    /// The other left: nothing more is taken from them; the pairing is wiped.
    public func receive(_ leave: SharedMeetingMessage.Leave) throws {
        guard leave.meetingID == pairing.meetingID, leave.participantID == pairing.peer.id else {
            throw MeetingTrustError.notAdmitted
        }
        guard MeetingTrust.verify(signature: leave.signature, purpose: .leave,
                                  fields: SharedMeetingMessage.Leave.fields(meetingID: leave.meetingID,
                                                                            participantID: leave.participantID),
                                  signingKey: pairing.peer.signingKey) else { throw MeetingTrustError.badSignature }
        left = true
        forget()
    }

    /// Wipes the stored pairing and the outbox.
    public func forget() {
        outbox = []
        linkClosed()
        try? store?.delete(meetingID: pairing.meetingID)
    }

    private func checkUsable(now: Date) throws {
        guard !left else { throw MeetingTrustError.left }
        guard !pairing.isExpired(at: now) else {
            left = true
            forget()
            throw MeetingTrustError.expired
        }
    }
}
