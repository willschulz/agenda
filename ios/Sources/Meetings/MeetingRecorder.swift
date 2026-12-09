import AgendaMeetingCore
import AVFoundation
import Foundation
import UIKit

/// Records a meeting to a 16 kHz mono 16-bit WAV.
///
/// Uncompressed WAV on purpose: the speech and speaker models read it
/// directly (FluidAudio memory-maps it), and if the app is killed mid-
/// meeting the header can be repaired and nothing before that moment is
/// lost. After processing, the library makes a small AAC copy for keeping
/// and sending (about 14 MB an hour).
///
/// Recording continues with the screen locked (the app declares the
/// `audio` background mode). A phone call pauses it; it resumes when the
/// call ends.
@MainActor
final class MeetingRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    enum State: Equatable {
        case idle
        case recording
        case paused
        /// Paused by the system (a call, Siri); resumes automatically.
        case interrupted
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    /// 0...1, smoothed, for the level meter.
    @Published private(set) var level: Double = 0
    /// Recent levels, drawn as a scrolling waveform.
    @Published private(set) var history = MeetingLevelHistory()
    @Published private(set) var lastProblem: String?

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private(set) var fileURL: URL?

    static let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func start(to url: URL) throws {
        guard state == .idle else { return }
        let session = AVAudioSession.sharedInstance()
        // .default mode keeps Apple's gain control off and captures a room
        // more evenly than .voiceChat/.measurement trade-offs on most rooms.
        try session.setCategory(.record, mode: .default, options: [])
        try session.setActive(true)
        if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            try? session.setPreferredInput(builtIn)
        }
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
        self.fileURL = url
        state = .recording
        UIApplication.shared.isIdleTimerDisabled = false
        observe()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func pause() {
        guard state == .recording else { return }
        recorder?.pause()
        state = .paused
    }

    func resume() {
        guard state == .paused || state == .interrupted else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        if recorder?.record() == true {
            state = .recording
        } else {
            lastProblem = "Recording couldn't resume. Stop and start a new recording."
        }
    }

    /// Stops and returns the recorded duration.
    @discardableResult
    func stop() -> TimeInterval {
        let duration = recorder?.currentTime ?? elapsed
        recorder?.stop()
        recorder = nil
        timer?.invalidate()
        timer = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .idle
        level = 0
        history.reset()
        let final = max(duration, elapsed)
        elapsed = 0
        return final
    }

    var currentTime: TimeInterval {
        recorder?.currentTime ?? elapsed
    }

    private func tick() {
        guard let recorder else { return }
        if recorder.isRecording {
            elapsed = recorder.currentTime
            recorder.updateMeters()
            let power = Double(recorder.averagePower(forChannel: 0))
            // -55 dB → 0, -10 dB → 1.
            let target = min(1, max(0, (power + 55) / 45))
            level = level * 0.6 + target * 0.4
            history.push(level)
        } else {
            level *= 0.7
        }
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                if raw == AVAudioSession.InterruptionType.began.rawValue {
                    if self.state == .recording { self.state = .interrupted }
                } else if raw == AVAudioSession.InterruptionType.ended.rawValue {
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    if self.state == .interrupted {
                        // Resume even without .shouldResume: a meeting
                        // recorder that silently stays paused loses the
                        // rest of the meeting.
                        _ = options
                        self.resume()
                    }
                }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.lastProblem = "The audio system restarted; recording stopped. The audio so far is saved."
                self?.recorderStoppedUnexpectedly()
            }
        })
    }

    private func recorderStoppedUnexpectedly() {
        if state != .idle {
            state = .paused
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            self.lastProblem = "Recording error: \(error?.localizedDescription ?? "unknown")"
        }
    }
}

/// Makes the small AAC copy of a finished recording.
enum MeetingAudioCompressor {
    static func compress(wav: URL, to output: URL) throws {
        let input = try AVAudioFile(forReading: wav)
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
        while input.framePosition < input.length {
            try input.read(into: buffer, frameCount: frames)
            if buffer.frameLength == 0 { break }
            try out.write(from: buffer)
        }
    }
}
