import Foundation

/// One recognized word (or token) with its place in the recording.
///
/// `text` keeps the recognizer's own spacing (" hello"), so joining words is
/// plain concatenation and never invents or drops spaces around punctuation.
public struct MeetingWord: Codable, Hashable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = max(start, end)
    }
}

/// A stretch of audio the diarizer attributed to one speaker cluster.
public struct MeetingSpeakerSegment: Codable, Hashable, Sendable {
    public var speakerKey: String
    public var start: Double
    public var end: Double

    public init(speakerKey: String, start: Double, end: Double) {
        self.speakerKey = speakerKey
        self.start = start
        self.end = max(start, end)
    }

    public var duration: Double { end - start }
}

/// What the diarizer found: segments plus one voice embedding per cluster.
public struct MeetingDiarization: Codable, Hashable, Sendable {
    public var segments: [MeetingSpeakerSegment]
    public var clusterEmbeddings: [String: [Float]]
    public var engine: String

    public init(
        segments: [MeetingSpeakerSegment],
        clusterEmbeddings: [String: [Float]],
        engine: String
    ) {
        self.segments = segments
        self.clusterEmbeddings = clusterEmbeddings
        self.engine = engine
    }

    /// Seconds of speech per cluster.
    public var speakingSeconds: [String: Double] {
        segments.reduce(into: [:]) { totals, segment in
            totals[segment.speakerKey, default: 0] += segment.duration
        }
    }
}

/// A person in the transcript. `key` is stable across relabelling; `label`
/// is what the transcript shows and what the user can rename.
public struct MeetingSpeaker: Codable, Hashable, Sendable, Identifiable {
    public var key: String
    public var label: String
    public var isOwner: Bool
    /// Cosine similarity to the owner's voice profile, when one exists.
    public var ownerSimilarity: Double?
    public var speakingSeconds: Double
    /// How the label was chosen: "voice-profile", "attendee-list",
    /// "default", "user", or "just-me" (a recording with nobody else).
    public var labelSource: String

    public var id: String { key }

    public init(
        key: String,
        label: String,
        isOwner: Bool = false,
        ownerSimilarity: Double? = nil,
        speakingSeconds: Double = 0,
        labelSource: String = "default"
    ) {
        self.key = key
        self.label = label
        self.isOwner = isOwner
        self.ownerSimilarity = ownerSimilarity
        self.speakingSeconds = speakingSeconds
        self.labelSource = labelSource
    }
}

/// A run of consecutive speech by one speaker.
public struct MeetingTurn: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var speakerKey: String
    public var start: Double
    public var end: Double
    public var text: String
    /// True when the user moved this turn to a different speaker by hand.
    public var speakerEdited: Bool

    public init(
        id: String = UUID().uuidString,
        speakerKey: String,
        start: Double,
        end: Double,
        text: String,
        speakerEdited: Bool = false
    ) {
        self.id = id
        self.speakerKey = speakerKey
        self.start = start
        self.end = end
        self.text = text
        self.speakerEdited = speakerEdited
    }
}

/// A moment the user flagged while recording.
public struct MeetingBookmark: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var time: Double
    public var label: String

    public init(id: String = UUID().uuidString, time: Double, label: String = "") {
        self.id = id
        self.time = time
        self.label = label
    }
}

/// Which tools produced the transcript, recorded so a reader can judge it.
public struct MeetingEngineInfo: Codable, Hashable, Sendable {
    public var transcription: String
    public var diarization: String?
    public var locale: String
    public var processedAt: Date?

    public init(
        transcription: String,
        diarization: String? = nil,
        locale: String,
        processedAt: Date? = nil
    ) {
        self.transcription = transcription
        self.diarization = diarization
        self.locale = locale
        self.processedAt = processedAt
    }
}

