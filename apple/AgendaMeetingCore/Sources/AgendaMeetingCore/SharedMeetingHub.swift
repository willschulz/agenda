import CryptoKit
import Foundation

/// What a step of the protocol produced: messages to send, transcripts
/// that finished arriving, and things to tell people.
@available(macOS 14.0, iOS 17.0, *)
public struct SharedMeetingHubResult: Equatable, Sendable {
    public var outgoing: [SharedMeetingOutgoing] = []
    public var transcripts: [SharedTranscript] = []
    public var notices: [SharedMeetingNotice] = []
    /// Set when a resume identified which member a link belongs to.
    public var linkMember: String?
    /// The host's part is over (everyone finished): the pairing and the
    /// spool are already wiped.
    public var finished = false

    mutating func merge(_ other: SharedMeetingHubResult) {
        outgoing += other.outgoing
        transcripts += other.transcripts
        notices += other.notices
        linkMember = linkMember ?? other.linkMember
        finished = finished || other.finished
    }
}

/// One person in a shared meeting as this device sees it, for the list of
/// people on screen.
public struct SharedMeetingPerson: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let fingerprint: String
    public let isHost: Bool
    public let isMe: Bool
    public let arrival: SharedMeetingArrival?
    /// They receive only from this moment (host chose "Only from now").
    public let from: Date?
    /// Their transcript has reached this device.
    public let receivedTheirs: Bool
    /// Host: they hold the host's transcript. Guest: unused.
    public let hasMine: Bool
    /// They have no transcript to send.
    public let empty: Bool
    /// Host: linked right now.
    public let linked: Bool
    /// Host: they finished.
    public let done: Bool
}

/// The host's side of a shared meeting: shows codes, approves people one
/// by one, signs the roster, hands out keys (a new epoch on every
/// admission and every removal), relays each guest's sealed copies to the
/// others (keeping them in a spool until delivered), and sends its own.
///
/// Every method returns what to send to whom; the app sends each message
/// on that member's link if one is up and drops it otherwise: whatever was
/// dropped is sent again when the member next reconnects, from its
/// `resume`.
@available(macOS 14.0, iOS 17.0, *)
public final class SharedMeetingHub {
    public struct Pending: Equatable, Sendable {
        public let card: MeetingParticipantCard
        public let consent: SharedMeetingConsent
        public let arrival: SharedMeetingArrival
        let proof: Data
        public var id: String { card.id }
        public var name: String { consent.name }
        public var fingerprint: String { card.fingerprint }
        /// They agreed to Sensitive on a Normal meeting: letting them in
        /// makes it Sensitive for everyone.
        public let raisesSensitivity: Bool
    }

    public let identity: MeetingIdentity
    public let name: String
    public private(set) var pairing: SharedMeetingPairing
    /// The code on screen now, if any.
    public private(set) var invite: SharedMeetingInvite?
    let channel: SharedMeetingChannel
    private let spool: SharedMeetingSpool
    private let store: SharedMeetingPairingStore?
    private var usedProofs: Set<Data> = []
    private var linked: Set<String> = []
    /// Each linked member's latest status.
    private var peerHoldings: [String: [SharedMeetingMessage.Holding]] = [:]
    /// Pieces sent on each member's current link ("transfer#index").
    private var sentOnLink: [String: Set<String>] = [:]
    /// The host's own copies, by recipient.
    private var outbox: [String: [SharedTranscriptChunk]] = [:]
    private var ownTranscript: SharedTranscript?
    public private(set) var finished = false

    public var meetingID: String { pairing.meetingID }
    public var roster: SharedMeetingRoster { pairing.roster }
    public var currentEpoch: UInt32 { channel.ring.currentEpoch }
    public var hasTranscriptReady: Bool { ownTranscript != nil || pairing.sentEmpty }

