import AgendaMeetingCore
import AgendaMeetingPipeline
import Foundation

/// One meeting as stored on this iPhone, in
/// `Application Support/Meetings/<id>/meeting.json` beside its audio.
struct StoredMeeting: Codable, Identifiable, Hashable {
    enum Phase: String, Codable {
        /// The recorder is (or was, if the app died) writing audio.
        case recording
        /// Audio is complete and waiting to be processed.
        case recorded
        case transcribing
        case separatingSpeakers
        case ready
        case failed
    }

    struct Upload: Codable, Hashable {
        var revisionSent: Int = 0
        var lastSentAt: Date?
        var filedRevision: Int = 0
        var filedAt: Date?
        var filedPath: String?
        var macError: String?
        var sendError: String?
        var audioFiledOnMac = false
    }

    var id: String
    var title: String
    var startedAt: Date
    var durationSeconds: Double
    var projectStableID: String?
    /// Further projects, after `projectStableID`; nil in meetings stored
    /// before several could be chosen.
    var moreProjectStableIDs: [String]?
    var projectName: String?
    var attendees: [String]
    /// 2 for a one-on-one; nil when the number of people isn't known.
    var expectedSpeakers: Int?
    var bookmarks: [MeetingBookmark]
    var notes: String
    var phase: Phase
    var failure: String?
    /// The recording the pipeline reads (16 kHz mono WAV).
    var workingAudioFile: String?
    /// The compressed copy kept and sent to the Mac (AAC .m4a).
    var archiveAudioFile: String?
    var artifacts: MeetingProcessingArtifacts?
    var transcript: MeetingTranscript?
    /// Bumped whenever the transcript or its metadata changes, so the Mac
    /// knows to refile.
    var revision: Int
    var upload: Upload
    /// Shared with recordings of this meeting on the user's other devices
    /// (one started recording, the others joined).
    var sessionID: String? = nil
    /// Marked sensitive on this iPhone (Labs, `SensitiveMeetingsLab`):
    /// true when marked, false when unmarked after being marked, nil when
    /// never marked. Copied into the transcript, which carries it to the Mac.
    var sensitive: Bool? = nil
    /// When the Mac shredded this meeting's raw content. Its transcript,
    /// audio and notes are then gone from this iPhone too; what's left is
    /// a stub (title, time, project, attendees).
    var shreddedAt: Date? = nil
    /// Crypto-shredding trial (MeetingShadowPhone): the meeting's key, the
    /// hash of the payload last sealed under it, and this iPhone's latest
    /// check of its sealed copy.
    var shadowKeyName: String? = nil
    var shadowPayloadSHA: String? = nil
    var shadowCheck: String? = nil
    var shadowCheckedAt: Date? = nil
    /// The check result last posted to iCloud (posted again only when it
    /// changes, so the Mac isn't sent the record anew every day).
    var shadowCheckPosted: String? = nil

    static func == (lhs: StoredMeeting, rhs: StoredMeeting) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision && lhs.phase == rhs.phase
            && lhs.upload == rhs.upload && lhs.title == rhs.title
            && lhs.durationSeconds == rhs.durationSeconds
            && lhs.projectStableID == rhs.projectStableID
            && lhs.moreProjectStableIDs == rhs.moreProjectStableIDs
            && lhs.notes == rhs.notes && lhs.failure == rhs.failure
            && lhs.transcript == rhs.transcript && lhs.shreddedAt == rhs.shreddedAt
            && lhs.sensitive == rhs.sensitive
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    var displayTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled meeting" : title
    }

    /// Every project the meeting is about, the first one first.
    var projectStableIDs: [String] {
        get { (projectStableID.map { [$0] } ?? []) + (moreProjectStableIDs ?? []) }
        set {
            projectStableID = newValue.first
            moreProjectStableIDs = newValue.count > 1 ? Array(newValue.dropFirst()) : nil
        }
    }

    var needsSending: Bool {
        phase == .ready && projectStableID != nil && upload.revisionSent < revision && shreddedAt == nil
    }

    var isFiled: Bool {
        upload.filedRevision >= revision && upload.filedRevision > 0
    }

    /// Sent, not yet filed by the Mac, and nothing went wrong.
    var isAwaitingMac: Bool {
        upload.revisionSent > 0 && upload.revisionSent >= revision && !isFiled && shreddedAt == nil
            && upload.sendError == nil && upload.macError == nil
    }
}

/// Reads and writes meetings and the voice profile on disk.
enum MeetingFiles {
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // The folder itself stays in backups (meetings not yet on the Mac
        // live only here); each meeting's own folder is excluded once the
        // Mac has filed it (see `save`). Clears an exclusion an earlier
        // build put on the whole folder.
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = false
            var included = url
            try? included.setResourceValues(values)
        }
        return url
    }

    /// Whether a meeting's folder stays out of iCloud and computer backups
    /// of this iPhone: only once the Mac has filed its current revision
    /// (the Mac keeps it and shreds it after review, and a backup would
    /// keep it anyway) or shredded it. A meeting never sent (no project
    /// chosen), or edited since it was filed, stays in backups.
    static func excludedFromBackup(_ meeting: StoredMeeting) -> Bool {
        meeting.isFiled || meeting.shreddedAt != nil
    }

    static func folder(_ id: String) -> URL {
        let url = root.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func url(_ meeting: StoredMeeting, file: String?) -> URL? {
        guard let file else { return nil }
        return folder(meeting.id).appendingPathComponent(file)
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func save(_ meeting: StoredMeeting) throws {
        let data = try encoder().encode(meeting)
        var dir = folder(meeting.id)
        try data.write(
            to: dir.appendingPathComponent("meeting.json"),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        let exclude = excludedFromBackup(meeting)
        if (try? dir.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup != exclude {
            var values = URLResourceValues()
            values.isExcludedFromBackup = exclude
            try? dir.setResourceValues(values)
        }
    }

    static func loadAll() -> [StoredMeeting] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        return children.compactMap { folder in
            guard
                let data = try? Data(contentsOf: folder.appendingPathComponent("meeting.json")),
                let meeting = try? decoder().decode(StoredMeeting.self, from: data)
            else { return nil }
            return meeting
        }
        .sorted { $0.startedAt > $1.startedAt }
    }

    /// Deletes a meeting's raw files (audio, transcript copies, recognizer
    /// output), keeping only its meeting.json, which the caller rewrites as
    /// a stub.
    static func deleteRawFiles(_ id: String) {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(id, isDirectory: true)
        for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent != "meeting.json" {
            try? fm.removeItem(at: file)
        }
    }

    static func delete(_ id: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
    }

    // MARK: Voice profile

    static var profileURL: URL { root.appendingPathComponent("voice-profile.json") }

    static func loadProfile() -> MeetingVoiceProfile? {
        guard let data = try? Data(contentsOf: profileURL) else { return nil }
        return try? decoder().decode(MeetingVoiceProfile.self, from: data)
    }

    static func saveProfile(_ profile: MeetingVoiceProfile?) {
        guard let profile else {
            try? FileManager.default.removeItem(at: profileURL)
            return
        }
        if let data = try? encoder().encode(profile) {
            try? data.write(to: profileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }
}
