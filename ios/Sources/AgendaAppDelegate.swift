import BackgroundTasks
import UIKit

/// Keeps the board current while the app isn't open, so opening it doesn't
/// start with a large catch-up sync: CloudKit's silent pushes (sent when
/// the Mac changes the board) and a periodic background refresh both run
/// one sync pass.
@MainActor
final class AgendaAppDelegate: NSObject, UIApplicationDelegate {
    let sync = MobileSyncController()

    static let refreshTaskID = "com.willschulz.Agenda.iOS.refresh"

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.refreshTaskID,
            using: .main
        ) { [weak self] task in
            guard let task = task as? BGAppRefreshTask else { return }
            MainActor.assumeIsolated {
                self?.handleRefresh(task)
            }
        }
        if ProcessInfo.processInfo.environment["AGENDA_DISABLE_CLOUDKIT"] != "1" {
            application.registerForRemoteNotifications()
        }
        return true
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        await sync.syncInBackground() ? .newData : .failed
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        print("AgendaMobile: push registration failed: \(error)")
    }

    /// Asks iOS for a background refresh in about 30 minutes or later. iOS
    /// decides when, based on how the app is used.
    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func handleRefresh(_ task: BGAppRefreshTask) {
        Self.scheduleRefresh()
        let work = Task { await sync.syncInBackground() }
        task.expirationHandler = { work.cancel() }
        Task {
            let succeeded = await work.value
            task.setTaskCompleted(success: succeeded)
        }
    }
}