    /// Starts hosting `meetingID` (the session being recorded).
    public init(identity: MeetingIdentity, name: String, meetingID: String, localRef: String,
                sensitivity: SharedMeetingSensitivity = .normal, store: SharedMeetingPairingStore? = nil,
                spool: SharedMeetingSpool = MemorySharedMeetingSpool(), now: Date = Date()) throws {
        self.identity = identity
        self.name = String(name.prefix(40))
        self.store = store
        self.spool = spool
        channel = SharedMeetingChannel(meetingID: meetingID, identity: identity)
        let grant = channel.ring.rotate()
        let consent = try SharedMeetingConsent(meetingID: meetingID, identity: identity, name: self.name,
                                               role: "host", sensitivity: sensitivity, consentedAt: now)
        let roster = try SharedMeetingRoster(
            meetingID: meetingID, version: 1, epoch: grant.epoch, sensitivity: sensitivity,
            members: [.init(consent: consent, arrival: nil, from: nil)], gone: [], empty: [], host: identity)
        pairing = try SharedMeetingPairing(meetingID: meetingID, role: "host", me: identity.id, myName: self.name,
                                           hostCard: try identity.card(), roster: roster, grant: grant,
                                           localRef: localRef, createdAt: now)
    }

    /// Picks up a meeting this device hosted, after a relaunch. Refuses an
    /// expired record (and wipes it), a guest's, or another identity's.
    public init(restoring pairing: SharedMeetingPairing, identity: MeetingIdentity,
                store: SharedMeetingPairingStore? = nil, spool: SharedMeetingSpool = MemorySharedMeetingSpool(),
                now: Date = Date()) throws {
        guard !pairing.isExpired(at: now) else {
            try? store?.delete(meetingID: pairing.meetingID)
            spool.dropAll()
            throw MeetingTrustError.expired
        }
        guard pairing.format == SharedMeetingPairing.currentFormat else {
            throw MeetingTrustError.unsupportedVersion(pairing.format)
        }
        guard pairing.isHost, pairing.me == identity.id, pairing.hostCard.id == identity.id else {
            throw MeetingTrustError.wrongHost
        }
        self.identity = identity
        name = pairing.myName
        self.pairing = pairing
        self.store = store
        self.spool = spool
        channel = SharedMeetingChannel(meetingID: pairing.meetingID, identity: identity, nextSeq: pairing.nextSeq,
                                       lastSeq: pairing.lastSeq)
        for epoch in pairing.keys.keys.sorted() {
            if let grant = pairing.grant(epoch: epoch) { try channel.ring.accept(grant) }
        }
    }

    // MARK: Codes and admission

    /// A fresh code for people to join with (the previous one is spent).
    /// `arrival` says how it will reach them: shown as a QR code, or sent
    /// by AirDrop.
    public func makeInvite(arrival: SharedMeetingArrival = .qr, now: Date = Date()) throws -> SharedMeetingInvite {
        guard !finished else { throw MeetingTrustError.left }
        let invite = try SharedMeetingInvite.make(
            meetingID: meetingID, host: identity, hostName: name, capacity: SharedMeetingInvite.maxCapacity,
            sensitivity: roster.sensitivity, arrival: arrival, now: now)
        self.invite = invite
        return invite
    }

    /// The code screen closed: the code is spent.
    public func closeInvite() { invite = nil }

    public var isFull: Bool { roster.members.count >= SharedMeetingInvite.maxCapacity }

    /// Checks someone's hello before asking the host to approve them.
    public func review(_ hello: SharedMeetingMessage.Hello, now: Date = Date()) throws -> Pending {
        guard let invite, !invite.isExpired(at: now), !usedProofs.contains(hello.proof) else {
            throw MeetingTrustError.expired
        }
        guard !isFull else { throw MeetingTrustError.malformed("the meeting is full") }
        guard MeetingTrust.verifyJoin(proof: hello.proof, card: hello.card, meetingID: meetingID,
                                      sessionNonce: invite.nonce) else { throw MeetingTrustError.badSignature }
        guard hello.consent.participant.isSameParticipant(as: hello.card),
              hello.consent.isValid(meetingID: meetingID, role: "guest"),
              hello.consent.sensitivity >= invite.sensitivity else { throw MeetingTrustError.consentRequired }
        guard !roster.contains(hello.card.id), !roster.gone.contains(hello.card.id) else {
            throw MeetingTrustError.notAdmitted
        }
        return Pending(card: hello.card, consent: hello.consent, arrival: invite.arrival, proof: hello.proof,
                       raisesSensitivity: hello.consent.sensitivity > roster.sensitivity)
    }

