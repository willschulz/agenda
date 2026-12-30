import AgendaMeetingCore
import Foundation

/// What to do with a recording, gathered from the UI.
public struct MeetingProcessingRequest: Sendable {
    public var meetingID: String
    public var audioURL: URL
    public var title: String
    public var startedAt: Date
    public var durationSeconds: Double
    public var projectStableID: String?
    public var projectName: String?
    public var attendees: [String]
    /// 1 for a recording with nobody else ("Just me": dictation, notes to
    /// self), 2 for a one-on-one; nil to let clustering decide.
    public var expectedSpeakers: Int?

    /// Just me: no diarization, and every word is the owner's.
    public var isOwnerOnly: Bool { expectedSpeakers == 1 }
    public var ownerLabel: String
    public var ownerProfile: MeetingVoiceProfile?
    public var bookmarks: [MeetingBookmark]
    public var notes: String
    public var locale: Locale
    public var twoSpeakerRefinement: TwoSpeakerRefinement
    /// Testing: skip SpeechAnalyzer even where it's available.
    public var forceLegacyRecognizer = false
    /// Recordings of one meeting on several devices share this.
    public var sessionID: String?
    /// "iphone" or "mac".
    public var recordedOn: String?

    public init(
        meetingID: String,
        audioURL: URL,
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
        locale: Locale = Locale(identifier: "en_US"),
        twoSpeakerRefinement: TwoSpeakerRefinement = .auto
    ) {
        self.meetingID = meetingID
        self.audioURL = audioURL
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
        self.locale = locale
        self.twoSpeakerRefinement = twoSpeakerRefinement
    }
}

/// When to re-split a two-person meeting with the owner's voice profile.
public enum TwoSpeakerRefinement: String, Codable, Sendable, CaseIterable {
    /// Only when clustering didn't separate two voices.
    case auto
    case always
    case never
}

/// Intermediate results, kept so speakers can be re-run (say, with a
/// different speaker count or a new voice profile) without transcribing
/// again.
public struct MeetingProcessingArtifacts: Codable, Sendable {
    public var words: [MeetingWord]
    public var transcriptionEngine: String
    public var locale: String
    public var diarization: MeetingDiarization?
    public var diarizationError: String?

    public init(
        words: [MeetingWord],
        transcriptionEngine: String,
        locale: String,
        diarization: MeetingDiarization? = nil,
        diarizationError: String? = nil
    ) {
        self.words = words
        self.transcriptionEngine = transcriptionEngine
        self.locale = locale
        self.diarization = diarization
        self.diarizationError = diarizationError
    }
}

public enum MeetingProcessingStage: String, Sendable {
    case preparingSpeech = "Preparing speech model"
    case transcribing = "Transcribing"
    case transcribingSystemAudio = "Transcribing this Mac's audio"
    case preparingSpeakers = "Preparing speaker models"
    case separatingSpeakers = "Separating speakers"
    case assembling = "Assembling transcript"
}

/// Runs transcription and diarization and puts the transcript together.
public struct MeetingProcessor: Sendable {
    public typealias Progress = @Sendable (MeetingProcessingStage, Double) -> Void

    public let diarizer: MeetingDiarizer

    public init(diarizer: MeetingDiarizer = MeetingDiarizer()) {
        self.diarizer = diarizer
    }

    /// Words from the audio. Throws if speech recognition fails: without
    /// words there's no transcript.
    public func transcribe(
        _ request: MeetingProcessingRequest,
        progress: Progress? = nil
    ) async throws -> MeetingProcessingArtifacts {
        var terms = request.attendees
        if let project = request.projectName { terms.append(project) }
        terms.append(request.ownerLabel)
        let transcriber = MeetingSpeechTranscriber(
            locale: request.locale,
            contextualStrings: terms,
            forceLegacyRecognizer: request.forceLegacyRecognizer
        )
        progress?(.preparingSpeech, 0)
        try await transcriber.prepareAssets { fraction in
            progress?(.preparingSpeech, fraction)
        }
        progress?(.transcribing, 0)
        let output = try await transcriber.transcribe(fileURL: request.audioURL) { fraction in
            progress?(.transcribing, fraction)
        }
        return MeetingProcessingArtifacts(
            words: output.words,
            transcriptionEngine: output.engine,
            locale: output.locale
        )
    }

