import Foundation

/// What Agenda for Mac asks its meeting helper to do with a recording.
///
/// The Mac app records, but it doesn't link the speech and speaker models:
/// those live in the `agenda-meeting-helper` program bundled beside it
/// (built from AgendaMeetingPipeline), which reads this job as JSON, prints
/// progress as JSON lines, and writes the transcript and the intermediate
/// results to the paths named here.
public struct MeetingHelperJob: Codable, Sendable, Equatable {
    public var meetingID: String
    public var audioPath: String
    public var title: String
    public var startedAt: Date
    public var durationSeconds: Double
    public var projectStableID: String?
    public var projectName: String?
    public var attendees: [String]
    /// 1 = just me, 2 = one-on-one, nil = let clustering decide.
    public var expectedSpeakers: Int?
    public var ownerLabel: String
    public var ownerProfile: MeetingVoiceProfile?
    public var bookmarks: [MeetingBookmark]
    public var notes: String
    public var localeIdentifier: String
    /// Where to write `MeetingCloudRecord.Payload` (transcript + Markdown).
    public var outputPath: String
    /// Where to write the words and diarization, kept so speakers can be
    /// redone and so recordings of one meeting can be compared later.
    public var artifactsPath: String
    /// Reuse saved words instead of transcribing again (speaker redo).
    public var reuseArtifacts: Bool
    /// Shared with recordings of the same meeting on other devices.
    public var sessionID: String?
    /// This Mac's own audio output (the far end of a call), recorded
    /// beside the microphone on the same timeline. Nil: microphone only.
    public var systemAudioPath: String?
    /// Where to keep the words recognized in `systemAudioPath`.
    public var systemArtifactsPath: String?

    public init(
        meetingID: String,
        audioPath: String,
        title: String,
        startedAt: Date,
        durationSeconds: Double,
        projectStableID: String? = nil,
        projectName: String? = nil,
        attendees: [String] = [],
        expectedSpeakers: Int? = nil,
        ownerLabel: String = "Me",
        ownerProfile: MeetingVoiceProfile? = nil,
        bookmarks: [MeetingBookmark] = [],
        notes: String = "",
        localeIdentifier: String = "en_US",
        outputPath: String,
        artifactsPath: String,
        reuseArtifacts: Bool = false,
        sessionID: String? = nil,
        systemAudioPath: String? = nil,
        systemArtifactsPath: String? = nil
    ) {
        self.meetingID = meetingID
        self.audioPath = audioPath
        self.title = title
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.projectStableID = projectStableID
        self.projectName = projectName
        self.attendees = attendees
        self.expectedSpeakers = expectedSpeakers
        self.ownerLabel = ownerLabel
        self.ownerProfile = ownerProfile
        self.bookmarks = bookmarks
        self.notes = notes
        self.localeIdentifier = localeIdentifier
        self.outputPath = outputPath
        self.artifactsPath = artifactsPath
        self.reuseArtifacts = reuseArtifacts
        self.sessionID = sessionID
        self.systemAudioPath = systemAudioPath
        self.systemArtifactsPath = systemArtifactsPath
    }
}

/// One line the helper prints while it works.
public struct MeetingHelperEvent: Codable, Sendable, Equatable {
    /// "progress", "done" or "error".
    public var kind: String
    public var stage: String?
    public var fraction: Double?
    public var message: String?

    public init(kind: String, stage: String? = nil, fraction: Double? = nil, message: String? = nil) {
        self.kind = kind
        self.stage = stage
        self.fraction = fraction
        self.message = message
    }
}

/// What `agenda-meeting-helper combine` reads: the recordings of one
/// meeting, as filed (written by Agenda's local server).
public struct MeetingCombineJob: Codable, Sendable {
    public struct Recording: Codable, Sendable {
        public var recordingID: String
        /// "iPhone", "Mac", ...
        public var device: String
        /// The filed `meeting.json` (or a payload holding `transcript`).
        public var transcriptPath: String
        /// `artifacts.json` with the recognizer's word timings, if kept.
        public var artifactsPath: String?
        public var audioPath: String?

        public init(recordingID: String, device: String, transcriptPath: String, artifactsPath: String? = nil, audioPath: String? = nil) {
            self.recordingID = recordingID
            self.device = device
            self.transcriptPath = transcriptPath
            self.artifactsPath = artifactsPath
            self.audioPath = audioPath
        }
    }

    public var title: String
    public var recordings: [Recording]
    /// Where to write `MeetingCombined` (JSON) and its Markdown.
    public var outputPath: String
    public var markdownPath: String

    public init(title: String, recordings: [Recording], outputPath: String, markdownPath: String) {
        self.title = title
        self.recordings = recordings
        self.outputPath = outputPath
        self.markdownPath = markdownPath
    }
}
