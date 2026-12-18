import CryptoKit
import Foundation

/// What a step of a guest's protocol produced. Every message goes to the
/// host (the guest's only link).
@available(macOS 14.0, iOS 17.0, *)
public struct SharedMeetingMemberResult: Equatable, Sendable {
    public var outgoing: [SharedMeetingMessage] = []
    public var transcripts: [SharedTranscript] = []
    public var notices: [SharedMeetingNotice] = []
    /// This guest's part is over (it holds everything and the host has
    /// its copies): `outgoing` ends with its `depart done`, and the
    /// pairing is already wiped.
    public var finished = false
}

/// A guest's side of a shared meeting, from scanning the host's code to
/// holding everyone's transcript. All traffic goes through the host, which
/// relays each copy unchanged; the guest checks every copy is from someone
/// on the host's signed list and addressed to itself.
@available(macOS 14.0, iOS 17.0, *)
public final class SharedMeetingMember {
    public enum State: Equatable, Sendable {
        case scanned, waiting, joined, declined
        /// Removed by the host, or the host ended the meeting.
        case removed, ended
        /// This guest stopped sharing.
        case left
        /// Everything exchanged.
        case finished
    }

    public let identity: MeetingIdentity
    public let name: String
    /// The code scanned (nil after a relaunch).
    public let invite: SharedMeetingInvite?
    public private(set) var state: State
    public private(set) var pairing: SharedMeetingPairing?
    /// What this person agreed to: the invite's sensitivity or stricter.
    public let sensitivity: SharedMeetingSensitivity
    private let localRef: String
    let channel: SharedMeetingChannel
    private let store: SharedMeetingPairingStore?
    private var hostHoldings: [SharedMeetingMessage.Holding]?
    private var sentOnLink: Set<String> = []
    private var outbox: [String: [SharedTranscriptChunk]] = [:]
    private var ownTranscript: SharedTranscript?

    public var meetingID: String { pairing?.meetingID ?? invite?.meetingID ?? "" }
    public var roster: SharedMeetingRoster? { pairing?.roster }
    public var hostName: String { roster?.host.name ?? invite?.hostName ?? "" }
    public var currentEpoch: UInt32 { channel.ring.currentEpoch }
    public var hasTranscriptReady: Bool { ownTranscript != nil || pairing?.sentEmpty == true }

    /// After scanning `invite`; `sensitivity` may be stricter than the
    /// invite's (never less strict).
    public init(identity: MeetingIdentity, name: String, invite: SharedMeetingInvite, localRef: String,
                sensitivity: SharedMeetingSensitivity? = nil, store: SharedMeetingPairingStore? = nil) {
        self.identity = identity
        self.name = String(name.prefix(40))
        self.invite = invite
        self.localRef = localRef
        self.sensitivity = max(invite.sensitivity, sensitivity ?? invite.sensitivity)
        self.store = store
        state = .scanned
        channel = SharedMeetingChannel(meetingID: invite.meetingID, identity: identity)
    }

    /// Picks up a meeting this device joined, after a relaunch.
    public init(restoring pairing: SharedMeetingPairing, identity: MeetingIdentity,
                store: SharedMeetingPairingStore? = nil, now: Date = Date()) throws {
        guard !pairing.isExpired(at: now) else {
            try? store?.delete(meetingID: pairing.meetingID)
            throw MeetingTrustError.expired
        }
        guard pairing.format == SharedMeetingPairing.currentFormat else {
            throw MeetingTrustError.unsupportedVersion(pairing.format)
        }
        guard !pairing.isHost, pairing.me == identity.id else { throw MeetingTrustError.wrongRecipient }
        self.identity = identity
        name = pairing.myName
        invite = nil
        localRef = pairing.localRef
        sensitivity = pairing.roster.member(identity.id)?.consent.sensitivity ?? pairing.roster.sensitivity
        self.store = store
        self.pairing = pairing
        state = .joined
        channel = SharedMeetingChannel(meetingID: pairing.meetingID, identity: identity, nextSeq: pairing.nextSeq,
                                       lastSeq: pairing.lastSeq)
        for epoch in pairing.keys.keys.sorted() {
            if let grant = pairing.grant(epoch: epoch) { try channel.ring.accept(grant) }
        }
    }

    // MARK: Joining