    /// Adds diarization to `artifacts`. Never throws: a failure is recorded
    /// in `diarizationError` and the transcript falls back to one speaker.
    public func separateSpeakers(
        _ request: MeetingProcessingRequest,
        artifacts: MeetingProcessingArtifacts,
        progress: Progress? = nil
    ) async -> MeetingProcessingArtifacts {
        var artifacts = artifacts
        if request.isOwnerOnly {
            // Nobody else to find. Skipping the models also saves time and
            // battery; switching to one-on-one or group later runs them.
            artifacts.diarization = nil
            artifacts.diarizationError = nil
            return artifacts
        }
        progress?(.preparingSpeakers, 0)
        do {
            try await diarizer.prepare()
            progress?(.separatingSpeakers, 0)
            artifacts.diarization = try await diarizer.diarize(
                fileURL: request.audioURL,
                expectedSpeakers: request.expectedSpeakers
            ) { fraction in
                progress?(.separatingSpeakers, fraction)
            }
            artifacts.diarizationError = nil
            if request.expectedSpeakers == 2,
               let profile = request.ownerProfile,
               let clustered = artifacts.diarization,
               request.twoSpeakerRefinement == .always
                || (request.twoSpeakerRefinement == .auto
                    && MeetingDiarizer.needsTwoSpeakerRefinement(clustered)) {
                if let refined = try? await diarizer.refineTwoSpeakers(
                    fileURL: request.audioURL,
                    diarization: clustered,
                    ownerProfile: profile
                ) {
                    artifacts.diarization = refined
                }
            }
            // Short turns the diarizer folded into a neighbour's segment:
            // re-check each sentence by its own voice.
            if let diarization = artifacts.diarization, !artifacts.words.isEmpty,
               let rechecked = try? await diarizer.recheckSentences(
                   fileURL: request.audioURL,
                   words: artifacts.words,
                   diarization: diarization
               ) {
                artifacts.diarization = rechecked.diarization
            }
        } catch {
            artifacts.diarization = nil
            artifacts.diarizationError = error.localizedDescription
        }
        return artifacts
    }

    /// Builds the transcript from saved artifacts. Pure and fast: the UI
    /// calls it again whenever speaker settings change.
    public static func assemble(
        _ request: MeetingProcessingRequest,
        artifacts: MeetingProcessingArtifacts,
        processedAt: Date = Date()
    ) -> MeetingTranscript {
        var warnings: [String] = []
        var speakers: [MeetingSpeaker]
        let turns: [MeetingTurn]
        var diarizationEngine = artifacts.diarization?.engine
        if request.isOwnerOnly {
            let solo = MeetingSpeakerLabeler.ownerOnly(words: artifacts.words, ownerLabel: request.ownerLabel)
            speakers = solo.speakers
            turns = solo.turns
            diarizationEngine = "none (just me)"
        } else if let diarization = artifacts.diarization, !diarization.segments.isEmpty {
            let labelled = MeetingSpeakerLabeler.label(
                diarization: diarization,
                ownerProfile: request.ownerProfile,
                ownerLabel: request.ownerLabel,
                attendees: request.attendees
            )
            speakers = labelled.speakers
            if let note = labelled.ownerNote { warnings.append(note) }
            turns = MeetingAligner.turns(words: artifacts.words, segments: diarization.segments)
            let used = Set(turns.map(\.speakerKey))
            if used.contains(MeetingAligner.unknownSpeakerKey) {
                speakers.append(MeetingSpeaker(key: MeetingAligner.unknownSpeakerKey, label: "Unknown speaker"))
            }
            if let expected = request.expectedSpeakers, speakers.count < expected {
                warnings.append("Only \(speakers.count) voice(s) were found, though \(expected) were expected.")
            }
        } else {
            if let error = artifacts.diarizationError {
                warnings.append("Speakers weren't separated: \(error)")
            } else if artifacts.diarization != nil {
                warnings.append("No speech segments were found for speaker separation.")
            }
            speakers = [MeetingSpeaker(key: MeetingAligner.unknownSpeakerKey, label: "Unknown speaker")]
            turns = MeetingAligner.turns(words: artifacts.words, segments: [])
        }
        if artifacts.words.isEmpty {
            warnings.append("No speech was recognized in the recording.")
        }

        var transcript = MeetingTranscript(
            meetingID: request.meetingID,
            title: request.title,
            startedAt: request.startedAt,
            durationSeconds: request.durationSeconds,
            projectStableID: request.projectStableID,
            projectName: request.projectName,
            attendees: request.attendees,
            speakers: speakers,
            turns: turns,
            bookmarks: request.bookmarks,
            notes: request.notes,
            engine: MeetingEngineInfo(
                transcription: artifacts.transcriptionEngine,
                diarization: diarizationEngine,
                locale: artifacts.locale,
                processedAt: processedAt
            ),
            warnings: warnings,
            sessionID: request.sessionID,
            recordedOn: request.recordedOn
        )
        transcript.words = artifacts.words
        // Drop speakers the alignment gave no words (they spoke only in
        // stretches the recognizer heard as silence).
        let used = Set(transcript.turns.map(\.speakerKey))
        transcript.speakers.removeAll { !used.contains($0.key) && !$0.isOwner }
        transcript.refreshSpeakingSeconds()
        return transcript
    }

