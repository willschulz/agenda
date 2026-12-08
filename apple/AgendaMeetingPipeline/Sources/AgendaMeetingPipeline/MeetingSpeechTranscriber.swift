import AVFoundation
import AgendaMeetingCore
import Foundation
import Speech

/// Errors a person can act on.
public enum MeetingPipelineError: LocalizedError {
    case speechNotAuthorized
    case localeUnsupported(String)
    case recognizerUnavailable
    case audioUnreadable(String)
    case diarizerUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .speechNotAuthorized:
            return "Speech recognition isn't allowed. Turn it on in Settings > Privacy & Security > Speech Recognition."
        case .localeUnsupported(let locale):
            return "On-device transcription doesn't support \(locale) on this device."
        case .recognizerUnavailable:
            return "On-device speech recognition isn't available right now."
        case .audioUnreadable(let detail):
            return "The recording couldn't be read: \(detail)"
        case .diarizerUnavailable(let detail):
            return "Speaker separation isn't available: \(detail)"
        }
    }
}

/// Words with timings from a recorded file, entirely on device.
///
/// On iOS 26 / macOS 26 and later it uses `SpeechAnalyzer` with
/// `SpeechTranscriber`, Apple's long-form model (no time limit, punctuation,
/// word timings). Earlier systems fall back to `SFSpeechRecognizer` with
/// `requiresOnDeviceRecognition`, which is noticeably weaker on long,
/// far-field audio.
public struct MeetingSpeechTranscriber: Sendable {
    public struct Output: Sendable {
        public var words: [MeetingWord]
        public var engine: String
        public var locale: String
    }

    public var locale: Locale
    /// Names and terms likely to come up (attendees, project name). Only the
    /// SpeechAnalyzer path uses them.
    public var contextualStrings: [String]

    /// Use `SFSpeechRecognizer` even where SpeechAnalyzer exists (testing).
    public var forceLegacyRecognizer: Bool

    public init(
        locale: Locale = Locale(identifier: "en_US"),
        contextualStrings: [String] = [],
        forceLegacyRecognizer: Bool = false
    ) {
        self.locale = locale
        self.contextualStrings = contextualStrings
        self.forceLegacyRecognizer = forceLegacyRecognizer
    }