    /// The person agrees on the consent screen: the hello to send.
    public func consent(now: Date = Date()) throws -> SharedMeetingMessage {
        guard state == .scanned, let invite else { throw MeetingTrustError.malformed("already asked to join") }
        guard !invite.isExpired(at: now) else { throw MeetingTrustError.expired }
        let consent = try SharedMeetingConsent(meetingID: meetingID, identity: identity, name: name, role: "guest",
                                               sensitivity: sensitivity, consentedAt: now)
        state = .waiting
        return .hello(.init(card: try identity.card(),
                            proof: try identity.joinProof(meetingID: meetingID, sessionNonce: invite.nonce),
                            consent: consent))
    }

    // MARK: Messages from the host

    public func receive(_ message: SharedMeetingMessage) throws -> SharedMeetingMemberResult {
        // Its part is over: whatever still arrives (the host's last status,
        // say) changes nothing.
        guard ![.finished, .left, .removed, .ended, .declined].contains(state) else { return SharedMeetingMemberResult() }
        switch message {
        case .welcome(let welcome):
            return try receive(welcome)
        case .declined:
            if state == .waiting { state = .declined }
            return SharedMeetingMemberResult()
        case .update(let update):
            return try receive(update)
        case .chunk(let chunk):
            return try receive(chunk)
        case .resume(let status):
            return try receive(status)
        case .depart(let depart):
            guard let host = pairing?.hostCard ?? invite?.host, depart.meetingID == meetingID,
                  depart.verify(signer: host) else { throw MeetingTrustError.badSignature }
            var result = SharedMeetingMemberResult()
            switch depart.reason {
            case .removed where depart.participantID == identity.id:
                state = .removed
                result.notices.append(.youWereRemoved)
            case .ended:
                state = .ended
                result.notices.append(.ended)
            default:
                return result
            }
            forget()
            return result
        case .hello, .empty:
            throw MeetingTrustError.malformed("unexpected message")
        }
    }

    private func receive(_ welcome: SharedMeetingMessage.Welcome) throws -> SharedMeetingMemberResult {
        guard state == .waiting, let invite else { throw MeetingTrustError.consentRequired }
        guard welcome.consent.participant.isSameParticipant(as: invite.host),
              welcome.consent.isValid(meetingID: meetingID, role: "host") else { throw MeetingTrustError.consentRequired }
        try welcome.roster.verify(host: invite.host, meetingID: meetingID)
        guard let me = welcome.roster.member(identity.id), me.consent.sensitivity == sensitivity,
              welcome.roster.sensitivity >= sensitivity else { throw MeetingTrustError.notAdmitted }
        let grant = try welcome.envelope.unwrap(as: identity, from: invite.host, meetingID: meetingID)
        guard grant.epoch == welcome.roster.epoch else { throw MeetingTrustError.epochConflict(grant.epoch) }
        try channel.ring.accept(grant)
        pairing = try SharedMeetingPairing(meetingID: meetingID, role: "guest", me: identity.id, myName: name,
                                           hostCard: invite.host, roster: welcome.roster, grant: grant,
                                           localRef: localRef)
        state = .joined
        try save()
        var result = SharedMeetingMemberResult()
        result.outgoing.append(try status())
        return result
    }

    private func receive(_ update: SharedMeetingMessage.Update) throws -> SharedMeetingMemberResult {
        guard state == .joined, var pairing else { throw MeetingTrustError.consentRequired }
        let old = pairing.roster
        guard update.roster.version > old.version else { return SharedMeetingMemberResult() }
        try update.roster.verify(host: pairing.hostCard, meetingID: meetingID)
        guard old.accepts(update.roster) else { throw MeetingTrustError.malformed("roster went back") }
        if let envelope = update.envelope {
            let grant = try envelope.unwrap(as: identity, from: pairing.hostCard, meetingID: meetingID)
            try channel.ring.accept(grant)
            pairing.keys[grant.epoch] = grant.key.withUnsafeBytes { Data($0) }
        }
        var result = SharedMeetingMemberResult()
        if update.roster.gone.contains(identity.id) {
            state = .removed
            result.notices.append(.youWereRemoved)
            forget()
            return result
        }
        guard update.roster.contains(identity.id) else { throw MeetingTrustError.notAdmitted }
        pairing.roster = update.roster
        self.pairing = pairing
        let oldIDs = Set(old.members.map(\.id))
        for member in update.roster.members where !oldIDs.contains(member.id) {
            result.notices.append(.joined(name: member.name))
        }
        for gone in update.roster.gone where !old.gone.contains(gone) {
            if let member = old.member(gone) { result.notices.append(.stopped(name: member.name)) }
            channel.forget(sender: gone)
            outbox[gone] = nil
            self.pairing?.delivered.removeAll { $0 == gone }
        }
        if update.roster.sensitivity > old.sensitivity { result.notices.append(.raisedSensitivity) }
        try sealMissing()
        try save()
        result.outgoing += pending()
        return try result.with(checkFinished())
    }

