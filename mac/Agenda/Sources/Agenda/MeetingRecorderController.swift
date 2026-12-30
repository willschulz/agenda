import AgendaMeetingCore
import AgendaSyncCore
import AppKit
import CoreAudio
import Foundation

/// Records meetings on this Mac and files them in Agenda.
///
/// Recording writes a WAV under Application Support/Agenda/Meetings. When
/// it stops, the bundled meeting helper transcribes it on device (the same
/// pipeline Agenda for iPhone uses) and the transcript goes to the local
/// server's `POST /api/meetings/import`, exactly like a meeting from the
/// phone, except that it never passes through iCloud.
@MainActor
final class MeetingRecorderController: ObservableObject {
    static let shared = MeetingRecorderController()

    enum RecorderState: Equatable {
        case idle
        case recording
        case paused
    }

    /// A meeting waiting for its post-meeting review, with the prompt that
    /// starts the review in an agent (GET /api/meeting-reviews/pending).
    struct PendingReview: Identifiable, Equatable {
        var id: Int
        /// Every recording of this meeting (trashed together).
        var meetingIDs: [Int] = []
        var title: String
        var startedAt: Date?
        var sources: [String]
        var prompt: String
    }

    @Published private(set) var toReview: [PendingReview] = []
    private var reviewTimer: Timer?

    struct ProjectChoice: Identifiable, Hashable {
        var id: Int
        var name: String
        var stableID: String?
    }

    @Published private(set) var recorderState: RecorderState = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var level: Double = 0
    /// Recent levels, drawn as a scrolling waveform (as on the iPhone).
    @Published private(set) var history = MeetingLevelHistory()
    @Published private(set) var current: MacRecording?
    @Published private(set) var recordings: [MacRecording] = []
    @Published private(set) var progress: [String: String] = [:]
    @Published private(set) var projects: [ProjectChoice] = []
    @Published private(set) var speakerModelsInstalled: Bool?
    @Published private(set) var voiceProfile: MeetingVoiceProfile? = MacRecordingStore.loadProfile()
    /// A dropped recording being transcribed ("Weekly sync: Transcribing 40%").
    @Published private(set) var dropProgress: String?
    @Published var problem: String?
    /// Recordings running on the user's other devices that this Mac can
    /// join (iCloud builds only).
    @Published private(set) var joinable: [MeetingLiveSession] = []
    @Published var enrolling = false

    /// Draft fields for the next recording.
    @Published var draftTitle = ""
    @Published var draftProjectID: Int?
    @Published var draftMoreProjectIDs: [Int] = []

    /// Every project chosen for the next recording, the first one first.
    var draftProjectIDs: [Int] {
        get { (draftProjectID.map { [$0] } ?? []) + draftMoreProjectIDs }
        set {
            draftProjectID = newValue.first
            draftMoreProjectIDs = Array(newValue.dropFirst())
        }
    }

    /// The projects' names in order ("A, B"), or nil for none.
    func projectNames(_ ids: [Int]) -> String? {
        let names = ids.compactMap { id in projects.first { $0.id == id }?.name }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }
    @Published var draftMode: MacRecording.Mode = .group
    @Published var draftAttendees = ""
    /// Also record this Mac's own audio (the far end of a call). Off until
    /// the user turns it on; remembered for later recordings.
    @Published var captureSystemAudio: Bool {
        didSet { UserDefaults.standard.set(captureSystemAudio, forKey: Self.captureSystemAudioKey) }
    }
    /// Level of this Mac's audio while it is recorded (0...1).
    @Published private(set) var systemLevel: Double = 0
    /// This Mac's audio has been pure silence for a while: either nothing
    /// is playing yet or macOS refused the permission (it can't be told
    /// apart, so the recorder says both).
    @Published private(set) var systemAudioSilent = false

    @Published var ownerName: String {
        didSet { UserDefaults.standard.set(ownerName, forKey: Self.ownerNameKey) }
    }

