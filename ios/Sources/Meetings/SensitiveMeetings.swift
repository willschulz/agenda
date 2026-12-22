import AgendaMeetingCore
import SwiftUI

/// Labs: mark a meeting recorded on this iPhone sensitive, so the Mac keeps
/// its review on the owner's own board (docs/features/sensitive_meetings.md,
/// "On your iPhone"). Each iPhone chooses for itself; off by default.
enum SensitiveMeetingsLab {
    static let key = "agenda.labs.sensitiveMeetings"

    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}

extension StoredMeeting {
    /// Whether the meeting counts as sensitive here: marked on this iPhone,
    /// or part of a shared meeting marked Sensitive (one notion, two ways
    /// in).
    var isSensitive: Bool { sensitive == true || sharedSensitive }

    /// A shared meeting marked Sensitive: that never goes back
    /// (docs/features/shared_meetings.md), so it can't be unmarked here.
    var sharedSensitive: Bool {
        transcript?.sharedSensitivity == SharedMeetingSensitivity.sensitive.rawValue
    }

    /// Marks or unmarks the meeting. Unmarking records `false` only when it
    /// was marked, so the Mac hears the change; a meeting never marked stays
    /// nil and its payload stays as it was before this feature.
    mutating func setSensitive(_ on: Bool) {
        if on {
            sensitive = true
        } else if sensitive == true {
            sensitive = false
        }
    }
}

/// The Sensitive row for a meeting's details: before recording, while
/// recording and on the meeting afterwards. Shown while the switch is on,
/// and for a meeting already marked even when it's off (so it can be
/// unmarked: turning the switch off never lifts a mark).
struct MeetingSensitiveToggle: View {
    @Binding var isOn: Bool
    /// A shared meeting marked Sensitive: shown on, and locked.
    var locked = false
    /// Learn Agenda rings it in its chapter.
    var anchored = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(
                get: { isOn || locked },
                set: { value in
                    guard !locked else { return }
                    isOn = value
                    if value { Tutorial.emit("meetingMarkedSensitive") }
                }
            )) {
                Label("Sensitive", systemImage: "lock.shield")
                    .foregroundStyle(AgendaPalette.text)
            }
            .disabled(locked)
            .accessibilityIdentifier("meeting-sensitive")
            if isOn || locked {
                Text(locked
                     ? "Sensitive for everyone in this shared meeting. It can't be unmarked."
                     : "Your Mac keeps this meeting's review on your own board.")
                    .font(.caption)
                    .foregroundStyle(AgendaPalette.muted)
                    .accessibilityIdentifier("meeting-sensitive-note")
            }
        }
        .tutorialAnchor(anchored ? TutorialAnchorID.meetingsSensitive : nil)
    }
}

/// The small grey "Sensitive" label in the list of meetings.
struct MeetingSensitiveLabel: View {
    var body: some View {
        Label("Sensitive", systemImage: "lock.shield")
            .font(.caption2.weight(.medium))
            .foregroundStyle(AgendaPalette.muted)
            .accessibilityIdentifier("meeting-sensitive-label")
    }
}