    private func receive(_ chunk: SharedTranscriptChunk) throws -> SharedMeetingMemberResult {
        guard state == .joined, let roster else { throw MeetingTrustError.consentRequired }
        guard let sender = roster.member(chunk.senderID), sender.id != identity.id,
              !roster.empty.contains(sender.id) else { throw MeetingTrustError.notAdmitted }
        var result = SharedMeetingMemberResult()
        guard pairing?.received.contains(sender.id) != true else { return result }
        guard let transcript = try channel.open(chunk, from: sender.card) else { return result }
        pairing?.received.append(sender.id)
        try save()
        result.transcripts.append(transcript)
        result.outgoing.append(try status())
        return try result.with(checkFinished())
    }

    private func receive(_ status: SharedMeetingMessage.Resume) throws -> SharedMeetingMemberResult {
        guard state == .joined, let pairing else { throw MeetingTrustError.consentRequired }
        guard status.meetingID == meetingID, status.verify(signer: pairing.hostCard) else {
            throw MeetingTrustError.badSignature
        }
        hostHoldings = status.holdings
        for holding in status.holdings where holding.sender == identity.id && holding.complete {
            if self.pairing?.delivered.contains(holding.recipient) == false {
                self.pairing?.delivered.append(holding.recipient)
            }
            outbox[holding.recipient] = nil
        }
        try save()
        var result = SharedMeetingMemberResult()
        result.outgoing += pending()
        return try result.with(checkFinished())
    }

    // MARK: This device's transcript

    /// This guest's status, sent first on every link and whenever a copy
    /// finishes arriving: what it holds of each copy addressed to it.
    public func status() throws -> SharedMeetingMessage {
        guard state == .joined, let pairing else { throw MeetingTrustError.consentRequired }
        let holdings = pairing.roster.members.filter { $0.id != identity.id }.map { sender in
            let complete = pairing.received.contains(sender.id)
            let held = complete ? nil : channel.held(from: sender.id)
            return SharedMeetingMessage.Holding(sender: sender.id, recipient: identity.id, complete: complete,
                                                transfer: held?.transfer ?? "", pieces: held?.pieces ?? [])
        }
        return .resume(try .make(meetingID: meetingID, epoch: channel.ring.currentEpoch,
                                 rosterVersion: pairing.roster.version, holdings: holdings, signer: identity))
    }

    /// Seals one copy of this device's transcript for each other member
    /// and returns what can go to the host now.
    public func prepare(_ transcript: SharedTranscript) throws -> SharedMeetingMemberResult {
        guard state == .joined else { throw state == .left ? MeetingTrustError.left : MeetingTrustError.consentRequired }
        var result = SharedMeetingMemberResult()
        guard ownTranscript == nil, pairing?.sentEmpty != true else {
            result.outgoing = pending()
            return result
        }
        ownTranscript = transcript
        try sealMissing()
        result.outgoing = pending()
        return try result.with(checkFinished())
    }

    /// This device's recording failed: tells the others not to wait.
    public func markEmpty() throws -> SharedMeetingMemberResult {
        guard state == .joined, ownTranscript == nil, pairing?.sentEmpty != true else { return SharedMeetingMemberResult() }
        pairing?.sentEmpty = true
        try save()
        let empty = SharedMeetingMessage.Empty(
            meetingID: meetingID, participantID: identity.id,
            signature: try identity.sign(purpose: .empty, fields: SharedMeetingMessage.Empty.fields(
                meetingID: meetingID, participantID: identity.id)))
        var result = SharedMeetingMemberResult()
        result.outgoing.append(.empty(empty))
        return try result.with(checkFinished())
    }

