import AgendaMeetingCore
import SwiftUI

/// The recorder's scrolling waveform: one bar per level update, newest on
/// the right, mirrored about the middle. Drawn the same way on the Mac.
struct MeetingWaveform: View {
    let history: MeetingLevelHistory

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
                let color = level > MeetingLevelHistory.loud ? AgendaPalette.flagged
                    : level > 0.02 ? AgendaPalette.running : AgendaPalette.softBorder
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(color))
            }
        }
    }
}
