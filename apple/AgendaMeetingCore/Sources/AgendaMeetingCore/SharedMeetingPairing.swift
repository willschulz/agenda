import CryptoKit
import Foundation
import Security

// Finishing a shared meeting later: once someone has joined, each device
// keeps a small pairing record so that, if a link drops, an app is
// relaunched, or one device finishes transcribing long after the others,
// the guests find the host again on the local network and the swap
// finishes where it stopped. No relay but the host, no iCloud. See
// SHARED_MEETINGS.md ("Stage 3").

/// What one device keeps, per shared meeting, to finish the swap later: the
/// latest roster the host signed, the meeting keys it holds, and how far
/// the swap got. Stored in the keychain (`KeychainSharedMeetingPairingStore`),
/// on this device only, for at most `lifetime`; wiped once its part is
/// done, on leaving or removal, or when the meeting is deleted or shredded.
/// Never a transcript: those are resealed from the meeting after a relaunch.
public struct SharedMeetingPairing: Codable, Equatable, Sendable {
    public static let currentFormat = "agenda-shared-pairing-2"
    /// How long a shared meeting has to finish swapping.
    public static let lifetime: TimeInterval = 24 * 60 * 60

    public let format: String
    /// The shared meeting (the host's session id).
    public let meetingID: String
    /// "host" or "guest": the host listens for reconnects, guests dial it.
    public let role: String
    /// This device's participant id.
    public let me: String
    public let myName: String
    /// The host's card (the one in the code a guest scanned).
    public let hostCard: MeetingParticipantCard
    /// The app's own id for its recording of this meeting.
    public let localRef: String
    public let createdAt: Date
    public let expiresAt: Date
    /// The newest roster the host signed (the host's own, on the host).
    public internal(set) var roster: SharedMeetingRoster
    /// Meeting keys held, by epoch (32 bytes each).
    var keys: [UInt32: Data]
    /// The next sequence number this device seals with (rising across a
    /// relaunch).
    public internal(set) var nextSeq: UInt64 = 1
    /// Highest sequence number taken from each sender.
    public internal(set) var lastSeq: [String: UInt64] = [:]
    /// Senders whose whole copy has arrived here.
    public internal(set) var received: [String] = []
    /// Guest: recipients whose copy of this device's transcript the host
    /// holds. Host: guests that hold the host's copy.
    public internal(set) var delivered: [String] = []
    /// This device told the others it has no transcript.
    public internal(set) var sentEmpty = false
    /// Host: relayed copies the recipient confirmed, as "sender>recipient".
    public internal(set) var relayed: [String] = []
    /// Host: guests that finished (`depart done`).
    public internal(set) var done: [String] = []
    /// Host: the newest epoch each guest is known to hold (it listens on
    /// those epochs' reconnect names for guests that missed a key change).
    public internal(set) var memberEpochs: [String: UInt32] = [:]

    public var isHost: Bool { role == "host" }
    public func isExpired(at now: Date = Date()) -> Bool { now >= expiresAt }
    public var currentEpoch: UInt32 { keys.keys.max() ?? 0 }

    init(meetingID: String, role: String, me: String, myName: String, hostCard: MeetingParticipantCard,
         roster: SharedMeetingRoster, grant: MeetingKeyGrant, localRef: String, createdAt: Date = Date(),
         lifetime: TimeInterval = lifetime) throws {
        guard grant.meetingID == meetingID, grant.epoch >= 1 else { throw MeetingTrustError.wrongMeeting }
        guard role == "host" || role == "guest" else { throw MeetingTrustError.malformed("role") }
        format = Self.currentFormat
        self.meetingID = meetingID
        self.role = role
        self.me = me
        self.myName = myName
        self.hostCard = hostCard
        self.roster = roster
        keys = [grant.epoch: grant.key.withUnsafeBytes { Data($0) }]
        self.localRef = localRef
        self.createdAt = createdAt
        expiresAt = createdAt.addingTimeInterval(lifetime)
    }

    func grant(epoch: UInt32) -> MeetingKeyGrant? {
        keys[epoch].map { MeetingKeyGrant(meetingID: meetingID, epoch: epoch, key: SymmetricKey(data: $0)) }
    }

