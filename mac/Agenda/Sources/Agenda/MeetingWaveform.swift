import AgendaMeetingCore
import AppKit
import SwiftUI

/// The recorder's scrolling waveform: one bar per level update, newest on
/// the right, mirrored about the middle. Same drawing and colours as the
/// iPhone's (ios/Sources/Meetings/MeetingWaveform.swift).
struct MeetingWaveform: View {
    let history: MeetingLevelHistory

    // Agenda's "running", "flagged" and soft-border colours.
    private static let running = dynamic(light: 0x0A9999, dark: 0x3BBFBF)
    private static let loud = dynamic(light: 0xC25A00, dark: 0xE07830)
    private static let quiet = dynamic(light: 0xEDE9DF, dark: 0x2A2925)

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

    private static func dynamic(light: Int, dark: Int) -> Color {
        func color(_ hex: Int) -> NSColor {
            NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? color(dark) : color(light)
        })
    }
}
