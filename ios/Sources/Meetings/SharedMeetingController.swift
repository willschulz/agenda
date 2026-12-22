import AgendaMeetingCore
import AgendaMeetingPipeline
import Foundation
import Network

/// Labs switch for shared meetings (docs/features/shared_meetings.md). Off
/// by default; off, none of the shared-meeting screens or network code is
/// ever started.
enum SharedMeetingsLab {
    static let key = "agenda.labs.sharedMeetings"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

/// Runs one shared meeting on this iPhone (up to six people), as its host
/// (showing the code, letting people in) or as a guest (after scanning it).
/// The host's iPhone is the hub: guests link only to it, and it passes each
/// guest's sealed transcripts on to the others unchanged. Once a person's
/// own recording is transcribed, it goes to everyone; each transcript
/// received is filed as another recording of the same meeting, so the Mac
/// combines them like any other device's. Lives on the `MeetingLibrary`,
/// so it outlasts the screens that start it.
///
/// The protocol itself is `SharedMeetingHub` / `SharedMeetingMember` in
/// AgendaMeetingCore; this class adds the network links, the meeting's
/// files, and what the screens show. Each device keeps a pairing record
/// (keychain, 24 hours) and the host keeps relayed copies in the meeting's
/// folder, so a dropped link, a relaunch, or someone transcribing much
/// later all finish where they stopped while Agenda is open near the host.
@MainActor
final class SharedMeetingController: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// Host: the meeting is shared (the code may be showing).
        case hosting
        /// Guest: agreed, waiting for the host to let them in.
        case waitingForHost
        /// Guest: in the meeting and linked to the host.
        case joined
        /// Guest: in the meeting, not linked right now: it finishes when
        /// they're near the host with Agenda open.
        case waitingToSwap
        /// Every transcript exchanged.
        case finished
        /// Over before everything was exchanged (stopped, removed, ended,
        /// or the 24 hours ran out). Not an error: own recordings stay.
        case over(String)
        case failed(String)
    }

    /// Someone who scanned the code and agreed, waiting for the host.
    struct Approval: Identifiable, Equatable {
        let id: String
        let name: String
        let fingerprint: String
        let arrival: SharedMeetingArrival
        /// They asked for Sensitive on a Normal meeting: letting them in
        /// makes it Sensitive for everyone.
        let raisesSensitivity: Bool
    }

    @Published private(set) var phase: Phase = .idle
    /// Host: the code showing now (nil once closed or full).
    @Published private(set) var invite: SharedMeetingInvite?
    @Published private(set) var approvals: [Approval] = []
    /// Everyone in the meeting, this iPhone included.
    @Published private(set) var people: [SharedMeetingPerson] = []
    @Published private(set) var sensitivity: SharedMeetingSensitivity = .normal
    /// The host's name (for guests; the host's own name when hosting).
    @Published private(set) var hostName: String?
    /// "Casey joined", "Blake stopped sharing": the latest, shown under the
    /// banner on every phone.
    @Published private(set) var notice: String?
    /// The stored meeting this session belongs to.
    @Published private(set) var localMeetingID: String?
    @Published private(set) var isHost = false
    /// The transcript this iPhone shared doesn't name its owner: their
    /// voice profile matched no speaker, so others see them as "Speaker N"
    /// (D1: no loudness guess). Said under the banner.
    @Published private(set) var voiceUnmatched = false

    weak var library: MeetingLibrary?
    /// Tests: where a guest connects instead of the Bonjour service (the
    /// join and the reconnect), and whether the host advertises.
    var endpointOverride: NWEndpoint?
    var advertise = true
    var identityStore: ParticipantIdentityStore
    var pairingStore: SharedMeetingPairingStore
    /// Seconds between reconnect attempts (tests shorten them).
    var retryDelays: [Double] = [2, 5, 10, 20, 30]

    // Host
    private var hub: SharedMeetingHub?
    private var joinListener: SharedMeetingListener?
    private var resumeListeners: [UInt32: SharedMeetingListener] = [:]
    /// Each guest's current link.
    private var links: [String: SharedMeetingConnection] = [:]
    /// Which guest a link belongs to, once known.
    private var memberOf: [ObjectIdentifier: String] = [:]
    /// Links not yet known to belong to anyone (a hello or a resume next).
    private var unbound: [ObjectIdentifier: SharedMeetingConnection] = [:]
    private var pendings: [String: (pending: SharedMeetingHub.Pending, link: SharedMeetingConnection)] = [:]

    // Guest
    private var member: SharedMeetingMember?
    private var link: SharedMeetingConnection?

    private var retryTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var attempt = 0
    private var sharing = false
    private var savedRosterVersion: UInt32 = 0

    init(identityStore: ParticipantIdentityStore = SharedMeetingController.defaultIdentityStore(),
         pairingStore: SharedMeetingPairingStore = SharedMeetingController.defaultPairingStore()) {
        self.identityStore = identityStore
        self.pairingStore = pairingStore
    }

    /// The Data Protection keychain. Unsigned simulator builds have none:
    /// there (only) the identity lives in memory for the run.
    nonisolated static func defaultIdentityStore() -> ParticipantIdentityStore {
        let keychain = KeychainParticipantIdentityStore()
        #if targetEnvironment(simulator)
        if keychain.probe() != .ok { return MemoryParticipantIdentityStore() }
        #endif
        return keychain
    }

    /// Pairing records: the Data Protection keychain, this device only.
    /// Unsigned simulator builds (only) keep them in memory for the run.
    nonisolated static func defaultPairingStore() -> SharedMeetingPairingStore {
        let keychain = KeychainSharedMeetingPairingStore()
        #if targetEnvironment(simulator)
        if keychain.probe() != .ok { return MemorySharedMeetingPairingStore() }
        #endif
        return keychain
    }

    var isActive: Bool { phase != .idle }
    var localMeeting: StoredMeeting? { localMeetingID.flatMap { library?.meeting($0) } }
    var isShared: Bool { [.hosting, .joined, .waitingToSwap, .finished].contains(phase) }
    /// Everyone but this iPhone.
    var others: [SharedMeetingPerson] { people.filter { !$0.isMe } }

    /// Whether a new share can start (none is being set up or linked now;
    /// one still waiting stays stored and resumes on the next launch).
    var canStartNew: Bool {
        switch phase {
        case .idle, .waitingToSwap, .finished, .over, .failed: return true
        default: return false
        }
    }

    func myIdentity() throws -> MeetingIdentity {
        try identityStore.identity() ?? identityStore.createIdentity()
    }

    /// This iPhone's fingerprint, which the host compares on their screen.
    var myFingerprint: String { (try? myIdentity().fingerprint) ?? "" }

    /// The port the host listens on for the code, and for each reconnect
    /// service (tests).
    private(set) var joinPort: UInt16?
    private(set) var resumePorts: [UInt32: UInt16] = [:]
    /// The newest key this iPhone holds (tests aim a guest at the host's
    /// reconnect service for it).
    var currentEpoch: UInt32? { hub?.pairing.currentEpoch ?? member?.pairing?.currentEpoch }

    // MARK: Host

    /// Starts sharing the meeting being recorded and shows a code.
    func startHosting(localMeetingID: String, sessionID: String, name: String,
                      sensitivity: SharedMeetingSensitivity = .normal) {
        reset()
        do {
            let hub = try SharedMeetingHub(
                identity: try myIdentity(), name: name, meetingID: sessionID, localRef: localMeetingID,
                sensitivity: sensitivity, store: pairingStore, spool: FileSharedMeetingSpool(folder: Self.spoolFolder(localMeetingID)))
            self.hub = hub
            self.localMeetingID = localMeetingID
            isHost = true
            hostName = hub.name
            phase = .hosting
            showCode()
            watchExpiry(hub.pairing.expiresAt)
            refresh()
        } catch {
            phase = .failed("Couldn't start sharing: \(error)")
        }
    }

    /// Host: shows a (new) code so someone else can join. One code lets in
    /// each person once, up to six people in all, for 15 minutes.
    func showCode() {
        guard let hub, !hub.isFull else { return }
        do {
            let invite = try hub.makeInvite()
            joinListener?.cancel()
            let listener = try SharedMeetingListener(invite: invite, advertise: advertise, queue: .main)
            listener.start { [weak self] event in
                MainActor.assumeIsolated { self?.joinEvent(event) }
            }
            joinListener = listener
            self.invite = invite
        } catch {
            notice = "Couldn't show a code: \(error)"
        }
    }

    /// Host: nobody else can join with the code shown.
    func closeCode() {
        hub?.closeInvite()
        joinListener?.cancel()
        joinListener = nil
        joinPort = nil
        invite = nil
        for (_, entry) in pendings { entry.link.sendThenClose(.declined) }
        pendings = [:]
        approvals = []
    }

    var isFull: Bool { hub?.isFull ?? false }

    private func joinEvent(_ event: SharedMeetingListener.Event) {
        switch event {
        case .ready(let port):
            joinPort = port
            #if DEBUG
            // Simulators share the Mac's network; a VPN or socket filter on
            // the Mac can swallow traffic to its LAN address, so the
            // multi-simulator UI test hands guests the port to dial on
            // loopback instead of the Bonjour service.
            if let file = UserDefaults.standard.string(forKey: "AgendaSharedPortFile") {
                try? String(describing: port).write(toFile: file, atomically: true, encoding: .utf8)
            }
            #endif
        case .failed(let reason): notice = "The join code stopped working (\(reason)). Show a new one."
            closeCode()
        case .connection(let incoming): adopt(incoming)
        }
    }

    /// Host: listens on a reconnect service for each key a guest may still
    /// hold (a guest away during a change of key dials the one it knows).
    private func refreshResumeListeners() {
        guard let hub, !hub.finished else { return }
        let wanted = Set(hub.pairing.listeningEpochs)
        for (epoch, listener) in resumeListeners where !wanted.contains(epoch) {
            listener.cancel()
            resumeListeners[epoch] = nil
            resumePorts[epoch] = nil
        }
        for epoch in wanted.sorted() where resumeListeners[epoch] == nil {
            do {
                let listener = try SharedMeetingListener(pairing: hub.pairing, epoch: epoch, advertise: advertise,
                                                         queue: .main)
                listener.start { [weak self] event in
                    MainActor.assumeIsolated { self?.resumeEvent(event, epoch: epoch) }
                }
                resumeListeners[epoch] = listener
            } catch {
                retryLater()
            }
        }
    }

    private func resumeEvent(_ event: SharedMeetingListener.Event, epoch: UInt32) {
        switch event {
        case .ready(let port): resumePorts[epoch] = port
        case .failed:
            resumeListeners[epoch]?.cancel()
            resumeListeners[epoch] = nil
            retryLater()
        case .connection(let incoming): adopt(incoming)
        }
    }

    private func adopt(_ incoming: SharedMeetingConnection) {
        let key = ObjectIdentifier(incoming)
        unbound[key] = incoming
        incoming.start { [weak self] event in
            MainActor.assumeIsolated { self?.hostLinkEvent(event, from: incoming) }
        }
    }

    private func hostLinkEvent(_ event: SharedMeetingConnection.Event, from link: SharedMeetingConnection) {
        let key = ObjectIdentifier(link)
        switch event {
        case .ready:
            break
        case .closed:
            unbound[key] = nil
            if let id = memberOf.removeValue(forKey: key), links[id] === link {
                links[id] = nil
                hub?.linkClosed(id)
            }
            if let id = pendings.first(where: { $0.value.link === link })?.key {
                pendings[id] = nil
                approvals.removeAll { $0.id == id }
            }
            refresh()
        case .message(let message):
            guard let hub else { return link.cancel() }
            do {
                if case .hello(let hello) = message {
                    let pending = try hub.review(hello)
                    pendings[pending.id] = (pending, link)
                    approvals.removeAll { $0.id == pending.id }
                    approvals.append(Approval(id: pending.id, name: pending.name, fingerprint: pending.fingerprint,
                                              arrival: pending.arrival, raisesSensitivity: pending.raisesSensitivity))
                    return
                }
                let result = try hub.receive(message, from: memberOf[key])
                if let id = result.linkMember { bind(link, to: id) }
                deliver(result)
            } catch {
                // Refused: this link goes; the next one starts afresh.
                #if DEBUG
                NSLog("shared meetings: refused a message (\(error))")
                #endif
                link.cancel()
            }
        }
    }

    private func bind(_ link: SharedMeetingConnection, to id: String) {
        let key = ObjectIdentifier(link)
        unbound[key] = nil
        if let old = links[id], old !== link {
            memberOf[ObjectIdentifier(old)] = nil
            old.cancel()
        }
        links[id] = link
        memberOf[key] = id
        attempt = 0
    }

    /// Host: lets someone in. By default they get the whole meeting
    /// (catching up on what was said before they arrived); with
    /// `onlyFromNow`, only what's said from now on.
    func approve(_ id: String, onlyFromNow: Bool = false) {
        guard let hub, let entry = pendings.removeValue(forKey: id) else { return }
        approvals.removeAll { $0.id == id }
        do {
            let (welcome, result) = try hub.admit(entry.pending, onlyFromNow: onlyFromNow)
            entry.link.send(welcome)
            bind(entry.link, to: id)
            deliver(result)
            if hub.isFull { closeCode() }
        } catch {
            entry.link.sendThenClose(.declined)
            notice = "Couldn't let \(entry.pending.name) join: \(error)"
        }
    }

    func decline(_ id: String) {
        guard let entry = pendings.removeValue(forKey: id) else { return }
        approvals.removeAll { $0.id == id }
        unbound[ObjectIdentifier(entry.link)] = nil
        entry.link.sendThenClose(.declined)
    }

    /// Host: removes someone at any time. They get nothing further; what
    /// already reached them can't be recalled.
    func remove(_ id: String) {
        guard let hub else { return }
        do {
            let result = try hub.remove(id)
            if let link = links.removeValue(forKey: id) {
                memberOf[ObjectIdentifier(link)] = nil
                if let last = result.outgoing.last(where: { $0.to == id }) {
                    link.sendThenClose(last.message)
                } else {
                    link.cancel()
                }
            }
            var rest = result
            rest.outgoing.removeAll { $0.to == id }
            deliver(rest)
        } catch {
            notice = "Couldn't remove them: \(error)"
        }
    }

    /// Host: ends the meeting for everyone. Linked guests are told now;
    /// the others when their wait runs out. What was exchanged stays.
    func endForEveryone() {
        guard let hub else { return reset() }
        let outgoing = (try? hub.endForEveryone())?.outgoing ?? []
        for out in outgoing {
            if let link = links.removeValue(forKey: out.to) {
                memberOf[ObjectIdentifier(link)] = nil
                link.sendThenClose(out.message)
            }
        }
        stopNetwork()
        self.hub = nil
        phase = .over("You ended the meeting for everyone. Transcripts already shared stay with the people who got them.")
    }

    private func deliver(_ result: SharedMeetingHubResult) {
        for out in result.outgoing { links[out.to]?.send(out.message) }
        result.transcripts.forEach(received)
        result.notices.forEach(tell)
        refreshResumeListeners()
        refresh()
        if result.finished { finish() }
    }

    // MARK: Guest

    /// Reads a scanned or pasted code.
    static func read(code: String) throws -> SharedMeetingInvite {
        let invite = try SharedMeetingInvite(encoded: code)
        guard !invite.isExpired() else { throw MeetingTrustError.expired }
        return invite
    }

    /// The guest agreed on the consent screen and started recording.
    /// `sensitivity` may be stricter than the invite's.
    func join(_ invite: SharedMeetingInvite, localMeetingID: String, name: String,
              sensitivity: SharedMeetingSensitivity? = nil) {
        reset()
        do {
            let member = SharedMeetingMember(identity: try myIdentity(), name: name, invite: invite,
                                             localRef: localMeetingID, sensitivity: sensitivity, store: pairingStore)
            let hello = try member.consent()
            self.member = member
            self.localMeetingID = localMeetingID
            hostName = invite.hostName
            self.sensitivity = member.sensitivity
            phase = .waitingForHost
            #if DEBUG
            if endpointOverride == nil, let file = UserDefaults.standard.string(forKey: "AgendaSharedPortFile"),
               let port = (try? String(contentsOfFile: file, encoding: .utf8)).flatMap(UInt16.init),
               let nwPort = NWEndpoint.Port(rawValue: port) {
                endpointOverride = .hostPort(host: "127.0.0.1", port: nwPort)
            }
            #endif
            let link = SharedMeetingConnection(invite: invite, endpoint: endpointOverride, queue: .main)
            self.link = link
            link.start { [weak self] event in
                MainActor.assumeIsolated {
                    if case .ready = event { link.send(hello) }
                    self?.guestLinkEvent(event, from: link)
                }
            }
        } catch {
            fail("Couldn't join: \(error)")
        }
    }

    /// Guest: dials the host's reconnect service.
    private func dial() {
        guard let member, member.state == .joined, let pairing = member.pairing, link == nil else { return }
        guard !pairing.isExpired() else { return expire() }
        do {
            let link = try SharedMeetingConnection(pairing: pairing, endpoint: endpointOverride, queue: .main)
            self.link = link
            link.start { [weak self] event in
                MainActor.assumeIsolated { self?.guestLinkEvent(event, from: link) }
            }
        } catch {
            retryLater()
        }
    }

    private func guestLinkEvent(_ event: SharedMeetingConnection.Event, from link: SharedMeetingConnection) {
        guard link === self.link, let member else { return }
        switch event {
        case .ready:
            guard member.state == .joined else { break }
            attempt = 0
            #if DEBUG
            NSLog("shared meetings: linked to the host again")
            #endif
            if let status = try? member.status() { link.send(status) }
            phase = .joined
        case .closed:
            self.link = nil
            member.linkClosed()
            switch member.state {
            case .scanned, .waiting:
                fail("Couldn't reach \(hostName ?? "the host"). Both phones need to be on the same Wi-Fi or near each other.")
            case .joined:
                #if DEBUG
                NSLog("shared meetings: link closed, waiting to finish")
                #endif
                phase = .waitingToSwap
                retryLater()
            default:
                break
            }
        case .message(let message):
            do {
                apply(try member.receive(message))
            } catch {
                if member.state == .joined {
                    link.cancel()
                } else {
                    fail("Refused a message: \(error)")
                }
            }
        }
    }

    private func apply(_ result: SharedMeetingMemberResult) {
        guard let member else { return }
        let wasWaiting = phase == .waitingForHost
        if result.finished, let last = result.outgoing.last {
            result.outgoing.dropLast().forEach { link?.send($0) }
            link?.sendThenClose(last)
            link = nil
        } else {
            result.outgoing.forEach { link?.send($0) }
        }
        result.transcripts.forEach(received)
        result.notices.forEach(tell)
        switch member.state {
        case .joined where wasWaiting:
            phase = .joined
            watchExpiry(member.pairing?.expiresAt)
            #if DEBUG
            dropLinkOnceIfAsked()
            #endif
        case .declined:
            fail("\(hostName ?? "The host") didn't let this iPhone join.")
        case .removed:
            over("\(hostName ?? "The host") removed you from the meeting. Transcripts you already got stay on this iPhone.")
        case .ended:
            over("\(hostName ?? "The host") ended the meeting. Transcripts already shared stay.")
        default:
            break
        }
        refresh()
        if result.finished { finish() }
        if wasWaiting, member.state == .joined, let meeting = localMeeting { meetingSaved(meeting) }
    }

    /// Guest: stops sharing (or stops waiting to finish). The host and the
    /// others are told; nothing more goes either way. This iPhone's own
    /// recording, and anything already received, stay.
    func stopSharing() {
        if let member, let message = try? member.leave() {
            if let link {
                self.link = nil
                link.sendThenClose(message)
            }
        }
        stopNetwork()
        member = nil
        over("You stopped sharing. Your own recording, and transcripts you already got, stay on this iPhone.")
    }

    /// Whether "Stop waiting" applies: a guest whose meeting is stored and
    /// isn't linked right now.
    var canStopWaiting: Bool { SharedMeetingsLab.enabled && phase == .waitingToSwap && member != nil }

    func stopWaiting() { stopSharing() }

    // MARK: Reconnecting

    /// After a relaunch: picks up a meeting left unfinished (the oldest
    /// still within its 24 hours whose recording is still here). Off: does
    /// nothing.
    func resumePending(now: Date = Date()) {
        guard SharedMeetingsLab.enabled, phase == .idle, let library else { return }
        for record in pairingStore.purgeExpired(now: now) {
            guard let local = library.meeting(record.localRef), local.shreddedAt == nil,
                  let identity = try? identityStore.identity() else {
                try? pairingStore.delete(meetingID: record.meetingID)
                continue
            }
            do {
                if record.isHost {
                    hub = try SharedMeetingHub(restoring: record, identity: identity, store: pairingStore,
                                               spool: FileSharedMeetingSpool(folder: Self.spoolFolder(record.localRef)),
                                               now: now)
                    isHost = true
                    hostName = record.myName
                    phase = .hosting
                    refreshResumeListeners()
                } else {
                    member = try SharedMeetingMember(restoring: record, identity: identity, store: pairingStore, now: now)
                    hostName = record.roster.host.name
                    phase = .waitingToSwap
                    dial()
                }
            } catch {
                try? pairingStore.delete(meetingID: record.meetingID)
                hub = nil
                member = nil
                phase = .idle
                continue
            }
            localMeetingID = record.localRef
            watchExpiry(record.expiresAt)
            refresh()
            meetingSaved(local)
            return
        }
    }

    /// Tries again after a pause that grows to 30 seconds: a guest dials,
    /// the host restarts reconnect services that stopped.
    private func retryLater() {
        guard hub != nil || member != nil, retryTask == nil else { return }
        let delay = retryDelays[min(attempt, retryDelays.count - 1)]
        attempt += 1
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            if self.hub != nil { self.refreshResumeListeners() } else { self.dial() }
        }
    }

    private func watchExpiry(_ expiresAt: Date?) {
        guard expiryTask == nil, let expiresAt else { return }
        expiryTask = Task { [weak self] in
            let seconds = max(0, expiresAt.timeIntervalSinceNow)
            try? await Task.sleep(nanoseconds: UInt64(min(seconds, 48 * 3600) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.expire()
        }
    }

    /// The 24 hours ran out: the pairing goes; what was exchanged stays.
    private func expire() {
        hub?.forget()
        member?.forget()
        hub = nil
        member = nil
        stopNetwork()
        over("The time to finish sharing ran out. Your own recording, and transcripts you already got, stay.")
    }

    // MARK: This iPhone's transcript

    /// Called by the library whenever a meeting is saved: once this
    /// session's own recording is transcribed, seal it for everyone and
    /// send what can go now (the rest when the phones next meet). A
    /// recording that couldn't be transcribed tells the others not to wait.
    func meetingSaved(_ meeting: StoredMeeting) {
        guard meeting.id == localMeetingID else { return }
        markSensitive(meeting)
        let ready = hub?.hasTranscriptReady ?? member?.hasTranscriptReady ?? true
        guard !ready, !sharing, hub != nil || member?.state == .joined else { return }
        if meeting.phase == .failed {
            if let hub, let result = try? hub.markEmpty() { deliver(result) }
            if let member, let result = try? member.markEmpty() { apply(result) }
            return
        }
        guard meeting.phase == .ready, let transcript = meeting.transcript else { return }
        sharing = true
        let audio = MeetingFiles.url(meeting, file: meeting.workingAudioFile)
        Task {
            let identity = try? myIdentity()
            // Loudness only, from the recording; the audio stays here.
            let levels = await Task.detached { () -> [Float] in
                guard let audio, FileManager.default.fileExists(atPath: audio.path) else { return [] }
                return (try? MeetingAudioAligner.levels(fileURL: audio)) ?? []
            }.value
            sharing = false
            guard let identity else { return }
            let name = hub?.name ?? member?.name ?? ""
            guard let meetingID = hub?.meetingID ?? member?.meetingID else { return }
            let shared = SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: identity.id,
                                          senderName: name, levels: levels, levelRate: MeetingAudioAligner.frameRate,
                                          sensitivity: sensitivity)
            voiceUnmatched = !shared.namesSender
            do {
                if let hub { deliver(try hub.prepare(shared)) } else if let member { apply(try member.prepare(shared)) }
            } catch MeetingTrustError.expired {
                expire()
            } catch {
                notice = "Couldn't share your transcript: \(error)"
            }
        }
    }

    /// A Sensitive shared meeting: this iPhone's own recording carries the
    /// mark too, so its Mac marks the meeting when it's filed.
    private func markSensitive(_ meeting: StoredMeeting) {
        guard sensitivity == .sensitive, let transcript = meeting.transcript,
              transcript.sharedSensitivity != SharedMeetingSensitivity.sensitive.rawValue else { return }
        library?.editTranscript(meeting.id) { $0.sharedSensitivity = SharedMeetingSensitivity.sensitive.rawValue }
    }

    private func received(_ shared: SharedTranscript) {
        guard let localMeetingID, let library, let local = library.meeting(localMeetingID) else { return }
        let sessionID = shared.meetingID
        // Never filed twice (say, if the app stopped right after filing it).
        let filedID = "shared-\(sessionID)-\(shared.senderID)"
        guard !library.meetings.contains(where: { $0.transcript?.meetingID == filedID }) else { return }
        library.addSharedRecording(shared, alongside: local, sessionID: sessionID)
    }

    // MARK: State for the screens

    private func refresh() {
        if let hub {
            people = hub.people()
            sensitivity = hub.roster.sensitivity
            saveConsentLog(hub.roster)
        } else if let member {
            people = member.people()
            if let roster = member.roster {
                sensitivity = roster.sensitivity
                hostName = roster.host.name
                saveConsentLog(roster)
            }
        }
        if let meeting = localMeeting { markSensitive(meeting) }
    }

    /// Everyone's signed consent, kept with the meeting on this iPhone.
    private func saveConsentLog(_ roster: SharedMeetingRoster) {
        guard let localMeetingID, roster.version != savedRosterVersion else { return }
        savedRosterVersion = roster.version
        let url = MeetingFiles.folder(localMeetingID).appendingPathComponent("shared-consent.json")
        if let data = try? MeetingFiles.encoder().encode(roster.members.map(\.consent)) {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func tell(_ notice: SharedMeetingNotice) {
        let text: String
        switch notice {
        case .joined(let name): text = "\(name) joined"
        // Guests can't tell leaving from being removed: both read "left".
        case .stopped(let name): text = isHost ? "\(name) stopped sharing" : "\(name) left the meeting"
        case .removed(let name): text = isHost ? "You removed \(name)" : "\(name) left the meeting"
        case .raisedSensitivity: text = "This meeting is now Sensitive"
        case .youWereRemoved, .ended: return
        }
        self.notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: Ending

    private func finish() {
        phase = .finished
        hub = nil
        member = nil
        // Let last messages go out before the links close.
        let open = Array(links.values) + Array(unbound.values)
        links = [:]
        unbound = [:]
        memberOf = [:]
        joinListener?.cancel()
        joinListener = nil
        resumeListeners.values.forEach { $0.cancel() }
        resumeListeners = [:]
        invite = nil
        approvals = []
        retryTask?.cancel()
        retryTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            open.forEach { $0.cancel() }
        }
    }

    /// Stops sharing (the meeting was discarded, or the switch turned off):
    /// a host ends it for everyone, a guest leaves.
    func end() {
        if hub != nil {
            endForEveryone()
        } else if member?.state == .joined {
            stopSharing()
        } else if let member, member.state == .waiting, let link {
            self.link = nil
            if let message = try? member.leave() { link.sendThenClose(message) }
        }
        reset()
    }

    /// The Labs switch turned off: stop, and wipe every stored pairing.
    func turnedOff() {
        end()
        pairingStore.deleteAll()
    }

    /// The meeting `id` was deleted or shredded on this iPhone: stop
    /// sharing it and wipe its pairing.
    func forget(localMeetingID id: String) {
        guard SharedMeetingsLab.enabled || isActive else { return }
        if localMeetingID == id { end() }
        for record in (try? pairingStore.all()) ?? [] where record.localRef == id {
            try? pairingStore.delete(meetingID: record.meetingID)
        }
        try? FileManager.default.removeItem(at: Self.spoolFolder(id))
    }

    private func over(_ message: String) {
        stopNetwork()
        hub = nil
        member = nil
        phase = .over(message)
    }

    private func fail(_ message: String) {
        stopNetwork()
        phase = .failed(message)
    }

    private func stopNetwork() {
        joinListener?.cancel()
        joinListener = nil
        resumeListeners.values.forEach { $0.cancel() }
        resumeListeners = [:]
        (Array(links.values) + Array(unbound.values)).forEach { $0.cancel() }
        links = [:]
        unbound = [:]
        memberOf = [:]
        pendings.values.forEach { $0.link.cancel() }
        pendings = [:]
        approvals = []
        invite = nil
        link?.cancel()
        link = nil
        retryTask?.cancel()
        retryTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        attempt = 0
        joinPort = nil
        resumePorts = [:]
    }

    /// Where the host keeps relayed copies until they're delivered.
    static func spoolFolder(_ localMeetingID: String) -> URL {
        MeetingFiles.folder(localMeetingID).appendingPathComponent("shared-relay", isDirectory: true)
    }

    #if DEBUG
    /// `-AgendaSharedDropLinkAfter <seconds>`: simulator self-tests drop a
    /// guest's link once, to check it finds the host again.
    private func dropLinkOnceIfAsked() {
        let drop = UserDefaults.standard.double(forKey: "AgendaSharedDropLinkAfter")
        guard drop > 0 else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(drop * 1_000_000_000))
            NSLog("shared meetings: dropping the link (self-test)")
            self?.dropLinkForTesting()
        }
    }
    #endif

    /// Tests: the link drops (as when the phones move apart).
    func dropLinkForTesting() {
        link?.cancel()
        links.values.forEach { $0.cancel() }
    }

    /// Stops everything in memory, as quitting the app does. A stored
    /// pairing stays (tests use this to stand in for a relaunch).
    func reset() {
        stopNetwork()
        hub = nil
        member = nil
        people = []
        hostName = nil
        notice = nil
        noticeTask?.cancel()
        noticeTask = nil
        localMeetingID = nil
        isHost = false
        sensitivity = .normal
        voiceUnmatched = false
        sharing = false
        savedRosterVersion = 0
        phase = .idle
    }
}

