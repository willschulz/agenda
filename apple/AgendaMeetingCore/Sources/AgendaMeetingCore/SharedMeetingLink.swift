import CryptoKit
import Foundation
import Network

/// Carries `SharedMeetingMessage`s between two devices in the same room
/// over Network.framework: TCP with TLS 1.2 in ECDHE-PSK mode
/// (ChaCha20-Poly1305), the pre-shared key derived from the invite
/// (`SharedMeetingInvite.linkKey`), so only someone who scanned the code
/// can complete the handshake and every session has forward secrecy. The
/// host advertises a Bonjour service (peer-to-peer Wi-Fi allowed); the guest
/// connects to it by name. Inside the tunnel, transcripts are sealed again
/// with the meeting key, so the link is one layer of two.
///
/// Frames: a 4-byte big-endian length, then one message as JSON.
@available(macOS 14.0, iOS 17.0, *)
public enum SharedMeetingLink {
    public static let pskIdentity = "agenda-meet-2"
    public static let maxFrame = 1 << 20

    public static func parameters(for invite: SharedMeetingInvite) -> NWParameters {
        parameters(psk: invite.linkKey, identity: pskIdentity)
    }

    /// A reconnect: the same TLS settings, keyed from the meeting key of
    /// `epoch`, which only members hold, so the QR code (which others may
    /// have seen) plays no part. The PSK identity, sent in the clear, is
    /// the same as a join's, so the network can't tell a reconnect from a
    /// first join.
    public static func parameters(for pairing: SharedMeetingPairing, epoch: UInt32) throws -> NWParameters {
        guard let key = pairing.resumeKey(epoch: epoch) else { throw MeetingTrustError.staleEpoch(current: pairing.currentEpoch, offered: epoch) }
        return parameters(psk: key, identity: pskIdentity)
    }

    public static func endpoint(for pairing: SharedMeetingPairing, epoch: UInt32) throws -> NWEndpoint {
        guard let name = pairing.serviceName(epoch: epoch) else { throw MeetingTrustError.staleEpoch(current: pairing.currentEpoch, offered: epoch) }
        return .service(name: name, type: SharedMeetingInvite.serviceType, domain: "local.", interface: nil)
    }

    static func parameters(psk: SymmetricKey, identity pskName: String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = psk.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(pskName.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(
            options, tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = true
        return parameters
    }

    /// Where the guest connects: the host's Bonjour service from the code.
    public static func endpoint(for invite: SharedMeetingInvite) -> NWEndpoint {
        .service(name: invite.serviceName, type: SharedMeetingInvite.serviceType, domain: "local.", interface: nil)
    }
}

/// One end of a link (host side: one per incoming guest).
@available(macOS 14.0, iOS 17.0, *)
public final class SharedMeetingConnection: @unchecked Sendable {
    public enum Event {
        case ready
        case message(SharedMeetingMessage)
        /// The link closed or failed (TLS handshake failures land here).
        case closed(String?)
    }

    public let queue: DispatchQueue
    private let connection: NWConnection
    private var handler: ((Event) -> Void)?
    private var closed = false

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Guest side: connects to `endpoint` (by default the invite's service).
    public convenience init(invite: SharedMeetingInvite, endpoint: NWEndpoint? = nil,
                            queue: DispatchQueue = DispatchQueue(label: "agenda.shared-meeting.link")) {
        self.init(NWConnection(to: endpoint ?? SharedMeetingLink.endpoint(for: invite),
                               using: SharedMeetingLink.parameters(for: invite)), queue: queue)
    }

    /// Reconnect side (a guest): connects to the host's reconnect service
    /// for the newest epoch it holds (or to `endpoint`).
    public convenience init(pairing: SharedMeetingPairing, endpoint: NWEndpoint? = nil,
                            queue: DispatchQueue = DispatchQueue(label: "agenda.shared-meeting.link")) throws {
        let epoch = pairing.currentEpoch
        self.init(NWConnection(to: try endpoint ?? SharedMeetingLink.endpoint(for: pairing, epoch: epoch),
                               using: try SharedMeetingLink.parameters(for: pairing, epoch: epoch)), queue: queue)
    }

    /// Starts the connection; `handler` runs on `queue`.
    public func start(_ handler: @escaping (Event) -> Void) {
        self.handler = handler
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.handler?(.ready)
                self.receiveFrame()
            case .failed(let error):
                self.finish(String(describing: error))
            case .waiting(let error):
                // TLS refusals and unreachable peers: give up rather than
                // retry forever with a code that can't work.
                self.finish(String(describing: error))
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    public func send(_ message: SharedMeetingMessage) {
        guard let body = try? SharedMeetingChannelCoding.encoder.encode(message), body.count <= SharedMeetingLink.maxFrame
        else { return }
        var frame = MeetingTrust.uint32(UInt32(body.count))
        frame.append(body)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(String(describing: error)) }
        })
    }

    public func cancel() {
        connection.cancel()
    }

    /// Sends one last message (a depart, say), then ends the stream, so the
    /// other side reads the message and then sees the link close. Cancelling
    /// as soon as the frame is handed to the network stack can drop it
    /// (seen with three phones: a guest's final `done` never arrived), so
    /// the cancel here is only a fallback, a few seconds later.
    public func sendThenClose(_ message: SharedMeetingMessage, grace: TimeInterval = 5) {
        guard let body = try? SharedMeetingChannelCoding.encoder.encode(message), body.count <= SharedMeetingLink.maxFrame
        else { return cancel() }
        var frame = MeetingTrust.uint32(UInt32(body.count))
        frame.append(body)
        connection.send(content: frame, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [connection, queue] _ in
            queue.asyncAfter(deadline: .now() + grace) { connection.cancel() }
        })
    }

