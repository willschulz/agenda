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

/// Runs one shared meeting on this iPhone, as host (showing the code) or
/// guest (after scanning it): the local link, consent, and swapping sealed
/// transcripts once each phone has transcribed its own recording. The
/// transcript received is filed as another recording of the same meeting,
/// so the Mac combines it like any other device's. Lives on the
/// `MeetingLibrary`, so it outlasts the screens that start it.
///
/// Swapping later (stage 2): once both have joined, each phone keeps a
/// pairing record (`SharedMeetingPairing`, in the keychain, 24 hours). If
/// the link drops, the app is relaunched, or one phone transcribes long
/// after the other, the host listens on its reconnect service and the
/// guest keeps dialing it while Agenda is open, and they finish the swap
/// where it stopped. The record is wiped once the swap is done, when either
/// person stops sharing, or when the meeting is deleted or shredded.
@MainActor
final class SharedMeetingController: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// Host: showing the code, nobody has scanned it yet.
        case inviting
        /// Host: someone scanned it and agreed; the host decides.
        case approving(name: String, fingerprint: String)
        /// Guest: agreed, waiting for the host to approve.
        case waitingForHost
        /// Both agreed and linked; recording, then transcribing.
        case connected
        /// Both agreed, but the phones aren't linked right now: the swap
        /// finishes when they're near each other with Agenda open.
        case waitingToSwap
        /// Both transcripts exchanged.
        case finished
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var invite: SharedMeetingInvite?
    @Published private(set) var peerName: String?
    /// The stored meeting this session belongs to.
    @Published private(set) var localMeetingID: String?
    @Published private(set) var sentTranscript = false
    @Published private(set) var receivedTranscript = false

    weak var library: MeetingLibrary?
    /// Tests: where the guest connects instead of the Bonjour service (the
    /// join and the reconnect), and whether the host advertises one.
    var endpointOverride: NWEndpoint?
    var advertise = true
    var identityStore: ParticipantIdentityStore
    var pairingStore: SharedMeetingPairingStore
    /// Seconds between the guest's reconnect attempts (tests shorten them).
    var retryDelays: [Double] = [2, 5, 10, 20, 30]

    private var host: SharedMeetingHost?
    private var guest: SharedMeetingGuest?
    private var pending: SharedMeetingHost.PendingGuest?
    private var listener: SharedMeetingListener?
    private var connection: SharedMeetingConnection?
    private var swap: SharedMeetingSwap?
    private var retryTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var attempt = 0
    private var sharing = false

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
    var isShared: Bool { [.connected, .waitingToSwap, .finished].contains(phase) }

    /// Whether a new share can start (none is being set up or linked now;
    /// a swap still waiting stays stored and resumes on the next launch).
    var canStartNew: Bool {
        switch phase {
        case .idle, .waitingToSwap, .finished, .failed: return true
        default: return false
        }
    }

    func myIdentity() throws -> MeetingIdentity {
        try identityStore.identity() ?? identityStore.createIdentity()
    }

    /// This iPhone's fingerprint, which the host compares on their screen.
    var myFingerprint: String { (try? myIdentity().fingerprint) ?? "" }

    // MARK: Host

    /// Starts listening for one guest to join the meeting being recorded.
    func startHosting(localMeetingID: String, sessionID: String, name: String) {
        reset()
        do {
            let identity = try myIdentity()
            let invite = try SharedMeetingInvite.make(meetingID: sessionID, host: identity, hostName: name)
            host = try SharedMeetingHost(identity: identity, name: name, invite: invite)
            let listener = try SharedMeetingListener(invite: invite, advertise: advertise, queue: .main)
            listener.start { [weak self] event in
                MainActor.assumeIsolated { self?.listenerEvent(event) }
            }
            self.listener = listener
            self.invite = invite
            self.localMeetingID = localMeetingID
            phase = .inviting
        } catch {
            phase = .failed("Couldn't start sharing: \(error)")
        }
    }

    /// The port the host listens on, for the join and then the reconnect
    /// (tests).
    private(set) var listeningPort: UInt16?

    private func listenerEvent(_ event: SharedMeetingListener.Event) {
        switch event {
        case .ready(let port):
            listeningPort = port
        case .failed(let reason):
            fail("The local network link stopped (\(reason)).")
        case .connection(let incoming):
            // One guest per code: later connections are turned away.
            guard connection == nil else { return incoming.cancel() }
            adopt(incoming)
        }
    }

    func approve() {
        guard let host, let pending, let connection, let localMeetingID else { return }
        do {
            connection.send(try host.admit(pending))
            peerName = pending.name
            self.pending = nil
            listener?.cancel()
            listener = nil
            let swap = try SharedMeetingSwap(pairing: try host.pairing(with: pending.card.id, localRef: localMeetingID),
                                             identity: try myIdentity(), store: pairingStore)
            self.swap = swap
            connection.send(try swap.status())
            connected(consents: host.consentLog)
            listenForReconnect()
        } catch {
            fail("Couldn't let them join: \(error)")
        }
    }

    func decline() {
        connection?.send(.declined)
        connection?.cancel()
        connection = nil
        pending = nil
        phase = .inviting
    }

    // MARK: Guest

    /// Reads a scanned or pasted code.
    static func read(code: String) throws -> SharedMeetingInvite {
        let invite = try SharedMeetingInvite(encoded: code)
        guard !invite.isExpired() else { throw MeetingTrustError.expired }
        return invite
    }

    /// The guest agreed on the consent screen and started recording.
    func join(_ invite: SharedMeetingInvite, localMeetingID: String, name: String) {
        reset()
        do {
            let guest = SharedMeetingGuest(identity: try myIdentity(), name: name, invite: invite)
            let hello = try guest.consent()
            self.guest = guest
            self.invite = invite
            self.localMeetingID = localMeetingID
            peerName = invite.hostName
            phase = .waitingForHost
            let link = SharedMeetingConnection(invite: invite, endpoint: endpointOverride, queue: .main)
            connection = link
            link.start { [weak self] event in
                MainActor.assumeIsolated {
                    if case .ready = event { link.send(hello) }
                    self?.linkEvent(event, from: link)
                }
            }
        } catch {
            fail("Couldn't join: \(error)")
        }
    }

    // MARK: Reconnecting

    /// After a relaunch: picks up a swap left unfinished (the oldest still
    /// within its 24 hours whose meeting is still here). Off: does nothing.
    func resumePending(now: Date = Date()) {
        guard SharedMeetingsLab.enabled, phase == .idle, let library else { return }
        for record in pairingStore.purgeExpired(now: now) {
            guard let local = library.meeting(record.localRef), local.shreddedAt == nil else {
                try? pairingStore.delete(meetingID: record.meetingID)
                continue
            }
            guard let identity = try? identityStore.identity(),
                  let swap = try? SharedMeetingSwap(pairing: record, identity: identity, store: pairingStore, now: now)
            else {
                try? pairingStore.delete(meetingID: record.meetingID)
                continue
            }
            self.swap = swap
            localMeetingID = record.localRef
            peerName = record.peerName
            receivedTranscript = record.received
            sentTranscript = record.delivered
            phase = record.isDone ? .finished : .waitingToSwap
            watchExpiry()
            if record.isHost { listenForReconnect() } else { dial() }
            meetingSaved(local)
            return
        }
    }

    /// Host: listens on the reconnect service until the guest leaves or
    /// the pairing expires. A new link replaces a stale one.
    private func listenForReconnect() {
        guard let swap, swap.pairing.isHost, listener == nil else { return }
        watchExpiry()
        do {
            let listener = try SharedMeetingListener(pairing: swap.pairing, advertise: advertise, queue: .main)
            listener.start { [weak self] event in
                MainActor.assumeIsolated { self?.reconnectEvent(event) }
            }
            self.listener = listener
        } catch {
            retryLater()
        }
    }

    private func reconnectEvent(_ event: SharedMeetingListener.Event) {
        switch event {
        case .ready(let port):
            listeningPort = port
        case .failed:
            listener?.cancel()
            listener = nil
            retryLater()
        case .connection(let incoming):
            guard swap != nil else { return incoming.cancel() }
            connection?.cancel()
            swap?.linkClosed()
            adopt(incoming)
        }
    }

    /// Guest: dials the host's reconnect service.
    private func dial() {
        guard let swap, !swap.pairing.isHost, connection == nil else { return }
        guard !swap.pairing.isExpired() else { return expire() }
        watchExpiry()
        let link = SharedMeetingConnection(pairing: swap.pairing, endpoint: endpointOverride, queue: .main)
        connection = link
        link.start { [weak self] event in
            MainActor.assumeIsolated { self?.linkEvent(event, from: link) }
        }
    }

    /// Tries again after a pause that grows to 30 seconds: the guest dials,
    /// the host restarts its listener if it stopped.
    private func retryLater() {
        guard swap != nil, retryTask == nil else { return }
        let delay = retryDelays[min(attempt, retryDelays.count - 1)]
        attempt += 1
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            if self.swap?.pairing.isHost == true { self.listenForReconnect() } else { self.dial() }
        }
    }

    private func watchExpiry() {
        guard expiryTask == nil, let expiresAt = swap?.pairing.expiresAt else { return }
        expiryTask = Task { [weak self] in
            let seconds = max(0, expiresAt.timeIntervalSinceNow)
            try? await Task.sleep(nanoseconds: UInt64(min(seconds, 48 * 3600) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.expire()
        }
    }

    /// The 24 hours ran out: the pairing goes; what was swapped stays.
    private func expire() {
        guard let swap else { return }
        let done = swap.pairing.isDone
        swap.forget()
        self.swap = nil
        stopNetwork()
        phase = done ? .finished
            : .failed("The time to swap with \(peerName ?? "the other phone") ran out. Your own recording is kept as usual.")
    }

    // MARK: Messages

    private func adopt(_ incoming: SharedMeetingConnection) {
        connection = incoming
        incoming.start { [weak self] event in
            MainActor.assumeIsolated { self?.linkEvent(event, from: incoming) }
        }
    }

    private func linkEvent(_ event: SharedMeetingConnection.Event, from link: SharedMeetingConnection) {
        // Only the current link counts (the host may have replaced it).
        guard link === connection else { return }
        switch event {
        case .ready:
            guard let swap else { break }
            attempt = 0
            #if DEBUG
            NSLog("shared meetings: linked (\(swap.pairing.role))")
            #endif
            if let status = try? swap.status() { link.send(status) }
            if phase == .waitingToSwap { phase = .connected }
        case .closed:
            connection = nil
            swap?.linkClosed()
            switch phase {
            case .approving:
                pending = nil
                phase = .inviting
            case .waitingForHost:
                fail("Couldn't reach \(peerName ?? "the host"). Both phones need to be on the same Wi-Fi or near each other.")
            case .connected, .waitingToSwap:
                if swap != nil {
                    #if DEBUG
                    NSLog("shared meetings: link closed, waiting to swap")
                    #endif
                    phase = .waitingToSwap
                    retryLater()
                } else {
                    fail("The link to \(peerName ?? "the other phone") closed before the transcripts were shared. Your own recording is kept as usual.")
                }
            default:
                break
            }
        case .message(let message):
            do {
                try handle(message)
            } catch {
                if swap != nil {
                    // Refused: drop this link; the next one starts afresh.
                    link.cancel()
                } else {
                    fail("Refused a message: \(error)")
                }
            }
        }
    }

    private func handle(_ message: SharedMeetingMessage) throws {
        switch message {
        case .hello(let hello):
            guard let host, phase == .inviting else { throw MeetingTrustError.expired }
            let pending = try host.review(hello)
            self.pending = pending
            phase = .approving(name: pending.name, fingerprint: pending.fingerprint)
        case .welcome(let welcome):
            guard let guest, let localMeetingID else { throw MeetingTrustError.notAdmitted }
            try guest.receive(welcome)
            let swap = try SharedMeetingSwap(pairing: try guest.pairing(localRef: localMeetingID),
                                             identity: try myIdentity(), store: pairingStore)
            self.swap = swap
            connection?.send(try swap.status())
            connected(consents: guest.consentLog)
            watchExpiry()
        case .declined:
            guest?.declined()
            fail("\(peerName ?? "The host") didn't let this iPhone join.")
        case .rekey(let envelope):
            try guest?.receive(rekey: envelope)
        case .resume(let status):
            guard let swap else { throw MeetingTrustError.notAdmitted }
            send(try swap.receive(status))
            settle()
        case .chunk(let chunk):
            guard let swap else { throw MeetingTrustError.notAdmitted }
            if let shared = try swap.receive(chunk) {
                received(shared)
                connection?.send(try swap.status())
                settle()
            }
        case .leave(let leave):
            guard let swap else { return }
            try swap.receive(leave)
            let done = swap.pairing.isDone
            self.swap = nil
            stopNetwork()
            phase = done ? .finished
                : .failed("\(peerName ?? "The other person") stopped sharing. Your own recording is kept as usual.")
        }
    }

    private func send(_ messages: [SharedMeetingMessage]) {
        guard let connection, !messages.isEmpty else { return }
        messages.forEach(connection.send)
        sentTranscript = true
    }

    /// Mirrors the swap's state; once both transcripts have crossed, the
    /// guest leaves (which wipes both pairings) and the host waits for it.
    private func settle() {
        guard let swap else { return }
        receivedTranscript = swap.pairing.received
        if swap.pairing.delivered { sentTranscript = true }
        guard swap.pairing.isDone else { return }
        phase = .finished
        if !swap.pairing.isHost {
            if let leave = try? swap.leave() { connection?.send(leave) }
            self.swap = nil
            retryTask?.cancel()
            retryTask = nil
            expiryTask?.cancel()
            expiryTask = nil
        }
    }

    private func connected(consents: [SharedMeetingConsent]) {
        phase = .connected
        #if DEBUG
        // `-AgendaSharedDropLinkAfter <seconds>`: two-simulator self-tests
        // drop the link once, to check the phones find each other again.
        let drop = UserDefaults.standard.double(forKey: "AgendaSharedDropLinkAfter")
        if drop > 0 {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(drop * 1_000_000_000))
                NSLog("shared meetings: dropping the link (self-test)")
                self?.dropLinkForTesting()
            }
        }
        #endif
        if let localMeetingID {
            // The consent log, kept with the meeting on this iPhone.
            let url = MeetingFiles.folder(localMeetingID).appendingPathComponent("shared-consent.json")
            if let data = try? MeetingFiles.encoder().encode(consents) {
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            if let meeting = library?.meeting(localMeetingID) { meetingSaved(meeting) }
        }
    }

    /// Called by the library whenever a meeting is saved: once this
    /// session's own recording is transcribed, seal it and send what the
    /// other phone lacks (now, or when the phones next meet).
    func meetingSaved(_ meeting: StoredMeeting) {
        guard meeting.id == localMeetingID, let swap, !swap.hasTranscriptReady, !swap.pairing.delivered, !sharing,
              meeting.phase == .ready, let transcript = meeting.transcript else { return }
        sharing = true
        let audio = MeetingFiles.url(meeting, file: meeting.workingAudioFile)
        let name = swap.pairing.myName
        Task {
            let identity = try? myIdentity()
            // Loudness only, from the recording; the audio stays here.
            let levels = await Task.detached { () -> [Float] in
                guard let audio, FileManager.default.fileExists(atPath: audio.path) else { return [] }
                return (try? MeetingAudioAligner.levels(fileURL: audio)) ?? []
            }.value
            sharing = false
            guard let identity, let swap = self.swap, !swap.hasTranscriptReady else { return }
            let shared = SharedTranscript(transcript: transcript, meetingID: swap.meetingID, senderID: identity.id,
                                          senderName: name, levels: levels, levelRate: MeetingAudioAligner.frameRate)
            do {
                send(try swap.prepare(shared))
                settle()
            } catch MeetingTrustError.expired {
                expire()
            } catch {
                fail("Couldn't share the transcript: \(error)")
            }
        }
    }

    private func received(_ shared: SharedTranscript) {
        guard let localMeetingID, let library, let local = library.meeting(localMeetingID),
              let sessionID = swap?.meetingID else { return }
        receivedTranscript = true
        // Never filed twice (say, if the app stopped right after filing it).
        let filedID = "shared-\(sessionID)-\(shared.senderID)"
        guard !library.meetings.contains(where: { $0.transcript?.meetingID == filedID }) else { return }
        library.addSharedRecording(shared, alongside: local, sessionID: sessionID)
    }

    /// Stops sharing (the person ended it, or the meeting was discarded):
    /// tells the other phone if linked, and wipes the pairing.
    func end() {
        if let swap {
            if let leave = try? swap.leave() { sendLastAndLetGo(leave) }
        } else if let guest, guest.state == .joined, let leave = try? guest.leave() {
            sendLastAndLetGo(leave)
        }
        reset()
    }

    /// Hands the current link a last message to deliver before it closes,
    /// and lets go of it (so `reset` doesn't cut it off first).
    private func sendLastAndLetGo(_ message: SharedMeetingMessage) {
        guard let link = connection else { return }
        connection = nil
        link.sendThenClose(message)
    }

    /// Whether "Stop waiting" applies: a swap is stored for this meeting
    /// and the phones aren't linked right now.
    var canStopWaiting: Bool { SharedMeetingsLab.enabled && phase == .waitingToSwap && swap != nil }

    /// "Stop waiting": gives up on the swap. Sends the signed leave if the
    /// phones happen to be linked, and wipes this meeting's pairing record
    /// from the keychain (even if signing the leave failed). This iPhone's
    /// own recording and transcript, and anything already received, stay.
    func stopWaiting() {
        guard let swap else { return }
        let meetingID = swap.pairing.meetingID
        if let leave = try? swap.leave() { sendLastAndLetGo(leave) }
        swap.forget()
        try? pairingStore.delete(meetingID: meetingID)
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
    }

    private func fail(_ message: String) {
        stopNetwork()
        phase = .failed(message)
    }

    private func stopNetwork() {
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
        retryTask?.cancel()
        retryTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        attempt = 0
    }

    /// Tests: the link drops (as when the phones move apart).
    func dropLinkForTesting() {
        connection?.cancel()
    }

    /// Stops everything in memory, as quitting the app does. A stored
    /// pairing stays (tests use this to stand in for a relaunch).
    func reset() {
        stopNetwork()
        host = nil
        guest = nil
        pending = nil
        swap = nil
        invite = nil
        peerName = nil
        localMeetingID = nil
        sentTranscript = false
        receivedTranscript = false
        sharing = false
        listeningPort = nil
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
        let title = "\(local.displayTitle) (\(shared.senderName)’s recording)"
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
        storeShared(meeting)
        if settings.sendAutomatically, meeting.projectStableID != nil {
            Task { await send(id) }
        }
        return id
    }
}
