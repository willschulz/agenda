import AgendaMeetingCore
import AgendaMeetingPipeline
import AgendaSyncCore
import CloudKit
import Foundation
import UIKit

/// User settings for meetings.
struct MeetingSettings: Codable, Equatable {
    /// How the owner appears in transcripts ("Me", or their first name).
    var ownerLabel = "Me"
    var localeIdentifier = "en_US"
    /// Send the compressed audio along with the transcript.
    var sendAudio = true
    /// Send to the Mac as soon as processing finishes (when a project is set).
    var sendAutomatically = true
    var twoSpeakerRefinement: TwoSpeakerRefinement = .auto

    static let storageKey = "agenda.meetings.settings"

    static func load() -> MeetingSettings {
        guard
            let data = UserDefaults.standard.data(forKey: storageKey),
            let settings = try? JSONDecoder().decode(MeetingSettings.self, from: data)
        else { return MeetingSettings() }
        return settings
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

/// The meetings on this iPhone and everything that happens to them after
/// recording: transcription, speaker separation, edits, and sending to the
/// Mac.
@MainActor
final class MeetingLibrary: ObservableObject {
    struct Progress: Equatable {
        var meetingID: String
        var stage: String
        var fraction: Double
    }

    @Published private(set) var meetings: [StoredMeeting] = []
    @Published private(set) var progress: Progress?
    @Published var settings = MeetingSettings.load() {
        didSet { settings.save() }
    }
    @Published private(set) var voiceProfile: MeetingVoiceProfile? = MeetingFiles.loadProfile()
    @Published private(set) var speakerModelsInstalled = MeetingDiarizer.modelsLookInstalled()
    @Published var lastError: String?
    /// The Mac's shredding setting as this iPhone last heard it (nil:
    /// never heard), for meetings never sent (`MeetingUnsentShred`).
    @Published private(set) var unsentShredPolicy = MeetingUnsentShred.load()

    let diarizer = MeetingDiarizer()
    private lazy var processor = MeetingProcessor(diarizer: diarizer)
    /// Tests stand in for the speech and speaker models.
    struct Stages {
        var transcribe: (MeetingProcessingRequest) async throws -> MeetingProcessingArtifacts
        var separateSpeakers: (MeetingProcessingRequest, MeetingProcessingArtifacts) async -> MeetingProcessingArtifacts
    }
    var stagesForTesting: Stages?
    private var queueTask: Task<Void, Never>?
    private let cloud = MeetingCloudSender()
    /// When each filed meeting was last checked for shredding (this run).
    private var shredChecks: [String: Date] = [:]
    /// Recording together with the user's other devices, and their shared
    /// voice profile.
    let link = MeetingDeviceLink()
    /// Labs: a meeting shared with someone else's iPhone in the room
    /// (`SharedMeetingController`). Idle unless that switch is on and used.
    let shared = SharedMeetingController()

    init() {
        shared.library = self
        reload()
        recoverInterruptedWork()
        Task { await syncVoiceProfile() }
        shared.resumePending()
    }

    func reload() {
        meetings = MeetingFiles.loadAll()
    }

    func meeting(_ id: String) -> StoredMeeting? {
        meetings.first { $0.id == id }
    }

    // MARK: Lifecycle of a recording

    /// Creates the meeting record and returns where to record its audio.
    func beginRecording(
        title: String,
        projectStableID: String?,
        moreProjectStableIDs: [String] = [],
        projectName: String?,
        attendees: [String],
        expectedSpeakers: Int?,
        live: Bool = false,
        joiningSession: String? = nil,
        sensitive: Bool = false
    ) -> (StoredMeeting, URL) {
        let id = UUID().uuidString
        var meeting = StoredMeeting(
            id: id,
            title: title,
            startedAt: Date(),
            durationSeconds: 0,
            projectStableID: projectStableID,
            projectName: projectName,
            attendees: attendees,
            expectedSpeakers: expectedSpeakers,
            bookmarks: [],
            notes: "",
            phase: .recording,
            workingAudioFile: "recording.wav",
            revision: 1,
            upload: .init()
        )
        if !moreProjectStableIDs.isEmpty { meeting.moreProjectStableIDs = moreProjectStableIDs }
        if sensitive { meeting.sensitive = true }
        if live {
            // A live recording gets a session other devices can join.
            meeting.sessionID = joiningSession ?? UUID().uuidString
        }
        save(meeting)
        if live { link.recordingStarted(meeting) }
        return (meeting, MeetingFiles.folder(id).appendingPathComponent("recording.wav"))
    }

    func finishRecording(_ id: String, duration: TimeInterval, bookmarks: [MeetingBookmark], notes: String) {
        link.recordingStopped()
        guard var meeting = meeting(id) else { return }
        meeting.durationSeconds = duration
        meeting.bookmarks = bookmarks
        meeting.notes = notes
        meeting.phase = .recorded
        save(meeting)
        startQueue()
    }

    /// Updates metadata while recording (title, notes typed during the
    /// meeting) without touching the phase.
    func updateDraft(_ id: String, mutate: (inout StoredMeeting) -> Void) {
        guard var meeting = meeting(id) else { return }
        mutate(&meeting)
        save(meeting)
    }

    /// Recordings left in `.recording` by a crash are repaired and queued;
    /// processing that was cut off restarts.
    private func recoverInterruptedWork() {
        for var meeting in meetings {
            switch meeting.phase {
            case .recording:
                if let url = MeetingFiles.url(meeting, file: meeting.workingAudioFile),
                   let seconds = MeetingWAVRepair.repair(url), seconds > 1 {
                    meeting.durationSeconds = seconds
                    meeting.phase = .recorded
                    meeting.notes += meeting.notes.isEmpty ? "" : "\n"
                    meeting.notes += "(Recording was cut off at \(MeetingMarkdown.timestamp(seconds)) when the app stopped.)"
                } else {
                    meeting.phase = .failed
                    meeting.failure = "The app stopped while recording and the audio couldn't be recovered."
                }
                save(meeting)
            case .transcribing, .separatingSpeakers:
                meeting.phase = .recorded
                save(meeting)
            default:
                break
            }
        }
        startQueue()
    }

    // MARK: Processing

    func startQueue() {
        guard queueTask == nil else { return }
        queueTask = Task { [weak self] in
            while let self, let next = self.meetings.last(where: { $0.phase == .recorded }) {
                await self.process(next.id)
            }
            self?.queueTask = nil
            self?.progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func retry(_ id: String) {
        guard var meeting = meeting(id) else { return }
        meeting.phase = meeting.artifacts == nil ? .recorded : .ready
        meeting.failure = nil
        save(meeting)
        if meeting.phase == .recorded { startQueue() }
    }

    /// The transcript for the meeting as it is now, details included.
    private func assemble(_ meeting: StoredMeeting, audio: URL,
                          artifacts: MeetingProcessingArtifacts) -> MeetingTranscript {
        var transcript = MeetingProcessor.assemble(request(for: meeting, audio: audio), artifacts: artifacts)
        transcript.moreProjectStableIDs = meeting.moreProjectStableIDs
        transcript.sensitive = meeting.sensitive
        // A shared meeting's Sensitive never goes back: redoing speakers
        // or relabelling keeps it.
        if let shared = meeting.transcript?.sharedSensitivity { transcript.sharedSensitivity = shared }
        return transcript
    }

    private func request(for meeting: StoredMeeting, audio: URL) -> MeetingProcessingRequest {
        var request = MeetingProcessingRequest(
            meetingID: meeting.id,
            audioURL: audio,
            title: meeting.displayTitle,
            startedAt: meeting.startedAt,
            durationSeconds: meeting.durationSeconds,
            projectStableID: meeting.projectStableID,
            projectName: meeting.projectName,
            attendees: meeting.attendees,
            expectedSpeakers: meeting.expectedSpeakers,
            ownerLabel: settings.ownerLabel,
            ownerProfile: voiceProfile,
            bookmarks: meeting.bookmarks,
            notes: meeting.notes,
            locale: Locale(identifier: settings.localeIdentifier),
            twoSpeakerRefinement: settings.twoSpeakerRefinement
        )
        request.sessionID = meeting.sessionID
        request.recordedOn = "iphone"
        return request
    }

    func process(_ id: String) async {
        guard var meeting = meeting(id) else { return }
        guard let audio = MeetingFiles.url(meeting, file: meeting.workingAudioFile),
              FileManager.default.fileExists(atPath: audio.path)
        else {
            meeting.phase = .failed
            meeting.failure = "The recording is missing."
            save(meeting)
            return
        }
        // Keep the phone awake while the models run; a 1-hour meeting
        // takes a few minutes. If the app is backgrounded anyway, the work
        // restarts on the next launch.
        UIApplication.shared.isIdleTimerDisabled = true
        let background = UIApplication.shared.beginBackgroundTask(withName: "Meeting transcription")
        defer { UIApplication.shared.endBackgroundTask(background) }

        let request = request(for: meeting, audio: audio)
        let report: MeetingProcessor.Progress = { [weak self] stage, fraction in
            Task { @MainActor in
                self?.progress = Progress(meetingID: id, stage: stage.rawValue, fraction: fraction)
            }
        }
        do {
            // Each stage starts from the latest stored copy: the project,
            // participants, title and notes stay editable while the models
            // run, and saving the copy read above would undo those edits.
            updateStored(id) { $0.phase = .transcribing }
            var artifacts: MeetingProcessingArtifacts
            if let stages = stagesForTesting {
                artifacts = try await stages.transcribe(request)
            } else {
                artifacts = try await processor.transcribe(request, progress: report)
            }
            updateStored(id) {
                $0.artifacts = artifacts
                $0.phase = .separatingSpeakers
            }
            if let stages = stagesForTesting {
                artifacts = await stages.separateSpeakers(request, artifacts)
            } else {
                artifacts = await processor.separateSpeakers(request, artifacts: artifacts, progress: report)
            }
            self.speakerModelsInstalled = MeetingDiarizer.modelsLookInstalled()
            guard var latest = self.meeting(id) else { return }
            latest.artifacts = artifacts
            latest.transcript = assemble(latest, audio: audio, artifacts: artifacts)
            latest.phase = .ready
            latest.failure = nil
            latest.revision += latest.upload.revisionSent > 0 ? 1 : 0
            progress = Progress(meetingID: id, stage: "Compressing audio", fraction: 0.5)
            let archive = MeetingFiles.folder(id).appendingPathComponent("audio.m4a")
            do {
                try MeetingAudioCompressor.compress(wav: audio, to: archive)
                latest.archiveAudioFile = "audio.m4a"
            } catch {
                latest.archiveAudioFile = nil
            }
            save(latest)
            if settings.sendAutomatically, latest.projectStableID != nil {
                await send(id)
            }
        } catch {
            guard var latest = self.meeting(id) else { return }
            latest.phase = .failed
            latest.failure = error.localizedDescription
            save(latest)
        }
    }

    /// Re-runs speaker separation (e.g. after changing just me/one-on-one/group or
    /// recording a voice profile). Discards hand edits to speakers.
    func redoSpeakers(_ id: String, expectedSpeakers: Int?) async {
        guard var meeting = meeting(id), let artifacts = meeting.artifacts,
              let audio = MeetingFiles.url(meeting, file: meeting.workingAudioFile)
        else { return }
        if MeetingDraft.isGenerated(
            meeting.title, attendees: meeting.attendees, startedAt: meeting.startedAt,
            expectedSpeakers: meeting.expectedSpeakers
        ) {
            // "Meeting Dec 8…" becomes "Note Dec 8…" and back.
            meeting.title = MeetingDraft.resolvedTitle(
                "", attendees: meeting.attendees, startedAt: meeting.startedAt,
                expectedSpeakers: expectedSpeakers
            )
        }
        meeting.expectedSpeakers = expectedSpeakers
        meeting.phase = .separatingSpeakers
        save(meeting)
        let request = request(for: meeting, audio: audio)
        let updated = await processor.separateSpeakers(request, artifacts: artifacts) { [weak self] stage, fraction in
            Task { @MainActor in
                self?.progress = Progress(meetingID: id, stage: stage.rawValue, fraction: fraction)
            }
        }
        progress = nil
        guard var latest = self.meeting(id) else { return }
        latest.artifacts = updated
        latest.transcript = assemble(latest, audio: audio, artifacts: updated)
        latest.phase = .ready
        latest.revision += 1
        save(latest)
    }

    /// Re-labels speakers with the current voice profile and names, keeping
    /// the diarization (fast, no models).
    func relabel(_ id: String) {
        guard var meeting = meeting(id), let artifacts = meeting.artifacts,
              let audio = MeetingFiles.url(meeting, file: meeting.workingAudioFile)
        else { return }
        let fresh = assemble(meeting, audio: audio, artifacts: artifacts)
        meeting.transcript = fresh
        meeting.revision += 1
        save(meeting)
    }

    // MARK: Editing

    func edit(_ id: String, mutate: (inout StoredMeeting) -> Void) {
        guard var meeting = meeting(id) else { return }
        mutate(&meeting)
        if var transcript = meeting.transcript {
            transcript.title = meeting.displayTitle
            transcript.notes = meeting.notes
            transcript.attendees = meeting.attendees
            transcript.projectStableID = meeting.projectStableID
            transcript.moreProjectStableIDs = meeting.moreProjectStableIDs
            transcript.projectName = meeting.projectName
            transcript.bookmarks = meeting.bookmarks
            transcript.sensitive = meeting.sensitive
            meeting.transcript = transcript
        }
        meeting.revision += 1
        save(meeting)
        followSharedRecordings(of: meeting)
    }

    func editTranscript(_ id: String, mutate: (inout MeetingTranscript) -> Void) {
        edit(id) { meeting in
            guard var transcript = meeting.transcript else { return }
            mutate(&transcript)
            meeting.transcript = transcript
        }
    }

    func delete(_ id: String) {
        shared.forget(localMeetingID: id)
        MeetingFiles.delete(id)
        meetings.removeAll { $0.id == id }
    }

    // MARK: Voice profile

    func setVoiceProfile(_ profile: MeetingVoiceProfile?) {
        voiceProfile = profile
        MeetingFiles.saveProfile(profile)
        if profile != nil { Task { await syncVoiceProfile() } }
    }

    /// Shares the voice profile with the user's Mac: the newer of this
    /// iPhone's and iCloud's wins on both.
    func syncVoiceProfile() async {
        if let newer = await link.syncVoiceProfile(voiceProfile) {
            voiceProfile = newer
            MeetingFiles.saveProfile(newer)
        }
    }

    /// Builds (or extends) the voice profile from an enrolment recording.
    func enroll(from url: URL, addToExisting: Bool) async throws {
        let sample = try await diarizer.voiceEmbedding(fileURL: url)
        speakerModelsInstalled = MeetingDiarizer.modelsLookInstalled()
        if addToExisting, var profile = voiceProfile, profile.embedding.count == sample.embedding.count {
            profile.absorb(sample.embedding, speechSeconds: sample.speechSeconds)
            setVoiceProfile(profile)
        } else {
            setVoiceProfile(MeetingVoiceProfile(
                name: settings.ownerLabel,
                embedding: sample.embedding,
                speechSeconds: sample.speechSeconds,
                engine: MeetingDiarizer.engineName
            ))
        }
    }

    /// Marks a speaker as the owner and teaches the voice profile from
    /// their voice in this meeting.
    func confirmOwner(_ id: String, speakerKey: String, learn: Bool) {
        guard let meeting = meeting(id) else { return }
        editTranscript(id) { $0.setOwner(speakerKey, ownerLabel: settings.ownerLabel) }
        guard
            learn,
            let embedding = meeting.artifacts?.diarization?.clusterEmbeddings[speakerKey]
        else { return }
        let seconds = meeting.transcript?.speaker(speakerKey)?.speakingSeconds ?? 30
        if var profile = voiceProfile, profile.embedding.count == embedding.count {
            profile.absorb(embedding, speechSeconds: seconds)
            setVoiceProfile(profile)
        } else {
            setVoiceProfile(MeetingVoiceProfile(
                name: settings.ownerLabel,
                embedding: embedding,
                speechSeconds: seconds,
                engine: MeetingDiarizer.engineName
            ))
        }
    }

    func prepareSpeakerModels() async throws {
        try await diarizer.prepare()
        speakerModelsInstalled = MeetingDiarizer.modelsLookInstalled()
    }

    // MARK: Sending to the Mac

    var cloudAvailable: Bool { cloud.isEnabled }

    func send(_ id: String) async {
        guard var meeting = meeting(id), let transcript = meeting.transcript else { return }
        guard meeting.projectStableID != nil else {
            meeting.upload.sendError = "Choose a project first."
            save(meeting)
            return
        }
        progress = Progress(meetingID: id, stage: "Sending to your Mac", fraction: 0.2)
        defer { if progress?.meetingID == id { progress = nil } }
        let markdown = MeetingMarkdown.render(transcript)
        let folder = MeetingFiles.folder(id)
        let audio = settings.sendAudio && !meeting.upload.audioFiledOnMac
            ? MeetingFiles.url(meeting, file: meeting.archiveAudioFile)
            : nil
        do {
            let (status, sealed) = try await cloud.send(
                transcript: transcript,
                markdown: markdown,
                revision: meeting.revision,
                folder: folder,
                audioURL: audio
            )
            guard var latest = self.meeting(id) else { return }
            if let sealed {
                latest.shadowKeyName = sealed.keyName
                latest.shadowPayloadSHA = sealed.sha256
            }
            latest.upload.revisionSent = max(latest.upload.revisionSent, meeting.revision)
            latest.upload.lastSentAt = Date()
            latest.upload.sendError = nil
            apply(status, to: &latest)
            save(latest)
        } catch {
            guard var latest = self.meeting(id) else { return }
            latest.upload.sendError = MeetingCloudSender.describe(error)
            save(latest)
        }
    }

    /// Asks iCloud whether the Mac has filed sent meetings yet, and (about
    /// once a day per meeting) whether it has shredded filed ones.
    func refreshFilingStatus() async {
        let now = Date()
        if cloud.isEnabled, let read = try? await cloud.macSettings() {
            // Crypto-shredding trial: follow the Mac's switch (unknown: keep
            // the last answer, which starts as off).
            MeetingShadowPhone.setTrialOn(MeetingCloudRecord.shredTrialEnabled(read.record))
            if let setting = MeetingCloudRecord.shredSetting(read.record) {
                heardShredSetting(setting, now: now)
            }
        }
        // With the last setting heard, even offline.
        shredUnsent(now: now)
        guard cloud.isEnabled else { return }
        for meeting in meetings where meeting.upload.revisionSent > 0 && meeting.shreddedAt == nil {
            if meeting.isFiled {
                if let last = shredChecks[meeting.id], now.timeIntervalSince(last) < 24 * 3600 { continue }
                shredChecks[meeting.id] = now
            }
            if let status = try? await cloud.status(meetingID: meeting.id),
               var latest = self.meeting(meeting.id) {
                apply(status, to: &latest)
                save(latest)
            }
        }
        await checkShadows(now: now)
        // Anything waiting to go (sent while offline, or edited since).
        for meeting in meetings where meeting.needsSending && settings.sendAutomatically {
            await send(meeting.id)
        }
    }

    /// Meetings sent to the Mac that it hasn't filed yet (and hasn't
    /// reported a problem with).
    var awaitingMac: [StoredMeeting] {
        meetings.filter(\.isAwaitingMac)
    }

    /// While meetings wait for the Mac, asks iCloud whether it has filed
    /// them: every 15 s for the first few minutes (the Mac usually files
    /// within a minute or two while Agenda is open there), then every
    /// minute. Ends when none are waiting or the caller goes away.
    func watchFiling() async {
        guard cloud.isEnabled else { return }
        var checks = 0
        while !Task.isCancelled, !awaitingMac.isEmpty {
            let seconds: UInt64 = checks < 12 ? 15 : 60
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            for waiting in awaitingMac {
                guard let status = try? await cloud.status(meetingID: waiting.id),
                      var latest = meeting(waiting.id)
                else { continue }
                let before = latest.upload
                apply(status, to: &latest)
                if latest.upload != before || latest.shreddedAt != nil { save(latest) }
            }
            checks += 1
        }
    }

    private func apply(_ status: MeetingCloudRecord.FilingStatus?, to meeting: inout StoredMeeting) {
        guard let status else { return }
        if let shredded = status.shreddedAt, meeting.shreddedAt == nil {
            shredLocally(&meeting, at: shredded)
        }
        meeting.upload.filedRevision = status.filedRevision
        meeting.upload.filedAt = status.filedAt
        meeting.upload.filedPath = status.filedPath
        meeting.upload.macError = status.error
        meeting.upload.audioFiledOnMac = meeting.upload.audioFiledOnMac || status.audioFiled
    }

    /// Crypto-shredding trial: about once a day, open each sealed copy on
    /// this iPhone and post the result on the meeting's record, where the
    /// Mac picks it up for the trial log.
    private func checkShadows(now: Date) async {
        guard MeetingShadowPhone.isActive else { return }
        for meeting in meetings where meeting.shreddedAt == nil {
            guard let keyName = meeting.shadowKeyName else { continue }
            if let last = meeting.shadowCheckedAt, now.timeIntervalSince(last) < 24 * 3600 { continue }
            let result = MeetingShadowPhone.check(keyName: keyName, expectedSHA: meeting.shadowPayloadSHA)
            guard var latest = self.meeting(meeting.id) else { continue }
            latest.shadowCheck = result
            latest.shadowCheckedAt = now
            save(latest)
            // Posted only when the result changes: each post changes the
            // record, which the Mac then downloads again.
            guard result != latest.shadowCheckPosted else { continue }
            do {
                try await cloud.postShadowCheck(meetingID: meeting.id, json: MeetingShadowPhone.checkJSON(result: result, at: now))
                if var posted = self.meeting(meeting.id) {
                    posted.shadowCheckPosted = result
                    save(posted)
                }
            } catch {
                NSLog("Agenda shred trial: posting the check of %@ failed: %@", meeting.id, "\(error)")
            }
        }
    }

    func heardShredSetting(_ setting: MeetingCloudRecord.ShredSetting, now: Date = Date()) {
        MeetingUnsentShred.heard(setting, now: now)
        unsentShredPolicy = MeetingUnsentShred.load()
    }

    /// Meetings never sent to the Mac that are past the Mac's shredding
    /// age: deleted here the same way as a meeting the Mac shredded.
    func shredUnsent(now: Date = Date()) {
        guard let policy = unsentShredPolicy, policy.enabled else { return }
        for meeting in meetings
        where MeetingUnsentShred.isDue(meeting, policy: policy, now: now, busyID: progress?.meetingID) {
            guard var latest = self.meeting(meeting.id),
                  MeetingUnsentShred.isDue(latest, policy: policy, now: now, busyID: progress?.meetingID)
            else { continue }
            shredLocally(&latest, at: now)
            save(latest)
        }
    }

    /// The Mac shredded this meeting (or it was never sent and is past the
    /// Mac's shredding age): delete the raw content here and keep a stub.
    /// Bookmarks go with the times they point into.
    private func shredLocally(_ meeting: inout StoredMeeting, at date: Date) {
        shared.forget(localMeetingID: meeting.id)
        MeetingFiles.deleteRawFiles(meeting.id)
        if let keyName = meeting.shadowKeyName {
            // Its sealed copy too; the key goes when the Mac destroys it.
            MeetingShadowPhone.deleteLocal(keyName: keyName)
        }
        meeting.transcript = nil
        meeting.artifacts = nil
        meeting.notes = ""
        meeting.bookmarks = []
        meeting.workingAudioFile = nil
        meeting.archiveAudioFile = nil
        meeting.failure = nil
        meeting.shreddedAt = date
    }

    /// Changes the stored meeting in place, keeping edits made since a
    /// caller last read it. Unlike `edit`, it doesn't count as a user edit.
    private func updateStored(_ id: String, mutate: (inout StoredMeeting) -> Void) {
        guard var latest = meeting(id) else { return }
        mutate(&latest)
        save(latest)
    }

    private func save(_ meeting: StoredMeeting) {
        do {
            try MeetingFiles.save(meeting)
        } catch {
            lastError = "Couldn't save the meeting: \(error.localizedDescription)"
        }
        if let index = meetings.firstIndex(where: { $0.id == meeting.id }) {
            meetings[index] = meeting
        } else {
            meetings.insert(meeting, at: 0)
        }
        if shared.isActive { shared.meetingSaved(meeting) }
    }

    /// Saves a recording another person's phone shared (`addSharedRecording`).
    func storeShared(_ meeting: StoredMeeting) {
        save(meeting)
    }
}

/// Saves meeting records to the `AgendaMeetings` zone of the private
/// iCloud database. See `MeetingCloudRecord` for why this zone and these
/// records are never deleted.
final class MeetingCloudSender: @unchecked Sendable {
    // Created on first use: CKContainer traps in builds without the iCloud
    // entitlement (tests, unsigned simulator runs).
    private lazy var database = CKContainer(identifier: agendaCloudContainerIdentifier).privateCloudDatabase
    private var zoneReady = false

    var isEnabled: Bool {
        // The preview board never syncs, and builds without the iCloud
        // entitlement (unsigned simulator runs) would trap in CKContainer.
        #if DEBUG
        AgendaCloudKit.isAvailable && !AgendaPreviewData.isEnabled
        #else
        AgendaCloudKit.isAvailable
        #endif
    }

    private func ensureZone() async throws {
        guard !zoneReady else { return }
        _ = try await database.modifyRecordZones(
            saving: [CKRecordZone(zoneID: MeetingCloudRecord.zoneID)],
            deleting: []
        )
        zoneReady = true
    }

    func send(
        transcript: MeetingTranscript,
        markdown: String,
        revision: Int,
        folder: URL,
        audioURL: URL?
    ) async throws -> (MeetingCloudRecord.FilingStatus?, MeetingShadowPhone.Sealed?) {
        guard isEnabled else { throw CKError(.notAuthenticated) }
        try await ensureZone()
        let payloadURL = folder.appendingPathComponent("payload.json")
        let payload = MeetingCloudRecord.Payload(transcript: transcript, markdown: markdown)
        try MeetingCloudRecord.encoder().encode(payload).write(to: payloadURL, options: .atomic)

        let recordID = MeetingCloudRecord.recordID(meetingID: transcript.meetingID)
        // Crypto-shredding trial: the same payload, sealed under the
        // meeting's key, rides along (only while the Mac has the trial on
        // and this build writes to the Development schema; see
        // MeetingShadowPhone.isActive).
        let sealed = MeetingShadowPhone.sealPayload(meetingID: transcript.meetingID, payloadURL: payloadURL)
        func attempt(withShadow: Bool) async throws -> MeetingCloudRecord.FilingStatus? {
            let record: CKRecord
            do {
                record = try await database.record(for: recordID)
            } catch let error as CKError where error.code == .unknownItem {
                record = CKRecord(recordType: MeetingCloudRecord.recordType, recordID: recordID)
            }
            if record[MeetingCloudRecord.shreddedAtKey] != nil {
                // The Mac shredded this meeting: never send its content again.
                return MeetingCloudRecord.filingStatus(record)
            }
            let audioAlreadyFiled = record[MeetingCloudRecord.audioFiledKey] as? Int == 1
            MeetingCloudRecord.populate(
                record,
                transcript: transcript,
                revision: revision,
                payloadURL: payloadURL,
                audioURL: audioAlreadyFiled ? nil : audioURL
            )
            if withShadow, let sealed {
                MeetingCloudRecord.setShadow(record, sealedURL: sealed.url, keyName: sealed.keyName)
            }
            let result = try await database.modifyRecords(
                saving: [record],
                deleting: [],
                savePolicy: .changedKeys
            )
            if case .failure(let error)? = result.saveResults[recordID] {
                throw error
            }
            return MeetingCloudRecord.filingStatus(record)
        }
        guard sealed != nil else { return (try await attempt(withShadow: false), nil) }
        do {
            return (try await attempt(withShadow: true), sealed)
        } catch {
            // The trial must never cost an upload (a schema without the
            // shadow fields, say): send the meeting without them.
            NSLog("Agenda shred trial: sending %@ with its shadow failed (%@); sending without", transcript.meetingID, "\(error)")
            return (try await attempt(withShadow: false), nil)
        }
    }

    /// The settings record the Mac shares in the meetings zone (the
    /// crypto-shredding trial switch and the shredding setting); `record`
    /// is nil when there is none yet. Throws when iCloud can't be read.
    struct MacSettings { var record: CKRecord? }

    func macSettings() async throws -> MacSettings {
        guard isEnabled else { throw CKError(.notAuthenticated) }
        do {
            return MacSettings(record: try await database.record(for: MeetingCloudRecord.settingsRecordID))
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return MacSettings(record: nil)
        }
    }

    /// Posts this iPhone's latest check of its sealed copy on the record
    /// (plain fields only are fetched; nothing is downloaded).
    func postShadowCheck(meetingID: String, json: String) async throws {
        guard isEnabled else { return }
        let recordID = MeetingCloudRecord.recordID(meetingID: meetingID)
        let fetched = try await database.records(for: [recordID], desiredKeys: MeetingCloudRecord.statusKeys)
        guard let record = try fetched[recordID]?.get(),
              record[MeetingCloudRecord.shreddedAtKey] == nil else { return }
        record[MeetingCloudRecord.shadowCheckKey] = json as CKRecordValue
        _ = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
    }

    func status(meetingID: String) async throws -> MeetingCloudRecord.FilingStatus {
        // Plain fields only: reading status shouldn't download the assets.
        let recordID = MeetingCloudRecord.recordID(meetingID: meetingID)
        let fetched = try await database.records(for: [recordID], desiredKeys: MeetingCloudRecord.statusKeys)
        guard let result = fetched[recordID] else { throw CKError(.unknownItem) }
        return MeetingCloudRecord.filingStatus(try result.get())
    }

    static func describe(_ error: Error) -> String {
        if let ck = error as? CKError {
            switch ck.code {
            case .notAuthenticated:
                return "Not signed in to iCloud on this iPhone."
            case .networkUnavailable, .networkFailure:
                return "No connection; it will be sent when you're back online."
            case .quotaExceeded:
                return "iCloud storage is full. Turn off \"Send audio\" in Meeting settings, or free some space."
            default:
                return ck.localizedDescription
            }
        }
        return error.localizedDescription
    }
}