/// The finished, shareable meeting transcript.
public struct MeetingTranscript: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var meetingID: String
    public var title: String
    public var startedAt: Date
    public var durationSeconds: Double
    public var projectStableID: String?
    /// Further projects the meeting is about, after `projectStableID`
    /// (which stays the first, for Macs that know only one). `projectName`
    /// then names them all.
    public var moreProjectStableIDs: [String]?
    public var projectName: String?
    public var attendees: [String]
    public var speakers: [MeetingSpeaker]
    public var turns: [MeetingTurn]
    public var bookmarks: [MeetingBookmark]
    public var notes: String
    public var engine: MeetingEngineInfo
    /// Problems the reader should know about (e.g. "speaker separation
    /// unavailable"), shown at the top of the Markdown.
    public var warnings: [String]
    /// Shared by recordings of one meeting made on several devices (one
    /// device started it, the others joined). Nil for a lone recording.
    public var sessionID: String?
    /// "iphone" or "mac": which kind of device made this recording;
    /// "shared" for a transcript another person shared in a shared meeting.
    public var recordedOn: String?
    /// For `recordedOn == "shared"`: the name of the person who shared it.
    /// The Mac labels the recording with it ("Blake's recording"), never
    /// with a device type. Nil otherwise.
    public var sharedBy: String?
    /// "sensitive" when this recording belongs to a shared meeting marked
    /// Sensitive (by its host, or by someone who joined asking for it): the
    /// Mac marks the meeting sensitive when it's filed. Nil otherwise.
    public var sharedSensitivity: String?
    /// The owner's own mark (iPhone Labs switch Sensitive meetings,
    /// docs/features/sensitive_meetings.md): true when they marked this
    /// meeting sensitive on the device, false when they unmarked it there
    /// after marking it, nil when they never did either. The Mac applies a
    /// change (nil or false to true marks it, true to false unmarks it) as
    /// if it had been made on the Mac. Older Macs ignore it.
    public var sensitive: Bool?
    /// The recognizer's words with their exact times, as recognized (turns
    /// may since have been edited). Lets the Mac line this recording up
    /// word by word with others of the same meeting. Nil in transcripts
    /// made before it was kept.
    public var words: [MeetingWord]?

    public init(
        meetingID: String,
        title: String,
        startedAt: Date,
        durationSeconds: Double,
        projectStableID: String? = nil,
        projectName: String? = nil,
        attendees: [String] = [],
        speakers: [MeetingSpeaker] = [],
        turns: [MeetingTurn] = [],
        bookmarks: [MeetingBookmark] = [],
        notes: String = "",
        engine: MeetingEngineInfo,
        warnings: [String] = [],
        sessionID: String? = nil,
        recordedOn: String? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.meetingID = meetingID
        self.title = title
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.projectStableID = projectStableID
        self.projectName = projectName
        self.attendees = attendees
        self.speakers = speakers
        self.turns = turns
        self.bookmarks = bookmarks
        self.notes = notes
        self.engine = engine
        self.warnings = warnings
        self.sessionID = sessionID
        self.recordedOn = recordedOn
    }

    public func speaker(_ key: String) -> MeetingSpeaker? {
        speakers.first { $0.key == key }
    }

    public var wordCount: Int {
        turns.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
    }

    /// Recomputes each speaker's talk time from the current turns, so
    /// hand edits show up in the summary.
    public mutating func refreshSpeakingSeconds() {
        var totals: [String: Double] = [:]
        for turn in turns {
            totals[turn.speakerKey, default: 0] += max(0, turn.end - turn.start)
        }
        for index in speakers.indices {
            speakers[index].speakingSeconds = totals[speakers[index].key] ?? 0
        }
    }

    /// Moves every turn of `from` to `into` and drops `from`.
    public mutating func mergeSpeaker(_ from: String, into: String) {
        guard from != into, speaker(into) != nil else { return }
        for index in turns.indices where turns[index].speakerKey == from {
            turns[index].speakerKey = into
        }
        speakers.removeAll { $0.key == from }
        turns = MeetingAligner.mergeAdjacentTurns(turns)
        refreshSpeakingSeconds()
    }

    /// Swaps the labels (and owner flag) of two speakers: the usual fix when
    /// the automatic owner match picked the wrong voice.
    public mutating func swapSpeakerLabels(_ a: String, _ b: String) {
        guard
            let ia = speakers.firstIndex(where: { $0.key == a }),
            let ib = speakers.firstIndex(where: { $0.key == b })
        else { return }
        let labelA = speakers[ia].label
        let ownerA = speakers[ia].isOwner
        speakers[ia].label = speakers[ib].label
        speakers[ia].isOwner = speakers[ib].isOwner
        speakers[ia].labelSource = "user"
        speakers[ib].label = labelA
        speakers[ib].isOwner = ownerA
        speakers[ib].labelSource = "user"
    }

    /// Marks `key` as the owner (and nobody else).
    public mutating func setOwner(_ key: String, ownerLabel: String) {
        for index in speakers.indices {
            if speakers[index].key == key {
                speakers[index].isOwner = true
                speakers[index].label = ownerLabel
                speakers[index].labelSource = "user"
            } else if speakers[index].isOwner {
                speakers[index].isOwner = false
                if speakers[index].label == ownerLabel {
                    speakers[index].label = MeetingSpeakerLabeler.defaultLabel(
                        for: speakers[index].key,
                        among: speakers.map(\.key)
                    )
                }
                speakers[index].labelSource = "user"
            }
        }
    }

    /// Adds a new, empty speaker (for turns the diarizer merged wrongly)
    /// and returns its key.
    @discardableResult
    public mutating func addSpeaker(label: String) -> String {
        var number = speakers.count + 1
        var key = "manual-\(number)"
        while speaker(key) != nil {
            number += 1
            key = "manual-\(number)"
        }
        speakers.append(
            MeetingSpeaker(key: key, label: label, labelSource: "user")
        )
        return key
    }

    /// Reassigns one turn to another speaker.
    public mutating func reassignTurn(_ turnID: String, to speakerKey: String) {
        guard
            speaker(speakerKey) != nil,
            let index = turns.firstIndex(where: { $0.id == turnID })
        else { return }
        turns[index].speakerKey = speakerKey
        turns[index].speakerEdited = true
        refreshSpeakingSeconds()
    }
}
