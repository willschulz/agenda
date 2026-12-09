import AgendaMeetingCore
import Foundation

/// Loads filed recordings for `MeetingCombiner` and lines them up.
public enum MeetingCombineLoader {
    public struct Loaded {
        public var inputs: [MeetingCombineInput]
        public var offsets: [Double?]
        public var offsetSources: [String]
        public var warnings: [String]
    }

    /// Reads each recording's transcript, word timings and audio level, and
    /// finds each one's offset against the first by matching the audio.
    public static func load(_ job: MeetingCombineJob) throws -> Loaded {
        var inputs: [MeetingCombineInput] = []
        var warnings: [String] = []
        for spec in job.recordings {
            let transcript = try readTranscript(URL(fileURLWithPath: spec.transcriptPath))
            var separated = transcript.speakers.count > 1
            var timed: [MeetingWord] = []
            if let path = spec.artifactsPath,
               let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let artifacts = try? MeetingCloudRecord.decoder().decode(MeetingProcessingArtifacts.self, from: data) {
                timed = artifacts.words
                separated = separated || (artifacts.diarization?.clusterEmbeddings.count ?? 0) > 1
            }
            // Without the recognizer's timings (recordings from the iPhone
            // keep turns only), words are spread evenly over their turn;
            // tests show that costs little once the audio lines up.
            let (words, speakers) = turnWords(transcript.turns, timed: timed)
            var levels: [Float] = []
            if let audio = spec.audioPath {
                levels = (try? MeetingAudioAligner.levels(fileURL: URL(fileURLWithPath: audio))) ?? []
            }
            if levels.isEmpty { warnings.append("\(spec.device): no audio, so its timing comes from the clock.") }
            inputs.append(MeetingCombineInput(
                recordingID: spec.recordingID,
                device: spec.device,
                startedAt: transcript.startedAt,
                words: words,
                wordSpeakers: speakers,
                speakers: transcript.speakers,
                separated: separated,
                levels: levels,
                levelRate: MeetingAudioAligner.frameRate
            ))
        }
        // Offsets against the earliest recording.
        let origin = inputs.map(\.startedAt).min() ?? Date()
        let refIndex = inputs.indices.min { inputs[$0].startedAt < inputs[$1].startedAt } ?? 0
        var offsets: [Double?] = []
        var sources: [String] = []
        for (i, input) in inputs.enumerated() {
            let clock = input.startedAt.timeIntervalSince(origin)
            if i == refIndex {
                offsets.append(clock)
                sources.append("reference")
                continue
            }
            if let found = MeetingAudioAligner.offset(
                reference: inputs[refIndex].levels,
                other: input.levels,
                prior: clock - inputs[refIndex].startedAt.timeIntervalSince(origin)
            ), found.score >= 0.25 {
                offsets.append(found.seconds + inputs[refIndex].startedAt.timeIntervalSince(origin))
                sources.append("audio")
            } else {
                offsets.append(clock)
                sources.append("clock")
                if !input.levels.isEmpty {
                    warnings.append("\(input.device): the audio didn't match the others clearly, so its timing comes from the clock.")
                }
            }
        }
        return Loaded(inputs: inputs, offsets: offsets, offsetSources: sources, warnings: warnings)
    }

    static func readTranscript(_ url: URL) throws -> MeetingTranscript {
        let data = try Data(contentsOf: url)
        let decoder = MeetingCloudRecord.decoder()
        if let payload = try? decoder.decode(MeetingCloudRecord.Payload.self, from: data) {
            return payload.transcript
        }
        return try decoder.decode(MeetingTranscript.self, from: data)
    }

    /// Every turn's words with that turn's speaker (so hand corrections of
    /// text and speaker count): the recognizer's timed words where the turn
    /// still says what it heard, else the turn's text spread over the turn.
    static func turnWords(_ turns: [MeetingTurn], timed: [MeetingWord]) -> ([MeetingWord], [String]) {
        var words: [MeetingWord] = []
        var speakers: [String] = []
        var used = Set<Int>()
        for turn in turns {
            let inTurn = timed.indices.filter { i in
                let mid = (timed[i].start + timed[i].end) / 2
                return !used.contains(i) && turn.start - 0.25 <= mid && mid <= turn.end + 0.25
            }
            let recognized = MeetingCombiner.token(inTurn.map { timed[$0].text }.joined())
            let these: [MeetingWord]
            if !inTurn.isEmpty && recognized == MeetingCombiner.token(turn.text) {
                these = inTurn.map { timed[$0] }
                used.formUnion(inTurn)
            } else {
                these = estimatedWords([turn])
            }
            words += these
            speakers += Array(repeating: turn.speakerKey, count: these.count)
        }
        return (words, speakers)
    }

    static func estimatedWords(_ turns: [MeetingTurn]) -> [MeetingWord] {
        var words: [MeetingWord] = []
        for turn in turns {
            let parts = turn.text.split(whereSeparator: \.isWhitespace)
            guard !parts.isEmpty else { continue }
            let step = max(0.05, (turn.end - turn.start) / Double(parts.count))
            for (i, part) in parts.enumerated() {
                let start = turn.start + Double(i) * step
                words.append(MeetingWord(text: " " + part, start: start, end: start + step * 0.9))
            }
        }
        return words
    }
}
