import AgendaMeetingCore
import AVFoundation
import Foundation

/// A meeting recorded on this Mac, from the moment recording starts until
/// it is filed in Agenda.
struct MacRecording: Codable, Identifiable, Equatable {
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case group
        case oneOnOne
        case justMe

        var id: String { rawValue }

        var label: String {
            switch self {
            case .group: return "Group"
            case .oneOnOne: return "One-on-one"
            case .justMe: return "Just me"
            }
        }

        /// What the speaker separation is told to expect.
        var expectedSpeakers: Int? {
            switch self {
            case .group: return nil
            case .oneOnOne: return 2
            case .justMe: return 1
            }
        }
    }

    enum State: String, Codable {
        case recording
        /// Stopped (or recovered after a crash), waiting to be processed.
        case recorded
        case processing
        case filed
        case failed
    }

    var id: String
    var title: String
    var startedAt: Date
    var durationSeconds: Double = 0
    var projectID: Int?
    /// Further projects, after `projectID`; nil in older recordings.
    var moreProjectIDs: [Int]?
    var projectName: String?
    var mode: Mode = .group
    var attendees: [String] = []
    var bookmarks: [MeetingBookmark] = []
    var notes: String = ""
    var state: State = .recording
    var problem: String?
    var filedFolder: String?
    var meetingRowID: Int?
    var revision: Int = 0
    /// Shared with recordings of the same meeting on other devices.
    var sessionID: String?
    /// This Mac's own audio (a call's far end) was recorded beside the
    /// microphone, to `MacRecordingStore.systemAudioURL`.
    var systemAudio: Bool?
    /// The loudest sample in it (0...1): zero usually means macOS didn't
    /// allow the recording.
    var systemAudioPeak: Double?
}

/// Where recordings live until they are filed: one folder per recording
/// under Application Support/Agenda/Meetings. After filing, the audio is
/// in the meeting's own folder, so the recording's audio here is removed;
/// the transcript and the recognizer's words stay until Agenda shreds the
/// meeting, which removes the whole folder (and, while shredding is on,
/// keeps these folders out of Time Machine).
///
/// Everything a recording makes, including this Mac's audio for a call
/// (`system-audio.wav`) and the words recognized in it
/// (`system-artifacts.json`), lives in that one folder, named by the
/// recording's id. The server knows the folder by the same id (the
/// meeting's `external_id`, `meeting_shred.raw_content`), which is how
/// shredding, the backup exclusions and the crypto-shredding trial cover
/// it. Never write a recording's audio or words anywhere else.
enum MacRecordingStore {
    /// Tests point this at a temporary folder.
    nonisolated(unsafe) static var rootOverride: URL?

    static var root: URL {
        let base = rootOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AgendaRuntime.dataFolderName, isDirectory: true)
            .appendingPathComponent("Meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func folder(_ id: String) -> URL {
        let url = root.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func audioURL(_ id: String) -> URL { folder(id).appendingPathComponent("recording.wav") }
    static func systemAudioURL(_ id: String) -> URL { folder(id).appendingPathComponent("system-audio.wav") }
    static func systemArtifactsURL(_ id: String) -> URL { folder(id).appendingPathComponent("system-artifacts.json") }
    static func compressedURL(_ id: String) -> URL { folder(id).appendingPathComponent("audio.m4a") }
    static func payloadURL(_ id: String) -> URL { folder(id).appendingPathComponent("payload.json") }
    static func artifactsURL(_ id: String) -> URL { folder(id).appendingPathComponent("artifacts.json") }
    static func jobURL(_ id: String) -> URL { folder(id).appendingPathComponent("job.json") }
    static func metaURL(_ id: String) -> URL { folder(id).appendingPathComponent("recording.json") }
    static var profileURL: URL { root.appendingPathComponent("voice-profile.json") }

    /// The audio files in a recording's folder: the microphone, this Mac's
    /// audio (a call) and the compressed copy made for filing. All of them
    /// are removed once the meeting is filed, since the filed folder then
    /// holds the (mixed) audio.
    static let audioFileNames = ["recording.wav", "system-audio.wav", "audio.m4a"]

    static func removeWorkingAudio(_ id: String) {
        // Not through `folder(_:)`, which would make the folder again
        // after a shred removed it.
        let folder = root.appendingPathComponent(id, isDirectory: true)
        for name in audioFileNames {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    static func save(_ recording: MacRecording) {
        // A filed recording whose folder is gone was shredded by Agenda:
        // don't bring the folder back.
        if recording.state == .filed,
           !FileManager.default.fileExists(atPath: root.appendingPathComponent(recording.id, isDirectory: true).path) {
            return
        }
        guard let data = try? MeetingCloudRecord.encoder().encode(recording) else { return }
        try? data.write(to: metaURL(recording.id), options: .atomic)
    }

    static func loadAll() -> [MacRecording] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )) ?? []
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("recording.json")) else {
                return nil
            }
            return try? MeetingCloudRecord.decoder().decode(MacRecording.self, from: data)
        }
        .sorted { $0.startedAt > $1.startedAt }
    }

    static func loadProfile() -> MeetingVoiceProfile? {
        guard let data = try? Data(contentsOf: profileURL) else { return nil }
        return try? MeetingCloudRecord.decoder().decode(MeetingVoiceProfile.self, from: data)
    }
}

