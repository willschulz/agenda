import SwiftUI
import Sparkle

final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var supervisor: PythonSupervisor?
    /// Shows an `agenda://` link (TodoLink.swift). Set once the board exists;
    /// a link that starts the app waits for it.
    var openLink: ((URL) -> Void)? {
        didSet {
            guard let openLink, let url = earlyLink else { return }
            earlyLink = nil
            openLink(url)
        }
    }
    private var earlyLink: URL?

    /// Links are taken here rather than with SwiftUI's onOpenURL, which opens
    /// a second board window when a link starts the app and macOS also
    /// restores the last one.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleLink(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handleLink(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let link = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: link) else { return }
        let starting = openLink == nil
        if let openLink { openLink(url) } else { earlyLink = url }
        // With the board's window closed there's nowhere to show it. Passing
        // the link on to SwiftUI makes a new window, which then shows it.
        // While the app starts, give its own window time to appear first.
        DispatchQueue.main.asyncAfter(deadline: .now() + (starting ? 3 : 0.3)) {
            let hasWindow = NSApp.windows.contains { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }
            if !hasWindow { NSApp.delegate?.application?(NSApp, open: [url]) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        supervisor?.forceStop()
    }
}

@main
struct AgendaApp: App {
    @StateObject private var webState = WebViewState()
    @StateObject private var serverController = LocalServerController()
    @StateObject private var loginItemController = LoginItemController()
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    private let updaterController: SPUStandardUpdaterController

    init() {
        updaterController = SPUStandardUpdaterController(
            // A sandbox copy never checks for or installs updates.
            startingUpdater: !AgendaRuntime.isSandbox,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        // Single-instance guard: if another copy of this app is already
        // running (same bundle ID), activate its window and quit self
        // immediately instead of opening a second window.
        let bundleID = Bundle.main.bundleIdentifier ?? "com.willschulz.Agenda"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0 != NSRunningApplication.current }
        if let existing = others.first {
            existing.activate(options: .activateIgnoringOtherApps)
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(webState)
                .environmentObject(serverController)
                .frame(minWidth: 480, minHeight: 400)
                .onAppear {
                    if appDelegate.openLink == nil {
                        appDelegate.openLink = { [webState] in webState.openLink($0) }
                    }
                    if webState.settingsHost == nil {
                        webState.settingsHost = MacSettingsHost(
                            serverController: serverController,
                            loginItemController: loginItemController,
                            updater: updaterController.updater
                        )
                    }
                }
                .task {
                    appDelegate.supervisor = serverController.supervisor
                    if !AgendaRuntime.isSandbox {
                        await LegacyCredentialCleaner.runIfNeeded()
                    }
                    await serverController.start()
                }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appSettings) {
                SettingsCommand(webState: webState, serverController: serverController)
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    updaterController.updater.checkForUpdates()
                }
                .disabled(!updaterController.updater.canCheckForUpdates)
            }
            CommandGroup(after: .newItem) {
                RecordMeetingCommand()
            }
            CommandGroup(replacing: .textEditing) {
                // The web board has its own search pane; ⌘F opens it
                // (or refocuses it). Replacing the stock Find submenu
                // avoids a second, always-disabled ⌘F item.
                Button("Search Todos…") {
                    webState.webView?.evaluateJavaScript(
                        "typeof openAgendaSearch === 'function' && openAgendaSearch()"
                    )
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                Button("Reload") {
                    webState.reload()
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }

        Settings {
            SettingsView(updater: updaterController.updater)
                .environmentObject(serverController)
        }
    }
}

/// Agenda ▸ Settings… (⌘,). Settings live in one place, the board's
/// Settings drawer: this brings the main window forward and opens it. Only
/// when the board can't load (the server is down, or the page failed) does
/// it open the small native fallback window instead.
struct SettingsCommand: View {
    let webState: WebViewState
    let serverController: LocalServerController

    var body: some View {
        if #available(macOS 14.0, *) {
            SettingsCommandModern(webState: webState, serverController: serverController)
        } else {
            Button("Settings…") {
                SettingsCommand.open(webState: webState, serverController: serverController) {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }

    @MainActor
    static func open(
        webState: WebViewState,
        serverController: LocalServerController,
        fallback: @escaping @MainActor () -> Void
    ) {
        guard serverController.activeURL != nil, webState.loadError == nil,
              let webView = webState.webView, let window = webView.window else {
            fallback()
            return
        }
        webView.evaluateJavaScript(
            "typeof window.agendaOpenSettings === 'function' && window.agendaOpenSettings() === true"
        ) { result, _ in
            Task { @MainActor in
                guard (result as? Bool) == true else {
                    fallback()
                    return
                }
                if window.isMiniaturized { window.deminiaturize(nil) }
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
        }
    }
}

@available(macOS 14.0, *)
private struct SettingsCommandModern: View {
    let webState: WebViewState
    let serverController: LocalServerController
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            SettingsCommand.open(webState: webState, serverController: serverController) {
                openSettings()
            }
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// The fallback Settings window, for when the board can't load. Everything
/// else, sync and launch at login included, is in the board's Settings
/// drawer under "This Mac" (NativeSettingsBridge).
struct SettingsView: View {
    let updater: SPUUpdater
    @EnvironmentObject var serverController: LocalServerController

    var body: some View {
        Form {
            Text("Agenda")
                .font(.headline)
            Text("Local data: \(serverController.activeURL?.absoluteString ?? "Starting…")")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(MacSettingsHost.versionLabel)
                .font(.caption)
                .foregroundStyle(.secondary)

            Section {
                Text("Agenda's settings, including sync with iPhone and iPad, are in the board's Settings panel under This Mac (⌘, while the board is open). These are here in case the board can't load.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Data and support") {
                Button("Check for Updates…") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)
                Button("Reveal Backups in Finder", action: MacSettingsHost.revealBackups)
                Button("Report a Problem…") {
                    MacSettingsHost.reportProblem(
                        serverStatus: serverController.supervisor.status.message
                    )
                }
                Text("Agenda keeps automatic local snapshots. Problem reports open the public support tracker with version and basic diagnostics prefilled; local logs are never attached automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(width: 470)
    }
}
