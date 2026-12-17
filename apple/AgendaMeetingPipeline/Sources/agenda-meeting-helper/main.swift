import AgendaMeetingCore
import AgendaMeetingPipeline
import Foundation

// Agenda for Mac's meeting helper. The app records; this program turns a
// recording into a transcript with the same pipeline the iPhone uses, so
// the app itself never links the speech or speaker models.
//
//   agenda-meeting-helper status
//       {"speakerModels": true|false, "speechAnalyzer": true|false}
//   agenda-meeting-helper process <job.json>
//       Reads a MeetingHelperJob, prints MeetingHelperEvent JSON lines,
//       writes the transcript and artifacts to the job's paths.
//   agenda-meeting-helper enroll <clip> <name> <profile-out.json>
//       Makes a voice profile from a clip of one person talking.
//   agenda-meeting-helper combine <job.json>
//       Combines recordings of one meeting (MeetingCombineJob) into one
//       transcript, settling what it can from the recordings.
//
// The helper never downloads anything. Speaker separation runs only when
// the speaker models are already on this Mac (in Application Support/
// FluidAudio, where Agenda's tools put them); otherwise the transcript has
// one speaker and says why.

let output = FileHandle.standardOutput

func emit(_ event: MeetingHelperEvent) {
    guard var data = try? JSONEncoder().encode(event) else { return }
    data.append(0x0A)
    output.write(data)
}

func fail(_ message: String, code: Int32 = 1) -> Never {
    emit(MeetingHelperEvent(kind: "error", message: message))
    exit(code)
}

let noModelsMessage =
    "Speakers weren't separated: the speaker models aren't installed on this Mac, "
    + "and Agenda for Mac doesn't download them. A recording of the same meeting "
    + "from Agenda for iPhone can supply speaker labels."

/// Transcribes the microphone and this Mac's audio separately, measures
/// how late the microphone hears the speakers (for leaving out echoes) and
/// writes one transcript with the Mac's audio as remote speakers.
func processCall(
    job: MeetingHelperJob,
    request: MeetingProcessingRequest,
    systemURL: URL,
    artifactsURL: URL,
    progress: @escaping MeetingProcessor.Progress
) async {
    let processor = MeetingProcessor()
    var systemRequest = request
    systemRequest.audioURL = systemURL
    systemRequest.ownerProfile = nil
    let systemArtifactsURL = job.systemArtifactsPath.map { URL(fileURLWithPath: $0) }
        ?? artifactsURL.deletingLastPathComponent().appendingPathComponent("system-artifacts.json")
    func saved(_ url: URL) -> MeetingProcessingArtifacts? {
        guard job.reuseArtifacts, let data = try? Data(contentsOf: url) else { return nil }
        return try? MeetingCloudRecord.decoder().decode(MeetingProcessingArtifacts.self, from: data)
    }
    do {
        var local: MeetingProcessingArtifacts
        if let reused = saved(artifactsURL) {
            local = reused
        } else {
            local = try await processor.transcribe(request, progress: progress)
            try MeetingCloudRecord.encoder().encode(local).write(to: artifactsURL, options: .atomic)
        }
        var remote: MeetingProcessingArtifacts
        if let reused = saved(systemArtifactsURL) {
            remote = reused
        } else {
            remote = try await processor.transcribe(systemRequest) { stage, fraction in
                progress(stage == .transcribing ? .transcribingSystemAudio : stage, fraction)
            }
            try MeetingCloudRecord.encoder().encode(remote).write(to: systemArtifactsURL, options: .atomic)
        }

        // Speakers. One-on-one or just me: the microphone is the owner and
        // the Mac's audio one remote voice, so the models aren't needed. A
        // group: separate each stream if the models are on this Mac.
        let group = job.expectedSpeakers == nil
        let models = MeetingDiarizer.modelsLookInstalled()
        local.diarization = nil
        local.diarizationError = nil
        remote.diarization = nil
        remote.diarizationError = nil
        if group, models {
            local = await processor.separateSpeakers(request, artifacts: local, progress: progress)
            systemRequest.expectedSpeakers = nil
            remote = await processor.separateSpeakers(systemRequest, artifacts: remote, progress: progress)
        }
        try MeetingCloudRecord.encoder().encode(local).write(to: artifactsURL, options: .atomic)
        try MeetingCloudRecord.encoder().encode(remote).write(to: systemArtifactsURL, options: .atomic)

        // How much later the microphone hears the speakers than the Mac
        // plays them: the lag where the two loudness envelopes match. With
        // headphones they don't match, and nothing is echo anyway (chance
        // overlaps between unrelated speech score about 0.4).
        progress(.assembling, 0)
        var echoLag: Double?
        if let micLevels = try? MeetingAudioAligner.levels(fileURL: request.audioURL),
           let systemLevels = try? MeetingAudioAligner.levels(fileURL: systemURL),
           let offset = MeetingAudioAligner.offset(reference: micLevels, other: systemLevels, prior: 0.1, window: 1),
           offset.score >= 0.5, offset.seconds >= -0.2 {
            echoLag = offset.seconds
        }
        var (transcript, echoWords) = MeetingProcessor.assembleCall(
            request, local: local, remote: remote, echoLag: echoLag
        )
        if group, !models {
            transcript.warnings.append(
                "Voices on the call weren't told apart: the speaker models aren't installed on this Mac."
            )
        }
        if remote.words.isEmpty {
            transcript.warnings.append(
                "Nothing was heard in this Mac's audio. If a call was playing, check that Agenda is allowed "
                + "in System Settings → Privacy & Security → Screen & System Audio Recording."
            )
        }
        let markdown = MeetingMarkdown.render(transcript)
        try MeetingCloudRecord.encoder()
            .encode(MeetingCloudRecord.Payload(transcript: transcript, markdown: markdown))
            .write(to: URL(fileURLWithPath: job.outputPath), options: .atomic)
        let lag = echoLag.map { String(format: ", echo lag %.2f s", $0) } ?? ""
        emit(MeetingHelperEvent(
            kind: "done",
            message: "\(transcript.wordCount) words, \(transcript.speakers.count) speaker(s), "
                + "\(echoWords) echoed word(s) left out\(lag)"
        ))
    } catch {
        fail(error.localizedDescription)
    }
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    fail("usage: agenda-meeting-helper status | process <job.json> | enroll <clip> <name> <out.json>", code: 2)
}
arguments.removeFirst()