    /// The host lets `pending` in (that is the host's own consent to share
    /// with them). By default they receive the whole meeting; with
    /// `onlyFromNow`, only words said from `now` on. Returns the welcome
    /// for the joining link (which becomes their link) and the updates for
    /// everyone else. The key moves to a new epoch.
    public func admit(_ pending: Pending, onlyFromNow: Bool = false,
                      now: Date = Date()) throws -> (welcome: SharedMeetingMessage, result: SharedMeetingHubResult) {
        guard invite != nil, !usedProofs.contains(pending.proof), !isFull,
              !roster.contains(pending.id), !roster.gone.contains(pending.id) else { throw MeetingTrustError.expired }
        usedProofs.insert(pending.proof)
        let raised = pending.consent.sensitivity > roster.sensitivity
        let from: Int64? = onlyFromNow ? Int64((now.timeIntervalSince1970 * 1000).rounded()) : nil
        let member = SharedMeetingRoster.Member(consent: pending.consent, arrival: pending.arrival, from: from)
        let grant = try rotate(members: roster.members + [member], gone: roster.gone, empty: roster.empty,
                               sensitivity: max(roster.sensitivity, pending.consent.sensitivity))
        pairing.memberEpochs[pending.id] = grant.epoch
        try save()
        let welcome = SharedMeetingMessage.welcome(.init(
            consent: roster.host.consent, envelope: try MeetingKeyEnvelope.wrap(grant, host: identity, to: pending.card),
            roster: roster))
        linked.insert(pending.id)
        sentOnLink[pending.id] = []
        var result = try broadcast(except: pending.id, grant: grant)
        result.notices.append(.joined(name: pending.name))
        if raised { result.notices.append(.raisedSensitivity) }
        try sealMissing()
        return (welcome, result)
    }

    /// Removes someone at any time (they were let in by mistake, say): the
    /// key changes, they get nothing further, and copies to or from them
    /// that haven't been delivered are dropped. What already reached them
    /// can't be recalled. Returns the message telling them (if linked).
    public func remove(_ id: String) throws -> SharedMeetingHubResult {
        guard let member = roster.member(id), !member.isHost else { throw MeetingTrustError.notAdmitted }
        var result = SharedMeetingHubResult()
        if linked.contains(id) {
            let depart = try SharedMeetingMessage.Depart.make(meetingID: meetingID, participantID: id,
                                                              reason: .removed, signer: identity)
            result.outgoing.append(.init(to: id, message: .depart(depart)))
        }
        result.merge(try drop(id, notice: .removed(name: member.name)))
        return result
    }

    /// Ends the meeting for everyone: tells each linked guest, and wipes
    /// this device's pairing and spool. Guests not linked learn of it when
    /// their own wait runs out. What was already exchanged stays.
    public func endForEveryone() throws -> SharedMeetingHubResult {
        var result = SharedMeetingHubResult()
        for id in linked.sorted() {
            let depart = try SharedMeetingMessage.Depart.make(meetingID: meetingID, participantID: identity.id,
                                                              reason: .ended, signer: identity)
            result.outgoing.append(.init(to: id, message: .depart(depart)))
        }
        forget()
        result.finished = true
        return result
    }

    // MARK: The host's own transcript

    /// Seals the host's transcript once per guest (trimmed for those let
    /// in "only from now") and returns what can go out now.
    public func prepare(_ transcript: SharedTranscript) throws -> SharedMeetingHubResult {
        guard !finished else { throw MeetingTrustError.left }
        guard ownTranscript == nil, !pairing.sentEmpty else { return pendingForAll() }
        ownTranscript = transcript
        try sealMissing()
        var result = pendingForAll()
        result.merge(checkFinished())
        return result
    }

    /// The host's recording failed: nobody waits for its transcript.
    public func markEmpty() throws -> SharedMeetingHubResult {
        guard !pairing.sentEmpty, ownTranscript == nil else { return SharedMeetingHubResult() }
        pairing.sentEmpty = true
        try resign(empty: roster.empty + [identity.id])
        var result = try broadcast(except: nil, grant: nil)
        result.merge(checkFinished())
        return result
    }

    // MARK: Messages from guests

