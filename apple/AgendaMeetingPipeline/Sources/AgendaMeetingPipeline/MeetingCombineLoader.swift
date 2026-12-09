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
            var timed: [MeetingWord] = transcript.words ?? []
            if timed.isEmpty, let path = spec.artifactsPath,
               let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let artifacts = try? MeetingCloudRecord.decoder().decode(MeetingProcessingArtifacts.self, from: data) {
                timed = artifacts.words
                separated = separated || (artifacts.diarization?.clusterEmbeddings.count ?? 0) > 1
            }
            // Without the recognizer's timings (recordings from the iPhone
            // keep turns only), words are spread evenly over their turn;
            // tests show that costs little once the audio lines up.
            let (words, speakers, exact) = turnWords(transcript.turns, timed: timed)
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
                // Exact if most words kept the recognizer's own times.
                timed: words.isEmpty || Double(exact) >= 0.8 * Double(words.count),
                levels: levels,
                levelRate: MeetingAudioAligner.frameRate
            ))
        }
        // Offsets against the earliest recording, stretch by stretch (a
        // recording paused part way sits later after the pause).
        let origin = inputs.map(\.startedAt).min() ?? Date()
        let refIndex = inputs.indices.min { inputs[$0].startedAt < inputs[$1].startedAt } ?? 0
        let refStart = inputs.isEmpty ? 0 : inputs[refIndex].startedAt.timeIntervalSince(origin)
        var offsets: [Double?] = []
        var sources: [String] = []
        var segments: [[MeetingTimeline.Segment]?] = []
        for (i, input) in inputs.enumerated() {
            let clock = input.startedAt.timeIntervalSince(origin)
            if i == refIndex {
                offsets.append(clock)
                sources.append("reference")
                segments.append(nil)
                continue
            }
            if let found = MeetingAudioAligner.offset(
                reference: inputs[refIndex].levels,
                other: input.levels,
                prior: clock - refStart
            ), found.score >= MeetingTimeline.minimumScore {
                offsets.append(found.seconds + refStart)
                sources.append("audio")
                let pieces = MeetingTimeline.segments(
                    reference: inputs[refIndex].levels, other: input.levels,
                    rate: MeetingAudioAligner.frameRate,
                    offset: MeetingTimeline.Offset(seconds: found.seconds, score: found.score)
                )
                segments.append(pieces.count > 1 ? pieces : nil)
                if abs(found.seconds - (clock - refStart)) > 15 {
                    warnings.append(String(
                        format: "%@: its clock was %.0f s off; lined up by sound.",
                        input.device, abs(found.seconds - (clock - refStart))
                    ))
                }
            } else if let (j, found) = inputs.indices.lazy.compactMap({ j -> (Int, MeetingAudioAligner.Offset)? in
                // With three or more recordings, one may not overlap the
                // first at all (a long recording spanning two shorter
                // ones): line it up with one already lined up instead.
                guard j < i, j != refIndex, sources[j] == "audio", offsets[j] != nil,
                      let found = MeetingAudioAligner.offset(
                          reference: inputs[j].levels, other: input.levels,
                          prior: clock - inputs[j].startedAt.timeIntervalSince(origin)
                      ), found.score >= MeetingTimeline.minimumScore else { return nil }
                return (j, found)
            }).first {
                offsets.append(found.seconds + (offsets[j] ?? 0))
                sources.append("audio")
                segments.append(nil)
            } else {
                offsets.append(clock)
                sources.append("clock")
                segments.append(nil)
                if !input.levels.isEmpty {
                    warnings.append("\(input.device): the audio didn't match the others clearly, so its timing comes from the clock.")
                }
            }
        }
        if segments.contains(where: { $0 != nil }) {
            let placed = MeetingTimeline.place(inputs, reference: refIndex, offsets: offsets, segments: segments)
            inputs = placed.inputs
            offsets = placed.offsets
            warnings += placed.notes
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
    static func turnWords(_ turns: [MeetingTurn], timed: [MeetingWord]) -> ([MeetingWord], [String], Int) {
        var exact = 0
        var words: [MeetingWord] = []
        var speakers: [String] = []
        // Each recognized word belongs to one turn: the one containing its
        // middle, else the nearest (so a word on a boundary isn't claimed
        // by both neighbours).
        var byTurn = Array(repeating: [Int](), count: turns.count)
        for (i, word) in timed.enumerated() {
            let mid = (word.start + word.end) / 2
            let inside = turns.indices.first { turns[$0].start <= mid && mid <= turns[$0].end }
            let nearest = turns.indices.min {
                max(turns[$0].start - mid, mid - turns[$0].end) < max(turns[$1].start - mid, mid - turns[$1].end)
            }
            if let t = inside ?? nearest { byTurn[t].append(i) }
        }
        for (t, turn) in turns.enumerated() {
            let inTurn = byTurn[t]
            let recognized = MeetingCombiner.token(inTurn.map { timed[$0].text }.joined())
            let these: [MeetingWord]
            if !inTurn.isEmpty && recognized == MeetingCombiner.token(turn.text) {
                these = inTurn.map { timed[$0] }
                exact += these.count
            } else {
                these = estimatedWords([turn])
            }
            words += these
            speakers += Array(repeating: turn.speakerKey, count: these.count)
        }
        return (words, speakers, exact)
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
