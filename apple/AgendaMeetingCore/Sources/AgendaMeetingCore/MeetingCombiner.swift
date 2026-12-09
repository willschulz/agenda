import Foundation

// Combining several recordings of one meeting.
//
// Each device hears the meeting differently: the person next to it loudly,
// the far end of the table faintly, and a cough or a door only where it
// happened. So their transcripts disagree in different places. Put on one
// timeline and aligned word by word, they settle most of each other's
// mistakes:
//
// - where only one device heard anything, its words fill the gap;
// - where they disagree, the device that heard that moment clearly (higher
//   level over its own noise floor) is believed, or a majority when there
//   are three or more;
// - what neither settles stays open, with every reading kept, for the
//   human (or the post-meeting review) to decide.
//
// Speakers are matched across devices by which words they share, and each
// speaker gets a "nearest device" from how loud they were on each, which
// later lets participants' devices name their own owners.

/// One recording's material, already decoded (words, speakers, loudness).
public struct MeetingCombineInput: Sendable {
    public var recordingID: String
    /// What to call it in the transcript ("iPhone", "Mac").
    public var device: String
    public var startedAt: Date
    public var words: [MeetingWord]
    /// Speaker key per word (same count as `words`).
    public var wordSpeakers: [String]
    public var speakers: [MeetingSpeaker]
    /// Whether the speakers came from real speaker separation (more trust
    /// than a single "Unknown speaker").
    public var separated: Bool
    /// Whether word times are the recognizer's own (false: estimated by
    /// spreading each turn's words over the turn, so off by seconds).
    public var timed: Bool
    /// Level envelope in dB, `levelRate` frames a second, on this
    /// recording's own timeline.
    public var levels: [Float]
    public var levelRate: Double
    /// Stretches of this recording's timeline where it wasn't recording
    /// (a pause put back as a gap, so later times line up): no words, and
    /// nothing it can confirm or dispute.
    public var gaps: [ClosedRange<Double>] = []

    public init(
        recordingID: String,
        device: String,
        startedAt: Date,
        words: [MeetingWord],
        wordSpeakers: [String],
        speakers: [MeetingSpeaker],
        separated: Bool,
        timed: Bool = true,
        levels: [Float] = [],
        levelRate: Double = 100
    ) {
        self.recordingID = recordingID
        self.device = device
        self.startedAt = startedAt
        self.words = words
        self.wordSpeakers = wordSpeakers
        self.speakers = speakers
        self.separated = separated
        self.timed = timed
        self.levels = levels
        self.levelRate = levelRate
    }

    /// This recording with a gap of `length` seconds at `at` (own
    /// timeline): later words and levels move `length` later.
    public func insertingGap(at: Double, length: Double) -> MeetingCombineInput {
        guard length > 0 else { return self }
        var copy = self
        copy.words = words.map { w in
            w.start >= at ? MeetingWord(text: w.text, start: w.start + length, end: w.end + length) : w
        }
        if !levels.isEmpty {
            let index = min(levels.count, max(0, Int((at * levelRate).rounded())))
            let fill = levels.isEmpty ? -90 : noiseFloor
            copy.levels.insert(contentsOf: repeatElement(fill, count: Int((length * levelRate).rounded())), at: index)
        }
        copy.gaps = gaps.map { $0.lowerBound >= at ? ($0.lowerBound + length)...($0.upperBound + length) : $0 }
        copy.gaps.append(at...(at + length))
        copy.gaps.sort { $0.lowerBound < $1.lowerBound }
        return copy
    }

    /// Whether this recording was recording at `t` (own timeline).
    func recording(at t: Double) -> Bool {
        t >= 0 && t <= duration && !gaps.contains { $0.contains(t) }
    }

    var duration: Double {
        max(words.last?.end ?? 0, levels.isEmpty ? 0 : Double(levels.count) / levelRate)
    }

    /// Mean level (dB) over [start, end) on this recording's timeline.
    func level(_ start: Double, _ end: Double) -> Float? {
        guard !levels.isEmpty else { return nil }
        let a = max(0, Int(start * levelRate))
        let b = min(levels.count, max(a + 1, Int(end * levelRate)))
        guard a < b else { return nil }
        var sum: Float = 0
        for i in a..<b { sum += levels[i] }
        return sum / Float(b - a)
    }

    /// The level this recording sits at when nobody speaks.
    var noiseFloor: Float {
        guard !levels.isEmpty else { return -90 }
        let sorted = levels.sorted()
        return sorted[sorted.count / 10]
    }
}

/// One reading of a disputed passage.
public struct MeetingReading: Codable, Hashable, Sendable {
    public var recordingID: String
    public var device: String
    public var text: String
    /// Level over this device's noise floor during the passage, in dB.
    public var clarity: Double?

    public init(recordingID: String, device: String, text: String, clarity: Double? = nil) {
        self.recordingID = recordingID
        self.device = device
        self.text = text
        self.clarity = clarity
    }
}

/// A place where the recordings disagreed.
public struct MeetingPassage: Codable, Hashable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable {
        /// Settled from the recordings (one heard it clearly, or only one
        /// heard anything, or most agree).
        case settled
        /// The recordings disagree and none is clearly better: a question.
        case open
    }

    public var id: String
    /// On the combined timeline (the earliest recording's).
    public var start: Double
    public var end: Double
    public var speakerKey: String
    public var readings: [MeetingReading]
    /// The text used in the combined transcript.
    public var chosen: String
    public var status: Status
    public var reason: String
}

/// How one recording sits on the combined timeline.
public struct MeetingCombinedRecording: Codable, Hashable, Sendable {
    public var recordingID: String
    public var device: String
    /// Add to this recording's times to get combined times.
    public var offsetSeconds: Double
    /// How the offset was found: "audio" (matched sound) or "clock".
    public var offsetSource: String
    public var words: Int
    public var primary: Bool
}

/// A speaker in the combined transcript.
public struct MeetingCombinedSpeaker: Codable, Hashable, Sendable {
    public var key: String
    public var label: String
    public var isOwner: Bool
    /// The device that heard this person loudest (usually the one in front
    /// of them), when clear.
    public var nearestDevice: String?
    /// The speaker key each recording used for this person.
    public var keysByRecording: [String: String]
}

