import Foundation
import Network
import XCTest

@testable import AgendaMeetingCore

/// A synthetic three-person meeting end to end over real Network.framework
/// links on this Mac (loopback): one QR code admitting two people, the host
/// relaying sealed transcripts between them (one guest's link through a
/// wiretap), a guest reconnecting through the host's reconnect service,
/// and every combined transcript naming all three.
final class SharedMeetingLinkTests: XCTestCase {
    /// Plain TCP relay between guest and host that records every byte, to
    /// check what an eavesdropper on the network would see.
    final class Wiretap: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "wiretap")
        private let lock = NSLock()
        private var bytes = Data()
        private var pipes: [NWConnection] = []
        var captured: Data { lock.lock(); defer { lock.unlock() }; return bytes }

        init(to port: UInt16) throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] inbound in
                guard let self else { return }
                let outbound = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
                self.pipes += [inbound, outbound]
                inbound.start(queue: self.queue)
                outbound.start(queue: self.queue)
                self.pump(inbound, outbound)
                self.pump(outbound, inbound)
            }
        }

        func start() -> UInt16 {
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.start(queue: queue)
            _ = ready.wait(timeout: .now() + 5)
            return listener.port!.rawValue
        }

        private func pump(_ from: NWConnection, _ to: NWConnection) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.lock.lock(); self.bytes.append(data); self.lock.unlock()
                    to.send(content: data, completion: .contentProcessed { _ in })
                }
                if complete || error != nil { to.cancel(); return }
                self.pump(from, to)
            }
        }

        func stop() {
            listener.cancel()
            pipes.forEach { $0.cancel() }
        }
    }

    private let hostID = MeetingIdentity()
    private let guestID = MeetingIdentity()

    private func listen(_ invite: SharedMeetingInvite, _ handler: @escaping (SharedMeetingListener.Event) -> Void) throws -> (SharedMeetingListener, UInt16) {
        let listener = try SharedMeetingListener(invite: invite, advertise: false)
        var port: UInt16 = 0
        let ready = expectation(description: "listening")
        listener.start { event in
            if case .ready(let p) = event { port = p ?? 0; ready.fulfill() } else { handler(event) }
        }
        wait(for: [ready], timeout: 5)
        return (listener, port)
    }

    /// The host's app in miniature: approves whoever asks (recording the
    /// fingerprint it would show), and sends each message on the link of
    /// the member it is for. Everything runs on one serial queue.
    final class HostDriver: @unchecked Sendable {
        let hub: SharedMeetingHub
        let queue: DispatchQueue
        var byMember: [String: SharedMeetingConnection] = [:]
        var got: [SharedTranscript] = []
        var approved: [String] = []
        var onAdmit: ((Int) -> Void)?
        var finished: XCTestExpectation?
        private var memberOf: [ObjectIdentifier: String] = [:]

        init(hub: SharedMeetingHub, queue: DispatchQueue) {
            self.hub = hub
            self.queue = queue
        }

        func adopt(_ connection: SharedMeetingConnection) {
            connection.start { [weak self] event in
                guard let self else { return }
                switch event {
                case .message(let message): self.handle(message, on: connection)
                case .closed:
                    if let id = self.memberOf[ObjectIdentifier(connection)] {
                        self.hub.linkClosed(id)
                        if self.byMember[id] === connection { self.byMember[id] = nil }
                    }
                case .ready: break
                }
            }
        }

        private func handle(_ message: SharedMeetingMessage, on connection: SharedMeetingConnection) {
            do {
                if case .hello(let hello) = message {
                    let pending = try hub.review(hello)
                    approved.append(pending.fingerprint)
                    let (welcome, result) = try hub.admit(pending)
                    memberOf[ObjectIdentifier(connection)] = pending.id
                    byMember[pending.id] = connection
                    connection.send(welcome)
                    deliver(result)
                    onAdmit?(approved.count)
                    return
                }
                let result = try hub.receive(message, from: memberOf[ObjectIdentifier(connection)])
                if let id = result.linkMember {
                    memberOf[ObjectIdentifier(connection)] = id
                    byMember[id] = connection
                }
                deliver(result)
            } catch {
                XCTFail("host: \(error)")
            }
        }

        func deliver(_ result: SharedMeetingHubResult) {
            got += result.transcripts
            for out in result.outgoing { byMember[out.to]?.send(out.message) }
            if result.finished { finished?.fulfill() }
        }
    }

    /// A guest's app in miniature.
    final class GuestDriver: @unchecked Sendable {
        let member: SharedMeetingMember
        let share: SharedTranscript
        var link: SharedMeetingConnection?
        var got: [SharedTranscript] = []
        var finished: XCTestExpectation?
        var joined: XCTestExpectation?
        var shareOnJoin = true

        init(member: SharedMeetingMember, share: SharedTranscript) {
            self.member = member
            self.share = share
        }

        func connect(_ connection: SharedMeetingConnection, hello: Bool) {
            link = connection
            connection.start { [weak self] event in
                guard let self else { return }
                do {
                    switch event {
                    case .ready:
                        connection.send(hello ? try self.member.consent() : try self.member.status())
                    case .message(let message):
                        let wasJoined = self.member.state == .joined
                        self.apply(try self.member.receive(message))
                        if !wasJoined, self.member.state == .joined {
                            self.joined?.fulfill()
                            if self.shareOnJoin { self.apply(try self.member.prepare(self.share)) }
                        }
                    case .closed:
                        self.member.linkClosed()
                    }
                } catch {
                    XCTFail("guest \(self.member.name): \(error)")
                }
            }
        }

        func apply(_ result: SharedMeetingMemberResult) {
            got += result.transcripts
            for message in result.outgoing { link?.send(message) }
            if result.finished { finished?.fulfill() }
        }
    }

    private func three(_ meetingID: String) -> [SharedTranscript] {
        (0..<3).map { owner in
            let id = [hostID, guestID, thirdID][owner]
            let name = ["Avery", "Blake", "Casey"][owner]
            let (recording, levels) = SharedMeetingFixtures.threeVoices(owner: owner, ownerName: name,
                                                                        delay: Double(owner) * 0.4)
            return SharedTranscript(transcript: recording, meetingID: meetingID, senderID: id.id, senderName: name,
                                    levels: levels)
        }
    }

    private let thirdID = MeetingIdentity()

    func testThreePersonMeetingEndToEnd() throws {
        let meetingID = "session-e2e"
        let queue = DispatchQueue(label: "three")
        let shares = three(meetingID)
        let hub = try SharedMeetingHub(identity: hostID, name: "Avery", meetingID: meetingID, localRef: "h")
        let invite = try hub.makeInvite()
        let host = HostDriver(hub: hub, queue: queue)
        host.finished = expectation(description: "host finished")
        host.onAdmit = { count in
            if count == 2 { host.deliver(try! hub.prepare(shares[0])) }
        }
        let listener = try SharedMeetingListener(invite: invite, advertise: false, queue: queue)
        var port: UInt16 = 0
        let ready = expectation(description: "listening")
        listener.start { event in
            switch event {
            case .ready(let p): port = p ?? 0; ready.fulfill()
            case .connection(let connection): host.adopt(connection)
            case .failed(let reason): XCTFail(reason)
            }
        }
        wait(for: [ready], timeout: 5)
        let tap = try Wiretap(to: port)
        let tapPort = tap.start()

        let scanned = try SharedMeetingInvite(encoded: invite.encoded)
        var guests: [GuestDriver] = []
        for (index, identity) in [guestID, thirdID].enumerated() {
            let name = ["Blake", "Casey"][index]
            let driver = GuestDriver(member: SharedMeetingMember(identity: identity, name: name, invite: scanned,
                                                                 localRef: name), share: shares[index + 1])
            driver.finished = expectation(description: "\(name) finished")
            driver.joined = expectation(description: "\(name) joined")
            // Blake's link goes through the wiretap.
            let target = index == 0 ? tapPort : port
            driver.connect(SharedMeetingConnection(invite: scanned, endpoint: .hostPort(
                host: "127.0.0.1", port: .init(rawValue: target)!), queue: queue), hello: true)
            wait(for: [driver.joined!], timeout: 10)
            guests.append(driver)
        }
        wait(for: [guests[0].finished!, guests[1].finished!, host.finished!], timeout: 30)
        guests.forEach { $0.link?.cancel() }
        listener.cancel()
        tap.stop()

        XCTAssertEqual(host.approved, [guestID.fingerprint, thirdID.fingerprint])
        XCTAssertEqual(Set(host.got.map(\.senderID)), [guestID.id, thirdID.id])
        XCTAssertEqual(guests[0].got.sorted { $0.senderName < $1.senderName }, [shares[0], shares[2]], "Blake got the host's and Casey's (relayed)")
        XCTAssertEqual(guests[1].got.sorted { $0.senderName < $1.senderName }, [shares[0], shares[1]], "Casey got the host's and Blake's (relayed)")

        // Nothing readable on the wire: no words, names, formats or keys.
        let wire = tap.captured
        XCTAssertGreaterThan(wire.count, 10_000)
        for needle in ["pilot", "budget", "Avery", "Blake", "Casey", "AGTX2", "AGKE1", "AGID1", "hello", "welcome",
                       "transcripts-only", "meetingID", "roster", invite.serviceName, meetingID] {
            XCTAssertNil(wire.range(of: Data(needle.utf8)), "\(needle) visible on the wire")
        }
        XCTAssertNil(wire.range(of: invite.linkSecret))
        XCTAssertNil(wire.range(of: invite.nonce))
    }

    /// A guest whose link drops before anything is shared finds the host's
    /// reconnect service (keyed from the meeting key of the newest epoch it
    /// holds) and catches up on everything.
    func testAGuestReconnectsThroughTheHostsReconnectService() throws {
        let meetingID = "session-resume"
        let queue = DispatchQueue(label: "resume")
        let shares = three(meetingID)
        let hub = try SharedMeetingHub(identity: hostID, name: "Avery", meetingID: meetingID, localRef: "h")
        let invite = try hub.makeInvite()
        let host = HostDriver(hub: hub, queue: queue)
        host.finished = expectation(description: "host finished")
        let listener = try SharedMeetingListener(invite: invite, advertise: false, queue: queue)
        var port: UInt16 = 0
        let ready = expectation(description: "listening")
        listener.start { event in
            switch event {
            case .ready(let p): port = p ?? 0; ready.fulfill()
            case .connection(let connection): host.adopt(connection)
            case .failed(let reason): XCTFail(reason)
            }
        }
        wait(for: [ready], timeout: 5)
        let scanned = try SharedMeetingInvite(encoded: invite.encoded)
        let blake = GuestDriver(member: SharedMeetingMember(identity: guestID, name: "Blake", invite: scanned,
                                                            localRef: "b"), share: shares[1])
        let casey = GuestDriver(member: SharedMeetingMember(identity: thirdID, name: "Casey", invite: scanned,
                                                            localRef: "c"), share: shares[2])
        casey.shareOnJoin = false
        for driver in [blake, casey] {
            driver.joined = expectation(description: "\(driver.member.name) joined")
            driver.finished = expectation(description: "\(driver.member.name) finished")
            driver.connect(SharedMeetingConnection(invite: scanned, endpoint: .hostPort(
                host: "127.0.0.1", port: .init(rawValue: port)!), queue: queue), hello: true)
            wait(for: [driver.joined!], timeout: 10)
        }
        // Casey's link drops; the join listener closes (the code is spent).
        queue.sync { casey.link?.cancel() }
        listener.cancel()
        queue.sync { host.deliver(try! hub.prepare(shares[0])) }

        // The host listens on its reconnect service; Casey dials it.
        let epoch = try XCTUnwrap(casey.member.pairing?.currentEpoch)
        XCTAssertEqual(hub.pairing.listeningEpochs, [epoch])
        let resume = try SharedMeetingListener(pairing: hub.pairing, epoch: epoch, advertise: false, queue: queue)
        var resumePort: UInt16 = 0
        let resumeReady = expectation(description: "reconnect listening")
        resume.start { event in
            switch event {
            case .ready(let p): resumePort = p ?? 0; resumeReady.fulfill()
            case .connection(let connection): host.adopt(connection)
            case .failed(let reason): XCTFail(reason)
            }
        }
        wait(for: [resumeReady], timeout: 5)
        // The code's key can't open the reconnect service.
        let refused = expectation(description: "code key refused")
        let wrong = SharedMeetingConnection(invite: scanned, endpoint: .hostPort(
            host: "127.0.0.1", port: .init(rawValue: resumePort)!), queue: queue)
        wrong.start { if case .closed = $0 { refused.fulfill() } }
        wait(for: [refused], timeout: 15)

        queue.sync {
            casey.shareOnJoin = false
            casey.connect(try! SharedMeetingConnection(pairing: casey.member.pairing!, endpoint: .hostPort(
                host: "127.0.0.1", port: .init(rawValue: resumePort)!), queue: queue), hello: false)
            casey.apply(try! casey.member.prepare(shares[2]))
        }
        wait(for: [blake.finished!, casey.finished!, host.finished!], timeout: 30)
        resume.cancel()
        XCTAssertEqual(casey.got.sorted { $0.senderName < $1.senderName }, [shares[0], shares[1]])
        XCTAssertEqual(blake.got.sorted { $0.senderName < $1.senderName }, [shares[0], shares[2]])
    }

    func testWrongCodeCannotCompleteTheHandshake() throws {
        let invite = try SharedMeetingInvite.make(meetingID: "m", host: hostID, hostName: "Avery")
        var hostHeard = false
        let (listener, port) = try listen(invite) { event in
            guard case .connection(let connection) = event else { return }
            connection.start { if case .message = $0 { hostHeard = true } }
        }
        // Same meeting and host, but a different link secret (an old or
        // guessed code).
        let wrong = try SharedMeetingInvite(meetingID: invite.meetingID, host: invite.host, hostName: "Avery",
                                            nonce: invite.nonce, linkSecret: SharedMeetingInvite.random(32),
                                            serviceName: invite.serviceName, expiresAt: invite.expiresAt)
        let closed = expectation(description: "refused")
        var wasReady = false
        let link = SharedMeetingConnection(invite: wrong, endpoint: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!))
        link.start { event in
            switch event {
            case .ready: wasReady = true
            case .closed: closed.fulfill()
            case .message: XCTFail("message over a refused link")
            }
        }
        wait(for: [closed], timeout: 15)
        XCTAssertFalse(wasReady)
        XCTAssertFalse(hostHeard)
        listener.cancel()
    }
}
