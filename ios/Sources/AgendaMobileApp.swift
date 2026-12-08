import SwiftUI

@main
struct AgendaMobileApp: App {
    @StateObject private var sync = MobileSyncController()
    @StateObject private var meetings = MeetingLibrary()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(sync)
                .environmentObject(meetings)
                .task {
                    sync.start()
                }
        }
    }
}

