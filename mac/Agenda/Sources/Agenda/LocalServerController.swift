import AgendaSyncCore
import Combine
import Foundation
import Security

@MainActor
final class LocalServerController: ObservableObject {
    @Published private(set) var activeURL: URL?
    /// Settings > "Sync with iPhone and iPad" (see `CloudSyncPreference`).
    @Published private(set) var cloudSyncEnabled = false

    /// Whether this build can sync at all: the official, iCloud-entitled
    /// app on macOS 14 or later, and never the sandbox copy. Settings
    /// shows the switch only then.
    let cloudSyncAvailable: Bool

    /// The Labs switch `settings_in_one_place` as the local server last
    /// reported it (`GET /api/features`). When on, Agenda > Settings… opens
    /// the board's Settings drawer and the native window keeps only the
    /// items that work without the board. False until first read.
    @Published private(set) var settingsInOnePlace = false

    let supervisor: PythonSupervisor
    private var supervisorObservation: AnyCancellable?
    private var cloudCoordinator: AnyObject?
    private var meetingInbox: AnyObject?
    private var shadowWorker: AnyObject?
    /// Set once the local server has come up and the iCloud pieces have
    /// been started (or skipped) for the first time.
    private var serverStarted = false

    init() {
        supervisor = PythonSupervisor()
        if #available(macOS 14.0, *) {
            cloudSyncAvailable = !AgendaRuntime.isSandbox && Self.hasAgendaCloudKitEntitlement()
        } else {
            cloudSyncAvailable = false
        }
        if cloudSyncAvailable {
            cloudSyncEnabled = CloudSyncPreference.resolve()
        }
        // ContentView observes this controller, not its nested supervisor.
        // Forward asynchronous status/log changes so startup failures replace
        // the spinner immediately instead of waiting for an unrelated redraw.
        supervisorObservation = supervisor.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
    }

    func start() async {
        activeURL = nil
        await supervisor.start()
        if await supervisor.waitUntilReady() {
            activeURL = supervisor.localURL
            serverStarted = true
            await refreshSettingsInOnePlace()
            startCloudKitIfAvailable()
            startShadowWorker()
            MeetingRecorderController.shared.configure(
                localAPI: supervisor.localURL,
                cloudSync: cloudSyncEnabled
            )
        }
    }

    /// The crypto-shredding trial's worker (MeetingShadowWorker). It does
    /// nothing until the trial is switched on, and nothing at all in a
    /// build that can't use the Data Protection keychain.
    private func startShadowWorker() {
        guard #available(macOS 14.0, *), shadowWorker == nil else { return }
        let worker = MeetingShadowWorker.live(localAPI: supervisor.localURL)
        shadowWorker = worker
        Task { await worker.start() }
    }

    /// Reads the switch from the local server; keeps the last known value
    /// if the server can't be reached. Loopback only.
    @discardableResult
    func refreshSettingsInOnePlace() async -> Bool {
        guard let base = activeURL else { return settingsInOnePlace }
        var request = URLRequest(url: base.appendingPathComponent("api/features"))
        request.timeoutInterval = 2
        if let (data, response) = try? await URLSession.shared.data(for: request),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let value = SettingsInOnePlaceSwitch.value(fromFeaturesResponse: data) {
            settingsInOnePlace = value
        }
        return settingsInOnePlace
    }

    /// The sync engine's latest status line, while it runs.
    var cloudSyncStatus: String? {
        guard #available(macOS 14.0, *) else { return nil }
        return (cloudCoordinator as? CloudKitCoordinator)?.status
    }

    func retry() async {
        if supervisor.status != .ready {
            await supervisor.restart()
        }
        if await supervisor.waitUntilReady() {
            activeURL = supervisor.localURL
        }
    }

    func restart() async {
        activeURL = nil
        await supervisor.restart()
        if await supervisor.waitUntilReady() {
            activeURL = supervisor.localURL
        }
    }

    func navigationFailed() {
        activeURL = nil
    }

    func shutdown() {
        supervisor.stop()
    }

    /// Turns "Sync with iPhone and iPad" on or off, taking effect at once.
    /// Off stops the board sync, the meetings inbox, and joining recordings
    /// on other devices; it never deletes or resets anything in iCloud or
    /// on this Mac. While off, shredded meetings wait in the local queue
    /// (`/api/meeting-shred/cloud-pending`) and the inbox strips their
    /// iCloud copies on its first pass after sync is back on.
    func setCloudSyncEnabled(_ enabled: Bool) {
        guard cloudSyncAvailable, enabled != cloudSyncEnabled else { return }
        cloudSyncEnabled = enabled
        CloudSyncPreference.save(enabled)
        // Before the server first came up, `start()` picks up the new value.
        guard serverStarted else { return }
        if enabled {
            startCloudKitIfAvailable()
        } else {
            stopCloudKit()
        }
        MeetingRecorderController.shared.setCloudSync(enabled)
    }

    private func startCloudKitIfAvailable() {
        guard
            #available(macOS 14.0, *),
            cloudSyncAvailable,
            cloudSyncEnabled
        else { return }
        let coordinator = (cloudCoordinator as? CloudKitCoordinator) ?? CloudKitCoordinator()
        cloudCoordinator = coordinator
        coordinator.start(localAPI: supervisor.localURL)
        // Meetings recorded on iPhone arrive through their own iCloud zone
        // and are filed into project folders by the local server.
        let inbox = (meetingInbox as? MeetingInbox) ?? MeetingInbox(localAPI: supervisor.localURL)
        meetingInbox = inbox
        Task { await inbox.start() }
    }

    private func stopCloudKit() {
        guard #available(macOS 14.0, *) else { return }
        (cloudCoordinator as? CloudKitCoordinator)?.stop()
        if let inbox = meetingInbox as? MeetingInbox {
            Task { await inbox.stop() }
        }
    }

    static func hasAgendaCloudKitEntitlement() -> Bool {
        guard
            let task = SecTaskCreateFromSelf(nil),
            let value = SecTaskCopyValueForEntitlement(
                task,
                "com.apple.developer.icloud-container-identifiers" as CFString,
                nil
            ),
            let containers = value as? [String]
        else { return false }
        return containers.contains(agendaCloudContainerIdentifier)
    }
}
