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
        sessionID: String? = nil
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