/// Records the microphone to a 16 kHz mono 16-bit WAV, the format the
/// speech and speaker models read directly. If Agenda quits mid-meeting the
/// WAV header is repaired on the next launch (`MeetingWAVRepair`), so
/// nothing before that moment is lost.
@MainActor
final class MacMicrophoneRecorder: NSObject, AVAudioRecorderDelegate {
    private var recorder: AVAudioRecorder?
    var onProblem: ((String) -> Void)?

    static let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    static var permissionDenied: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return status == .denied || status == .restricted
    }

    func start(to url: URL) throws {
        let recorder = try AVAudioRecorder(url: url, settings: Self.settings)
        recorder.delegate = self
        recorder.isMeteringEnabled = true
        guard recorder.record() else {
            throw NSError(
                domain: "AgendaMeetings",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The microphone couldn't start recording."]
            )
        }
        self.recorder = recorder
    }

    func pause() { recorder?.pause() }

    func resume() -> Bool { recorder?.record() ?? false }

    /// Stops and returns the recorded duration.
    func stop() -> TimeInterval {
        let duration = recorder?.currentTime ?? 0
        recorder?.stop()
        recorder = nil
        return duration
    }

    var isRecording: Bool { recorder?.isRecording ?? false }
    var currentTime: TimeInterval { recorder?.currentTime ?? 0 }

    /// 0...1 for the level meter.
    func level() -> Double {
        guard let recorder, recorder.isRecording else { return 0 }
        recorder.updateMeters()
        let power = Double(recorder.averagePower(forChannel: 0))
        return min(1, max(0, (power + 55) / 45))
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            self.onProblem?("Recording error: \(error?.localizedDescription ?? "unknown")")
        }
    }
}

/// Makes the small AAC copy that is filed with the meeting (about 14 MB an
/// hour, against 115 MB for the WAV). With `adding` (this Mac's audio,
/// recorded on the same timeline), the copy is the two mixed, so playback
/// has both sides of a call.
enum MacAudioCompressor {
    static func compress(wav: URL, adding system: URL? = nil, to output: URL) throws {
        let input = try AVAudioFile(forReading: wav)
        let second = try system.map { try AVAudioFile(forReading: $0) }
        try? FileManager.default.removeItem(at: output)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let out = try AVAudioFile(
            forWriting: output,
            settings: settings,
            commonFormat: input.processingFormat.commonFormat,
            interleaved: input.processingFormat.isInterleaved
        )
        let frames: AVAudioFrameCount = 16_000 * 4
        guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frames) else {
            return
        }
        guard let second, second.processingFormat == input.processingFormat,
              let other = AVAudioPCMBuffer(pcmFormat: second.processingFormat, frameCapacity: frames)
        else {
            while input.framePosition < input.length {
                try input.read(into: buffer, frameCount: frames)
                if buffer.frameLength == 0 { break }
                try out.write(from: buffer)
            }
            return
        }
        while input.framePosition < input.length || second.framePosition < second.length {
            buffer.frameLength = 0
            other.frameLength = 0
            if input.framePosition < input.length { try input.read(into: buffer, frameCount: frames) }
            if second.framePosition < second.length { try second.read(into: other, frameCount: frames) }
            guard let a = buffer.floatChannelData?[0], let b = other.floatChannelData?[0] else { break }
            let mixed = MeetingCallAudio.mix(
                Array(UnsafeBufferPointer(start: a, count: Int(buffer.frameLength))),
                Array(UnsafeBufferPointer(start: b, count: Int(other.frameLength)))
            )
            if mixed.isEmpty { break }
            guard let chunk = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(mixed.count)),
                  let target = chunk.floatChannelData?[0]
            else { break }
            mixed.withUnsafeBufferPointer { target.update(from: $0.baseAddress!, count: mixed.count) }
            chunk.frameLength = AVAudioFrameCount(mixed.count)
            try out.write(from: chunk)
        }
    }
}

