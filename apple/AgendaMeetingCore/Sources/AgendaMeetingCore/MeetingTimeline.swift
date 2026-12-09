import Foundation

/// Puts recordings of one meeting on one timeline from their loudness.
///
/// Device clocks agree to within a second or so, but recordings start when
/// someone presses Record, so the offset between two files has to come from
/// the sound itself. Both devices hear the same speech turning on and off,
/// so their loudness envelopes (level per frame, in dB) line up at the true
/// offset: the lag with the highest correlation.
///
/// The search runs coarse to fine (2 Hz, 10 Hz, then the envelopes' own
/// rate), so an hour-long meeting takes well under a second. It looks near
/// what the clocks say first and across the whole meeting only if that
/// finds nothing, so a wrong clock still lines up.
///
/// A recording paused part way (the file simply skips the paused time) no
/// longer fits one offset: after the pause it sits later. `segments` finds
/// where the offset jumps, and `place` turns the jumps into gaps so every
/// recording runs on one timeline.
public enum MeetingTimeline {
    public struct Offset: Sendable, Equatable {
        /// Add to the other recording's times to get the reference's.
        public var seconds: Double
        /// Peak correlation (0...1); below ~0.25 the match is doubtful.
        public var score: Double

        public init(seconds: Double, score: Double) {
            self.seconds = seconds
            self.score = score
        }
    }

