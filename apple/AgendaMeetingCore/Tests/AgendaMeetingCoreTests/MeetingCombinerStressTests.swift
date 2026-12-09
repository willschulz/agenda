import XCTest
@testable import AgendaMeetingCore

/// Scenarios the two-device tests don't cover: three devices, a device that
/// drops out or pauses, an hour-long meeting, quiet and deaf devices, and
/// identical recordings. Each meeting is synthetic: a seeded script of
/// words, "heard" by each device with its own start, stop, pauses, level
/// and mistakes, on its own timeline.
final class MeetingCombinerStressTests: XCTestCase {
    // MARK: Synthetic meetings

    struct Rng {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    }

    struct SpokenWord {
        var text: String
        var start: Double
        var end: Double
        var speaker: Int
    }

    /// `minutes` of conversation among `speakers` people: lines of 4-18
    /// words of 0.15-0.55 s, a short pause between lines.
    static func script(minutes: Double, speakers: Int = 2, seed: UInt64 = 1) -> [SpokenWord] {
        var rng = Rng(state: seed)
        let common = ["the", "and", "to", "of", "a", "we", "it", "that", "is", "so", "in", "for", "this", "you"]
        let syllables = ["ka", "lo", "mi", "ren", "tu", "sa", "vel", "dor", "pi", "nek", "ar", "bo", "lin", "tes", "qua", "mor"]
        var words: [SpokenWord] = []
        var t = 0.6
        var speaker = 0
        while t < minutes * 60 {
            let count = 4 + rng.int(15)
            for _ in 0..<count {
                let text: String
                if rng.unit() < 0.3 {
                    text = common[rng.int(common.count)]
                } else {
                    text = (0..<(2 + rng.int(2))).map { _ in syllables[rng.int(syllables.count)] }.joined()
                }
                // Words of uneven length with uneven gaps, as speech has.
                let length = 0.15 + 0.4 * rng.unit()
                words.append(SpokenWord(text: text, start: t, end: t + length, speaker: speaker))
                t += length + 0.04 + 0.25 * rng.unit() * rng.unit()
            }
            t += 0.5 + rng.unit()
            speaker = (speaker + 1 + (speakers > 2 ? rng.int(speakers - 1) : 0)) % speakers
        }
        return words
    }

    /// How one device heard the meeting. Times are on the combined timeline.
    struct Device {
        var id: String
        /// When it started recording.
        var start: Double = 0
        /// When it stopped (nil: heard to the end).
        var stop: Double?
        /// Paused at `at` for `length` seconds (the file skips that time).
        var pauses: [(at: Double, length: Double)] = []
        /// Recording, but heard nothing (in a pocket, muted).
        var deaf: [(from: Double, to: Double)] = []
        /// Share of words misheard (each mistake is this device's own).
        var errors: Double = 0
        /// Whether its mistakes are only in the speech of people it isn't
        /// next to (as with real devices), at twice the rate.
        var errorsOnlyFar = true
        /// The speaker it sits next to (louder on this device).
        var near: Int?
        /// dB added to everything it heard (negative: a quieter device).
        var gain: Float = 0
        /// Whether its word times are the recognizer's (else spread out).
        var timed = true
        var separated = true
        var seed: UInt64 = 7
    }

    /// The device's own timeline position for combined time `t`, or nil
    /// while it wasn't recording.
    static func local(_ d: Device, _ t: Double) -> Double? {
        if t < d.start { return nil }
        if let stop = d.stop, t > stop { return nil }
        var skipped = 0.0
        for p in d.pauses {
            if t >= p.at && t < p.at + p.length { return nil }
            if t >= p.at + p.length { skipped += p.length }
        }
        return t - d.start - skipped
    }

    static func hear(_ words: [SpokenWord], _ d: Device, speakers: Int = 2) -> MeetingCombineInput {
        hearing(words, d, speakers: speakers).input
    }

