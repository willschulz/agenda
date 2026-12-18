import CryptoKit
import Foundation
import Security

/// Participant identities for shared meetings (groundwork; nothing in the
/// apps uses these yet).
///
/// Each install of Agenda gets one long-term identity: an Ed25519 signing
/// key, which says "this came from me", and a separate X25519 key-agreement
/// key, which others use to send it secrets (a meeting's key, see
/// `MeetingKeyEnvelope`). The public halves travel as a
/// `MeetingParticipantCard`, which the signing key signs so nobody can pair
/// someone's signing key with an agreement key of their own. People compare
/// `fingerprint`s (for example on both screens after scanning a QR code) to
/// know they hold the right card; the other side then keeps a
/// `TrustedParticipantRecord`.
///
/// Every signature covers `MeetingTrust.message(purpose:fields:)`: a fixed
/// context string, the purpose, and each field length-prefixed. So a
/// signature made for one purpose never verifies for another, and fields
/// can't be shifted into each other. See SHARED_MEETINGS.md.
public enum MeetingTrustError: Error, Equatable, CustomStringConvertible {
    /// Bytes that aren't a key, card or envelope of a version we read.
    case malformed(String)
    case unsupportedVersion(String)
    /// A signature didn't verify.
    case badSignature
    /// The envelope came from someone other than the host we expected.
    case wrongHost
    /// The envelope is for someone else.
    case wrongRecipient
    /// The envelope is for another meeting.
    case wrongMeeting
    /// HPKE didn't open (tampered, or not for this key).
    case decryptFailed
    /// An epoch older than the one already accepted for this meeting.
    case staleEpoch(current: UInt32, offered: UInt32)
    /// A different key for an epoch already accepted.
    case epochConflict(UInt32)
    case keychain(OSStatus)
    /// Shared meetings: from someone the host hasn't admitted (or removed).
    case notAdmitted
    /// Shared meetings: a sequence number already seen from this sender.
    case replayed(UInt64)
    /// Shared meetings: nothing is exchanged before everyone has consented.
    case consentRequired
    /// Shared meetings: the join code has expired or was already used.
    case expired
    /// Shared meetings: this participant has left the meeting.
    case left

    public var description: String {
        switch self {
        case .malformed(let what): return "malformed: \(what)"
        case .unsupportedVersion(let what): return "unsupported version: \(what)"
        case .badSignature: return "signature did not verify"
        case .wrongHost: return "not from the expected host"
        case .wrongRecipient: return "addressed to another participant"
        case .wrongMeeting: return "for another meeting"
        case .decryptFailed: return "could not be decrypted"
        case .staleEpoch(let current, let offered): return "epoch \(offered) is older than the current epoch \(current)"
        case .epochConflict(let epoch): return "a different key for epoch \(epoch)"
        case .keychain(let status): return "keychain error \(status)"
        case .notAdmitted: return "not a participant in this meeting"
        case .replayed(let seq): return "message \(seq) was already received"
        case .consentRequired: return "consent is required first"
        case .expired: return "the join code has expired or was already used"
        case .left: return "this participant has left the meeting"
        }
    }
}

// MARK: - Canonical signed bytes

public enum MeetingTrust {
    /// Bumped only with a new message layout; old signatures then stop
    /// verifying, by design.
    public static let context = "agenda-meeting-trust-v1"

    public enum Purpose: String, CaseIterable, Sendable {
        /// A participant card: the signing key vouches for the agreement key.
        case card
        /// A host wraps a meeting key to a participant.
        case keyEnvelope = "key-envelope"
        /// A joiner proves it holds its identity for one join attempt
        /// (meeting id, the host's one-time session nonce from the QR code).
        case join
        /// A participant (host included) agrees to a shared meeting's terms.
        case consent
        /// A sealed piece of a shared transcript (`SharedTranscriptChunk`).
        case transcriptChunk = "transcript-chunk"
        /// A participant leaves a shared meeting.
        case leave
        /// A participant's swap status when phones reconnect (what of the
        /// others' transcripts it already holds).
        case resume
        /// The host's signed list of who is in a shared meeting (stage 3).
        case roster
        /// Someone's part in a shared meeting ends (stage 3).
        case depart
        /// A member has no transcript to send (stage 3).
        case empty
    }

