import AppKit
import Foundation
import Sparkle
import WebKit

// MARK: - Settings in one place
//
// The board's Settings drawer is Agenda's one Settings panel. Inside the
// Mac app it shows a "This Mac" section with the native
// app's own settings: sync with iPhone and iPad, launch at login, updates,
// backups, the agent pack, and Report a Problem. The page talks to this
// bridge through `window.webkit.messageHandlers.agendaSettings`, which
// exists only inside the Mac app, so a browser or the dev server never
// shows the section. All the real work stays in Swift; the page only asks
// for the current values and sends changes.
//
// Messages are objects with an "action" (plus "value" for the switches);
// every reply is the full, current state (see `NativeSettingsState`).
//
//   {"action": "state"}
//   {"action": "setSync", "value": true}
//   {"action": "setLaunchAtLogin", "value": false}
//   {"action": "addLinkApp", "value": "https://example.com"}   (asks which app)
//   {"action": "removeLinkApp", "value": "https://example.com/"}
//   {"action": "checkForUpdates" | "revealBackups" | "revealAgentPack"
//              | "reportProblem" | "openLoginItems"}

/// What the drawer's "This Mac" section shows.
struct NativeSettingsState: Equatable {
    var version: String
    var build: String
    var localAddress: String?
    var syncAvailable: Bool
    var syncEnabled: Bool
    /// The sync engine's latest status line, when sync is running.
    var syncStatus: String?
    var launchAtLoginAvailable: Bool
    var launchAtLogin: Bool
    var launchAtLoginMessage: String?
    var launchAtLoginNeedsApproval: Bool
    var canCheckForUpdates: Bool
    /// Sites whose links open in an app (LinkApps); none until the user adds one.
    var linkApps: [LinkApp] = []

    /// The reply sent to the page: only JSON-friendly values.
    var dictionary: [String: Any] {
        [
            "version": version,
            "build": build,
            "localAddress": localAddress ?? NSNull(),
            "sync": [
                "available": syncAvailable,
                "enabled": syncEnabled,
                "status": syncStatus ?? NSNull(),
            ] as [String: Any],
            "launchAtLogin": [
                "available": launchAtLoginAvailable,
                "enabled": launchAtLogin,
                "message": launchAtLoginMessage ?? NSNull(),
                "needsApproval": launchAtLoginNeedsApproval,
            ] as [String: Any],
            "canCheckForUpdates": canCheckForUpdates,
            "linkApps": linkApps.map {
                ["address": $0.address, "app": $0.appName, "installed": $0.isInstalled] as [String: Any]
            },
        ]
    }
}

enum NativeSettingsAction: String, CaseIterable {
    case checkForUpdates
    case revealBackups
    case revealAgentPack
    case reportProblem
    case openLoginItems
}

enum NativeSettingsRequest: Equatable {
    case state
    case setSync(Bool)
    case setLaunchAtLogin(Bool)
    case addLinkApp(String)
    case removeLinkApp(String)
    case perform(NativeSettingsAction)

    /// Parses a message body from the page; nil if it isn't one we know.
    init?(body: Any) {
        guard let object = body as? [String: Any],
              let action = object["action"] as? String else { return nil }
        // A JS boolean arrives as an NSNumber; take only true/false, not 0/1.
        let flag: Bool? = {
            guard let number = object["value"] as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }()
        switch action {
        case "state":
            self = .state
        case "setSync":
            guard let flag else { return nil }
            self = .setSync(flag)
        case "setLaunchAtLogin":
            guard let flag else { return nil }
            self = .setLaunchAtLogin(flag)
        case "addLinkApp", "removeLinkApp":
            guard let address = object["value"] as? String, address.count <= 2000 else { return nil }
            self = action == "addLinkApp" ? .addLinkApp(address) : .removeLinkApp(address)
        default:
            guard let named = NativeSettingsAction(rawValue: action) else { return nil }
            self = .perform(named)
        }
    }
}

/// The Mac app side of the bridge. `MacSettingsHost` is the real one;
/// tests use a fake.
@MainActor
protocol NativeSettingsHost: AnyObject {
    func currentState() -> NativeSettingsState
    func setCloudSync(_ enabled: Bool)
    func setLaunchAtLogin(_ enabled: Bool)
    /// Asks the user which app opens this site's links, and remembers it.
    func addLinkApp(_ address: String)
    func removeLinkApp(_ address: String)
    func perform(_ action: NativeSettingsAction)
}

