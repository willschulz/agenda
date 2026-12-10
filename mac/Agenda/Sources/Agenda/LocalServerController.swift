import AgendaSyncCore
import Combine
import Foundation
import Security

@MainActor
final class LocalServerController: ObservableObject {
    @Published private(set) var activeURL: URL?

    let supervisor: PythonSupervisor
    private var supervisorObservation: AnyCancellable?
    private var cloudCoordinator: AnyObject?
    private var meetingInbox: AnyObject?
    private var shadowWorker: AnyObject?

    init() {
        supervisor = PythonSupervisor()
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
            startCloudKitIfAvailable()
            startShadowWorker()
            MeetingRecorderController.shared.configure(localAPI: supervisor.localURL)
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

    private func startCloudKitIfAvailable() {
        guard
            #available(macOS 14.0, *),
            cloudCoordinator == nil,
            !AgendaRuntime.isSandbox,
            Self.hasAgendaCloudKitEntitlement()
        else { return }
        let coordinator = CloudKitCoordinator()
        cloudCoordinator = coordinator
        coordinator.start(localAPI: supervisor.localURL)
        // Meetings recorded on iPhone arrive through their own iCloud zone
        // and are filed into project folders by the local server.
        let inbox = MeetingInbox(localAPI: supervisor.localURL)
        meetingInbox = inbox
        Task { await inbox.start() }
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