    /// The reconnect link's TLS pre-shared key for `epoch`: HKDF-SHA256 of
    /// that epoch's meeting key, bound to the meeting and epoch. Only
    /// members who held that key can complete the handshake; the QR code's
    /// link secret plays no part.
    public func resumeKey(epoch: UInt32) -> SymmetricKey? {
        keys[epoch].map {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: $0), salt: Data("agenda-shared-meeting-resume-v2".utf8),
                info: MeetingTrust.message(purpose: .resume, fields: [Data(meetingID.utf8), MeetingTrust.uint32(epoch)]),
                outputByteCount: 32)
        }
    }

    /// The host's reconnect Bonjour name for `epoch`: `agenda-` + 12 hex
    /// digits derived from that epoch's key, so it looks like any join
    /// code's name and can't be linked to the meeting without the key.
    public func serviceName(epoch: UInt32) -> String? {
        keys[epoch].map { key in
            let bytes = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: key), salt: Data("agenda-shared-meeting-resume-name-v2".utf8),
                info: Data(meetingID.utf8) + MeetingTrust.uint32(epoch), outputByteCount: 6)
            return "agenda-" + bytes.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        }
    }

    /// Host: the epochs to listen on, newest first: the current one, and
    /// any older one a guest still in the meeting may be stuck on.
    public var listeningEpochs: [UInt32] {
        let active = Set(roster.guests.map(\.id)).subtracting(done)
        let behind = active.compactMap { memberEpochs[$0] }.filter { keys[$0] != nil }
        return Array(Set(behind + [currentEpoch])).sorted(by: >)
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

/// Where the host keeps sealed copies on their way from one guest to
/// another (`AGTX2` chunks, ciphertext only), so a copy survives the host
/// relaunching before its recipient returns. Only the latest transfer per
/// sender and recipient is kept. Deleted on delivery, when either person
/// leaves, and with the pairing.
public protocol SharedMeetingSpool: AnyObject {
    func put(_ chunk: SharedTranscriptChunk) throws
    /// The latest transfer's chunks from `sender` to `recipient`, by index.
    func chunks(sender: String, recipient: String) -> [SharedTranscriptChunk]
    /// Drops every copy from or to `participant`.
    func drop(participant: String)
    func drop(sender: String, recipient: String)
    func dropAll()
}

extension SharedMeetingSpool {
    /// Whether the latest transfer from `sender` to `recipient` is all here.
    func isComplete(sender: String, recipient: String) -> Bool {
        let held = chunks(sender: sender, recipient: recipient)
        guard let first = held.first else { return false }
        return held.count == Int(first.count)
    }
}

/// Tests and simulators.
public final class MemorySharedMeetingSpool: SharedMeetingSpool, @unchecked Sendable {
    private var held: [String: [SharedTranscriptChunk]] = [:]
    private let lock = NSLock()

    public init() {}

    private static func key(_ sender: String, _ recipient: String) -> String { sender + ">" + recipient }

    public func put(_ chunk: SharedTranscriptChunk) throws {
        lock.lock(); defer { lock.unlock() }
        let key = Self.key(chunk.senderID, chunk.recipientID)
        var list = held[key] ?? []
        if let first = list.first, first.transfer != chunk.transfer {
            // Keep only the newer transfer.
            guard chunk.seq > first.seq else { return }
            list = []
        }
        guard !list.contains(where: { $0.index == chunk.index }) else { return }
        list.append(chunk)
        held[key] = list.sorted { $0.index < $1.index }
    }

    public func chunks(sender: String, recipient: String) -> [SharedTranscriptChunk] {
        lock.lock(); defer { lock.unlock() }
        return held[Self.key(sender, recipient)] ?? []
    }

    public func drop(participant: String) {
        lock.lock(); defer { lock.unlock() }
        held = held.filter { key, _ in
            let parts = key.split(separator: ">", omittingEmptySubsequences: false).map(String.init)
            return !parts.contains(participant)
        }
    }

    public func drop(sender: String, recipient: String) {
        lock.lock(); defer { lock.unlock() }
        held[Self.key(sender, recipient)] = nil
    }

    public func dropAll() {
        lock.lock(); defer { lock.unlock() }
        held = [:]
    }

    public var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return held.isEmpty
    }
}

/// The spool on disk: one folder (in the host's meeting folder, excluded
/// from backup), one JSON file per chunk, protected while the phone is
/// locked. Ciphertext only, under keys that live in the pairing record.
public final class FileSharedMeetingSpool: SharedMeetingSpool, @unchecked Sendable {
    public let folder: URL
    private let memory = MemorySharedMeetingSpool()
    private let lock = NSLock()

    /// Loads what an earlier run left in `folder`.
    public init(folder: URL) {
        self.folder = folder
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".json") {
            if let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
               let chunk = try? JSONDecoder().decode(SharedTranscriptChunk.self, from: data) {
                try? memory.put(chunk)
            }
        }
    }

    private func name(_ chunk: SharedTranscriptChunk) -> String {
        let digest = SHA256.hash(data: Data((chunk.senderID + ">" + chunk.recipientID).utf8))
        let pair = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(pair)-\(chunk.transfer)-\(chunk.index).json"
    }

    public func put(_ chunk: SharedTranscriptChunk) throws {
        lock.lock(); defer { lock.unlock() }
        let before = memory.chunks(sender: chunk.senderID, recipient: chunk.recipientID)
        try memory.put(chunk)
        let after = memory.chunks(sender: chunk.senderID, recipient: chunk.recipientID)
        guard after.contains(where: { $0.transfer == chunk.transfer && $0.index == chunk.index }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        let data = try JSONEncoder().encode(chunk)
        #if os(iOS)
        try data.write(to: folder.appendingPathComponent(name(chunk)), options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try data.write(to: folder.appendingPathComponent(name(chunk)), options: [.atomic])
        #endif
        for old in before where old.transfer != chunk.transfer {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name(old)))
        }
    }

    public func chunks(sender: String, recipient: String) -> [SharedTranscriptChunk] {
        memory.chunks(sender: sender, recipient: recipient)
    }

    private func remove(_ list: [SharedTranscriptChunk]) {
        for chunk in list { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name(chunk))) }
    }

    public func drop(participant: String) {
        lock.lock(); defer { lock.unlock() }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".json") {
            let url = folder.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url),
               let chunk = try? JSONDecoder().decode(SharedTranscriptChunk.self, from: data),
               chunk.senderID == participant || chunk.recipientID == participant {
                try? FileManager.default.removeItem(at: url)
            }
        }
        memory.drop(participant: participant)
    }

    public func drop(sender: String, recipient: String) {
        lock.lock(); defer { lock.unlock() }
        remove(memory.chunks(sender: sender, recipient: recipient))
        memory.drop(sender: sender, recipient: recipient)
    }

    public func dropAll() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: folder)
        memory.dropAll()
    }
}