    /// `context`, the purpose and each field, every one prefixed with its
    /// length as UInt32 big-endian.
    public static func message(purpose: Purpose, fields: [Data]) -> Data {
        var out = Data()
        for part in [Data(context.utf8), Data(purpose.rawValue.utf8)] + fields {
            appendLengthPrefixed(part, to: &out)
        }
        return out
    }

    public static func verify(
        signature: Data, purpose: Purpose, fields: [Data], signingKey: Data
    ) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signingKey) else { return false }
        return key.isValidSignature(signature, for: message(purpose: purpose, fields: fields))
    }

    /// Short machine id of a signing key: base64url of the first 16 bytes
    /// of its SHA-256.
    public static func participantID(signingKey: Data) -> String {
        base64URLEncode(Data(SHA256.hash(data: signingKey).prefix(16)))
    }

    /// What people compare: the first 10 bytes (80 bits) of SHA-256 over
    /// `agenda-fingerprint-v1` and both public keys, as five groups of four
    /// lowercase hex digits, e.g. `3f9a 0c12 77be 41d0 9e05`.
    public static func fingerprint(signingKey: Data, agreementKey: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("agenda-fingerprint-v1".utf8))
        hasher.update(data: signingKey)
        hasher.update(data: agreementKey)
        let hex = hasher.finalize().prefix(10).map { String(format: "%02x", $0) }.joined()
        var groups: [String] = []
        var rest = Substring(hex)
        while !rest.isEmpty {
            groups.append(String(rest.prefix(4)))
            rest = rest.dropFirst(4)
        }
        return groups.joined(separator: " ")
    }

    static func appendLengthPrefixed(_ part: Data, to out: inout Data) {
        var length = UInt32(part.count).bigEndian
        out.append(Data(bytes: &length, count: 4))
        out.append(part)
    }

    static func uint32(_ value: UInt32) -> Data {
        var big = value.bigEndian
        return Data(bytes: &big, count: 4)
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ value: String) -> Data? {
        var value = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = value.count % 4
        if remainder != 0 { value += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: value)
    }
}

// MARK: - Identity (private) and card (public)

/// One install's long-term identity. Holds private keys: keep it in a
/// `ParticipantIdentityStore`, never in a file, the database or a log.
public struct MeetingIdentity: Sendable {
    // Type names, not secrets (gitleaks' generic-api-key rule matches them).
    public typealias SigningSecret = Curve25519.Signing.PrivateKey // gitleaks:allow
    public typealias AgreementSecret = Curve25519.KeyAgreement.PrivateKey // gitleaks:allow

    public let signingKey: SigningSecret
    public let agreementKey: AgreementSecret

    /// A new random identity.
    public init() {
        signingKey = Curve25519.Signing.PrivateKey()
        agreementKey = Curve25519.KeyAgreement.PrivateKey()
    }

    public init(signingKey: SigningSecret, agreementKey: AgreementSecret) {
        self.signingKey = signingKey
        self.agreementKey = agreementKey
    }

    /// Storage form: version byte 1, then the 32-byte signing key, then
    /// the 32-byte agreement key (raw representations).
    public var rawRepresentation: Data {
        var out = Data([1])
        out.append(signingKey.rawRepresentation)
        out.append(agreementKey.rawRepresentation)
        return out
    }

