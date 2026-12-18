import CryptoKit
import Foundation

/// What the host's join QR code carries (`AGJN2`, stage 3).
///
/// Scanning it tells the guest who the host is (the host's signed card),
/// which meeting this is, where to connect on the local network (a Bonjour
/// service name), a nonce the guest's join proof must answer, a link
/// secret that both ends turn into the TLS pre-shared key, how many people
/// the meeting may hold, and how sensitive it is. Anyone who sees the code
/// can try to join, so the host still approves each person by name and
/// fingerprint before anything is shared. While the host keeps it on
/// screen, one code admits several people, each once.
public struct SharedMeetingInvite: Equatable, Sendable {
    public static let prefix = "AGJN2."
    /// Stage 1 and 2 codes: read only to say the host's Agenda is older.
    public static let olderPrefix = "AGJN1."
    /// Most people in one shared meeting, the host included.
    public static let maxCapacity = 6
    /// Bonjour service type both ends use. Listed in the iPhone's
    /// Info.plist (`NSBonjourServices`).
    public static let serviceType = "_agenda-meet._tcp"
    /// How long a code works after it is shown.
    public static let defaultLifetime: TimeInterval = 15 * 60

    public let meetingID: String
    public let host: MeetingParticipantCard
    /// The host's display name, shown on the guest's consent screen.
    public let hostName: String
    /// One-time join nonce (16 bytes).
    public let nonce: Data
    /// 32 random bytes; never used directly, only through `linkKey`.
    public let linkSecret: Data
    /// Bonjour instance name the host listens under.
    public let serviceName: String
    public let expiresAt: Date
    /// Most people in the meeting, the host included (2...6).
    public let capacity: Int
    /// The meeting's sensitivity when the code was made. A joiner may
    /// agree to a stricter one, never a less strict one.
    public let sensitivity: SharedMeetingSensitivity
    /// How the code reaches people: shown as a QR code, or sent by AirDrop
    /// (a separate code, so the host knows how each person arrived).
    public let arrival: SharedMeetingArrival

    public init(meetingID: String, host: MeetingParticipantCard, hostName: String, nonce: Data,
                linkSecret: Data, serviceName: String, expiresAt: Date, capacity: Int = maxCapacity,
                sensitivity: SharedMeetingSensitivity = .normal, arrival: SharedMeetingArrival = .qr) throws {
        guard !meetingID.isEmpty, meetingID.utf8.count <= 64 else { throw MeetingTrustError.malformed("meeting id") }
        guard nonce.count == 16 else { throw MeetingTrustError.malformed("nonce") }
        guard linkSecret.count == 32 else { throw MeetingTrustError.malformed("link secret") }
        guard !serviceName.isEmpty, serviceName.utf8.count <= 63 else { throw MeetingTrustError.malformed("service name") }
        guard (2...Self.maxCapacity).contains(capacity) else { throw MeetingTrustError.malformed("capacity") }
        self.meetingID = meetingID
        self.host = host
        self.hostName = String(hostName.prefix(40))
        self.nonce = nonce
        self.linkSecret = linkSecret
        self.serviceName = serviceName
        self.expiresAt = expiresAt
        self.capacity = capacity
        self.sensitivity = sensitivity
        self.arrival = arrival
    }

    /// A fresh invite for `meetingID` from `host`.
    public static func make(meetingID: String, host: MeetingIdentity, hostName: String,
                            capacity: Int = maxCapacity, sensitivity: SharedMeetingSensitivity = .normal,
                            arrival: SharedMeetingArrival = .qr,
                            now: Date = Date(), lifetime: TimeInterval = defaultLifetime) throws -> SharedMeetingInvite {
        let service = "agenda-" + random(6).map { String(format: "%02x", $0) }.joined()
        return try SharedMeetingInvite(
            meetingID: meetingID, host: try host.card(), hostName: hostName, nonce: random(16),
            linkSecret: random(32), serviceName: service, expiresAt: now.addingTimeInterval(lifetime),
            capacity: capacity, sensitivity: sensitivity, arrival: arrival)
    }

    public func isExpired(at now: Date = Date()) -> Bool { now >= expiresAt }

    /// The TLS pre-shared key for this invite's link: HKDF-SHA256 of the
    /// link secret, bound to the meeting id and nonce.
    public var linkKey: SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: linkSecret),
            salt: Data("agenda-shared-meeting-link-v2".utf8),
            info: MeetingTrust.message(purpose: .join, fields: [Data(meetingID.utf8), nonce]),
            outputByteCount: 32)
    }

    private struct Wire: Codable {
        var m: String
        var h: String
        var d: String
        var n: String
        var k: String
        var s: String
        var x: Int64
        var c: Int
        var v: String
        var a: String
    }

    /// Text for the QR code: `AGJN2.` + base64url(JSON).
    public var encoded: String {
        let wire = Wire(m: meetingID, h: host.encoded, d: hostName, n: MeetingTrust.base64URLEncode(nonce),
                        k: MeetingTrust.base64URLEncode(linkSecret), s: serviceName,
                        x: Int64(expiresAt.timeIntervalSince1970), c: capacity, v: sensitivity.rawValue,
                        a: arrival.rawValue)
        let json = (try? Self.encoder.encode(wire)) ?? Data()
        return Self.prefix + MeetingTrust.base64URLEncode(json)
    }

    /// Reads a scanned (or pasted) code. Verifies the host card's own
    /// signature; doesn't check expiry (call `isExpired`).
    public init(encoded text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(Self.prefix) else {
            if text.hasPrefix("AGJN") { throw MeetingTrustError.unsupportedVersion(String(text.prefix(5))) }
            throw MeetingTrustError.malformed("not an Agenda meeting code")
        }
        guard text.count <= 1024,
              let json = MeetingTrust.base64URLDecode(String(text.dropFirst(Self.prefix.count))),
              let wire = try? JSONDecoder().decode(Wire.self, from: json),
              let nonce = MeetingTrust.base64URLDecode(wire.n),
              let secret = MeetingTrust.base64URLDecode(wire.k),
              let sensitivity = SharedMeetingSensitivity(rawValue: wire.v),
              let arrival = SharedMeetingArrival(rawValue: wire.a)
        else { throw MeetingTrustError.malformed("meeting code") }
        try self.init(meetingID: wire.m, host: try MeetingParticipantCard(encoded: wire.h), hostName: wire.d,
                      nonce: nonce, linkSecret: secret, serviceName: wire.s,
                      expiresAt: Date(timeIntervalSince1970: TimeInterval(wire.x)), capacity: wire.c,
                      sensitivity: sensitivity, arrival: arrival)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static func random(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices { bytes[index] = generator.next() }
        return Data(bytes)
    }
}