    /// A message from a guest on a link. `member` is who the link belongs
    /// to once known (from the admission, or from the result's
    /// `linkMember` after the first resume).
    public func receive(_ message: SharedMeetingMessage, from member: String?) throws -> SharedMeetingHubResult {
        guard !finished else { throw MeetingTrustError.left }
        switch message {
        case .resume(let status):
            return try receive(status)
        case .chunk(let chunk):
            guard let member, chunk.senderID == member else { throw MeetingTrustError.notAdmitted }
            return try receive(chunk)
        case .depart(let depart):
            guard let member, depart.participantID == member, let card = roster.member(member)?.card,
                  depart.meetingID == meetingID, depart.verify(signer: card) else { throw MeetingTrustError.badSignature }
            switch depart.reason {
            case .done:
                if !pairing.done.contains(member) { pairing.done.append(member) }
                linkClosed(member)
                try save()
                return checkFinished()
            case .stopped:
                return try drop(member, notice: .stopped(name: roster.member(member)?.name ?? ""))
            case .removed, .ended:
                throw MeetingTrustError.malformed("only the host removes or ends")
            }
        case .empty(let empty):
            guard let member, empty.participantID == member, empty.meetingID == meetingID,
                  let card = roster.member(member)?.card,
                  MeetingTrust.verify(signature: empty.signature, purpose: .empty,
                                      fields: SharedMeetingMessage.Empty.fields(meetingID: meetingID, participantID: member),
                                      signingKey: card.signingKey) else { throw MeetingTrustError.badSignature }
            guard !roster.empty.contains(member) else { return SharedMeetingHubResult() }
            spool.drop(participant: member)
            try resign(empty: roster.empty + [member])
            var result = try broadcast(except: nil, grant: nil)
            result.merge(checkFinished())
            return result
        case .hello, .welcome, .declined, .update:
            throw MeetingTrustError.malformed("unexpected message")
        }
    }

    /// A member's link closed: the next one starts with fresh statuses.
    public func linkClosed(_ member: String) {
        linked.remove(member)
        peerHoldings[member] = nil
        sentOnLink[member] = nil
    }

    private func receive(_ status: SharedMeetingMessage.Resume) throws -> SharedMeetingHubResult {
        guard status.meetingID == meetingID else { throw MeetingTrustError.wrongMeeting }
        let id = status.participantID
        var result = SharedMeetingHubResult()
        result.linkMember = id
        if roster.gone.contains(id) {
            // Stopped or removed: tell them, and nothing else.
            let depart = try SharedMeetingMessage.Depart.make(meetingID: meetingID, participantID: id,
                                                              reason: .removed, signer: identity)
            result.outgoing.append(.init(to: id, message: .depart(depart)))
            return result
        }
        guard let member = roster.member(id), !member.isHost else { throw MeetingTrustError.notAdmitted }
        guard status.verify(signer: member.card) else { throw MeetingTrustError.badSignature }
        if !linked.contains(id) {
            linked.insert(id)
            sentOnLink[id] = []
        }
        peerHoldings[id] = status.holdings
        pairing.memberEpochs[id] = max(pairing.memberEpochs[id] ?? 0, status.epoch)
        if status.epoch < roster.epoch || status.rosterVersion < roster.version {
            let envelope = status.epoch < roster.epoch
                ? try channel.ring.current.map { try MeetingKeyEnvelope.wrap($0, host: identity, to: member.card) }
                : nil
            result.outgoing.append(.init(to: id, message: .update(.init(roster: roster, envelope: envelope))))
            if envelope != nil { pairing.memberEpochs[id] = roster.epoch }
        }
        for holding in status.holdings where holding.recipient == id && holding.complete {
            if holding.sender == identity.id {
                if !pairing.delivered.contains(id) { pairing.delivered.append(id) }
                outbox[id] = nil
            } else {
                let pair = holding.sender + ">" + id
                if !pairing.relayed.contains(pair) { pairing.relayed.append(pair) }
                spool.drop(sender: holding.sender, recipient: id)
            }
        }
        try save()
        result.outgoing.append(.init(to: id, message: try statusMessage(for: id)))
        result.outgoing += pending(for: id)
        result.merge(checkFinished())
        return result
    }