extension MeetingLibrary {
    /// Files a transcript another person's phone shared as another
    /// recording of `local`'s meeting: same session, title and projects, so
    /// it goes to the Mac with it and the Mac combines the two.
    @discardableResult
    func addSharedRecording(_ shared: SharedTranscript, alongside local: StoredMeeting, sessionID: String) -> String {
        let id = UUID().uuidString
        let title = Self.sharedTitle(local.displayTitle, sender: shared.senderName)
        var transcript = shared.meetingTranscript(sessionID: sessionID, title: title,
                                                  locale: settings.localeIdentifier)
        transcript.projectStableID = local.projectStableID
        transcript.moreProjectStableIDs = local.moreProjectStableIDs
        transcript.projectName = local.projectName
        var meeting = StoredMeeting(
            id: id, title: title, startedAt: shared.startedAt, durationSeconds: shared.durationSeconds,
            projectStableID: local.projectStableID, projectName: local.projectName, attendees: [],
            expectedSpeakers: nil, bookmarks: [], notes: "", phase: .ready, transcript: transcript,
            revision: 1, upload: .init())
        meeting.moreProjectStableIDs = local.moreProjectStableIDs
        meeting.sessionID = sessionID
        if let sensitive = local.sensitive {
            meeting.sensitive = sensitive
            meeting.transcript?.sensitive = sensitive
        }
        storeShared(meeting)
        if settings.sendAutomatically, meeting.projectStableID != nil {
            Task { await send(id) }
        }
        return id
    }

