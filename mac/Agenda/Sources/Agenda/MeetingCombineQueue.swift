import AgendaMeetingCore
import Foundation

/// Combines recordings of the same meeting made on several devices.
///
/// Agenda's local server knows which filed recordings belong together (they
/// share a recording session, or overlap in time) and which groups have no
/// up-to-date combined transcript. This asks it, runs the meeting helper's
/// `combine` on each such group, and stores the result. It runs when Agenda
/// starts, after the Mac files a recording, and every few minutes (to catch
/// recordings arriving from the iPhone).
///
/// First it transcribes dropped recordings that came without a transcript
/// (a Zoom local recording is audio and video, no captions), so they can
/// join the combining as one more recording of the meeting.
@MainActor
final class MeetingCombineQueue {
    static let checkInterval: TimeInterval = 5 * 60

    private var localAPI: URL?
    private var running = false
    private var again = false
    private var timer: Timer?
    /// Groups whose combine failed, by key, with the stamp that failed: not
    /// retried until a recording in the group changes.
    private var failed: [String: String] = [:]
    /// Dropped recordings whose transcription failed, by meeting id, with
    /// the audio size that failed: not retried until the file changes.
    private var failedTranscriptions: [Int: Int] = [:]
    /// The owner's name and voice profile, for labelling a transcribed drop.
    private var owner: () -> (name: String, profile: MeetingVoiceProfile?) = { ("Me", nil) }
    /// Shown while a drop is transcribing ("Transcribing 40%").
    var onProgress: ((String?) -> Void)?

    func configure(localAPI: URL, owner: @escaping () -> (name: String, profile: MeetingVoiceProfile?)) {
        self.localAPI = localAPI
        self.owner = owner
        guard MeetingHelperRunner.isSupported, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
        check()
    }

    func check() {
        guard MeetingHelperRunner.isSupported, localAPI != nil else { return }
        guard !running else {
            again = true
            return
        }
        running = true
        Task {
            repeat {
                again = false
                await runPending()
            } while again
            running = false
        }
    }

    private struct Pending: Decodable {
        struct Group: Decodable {
            struct Recording: Decodable {
                var recording_id: String
                var device: String
                var meeting_json: String
                var audio: String?
            }

            var key: String
            var title: String
            var stamp: String
            var recordings: [Recording]
        }

        var groups: [Group]
    }

    private struct PendingTranscription: Decodable {
        var meeting_id: Int
        var recording_id: String
        var title: String
        var started_at: String
        var audio: String
        var audio_size: Int
        var attendees: [String]
        var project_name: String?
        /// Sent by Agenda for Android: 1 just me, 2 one-on-one; nil (and
        /// always for a drop) lets clustering count the voices.
        var expected_speakers: Int?
        /// The phone's measured length; 0 for a drop.
        var duration_seconds: Double?
    }

    private func transcribePending(localAPI: URL) async {
        let url = localAPI.appendingPathComponent("api/meeting-transcriptions/pending")
        struct Response: Decodable { var meetings: [PendingTranscription] }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let pending = try? JSONDecoder().decode(Response.self, from: data)
        else { return }
        for item in pending.meetings where failedTranscriptions[item.meeting_id] != item.audio_size {
            do {
                try await transcribe(item, localAPI: localAPI)
                failedTranscriptions[item.meeting_id] = nil
            } catch {
                failedTranscriptions[item.meeting_id] = item.audio_size
                NSLog("Agenda meetings: couldn't transcribe dropped meeting %d: %@", item.meeting_id, error.localizedDescription)
            }
        }
        onProgress?(nil)
    }