    private static let ownerNameKey = "meetingOwnerName"
    private static let captureSystemAudioKey = "meetingCaptureSystemAudio"
    private let microphone = MacMicrophoneRecorder()
    /// A `MacSystemAudioRecorder` while one records (typed `AnyObject` so
    /// the controller itself needs no macOS 14.2 availability).
    private var systemAudio: AnyObject?
    private var timer: Timer?
    private var localAPI: URL?
    private var queueRunning = false
    private let combines = MeetingCombineQueue()
    private var cloud: MeetingSessionCloud?
    private var heartbeat: Timer?
    private var watchTask: Task<Void, Never>?
    private var watchers = 0
    private static let deviceIDKey = "meetingDeviceID"
    let deviceID: String = {
        if let saved = UserDefaults.standard.string(forKey: deviceIDKey) { return saved }
        let made = UUID().uuidString
        UserDefaults.standard.set(made, forKey: deviceIDKey)
        return made
    }()

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.ownerNameKey)
        let first = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        ownerName = saved ?? first
        captureSystemAudio = UserDefaults.standard.bool(forKey: Self.captureSystemAudioKey)
        microphone.onProblem = { [weak self] message in self?.problem = message }
        recordings = MacRecordingStore.loadAll()
    }

    var isSupported: Bool { MeetingHelperRunner.isSupported }

    /// Called once the local server is up. Recovers recordings interrupted
    /// by a quit or crash and files anything still waiting.
    func configure(localAPI: URL, cloudSync: Bool) {
        self.localAPI = localAPI
        setCloudSync(cloudSync)
        for var recording in recordings where recording.state == .recording || recording.state == .processing {
            guard current?.id != recording.id else { continue }
            if recording.state == .recording {
                let seconds = MeetingWAVRepair.repair(MacRecordingStore.audioURL(recording.id))
                recording.durationSeconds = seconds ?? recording.durationSeconds
                recording.problem = "Recovered after Agenda quit while recording."
                if recording.systemAudio == true {
                    MeetingWAVRepair.repair(MacRecordingStore.systemAudioURL(recording.id))
                }
            }
            recording.state = .recorded
            store(recording)
        }
        Task {
            await refreshProjects()
            speakerModelsInstalled = await MeetingHelperRunner.status()?.speakerModels
        }
        startQueue()
        combines.onProgress = { [weak self] text in self?.dropProgress = text }
        combines.configure(localAPI: localAPI) { [weak self] in
            (self?.ownerName ?? "Me", self?.voiceProfile)
        }
        Task { await refreshReviews() }
        reviewTimer?.invalidate()
        // Also catches meetings filed another way (a dropped Zoom folder).
        reviewTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in
                // A dropped recording with no transcript gets one.
                self?.combines.check()
                await self?.refreshReviews()
            }
        }
    }

    /// Moves every recording of a meeting to Agenda's trash (restorable
    /// for 30 days from Past Meetings ▸ Trash, or with `restore`).
    func trash(_ meeting: PendingReview) async -> Bool {
        let ok = await post(meeting.meetingIDs, action: "trash")
        await refreshReviews()
        return ok
    }

    func restore(_ meeting: PendingReview) async {
        _ = await post(meeting.meetingIDs, action: "restore")
        await refreshReviews()
    }

    private func post(_ ids: [Int], action: String) async -> Bool {
        guard let localAPI else { return false }
        var ok = true
        for id in ids {
            var request = URLRequest(url: localAPI.appendingPathComponent("api/meetings/\(id)/\(action)"))
            request.httpMethod = "POST"
            let status = (try? await URLSession.shared.data(for: request))
                .flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
            ok = ok && status == 200
        }
        return ok
    }

    /// Meetings waiting for their post-meeting review.
    func refreshReviews() async {
        guard let localAPI,
              let (data, _) = try? await URLSession.shared.data(from: localAPI.appendingPathComponent("api/meeting-reviews/pending")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meetings = object["meetings"] as? [[String: Any]]
        else { return }
        let dates = ISO8601DateFormatter()
        let pending = meetings.compactMap { m -> PendingReview? in
            guard let id = m["meeting_id"] as? Int, let prompt = m["prompt"] as? String else { return nil }
            return PendingReview(
                id: id,
                meetingIDs: (m["meeting_ids"] as? [Int]) ?? [id],
                title: m["title"] as? String ?? "Untitled meeting",
                startedAt: (m["started_at"] as? String).flatMap { dates.date(from: $0) },
                sources: m["sources"] as? [String] ?? [],
                prompt: prompt
            )
        }
        if pending != toReview { toReview = pending }
    }

    /// Combines recordings of one meeting made on several devices, if any
    /// are waiting.
    func checkCombines() {
        combines.check()
        Task { await refreshReviews() }
    }

    // MARK: Projects

    func refreshProjects() async {
        guard let localAPI else { return }
        var components = URLComponents(url: localAPI.appendingPathComponent("api/projects"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "todo_notes", value: "summary")]
        guard let url = components?.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let grouped = object["projects"] as? [String: [[String: Any]]]
        else { return }
        projects = grouped.values.flatMap { $0 }.compactMap { project in
            guard let id = project["id"] as? Int, let name = project["name"] as? String else { return nil }
            return ProjectChoice(id: id, name: name, stableID: project["stable_uuid"] as? String)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Recording

    /// Starts recording; `joining` makes it another device's recording of
    /// a meeting already being recorded elsewhere.
    func startRecording(joining: MeetingLiveSession? = nil) async {
        guard recorderState == .idle else { return }
        problem = nil
        joinable = []
        guard isSupported else {
            problem = "Recording meetings needs macOS 14 or later."
            return
        }
        guard await MacMicrophoneRecorder.requestPermission() else {
            problem = "Agenda doesn't have access to the microphone. Allow it in System Settings → Privacy & Security → Microphone."
            return
        }
        let id = UUID().uuidString
        let start = Date()
        let title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var recording = MacRecording(
            id: id,
            title: title.isEmpty ? Self.defaultTitle(for: start) : title,
            startedAt: start,
            projectID: draftProjectID,
            moreProjectIDs: draftMoreProjectIDs.isEmpty ? nil : draftMoreProjectIDs,
            projectName: projectNames(draftProjectIDs),
            mode: draftMode,
            attendees: draftMode == .justMe ? [] : Self.names(draftAttendees)
        )
        if let joining {
            // Same meeting: its title and project unless typed here.
            if title.isEmpty { recording.title = joining.title }
            if draftProjectID == nil, let stable = joining.projectStableID,
               let project = projects.first(where: { $0.stableID == stable }) {
                recording.projectID = project.id
                recording.projectName = project.name
            }
            // Who's talking, as set where it started (older versions don't
            // say: then not "Just me", since another device is in it).
            if let shared = joining.mode.flatMap(MacRecording.Mode.init(rawValue:)) {
                recording.mode = shared
            } else if recording.mode == .justMe {
                recording.mode = .group
            }
            if recording.attendees.isEmpty, recording.mode != .justMe {
                recording.attendees = joining.attendees ?? []
            }
        }
        recording.sessionID = joining?.sessionID ?? UUID().uuidString
        let micStart = AudioGetCurrentHostTime()
        do {
            try microphone.start(to: MacRecordingStore.audioURL(id))
        } catch {
            problem = error.localizedDescription
            try? FileManager.default.removeItem(at: MacRecordingStore.folder(id))
            return
        }
        if captureSystemAudio, #available(macOS 14.2, *) {
            let recorder = MacSystemAudioRecorder()
            do {
                // The first time, macOS asks to allow "System Audio
                // Recording Only" here; the microphone is already running.
                try recorder.start(to: MacRecordingStore.systemAudioURL(id), referenceHostTime: micStart)
                systemAudio = recorder
                recording.systemAudio = true
            } catch {
                try? FileManager.default.removeItem(at: MacRecordingStore.systemAudioURL(id))
                problem = "Recording the microphone only. This Mac's audio couldn't be recorded: \(error.localizedDescription)"
            }
        }
        recording.state = .recording
        current = recording
        store(recording)
        recorderState = .recording
        elapsed = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        joinable = []
        announce(recording, ended: false)
        heartbeat = Timer.scheduledTimer(withTimeInterval: MeetingLiveSessions.heartbeatInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let current = self.current else { return }
                self.announce(current, ended: false)
            }
        }
    }

    func pause() {
        guard recorderState == .recording else { return }
        microphone.pause()
        if #available(macOS 14.2, *) { (systemAudio as? MacSystemAudioRecorder)?.pause() }
        recorderState = .paused
    }

    func resume() {
        guard recorderState == .paused else { return }
        if microphone.resume() {
            if #available(macOS 14.2, *) { (systemAudio as? MacSystemAudioRecorder)?.resume() }
            recorderState = .recording
        } else {
            problem = "Recording couldn't resume. Stop and start a new recording."
        }
    }

    func addBookmark() {
        guard var recording = current else { return }
        recording.bookmarks.append(MeetingBookmark(time: microphone.currentTime))
        current = recording
        store(recording)
    }

    /// Changes the running recording's details (title, project, who's
    /// talking, participants); joined devices see the change at the next
    /// heartbeat, and transcription uses the new values.
    func updateCurrent(
        title: String? = nil,
        projectIDs: [Int]? = nil,
        mode: MacRecording.Mode? = nil,
        attendees: [String]? = nil
    ) {
        guard var recording = current else { return }
        if let title {
            let trimmed = title.trimmingCharacters(in: .whitespaces)
            recording.title = trimmed.isEmpty ? Self.defaultTitle(for: recording.startedAt) : trimmed
        }
        if let projectIDs {
            recording.projectID = projectIDs.first
            recording.moreProjectIDs = projectIDs.count > 1 ? Array(projectIDs.dropFirst()) : nil
            recording.projectName = projectNames(projectIDs)
        }
        if let mode {
            recording.mode = mode
            if mode == .justMe { recording.attendees = [] }
        }
        if let attendees, recording.mode != .justMe { recording.attendees = attendees }
        guard recording != current else { return }
        current = recording
        store(recording)
        announce(recording, ended: false)
    }

    #if DEBUG
    /// For rendering the recorder in tests: a recording in progress.
    func debugShowRecording(_ recording: MacRecording, elapsed: TimeInterval, levels: [Double]) {
        current = recording
        recorderState = .recording
        self.elapsed = elapsed
        levels.forEach { history.push($0) }
    }

    func debugShowReviews(_ pending: [PendingReview]) {
        toReview = pending
    }

    func debugShowJoinable(_ sessions: [MeetingLiveSession]) {
        joinable = sessions
    }
    #endif

    func updateCurrentNotes(_ notes: String) {
        guard var recording = current else { return }
        recording.notes = notes
        current = recording
    }

    func stopRecording() {
        guard recorderState != .idle, var recording = current else { return }
        let duration = microphone.stop()
        if #available(macOS 14.2, *), let system = systemAudio as? MacSystemAudioRecorder {
            system.stop(padTo: duration)
            recording.systemAudioPeak = Double(system.peak)
            if system.peak == 0 { problem = MacSystemAudio.silentAfterStop }
        }
        systemAudio = nil
        systemLevel = 0
        systemAudioSilent = false
        timer?.invalidate()
        timer = nil
        heartbeat?.invalidate()
        heartbeat = nil
        announce(recording, ended: true)
        recording.durationSeconds = max(duration, elapsed)
        recording.state = .recorded
        store(recording)
        current = nil
        recorderState = .idle
        level = 0
        history.reset()
        elapsed = 0
        draftTitle = ""
        startQueue()
    }

    private func tick() {
        elapsed = microphone.currentTime > 0 ? microphone.currentTime : elapsed
        level = level * 0.6 + microphone.level() * 0.4
        if #available(macOS 14.2, *), let system = systemAudio as? MacSystemAudioRecorder {
            systemLevel = systemLevel * 0.6 + system.level() * 0.4
            let silent = elapsed >= MacSystemAudio.silenceHintAfter && system.peak == 0
            if silent != systemAudioSilent { systemAudioSilent = silent }
        }
        if recorderState == .recording { history.push(level) }
    }

    // MARK: Processing and filing

    func retry(_ id: String) {
        guard var recording = recordings.first(where: { $0.id == id }) else { return }
        recording.state = .recorded
        recording.problem = nil
        store(recording)
        startQueue()
    }

    func revealInFinder(_ recording: MacRecording) {
        let url = recording.filedFolder.map { URL(fileURLWithPath: $0) } ?? MacRecordingStore.folder(recording.id)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func startQueue() {
        guard !queueRunning, localAPI != nil else { return }
        queueRunning = true
        Task {
            while let next = recordings.last(where: { $0.state == .recorded && $0.id != current?.id }) {
                await process(next)
            }
            queueRunning = false
        }
    }

    private func process(_ recording: MacRecording) async {
        var recording = recording
        recording.state = .processing
        store(recording)
        let id = recording.id
        progress[id] = "Starting"
        defer { progress[id] = nil }
        do {
            let job = MeetingHelperJob(
                meetingID: id,
                audioPath: MacRecordingStore.audioURL(id).path,
                title: recording.title,
                startedAt: recording.startedAt,
                durationSeconds: recording.durationSeconds,
                projectName: recording.projectName,
                attendees: recording.attendees,
                expectedSpeakers: recording.mode.expectedSpeakers,
                ownerLabel: ownerName.isEmpty ? "Me" : ownerName,
                ownerProfile: voiceProfile,
                bookmarks: recording.bookmarks,
                notes: recording.notes,
                localeIdentifier: Locale.current.identifier,
                outputPath: MacRecordingStore.payloadURL(id).path,
                artifactsPath: MacRecordingStore.artifactsURL(id).path,
                reuseArtifacts: FileManager.default.fileExists(atPath: MacRecordingStore.artifactsURL(id).path),
                sessionID: recording.sessionID,
                systemAudioPath: systemAudioPath(recording)?.path,
                systemArtifactsPath: MacRecordingStore.systemArtifactsURL(id).path
            )
            try MeetingCloudRecord.encoder().encode(job).write(to: MacRecordingStore.jobURL(id), options: .atomic)
            try await MeetingHelperRunner.run(["process", MacRecordingStore.jobURL(id).path]) { event in
                guard event.kind == "progress", let stage = event.stage else { return }
                let percent = Int(((event.fraction ?? 0) * 100).rounded())
                Task { @MainActor [weak self] in
                    self?.progress[id] = percent > 0 ? "\(stage) \(percent)%" : stage
                }
            }
            progress[id] = "Filing"
            let compressed = MacRecordingStore.compressedURL(id)
            let wav = MacRecordingStore.audioURL(id)
            if !FileManager.default.fileExists(atPath: compressed.path) {
                let system = systemAudioPath(recording)
                try await Task.detached { try MacAudioCompressor.compress(wav: wav, adding: system, to: compressed) }.value
            }
            let result = try await file(recording)
            recording.revision += 1
            recording.state = .filed
            recording.problem = nil
            recording.filedFolder = result.folder
            recording.meetingRowID = result.meetingID
            store(recording)
            // The filed folder now holds the audio (both sides of a call,
            // mixed): no other copy of either stream stays behind.
            MacRecordingStore.removeWorkingAudio(id)
            // Another device may have recorded this meeting too.
            checkCombines()
        } catch {
            recording.state = .failed
            recording.problem = error.localizedDescription
            store(recording)
        }
    }

    /// This Mac's audio for `recording`, if it was recorded and is still here.
    private func systemAudioPath(_ recording: MacRecording) -> URL? {
        guard recording.systemAudio == true else { return nil }
        let url = MacRecordingStore.systemAudioURL(recording.id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func file(_ recording: MacRecording) async throws -> (folder: String, meetingID: Int?) {
        guard let localAPI else { throw MeetingHelperRunner.Failure(message: "Agenda's local server isn't running.") }
        let payloadData = try Data(contentsOf: MacRecordingStore.payloadURL(recording.id))
        guard
            let payload = try JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
            var transcript = payload["transcript"] as? [String: Any],
            let markdown = payload["markdown"] as? String
        else { throw MeetingHelperRunner.Failure(message: "The transcript couldn't be read.") }
        // Further projects travel as stable ids, as they do from the iPhone.
        let more = (recording.moreProjectIDs ?? []).compactMap { id in projects.first { $0.id == id }?.stableID }
        if !more.isEmpty { transcript["moreProjectStableIDs"] = more }
        var body: [String: Any] = [
            "meeting_id": recording.id,
            "revision": recording.revision + 1,
            "markdown": markdown,
            "transcript": transcript,
            "source": "mac",
            "audio_path": MacRecordingStore.compressedURL(recording.id).path,
            "audio_ext": "m4a",
        ]
        if let project = recording.projectID { body["project_id"] = project }
        var request = URLRequest(url: localAPI.appendingPathComponent("api/meetings/import"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let result = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let detail = result["detail"].map { "\($0)" } ?? ""
            throw MeetingHelperRunner.Failure(message: "Agenda couldn't file the meeting: \(detail)")
        }
        return (result["folder"] as? String ?? "", result["meeting_id"] as? Int)
    }

    // MARK: Voice profile

    /// Records `seconds` of the owner reading aloud and makes a voice
    /// profile from it, so their turns are labelled with their name.
    func enrollVoice(seconds: TimeInterval = 25) async {
        guard recorderState == .idle, !enrolling else { return }
        guard await MacMicrophoneRecorder.requestPermission() else {
            problem = "Agenda doesn't have access to the microphone."
            return
        }
        enrolling = true
        defer { enrolling = false }
        let clip = MacRecordingStore.root.appendingPathComponent("enrollment.wav")
        let out = MacRecordingStore.root.appendingPathComponent("voice-profile.new.json")
        let recorder = MacMicrophoneRecorder()
        do {
            try recorder.start(to: clip)
            try await Task.sleep(for: .seconds(seconds))
            _ = recorder.stop()
            try await MeetingHelperRunner.run(["enroll", clip.path, ownerName.isEmpty ? "Me" : ownerName, out.path]) { _ in }
            _ = try FileManager.default.replaceItemAt(MacRecordingStore.profileURL, withItemAt: out)
            voiceProfile = MacRecordingStore.loadProfile()
            await syncVoiceProfile()
        } catch {
            _ = recorder.stop()
            problem = "Your voice wasn't saved: \(error.localizedDescription)"
        }
        try? FileManager.default.removeItem(at: clip)
    }

    // MARK: Several devices

    /// Tells the user's other devices that this Mac is recording (or has
    /// stopped), so they can offer to join.
    private func announce(_ recording: MacRecording, ended: Bool) {
        guard let cloud, let sessionID = recording.sessionID else { return }
        let entry = MeetingLiveSession(
            sessionID: sessionID,
            title: recording.title,
            projectStableID: projects.first { $0.id == recording.projectID }?.stableID,
            projectName: recording.projectName,
            startedAt: recording.startedAt,
            deviceID: deviceID,
            deviceName: Host.current().localizedName ?? "Mac",
            platform: "mac",
            heartbeatAt: Date(),
            endedAt: ended ? Date() : nil,
            mode: recording.mode.rawValue,
            attendees: recording.attendees
        )
        Task {
            do {
                try await cloud.updateLiveSessions { MeetingLiveSessions.upsert(entry, into: $0) }
            } catch {
                NSLog("Agenda meetings: couldn't announce the recording: %@", error.localizedDescription)
            }
        }
    }

    /// Whether Agenda itself counts as a watcher (see `watchForOtherDevices`).
    private var appWatching = false

    /// Settings > "Sync with iPhone and iPad": joining recordings on other
    /// devices and the shared voice profile go through iCloud, so they
    /// follow the switch. Off only stops using iCloud; nothing is deleted.
    func setCloudSync(_ on: Bool) {
        let allowed = on && !AgendaRuntime.isSandbox && LocalServerController.hasAgendaCloudKitEntitlement()
        if allowed, cloud == nil {
            cloud = MeetingSessionCloud(containerIdentifier: agendaCloudContainerIdentifier)
            Task { await syncVoiceProfile() }
            // Watch while Agenda runs, so the board's record button can
            // offer Join without the recorder window being open.
            if !appWatching {
                appWatching = true
                watchers += 1
            }
            updateWatchTask()
        } else if !allowed, cloud != nil {
            cloud = nil
            watchTask?.cancel()
            watchTask = nil
            joinable = []
        }
    }

    /// Every 15 s while anyone watches (Agenda itself while it runs, and
    /// the recorder window), looks for recordings on other devices to join.
    func watchForOtherDevices(_ on: Bool) {
        watchers = max(0, watchers + (on ? 1 : -1))
        updateWatchTask()
    }

    private func updateWatchTask() {
        guard cloud != nil else { return }
        if watchers > 0, watchTask == nil {
            watchTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refreshJoinable()
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        } else if watchers == 0 {
            watchTask?.cancel()
            watchTask = nil
        }
    }

    func refreshJoinable() async {
        guard let cloud, recorderState == .idle else {
            joinable = []
            return
        }
        let list = (try? await cloud.liveSessions()) ?? []
        // Sync may have been switched off while this was fetching.
        guard self.cloud != nil else {
            joinable = []
            return
        }
        joinable = MeetingLiveSessions.joinable(list, excludingDevice: deviceID)
    }

    /// Keeps the newer of this Mac's and iCloud's voice profile on both.
    func syncVoiceProfile() async {
        guard let cloud else { return }
        do {
            let remote = try await cloud.voiceProfile()
            let keep = MeetingVoiceProfileRecord.newer(voiceProfile, remote)
            if let keep, keep != remote {
                _ = try await cloud.saveVoiceProfile(keep)
            }
            if let keep, keep != voiceProfile, let data = try? MeetingCloudRecord.encoder().encode(keep) {
                try data.write(to: MacRecordingStore.profileURL, options: .atomic)
                voiceProfile = keep
            }
        } catch {
            NSLog("Agenda meetings: voice profile sync failed: %@", error.localizedDescription)
        }
    }

    // MARK: Helpers

    private func store(_ recording: MacRecording) {
        MacRecordingStore.save(recording)
        if let index = recordings.firstIndex(where: { $0.id == recording.id }) {
            recordings[index] = recording
        } else {
            recordings.insert(recording, at: 0)
        }
    }

    static func names(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func defaultTitle(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE HH:mm"
        return "Meeting \(formatter.string(from: date))"
    }
}