switch command {
case "status":
    let status: [String: Bool] = [
        "speakerModels": MeetingDiarizer.modelsLookInstalled(),
        "speechAnalyzer": MeetingSpeechTranscriber.usesSpeechAnalyzer,
    ]
    let data = try JSONSerialization.data(withJSONObject: status, options: [.sortedKeys])
    output.write(data + Data([0x0A]))

case "enroll":
    guard arguments.count == 3 else { fail("usage: enroll <clip> <name> <out.json>", code: 2) }
    guard MeetingDiarizer.modelsLookInstalled() else { fail(noModelsMessage) }
    do {
        let sample = try await MeetingDiarizer().voiceEmbedding(fileURL: URL(fileURLWithPath: arguments[0]))
        let profile = MeetingVoiceProfile(
            name: arguments[1],
            embedding: sample.embedding,
            speechSeconds: sample.speechSeconds,
            engine: MeetingDiarizer.engineName
        )
        try MeetingCloudRecord.encoder().encode(profile).write(to: URL(fileURLWithPath: arguments[2]), options: .atomic)
        emit(MeetingHelperEvent(kind: "done", message: String(format: "%.0f s of speech", sample.speechSeconds)))
    } catch {
        fail(error.localizedDescription)
    }

case "process":
    guard arguments.count == 1 else { fail("usage: process <job.json>", code: 2) }
    let job: MeetingHelperJob
    do {
        job = try MeetingCloudRecord.decoder().decode(
            MeetingHelperJob.self,
            from: Data(contentsOf: URL(fileURLWithPath: arguments[0]))
        )
    } catch {
        fail("couldn't read the job: \(error.localizedDescription)")
    }
    var request = MeetingProcessingRequest(
        meetingID: job.meetingID,
        audioURL: URL(fileURLWithPath: job.audioPath),
        title: job.title,
        startedAt: job.startedAt,
        durationSeconds: job.durationSeconds,
        projectStableID: job.projectStableID,
        projectName: job.projectName,
        attendees: job.attendees,
        expectedSpeakers: job.expectedSpeakers,
        ownerLabel: job.ownerLabel,
        ownerProfile: job.ownerProfile,
        bookmarks: job.bookmarks,
        notes: job.notes,
        locale: Locale(identifier: job.localeIdentifier)
    )
    request.sessionID = job.sessionID
    request.recordedOn = "mac"
    let processor = MeetingProcessor()
    let progress: MeetingProcessor.Progress = { stage, fraction in
        emit(MeetingHelperEvent(kind: "progress", stage: stage.rawValue, fraction: fraction))
    }
    let artifactsURL = URL(fileURLWithPath: job.artifactsPath)
    // A call: this Mac's own audio was recorded beside the microphone.
    if let systemPath = job.systemAudioPath, FileManager.default.fileExists(atPath: systemPath) {
        await processCall(
            job: job, request: request, systemURL: URL(fileURLWithPath: systemPath),
            artifactsURL: artifactsURL, progress: progress
        )
        break
    }
    do {
        var artifacts: MeetingProcessingArtifacts
        if job.reuseArtifacts,
           let data = try? Data(contentsOf: artifactsURL),
           let saved = try? MeetingCloudRecord.decoder().decode(MeetingProcessingArtifacts.self, from: data) {
            artifacts = saved
        } else {
            artifacts = try await processor.transcribe(request, progress: progress)
            // Save the words before speaker separation, so a failure there
            // never costs the transcription.
            try MeetingCloudRecord.encoder().encode(artifacts).write(to: artifactsURL, options: .atomic)
        }
        if job.expectedSpeakers == 1 {
            // Just me: nobody to separate (the processor labels it all the
            // owner's once it knows the mode).
            artifacts.diarization = nil
            artifacts.diarizationError = nil
        } else if MeetingDiarizer.modelsLookInstalled() {
            artifacts = await processor.separateSpeakers(request, artifacts: artifacts, progress: progress)
        } else {
            artifacts.diarization = nil
            artifacts.diarizationError = nil
        }
        try MeetingCloudRecord.encoder().encode(artifacts).write(to: artifactsURL, options: .atomic)

        progress(.assembling, 0)
        var transcript = MeetingProcessor.assemble(request, artifacts: artifacts)
        if job.expectedSpeakers != 1, artifacts.diarization == nil, artifacts.diarizationError == nil {
            transcript.warnings.append(noModelsMessage)
        }
        let markdown = MeetingMarkdown.render(transcript)
        try MeetingCloudRecord.encoder()
            .encode(MeetingCloudRecord.Payload(transcript: transcript, markdown: markdown))
            .write(to: URL(fileURLWithPath: job.outputPath), options: .atomic)
        emit(MeetingHelperEvent(kind: "done", message: "\(transcript.wordCount) words, \(transcript.speakers.count) speaker(s)"))
    } catch {
        fail(error.localizedDescription)
    }

case "combine":
    // Several recordings of one meeting -> one combined transcript, with
    // what the recordings couldn't settle marked as open questions.
    guard arguments.count == 1 else { fail("usage: combine <job.json>", code: 2) }
    do {
        let job = try MeetingCloudRecord.decoder().decode(
            MeetingCombineJob.self,
            from: Data(contentsOf: URL(fileURLWithPath: arguments[0]))
        )
        guard job.recordings.count >= 2 else { fail("combine needs at least two recordings") }
        emit(MeetingHelperEvent(kind: "progress", stage: "Lining up recordings", fraction: 0))
        let loaded = try MeetingCombineLoader.load(job)
        emit(MeetingHelperEvent(kind: "progress", stage: "Comparing transcripts", fraction: 0.5))
        var combined = MeetingCombiner.combine(
            loaded.inputs, title: job.title, offsets: loaded.offsets, offsetSources: loaded.offsetSources
        )
        combined.warnings = loaded.warnings + combined.warnings
        try MeetingCloudRecord.encoder().encode(combined).write(to: URL(fileURLWithPath: job.outputPath), options: .atomic)
        try MeetingCombinedMarkdown.render(combined).write(
            to: URL(fileURLWithPath: job.markdownPath), atomically: true, encoding: .utf8
        )
        emit(MeetingHelperEvent(
            kind: "done",
            message: "\(combined.passages.count) disagreement(s), \(combined.openPassages.count) open"
        ))
    } catch {
        fail(error.localizedDescription)
    }

default:
    fail("unknown command \(command)", code: 2)
}