    private func transcribe(_ item: PendingTranscription, localAPI: URL) async throws {
        let id = item.recording_id
        let artifacts = MacRecordingStore.artifactsURL(id)
        let dates = ISO8601DateFormatter()
        let started = dates.date(from: item.started_at)
            ?? { dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return dates.date(from: item.started_at) }()
            ?? Date()
        let (ownerName, profile) = owner()
        let job = MeetingHelperJob(
            meetingID: id,
            audioPath: item.audio,
            title: item.title,
            startedAt: started,
            durationSeconds: item.duration_seconds ?? 0,
            projectName: item.project_name,
            attendees: item.attendees,
            // One other named person: a one-on-one. Otherwise let
            // clustering count the voices.
            expectedSpeakers: item.expected_speakers ?? (item.attendees.count == 1 ? 2 : nil),
            ownerLabel: ownerName.isEmpty ? "Me" : ownerName,
            ownerProfile: profile,
            localeIdentifier: Locale.current.identifier,
            outputPath: MacRecordingStore.payloadURL(id).path,
            artifactsPath: artifacts.path,
            // Kept words (from a run whose filing failed) needn't be redone.
            reuseArtifacts: FileManager.default.fileExists(atPath: artifacts.path)
        )
        try MeetingCloudRecord.encoder().encode(job).write(to: MacRecordingStore.jobURL(id), options: .atomic)
        let title = item.title
        try await MeetingHelperRunner.run(["process", MacRecordingStore.jobURL(id).path]) { event in
            guard event.kind == "progress", let stage = event.stage else { return }
            let percent = Int(((event.fraction ?? 0) * 100).rounded())
            Task { @MainActor [weak self] in
                self?.onProgress?("\(title): \(stage)" + (percent > 0 ? " \(percent)%" : ""))
            }
        }
        let payload = try JSONSerialization.jsonObject(with: Data(contentsOf: MacRecordingStore.payloadURL(id)))
        guard let payload = payload as? [String: Any], let transcript = payload["transcript"] else {
            throw MeetingHelperRunner.Failure(message: "The meeting helper wrote no transcript.")
        }
        let body: [String: Any] = ["transcript": transcript, "markdown": payload["markdown"] ?? ""]
        var request = URLRequest(url: localAPI.appendingPathComponent("api/meeting-transcriptions/\(item.meeting_id)"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // 409: removed, or transcribed some other way meanwhile.
        guard status == 200 || status == 409 else {
            throw MeetingHelperRunner.Failure(message: "Agenda's server answered \(status).")
        }
    }

    private func runPending() async {
        guard let localAPI else { return }
        await transcribePending(localAPI: localAPI)
        let url = localAPI.appendingPathComponent("api/meeting-combines/pending")
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let pending = try? JSONDecoder().decode(Pending.self, from: data)
        else { return }
        for group in pending.groups where failed[group.key] != group.stamp {
            do {
                try await combine(group, localAPI: localAPI)
                failed[group.key] = nil
            } catch {
                failed[group.key] = group.stamp
                NSLog("Agenda meetings: couldn't combine recordings %@: %@", group.key, error.localizedDescription)
            }
        }
    }

    private func combine(_ group: Pending.Group, localAPI: URL) async throws {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("agenda-combine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let output = work.appendingPathComponent("combined.json")
        let markdown = work.appendingPathComponent("combined.md")
        let job = MeetingCombineJob(
            title: group.title,
            recordings: group.recordings.map { r in
                // A recording made on this Mac still has the recognizer's
                // word timings; one from the iPhone has its turns only.
                let artifacts = MacRecordingStore.root
                    .appendingPathComponent(r.recording_id, isDirectory: true)
                    .appendingPathComponent("artifacts.json")
                return MeetingCombineJob.Recording(
                    recordingID: r.recording_id,
                    device: r.device,
                    transcriptPath: r.meeting_json,
                    artifactsPath: FileManager.default.fileExists(atPath: artifacts.path) ? artifacts.path : nil,
                    audioPath: r.audio
                )
            },
            outputPath: output.path,
            markdownPath: markdown.path
        )
        let jobURL = work.appendingPathComponent("job.json")
        try MeetingCloudRecord.encoder().encode(job).write(to: jobURL, options: .atomic)
        try await MeetingHelperRunner.run(["combine", jobURL.path]) { _ in }

        let combined = try JSONSerialization.jsonObject(with: Data(contentsOf: output))
        let body: [String: Any] = [
            "stamp": group.stamp,
            "combined": combined,
            "markdown": try String(contentsOf: markdown, encoding: .utf8),
        ]
        var request = URLRequest(url: localAPI.appendingPathComponent("api/meeting-combines/\(group.key)"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // 409: the group changed while combining; the next check redoes it.
        guard status == 200 || status == 409 else {
            throw MeetingHelperRunner.Failure(message: "Agenda's server answered \(status).")
        }
    }
}