    public init(rawRepresentation data: Data) throws {
        let bytes = [UInt8](data)
        guard let version = bytes.first else { throw MeetingTrustError.malformed("empty identity") }
        guard version == 1 else { throw MeetingTrustError.unsupportedVersion("identity \(version)") }
        guard bytes.count == 65 else { throw MeetingTrustError.malformed("identity length \(bytes.count)") }
        do {
            signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(bytes[1..<33]))
            agreementKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(bytes[33..<65]))
        } catch {
            throw MeetingTrustError.malformed("identity keys")
        }
    }

    public var signingPublicKey: Data { signingKey.publicKey.rawRepresentation }
    public var agreementPublicKey: Data { agreementKey.publicKey.rawRepresentation }
    public var id: String { MeetingTrust.participantID(signingKey: signingPublicKey) }
    public var fingerprint: String {
        MeetingTrust.fingerprint(signingKey: signingPublicKey, agreementKey: agreementPublicKey)
    }

    /// Signs `MeetingTrust.message(purpose:fields:)`.
    public func sign(purpose: MeetingTrust.Purpose, fields: [Data]) throws -> Data {
        try signingKey.signature(for: MeetingTrust.message(purpose: purpose, fields: fields))
    }

    /// The public card to hand to others (QR code, nearby exchange).
    public func card() throws -> MeetingParticipantCard {
        let signature = try sign(purpose: .card, fields: MeetingParticipantCard.signedFields(
            signingKey: signingPublicKey, agreementKey: agreementPublicKey))
        return try MeetingParticipantCard(
            signingKey: signingPublicKey, agreementKey: agreementPublicKey, signature: signature)
    }

    /// A join proof: this identity asks to join `meetingID` in answer to
    /// the host's one-time `sessionNonce` (from the QR code), so a proof
    /// can't be replayed into another meeting or another join attempt.
    public func joinProof(meetingID: String, sessionNonce: Data) throws -> Data {
        try sign(purpose: .join, fields: MeetingTrust.joinFields(
            meetingID: meetingID, sessionNonce: sessionNonce, joinerID: id))
    }
}

extension MeetingTrust {
    static func joinFields(meetingID: String, sessionNonce: Data, joinerID: String) -> [Data] {
        [Data(meetingID.utf8), sessionNonce, Data(joinerID.utf8)]
    }

    /// Checks a join proof from `card` for this meeting and nonce.
    public static func verifyJoin(
        proof: Data, card: MeetingParticipantCard, meetingID: String, sessionNonce: Data
    ) -> Bool {
        verify(signature: proof, purpose: .join,
               fields: joinFields(meetingID: meetingID, sessionNonce: sessionNonce, joinerID: card.id),
               signingKey: card.signingKey)
    }
}

/// The public half of a `MeetingIdentity`, signed by its own signing key.
/// Construction always verifies the signature, so a card value in hand is
/// self-consistent (it says nothing about *who* it belongs to: that is what
/// comparing fingerprints is for).
public struct MeetingParticipantCard: Codable, Equatable, Hashable, Sendable {
    public static let prefix = "AGID1."

    public let signingKey: Data
    public let agreementKey: Data
    public let signature: Data

    public init(signingKey: Data, agreementKey: Data, signature: Data) throws {
        guard signingKey.count == 32, agreementKey.count == 32, signature.count == 64,
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: agreementKey)) != nil
        else { throw MeetingTrustError.malformed("card") }
        guard MeetingTrust.verify(signature: signature, purpose: .card,
                                  fields: Self.signedFields(signingKey: signingKey, agreementKey: agreementKey),
                                  signingKey: signingKey)
        else { throw MeetingTrustError.badSignature }
        self.signingKey = signingKey
        self.agreementKey = agreementKey
        self.signature = signature
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            signingKey: container.decode(Data.self, forKey: .signingKey),
            agreementKey: container.decode(Data.self, forKey: .agreementKey),
            signature: container.decode(Data.self, forKey: .signature))
    }

    static func signedFields(signingKey: Data, agreementKey: Data) -> [Data] {
        [signingKey, agreementKey]
    }

    public var id: String { MeetingTrust.participantID(signingKey: signingKey) }
    public var fingerprint: String {
        MeetingTrust.fingerprint(signingKey: signingKey, agreementKey: agreementKey)
    }

    /// Compact text form for a QR code: `AGID1.` + base64url(signing key ‖
    /// agreement key ‖ signature), 128 bytes → 177 characters.
    public var encoded: String {
        Self.prefix + MeetingTrust.base64URLEncode(signingKey + agreementKey + signature)
    }

    public init(encoded: String) throws {
        guard encoded.hasPrefix(Self.prefix) else { throw MeetingTrustError.unsupportedVersion("card") }
        guard let data = MeetingTrust.base64URLDecode(String(encoded.dropFirst(Self.prefix.count))),
              data.count == 128
        else { throw MeetingTrustError.malformed("card") }
        let bytes = [UInt8](data)
        try self.init(signingKey: Data(bytes[0..<32]), agreementKey: Data(bytes[32..<64]),
                      signature: Data(bytes[64..<128]))
    }
}