    /// Asks for speech recognition permission if needed (the fallback
    /// recognizer requires it; SpeechAnalyzer doesn't, but asking once keeps
    /// both paths open).
    public static func requestAuthorization() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .authorized { return true }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    /// Whether the modern analyzer is available on this OS.
    public static var usesSpeechAnalyzer: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            return SpeechTranscriber.isAvailable
        }
        #endif
        return false
    }

    /// Downloads the on-device speech model for `locale` if it's missing.
    /// Safe to call repeatedly; it returns quickly once installed.
    public func prepareAssets(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *), SpeechTranscriber.isAvailable {
            let transcriber = try await makeTranscriber()
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]
            ) {
                let observation = request.progress.observe(\.fractionCompleted) { item, _ in
                    progress?(item.fractionCompleted)
                }
                defer { observation.invalidate() }
                try await request.downloadAndInstall()
            }
            progress?(1)
            return
        }
        #endif
        progress?(1)
    }

    public func transcribe(
        fileURL: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Output {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *), SpeechTranscriber.isAvailable, !forceLegacyRecognizer {
            return try await transcribeWithAnalyzer(fileURL: fileURL, progress: progress)
        }
        #endif
        return try await transcribeWithLegacyRecognizer(fileURL: fileURL, progress: progress)
    }

    // MARK: - SpeechAnalyzer (iOS 26+)

    #if compiler(>=6.2)
    @available(iOS 26.0, macOS 26.0, *)
    private func makeTranscriber() async throws -> SpeechTranscriber {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw MeetingPipelineError.localeUnsupported(locale.identifier)
        }
        return SpeechTranscriber(
            locale: supported,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
    }

    @available(iOS 26.0, macOS 26.0, *)
    private func transcribeWithAnalyzer(
        fileURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> Output {
        try await prepareAssets()
        let transcriber = try await makeTranscriber()
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: fileURL)
        } catch {
            throw MeetingPipelineError.audioUnreadable(error.localizedDescription)
        }
        let totalSeconds = Double(audioFile.length) / audioFile.processingFormat.sampleRate

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let terms = contextualStrings
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !terms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(terms.prefix(100))
            try? await analyzer.setContext(context)
        }

        let collector = Task { () throws -> [MeetingWord] in
            var words: [MeetingWord] = []
            for try await result in transcriber.results where result.isFinal {
                let text = result.text
                for run in text.runs {
                    let piece = String(text[run.range].characters)
                    guard !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        continue
                    }
                    if let range = run.audioTimeRange {
                        let start = range.start.seconds
                        let end = range.end.seconds
                        if start.isFinite && end.isFinite {
                            words.append(MeetingWord(text: piece, start: start, end: end))
                            if totalSeconds > 0 { progress?(min(0.99, end / totalSeconds)) }
                            continue
                        }
                    }
                    // A run without timing: attach it to the previous word.
                    if let last = words.last {
                        words[words.count - 1] = MeetingWord(
                            text: last.text + piece, start: last.start, end: last.end
                        )
                    } else {
                        let start = result.range.start.seconds
                        words.append(MeetingWord(
                            text: piece,
                            start: start.isFinite ? start : 0,
                            end: start.isFinite ? start : 0
                        ))
                    }
                }
            }
            return words
        }

        do {
            if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collector.cancel()
            throw error
        }
        let words = try await collector.value
        progress?(1)
        return Output(
            words: words,
            engine: "Apple SpeechTranscriber",
            locale: transcriber.selectedLocaleIdentifier ?? locale.identifier
        )
    }
    #endif

    // MARK: - SFSpeechRecognizer fallback (iOS 17-25)

    private func transcribeWithLegacyRecognizer(
        fileURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> Output {
        guard await Self.requestAuthorization() else {
            throw MeetingPipelineError.speechNotAuthorized
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw MeetingPipelineError.localeUnsupported(locale.identifier)
        }
        guard recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw MeetingPipelineError.recognizerUnavailable
        }
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.contextualStrings = contextualStrings

        // The on-device recognizer reports a long file one utterance at a
        // time: each result after a pause holds only that utterance, and the
        // final one only the last. Keep every utterance's words.
        let duration = Self.duration(of: fileURL)
        let words: [MeetingWord] = try await withCheckedThrowingContinuation { continuation in
            let collector = LegacyWordCollector()
            recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    collector.add(result.bestTranscription.segments)
                    if let progress, duration > 0, let last = result.bestTranscription.segments.last {
                        progress(min(0.99, (last.timestamp + last.duration) / duration))
                    }
                    if result.isFinal, let words = collector.finish() {
                        continuation.resume(returning: words)
                    }
                } else if let error, collector.isOpen {
                    // A late error after some speech (often "no speech" in
                    // trailing silence) shouldn't lose what was heard.
                    if let words = collector.finish(), !words.isEmpty {
                        continuation.resume(returning: words)
                    } else {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        return Output(
            words: words,
            engine: "Apple SFSpeechRecognizer (on-device)",
            locale: locale.identifier
        )
    }
}

extension MeetingSpeechTranscriber {
    static func duration(of url: URL) -> Double {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        return Double(file.length) / file.fileFormat.sampleRate
    }
}

/// Merges utterance-by-utterance recognizer results into one word list.
/// Called from the recognizer's callback queue; the lock keeps it simple.
final class LegacyWordCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var words: [MeetingWord] = []
    private var open = true

    var isOpen: Bool { lock.withLock { open } }

    func add(_ segments: [SFTranscriptionSegment]) {
        let incoming = segments.map {
            MeetingWord(text: $0.substring, start: $0.timestamp, end: $0.timestamp + $0.duration)
        }
        lock.withLock {
            guard open else { return }
            Self.merge(incoming, into: &words)
        }
    }

    /// Returns the words once; nil if already finished.
    func finish() -> [MeetingWord]? {
        lock.withLock {
            guard open else { return nil }
            open = false
            return words
        }
    }

    /// A result either revises words already held (same start times) or
    /// continues after them. Words from `incoming.first.start` on replace
    /// what's held from that point.
    static func merge(_ incoming: [MeetingWord], into words: inout [MeetingWord]) {
        guard let first = incoming.first else { return }
        words.removeAll { $0.start >= first.start - 0.01 }
        words.append(contentsOf: incoming)
    }
}

#if compiler(>=6.2)
@available(iOS 26.0, macOS 26.0, *)
private extension SpeechTranscriber {
    var selectedLocaleIdentifier: String? { nil }
}
#endif