public struct MeetingCombined: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion = currentSchemaVersion
    public var title: String
    public var startedAt: Date
    public var recordings: [MeetingCombinedRecording]
    public var speakers: [MeetingCombinedSpeaker]
    public var turns: [MeetingTurn]
    public var passages: [MeetingPassage]
    /// Each turn's text with open passages written as
    /// ⟦device: reading | device: reading⟧ (same order as `turns`).
    public var markedText: [String]?
    /// Share of the primary recording's words another recording confirmed
    /// (where another was recording).
    public var agreement: Double
    public var warnings: [String]

    public var openPassages: [MeetingPassage] { passages.filter { $0.status == .open } }
}

public enum MeetingCombiner {
    /// Words further apart than this (after the offset) never match, when
    /// both recordings have the recognizer's word times...
    static let matchWindow = 1.5
    /// ...and when either has only estimated times.
    static let looseMatchWindow = 8.0
    /// One recording must be this much clearer to be believed outright.
    static let clarityMargin = 6.0

    /// Normalized form for comparing words: lowercase letters and digits.
    public static func token(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }.map(Character.init))
    }

    static let fillers: Set<String> = ["", "um", "uh", "er", "ah", "hmm", "mm", "mhm", "oh"]

    /// Combines recordings. `offsets[i]` puts recording i on the combined
    /// timeline; nil uses the clocks (`startedAt`).
    public static func combine(
        _ inputs: [MeetingCombineInput],
        title: String,
        offsets: [Double?] = [],
        offsetSources: [String] = []
    ) -> MeetingCombined {
        precondition(!inputs.isEmpty)
        let origin = inputs.map(\.startedAt).min()!
        let offset: [Double] = inputs.indices.map { i in
            if i < offsets.count, let o = offsets[i] { return o }
            return inputs[i].startedAt.timeIntervalSince(origin)
        }
        // Primary: separated speakers first, then exact word times, then
        // the most words.
        func rank(_ i: Int) -> (Int, Int, Int) {
            (inputs[i].separated ? 1 : 0, inputs[i].timed ? 1 : 0, inputs[i].words.count)
        }
        let primary = inputs.indices.max { rank($0) < rank($1) }!
        // Each recording's noise floor, once (it sorts the whole envelope:
        // per word, an hour-long meeting took minutes).
        let floors = inputs.map(\.noiseFloor)
        func clarityOf(_ r: Int, _ start: Double, _ end: Double) -> Double? {
            clarity(inputs[r], floor: floors[r], start, end)
        }
        let p = inputs[primary]
        let pTimes = p.words.map { (($0.start + $0.end) / 2) + offset[primary] }

        var passages: [MeetingPassage] = []
        // For each primary word: replacement text (nil keeps it) and
        // whether another recording confirmed it.
        var confirmed = Array(repeating: false, count: p.words.count)
        var covered = Array(repeating: false, count: p.words.count)
        // ...and per other recording, whether it was recording then.
        var coveredBy: [Int: [Bool]] = [:]
        // Words to insert after primary index (or -1 = before the first).
        var inserts: [Int: [(word: MeetingWord, speaker: String, from: Int, open: String?)]] = [:]
        var dropped = Set<Int>()

        // Speaker votes: primary key -> other recording's key -> count.
        var votes: [Int: [String: [String: Int]]] = [:]
        var alignments: [Int: [(Int?, Int?)]] = [:]

        // The primary's speech, from its first word to its last: what
        // another recording heard outside it (before the primary started
        // recording, or while it was still starting up) is just that one's.
        // (Turn boundaries are exact even where word times are estimated,
        // so this span is good; the other's word times may not be.)
        let pSpan = (
            p.words.first.map { $0.start + offset[primary] } ?? offset[primary],
            p.words.last.map { $0.end + offset[primary] } ?? offset[primary] + p.duration
        )
        // Per other recording: indices of its words inside the primary's
        // span (aligned) and before / after it (only it was recording).
        var inside: [Int: [Int]] = [:]
        var before: [Int: [Int]] = [:]
        var after: [Int: [Int]] = [:]

        for other in inputs.indices where other != primary {
            let o = inputs[other]
            let oMid = o.words.map { (($0.start + $0.end) / 2) + offset[other] }
            coveredBy[other] = pTimes.map { o.recording(at: $0 - offset[other]) }
            for (i, yes) in coveredBy[other]!.enumerated() where yes { covered[i] = true }
            let slack = o.timed ? 0.3 : looseMatchWindow
            inside[other] = o.words.indices.filter { oMid[$0] >= pSpan.0 - slack && oMid[$0] <= pSpan.1 + slack }
            before[other] = o.words.indices.filter { oMid[$0] < pSpan.0 - slack }
            after[other] = o.words.indices.filter { oMid[$0] > pSpan.1 + slack }
            let kept = inside[other]!
            let window = p.timed && o.timed ? matchWindow : looseMatchWindow
            let local = align(
                pTimes: pTimes, pWords: p.words,
                oTimes: kept.map { oMid[$0] }, oWords: kept.map { o.words[$0] },
                window: window
            )
            // Back to the other recording's own word indices.
            let pairs = local.map { ($0.0, $0.1.map { kept[$0] }) }
            alignments[other] = pairs
            for (pi, oi) in pairs {
                guard let pi, let oi else { continue }
                if token(p.words[pi].text) == token(o.words[oi].text) {
                    confirmed[pi] = true
                    votes[other, default: [:]][p.wordSpeakers[pi], default: [:]][o.wordSpeakers[oi], default: 0] += 1
                }
            }
        }

        // Map each other recording's speakers onto the primary's.
        var mapping: [Int: [String: String]] = [:]
        for (other, table) in votes {
            var best: [String: (String, Int)] = [:]
            for (pKey, row) in table {
                for (oKey, count) in row where count > (best[oKey]?.1 ?? 0) {
                    best[oKey] = (pKey, count)
                }
            }
            mapping[other] = best.mapValues(\.0)
        }
        func otherWord(_ other: Int, _ oi: Int) -> (word: MeetingWord, speaker: String, from: Int) {
            let o = inputs[other]
            var w = o.words[oi]
            w.start += offset[other]
            w.end += offset[other]
            let key = mapping[other]?[o.wordSpeakers[oi]] ?? "\(o.recordingID):\(o.wordSpeakers[oi])"
            return (w, key, other)
        }
        // What only another recording heard, before the primary started or
        // after it stopped, is simply its words. Where two or more others
        // heard that time, the best of them (ranked as for the primary) has
        // it, and the next fills only what it wasn't recording, so nothing
        // is written twice.
        let others = inputs.indices.filter { $0 != primary }.sorted { rank($0) > rank($1) }
        // (After the primary's last word: a slot of its own, so it comes
        // after any disagreement settled at that word.)
        for (edge, side) in [(-1, before), (p.words.count, after)] {
            var chunks: [[(word: MeetingWord, speaker: String, from: Int)]] = []
            for (n, other) in others.enumerated() {
                let better = others[..<n]
                let kept = (side[other] ?? []).filter { oi in
                    let w = inputs[other].words[oi]
                    let t = (w.start + w.end) / 2 + offset[other]
                    return !better.contains { b in
                        inputs[b].recording(at: t - offset[b]) && (side[b]?.isEmpty == false)
                    }
                }
                // Contiguous pieces, so pieces from several recordings can
                // be put in time order without reordering any one's words.
                var piece: [(word: MeetingWord, speaker: String, from: Int)] = []
                for (k, oi) in kept.enumerated() {
                    if k > 0, kept[k - 1] + 1 != oi { chunks.append(piece); piece = [] }
                    piece.append(otherWord(other, oi))
                }
                if !piece.isEmpty { chunks.append(piece) }
            }
            if Set(chunks.compactMap { $0.first?.from }).count > 1 {
                chunks.sort { $0[0].word.start < $1[0].word.start }
            }
            inserts[edge, default: []] += chunks.flatMap { $0 }.map { ($0.word, $0.speaker, $0.from, nil) }
        }

        // Who sits nearest which device: per primary speaker, each
        // recording's clarity over words both devices heard the same way.
        // Seating doesn't change with a cough or a door, so this decides
        // disagreements better than the loudness of the moment.
        var nearest: [String: (recording: Int, margin: Double)] = [:]
        if inputs.count > 1 {
            var sums: [String: [Int: (Double, Int)]] = [:]
            for i in p.words.indices where confirmed[i] {
                let key = p.wordSpeakers[i]
                for (r, input) in inputs.enumerated() {
                    let a = p.words[i].start + offset[primary] - offset[r]
                    let b = p.words[i].end + offset[primary] - offset[r]
                    guard input.recording(at: a), input.recording(at: b), let c = clarityOf(r, a, b) else { continue }
                    sums[key, default: [:]][r, default: (0, 0)].0 += c
                    sums[key, default: [:]][r, default: (0, 0)].1 += 1
                }
            }
            for (key, byRecording) in sums {
                let means = byRecording.compactMapValues { $0.1 >= 5 ? $0.0 / Double($0.1) : nil }
                    .sorted { $0.value > $1.value }
                if means.count >= 2 {
                    nearest[key] = (means[0].key, means[0].value - means[1].value)
                }
            }
        }

        // Primary words inside an open passage -> its id (for markup).
        var openAt: [Int: String] = [:]

        // Disputed runs, recording by recording, in alignment order.
        var disputes: [Dispute] = []
        for other in inputs.indices where other != primary {
            let o = inputs[other]
            guard let pairs = alignments[other] else { continue }
            func same(_ pair: (Int?, Int?)) -> Bool {
                if let pi = pair.0, let oi = pair.1 {
                    return token(p.words[pi].text) == token(o.words[oi].text)
                } else if let pi = pair.0 {
                    // Primary-only word: no dispute where the other device
                    // wasn't recording, or for filler.
                    return !(coveredBy[other]?[pi] ?? false) || fillers.contains(token(p.words[pi].text))
                } else if let oi = pair.1 {
                    return fillers.contains(token(o.words[oi].text))
                }
                return true
            }
            func time(_ pair: (Int?, Int?)) -> Double {
                if let pi = pair.0 { return pTimes[pi] }
                if let oi = pair.1 { return (o.words[oi].start + o.words[oi].end) / 2 + offset[other] }
                return 0
            }
            // Runs of positions in `pairs`; one matching word between two
            // disputes joins them, two end the run.
            var runs: [[Int]] = []
            var current: [Int] = []
            var matchedSince = 0
            for (k, pair) in pairs.enumerated() {
                if same(pair) {
                    matchedSince += 1
                    if matchedSince >= 2, !current.isEmpty {
                        runs.append(current)
                        current = []
                    } else if !current.isEmpty {
                        current.append(k)
                    }
                } else {
                    matchedSince = 0
                    current.append(k)
                }
            }
            if !current.isEmpty { runs.append(current) }
            runs = runs.map { $0.filter { !isMatch(pairs[$0], p, o) } }.filter { !$0.isEmpty }
            // Three or more words in a row that only one recording heard are
            // their own passage, apart from any disagreement next to them.
            runs = runs.flatMap { run -> [[Int]] in
                func side(_ k: Int) -> Int { pairs[k].0 == nil ? 2 : (pairs[k].1 == nil ? 1 : 0) }
                var pieces: [[Int]] = []
                var rest: [Int] = []
                var i = 0
                while i < run.count {
                    var j = i
                    while j + 1 < run.count, side(run[j + 1]) == side(run[i]), side(run[i]) != 0 { j += 1 }
                    if side(run[i]) != 0, j - i + 1 >= 3 {
                        if !rest.isEmpty { pieces.append(rest); rest = [] }
                        pieces.append(Array(run[i...j]))
                    } else {
                        rest += run[i...j]
                    }
                    i = j + 1
                }
                if !rest.isEmpty { pieces.append(rest) }
                return pieces
            }
            // With exact times on both sides, a pause splits a run: what only
            // one device heard stays apart from where both heard something
            // different. (Estimated times are too rough for this.)
            if p.timed && o.timed {
                runs = runs.flatMap { run -> [[Int]] in
                    var pieces: [[Int]] = []
                    var piece: [Int] = []
                    for k in run {
                        if let last = piece.last, abs(time(pairs[k]) - time(pairs[last])) > 0.8 {
                            pieces.append(piece)
                            piece = []
                        }
                        piece.append(k)
                    }
                    if !piece.isEmpty { pieces.append(piece) }
                    return pieces
                }
            }

            for run in runs {
                // The whole stretch, matching words inside it included, so a
                // replacement keeps the other recording's word order.
                let stretch = pairs[run.first!...run.last!]
                let pIdx = stretch.compactMap(\.0)
                let oIdx = stretch.compactMap(\.1)
                if token(joined(pIdx.map { p.words[$0] })) == token(joined(oIdx.map { o.words[$0] })) { continue }
                let times = run.map { time(pairs[$0]) }
                let start = (pIdx.map { p.words[$0].start + offset[primary] } + oIdx.map { o.words[$0].start + offset[other] }).min() ?? times.min() ?? 0
                let end = (pIdx.map { p.words[$0].end + offset[primary] } + oIdx.map { o.words[$0].end + offset[other] }).max() ?? times.max() ?? start
                disputes.append(Dispute(
                    other: other, first: run.first!, last: run.last!, pIdx: pIdx,
                    anchor: pairs[..<run[0]].last(where: { $0.0 != nil })?.0 ?? -1,
                    start: start, end: end
                ))
            }
        }

        // With three or more recordings, two others can dispute the same
        // primary words: settle each place once, with every reading.
        let groups = groupDisputes(
            disputes, othersCount: inputs.count - 1,
            loose: Set(inputs.indices.filter { !inputs[$0].timed || !p.timed })
        )

        for group in groups {
            let members = group.map { disputes[$0] }
            // The primary words at stake: those in any member's stretch,
            // and those between two members from one recording (whose
            // reading runs from the first to the last).
            var allP = members.flatMap(\.pIdx)
            for other in Set(members.map(\.other)) {
                guard let pairs = alignments[other] else { continue }
                let own = members.filter { $0.other == other }
                allP += pairs[own.map(\.first).min()!...own.map(\.last).max()!].compactMap(\.0)
            }
            let pRange: ClosedRange<Int>? = allP.isEmpty ? nil : allP.min()!...allP.max()!
            var start = members.map(\.start).min()!
            var end = members.map(\.end).max()!
            // Each recording's reading of the place: the primary's words in
            // it, and each other's words aligned to them (with the stretch
            // of its own dispute, which may start or end with words only it
            // heard).
            struct Reading { var recording: Int; var words: [Int]; var anchor: Int; var text: String; var positions: ClosedRange<Int>? }
            var readings: [Reading] = [Reading(
                recording: primary, words: pRange.map { Array($0) } ?? [], anchor: -1,
                text: pRange.map { joined($0.map { p.words[$0] }) } ?? "", positions: nil
            )]
            for other in inputs.indices where other != primary {
                guard let pairs = alignments[other] else { continue }
                let own = members.filter { $0.other == other }
                var first = own.map(\.first).min()
                var last = own.map(\.last).max()
                if let pRange {
                    if let a = pairs.firstIndex(where: { $0.0.map(pRange.contains) ?? false }) { first = min(first ?? a, a) }
                    if let b = pairs.lastIndex(where: { $0.0.map(pRange.contains) ?? false }) { last = max(last ?? b, b) }
                }
                // An other that didn't dispute this place reads it only if
                // it was recording then.
                if own.isEmpty, !inputs[other].recording(at: (start + end) / 2 - offset[other]) { continue }
                guard let first, let last else {
                    readings.append(Reading(recording: other, words: [], anchor: -1, text: "", positions: nil))
                    continue
                }
                let words = pairs[first...last].compactMap(\.1)
                let anchor = pairs[..<first].last(where: { $0.0 != nil })?.0 ?? -1
                readings.append(Reading(
                    recording: other, words: words, anchor: anchor,
                    text: joined(words.map { inputs[other].words[$0] }), positions: first...last
                ))
                if !own.isEmpty {
                    for oi in words {
                        start = min(start, inputs[other].words[oi].start + offset[other])
                        end = max(end, inputs[other].words[oi].end + offset[other])
                    }
                }
            }
            if Set(readings.map { token($0.text) }).count < 2 { continue }
            let clarities = readings.map { clarityOf($0.recording, start - offset[$0.recording], end - offset[$0.recording]) }
            let speaker: String = pRange.map { p.wordSpeakers[$0.lowerBound] }
                ?? readings.dropFirst().lazy.compactMap { r in r.words.first.flatMap { mapping[r.recording]?[inputs[r.recording].wordSpeakers[$0]] } }.first
                ?? MeetingAligner.unknownSpeakerKey
            let id = "P\(passages.count + 1)"
            var status = MeetingPassage.Status.settled
            var chosenText: String
            var reason: String
            // What replaces the primary's words, when anything does.
            var replacement: (anchor: Int, items: [(word: MeetingWord, speaker: String, from: Int, open: String?)])?

            if readings.count < 3 {
                let verdict = decide(
                    readings.map(\.text), devices: readings.map { inputs[$0.recording].device },
                    recordings: readings.map(\.recording), speaker: speaker, clarities: clarities,
                    nearest: nearest, label: p.speakers.first { $0.key == speaker }?.label
                )
                reason = verdict.reason
                chosenText = readings[verdict.winner].text
                if verdict.open {
                    status = .open
                    readings[0].words.forEach { if openAt[$0] == nil { openAt[$0] = id } }
                } else if verdict.winner != 0 {
                    let w = readings[verdict.winner]
                    replacement = (w.anchor, w.words.map { let x = otherWord(w.recording, $0); return (x.word, x.speaker, x.from, nil) })
                }
            } else {
                // Three or more readings: settle word by word, so one
                // device's slip doesn't outvote two that agree on the rest.
                // The readings are lined up word by word first (each onto
                // the slots so far, matching any reading's word there).
                func text(_ r: Int, _ index: Int) -> String {
                    r == 0 ? p.words[index].text : inputs[readings[r].recording].words[index].text
                }
                var slots: [[Int?]] = readings[0].words.map { [$0] + Array(repeating: nil, count: readings.count - 1) }
                for r in readings.indices.dropFirst() {
                    slots = lineUp(slots, reading: r, words: readings[r].words, width: readings.count, token: { token(text($0, $1)) })
                }
                let slotWords: [[[Int]]] = slots.map { slot in slot.map { $0.map { [$0] } ?? [] } }
                func item(_ r: Int, _ index: Int) -> (word: MeetingWord, speaker: String, from: Int) {
                    if r == 0 {
                        var w = p.words[index]
                        w.start += offset[primary]
                        w.end += offset[primary]
                        return (w, p.wordSpeakers[index], primary)
                    }
                    return otherWord(readings[r].recording, index)
                }
                var items: [(word: MeetingWord, speaker: String, from: Int, open: String?)] = []
                var reasons: [String] = []
                var changed = false
                for slot in slotWords {
                    let texts = readings.indices.map { r in joined(slot[r].map { r == 0 ? p.words[$0] : inputs[readings[r].recording].words[$0] }) }
                    var winner = 0
                    var slotOpen = false
                    if Set(texts.map(token)).count > 1 {
                        let words = readings.indices.flatMap { r in slot[r].map { item(r, $0).word } }
                        let a = words.map(\.start).min() ?? start, b = words.map(\.end).max() ?? end
                        let who = slot[0].first.map { p.wordSpeakers[$0] } ?? speaker
                        let verdict = decide(
                            texts, devices: readings.map { inputs[$0.recording].device },
                            recordings: readings.map(\.recording), speaker: who,
                            clarities: readings.map { clarityOf($0.recording, a - offset[$0.recording], b - offset[$0.recording]) },
                            nearest: nearest, label: p.speakers.first { $0.key == who }?.label
                        )
                        if !reasons.contains(verdict.reason) { reasons.append(verdict.reason) }
                        winner = verdict.winner
                        slotOpen = verdict.open
                    }
                    if winner != 0 { changed = true }
                    for index in slot[winner] {
                        let x = item(winner, index)
                        items.append((x.word, x.speaker, x.from, slotOpen ? id : nil))
                    }
                    if slotOpen { status = .open }
                }
                chosenText = joined(items.map(\.word))
                reason = reasons.count == 1 ? reasons[0] : "Settled word by word: " + reasons.joined(separator: " ")
                if status == .open {
                    // Shown as one question with every reading.
                    reason = "The recordings disagree and none heard it clearly better."
                    items = items.map { ($0.word, $0.speaker, $0.from, id) }
                }
                if changed {
                    let anchor = pRange.map { $0.lowerBound - 1 } ?? (readings.dropFirst().first { !$0.words.isEmpty }?.anchor ?? -1)
                    replacement = (anchor, items)
                } else if status == .open {
                    readings[0].words.forEach { if openAt[$0] == nil { openAt[$0] = id } }
                }
            }
            passages.append(MeetingPassage(
                id: id, start: start, end: end, speakerKey: speaker,
                readings: readings.indices.map { r in
                    MeetingReading(
                        recordingID: inputs[readings[r].recording].recordingID,
                        device: inputs[readings[r].recording].device,
                        text: readings[r].text, clarity: clarities[r]
                    )
                },
                chosen: chosenText, status: status, reason: reason
            ))
            // Apply: when another device's reading wins, its words replace
            // the primary's, in the place the alignment put them.
            if let replacement {
                readings[0].words.forEach { dropped.insert($0) }
                inserts[replacement.anchor, default: []] += replacement.items
            }
        }

        // Combined words in order, with speakers on the primary's keys and
        // the open passage each primary word belongs to.
        var combined: [(word: MeetingWord, speaker: String, open: String?)] = []
        func emitInserts(_ key: Int) {
            for item in inserts[key] ?? [] {
                combined.append((item.word, item.speaker, item.open))
            }
        }
        emitInserts(-1)
        for (i, word) in p.words.enumerated() {
            if !dropped.contains(i) {
                var w = word
                w.start += offset[primary]
                w.end += offset[primary]
                combined.append((w, p.wordSpeakers[i], openAt[i]))
            }
            emitInserts(i)
        }
        emitInserts(p.words.count)

        // The other way round: which of each other recording's speakers
        // most of a primary speaker's words belong to. Two primary speakers
        // can share one there (the primary split one person in two).
        var reverse: [Int: [String: String]] = [:]
        for (other, table) in votes {
            reverse[other] = table.compactMapValues { row in row.max { $0.value < $1.value }?.key }
        }

        // Speakers: the primary's, plus any the others found that it didn't.
        var speakers: [MeetingCombinedSpeaker] = p.speakers.map { s in
            var keys = [p.recordingID: s.key]
            for other in inputs.indices where other != primary {
                if let oKey = reverse[other]?[s.key] ?? mapping[other]?.first(where: { $0.value == s.key })?.key {
                    keys[inputs[other].recordingID] = oKey
                }
            }
            // A device's owner label wins over "Speaker N".
            var label = s.label
            var owner = s.isOwner
            for (rid, oKey) in keys where rid != p.recordingID {
                if let input = inputs.first(where: { $0.recordingID == rid }),
                   let os = input.speakers.first(where: { $0.key == oKey }) {
                    if os.isOwner && !owner { owner = true; label = os.label }
                    if s.labelSource == "default" && os.labelSource != "default" && !owner { label = os.label }
                }
            }
            return MeetingCombinedSpeaker(key: s.key, label: label, isOwner: owner, nearestDevice: nil, keysByRecording: keys)
        }
        let known = Set(speakers.map(\.key))
        for item in combined where !known.contains(item.speaker) && !speakers.contains(where: { $0.key == item.speaker }) {
            speakers.append(MeetingCombinedSpeaker(
                key: item.speaker, label: "Speaker \(speakers.count + 1)", isOwner: false,
                nearestDevice: nil, keysByRecording: [:]
            ))
        }
        // Nearest device: where each speaker's words were loudest above
        // that device's noise floor.
        if inputs.count > 1 {
            for index in speakers.indices {
                var totals: [Int: (Double, Int)] = [:]
                for item in combined where item.speaker == speakers[index].key {
                    for (r, input) in inputs.enumerated() {
                        let local = (item.word.start - offset[r], item.word.end - offset[r])
                        guard input.recording(at: local.0), input.recording(at: local.1),
                              let c = clarityOf(r, local.0, local.1) else { continue }
                        totals[r, default: (0, 0)].0 += c
                        totals[r, default: (0, 0)].1 += 1
                    }
                }
                let means = totals.compactMapValues { $0.1 >= 5 ? $0.0 / Double($0.1) : nil }
                let ranked = means.sorted { $0.value > $1.value }
                if ranked.count >= 2, ranked[0].value - ranked[1].value >= 3 {
                    speakers[index].nearestDevice = inputs[ranked[0].key].device
                } else if ranked.count == 1 {
                    speakers[index].nearestDevice = inputs[ranked[0].key].device
                }
            }
        }

        // One person can appear as two speakers (a recording split them):
        // owners with the same name are one person.
        var sameAs: [String: String] = [:]
        for speaker in speakers where speaker.isOwner {
            if let first = speakers.first(where: { $0.isOwner && $0.label == speaker.label }), first.key != speaker.key {
                sameAs[speaker.key] = first.key
            }
        }
        if !sameAs.isEmpty {
            combined = combined.map { ($0.word, sameAs[$0.speaker] ?? $0.speaker, $0.open) }
            for index in speakers.indices {
                guard let target = sameAs[speakers[index].key],
                      let into = speakers.firstIndex(where: { $0.key == target }) else { continue }
                speakers[into].keysByRecording.merge(speakers[index].keysByRecording) { a, _ in a }
            }
            passages = passages.map { var x = $0; x.speakerKey = sameAs[x.speakerKey] ?? x.speakerKey; return x }
        }

        // Open passages written inline as ⟦device: reading | ...⟧.
        var markup: [String: String] = [:]
        for passage in passages where passage.status == .open {
            markup[passage.id] = "⟦" + passage.readings
                .map { "\($0.device): \($0.text.isEmpty ? "…" : $0.text)" }
                .joined(separator: " | ") + "⟧"
        }
        let (turns, markedText) = makeTurns(combined, markup: markup)
        let used = Set(turns.map(\.speakerKey))
        speakers.removeAll { !used.contains($0.key) }

        let checkable = covered.enumerated().filter { $0.element && !fillers.contains(token(p.words[$0.offset].text)) }
        let agreement = checkable.isEmpty ? 0 : Double(checkable.filter { confirmed[$0.offset] }.count) / Double(checkable.count)
        var warnings: [String] = []
        if inputs.contains(where: { !$0.separated }) && !inputs.contains(where: \.separated) {
            warnings.append("No recording separated speakers, so the combined transcript has one speaker.")
        }
        return MeetingCombined(
            title: title,
            startedAt: origin,
            recordings: inputs.indices.map { i in
                MeetingCombinedRecording(
                    recordingID: inputs[i].recordingID,
                    device: inputs[i].device,
                    offsetSeconds: offset[i],
                    offsetSource: i < offsetSources.count ? offsetSources[i] : "clock",
                    words: inputs[i].words.count,
                    primary: i == primary
                )
            },
            speakers: speakers,
            turns: turns,
            passages: passages.sorted { $0.start < $1.start },
            markedText: markedText,
            agreement: agreement,
            warnings: warnings
        )
    }

    // MARK: Alignment

    /// Aligns two word sequences, matching only words within `matchWindow`
    /// seconds of each other. Returns (primary index?, other index?) pairs
    /// in time order. Dynamic programming over a band that follows time, so
    /// an hour-long meeting stays cheap.
    static func align(
        pTimes: [Double], pWords: [MeetingWord],
        oTimes: [Double], oWords: [MeetingWord],
        window: Double = matchWindow
    ) -> [(Int?, Int?)] {
        let n = pWords.count, m = oWords.count
        if n == 0 { return (0..<m).map { (nil, $0) } }
        if m == 0 { return (0..<n).map { ($0, nil) } }
        let pTok = pWords.map { token($0.text) }
        let oTok = oWords.map { token($0.text) }
        // Band: for primary row i, other columns whose time is near.
        let reach = window * 2
        var lo = [Int](repeating: 0, count: n + 1)
        var hi = [Int](repeating: 0, count: n + 1)
        var a = 0, b = 0
        for i in 0..<n {
            while a < m && oTimes[a] < pTimes[i] - reach { a += 1 }
            if b < a { b = a }
            while b < m && oTimes[b] <= pTimes[i] + reach { b += 1 }
            lo[i + 1] = a
            hi[i + 1] = b   // exclusive
        }
        // Rows must connect (each starts no later than the previous one
        // ends), so the path can cross stretches where the band is empty.
        // (Starting every row at column 0 instead made this quadratic: an
        // hour-long meeting took hundreds of MB.)
        lo[0] = 0
        hi[0] = 0
        for i in 1...n {
            lo[i] = min(lo[i], hi[i - 1])
            hi[i] = max(hi[i], hi[i - 1], lo[i])
        }
        hi[n] = m
        let gap = 1.0
        func sub(_ i: Int, _ j: Int) -> Double {
            let apart = abs(pTimes[i] - oTimes[j])
            if apart > window { return 3 }
            // Different words are one mishearing only when close in time;
            // further apart, each is more likely heard by one side only.
            return pTok[i] == oTok[j] ? 0 : min(3, 1.2 + 0.25 * apart)
        }
        // Row i holds columns lo[i]...hi[i], stored flat from base[i].
        var base = [Int](repeating: 0, count: n + 2)
        for i in 0...n { base[i + 1] = base[i] + hi[i] - lo[i] + 1 }
        var cost = [Double](repeating: .infinity, count: base[n + 1])
        var move = [UInt8](repeating: 0, count: base[n + 1])   // 0 diag, 1 up (primary only), 2 left (other only)
        for i in 0...n {
            let width = hi[i] - lo[i] + 1
            let row = base[i]
            for k in 0..<width {
                let j = lo[i] + k
                if i == 0 {
                    cost[row + k] = Double(j) * gap
                    move[row + k] = 2
                    continue
                }
                var best = Double.infinity, how: UInt8 = 1
                let prev = base[i - 1] - lo[i - 1]
                // up: (i-1, j)
                if j >= lo[i - 1] && j <= hi[i - 1] {
                    let c = cost[prev + j] + gap
                    if c < best { best = c; how = 1 }
                }
                // diag: (i-1, j-1)
                if j >= 1 && j - 1 >= lo[i - 1] && j - 1 <= hi[i - 1] {
                    let c = cost[prev + j - 1] + sub(i - 1, j - 1)
                    if c < best { best = c; how = 0 }
                }
                // left: (i, j-1)
                if k >= 1 {
                    let c = cost[row + k - 1] + gap
                    if c < best { best = c; how = 2 }
                }
                cost[row + k] = best
                move[row + k] = how
            }
        }
        var pairs: [(Int?, Int?)] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            let how: UInt8 = i == 0 ? 2 : move[base[i] + j - lo[i]]
            switch how {
            case 0:
                pairs.append((i - 1, j - 1)); i -= 1; j -= 1
            case 1:
                pairs.append((i - 1, nil)); i -= 1
            default:
                pairs.append((nil, j - 1)); j -= 1
            }
        }
        return pairs.reversed()
    }

    // MARK: Helpers

    /// Lines one more reading's words up with `slots` (each slot: a word
    /// index per reading, or nil), by edit distance on their tokens: a word
    /// matches a slot holding the same word in any reading. Unmatched words
    /// become new slots.
    static func lineUp(
        _ slots: [[Int?]], reading r: Int, words: [Int], width: Int, token: (Int, Int) -> String
    ) -> [[Int?]] {
        let n = slots.count, m = words.count
        let slotTokens = slots.map { slot in Set(slot.indices.compactMap { k in slot[k].map { token(k, $0) } }) }
        let wordTokens = words.map { token(r, $0) }
        var cost = Array(repeating: Array(repeating: 0.0, count: m + 1), count: n + 1)
        for i in 0...n { cost[i][0] = Double(i) }
        for j in 0...m { cost[0][j] = Double(j) }
        if n > 0 && m > 0 {
            for i in 1...n {
                for j in 1...m {
                    let same = slotTokens[i - 1].contains(wordTokens[j - 1])
                    cost[i][j] = min(cost[i - 1][j - 1] + (same ? 0 : 1), cost[i - 1][j] + 1, cost[i][j - 1] + 1)
                }
            }
        }
        var out: [[Int?]] = []
        var i = n, j = m
        let empty = Array<Int?>(repeating: nil, count: width)
        while i > 0 || j > 0 {
            if i > 0, j > 0, cost[i][j] == cost[i - 1][j - 1] + (slotTokens[i - 1].contains(wordTokens[j - 1]) ? 0 : 1) {
                var slot = slots[i - 1]; slot[r] = words[j - 1]; out.append(slot); i -= 1; j -= 1
            } else if i > 0, cost[i][j] == cost[i - 1][j] + 1 {
                out.append(slots[i - 1]); i -= 1
            } else {
                var slot = empty; slot[r] = words[j - 1]; out.append(slot); j -= 1
            }
        }
        return out.reversed()
    }

    /// Settles one disputed place from its readings (index 0 is the
    /// primary's): only some heard anything, and they agree; else most of
    /// the recordings agree; else the device nearest the speaker; else the
    /// one that heard it clearly louder; else it stays open.
    static func decide(
        _ texts: [String], devices: [String], recordings: [Int], speaker: String,
        clarities: [Double?], nearest: [String: (recording: Int, margin: Double)], label: String?
    ) -> (winner: Int, open: Bool, reason: String) {
        func names(_ indices: [Int]) -> String {
            let names = indices.map { devices[$0] }
            if names.count <= 2 { return names.joined(separator: " and the ") }
            return names.dropLast().joined(separator: ", the ") + " and the " + names.last!
        }
        // Readings with words in them (filler doesn't count), grouped by
        // what they say.
        let heard = texts.indices.filter { !texts[$0].isEmpty && !isFillerOnly(texts[$0]) }
        var sayings: [String: [Int]] = [:]
        for r in heard { sayings[token(texts[r]), default: []].append(r) }
        let ranked = sayings.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0[0] < $1[0] }
        // The primary's words when they say the same as the winner.
        func prefer(_ group: [Int]) -> Int { group.contains(0) ? 0 : group[0] }
        if ranked.count <= 1 {
            let winner = ranked.first.map(prefer) ?? (texts.count > 1 ? 1 : 0)
            return (winner, false, "Only the \(names(ranked.first ?? [winner])) heard this.")
        }
        if ranked[0].count >= 2, ranked[0].count > ranked[1].count {
            return (prefer(ranked[0]), false, "\(ranked[0].count) of \(heard.count) recordings heard this (the \(names(ranked[0]))).")
        }
        if let near = nearest[speaker], near.margin >= clarityMargin,
           let r = heard.first(where: { recordings[$0] == near.recording }) {
            let device = devices[r]
            return (r, false, "The \(device) is nearer to \(label ?? "the speaker") (hears them \(Int(near.margin.rounded())) dB more clearly).")
        }
        if heard.allSatisfy({ clarities[$0] != nil }),
           let best = heard.max(by: { clarities[$0]! < clarities[$1]! }),
           let next = heard.filter({ token(texts[$0]) != token(texts[best]) }).map({ clarities[$0]! }).max(),
           clarities[best]! - next >= clarityMargin {
            return (best, false, "The \(devices[best]) heard this \(Int((clarities[best]! - next).rounded())) dB more clearly.")
        }
        return (0, true, texts.count > 2
            ? "The recordings disagree and none heard it clearly better."
            : "The recordings disagree and neither heard it clearly better.")
    }

    /// One other recording's disagreement with the primary: positions
    /// `first...last` in their alignment, the primary words in it, and the
    /// primary word it follows (-1: before the first).
    struct Dispute {
        var other: Int
        var first: Int
        var last: Int
        var pIdx: [Int]
        var anchor: Int
        var start: Double
        var end: Double
    }

    /// Disputes about the same place, from different recordings, grouped
    /// (same primary words, or overlapping in time); in order. With one
    /// other recording each dispute is its own group.
    /// (`loose`: recordings with estimated word times, whose disputes
    /// count as overlapping within 2 s.)
    static func groupDisputes(_ disputes: [Dispute], othersCount: Int, loose: Set<Int> = []) -> [[Int]] {
        guard othersCount > 1 else { return disputes.indices.map { [$0] } }
        var parent = Array(disputes.indices)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        func span(_ d: Dispute) -> (Double, Double) {
            guard let a = d.pIdx.min(), let b = d.pIdx.max() else { return (Double(d.anchor) + 0.5, Double(d.anchor) + 0.5) }
            return (Double(a), Double(b))
        }
        // Sorted by start time; a dispute is compared with the earlier
        // ones that end near it or share its primary words.
        let order = disputes.indices.sorted { disputes[$0].start < disputes[$1].start }
        for (n, i) in order.enumerated() {
            let d = disputes[i]
            let (b0, b1) = span(d)
            for j in order[..<n].reversed() where disputes[j].other != d.other {
                let (a0, a1) = span(disputes[j])
                let sameWords = a0 <= b1 && b0 <= a1
                let slack = loose.contains(d.other) || loose.contains(disputes[j].other) ? 2.0 : 0
                let sameTime = disputes[j].start <= d.end + slack && d.start <= disputes[j].end + slack
                if sameWords || sameTime { parent[find(i)] = find(j) }
            }
        }
        var groups: [Int: [Int]] = [:]
        for i in disputes.indices { groups[find(i), default: []].append(i) }
        return groups.values.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }

    private static func isMatch(_ pair: (Int?, Int?), _ p: MeetingCombineInput, _ o: MeetingCombineInput) -> Bool {
        guard let pi = pair.0, let oi = pair.1 else { return false }
        return token(p.words[pi].text) == token(o.words[oi].text)
    }

    private static func isFillerOnly(_ text: String) -> Bool {
        text.split(whereSeparator: \.isWhitespace).allSatisfy { fillers.contains(token(String($0))) }
    }

    static func joined(_ words: [MeetingWord]) -> String {
        words.map(\.text).joined().trimmingCharacters(in: .whitespaces)
    }

    private static func clarity(_ input: MeetingCombineInput, floor: Float, _ start: Double, _ end: Double) -> Double? {
        guard let level = input.level(start, end) else { return nil }
        return Double(level - floor)
    }

    /// Consecutive words by one speaker become a turn; a pause of 2 s or
    /// more starts a new one. Also returns each turn's text with open
    /// passages replaced by their `markup`.
    static func makeTurns(
        _ words: [(word: MeetingWord, speaker: String, open: String?)],
        markup: [String: String] = [:]
    ) -> ([MeetingTurn], [String]) {
        var turns: [MeetingTurn] = []
        var marked: [String] = []
        var text = ""
        var markedLine = ""
        var lastOpen: String?
        var key: String?
        var start = 0.0, end = 0.0
        func flush() {
            if let key, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                turns.append(MeetingTurn(
                    id: "c\(turns.count + 1)", speakerKey: key, start: start, end: end,
                    text: text.trimmingCharacters(in: .whitespaces)
                ))
                marked.append(markedLine.trimmingCharacters(in: .whitespaces))
            }
            text = ""
            markedLine = ""
            lastOpen = nil
        }
        func append(_ piece: String, to line: inout String) {
            line += line.isEmpty ? piece.trimmingCharacters(in: .whitespaces) : piece
        }
        // Already in spoken order; re-sorting by start time would
        // interleave two recognizers' slightly different timings.
        for item in words {
            if item.speaker != key || item.word.start - end >= 2 {
                flush()
                key = item.speaker
                start = item.word.start
            }
            append(item.word.text, to: &text)
            if let open = item.open, let mark = markup[open] {
                if open != lastOpen { append(" " + mark, to: &markedLine) }
            } else {
                append(item.word.text, to: &markedLine)
            }
            lastOpen = item.open
            end = max(end, item.word.end)
        }
        flush()
        return (turns, marked)
    }
}