    /// The device's recording, and which of the meeting's words it heard
    /// right.
    static func hearing(_ words: [SpokenWord], _ d: Device, speakers: Int = 2) -> (input: MeetingCombineInput, right: Set<Int>) {
        var rng = Rng(state: d.seed)
        var right = Set<Int>()
        var heard: [MeetingWord] = []
        var keys: [String] = []
        var spans: [(Double, Double, Int)] = []
        for (index, w) in words.enumerated() {
            guard let a = local(d, w.start), let b = local(d, w.end) else { continue }
            if d.deaf.contains(where: { w.start >= $0.from && w.start < $0.to }) { continue }
            spans.append((a, b, w.speaker))
            var rate = d.errors
            if d.errorsOnlyFar, let near = d.near { rate = w.speaker == near ? 0 : 2 * d.errors }
            let roll = rng.unit()
            if roll < rate * 0.3 { continue }   // missed
            let text = roll < rate ? "\(w.text)x\(d.id.count)\(rng.int(9))" : w.text
            if text == w.text { right.insert(index) }
            heard.append(MeetingWord(text: " " + text, start: a, end: b))
            keys.append("\(d.id)-S\(w.speaker)")
        }
        let end = (d.stop ?? (words.last?.end ?? 0) + 1)
        let length = (local(d, end) ?? local(d, end - 1) ?? 0) + 1
        var levels = [Float](repeating: -62 + d.gain, count: max(0, Int(length * 100)))
        for f in levels.indices { levels[f] += Float(rng.unit()) * 2 }
        for (a, b, speaker) in spans {
            let level: Float = (d.near == nil ? -28 : (speaker == d.near ? -20 : -34)) + d.gain
            let lo = max(0, Int(a * 100)), hi = min(levels.count, Int(b * 100))
            if lo < hi { for f in lo..<hi { levels[f] = level + Float(rng.unit()) * 2 } }
        }
        if !d.timed {
            // Estimated times: each word drifts up to a few seconds within
            // its line, as when a turn's words are spread over the turn.
            heard = heard.enumerated().map { i, w in
                let shift = Double(i % 9) * 0.35 - 1.2
                return MeetingWord(text: w.text, start: max(0, w.start + shift), end: max(0, w.end + shift))
            }
        }
        return (MeetingCombineInput(
            recordingID: d.id,
            device: d.id,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000 + d.start),
            words: heard,
            wordSpeakers: keys,
            speakers: (0..<speakers).map { MeetingSpeaker(key: "\(d.id)-S\($0)", label: "Speaker \($0 + 1)") },
            separated: d.separated,
            timed: d.timed,
            levels: levels
        ), right)
    }

    static func tokens(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { MeetingCombiner.token(String($0)) }.filter { !$0.isEmpty }
    }

    /// Word error rate of `hyp` against `ref`.
    static func wer(_ ref: [String], _ hyp: [String]) -> Double {
        guard !ref.isEmpty else { return hyp.isEmpty ? 0 : 1 }
        var row = Array(0...hyp.count)
        for i in 1...ref.count {
            var prev = row[0]
            row[0] = i
            if hyp.isEmpty { continue }
            for j in 1...hyp.count {
                let keep = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (ref[i - 1] == hyp[j - 1] ? 0 : 1))
                prev = keep
            }
        }
        return Double(row[hyp.count]) / Double(ref.count)
    }

    struct Score: CustomStringConvertible {
        var wer: Double
        /// Share of words no device heard right: the best a combiner can do.
        var floor: Double
        var open: Int
        var passages: Int
        var agreement: Double
        var description: String {
            String(format: "WER %.3f (floor %.3f), %d open of %d passages, agreement %.3f", wer, floor, open, passages, agreement)
        }
    }

    /// Combines with the true offsets (each device's start) and scores the
    /// result against what at least one device was recording.
    static func run(
        _ words: [SpokenWord], _ devices: [Device], speakers: Int = 2,
        file: StaticString = #filePath, line: UInt = #line
    ) -> (MeetingCombined, Score) {
        let heard = devices.map { hearing(words, $0, speakers: speakers) }
        let inputs = heard.map(\.input)
        let offsets: [Double?] = devices.map { $0.start }
        let combined = MeetingCombiner.combine(inputs, title: "Stress", offsets: offsets)
        let audible = words.indices.filter { i in devices.contains { d in
            local(d, words[i].start) != nil && !d.deaf.contains { words[i].start >= $0.from && words[i].start < $0.to }
        } }
        let reference = audible.map { words[$0].text }
        let rightSomewhere = heard.reduce(Set<Int>()) { $0.union($1.right) }
        let hypothesis = combined.turns.flatMap { tokens($0.text) }
        let score = Score(
            wer: wer(reference, hypothesis),
            floor: Double(audible.filter { !rightSomewhere.contains($0) }.count) / Double(max(1, audible.count)),
            open: combined.openPassages.count,
            passages: combined.passages.count,
            agreement: combined.agreement
        )
        return (combined, score)
    }

    // MARK: Scenarios

    func testIdenticalRecordingsAgreeCompletely() {
        let words = Self.script(minutes: 3)
        for n in [2, 3] {
            let devices = (0..<n).map { Device(id: "D\($0)", start: Double($0) * 0.2) }
            let (combined, score) = Self.run(words, devices)
            print("identical x\(n): \(score)")
            XCTAssertEqual(combined.passages, [])
            XCTAssertEqual(score.agreement, 1, accuracy: 1e-9)
            XCTAssertEqual(score.wer, 0, accuracy: 1e-9)
        }
    }

    func testThreeDevicesSettleByMajorityWordByWord() {
        // Two iPhones and a Mac, each mishearing its own 6% of everyone's
        // words, each starting at a different time; one by each speaker.
        let words = Self.script(minutes: 6, speakers: 3)
        let devices = [
            Device(id: "Mac", start: 0, errors: 0.06, errorsOnlyFar: false, near: 0, seed: 1),
            Device(id: "iPhone", start: 4.2, errors: 0.06, errorsOnlyFar: false, near: 1, seed: 2),
            Device(id: "iPhone 2", start: 11.7, errors: 0.06, errorsOnlyFar: false, near: 2, seed: 3),
        ]
        let (combined, score) = Self.run(words, devices, speakers: 3)
        let (_, pair) = Self.run(words, Array(devices.prefix(2)), speakers: 3)
        print("three devices: \(score); first two only: \(pair)")
        XCTAssertLessThan(score.wer, score.floor + 0.015)
        XCTAssertLessThan(score.wer, pair.wer / 2)
        XCTAssertEqual(score.open, 0)
        XCTAssertTrue(combined.passages.contains { $0.reason.hasPrefix("2 of 3 recordings heard this") })
        // Every speaker is matched on all three devices.
        XCTAssertEqual(combined.speakers.count, 3)
        for s in combined.speakers { XCTAssertEqual(s.keysByRecording.count, 3, "\(s)") }
    }

    func testThreeDevicesWhatTwoHeardBeforeTheMainOneStartedIsNotDoubled() {
        // The Mac (separated, so the main one) starts 40 s in; both phones
        // heard those 40 s, and the end after the Mac stopped.
        let words = Self.script(minutes: 3)
        let devices = [
            Device(id: "iPhone", start: 0, separated: false, seed: 1),
            Device(id: "iPhone 2", start: 1.3, separated: false, seed: 2),
            Device(id: "Mac", start: 40, stop: 150, seed: 3),
        ]
        let (combined, score) = Self.run(words, devices)
        print("three devices, main one starts late and stops early: \(score)")
        XCTAssertEqual(combined.recordings.first(where: \.primary)?.device, "Mac")
        XCTAssertEqual(score.wer, 0, accuracy: 1e-9)
    }

    func testThreeDevicesWithOneOpenDisagreement() {
        // All three hear the same, except one word each hears differently
        // and none is nearer or louder: one open passage, all three readings.
        let words = Self.script(minutes: 1)
        var inputs = (0..<3).map { Self.hear(words, Device(id: "D\($0)", seed: UInt64($0))) }
        for r in 0..<3 { inputs[r].words[40].text = [" alpha", " beta", " gamma"][r] }
        let combined = MeetingCombiner.combine(inputs, title: "Stress", offsets: [0, 0, 0])
        XCTAssertEqual(combined.passages.count, 1)
        XCTAssertEqual(combined.openPassages.first?.readings.map(\.text), ["alpha", "beta", "gamma"])
        let marked = combined.markedText?.joined(separator: " ") ?? ""
        XCTAssertTrue(marked.contains("⟦D0: alpha | D1: beta | D2: gamma⟧"), marked)
        // Two of three agreeing settles it.
        inputs[2].words[40].text = " beta"
        let settled = MeetingCombiner.combine(inputs, title: "Stress", offsets: [0, 0, 0])
        XCTAssertEqual(settled.openPassages, [])
        XCTAssertEqual(settled.passages.first?.chosen, "beta")
        XCTAssertTrue(settled.turns.contains { $0.text.contains("beta") })
        XCTAssertFalse(settled.turns.contains { $0.text.contains("alpha") })
    }

    func testDeviceStopsPartWay() {
        // One recording stops at minute 10 of 30; then the main one does.
        let words = Self.script(minutes: 30)
        var devices = [
            Device(id: "Mac", errors: 0.03, near: 0, seed: 1),
            Device(id: "iPhone", start: 3.1, stop: 600, errors: 0.03, near: 1, seed: 2),
        ]
        let (_, score) = Self.run(words, devices)
        devices[0].stop = 600
        devices[1].stop = nil
        devices[1].separated = false
        let (combined, reverse) = Self.run(words, devices)
        print("stops at 10 of 30: \(score); the main one stops: \(reverse)")
        XCTAssertEqual(combined.recordings.first(where: \.primary)?.device, "Mac")
        XCTAssertLessThan(score.wer, score.floor + 0.005)
        XCTAssertLessThan(reverse.wer, reverse.floor + 0.005)
        XCTAssertEqual(score.open + reverse.open, 0)
    }

    func testPauseAndResumeKeepsLaterWordsAligned() {
        // The phone pauses at minute 10 for 5 minutes; its file skips that
        // time. The timeline finds the pause from the sound and puts it
        // back as a gap, so the words after it line up.
        let words = Self.script(minutes: 30)
        let devices = [
            Device(id: "Mac", errors: 0.03, near: 0, seed: 1),
            Device(id: "iPhone", start: 2.2, pauses: [(at: 600, length: 300)], errors: 0.03, near: 1, seed: 2),
        ]
        let heard = devices.map { Self.hearing(words, $0) }
        let inputs = heard.map(\.input)
        let reference = words.map(\.text)
        func wer(_ c: MeetingCombined) -> Double { Self.wer(reference, c.turns.flatMap { Self.tokens($0.text) }) }
        // One offset for the whole phone recording (as before).
        let naive = MeetingCombiner.combine(inputs, title: "Stress", offsets: [0, 2.2])
        // From the sound: offset, then the pause.
        let found = MeetingTimeline.offset(reference: inputs[0].levels, other: inputs[1].levels, rate: 100, prior: 2.0)!
        let segments = MeetingTimeline.segments(reference: inputs[0].levels, other: inputs[1].levels, rate: 100, offset: found)
        XCTAssertEqual(found.seconds, 2.2, accuracy: 0.02)
        XCTAssertEqual(segments.count, 2, "\(segments)")
        XCTAssertEqual(segments.last?.offset ?? 0, 302.2, accuracy: 0.05)
        XCTAssertEqual(segments.first?.end ?? 0, 600 - 2.2, accuracy: 1.5)
        let placed = MeetingTimeline.place(inputs, reference: 0, offsets: [0, found.seconds], segments: [nil, segments])
        let fixed = MeetingCombiner.combine(placed.inputs, title: "Stress", offsets: placed.offsets)
        print(String(format: "pause: one offset WER %.3f, %d open, agreement %.3f; with the gap WER %.3f, %d open, agreement %.3f; %@",
                     wer(naive), naive.openPassages.count, naive.agreement, wer(fixed), fixed.openPassages.count, fixed.agreement,
                     placed.notes.joined(separator: " ")))
        let floor = Double(words.indices.filter { i in !heard.contains { $0.right.contains(i) } }.count) / Double(words.count)
        XCTAssertLessThan(wer(fixed), floor + 0.005)
        XCTAssertEqual(fixed.openPassages.count, 0)
        XCTAssertGreaterThan(fixed.agreement, 0.9)
        XCTAssertEqual(placed.notes.count, 1)
    }

    func testTheReferencePausingMovesTheRestLater() {
        // This time the first recording (the reference) pauses for 2 min.
        let words = Self.script(minutes: 12)
        let devices = [
            Device(id: "Mac", pauses: [(at: 300, length: 120)], errors: 0.03, near: 0, seed: 1),
            Device(id: "iPhone", start: 1.5, errors: 0.03, near: 1, seed: 2),
        ]
        let inputs = devices.map { Self.hear(words, $0) }
        let found = MeetingTimeline.offset(reference: inputs[0].levels, other: inputs[1].levels, rate: 100, prior: 1.5)!
        let segments = MeetingTimeline.segments(reference: inputs[0].levels, other: inputs[1].levels, rate: 100, offset: found)
        XCTAssertEqual(segments.count, 2, "\(segments)")
        let placed = MeetingTimeline.place(inputs, reference: 0, offsets: [0, found.seconds], segments: [nil, segments])
        XCTAssertEqual(placed.offsets[1] ?? 0, 1.5, accuracy: 0.05)
        XCTAssertEqual(placed.inputs[0].gaps.count, 1)
        let combined = MeetingCombiner.combine(placed.inputs, title: "Stress", offsets: placed.offsets)
        let werValue = Self.wer(words.map(\.text), combined.turns.flatMap { Self.tokens($0.text) })
        print(String(format: "reference paused: WER %.3f, %d open, agreement %.3f", werValue, combined.openPassages.count, combined.agreement))
        XCTAssertLessThan(werValue, 0.01)
        XCTAssertEqual(combined.openPassages.count, 0)
    }

    func testOffsetsFromSound() {
        let words = Self.script(minutes: 45)
        let mac = Self.hear(words, Device(id: "Mac", near: 0, seed: 1))
        // Starts 20 minutes late, clock right.
        let late = Self.hear(words, Device(id: "iPhone", start: 1200.37, near: 1, seed: 2))
        var clock = Date()
        let lateFound = MeetingTimeline.offset(reference: mac.levels, other: late.levels, rate: 100, prior: 1200)
        let lateTime = Date().timeIntervalSince(clock)
        XCTAssertEqual(lateFound?.seconds ?? 0, 1200.37, accuracy: 0.02)
        // The same, with its clock 7 minutes off: found by the wide search.
        clock = Date()
        let wrongClock = MeetingTimeline.offset(reference: mac.levels, other: late.levels, rate: 100, prior: 1200 + 420)
        let wideTime = Date().timeIntervalSince(clock)
        XCTAssertEqual(wrongClock?.seconds ?? 0, 1200.37, accuracy: 0.02)
        // Much quieter (25 dB) and in another room's noise.
        let quiet = Self.hear(words, Device(id: "iPhone 2", start: 33.3, near: 1, gain: -25, seed: 3))
        XCTAssertEqual(MeetingTimeline.offset(reference: mac.levels, other: quiet.levels, rate: 100, prior: 30)?.seconds ?? 0, 33.3, accuracy: 0.02)
        // No pause: one segment.
        clock = Date()
        let one = MeetingTimeline.segments(reference: mac.levels, other: late.levels, rate: 100, offset: lateFound!)
        let segmentTime = Date().timeIntervalSince(clock)
        XCTAssertEqual(one.count, 1, "\(one)")
        print(String(format: "45 min: 20 min late found in %.2f s, clock 7 min off in %.2f s, segments in %.2f s", lateTime, wideTime, segmentTime))
        // Unrelated audio doesn't match.
        let other = Self.hear(Self.script(minutes: 10, seed: 99), Device(id: "Other", seed: 4))
        XCTAssertNil(MeetingTimeline.offset(reference: mac.levels, other: other.levels, rate: 100, prior: 0).flatMap {
            $0.score >= MeetingTimeline.minimumScore ? $0 : nil
        })
    }

    func testHourLongThreeDeviceMeetingIsQuick() {
        let words = Self.script(minutes: 65, speakers: 3)
        let devices = [
            Device(id: "Mac", errors: 0.04, near: 0, seed: 1),
            Device(id: "iPhone", start: 1200, errors: 0.04, near: 1, seed: 2),
            Device(id: "iPhone 2", start: 30, errors: 0.04, near: 2, timed: false, seed: 3),
        ]
        let clock = Date()
        let (combined, score) = Self.run(words, devices, speakers: 3)
        let seconds = Date().timeIntervalSince(clock)
        // Open questions come from the first 20 minutes, when the two
        // recording devices were both far from the speaker; with all three
        // recording, two always agree.
        let openWithThree = combined.openPassages.filter { $0.start > 1210 }.count
        print(String(format: "65 min, three devices (one 20 min late, one with estimated times): %@, %d open after all three were recording, in %.1f s",
                     score.description, openWithThree, seconds))
        XCTAssertLessThan(score.wer, score.floor + 0.01)
        XCTAssertLessThanOrEqual(openWithThree, 2)
        XCTAssertLessThan(seconds, 60)
    }

    func testQuietDeviceAndDeafStretches() {
        // The phone is 25 dB quieter, and heard nothing for 3 minutes (in a
        // pocket) while still recording.
        let words = Self.script(minutes: 8)
        let devices = [
            Device(id: "Mac", errors: 0.04, near: 0, seed: 1),
            Device(id: "iPhone", start: 5, deaf: [(from: 120, to: 300)], errors: 0.04, near: 1, gain: -25, seed: 2),
        ]
        let (combined, score) = Self.run(words, devices)
        print("quiet phone, deaf for 3 min: \(score)")
        XCTAssertLessThan(score.wer, score.floor + 0.005)
        XCTAssertEqual(score.open, 0)
        XCTAssertFalse(combined.passages.contains { $0.reason.contains("iPhone is nearer") && $0.start > 120 && $0.end < 300 })
    }
}