    /// A call recorded as two streams on one timeline: the microphone
    /// (`local`: the owner, and anyone in the room) and this Mac's own
    /// audio output (`remote`: the far end of the call). Words the
    /// microphone only heard because the call played on the speakers are
    /// left out (`echoLag`: how much later the microphone hears them, if
    /// measured). Without speaker separation on the microphone, all of its
    /// words are the owner's; the Mac's audio is always remote speakers.
    /// Pure and fast, like `assemble`.
    public static func assembleCall(
        _ request: MeetingProcessingRequest,
        local: MeetingProcessingArtifacts,
        remote: MeetingProcessingArtifacts,
        echoLag: Double? = nil,
        processedAt: Date = Date()
    ) -> (transcript: MeetingTranscript, echoWords: Int) {
        let echo = MeetingCallAudio.echoMask(mic: local.words, system: remote.words, lag: echoLag ?? 0)
        var localArtifacts = local
        localArtifacts.words = zip(local.words, echo).filter { !$0.1 }.map(\.0)
        var localRequest = request
        if localArtifacts.diarization?.segments.isEmpty ?? true {
            localArtifacts.diarization = nil
            localArtifacts.diarizationError = nil
            localRequest.expectedSpeakers = 1
        } else {
            // The attendees are mostly on the far end of the call: handing
            // their names to voices in the room would be a guess.
            localRequest.attendees = []
        }
        var remoteRequest = request
        remoteRequest.ownerProfile = nil
        // Never "just me": nobody on the far end is the owner.
        remoteRequest.expectedSpeakers = nil
        var remoteArtifacts = remote
        if remoteArtifacts.diarization?.segments.isEmpty ?? true {
            remoteArtifacts.diarization = nil
        }
        let localTranscript = assemble(localRequest, artifacts: localArtifacts, processedAt: processedAt)
        let remoteTranscript = assemble(remoteRequest, artifacts: remoteArtifacts, processedAt: processedAt)
        var merged = MeetingCallAudio.merge(
            local: localTranscript,
            remote: remoteTranscript,
            attendees: request.attendees,
            oneOnOne: request.expectedSpeakers == 2
        )
        merged.attendees = request.attendees
        let noSpeech = "No speech was recognized in the recording."
        merged.warnings.removeAll { $0 == noSpeech }
        if merged.turns.isEmpty { merged.warnings.append(noSpeech) }
        return (merged, echo.filter { $0 }.count)
    }
}

