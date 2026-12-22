import SwiftUI

@main
struct AgendaMobileApp: App {
    @UIApplicationDelegateAdaptor(AgendaAppDelegate.self) private var appDelegate
    @StateObject private var meetings = MeetingLibrary()
    @Environment(\.scenePhase) private var scenePhase
    /// Light, dark, or "auto" (the phone's own setting), from Settings.
    @AppStorage("AgendaAppearance") private var appearance = "auto"

    init() {
        RetiredLabs.forget()
    }

    var body: some Scene {
        WindowGroup {
            AgendaRootView(live: appDelegate.sync)
                .preferredColorScheme(
                    appearance == "light" ? .light : appearance == "dark" ? .dark : nil
                )
                .environmentObject(meetings)
                .task {
                    appDelegate.sync.start()
                }
        }
        .onChange(of: scenePhase) { old, phase in
            if phase == .background {
                AgendaAppDelegate.scheduleRefresh()
            }
            // While the app is open, look for recordings on other devices,
            // so the Meetings button can offer Join without opening it.
            if phase == .active, old != .active {
                // Coming back to the app: catch up now rather than at the
                // next poll. Syncing is automatic; there's no sync button.
                if old == .background { appDelegate.sync.syncNow() }
                meetings.link.watch(true)
            } else if old == .active, phase != .active {
                meetings.link.watch(false)
            }
        }
    }
}