    private func finish(_ reason: String?) {
        guard !closed else { return }
        closed = true
        connection.cancel()
        handler?(.closed(reason))
        handler = nil
    }

    private func receiveFrame() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, complete, error in
            guard let self else { return }
            guard let data, data.count == 4, error == nil else {
                return self.finish(error.map { String(describing: $0) } ?? (complete ? nil : "short read"))
            }
            let length = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            guard length > 0, length <= SharedMeetingLink.maxFrame else { return self.finish("frame too large") }
            self.connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, error in
                guard let body, body.count == length, error == nil,
                      let message = try? JSONDecoder().decode(SharedMeetingMessage.self, from: body)
                else { return self.finish(error.map { String(describing: $0) } ?? "unreadable message") }
                self.handler?(.message(message))
                self.receiveFrame()
            }
        }
    }
}

/// The host's listener: advertises the invite's Bonjour service (or, in
/// tests, just a loopback port) and hands over each incoming connection.
@available(macOS 14.0, iOS 17.0, *)
public final class SharedMeetingListener: @unchecked Sendable {
    public enum Event {
        /// Listening; the port (tests connect to it directly).
        case ready(UInt16?)
        case connection(SharedMeetingConnection)
        case failed(String)
    }

    public let queue: DispatchQueue
    private let listener: NWListener

    public init(invite: SharedMeetingInvite, advertise: Bool = true,
                queue: DispatchQueue = DispatchQueue(label: "agenda.shared-meeting.listener")) throws {
        self.queue = queue
        listener = try NWListener(using: SharedMeetingLink.parameters(for: invite))
        if advertise {
            listener.service = NWListener.Service(name: invite.serviceName, type: SharedMeetingInvite.serviceType)
        }
    }

    /// The host's reconnect listener for `pairing` at `epoch`: its own
    /// Bonjour name and key, both derived from that epoch's meeting key.
    /// The host runs one per epoch some member may still be on
    /// (`SharedMeetingPairing.listeningEpochs`).
    public init(pairing: SharedMeetingPairing, epoch: UInt32, advertise: Bool = true,
                queue: DispatchQueue = DispatchQueue(label: "agenda.shared-meeting.listener")) throws {
        self.queue = queue
        listener = try NWListener(using: try SharedMeetingLink.parameters(for: pairing, epoch: epoch))
        if advertise, let name = pairing.serviceName(epoch: epoch) {
            listener.service = NWListener.Service(name: name, type: SharedMeetingInvite.serviceType)
        }
    }

    public func start(_ handler: @escaping (Event) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: handler(.ready(self?.listener.port?.rawValue))
            case .failed(let error): handler(.failed(String(describing: error)))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            handler(.connection(SharedMeetingConnection(connection, queue: self.queue)))
        }
        listener.start(queue: queue)
    }

    public func cancel() {
        listener.cancel()
    }
}

enum SharedMeetingChannelCoding {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}
