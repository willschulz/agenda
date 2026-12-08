import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Still frames worth keeping from a meeting video: moments when the screen
/// shows a lot of text (a shared screen or slides), not talking heads.
///
/// Samples a frame every `intervalSeconds`, keeps one when it differs from
/// the last kept frame and Vision reads at least `minWords` words on it,
/// and merges consecutive frames whose text is nearly the same (keeping the
/// one with the most text). Writes `frames/<h-mm-ss>.jpg` under `outDir`.
public struct KeyframeRequest: Codable {
    public let operation: String
    public let path: String
    public let out_dir: String
    public let interval_seconds: Double?
    public let max_frames: Int?
    public let min_words: Int?
}

public struct Keyframe: Codable, Equatable {
    public let time: Double
    public let file: String
    public let text: String
}

public struct KeyframeResponse: Codable {
    public let status: String
    public var reason: String?
    public var duration: Double?
    public var sampled: Int?
    public var frames: [Keyframe]?
}

public enum MeetingKeyframes {
    static let thumbWidth = 32
    static let thumbHeight = 18

    public static func extract(_ request: KeyframeRequest) async -> KeyframeResponse {
        let url = URL(fileURLWithPath: request.path)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return KeyframeResponse(status: "error", reason: "video-not-readable")
        }
        let interval = max(0.5, request.interval_seconds ?? 3)
        let maxFrames = max(1, request.max_frames ?? 120)
        let minWords = max(1, request.min_words ?? 12)
        let asset = AVURLAsset(url: url)
        let duration: Double
        do {
            duration = try await asset.load(.duration).seconds
        } catch {
            return KeyframeResponse(status: "error", reason: "unreadable-video: \(error.localizedDescription)")
        }
        guard duration.isFinite, duration > 0 else {
            return KeyframeResponse(status: "error", reason: "no-duration")
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        let tolerance = CMTime(seconds: min(1, interval / 2), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let framesDir = URL(fileURLWithPath: request.out_dir).appendingPathComponent("frames")
        do {
            try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
        } catch {
            return KeyframeResponse(status: "error", reason: "cannot-write: \(error.localizedDescription)")
        }

        struct Candidate { var time: Double; var image: CGImage; var text: String; var words: Int }
        var kept: [Candidate] = []
        var lastThumb: [UInt8]? = nil
        var sampled = 0
        var t = 0.0
        while t < duration {
            sampled += 1
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            defer { t += interval }
            guard let image = try? generator.copyCGImage(at: cmTime, actualTime: nil) else { continue }
            let thumb = grayscaleThumb(image)
            if let last = lastThumb, meanAbsDiff(last, thumb) < 6 { continue }
            let text = recognizeText(image)
            let words = text.split(whereSeparator: { $0.isWhitespace }).count
            lastThumb = thumb
            guard words >= minWords else { continue }
            let candidate = Candidate(time: t, image: image, text: text, words: words)
            if let previous = kept.last, textSimilarity(previous.text, text) > 0.8 {
                if words > previous.words { kept[kept.count - 1] = candidate }
                continue
            }
            kept.append(candidate)
        }
        if kept.count > maxFrames {
            // Keep the most text-heavy frames, in time order.
            let best = kept.enumerated().sorted { $0.element.words > $1.element.words }.prefix(maxFrames)
            kept = best.sorted { $0.offset < $1.offset }.map { $0.element }
        }
        var frames: [Keyframe] = []
        for c in kept {
            let name = clockName(c.time) + ".jpg"
            let target = framesDir.appendingPathComponent(name)
            if writeJPEG(c.image, to: target) {
                frames.append(Keyframe(time: c.time, file: "frames/" + name, text: c.text))
            }
        }
        return KeyframeResponse(status: "ok", duration: duration, sampled: sampled, frames: frames)
    }

    static func clockName(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%d-%02d-%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    static func grayscaleThumb(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: thumbWidth * thumbHeight)
        let space = CGColorSpaceCreateDeviceGray()
        pixels.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(
                data: buffer.baseAddress, width: thumbWidth, height: thumbHeight,
                bitsPerComponent: 8, bytesPerRow: thumbWidth, space: space,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: thumbWidth, height: thumbHeight))
        }
        return pixels
    }

    static func meanAbsDiff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        var total = 0
        for i in 0..<a.count { total += abs(Int(a[i]) - Int(b[i])) }
        return Double(total) / Double(a.count)
    }

    static func recognizeText(_ image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return "" }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }

    /// Jaccard similarity of the two texts' word sets.
    static func textSimilarity(_ a: String, _ b: String) -> Double {
        func words(_ s: String) -> Set<String> {
            Set(s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        }
        let wa = words(a), wb = words(b)
        if wa.isEmpty && wb.isEmpty { return 1 }
        return Double(wa.intersection(wb).count) / Double(max(1, wa.union(wb).count))
    }

    static func writeJPEG(_ image: CGImage, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return false }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }
}
