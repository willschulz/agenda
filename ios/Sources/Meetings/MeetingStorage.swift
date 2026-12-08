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

    static func == (lhs: StoredMeeting, rhs: StoredMeeting) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision && lhs.phase == rhs.phase
            && lhs.upload == rhs.upload && lhs.title == rhs.title
            && lhs.durationSeconds == rhs.durationSeconds
            && lhs.projectStableID == rhs.projectStableID
            && lhs.notes == rhs.notes && lhs.failure == rhs.failure
            && lhs.transcript == rhs.transcript
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    var displayTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled meeting" : title
    }

    var needsSending: Bool {
        phase == .ready && projectStableID != nil && upload.revisionSent < revision
    }

    var isFiled: Bool {
        upload.filedRevision >= revision && upload.filedRevision > 0
    }
}

/// Reads and writes meetings and the voice profile on disk.
enum MeetingFiles {
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Recordings are user content, but large; keep them out of the
        // device backup only if the user asks. Default: backed up.
        return url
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
        try data.write(
            to: folder(meeting.id).appendingPathComponent("meeting.json"),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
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

/// Repairs a WAV whose header wasn't finalized (the app was killed while
/// recording), so the audio up to that moment is still usable.
enum MeetingWAVRepair {
    /// Returns the recovered duration in seconds, or nil if the file isn't a
    /// PCM WAV it understands.
    @discardableResult
    static func repair(_ url: URL) -> Double? {
        guard
            let handle = try? FileHandle(forUpdating: url),
            let header = try? handle.read(upToCount: 4096),
            header.count >= 44,
            header.prefix(4) == Data("RIFF".utf8),
            header[8..<12] == Data("WAVE".utf8)
        else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        var offset = 12
        var byteRate: UInt32 = 0
        while offset + 8 <= header.count {
            let id = String(decoding: header[offset..<offset + 4], as: UTF8.self)
            let size = header[offset + 4..<offset + 8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            if id == "fmt ", offset + 20 <= header.count {
                byteRate = header[offset + 16..<offset + 20].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            }
            if id == "data" {
                let dataStart = UInt64(offset + 8)
                guard fileSize > dataStart else { return 0 }
                let dataSize = UInt32(clamping: fileSize - dataStart)
                let riffSize = UInt32(clamping: fileSize - 8)
                do {
                    try handle.seek(toOffset: 4)
                    try handle.write(contentsOf: withUnsafeBytes(of: riffSize.littleEndian) { Data($0) })
                    try handle.seek(toOffset: UInt64(offset + 4))
                    try handle.write(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })
                } catch {
                    return nil
                }
                return byteRate > 0 ? Double(dataSize) / Double(byteRate) : nil
            }
            offset += 8 + Int(size) + Int(size % 2)
        }
        return nil
    }
}
