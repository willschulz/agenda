import Accelerate
import AgendaMeetingCore
import AVFoundation
import Foundation

/// Reads recordings' loudness envelopes (10 ms frames) for lining them up
/// on one timeline (`MeetingTimeline` in AgendaMeetingCore does the
/// matching, so it can be tested without audio files).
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
    /// `prior ± window` seconds (`prior` from the clocks), or everywhere
    /// if that finds nothing clear (`MeetingTimeline.offset`).
    public static func offset(
        reference: [Float],
        other: [Float],
        prior: Double,
        window: Double = 15
    ) -> Offset? {
        MeetingTimeline.offset(reference: reference, other: other, rate: frameRate, prior: prior, window: window)
            .map { Offset(seconds: $0.seconds, score: $0.score) }
    }
}
