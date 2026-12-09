import Foundation

/// Repairs a WAV whose header wasn't finalized (the app was killed while
/// recording), so the audio up to that moment is still usable.
public enum MeetingWAVRepair {
    /// Returns the recovered duration in seconds, or nil if the file isn't a
    /// PCM WAV it understands.
    @discardableResult
    public static func repair(_ url: URL) -> Double? {
        guard
            let handle = try? FileHandle(forUpdating: url),
            let header = try? handle.read(upToCount: 4096),
            header.count >= 44,
            header.prefix(4) == Data("RIFF".utf8),
            header[8..<12] == Data("WAVE".utf8)
        else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        var offset = 12
        var byteRate: UInt32 = 0
        while offset + 8 <= header.count {
            let id = String(decoding: header[offset..<offset + 4], as: UTF8.self)
            let size = header[offset + 4..<offset + 8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            if id == "fmt ", offset + 20 <= header.count {
                byteRate = header[offset + 16..<offset + 20].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            }
            if id == "data" {
                let dataStart = UInt64(offset + 8)
                guard fileSize > dataStart else { return 0 }
                let dataSize = UInt32(clamping: fileSize - dataStart)
                let riffSize = UInt32(clamping: fileSize - 8)
                do {
                    try handle.seek(toOffset: 4)
                    try handle.write(contentsOf: withUnsafeBytes(of: riffSize.littleEndian) { Data($0) })
                    try handle.seek(toOffset: UInt64(offset + 4))
                    try handle.write(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })
                } catch {
                    return nil
                }
                return byteRate > 0 ? Double(dataSize) / Double(byteRate) : nil
            }
            offset += 8 + Int(size) + Int(size % 2)
        }
        return nil
    }
}
