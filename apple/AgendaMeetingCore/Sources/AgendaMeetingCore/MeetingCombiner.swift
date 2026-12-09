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
        let p = inputs[primary]
        let pTimes = p.words.map { (($0.start + $0.end) / 2) + offset[primary] }

        var passages: [MeetingPassage] = []
        // For each primary word: replacement text (nil keeps it) and
        // whether another recording confirmed it.
        var confirmed = Array(repeating: false, count: p.words.count)
        var covered = Array(repeating: false, count: p.words.count)
        // Words to insert after primary index (or -1 = before the first).
        var inserts: [Int: [(word: MeetingWord, speaker: String, from: Int)]] = [:]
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
            let span = (offset[other], offset[other] + o.duration)
            for (i, t) in pTimes.enumerated() where t >= span.0 && t <= span.1 {
                covered[i] = true
            }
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
        // after it stopped, is simply its words.
        for other in inputs.indices where other != primary {
            inserts[-1, default: []] += (before[other] ?? []).map { otherWord(other, $0) }
            inserts[p.words.count - 1, default: []] += (after[other] ?? []).map { otherWord(other, $0) }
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
                    guard a >= 0, b <= input.duration, let c = clarity(input, a, b) else { continue }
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
        for other in inputs.indices where other != primary {
            let o = inputs[other]
            guard let pairs = alignments[other] else { continue }
            func same(_ pair: (Int?, Int?)) -> Bool {
                if let pi = pair.0, let oi = pair.1 {
                    return token(p.words[pi].text) == token(o.words[oi].text)
                } else if let pi = pair.0 {
                    // Primary-only word: no dispute where the other device
                    // wasn't recording, or for filler.
                    return !covered[pi] || fillers.contains(token(p.words[pi].text))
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
                let pText = joined(pIdx.map { p.words[$0] })
                let oText = joined(oIdx.map { o.words[$0] })
                if token(pText) == token(oText) { continue }
                let times = run.map { time(pairs[$0]) }
                let start = (pIdx.map { p.words[$0].start + offset[primary] } + oIdx.map { o.words[$0].start + offset[other] }).min() ?? times.min() ?? 0
                let end = (pIdx.map { p.words[$0].end + offset[primary] } + oIdx.map { o.words[$0].end + offset[other] }).max() ?? times.max() ?? start
                let pClarity = clarity(p, start - offset[primary], end - offset[primary])
                let oClarity = clarity(o, start - offset[other], end - offset[other])
                let oSpeaker: String? = oIdx.first.flatMap { mapping[other]?[o.wordSpeakers[$0]] }
                let speaker = pIdx.first.map { p.wordSpeakers[$0] } ?? oSpeaker ?? MeetingAligner.unknownSpeakerKey
                let readings = [
                    MeetingReading(recordingID: p.recordingID, device: p.device, text: pText, clarity: pClarity),
                    MeetingReading(recordingID: o.recordingID, device: o.device, text: oText, clarity: oClarity),
                ]
                let id = "P\(passages.count + 1)"
                var status = MeetingPassage.Status.open
                var chosen = pText
                var reason = "The recordings disagree and neither heard it clearly better."
                if pText.isEmpty || isFillerOnly(pText) {
                    status = .settled
                    chosen = oText
                    reason = "Only the \(o.device) heard this."
                } else if oText.isEmpty || isFillerOnly(oText) {
                    status = .settled
                    reason = "Only the \(p.device) heard this."
                } else if let near = nearest[speaker], near.margin >= clarityMargin,
                          near.recording == primary || near.recording == other {
                    status = .settled
                    let device = inputs[near.recording].device
                    chosen = near.recording == primary ? pText : oText
                    let label = p.speakers.first { $0.key == speaker }?.label ?? "the speaker"
                    reason = "The \(device) is nearer to \(label) (hears them \(Int(near.margin.rounded())) dB more clearly)."
                } else if let a = pClarity, let b = oClarity, abs(a - b) >= clarityMargin {
                    status = .settled
                    chosen = a > b ? pText : oText
                    reason = "The \(a > b ? p.device : o.device) heard this \(Int(abs(a - b).rounded())) dB more clearly."
                }
                passages.append(MeetingPassage(
                    id: id, start: start, end: end, speakerKey: speaker,
                    readings: readings, chosen: chosen, status: status, reason: reason
                ))
                if status == .open {
                    pIdx.forEach { if openAt[$0] == nil { openAt[$0] = id } }
                }
                // Apply: when another device's reading wins, its words
                // replace the primary's, in the place the alignment put them.
                if chosen != pText {
                    pIdx.forEach { dropped.insert($0) }
                    let anchor = pairs[..<run[0]].last(where: { $0.0 != nil })?.0 ?? -1
                    inserts[anchor, default: []] += oIdx.map { otherWord(other, $0) }
                }
            }
        }

        // Combined words in order, with speakers on the primary's keys and
        // the open passage each primary word belongs to.
        var combined: [(word: MeetingWord, speaker: String, open: String?)] = []
        func emitInserts(_ key: Int) {
            for item in inserts[key] ?? [] {
                combined.append((item.word, item.speaker, nil))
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
                        guard local.0 >= 0, local.1 <= input.duration, let c = clarity(input, local.0, local.1) else { continue }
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
        // Full rows are needed where the band is empty, so make every row
        // span at least from the previous row's lo (monotone corridor).
        lo[0] = 0
        hi[0] = 0
        for i in 1...n {
            lo[i] = min(lo[i], lo[i - 1])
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
        // cost[i][j - lo[i]] for j in lo[i]...hi[i]
        var cost: [[Double]] = []
        var move: [[UInt8]] = []   // 0 diag, 1 up (primary only), 2 left (other only)
        cost.reserveCapacity(n + 1)
        for i in 0...n {
            let width = hi[i] - lo[i] + 1
            var row = [Double](repeating: .infinity, count: width)
            var mv = [UInt8](repeating: 0, count: width)
            for k in 0..<width {
                let j = lo[i] + k
                if i == 0 {
                    row[k] = Double(j) * gap
                    mv[k] = 2
                    continue
                }
                var best = Double.infinity, how: UInt8 = 1
                // up: (i-1, j)
                if j >= lo[i - 1] && j <= hi[i - 1] {
                    let c = cost[i - 1][j - lo[i - 1]] + gap
                    if c < best { best = c; how = 1 }
                }
                // diag: (i-1, j-1)
                if j >= 1 && j - 1 >= lo[i - 1] && j - 1 <= hi[i - 1] {
                    let c = cost[i - 1][j - 1 - lo[i - 1]] + sub(i - 1, j - 1)
                    if c < best { best = c; how = 0 }
                }
                // left: (i, j-1)
                if k >= 1 {
                    let c = row[k - 1] + gap
                    if c < best { best = c; how = 2 }
                }
                row[k] = best
                mv[k] = how
            }
            cost.append(row)
            move.append(mv)
        }
        var pairs: [(Int?, Int?)] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            let how: UInt8 = i == 0 ? 2 : move[i][j - lo[i]]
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

    private static func clarity(_ input: MeetingCombineInput, _ start: Double, _ end: Double) -> Double? {
        guard let level = input.level(start, end) else { return nil }
        return Double(level - input.noiseFloor)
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
