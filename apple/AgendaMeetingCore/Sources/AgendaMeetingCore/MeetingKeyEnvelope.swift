import CryptoKit
import Foundation

/// A shared meeting's key, as granted to one participant: the 32-byte
/// AES-256 key that seals the meeting's AGSH1 shadows for one epoch.
public struct MeetingKeyGrant: Sendable {
    public let meetingID: String
    public let epoch: UInt32
    public let key: SymmetricKey

    public init(meetingID: String, epoch: UInt32, key: SymmetricKey) {
        self.meetingID = meetingID
        self.epoch = epoch
        self.key = key
    }

    /// The AGSH1 key name for this meeting and epoch (bound into every
    /// sealed chunk's authenticated data).
    public var keyName: String { Self.keyName(meetingID: meetingID, epoch: epoch) }

    /// The AGSH1 key name of a shared meeting's key: `s-`, the meeting id
    /// with anything but letters, digits, `.`, `_` and `-` replaced by `_`
    /// (at most 120 characters of it), `-e`, the epoch. Distinct from the
    /// trial's Mac (`m-`) and iPhone (`p-`) key names.
    public static func keyName(meetingID: String, epoch: UInt32) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return "s-" + String(String(meetingID.map { allowed.contains($0) ? $0 : "_" }).prefix(120)) + "-e\(epoch)"
    }
}

/// A meeting key wrapped by the host to one participant (format `AGKE1`).
///
/// The key is encrypted with HPKE (RFC 9180, base mode, X25519 /
/// HKDF-SHA256 / ChaCha20-Poly1305) to the recipient's agreement key. HPKE base
/// mode alone doesn't say who sent it, so the host also signs the whole
/// envelope with its Ed25519 identity key. The header (format, meeting id,
/// epoch, host signing key, recipient agreement key) is both the HPKE
/// `info` and its authenticated data, and is inside the signature, so none
/// of it can be changed: an old envelope can't be relabelled as a newer
/// epoch or another meeting, nor redirected to someone else.
@available(macOS 14.0, iOS 17.0, *)
public struct MeetingKeyEnvelope: Codable, Equatable, Sendable {
    public static let currentFormat = "AGKE1"
    static let ciphersuite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly

    public let format: String
    public let meetingID: String
    public let epoch: UInt32
    /// The host's Ed25519 public key (raw, 32 bytes).
    public let hostSigningKey: Data
    /// The recipient's X25519 public key (raw, 32 bytes).
    public let recipientAgreementKey: Data
    /// HPKE encapsulated key.
    public let encapsulatedKey: Data
    /// HPKE ciphertext of the 32-byte meeting key (+16-byte tag).
    public let ciphertext: Data
    /// Host's Ed25519 signature over the header, `encapsulatedKey` and
    /// `ciphertext` (purpose `key-envelope`).
    public let signature: Data

    static func header(format: String, meetingID: String, epoch: UInt32, hostSigningKey: Data,
                       recipientAgreementKey: Data) -> Data {
        MeetingTrust.message(purpose: .keyEnvelope, fields: headerFields(
            format: format, meetingID: meetingID, epoch: epoch,
            hostSigningKey: hostSigningKey, recipientAgreementKey: recipientAgreementKey))
    }

    static func headerFields(format: String, meetingID: String, epoch: UInt32, hostSigningKey: Data,
                             recipientAgreementKey: Data) -> [Data] {
        [Data(format.utf8), Data(meetingID.utf8), MeetingTrust.uint32(epoch), hostSigningKey, recipientAgreementKey]
    }

    var signedFields: [Data] {
        Self.headerFields(format: format, meetingID: meetingID, epoch: epoch,
                          hostSigningKey: hostSigningKey, recipientAgreementKey: recipientAgreementKey)
            + [encapsulatedKey, ciphertext]
    }

