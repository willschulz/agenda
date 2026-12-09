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

    func configure(localAPI: URL) {
        self.localAPI = localAPI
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

    private func runPending() async {
        guard let localAPI else { return }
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