/// Runs `agenda-meeting-helper`, bundled in Contents/Resources/bin.
enum MeetingHelperRunner {
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    static var helperURL: URL? {
        if let override = ProcessInfo.processInfo.environment["AGENDA_MEETING_HELPER"] {
            return URL(fileURLWithPath: override)
        }
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("bin/AgendaMeetingHelper"),
              FileManager.default.isExecutableFile(atPath: url.path)
        else { return nil }
        return url
    }

    /// The helper links the macOS 14 speech and speaker frameworks.
    static var isSupported: Bool {
        if #available(macOS 14.0, *) { return helperURL != nil }
        return false
    }

    struct Status: Decodable {
        var speakerModels: Bool
        var speechAnalyzer: Bool
    }

    static func status() async -> Status? {
        guard isSupported else { return nil }
        let lines = try? await run(["status"], onEvent: { _ in })
        guard let line = lines?.last(where: { $0.hasPrefix("{") }), let data = line.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    /// Runs the helper and returns its stdout lines. Events (JSON lines the
    /// helper prints) go to `onEvent`; other output (the models' own
    /// logging) is ignored. Throws with the helper's error message.
    @discardableResult
    static func run(
        _ arguments: [String],
        onEvent: @escaping @Sendable (MeetingHelperEvent) -> Void
    ) async throws -> [String] {
        guard let helper = helperURL else {
            throw Failure(message: "This copy of Agenda doesn't include the meeting helper.")
        }
        let process = Process()
        process.executableURL = helper
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let collector = LineCollector(onEvent: onEvent)
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { collector.append(data) }
        }
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in
                continuation.resume(returning: process.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        stdout.fileHandleForReading.readabilityHandler = nil
        if let rest = try? stdout.fileHandleForReading.readToEnd() { collector.append(rest) }
        collector.flush()
        if status != 0 {
            throw Failure(message: collector.lastError ?? "The meeting helper stopped (status \(status)).")
        }
        return collector.lines
    }

    private final class LineCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private(set) var lines: [String] = []
        private(set) var lastError: String?
        let onEvent: @Sendable (MeetingHelperEvent) -> Void

        init(onEvent: @escaping @Sendable (MeetingHelperEvent) -> Void) {
            self.onEvent = onEvent
        }

        func append(_ data: Data) {
            lock.lock()
            buffer.append(data)
            var complete: [String] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                complete.append(line)
            }
            lock.unlock()
            complete.forEach(handle)
        }

        func flush() {
            lock.lock()
            let rest = buffer.isEmpty ? nil : String(decoding: buffer, as: UTF8.self)
            buffer.removeAll()
            lock.unlock()
            if let rest { handle(rest) }
        }

        private func handle(_ line: String) {
            lock.lock()
            lines.append(line)
            lock.unlock()
            guard line.hasPrefix("{"), let data = line.data(using: .utf8),
                  let event = try? JSONDecoder().decode(MeetingHelperEvent.self, from: data)
            else { return }
            if event.kind == "error" {
                lock.lock()
                lastError = event.message
                lock.unlock()
            }
            onEvent(event)
        }
    }
}
