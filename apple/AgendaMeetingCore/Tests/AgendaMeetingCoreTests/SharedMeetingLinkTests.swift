import Foundation
import Network
import XCTest

@testable import AgendaMeetingCore

/// A synthetic two-person meeting end to end over a real Network.framework
/// link on this Mac (loopback): QR code, consent on both sides, sealed
/// transcripts both ways through a wiretap, leaving, and the combined
/// transcript naming both people.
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

    func testTwoPersonMeetingEndToEnd() throws {
        let meetingID = "session-e2e"
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery")
        let host = try SharedMeetingHost(identity: hostID, name: "Avery", invite: invite)
        let (hostRecording, hostLevels) = SharedMeetingFixtures.recording(owner: 0, ownerName: "Avery")
        let (guestRecording, guestLevels) = SharedMeetingFixtures.recording(owner: 1, ownerName: "Blake", delay: 0.6)
        let hostShare = SharedTranscript(transcript: hostRecording, meetingID: meetingID, senderID: hostID.id,
                                         senderName: "Avery", levels: hostLevels)
        let guestShare = SharedTranscript(transcript: guestRecording, meetingID: meetingID, senderID: guestID.id,
                                          senderName: "Blake", levels: guestLevels)

        // Host: approve the guest (the app shows name + fingerprint first),
        // share its transcript, take the guest's, then see them leave.
        var hostGot: SharedTranscript?
        var approvedFingerprint: String?
        let hostDone = expectation(description: "host saw the guest leave")
        var hostSide: SharedMeetingConnection?
        let (listener, port) = try listen(invite) { event in
            guard case .connection(let connection) = event else { return }
            hostSide = connection
            connection.start { event in
                guard case .message(let message) = event else { return }
                do {
                    switch message {
                    case .hello(let hello):
                        let pending = try host.review(hello)
                        approvedFingerprint = pending.fingerprint
                        connection.send(try host.admit(pending))
                        try host.seal(hostShare).forEach(connection.send)
                    case .chunk(let chunk):
                        if let done = try host.receive(chunk) { hostGot = done }
                    case .leave(let leave):
                        XCTAssertTrue(try host.receive(leave).isEmpty)
                        hostDone.fulfill()
                    default:
                        XCTFail("host got \(message)")
                    }
                } catch { XCTFail("host: \(error)") }
            }
        }
        let tap = try Wiretap(to: port)
        let tapPort = tap.start()

        // Guest: scans the code (here: the text), agrees, connects.
        let scanned = try SharedMeetingInvite(encoded: invite.encoded)
        let guest = SharedMeetingGuest(identity: guestID, name: "Blake", invite: scanned)
        var guestGot: SharedTranscript?
        let guestDone = expectation(description: "guest got the host's transcript")
        let link = SharedMeetingConnection(invite: scanned, endpoint: .hostPort(host: "127.0.0.1", port: .init(rawValue: tapPort)!))
        link.start { event in
            do {
                switch event {
                case .ready:
                    link.send(try guest.consent())
                case .message(.welcome(let welcome)):
                    try guest.receive(welcome)
                    try guest.seal(guestShare).forEach(link.send)
                case .message(.chunk(let chunk)):
                    if let done = try guest.receive(chunk) {
                        guestGot = done
                        link.send(try guest.leave())
                        guestDone.fulfill()
                    }
                case .message(let other):
                    XCTFail("guest got \(other)")
                case .closed(let reason):
                    if guestGot == nil { XCTFail("closed early: \(reason ?? "-")") }
                }
            } catch { XCTFail("guest: \(error)") }
        }
        wait(for: [guestDone, hostDone], timeout: 20)
        link.cancel()
        hostSide?.cancel()
        listener.cancel()
        tap.stop()

        XCTAssertEqual(approvedFingerprint, guestID.fingerprint)
        XCTAssertEqual(guestGot, hostShare)
        XCTAssertEqual(hostGot, guestShare)
        XCTAssertEqual(host.consentLog.map(\.name), ["Avery", "Blake"])
        XCTAssertEqual(guest.consentLog.map(\.name), ["Avery", "Blake"])
        XCTAssertEqual(host.currentEpoch, 2, "leaving started a new epoch")

        // Nothing readable on the wire: no words, names, formats or keys.
        let wire = tap.captured
        XCTAssertGreaterThan(wire.count, 10_000)
        for needle in ["subgroup", "survey", "Avery", "Blake", "AGTX1", "AGKE1", "AGID1", "hello", "welcome",
                       "transcripts-only", "meetingID", invite.serviceName, meetingID] {
            XCTAssertNil(wire.range(of: Data(needle.utf8)), "\(needle) visible on the wire")
        }
        XCTAssertNil(wire.range(of: invite.linkSecret))
        XCTAssertNil(wire.range(of: invite.nonce))

        // Each side combines the other's transcript as another device.
        let own = MeetingCombineInput(
            recordingID: "own", device: "This iPhone", startedAt: hostRecording.startedAt,
            words: hostShare.words, wordSpeakers: hostShare.wordSpeakers, speakers: hostRecording.speakers,
            separated: true, levels: hostLevels)
        let combined = MeetingCombiner.combine([own, try XCTUnwrap(hostGot).combineInput(device: "Blake's iPhone")],
                                               title: "Shared")
        let labels = Dictionary(uniqueKeysWithValues: combined.speakers.map { ($0.key, $0.label) })
        XCTAssertEqual(Set(labels.values), ["Avery", "Blake"])
        XCTAssertEqual(combined.speakers.first { $0.label == "Avery" }?.isOwner, true)
        XCTAssertEqual(combined.speakers.first { $0.label == "Blake" }?.isOwner, false)
        let lines = combined.turns.map { (labels[$0.speakerKey] ?? "?", $0.text) }
        XCTAssertEqual(lines.count, 4)
        for (index, line) in lines.enumerated() {
            XCTAssertEqual(line.0, index % 2 == 0 ? "Avery" : "Blake", line.1)
        }
        XCTAssertEqual(combined.speakers.first { $0.label == "Blake" }?.nearestDevice, "Blake's iPhone")
        XCTAssertGreaterThan(combined.agreement, 0.9)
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
