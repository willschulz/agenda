import AgendaMeetingCore
import SwiftUI

/// The recorder's scrolling waveform: one bar per level update, newest on
/// the right, mirrored about the middle. Same drawing and colours as the
/// iPhone's (ios/Sources/Meetings/MeetingWaveform.swift).
struct MeetingWaveform: View {
    let history: MeetingLevelHistory

    private static let running = AgendaMacPalette.running
    private static let loud = AgendaMacPalette.flagged
    private static let quiet = AgendaMacPalette.softBorder

    var body: some View {
        Canvas { context, size in
            let count = history.levels.count
            let step = size.width / CGFloat(count)
            let width = max(1.5, step * 0.6)
            for (i, level) in history.levels.enumerated() {
                let height = max(2, size.height * CGFloat(level))
                let rect = CGRect(
                    x: CGFloat(i) * step + (step - width) / 2,
                    y: (size.height - height) / 2,
                    width: width,
                    height: height
                )
                let color = level > MeetingLevelHistory.loud ? Self.loud
                    : level > 0.02 ? Self.running : Self.quiet
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(color))
            }
        }
    }
}
