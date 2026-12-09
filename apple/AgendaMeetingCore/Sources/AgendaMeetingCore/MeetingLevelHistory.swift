import Foundation

/// The recent input levels (0...1) a recorder draws as a scrolling
/// waveform, newest last. The iPhone and the Mac draw it the same way:
/// bars in the "running" colour, the "flagged" colour when too loud.
public struct MeetingLevelHistory: Equatable, Sendable {
    /// About 6 s at the recorders' 10 updates a second.
    public static let defaultCapacity = 60
    /// Levels above this are drawn as too loud.
    public static let loud = 0.85

    public let capacity: Int
    public private(set) var levels: [Double]

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
        levels = Array(repeating: 0, count: max(1, capacity))
    }

    public mutating func push(_ level: Double) {
        levels.append(min(1, max(0, level)))
        if levels.count > capacity { levels.removeFirst(levels.count - capacity) }
    }

    public mutating func reset() {
        levels = Array(repeating: 0, count: capacity)
    }
}