    private func receive(_ chunk: SharedTranscriptChunk) throws -> SharedMeetingHubResult {
        let sender = chunk.senderID
        guard let card = roster.member(sender)?.card, !roster.empty.contains(sender) else {
            throw MeetingTrustError.notAdmitted
        }
        var result = SharedMeetingHubResult()
        if chunk.recipientID == identity.id {
            guard !pairing.received.contains(sender) else { return result }
            guard let transcript = try channel.open(chunk, from: card) else { return result }
            pairing.received.append(sender)
            try save()
            result.transcripts.append(transcript)
            result.outgoing.append(.init(to: sender, message: try statusMessage(for: sender)))
            result.merge(checkFinished())
            return result
        }
        // A copy for another guest: check it's really from this sender and
        // for someone on the list, then keep it until it's delivered.
        let recipient = chunk.recipientID
        guard recipient != sender, roster.member(recipient).map({ !$0.isHost }) == true else {
            throw MeetingTrustError.wrongRecipient
        }
        guard chunk.format == SharedTranscriptChunk.currentFormat, chunk.meetingID == meetingID,
              chunk.verify(from: card) else { throw MeetingTrustError.badSignature }
        let pair = sender + ">" + recipient
        guard !pairing.relayed.contains(pair) else { return result }
        let wasComplete = spool.isComplete(sender: sender, recipient: recipient)
        try spool.put(chunk)
        result.outgoing += pending(for: recipient)
        if !wasComplete, spool.isComplete(sender: sender, recipient: recipient) {
            result.outgoing.append(.init(to: sender, message: try statusMessage(for: sender)))
        }
        return result
    }

    // MARK: Status

    /// Everyone in the meeting, as this host sees them.
    public func people() -> [SharedMeetingPerson] {
        roster.members.map { member in
            SharedMeetingPerson(
                id: member.id, name: member.name, fingerprint: member.card.fingerprint, isHost: member.isHost,
                isMe: member.id == identity.id, arrival: member.arrival, from: member.fromDate,
                receivedTheirs: pairing.received.contains(member.id), hasMine: pairing.delivered.contains(member.id),
                empty: roster.empty.contains(member.id), linked: linked.contains(member.id),
                done: pairing.done.contains(member.id))
        }
    }

    /// Wipes the pairing and the spool (the meeting is over on this host,
    /// it was deleted, or sharing was switched off).
    public func forget() {
        finished = true
        outbox = [:]
        ownTranscript = nil
        linked = []
        spool.dropAll()
        try? store?.delete(meetingID: pairing.meetingID)
    }

    // MARK: Internals

    private func save() throws {
        pairing.nextSeq = channel.nextSeq
        pairing.lastSeq = channel.floors
        try store?.save(pairing)
    }

    /// A new epoch and a new roster signed for it.
    private func rotate(members: [SharedMeetingRoster.Member], gone: [String], empty: [String],
                        sensitivity: SharedMeetingSensitivity) throws -> MeetingKeyGrant {
        let grant = channel.ring.rotate()
        pairing.keys[grant.epoch] = grant.key.withUnsafeBytes { Data($0) }
        pairing.roster = try SharedMeetingRoster(
            meetingID: meetingID, version: roster.version + 1, epoch: grant.epoch, sensitivity: sensitivity,
            members: members, gone: gone, empty: empty, host: identity)
        return grant
    }

    /// The same epoch, a new roster version (someone has nothing to send).
    private func resign(empty: [String]) throws {
        pairing.roster = try SharedMeetingRoster(
            meetingID: meetingID, version: roster.version + 1, epoch: roster.epoch, sensitivity: roster.sensitivity,
            members: roster.members, gone: roster.gone, empty: empty, host: identity)
        try save()
    }

    /// The new roster (and key, when `grant` is set) to every linked
    /// guest but `except`.
    private func broadcast(except: String?, grant: MeetingKeyGrant?) throws -> SharedMeetingHubResult {
        var result = SharedMeetingHubResult()
        for member in roster.guests where member.id != except && linked.contains(member.id) {
            let envelope = try grant.map { try MeetingKeyEnvelope.wrap($0, host: identity, to: member.card) }
            if grant != nil { pairing.memberEpochs[member.id] = grant!.epoch }
            result.outgoing.append(.init(to: member.id, message: .update(.init(roster: roster, envelope: envelope))))
        }
        try save()
        return result
    }