/// Markdown for a combined meeting: the transcript, with what's still open
/// marked inline and listed at the end.
public enum MeetingCombinedMarkdown {
    public static func render(_ combined: MeetingCombined) -> String {
        var lines: [String] = ["# \(combined.title) (combined)", ""]
        let first = combined.recordings.map(\.offsetSeconds).min() ?? 0
        let devices = combined.recordings.map { r in
            var parts = ["\(r.words) words"]
            let late = r.offsetSeconds - first
            if late >= 0.01 {
                let how = r.offsetSource == "audio" ? "lined up by sound" : "lined up by clock"
                parts.append(String(format: "started %.1f s later, %@", late, how))
            } else {
                parts.append("started first")
            }
            if r.primary { parts.append("main") }
            return "\(r.device) (\(parts.joined(separator: ", ")))"
        }
        lines.append("- **Recordings:** " + devices.joined(separator: "; "))
        let settled = combined.passages.filter { $0.status == .settled }.count
        lines.append(String(
            format: "- **Agreement:** %.0f%% of words confirmed by another recording; %d disagreement(s) settled from the recordings, %d open",
            combined.agreement * 100, settled, combined.openPassages.count
        ))
        let near = combined.speakers.compactMap { s in s.nearestDevice.map { "\(s.label) → \($0)" } }
        if !near.isEmpty { lines.append("- **Nearest device:** " + near.joined(separator: "; ")) }
        for warning in combined.warnings { lines.append("> ⚠️ \(warning)") }
        lines += ["", "## Transcript", ""]
        let labels = Dictionary(uniqueKeysWithValues: combined.speakers.map { ($0.key, $0.label) })
        for (index, turn) in combined.turns.enumerated() {
            let text = combined.markedText.flatMap { index < $0.count ? $0[index] : nil } ?? turn.text
            let clock = String(format: "%02d:%02d", Int(turn.start) / 60, Int(turn.start) % 60)
            lines.append("**[\(clock)] \(labels[turn.speakerKey] ?? "Speaker"):** \(text)")
            lines.append("")
        }
        if !combined.openPassages.isEmpty {
            lines += ["## Open questions", ""]
            for passage in combined.openPassages {
                let clock = String(format: "%02d:%02d", Int(passage.start) / 60, Int(passage.start) % 60)
                let options = passage.readings.map { "\($0.device) heard “\($0.text)”" }.joined(separator: ", ")
                lines.append("- **\(passage.id)** [\(clock)] \(labels[passage.speakerKey] ?? "Speaker"): \(options)")
            }
            lines.append("")
        }
        let settledList = combined.passages.filter { $0.status == .settled }
        if !settledList.isEmpty {
            lines += ["## Settled from the recordings", ""]
            for passage in settledList {
                let clock = String(format: "%02d:%02d", Int(passage.start) / 60, Int(passage.start) % 60)
                lines.append("- [\(clock)] “\(passage.chosen)”: \(passage.reason)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}
