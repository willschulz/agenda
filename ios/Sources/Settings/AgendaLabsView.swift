import SwiftUI

/// Labs switches that became ordinary features (Shared meetings and
/// Sensitive meetings are always on). A value an iPhone stored for one is
/// removed at launch and never read, whatever it was; nothing else changes.
enum RetiredLabs {
    static let keys = ["agenda.labs.sharedMeetings", "agenda.labs.sensitiveMeetings"]

    static func forget(_ defaults: UserDefaults = .standard) {
        for key in keys where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
    }
}

/// This iPhone's Labs: experimental features, each off until turned on
/// here, on this iPhone only. Its own screen, so the list can grow without
/// lengthening Settings (as the Mac's Labs has its own dialog).
struct AgendaLabsView: View {
    @EnvironmentObject private var sync: MobileSyncController
    @AppStorage(AgendaCalendarLab.key) private var calendarOn = false

    var body: some View {
        Form {
            Section {
                Toggle("Calendar", isOn: $calendarOn)
                    .accessibilityIdentifier("labs-calendar")
                if calendarOn {
                    // Learn Agenda's chapter for it; starting it closes
                    // Settings and begins on the board.
                    Button("Show me") { TutorialCenter.shared.start(chapterId: "calendar") }
                    .accessibilityIdentifier("labs-calendar-show-me")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("This week's days take the place of the dots at the top of the board. Tap a day for the month, how the day went against your daily goal, and the todos planned for it. Each todo's date button plans it for a day or sets its deadline. A planned day never makes a todo overdue.")
                    if calendarOn && !sync.store.scheduledDatesSupported {
                        Text("Planning days needs a newer Agenda on your Mac. Until it updates, the calendar shows what you finished.")
                            .foregroundStyle(AgendaPalette.blocker)
                    }
                    Text("Turning it off hides it and keeps every planned day. The Mac has its own Calendar switch.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AgendaPalette.background)
        .navigationTitle("Labs")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("labs-pane")
    }
}