    /// Stops sharing: the signed depart to send if linked. Nothing is
    /// sealed or opened afterwards, and the pairing is wiped. What already
    /// arrived stays.
    public func leave() throws -> SharedMeetingMessage {
        let depart = try SharedMeetingMessage.Depart.make(meetingID: meetingID, participantID: identity.id,
                                                          reason: .stopped, signer: identity)
        state = .left
        forget()
        return .depart(depart)
    }

    /// The link closed: the next one starts with fresh statuses.
    public func linkClosed() {
        hostHoldings = nil
        sentOnLink = []
    }

    /// Everyone in the meeting, as this guest sees them.
    public func people() -> [SharedMeetingPerson] {
        guard let pairing else { return [] }
        return pairing.roster.members.map { member in
            SharedMeetingPerson(
                id: member.id, name: member.name, fingerprint: member.card.fingerprint, isHost: member.isHost,
                isMe: member.id == identity.id, arrival: member.arrival, from: member.fromDate,
                receivedTheirs: pairing.received.contains(member.id),
                hasMine: pairing.delivered.contains(member.id),
                empty: pairing.roster.empty.contains(member.id), linked: false, done: false)
        }
    }

    /// Wipes the stored pairing and the outbox.
    public func forget() {
        outbox = [:]
        ownTranscript = nil
        linkClosed()
        if let id = pairing?.meetingID ?? invite?.meetingID { try? store?.delete(meetingID: id) }
    }

    // MARK: Internals

    private func save() throws {
        guard var pairing else { return }
        pairing.nextSeq = channel.nextSeq
        pairing.lastSeq = channel.floors
        self.pairing = pairing
        try store?.save(pairing)
    }

    private func sealMissing() throws {
        guard let transcript = ownTranscript, let pairing else { return }
        for member in pairing.roster.members where member.id != identity.id
            && outbox[member.id] == nil && !pairing.delivered.contains(member.id) {
            var copy = transcript.trimmed(from: member.fromDate)
            copy.sensitivity = pairing.roster.sensitivity
            outbox[member.id] = try channel.seal(copy, for: member.id)
        }
        try save()
    }

    /// Chunks the host lacks of this guest's copies (by its latest status
    /// on this link), not yet sent on it.
    private func pending() -> [SharedMeetingMessage] {
        guard state == .joined, let holdings = hostHoldings else { return [] }
        var out: [SharedMeetingMessage] = []
        for (recipient, chunks) in outbox.sorted(by: { $0.key < $1.key }) {
            let holding = holdings.first { $0.sender == identity.id && $0.recipient == recipient }
            if holding?.complete == true { continue }
            guard let first = chunks.first else { continue }
            let held = holding?.transfer == first.transfer ? Set(holding?.pieces ?? []) : []
            for chunk in chunks where !held.contains(chunk.index) {
                let tag = "\(chunk.transfer)#\(chunk.index)"
                guard !sentOnLink.contains(tag) else { continue }
                sentOnLink.insert(tag)
                out.append(.chunk(chunk))
            }
        }
        return out
    }

    /// Holds every transcript it expects, and the host holds its copies
    /// for everyone: sends `depart done` and wipes the pairing.
    private func checkFinished() throws -> SharedMeetingMemberResult {
        var result = SharedMeetingMemberResult()
        guard state == .joined, let pairing, hasTranscriptReady else { return result }
        let others = pairing.roster.members.filter { $0.id != identity.id }
        guard others.allSatisfy({ pairing.roster.empty.contains($0.id) || pairing.received.contains($0.id) }),
              pairing.sentEmpty || others.allSatisfy({ pairing.delivered.contains($0.id) })
        else { return result }
        let depart = try SharedMeetingMessage.Depart.make(meetingID: meetingID, participantID: identity.id,
                                                          reason: .done, signer: identity)
        result.outgoing.append(.depart(depart))
        result.finished = true
        state = .finished
        forget()
        return result
    }
}

@available(macOS 14.0, iOS 17.0, *)
extension SharedMeetingMemberResult {
    func with(_ other: SharedMeetingMemberResult) -> SharedMeetingMemberResult {
        var out = self
        out.outgoing += other.outgoing
        out.transcripts += other.transcripts
        out.notices += other.notices
        out.finished = out.finished || other.finished
        return out
    }
}