/// `window.webkit.messageHandlers.agendaSettings`: replies to every message
/// with the current state, or an error string for a message it doesn't know.
final class NativeSettingsBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let name = "agendaSettings"

    private let host: @MainActor () -> NativeSettingsHost?

    init(host: @escaping @MainActor () -> NativeSettingsHost?) {
        self.host = host
    }

    @MainActor
    static func respond(to body: Any, host: NativeSettingsHost?) -> (reply: Any?, error: String?) {
        guard let host else { return (nil, "Agenda's settings aren't ready yet.") }
        guard let request = NativeSettingsRequest(body: body) else {
            return (nil, "Unknown settings message.")
        }
        switch request {
        case .state:
            break
        case .setSync(let enabled):
            host.setCloudSync(enabled)
        case .setLaunchAtLogin(let enabled):
            host.setLaunchAtLogin(enabled)
        case .addLinkApp(let typed):
            guard let address = LinkApps.normalized(typed) else {
                return (nil, "That isn't a web address. Try one like https://example.com")
            }
            host.addLinkApp(address)
        case .removeLinkApp(let address):
            host.removeLinkApp(address)
        case .perform(let action):
            host.perform(action)
        }
        return (host.currentState().dictionary, nil)
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard message.name == Self.name else {
            replyHandler(nil, "Unknown settings message.")
            return
        }
        let body = message.body
        Task { @MainActor in
            let result = Self.respond(to: body, host: host())
            replyHandler(result.reply, result.error)
        }
    }
}

// MARK: - Shared actions (native Settings window and the drawer)

/// The native app's settings actions, used by the drawer bridge and the
/// fallback Settings window so they behave the same.
@MainActor
final class MacSettingsHost: NativeSettingsHost {
    let serverController: LocalServerController
    let loginItemController: LoginItemController
    let updater: SPUUpdater

    init(serverController: LocalServerController, loginItemController: LoginItemController, updater: SPUUpdater) {
        self.serverController = serverController
        self.loginItemController = loginItemController
        self.updater = updater
    }

    static var versionInfo: (version: String, build: String) {
        let info = Bundle.main.infoDictionary ?? [:]
        return (
            info["CFBundleShortVersionString"] as? String ?? "unknown",
            info["CFBundleVersion"] as? String ?? "unknown"
        )
    }

    static var versionLabel: String {
        let info = versionInfo
        return "Version \(info.version) (\(info.build))"
    }

    func currentState() -> NativeSettingsState {
        let info = Self.versionInfo
        let message = loginItemController.statusMessage
        return NativeSettingsState(
            version: info.version,
            build: info.build,
            localAddress: serverController.activeURL?.absoluteString,
            syncAvailable: serverController.cloudSyncAvailable,
            syncEnabled: serverController.cloudSyncEnabled,
            syncStatus: serverController.cloudSyncEnabled ? serverController.cloudSyncStatus : nil,
            launchAtLoginAvailable: !AgendaRuntime.isSandbox,
            launchAtLogin: loginItemController.enabled,
            launchAtLoginMessage: message,
            launchAtLoginNeedsApproval: message?.contains("Approval required") == true,
            canCheckForUpdates: updater.canCheckForUpdates,
            linkApps: LinkApps.load()
        )
    }

    func setCloudSync(_ enabled: Bool) {
        serverController.setCloudSyncEnabled(enabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        loginItemController.setEnabled(enabled)
    }

    // The page only names the site. Which app is the user's choice in a
    // native panel, so nothing on the page can point links at a program.
    func addLinkApp(_ address: String) {
        guard let app = LinkApps.chooseApp(for: address) else { return }
        LinkApps.save(LinkApps.adding(LinkApp(address: address, app: app), to: LinkApps.load()))
    }

    func removeLinkApp(_ address: String) {
        LinkApps.save(LinkApps.load().filter { $0.address != address })
    }

    func perform(_ action: NativeSettingsAction) {
        switch action {
        case .checkForUpdates:
            if updater.canCheckForUpdates { updater.checkForUpdates() }
        case .revealBackups:
            Self.revealBackups()
        case .revealAgentPack:
            Self.revealAgentIntegrationPack()
        case .reportProblem:
            Self.reportProblem(serverStatus: serverController.supervisor.status.message)
        case .openLoginItems:
            loginItemController.openSystemSettings()
        }
    }

    static func revealBackups() {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return }
        let backups = support
            .appendingPathComponent(AgendaRuntime.dataFolderName, isDirectory: true)
            .appendingPathComponent("backups", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: backups,
            withIntermediateDirectories: true
        )
        NSWorkspace.shared.open(backups)
    }

    static func revealAgentIntegrationPack() {
        guard let resources = Bundle.main.resourceURL else { return }
        let pack = resources.appendingPathComponent(
            "agent-integration",
            isDirectory: true
        )
        NSWorkspace.shared.open(pack)
    }

    static func reportProblem(serverStatus: String) {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let body = """
        ## What happened?


        ## What did you expect?


        ## Diagnostics
        - Agenda \(versionLabel)
        - macOS \(os)
        - Server status: \(serverStatus)

        This issue is public. Do not include private project names, notes, file
        paths, API keys, or unreviewed logs.
        """
        var components = URLComponents(
            string: "https://github.com/willschulz/agenda-releases/issues/new"
        )
        components?.queryItems = [
            URLQueryItem(name: "labels", value: "bug"),
            URLQueryItem(name: "title", value: "Bug: "),
            URLQueryItem(name: "body", value: body),
        ]
        if let url = components?.url {
            NSWorkspace.shared.open(url)
        }
    }
}
