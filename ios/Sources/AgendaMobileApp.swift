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
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                AgendaAppDelegate.scheduleRefresh()
            }
        }
    }
}