    /// Host side: wraps `grant` to `recipient`.
    public static func wrap(
        _ grant: MeetingKeyGrant, host: MeetingIdentity, to recipient: MeetingParticipantCard
    ) throws -> MeetingKeyEnvelope {
        guard grant.epoch > 0, !grant.meetingID.isEmpty else { throw MeetingTrustError.malformed("grant") }
        let keyBytes = grant.key.withUnsafeBytes { Data($0) }
        guard keyBytes.count == 32 else { throw MeetingTrustError.malformed("meeting key length") }
        let recipientKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipient.agreementKey)
        let header = header(format: currentFormat, meetingID: grant.meetingID, epoch: grant.epoch,
                            hostSigningKey: host.signingPublicKey, recipientAgreementKey: recipient.agreementKey)
        var sender = try HPKE.Sender(recipientKey: recipientKey, ciphersuite: ciphersuite, info: header)
        let ciphertext = try sender.seal(keyBytes, authenticating: header)
        let unsigned = MeetingKeyEnvelope(
            format: currentFormat, meetingID: grant.meetingID, epoch: grant.epoch,
            hostSigningKey: host.signingPublicKey, recipientAgreementKey: recipient.agreementKey,
            encapsulatedKey: sender.encapsulatedKey, ciphertext: ciphertext, signature: Data())
        let signature = try host.sign(purpose: .keyEnvelope, fields: unsigned.signedFields)
        return MeetingKeyEnvelope(
            format: unsigned.format, meetingID: unsigned.meetingID, epoch: unsigned.epoch,
            hostSigningKey: unsigned.hostSigningKey, recipientAgreementKey: unsigned.recipientAgreementKey,
            encapsulatedKey: unsigned.encapsulatedKey, ciphertext: unsigned.ciphertext, signature: signature)
    }

    public init(format: String, meetingID: String, epoch: UInt32, hostSigningKey: Data,
                recipientAgreementKey: Data, encapsulatedKey: Data, ciphertext: Data, signature: Data) {
        self.format = format
        self.meetingID = meetingID
        self.epoch = epoch
        self.hostSigningKey = hostSigningKey
        self.recipientAgreementKey = recipientAgreementKey
        self.encapsulatedKey = encapsulatedKey
        self.ciphertext = ciphertext
        self.signature = signature
    }

    /// Recipient side: checks that the envelope is for `meetingID`, comes
    /// from `host` (a card the recipient already trusts), is signed by it
    /// and addressed to `identity`, then opens it. Checks run in that order
    /// and the first failure is thrown.
    public func unwrap(
        as identity: MeetingIdentity, from host: MeetingParticipantCard, meetingID expected: String
    ) throws -> MeetingKeyGrant {
        guard format == Self.currentFormat else { throw MeetingTrustError.unsupportedVersion(format) }
        guard meetingID == expected else { throw MeetingTrustError.wrongMeeting }
        guard hostSigningKey == host.signingKey else { throw MeetingTrustError.wrongHost }
        guard MeetingTrust.verify(signature: signature, purpose: .keyEnvelope, fields: signedFields,
                                  signingKey: host.signingKey)
        else { throw MeetingTrustError.badSignature }
        guard recipientAgreementKey == identity.agreementPublicKey else { throw MeetingTrustError.wrongRecipient }
        guard epoch > 0 else { throw MeetingTrustError.malformed("epoch 0") }
        let header = Self.header(format: format, meetingID: meetingID, epoch: epoch,
                                 hostSigningKey: hostSigningKey, recipientAgreementKey: recipientAgreementKey)
        let plain: Data
        do {
            var recipient = try HPKE.Recipient(privateKey: identity.agreementKey, ciphersuite: Self.ciphersuite,
                                               info: header, encapsulatedKey: encapsulatedKey)
            plain = try recipient.open(ciphertext, authenticating: header)
        } catch {
            throw MeetingTrustError.decryptFailed
        }
        guard plain.count == 32 else { throw MeetingTrustError.malformed("meeting key length") }
        return MeetingKeyGrant(meetingID: meetingID, epoch: epoch, key: SymmetricKey(data: plain))
    }
}

/// One meeting's keys by epoch, on the host or a participant.
///
/// The host calls `rotate()` to start a new epoch (for example when someone
/// leaves) and wraps the new grant to everyone still in the meeting. A
/// participant passes each unwrapped grant to `accept(_:)`, which never
/// moves backwards: an epoch below the current one is refused, and a
/// different key for an epoch it already holds is refused. Persist
/// `currentEpoch` with the meeting (it is not secret) and pass it back to
/// `init` so a replayed old envelope stays refused after a restart.
public final class MeetingKeyRing: @unchecked Sendable {
    public let meetingID: String
    public private(set) var currentEpoch: UInt32
    private var keys: [UInt32: SymmetricKey] = [:]
    private let lock = NSLock()

    public init(meetingID: String, currentEpoch: UInt32 = 0) {
        self.meetingID = meetingID
        self.currentEpoch = currentEpoch
    }

    /// Host: a new random key at the next epoch, now current.
    public func rotate() -> MeetingKeyGrant {
        lock.lock(); defer { lock.unlock() }
        currentEpoch += 1
        let key = SymmetricKey(size: .bits256)
        keys[currentEpoch] = key
        return MeetingKeyGrant(meetingID: meetingID, epoch: currentEpoch, key: key)
    }

    /// Participant: takes a grant. Returns true if it moved the current
    /// epoch forward, false if it was the current grant again.
    @discardableResult
    public func accept(_ grant: MeetingKeyGrant) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard grant.meetingID == meetingID else { throw MeetingTrustError.wrongMeeting }
        if grant.epoch < currentEpoch {
            throw MeetingTrustError.staleEpoch(current: currentEpoch, offered: grant.epoch)
        }
        guard grant.epoch > 0 else { throw MeetingTrustError.malformed("epoch 0") }
        if grant.epoch == currentEpoch {
            // Same epoch: a re-sent envelope (or the first one after a
            // restart, when the ring holds the epoch but not yet its key).
            if let held = keys[grant.epoch] {
                guard Self.same(held, grant.key) else { throw MeetingTrustError.epochConflict(grant.epoch) }
            } else {
                keys[grant.epoch] = grant.key
            }
            return false
        }
        currentEpoch = grant.epoch
        keys[grant.epoch] = grant.key
        return true
    }

    public func key(epoch: UInt32) -> SymmetricKey? {
        lock.lock(); defer { lock.unlock() }
        return keys[epoch]
    }

    public var current: MeetingKeyGrant? {
        lock.lock(); defer { lock.unlock() }
        return keys[currentEpoch].map { MeetingKeyGrant(meetingID: meetingID, epoch: currentEpoch, key: $0) }
    }

    private static func same(_ a: SymmetricKey, _ b: SymmetricKey) -> Bool {
        // Constant-time compare via HMAC of a fixed message.
        let tag = HMAC<SHA256>.authenticationCode(for: Data("agenda-key-compare".utf8), using: a)
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data("agenda-key-compare".utf8), using: b)
    }
}
