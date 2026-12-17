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
        /// Both agreed; recording, then transcribing.
        case connected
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
    /// Tests: where the guest connects instead of the Bonjour service, and
    /// whether the host advertises one.
    var endpointOverride: NWEndpoint?
    var advertise = true
    var identityStore: ParticipantIdentityStore

    private var host: SharedMeetingHost?
    private var guest: SharedMeetingGuest?
    private var pending: SharedMeetingHost.PendingGuest?
    private var listener: SharedMeetingListener?
    private var connection: SharedMeetingConnection?
    private var sharing = false

    init(identityStore: ParticipantIdentityStore = SharedMeetingController.defaultIdentityStore()) {
        self.identityStore = identityStore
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

    var isActive: Bool { phase != .idle }
    var localMeeting: StoredMeeting? { localMeetingID.flatMap { library?.meeting($0) } }
    var isShared: Bool { [.connected, .finished].contains(phase) }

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

    /// The port the host listens on (tests).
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
            connection = incoming
            incoming.start { [weak self] event in
                MainActor.assumeIsolated { self?.linkEvent(event) }
            }
        }
    }

    func approve() {
        guard let host, let pending, let connection else { return }
        do {
            connection.send(try host.admit(pending))
            peerName = pending.name
            self.pending = nil
            listener?.cancel()
            listener = nil
            connected(consents: host.consentLog)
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
                    self?.linkEvent(event)
                }
            }
        } catch {
            fail("Couldn't join: \(error)")
        }
    }

    // MARK: Messages

    private func linkEvent(_ event: SharedMeetingConnection.Event) {
        switch event {
        case .ready:
            break
        case .closed:
            connection = nil
            switch phase {
            case .approving:
                pending = nil
                phase = .inviting
            case .waitingForHost:
                fail("Couldn't reach \(peerName ?? "the host"). Both phones need to be on the same Wi-Fi or near each other.")
            case .connected where !(sentTranscript && receivedTranscript):
                fail("The link to \(peerName ?? "the other phone") closed before the transcripts were shared. Your own recording is kept as usual.")
            default:
                break
            }
        case .message(let message):
            do { try handle(message) } catch { fail("Refused a message: \(error)") }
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
            guard let guest else { throw MeetingTrustError.notAdmitted }
            try guest.receive(welcome)
            connected(consents: guest.consentLog)
        case .declined:
            guest?.declined()
            fail("\(peerName ?? "The host") didn't let this iPhone join.")
        case .rekey(let envelope):
            try guest?.receive(rekey: envelope)
        case .chunk(let chunk):
            let shared: SharedTranscript?
            if let host { shared = try host.receive(chunk) } else { shared = try guest?.receive(chunk) }
            if let shared { received(shared) }
        case .leave(let leave):
            _ = try host?.receive(leave)
            connection?.cancel()
            connection = nil
            if sentTranscript && receivedTranscript { phase = .finished }
        }
    }

    private func connected(consents: [SharedMeetingConsent]) {
        phase = .connected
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
    /// session's own recording is transcribed, share it.
    func meetingSaved(_ meeting: StoredMeeting) {
        guard meeting.id == localMeetingID, phase == .connected, !sentTranscript, !sharing,
              meeting.phase == .ready, let transcript = meeting.transcript, let invite else { return }
        sharing = true
        let audio = MeetingFiles.url(meeting, file: meeting.workingAudioFile)
        let name = host?.name ?? guest?.name ?? ""
        Task {
            let identity = try? myIdentity()
            // Loudness only, from the recording; the audio stays here.
            let levels = await Task.detached { () -> [Float] in
                guard let audio, FileManager.default.fileExists(atPath: audio.path) else { return [] }
                return (try? MeetingAudioAligner.levels(fileURL: audio)) ?? []
            }.value
            sharing = false
            guard let identity, phase == .connected, let connection else { return }
            let shared = SharedTranscript(transcript: transcript, meetingID: invite.meetingID, senderID: identity.id,
                                          senderName: name, levels: levels, levelRate: MeetingAudioAligner.frameRate)
            do {
                let messages = try host?.seal(shared) ?? guest?.seal(shared) ?? []
                messages.forEach(connection.send)
                sentTranscript = true
                finishIfDone()
            } catch {
                fail("Couldn't share the transcript: \(error)")
            }
        }
    }

    private func received(_ shared: SharedTranscript) {
        guard !receivedTranscript, let localMeetingID, let library, let local = library.meeting(localMeetingID),
              let sessionID = invite?.meetingID else { return }
        receivedTranscript = true
        library.addSharedRecording(shared, alongside: local, sessionID: sessionID)
        finishIfDone()
    }

    /// The guest leaves once both transcripts have crossed, which tells the
    /// host to close and start a new key epoch.
    private func finishIfDone() {
        guard sentTranscript && receivedTranscript else { return }
        if let guest, let connection, let leave = try? guest.leave() {
            connection.send(leave)
        }
        phase = .finished
    }

    /// Stops sharing (the person ended it, or the meeting was discarded).
    func end() {
        if let guest, guest.state == .joined, let leave = try? guest.leave() { connection?.send(leave) }
        reset()
    }

    private func fail(_ message: String) {
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
        phase = .failed(message)
    }

    private func reset() {
        listener?.cancel()
        connection?.cancel()
        listener = nil
        connection = nil
        host = nil
        guest = nil
        pending = nil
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