    static func sharedTitle(_ title: String, sender: String) -> String {
        "\(title) (\(sender)’s recording)"
    }

    /// D2: recordings others shared into `local`'s meeting stay part of it,
    /// so a later change to its title or projects applies to them too (and
    /// reaches the Mac with their next send). Only title, projects and the
    /// Sensitive mark: a shared recording has no notes, attendees or
    /// bookmarks of its own.
    func followSharedRecordings(of local: StoredMeeting) {
        guard let session = local.sessionID, local.transcript?.recordedOn != "shared" else { return }
        for other in meetings where other.id != local.id && other.sessionID == session
            && other.transcript?.recordedOn == "shared" {
            let sender = other.transcript?.sharedBy ?? "Shared"
            let title = Self.sharedTitle(local.displayTitle, sender: sender)
            guard other.title != title || other.projectStableID != local.projectStableID
                || other.moreProjectStableIDs != local.moreProjectStableIDs || other.projectName != local.projectName
                || other.sensitive != local.sensitive
            else { continue }
            edit(other.id) { meeting in
                meeting.sensitive = local.sensitive
                meeting.title = title
                meeting.projectStableID = local.projectStableID
                meeting.moreProjectStableIDs = local.moreProjectStableIDs
                meeting.projectName = local.projectName
            }
        }
    }
}
