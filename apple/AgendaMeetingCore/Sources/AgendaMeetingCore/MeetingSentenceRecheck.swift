import Foundation

/// Second opinion on short turns, from each sentence's own voice.
///
/// The diarizer judges speakers over windows of several seconds, so a
/// short turn ("Yes.", "By how much?", a quick question and its answer)
/// often vanishes into the neighbouring speaker's segment, or falls in a
/// gap that the aligner fills from a neighbour. This splits the words into
/// units (a sentence, cut again wherever the speaker changes or the talk
/// pauses), embeds each unit's audio on its own, and moves a unit to
/// another speaker when its voice is clearly closer to that speaker's
/// voice in this meeting than to the one it was given.
///
/// The speakers' voices come from the meeting's own longer units, so they
/// share the room, the microphone and the distance with the short ones.
/// The pure parts live here; `MeetingDiarizer.recheckSentences` supplies
/// the embeddings.
public enum MeetingSentenceRecheck {
    public struct Options: Sendable {
        /// A pause at least this long between words starts a new unit.
        public var splitPause: Double
        /// Units shorter than this aren't embedded (too little voice).
        public var minUnitSeconds: Double
        /// Units at least this long define each speaker's voice.
        public var anchorSeconds: Double
        /// Only units shorter than this can move: longer ones are what the
        /// diarizer gets right.
        public var maxMovableSeconds: Double
        /// A unit moves when it is closer to another speaker's voice by at
        /// least this much (cosine similarity).
        public var margin: Double
        /// Rounds of (voices from anchors, then move units).
        public var rounds: Int

        public init(
            splitPause: Double = 0.25,
            minUnitSeconds: Double = 0.3,
            anchorSeconds: Double = 1.5,
            maxMovableSeconds: Double = 6.0,
            margin: Double = 0.1,
            rounds: Int = 2
        ) {
            self.splitPause = splitPause
            self.minUnitSeconds = minUnitSeconds
            self.anchorSeconds = anchorSeconds
            self.maxMovableSeconds = maxMovableSeconds
            self.margin = margin
            self.rounds = rounds
        }

        public static let standard = Options()
    }

    /// A run of words checked as one: indices into the time-ordered words.
    public struct Unit: Hashable, Sendable {
        public var words: Range<Int>
        public var start: Double
        public var end: Double
        public var speakerKey: String
        public var duration: Double { end - start }
    }

    /// Splits time-ordered words, with their current speakers, into units.
    public static func units(
        words: [MeetingWord],
        speakers: [String],
        options: Options = .standard
    ) -> [Unit] {
        guard !words.isEmpty, words.count == speakers.count else { return [] }
        var units: [Unit] = []
        var first = 0
        func close(_ end: Int) {
            guard end > first else { return }
            // A word stretched over the silence before it (recognizers do
            // this to a turn's first word) is judged by its last 0.8 s.
            let start = max(words[first].start, words[first].end - 0.8)
            units.append(Unit(
                words: first..<end,
                start: start,
                end: words[end - 1].end,
                speakerKey: speakers[first]
            ))
            first = end
        }
        for index in 1..<words.count {
            let previous = words[index - 1]
            if speakers[index] != speakers[index - 1]
                || MeetingAligner.endsSentence(previous.text)
                || words[index].start - previous.end >= options.splitPause {
                close(index)
            }
        }
        close(words.count)
        return units
    }

    /// New speakers for `units`, given one embedding per unit (nil for a
    /// unit too short to embed). Returns the units' keys in order.
    public static func decide(
        units: [Unit],
        embeddings: [[Float]?],
        options: Options = .standard
    ) -> [String] {
        var keys = units.map(\.speakerKey)
        guard units.count == embeddings.count else { return keys }
        let normalized = embeddings.map { $0.map(MeetingVectorMath.normalized) }
        for _ in 0..<max(1, options.rounds) {
            let voices = speakerVoices(units: units, keys: keys, embeddings: normalized, options: options)
            guard voices.count >= 2 else { return keys }
            var changed = false
            for index in units.indices where units[index].duration < options.maxMovableSeconds {
                guard let embedding = normalized[index],
                      let current = voices[keys[index]],
                      let own = MeetingVectorMath.cosine(embedding, current) else { continue }
                var best: (key: String, similarity: Double)?
                for (key, voice) in voices where key != keys[index] {
                    guard let similarity = MeetingVectorMath.cosine(embedding, voice) else { continue }
                    if best == nil || similarity > best!.similarity { best = (key, similarity) }
                }
                if let best, best.similarity - own >= options.margin {
                    keys[index] = best.key
                    changed = true
                }
            }
            if !changed { break }
        }
        return keys
    }

    /// Each speaker's voice: the mean embedding of their long units, or of
    /// all their units when they have no long one.
    static func speakerVoices(
        units: [Unit],
        keys: [String],
        embeddings: [[Float]?],
        options: Options
    ) -> [String: [Float]] {
        var voices: [String: [Float]] = [:]
        for key in Set(keys) {
            let mine = units.indices.filter { keys[$0] == key && embeddings[$0] != nil }
            let anchors = mine.filter { units[$0].duration >= options.anchorSeconds }
            let chosen = anchors.isEmpty ? mine : anchors
            guard let first = chosen.first, let dimension = embeddings[first]?.count else { continue }
            var sum = [Float](repeating: 0, count: dimension)
            for index in chosen {
                guard let embedding = embeddings[index], embedding.count == dimension else { continue }
                let weight = Float(min(units[index].duration, 10))
                for i in sum.indices { sum[i] += embedding[i] * weight }
            }
            voices[key] = MeetingVectorMath.normalized(sum)
        }
        return voices
    }

    /// The segments with each moved unit's time given to its new speaker.
    public static func repaint(
        segments: [MeetingSpeakerSegment],
        units: [Unit],
        keys: [String]
    ) -> [MeetingSpeakerSegment] {
        var result = segments
        for (unit, key) in zip(units, keys) where key != unit.speakerKey {
            var carved: [MeetingSpeakerSegment] = []
            for segment in result {
                if segment.end <= unit.start || segment.start >= unit.end {
                    carved.append(segment)
                    continue
                }
                if segment.start < unit.start {
                    carved.append(MeetingSpeakerSegment(
                        speakerKey: segment.speakerKey, start: segment.start, end: unit.start
                    ))
                }
                if segment.end > unit.end {
                    carved.append(MeetingSpeakerSegment(
                        speakerKey: segment.speakerKey, start: unit.end, end: segment.end
                    ))
                }
            }
            carved.append(MeetingSpeakerSegment(speakerKey: key, start: unit.start, end: unit.end))
            result = carved.sorted { $0.start < $1.start }
        }
        return result
    }
}
