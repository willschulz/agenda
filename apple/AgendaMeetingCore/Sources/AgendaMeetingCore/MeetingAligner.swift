import Foundation

/// Joins recognized words with diarized speaker segments into turns.
public enum MeetingAligner {
    /// Settings for turn building.
    public struct Options: Sendable {
        /// A word with no overlapping segment takes the nearest segment's
        /// speaker if that segment is at most this far away (seconds).
        public var nearestSegmentTolerance: Double
        /// A same-speaker pause longer than this starts a new paragraph.
        public var paragraphPause: Double
        /// A turn longer than this is split at the next sentence end.
        public var maxTurnSeconds: Double
        /// A one- or two-word interjection shorter than this, wedged between
        /// two turns of the same other speaker, is kept (not smoothed away)
        /// only when at least this long. Short blips are usually diarizer
        /// boundary noise.
        public var minInterjectionSeconds: Double
        /// Words longer than this are placed by their final half-second.
        public var longWordSeconds: Double
        /// After a sentence end, a word in a gap between two speakers goes
        /// to the next one unless the previous segment is closer by more
        /// than this (seconds).
        public var turnStartBias: Double
        /// A speaker change in mid-sentence is moved to the sentence end
        /// when the new speaker's first words up to it (at most this many)
        /// still sit in the previous speaker's segment.
        public var sentenceSnapWords: Int
        /// ... and are said within this long (seconds).
        public var sentenceSnapSeconds: Double
        /// "In the previous speaker's segment" includes starting at most
        /// this long after it ends (seconds).
        public var sentenceSnapTolerance: Double

        public init(
            nearestSegmentTolerance: Double = 1.0,
            paragraphPause: Double = 4.0,
            maxTurnSeconds: Double = 120,
            minInterjectionSeconds: Double = 0.35,
            longWordSeconds: Double = 0.8,
            turnStartBias: Double = 0.6,
            sentenceSnapWords: Int = 3,
            sentenceSnapSeconds: Double = 2.0,
            sentenceSnapTolerance: Double = 0.5
        ) {
            self.nearestSegmentTolerance = nearestSegmentTolerance
            self.paragraphPause = paragraphPause
            self.maxTurnSeconds = maxTurnSeconds
            self.minInterjectionSeconds = minInterjectionSeconds
            self.longWordSeconds = longWordSeconds
            self.turnStartBias = turnStartBias
            self.sentenceSnapWords = sentenceSnapWords
            self.sentenceSnapSeconds = sentenceSnapSeconds
            self.sentenceSnapTolerance = sentenceSnapTolerance
        }

        public static let standard = Options()
    }

    /// The speaker key used when diarization is unavailable.
    public static let unknownSpeakerKey = "unknown"

    /// Assigns each word to the speaker whose segments overlap it most.
    ///
    /// Two corrections for how recognizers and diarizers disagree at turn
    /// edges (both measured on test dialogues):
    /// - Recognizers often stretch a turn's first word back over the
    ///   preceding silence ("Okay," timed 24.2-25.6 s when it was said at
    ///   25.2 s). Words longer than `longWordSeconds` are judged by their
    ///   last half-second.
    /// - Diarizer segments tend to start late, leaving the first word of a
    ///   reply in a gap. When a word overlaps no segment, follows the end of
    ///   a sentence, and sits between two different speakers, it goes to the
    ///   next speaker unless the previous one is clearly closer.
    public static func assignSpeakers(
        words: [MeetingWord],
        segments: [MeetingSpeakerSegment],
        options: Options = .standard
    ) -> [String] {
        guard !segments.isEmpty else {
            return Array(repeating: unknownSpeakerKey, count: words.count)
        }
        let sorted = segments.sorted { $0.start < $1.start }
        // Running maximum of segment ends, for a safe lower bound when
        // segments overlap.
        var maxEnd: [Double] = []
        maxEnd.reserveCapacity(sorted.count)
        for segment in sorted {
            maxEnd.append(max(maxEnd.last ?? -.infinity, segment.end))
        }
        var result: [String] = []
        result.reserveCapacity(words.count)
        var previousKey: String?
        var previousText: String?
        for word in words {
            var start = word.start
            let end = word.end
            if end - start > options.longWordSeconds {
                start = end - 0.5
            }
            // First segment whose running max end reaches near the word.
            let lower = firstIndex(in: maxEnd) { $0 >= start - options.nearestSegmentTolerance - 2 }
            var overlapBySpeaker: [String: Double] = [:]
            var previous: MeetingSpeakerSegment?
            var next: MeetingSpeakerSegment?
            var index = lower
            while index < sorted.count, sorted[index].start <= end + options.nearestSegmentTolerance + 2 {
                let segment = sorted[index]
                let overlap = min(segment.end, end) - max(segment.start, start)
                if overlap > 0 || (segment.start <= start && end <= segment.end) {
                    overlapBySpeaker[segment.speakerKey, default: 0] += max(overlap, 0.001)
                } else if segment.end <= start {
                    if previous == nil || segment.end > previous!.end { previous = segment }
                } else if segment.start >= end {
                    if next == nil || segment.start < next!.start { next = segment }
                }
                index += 1
            }
            let key: String
            if let best = overlapBySpeaker.max(by: {
                $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
            }) {
                key = best.key
            } else {
                let dPrev = previous.map { start - $0.end }
                let dNext = next.map { $0.start - end }
                let afterSentence = previousText.map(endsSentence) ?? true
                if let previous, let next, let dPrev, let dNext,
                   previous.speakerKey != next.speakerKey,
                   afterSentence,
                   dNext <= options.nearestSegmentTolerance + 0.5,
                   dNext <= dPrev + options.turnStartBias {
                    key = next.speakerKey
                } else if let dPrev, dPrev <= (dNext ?? .infinity), dPrev <= options.nearestSegmentTolerance {
                    key = previous!.speakerKey
                } else if let dNext, dNext <= options.nearestSegmentTolerance {
                    key = next!.speakerKey
                } else {
                    key = previousKey ?? (next ?? previous ?? sorted[0]).speakerKey
                }
            }
            result.append(key)
            previousKey = key
            previousText = word.text
        }
        return result
    }

