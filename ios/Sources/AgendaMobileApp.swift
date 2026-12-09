import SwiftUI

@main
struct AgendaMobileApp: App {
    @UIApplicationDelegateAdaptor(AgendaAppDelegate.self) private var appDelegate
    @StateObject private var meetings = MeetingLibrary()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appDelegate.sync)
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
                meetings.link.watch(true)
            } else if old == .active, phase != .active {
                meetings.link.watch(false)
            }
        }
    }
}
