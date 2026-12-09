import SwiftUI

/// A dot on the Meetings button while another device is recording a
/// meeting this iPhone could join.
struct MeetingJoinDot: View {
    @ObservedObject var link: MeetingDeviceLink

    var body: some View {
        if !link.joinable.isEmpty {
            Circle()
                .fill(AgendaPalette.blocker)
                .frame(width: 10, height: 10)
                .overlay { Circle().strokeBorder(AgendaPalette.background, lineWidth: 2) }
                .offset(x: 2, y: -2)
                .accessibilityHidden(true)
        }
    }
}