    /// First index whose element satisfies `predicate` (which must be
    /// false then true across the array), or `array.count`.
    static func firstIndex(in array: [Double], where predicate: (Double) -> Bool) -> Int {
        var low = 0
        var high = array.count
        while low < high {
            let mid = (low + high) / 2
            if predicate(array[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }

    /// Builds turns: consecutive words by one speaker, split at long pauses
    /// and at sentence ends once a turn runs long.
    public static func turns(
        words: [MeetingWord],
        segments: [MeetingSpeakerSegment],
        options: Options = .standard
    ) -> [MeetingTurn] {
        let ordered = words.sorted { $0.start < $1.start }
        let speakers = wordSpeakers(words: ordered, segments: segments, options: options)
        var turns: [MeetingTurn] = []
        var currentWords: [MeetingWord] = []
        var currentSpeaker: String?

        func flush() {
            guard let speaker = currentSpeaker, !currentWords.isEmpty else { return }
            let text = joined(currentWords)
            if !text.isEmpty {
                turns.append(
                    MeetingTurn(
                        speakerKey: speaker,
                        start: currentWords.first!.start,
                        end: currentWords.last!.end,
                        text: text
                    )
                )
            }
            currentWords.removeAll(keepingCapacity: true)
        }

        for (word, speaker) in zip(ordered, speakers) {
            if let current = currentSpeaker, let last = currentWords.last {
                let pause = word.start - last.end
                let turnLength = last.end - (currentWords.first?.start ?? last.end)
                let sentenceEnded = endsSentence(last.text)
                if speaker != current
                    || pause > options.paragraphPause
                    || (turnLength > options.maxTurnSeconds && sentenceEnded) {
                    flush()
                }
            }
            currentSpeaker = speaker
            currentWords.append(word)
        }
        flush()
        return turns
    }

    /// The speaker of each word (in time order), as `turns` assigns them.
    public static func wordSpeakers(
        words ordered: [MeetingWord],
        segments: [MeetingSpeakerSegment],
        options: Options = .standard
    ) -> [String] {
        var speakers = assignSpeakers(
            words: ordered,
            segments: segments,
            options: options
        )
        speakers = smoothBlips(
            words: ordered,
            speakers: speakers,
            minSeconds: options.minInterjectionSeconds
        )
        return snapToSentenceEnds(
            words: ordered,
            speakers: speakers,
            segments: segments,
            options: options
        )
    }

    /// Joins adjacent turns by the same speaker (after an edit or a merge)
    /// when the pause between them is short.
    public static func mergeAdjacentTurns(
        _ turns: [MeetingTurn],
        maxPause: Double = 4.0
    ) -> [MeetingTurn] {
        var merged: [MeetingTurn] = []
        for turn in turns.sorted(by: { $0.start < $1.start }) {
            if var last = merged.last,
               last.speakerKey == turn.speakerKey,
               turn.start - last.end <= maxPause {
                last.text = last.text + " " + turn.text
                last.end = max(last.end, turn.end)
                last.speakerEdited = last.speakerEdited || turn.speakerEdited
                merged[merged.count - 1] = last
            } else {
                merged.append(turn)
            }
        }
        return merged
    }

    /// Reassigns very short runs (a word or two, under `minSeconds`) that sit
    /// between two runs of the same other speaker. Diarization boundaries are
    /// coarser than word timings, so a word at a turn edge often lands on the
    /// wrong side.
    static func smoothBlips(
        words: [MeetingWord],
        speakers: [String],
        minSeconds: Double
    ) -> [String] {
        guard words.count >= 3 else { return speakers }
        var result = speakers
        var runStart = 0
        var runs: [(start: Int, end: Int)] = []
        for index in 1...result.count {
            if index == result.count || result[index] != result[runStart] {
                runs.append((runStart, index))
                runStart = index
            }
        }
        guard runs.count >= 3 else { return result }
        for runIndex in 1..<(runs.count - 1) {
            let run = runs[runIndex]
            let before = result[runs[runIndex - 1].start]
            let after = result[runs[runIndex + 1].start]
            guard before == after, before != result[run.start] else { continue }
            let wordCount = run.end - run.start
            let seconds = words[run.end - 1].end - words[run.start].start
            if wordCount <= 2 && seconds < minSeconds {
                for index in run.start..<run.end {
                    result[index] = before
                }
            }
        }
        return result
    }

    /// Moves a speaker change that falls in mid-sentence to the end of
    /// that sentence, when the diarizer can't tell them apart there.
    ///
    /// Diarizer segment edges drift a word or two against the recognizer's
    /// timings, most often where speakers overlap or a sentence trails off
    /// ("...going to post | it online." with "it online." given to the
    /// next speaker). When the previous word doesn't end a sentence, and
    /// the next speaker's first few words reach a sentence end while still
    /// inside (or just after) one of the previous speaker's segments, those
    /// words go back to the previous speaker.
    static func snapToSentenceEnds(
        words: [MeetingWord],
        speakers: [String],
        segments: [MeetingSpeakerSegment],
        options: Options
    ) -> [String] {
        guard words.count >= 2, !segments.isEmpty, options.sentenceSnapWords > 0 else { return speakers }
        var result = speakers
        func heldBy(_ speaker: String, _ word: MeetingWord) -> Bool {
            segments.contains { segment in
                guard segment.speakerKey == speaker else { return false }
                let overlaps = segment.start < word.end && segment.end > word.start
                let justAfter = word.start >= segment.end
                    && word.start - segment.end <= options.sentenceSnapTolerance
                return overlaps || justAfter
            }
        }
        var index = 1
        while index < words.count {
            let previous = result[index - 1]
            let next = result[index]
            guard previous != next, !endsSentence(words[index - 1].text) else {
                index += 1
                continue
            }
            var end: Int?
            var probe = index
            while probe < words.count, probe - index < options.sentenceSnapWords, result[probe] == next {
                if endsSentence(words[probe].text) {
                    end = probe
                    break
                }
                probe += 1
            }
            if let end,
               words[end].end - words[index].start <= options.sentenceSnapSeconds,
               (index...end).allSatisfy({ heldBy(previous, words[$0]) }) {
                for k in index...end { result[k] = previous }
                index = end + 1
            } else {
                index += 1
            }
        }
        return result
    }

    static func joined(_ words: [MeetingWord]) -> String {
        let raw = words.map(\.text).joined()
        let collapsed = raw.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            .joined(separator: " ")
        // Recognizers that emit bare tokens ("hello", "world") need spaces;
        // those that emit " hello" already have them. Detect the bare style.
        let hasOwnSpacing = words.dropFirst().contains {
            $0.text.first?.isWhitespace == true
        }
        if hasOwnSpacing || words.count < 2 {
            return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var output = ""
        for word in words {
            let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            if output.isEmpty || isAttachingPunctuation(token) {
                output += token
            } else {
                output += " " + token
            }
        }
        return output
    }

    static func isAttachingPunctuation(_ token: String) -> Bool {
        // Closing punctuation and contraction tails ("'s", "n't") attach to
        // the previous token.
        guard let first = token.first else { return false }
        if ",.!?;:%)]}…".contains(first) { return true }
        if first == "'" || first == "’" { return token.count <= 3 }
        return token.lowercased() == "n't"
    }

    public static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        return last == "." || last == "?" || last == "!"
    }
}