    /// A stretch of the other recording (its own times) at one offset.
    public struct Segment: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var offset: Double
        public var score: Double
    }

    /// Below this the match is too doubtful to use.
    public static let minimumScore = 0.25

    /// The offset of `other` relative to `reference` (both at `rate` frames
    /// a second), searched first within `prior ± window` seconds (`prior`
    /// from the clocks), then, if that matches nothing clearly, everywhere
    /// the two overlap by at least a minute (or half the shorter one).
    public static func offset(
        reference: [Float],
        other: [Float],
        rate: Double,
        prior: Double,
        window: Double = 15
    ) -> Offset? {
        let ref = Pyramid(normalized(reference), rate: rate)
        let oth = Pyramid(normalized(other), rate: rate)
        guard ref.count > Int(2 * rate), oth.count > Int(2 * rate) else { return nil }
        let center = Int((prior * rate).rounded())
        let reach = Int(window * rate)
        let near = search(ref, oth, lags: (center - reach)...(center + reach), minOverlap: Int(3 * rate))
            .map { Offset(seconds: Double($0.lag) / rate, score: $0.score) }
        if let near, near.score >= minimumScore { return near }
        let shorter = min(ref.count, oth.count)
        let overlap = min(Int(60 * rate), shorter / 2)
        let wide = search(ref, oth, lags: (overlap - oth.count)...(ref.count - overlap), minOverlap: overlap)
            .map { Offset(seconds: Double($0.lag) / rate, score: $0.score) }
        guard let wide, wide.score >= minimumScore, wide.score > (near?.score ?? -1) else { return near }
        return wide
    }

    /// Where `other` sits on `reference`'s timeline, stretch by stretch: one
    /// segment unless it (or the reference) paused part way. `offset` is
    /// the whole-recording offset (`offset(...)`).
    public static func segments(
        reference: [Float],
        other: [Float],
        rate: Double,
        offset: Offset
    ) -> [Segment] {
        let ref = Pyramid(normalized(reference), rate: rate)
        let oth = Pyramid(normalized(other), rate: rate)
        let lag = Int((offset.seconds * rate).rounded())
        let whole = Segment(start: 0, end: Double(oth.count) / rate, offset: offset.seconds, score: offset.score)
        guard oth.count >= Int(240 * rate) else { return [whole] }
        var found = fit(ref, oth, rate: rate, range: 0..<oth.count, lag: lag)
        // Merge neighbours that ended up at (nearly) the same offset.
        var merged: [(range: Range<Int>, lag: Int, score: Double)] = []
        for piece in found.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            if let last = merged.last, abs(last.lag - piece.lag) <= Int(0.5 * rate) {
                merged[merged.count - 1].range = last.range.lowerBound..<piece.range.upperBound
            } else {
                merged.append(piece)
            }
        }
        found = merged
        guard found.count > 1 else { return [whole] }
        return found.map {
            Segment(
                start: Double($0.range.lowerBound) / rate,
                end: Double($0.range.upperBound) / rate,
                offset: Double($0.lag) / rate,
                score: $0.score
            )
        }
    }

    /// Puts recordings on one timeline given each one's segments against
    /// `reference` (nil: one offset, as in `offsets`). Where another
    /// recording jumps later, it paused: the jump becomes a gap in it.
    /// Where it jumps earlier, the reference paused: the gap goes in the
    /// reference, and everything after it moves later. Returns the inputs
    /// with their gaps, the offsets of each recording's start, and a note
    /// per gap.
    public static func place(
        _ inputs: [MeetingCombineInput],
        reference: Int,
        offsets: [Double?],
        segments: [[Segment]?]
    ) -> (inputs: [MeetingCombineInput], offsets: [Double?], notes: [String]) {
        var inputs = inputs
        var offsets = offsets
        var notes: [String] = []
        let base = offsets.indices.contains(reference) ? offsets[reference] ?? 0 : 0
        // The reference's own pauses (reference time where it resumed, and
        // how long it was off), as every other recording that saw one
        // reports it; one per place.
        var refGaps: [(at: Double, length: Double)] = []
        for case let segs? in segments {
            for (a, b) in zip(segs, segs.dropFirst()) where b.offset < a.offset - 0.5 {
                let at = b.start + b.offset
                if !refGaps.contains(where: { abs($0.at - at) < 5 }) { refGaps.append((at, a.offset - b.offset)) }
            }
        }
        refGaps.sort { $0.at < $1.at }
        func onTimeline(_ r: Double) -> Double { r + refGaps.filter { $0.at <= r + 1e-9 }.reduce(0) { $0 + $1.length } }
        var shift = 0.0
        for gap in refGaps {
            inputs[reference] = inputs[reference].insertingGap(at: gap.at + shift, length: gap.length)
            shift += gap.length
            notes.append(String(format: "%@ paused for %.0f s; lined up again after the pause.", inputs[reference].device, gap.length))
        }
        for (i, segs) in segments.enumerated() where i != reference {
            guard let segs, !segs.isEmpty else { continue }
            // Each segment's offset onto the reference's gapped timeline.
            let placed = segs.map { onTimeline($0.start + $0.offset) - $0.start }
            offsets[i] = base + placed[0]
            var moved = 0.0
            for k in segs.indices.dropFirst() {
                let jump = placed[k] - placed[0] - moved
                if jump > 0.5 {
                    inputs[i] = inputs[i].insertingGap(at: segs[k].start + moved, length: jump)
                    moved += jump
                    notes.append(String(format: "%@ paused for %.0f s; lined up again after the pause.", inputs[i].device, jump))
                }
            }
        }
        return (inputs, offsets, notes)
    }

    /// Splits `range` of the other recording into stretches at different
    /// lags: the stretches that match at `lag` keep it; a long enough
    /// stretch before or after them that clearly matches elsewhere (a
    /// pause) gets its own lag, recursively.
    private static func fit(
        _ ref: Pyramid, _ oth: Pyramid, rate: Double, range: Range<Int>, lag: Int
    ) -> [(range: Range<Int>, lag: Int, score: Double)] {
        let chunk = Int(60 * rate), hop = Int(30 * rate)
        // Per chunk: does it match at `lag`, or clearly better elsewhere?
        var starts: [Int] = []
        var s = range.lowerBound
        while s + chunk <= range.upperBound { starts.append(s); s += hop }
        guard !starts.isEmpty else { return [(range, lag, 0)] }
        let fine = Int(0.3 * rate)
        func scoreAt(_ piece: Range<Int>, _ lag: Int) -> Double {
            search(ref, oth, lags: (lag - fine)...(lag + fine), minOverlap: piece.count / 2, part: piece)?.score ?? -1
        }
        // A chunk "fits" unless its speech clearly matches better at
        // another lag. (A quiet chunk matches weakly everywhere and fits.)
        var fits: [Bool] = []
        for start in starts {
            let piece = start..<(start + chunk)
            let here = scoreAt(piece, lag)
            if here >= 0.35 { fits.append(true); continue }
            let elsewhere = search(ref, oth, lags: (-oth.count)...ref.count, minOverlap: chunk - 1, part: piece)
            if let elsewhere, elsewhere.score >= 0.5, elsewhere.score > here + 0.25, abs(elsewhere.lag - lag) > Int(rate) {
                fits.append(false)
            } else {
                fits.append(true)
            }
        }
        guard fits.contains(false) else { return [(range, lag, scoreAt(range, lag))] }
        // The longest run of fitting chunks keeps `lag`.
        var best = (0, -1), i = 0
        while i < fits.count {
            guard fits[i] else { i += 1; continue }
            var j = i
            while j + 1 < fits.count, fits[j + 1] { j += 1 }
            if j - i > best.1 - best.0 { best = (i, j) }
            i = j + 1
        }
        guard best.1 >= 0 else { return [(range, lag, scoreAt(range, lag))] }
        var keep = starts[best.0]..<(starts[best.1] + chunk)
        if best.0 == 0 { keep = range.lowerBound..<keep.upperBound }
        if best.1 == fits.count - 1 { keep = keep.lowerBound..<range.upperBound }
        var out: [(range: Range<Int>, lag: Int, score: Double)] = []
        // Before and after: find their own lag, then the exact boundary.
        for side in [range.lowerBound..<keep.lowerBound, keep.upperBound..<range.upperBound] where !side.isEmpty {
            let isBefore = side.lowerBound < keep.lowerBound
            guard side.count >= Int(45 * rate),
                  let found = search(ref, oth, lags: (-oth.count)...ref.count, minOverlap: side.count / 2, part: side),
                  found.score >= 0.3, abs(found.lag - lag) > Int(rate),
                  found.score > scoreAt(side, lag) + 0.2 else {
                keep = isBefore ? side.lowerBound..<keep.upperBound : keep.lowerBound..<side.upperBound
                continue
            }
            // The boundary, near the edge: where the earlier lag stops
            // matching and the later one starts. If the other recording
            // paused, that's one point. If the reference paused, the other
            // heard a stretch as long as the pause that matches neither;
            // the later lag starts right after it. So: the split e that
            // best matches [.., e) at the earlier lag and [e + pause, ..)
            // at the later one, to the frame.
            let edge = isBefore ? keep.lowerBound : keep.upperBound
            let early = isBefore ? found.lag : lag, late = isBefore ? lag : found.lag
            let pause = max(0, early - late)
            let lo = max(range.lowerBound, edge - chunk - pause)
            let hi = min(range.upperBound, edge + chunk + pause)
            var bestSplit = edge
            if hi - lo > pause {
                // Prefix sums of each lag's per-frame match.
                func prefix(_ lag: Int) -> [Double] {
                    var out = [0.0]
                    out.reserveCapacity(hi - lo + 1)
                    for k in lo..<hi { out.append(out.last! + dot(ref.full, oth.full, lag: lag, part: k..<(k + 1))) }
                    return out
                }
                let e = prefix(early), l = prefix(late)
                var best = -Double.infinity
                for split in lo...(hi - pause) {
                    let score = e[split - lo] + (l[hi - lo] - l[split + pause - lo])
                    if score > best { best = score; bestSplit = split + pause }
                }
            }

            if isBefore {
                keep = bestSplit..<keep.upperBound
                out += fit(ref, oth, rate: rate, range: side.lowerBound..<bestSplit, lag: found.lag)
            } else {
                keep = keep.lowerBound..<bestSplit
                out += fit(ref, oth, rate: rate, range: bestSplit..<side.upperBound, lag: found.lag)
            }
        }
        out.append((keep, lag, scoreAt(keep, lag)))
        return out
    }

    // MARK: Correlation

    /// A normalized envelope at full rate and coarser levels (factor ->
    /// frames), built once per search.
    struct Pyramid {
        var rate: Double
        var levels: [Int: [Float]]
        var full: [Float] { levels[1]! }
        var count: Int { levels[1]!.count }

        init(_ x: [Float], rate: Double) {
            self.rate = rate
            var levels = [1: x]
            for factor in Self.factors(rate) where factor > 1 { levels[factor] = decimate(x, by: factor) }
            self.levels = levels
        }

        /// Coarse to fine: 2 Hz, 10 Hz, full rate.
        static func factors(_ rate: Double) -> [Int] {
            var out: [Int] = []
            for hz in [2.0, 10.0] where rate / hz >= 2 { out.append(Int((rate / hz).rounded())) }
            return out + [1]
        }
    }

    /// Zero mean, unit variance, with silence clipped to the noise floor so
    /// room noise doesn't dominate the match.
    public static func normalized(_ levels: [Float]) -> [Float] {
        guard !levels.isEmpty else { return [] }
        let floor = levels.sorted()[levels.count / 10]
        let x = levels.map { max($0, floor) }
        let mean = x.reduce(0, +) / Float(x.count)
        let variance = x.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(x.count)
        let std = variance > 0 ? variance.squareRoot() : 1
        return x.map { ($0 - mean) / std }
    }

    /// Mean of `x[k] * ref[k + lag]` over the frames of `part` (other's
    /// frames) that both have, and how many those are.
    private static func dotCount(_ ref: [Float], _ oth: [Float], lag: Int, part: Range<Int>) -> (Double, Int) {
        let k0 = max(part.lowerBound, -lag, 0)
        let k1 = min(part.upperBound, oth.count, ref.count - lag)
        guard k1 > k0 else { return (0, 0) }
        var sum: Float = 0
        ref.withUnsafeBufferPointer { r in
            oth.withUnsafeBufferPointer { o in
                for k in k0..<k1 { sum += r[k + lag] * o[k] }
            }
        }
        return (Double(sum), k1 - k0)
    }

    private static func dot(_ ref: [Float], _ oth: [Float], lag: Int, part: Range<Int>) -> Double {
        dotCount(ref, oth, lag: lag, part: part).0
    }

    /// Averages of `factor` frames.
    static func decimate(_ x: [Float], by factor: Int) -> [Float] {
        guard factor > 1 else { return x }
        return stride(from: 0, to: x.count - factor + 1, by: factor).map { i in
            var sum: Float = 0
            for k in i..<(i + factor) { sum += x[k] }
            return sum / Float(factor)
        }
    }

    /// The best lag in `lags` (other frame k sits at reference frame
    /// k + lag), over the other's frames in `part`: scanned at 2 Hz, then
    /// 10 Hz, then full rate around the best few.
    static func search(
        _ ref: Pyramid, _ oth: Pyramid, lags: ClosedRange<Int>,
        minOverlap: Int, part: Range<Int>? = nil
    ) -> (lag: Int, score: Double)? {
        let part = part ?? 0..<oth.count
        func scan(_ r: [Float], _ o: [Float], _ lags: [Int], _ part: Range<Int>, _ minOverlap: Int) -> [(lag: Int, score: Double)] {
            lags.compactMap { lag in
                let (sum, n) = dotCount(r, o, lag: lag, part: part)
                return n >= max(1, minOverlap) ? (lag, sum / Double(n)) : nil
            }
        }
        // Levels of detail: factor relative to the full rate.
        let factors = Pyramid.factors(ref.rate)
        var candidates: [Int]? = nil   // lags at full rate to look around
        var previous = 0
        var results: [(lag: Int, score: Double)] = []
        for factor in factors {
            let r = ref.levels[factor]!
            let o = oth.levels[factor]!
            let sub = (part.lowerBound / factor)..<max(part.lowerBound / factor, part.upperBound / factor)
            var lagSet: [Int]
            if let candidates {
                // Around each candidate, ± two steps of the previous level.
                let reach = 2 * previous / factor + 1
                var set = Set<Int>()
                for c in candidates {
                    let center = Int((Double(c) / Double(factor)).rounded())
                    for l in (center - reach)...(center + reach) where l * factor >= lags.lowerBound - factor && l * factor <= lags.upperBound + factor {
                        set.insert(l)
                    }
                }
                lagSet = set.sorted()
            } else {
                let lo = Int((Double(lags.lowerBound) / Double(factor)).rounded(.down))
                let hi = Int((Double(lags.upperBound) / Double(factor)).rounded(.up))
                lagSet = lo <= hi ? Array(lo...hi) : []
            }
            results = scan(r, o, lagSet, sub, minOverlap / factor)
            guard !results.isEmpty else { return nil }
            // Keep the best few distinct peaks for the next level.
            let sorted = results.sorted { $0.score > $1.score }
            var peaks: [Int] = []
            for item in sorted where peaks.count < 4 && !peaks.contains(where: { abs($0 - item.lag) <= 2 }) {
                peaks.append(item.lag)
            }
            candidates = peaks.map { $0 * factor }
            previous = factor
        }
        guard let best = results.filter({ lags.contains($0.lag) }).max(by: { $0.score < $1.score }) else { return nil }
        return best
    }
}