/// A participant this install has decided to trust (after comparing
/// fingerprints), with a name the user chose for them.
public struct TrustedParticipantRecord: Codable, Equatable, Identifiable, Sendable {
    public let card: MeetingParticipantCard
    public var displayName: String
    public let trustedAt: Date
    public var lastSeen: Date?

    public init(card: MeetingParticipantCard, displayName: String, trustedAt: Date = Date(), lastSeen: Date? = nil) {
        self.card = card
        self.displayName = displayName
        self.trustedAt = trustedAt
        self.lastSeen = lastSeen
    }

    public var id: String { card.id }
    public var fingerprint: String { card.fingerprint }
}

// MARK: - Storage

/// Where this install's identity lives.
public protocol ParticipantIdentityStore: AnyObject {
    func identity() throws -> MeetingIdentity?
    /// The identity, made now if there isn't one yet.
    func createIdentity() throws -> MeetingIdentity
    /// Removes the identity; returns whether there was one. Everyone who
    /// trusted it has to trust the new one afresh.
    @discardableResult func deleteIdentity() throws -> Bool
}

/// An identity in memory (tests).
public final class MemoryParticipantIdentityStore: ParticipantIdentityStore, @unchecked Sendable {
    private var stored: Data?
    private let lock = NSLock()

    public init() {}

    public func identity() throws -> MeetingIdentity? {
        lock.lock(); defer { lock.unlock() }
        return try stored.map { try MeetingIdentity(rawRepresentation: $0) }
    }

    public func createIdentity() throws -> MeetingIdentity {
        lock.lock(); defer { lock.unlock() }
        if let stored { return try MeetingIdentity(rawRepresentation: stored) }
        let identity = MeetingIdentity()
        stored = identity.rawRepresentation
        return identity
    }

    @discardableResult
    public func deleteIdentity() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { stored = nil }
        return stored != nil
    }
}

/// The identity in the Data Protection keychain: one generic password,
/// service `Agenda participant identity`, account `identity-v1`, readable
/// after first unlock and **this device only** (never synchronized through
/// iCloud Keychain and never restored to another device: each install is
/// its own participant). Separate from the crypto-shred trial's meeting
/// keys (`KeychainMeetingKeyStore`); by default it uses the app's own
/// access group, not the shared meeting-key group.
///
/// Builds without an application identifier (ad-hoc, `swift test`) can't
/// use the Data Protection keychain; `probe()` reports that.
public final class KeychainParticipantIdentityStore: ParticipantIdentityStore, @unchecked Sendable {
    public static let service = "Agenda participant identity"
    public static let account = "identity-v1"
    public let accessGroup: String?

    public init(accessGroup: String? = nil) {
        self.accessGroup = accessGroup
    }

    private var base: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    /// Whether this process can use the Data Protection keychain (a lookup
    /// that returns no data).
    public func probe() -> KeychainMeetingKeyStore.Capability {
        var query = base
        query[kSecReturnData as String] = false
        switch SecItemCopyMatching(query as CFDictionary, nil) {
        case errSecSuccess, errSecItemNotFound: return .ok
        case errSecMissingEntitlement, errSecNoSuchKeychain, errSecInteractionNotAllowed: return .noKeychain
        default: return .error
        }
    }

    public func identity() throws -> MeetingIdentity? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data else { throw MeetingTrustError.keychain(errSecDecode) }
            return try MeetingIdentity(rawRepresentation: data)
        case errSecItemNotFound:
            return nil
        default:
            throw MeetingTrustError.keychain(status)
        }
    }

    public func createIdentity() throws -> MeetingIdentity {
        if let existing = try identity() { return existing }
        let identity = MeetingIdentity()
        var item = base
        item[kSecValueData as String] = identity.rawRepresentation
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "Agenda participant identity"
        let status = SecItemAdd(item as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return identity
        case errSecDuplicateItem:
            if let existing = try self.identity() { return existing }
            throw MeetingTrustError.keychain(status)
        default:
            throw MeetingTrustError.keychain(status)
        }
    }

    @discardableResult
    public func deleteIdentity() throws -> Bool {
        let status = SecItemDelete(base as CFDictionary)
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw MeetingTrustError.keychain(status)
        }
    }
}
