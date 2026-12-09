import Accelerate
import AVFoundation
import Foundation

/// Puts recordings of one meeting on one timeline.
///
/// Device clocks agree to within a second or so, but recordings start when
/// someone presses Record, so the offset between two files has to come from
/// the sound itself. Both devices hear the same speech turning on and off,
/// so their loudness envelopes (10 ms frames) line up at the true offset:
/// the lag with the highest correlation, searched around what the clocks
/// say.
public enum MeetingAudioAligner {
    public static let frameRate = 100.0

    /// Level in dB per 10 ms frame (first channel, at the file's own rate).
    public static func levels(fileURL: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: fileURL)
        let format = file.processingFormat
        let hop = max(1, Int((format.sampleRate / frameRate).rounded()))
        let chunk = AVAudioFrameCount(hop * 1000)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return [] }
        var out: [Float] = []
        var carry: [Float] = []
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: chunk)
            guard buffer.frameLength > 0, let data = buffer.floatChannelData?[0] else { break }
            carry.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
            var start = 0
            while start + hop <= carry.count {
                var meanSquare: Float = 0
                carry.withUnsafeBufferPointer { ptr in
                    vDSP_measqv(ptr.baseAddress! + start, 1, &meanSquare, vDSP_Length(hop))
                }
                out.append(10 * log10(max(meanSquare, 1e-10)))
                start += hop
            }
            carry.removeFirst(start)
        }
        return out
    }

    public struct Offset: Sendable {
        /// Add to the other recording's times to get the reference's.
        public var seconds: Double
        /// Peak correlation (0...1); below ~0.3 the match is doubtful.
        public var score: Double
    }

    /// The offset of `other` relative to `reference`, searched within
    /// `prior ± window` seconds. `prior` comes from the clocks.
    public static func offset(
        reference: [Float],
        other: [Float],
        prior: Double,
        window: Double = 15
    ) -> Offset? {
        let ref = normalized(reference)
        let oth = normalized(other)
        guard ref.count > 200, oth.count > 200 else { return nil }
        let center = Int((prior * frameRate).rounded())
        let reach = Int(window * frameRate)
        var best: (lag: Int, score: Double)?
        for lag in (center - reach)...(center + reach) {
            // other frame k sits at reference frame k + lag.
            let k0 = max(0, -lag)
            let k1 = min(oth.count, ref.count - lag)
            let n = k1 - k0
            guard n >= 300 else { continue }
            var dot: Float = 0
            ref.withUnsafeBufferPointer { r in
                oth.withUnsafeBufferPointer { o in
                    vDSP_dotpr(r.baseAddress! + k0 + lag, 1, o.baseAddress! + k0, 1, &dot, vDSP_Length(n))
                }
            }
            let score = Double(dot) / Double(n)
            if score > (best?.score ?? -.infinity) { best = (lag, score) }
        }
        guard let best else { return nil }
        return Offset(seconds: Double(best.lag) / frameRate, score: best.score)
    }

    /// Zero mean, unit variance, with silence clipped to the noise floor so
    /// room noise doesn't dominate the match.
    static func normalized(_ levels: [Float]) -> [Float] {
        guard !levels.isEmpty else { return [] }
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 10]
        var x = levels.map { max($0, floor) }
        var mean: Float = 0
        var std: Float = 0
        vDSP_normalize(x, 1, &x, 1, &mean, &std, vDSP_Length(x.count))
        return x
    }
}