    private func drop(_ id: String, notice: SharedMeetingNotice) throws -> SharedMeetingHubResult {
        let members = roster.members.filter { $0.id != id }
        let grant = try rotate(members: members, gone: roster.gone + [id], empty: roster.empty.filter { $0 != id },
                               sensitivity: roster.sensitivity)
        spool.drop(participant: id)
        outbox[id] = nil
        linkClosed(id)
        channel.forget(sender: id)
        pairing.delivered.removeAll { $0 == id }
        pairing.done.removeAll { $0 == id }
        pairing.memberEpochs[id] = nil
        pairing.relayed.removeAll { $0.hasPrefix(id + ">") || $0.hasSuffix(">" + id) }
        var result = try broadcast(except: nil, grant: grant)
        result.notices.append(notice)
        result.merge(checkFinished())
        return result
    }

    /// Seals the host's copy for every guest who lacks one.
    private func sealMissing() throws {
        guard let transcript = ownTranscript else { return }
        for member in roster.guests where outbox[member.id] == nil && !pairing.delivered.contains(member.id) {
            var copy = transcript.trimmed(from: member.fromDate)
            copy.sensitivity = roster.sensitivity
            outbox[member.id] = try channel.seal(copy, for: member.id)
        }
        try save()
    }

    /// The host's status for `member`: what it holds of each of the
    /// member's copies (its own, and those it relays).
    private func statusMessage(for member: String) throws -> SharedMeetingMessage {
        let holdings = roster.members.filter { $0.id != member }.map { other -> SharedMeetingMessage.Holding in
            if other.id == identity.id {
                let held = pairing.received.contains(member) ? nil : channel.held(from: member)
                return .init(sender: member, recipient: identity.id, complete: pairing.received.contains(member),
                             transfer: held?.transfer ?? "", pieces: held?.pieces ?? [])
            }
            let chunks = spool.chunks(sender: member, recipient: other.id)
            let complete = pairing.relayed.contains(member + ">" + other.id)
                || spool.isComplete(sender: member, recipient: other.id)
            return .init(sender: member, recipient: other.id, complete: complete,
                         transfer: complete ? "" : chunks.first?.transfer ?? "",
                         pieces: complete ? [] : chunks.map(\.index))
        }
        return .resume(try .make(meetingID: meetingID, epoch: roster.epoch, rosterVersion: roster.version,
                                 holdings: holdings, signer: identity))
    }

    /// Chunks `member` still lacks (by its latest status on this link),
    /// not yet sent on it: the host's own copy and the copies it relays.
    private func pending(for member: String) -> [SharedMeetingOutgoing] {
        guard linked.contains(member), let holdings = peerHoldings[member] else { return [] }
        var out: [SharedMeetingOutgoing] = []
        for sender in roster.members where sender.id != member && !roster.empty.contains(sender.id) {
            let holding = holdings.first { $0.sender == sender.id && $0.recipient == member }
            if holding?.complete == true { continue }
            let chunks = sender.id == identity.id ? outbox[member] ?? [] : spool.chunks(sender: sender.id, recipient: member)
            guard let first = chunks.first else { continue }
            let held = holding?.transfer == first.transfer ? Set(holding?.pieces ?? []) : []
            for chunk in chunks where !held.contains(chunk.index) {
                let tag = "\(chunk.transfer)#\(chunk.index)"
                guard sentOnLink[member]?.contains(tag) != true else { continue }
                sentOnLink[member, default: []].insert(tag)
                out.append(.init(to: member, message: .chunk(chunk)))
            }
        }
        return out
    }

    private func pendingForAll() -> SharedMeetingHubResult {
        var result = SharedMeetingHubResult()
        for id in linked.sorted() { result.outgoing += pending(for: id) }
        return result
    }

    /// Everyone still in has finished (so each holds every transcript and
    /// the host has theirs): the host's part is over.
    private func checkFinished() -> SharedMeetingHubResult {
        var result = SharedMeetingHubResult()
        let guests = roster.guests
        guard !guests.isEmpty, hasTranscriptReady,
              guests.allSatisfy({ pairing.done.contains($0.id) }),
              guests.allSatisfy({ roster.empty.contains($0.id) || pairing.received.contains($0.id) })
        else { return result }
        forget()
        result.finished = true
        return result
    }
}
