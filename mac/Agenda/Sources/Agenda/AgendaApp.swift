import SwiftUI
import Sparkle

final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var supervisor: PythonSupervisor?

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
                .environmentObject(loginItemController)
        }
    }
}

/// Agenda ▸ Settings… (⌘,). With `settings_in_one_place` on and the board
/// loaded, it brings the main window forward and opens the board's Settings
/// drawer; otherwise (switch off, or the page can't load) it opens the
/// native Settings window, as before.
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
        Task { @MainActor in
            let on = await serverController.refreshSettingsInOnePlace()
            guard on, webState.loadError == nil,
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

struct SettingsView: View {
    let updater: SPUUpdater
    @EnvironmentObject var serverController: LocalServerController
    @EnvironmentObject var loginItemController: LoginItemController

    private var versionLabel: String { MacSettingsHost.versionLabel }

    var body: some View {
        Form {
            Text("Agenda")
                .font(.headline)
            Text("Local data: \(serverController.activeURL?.absoluteString ?? "Starting…")")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(versionLabel)
                .font(.caption)
                .foregroundStyle(.secondary)

            if serverController.settingsInOnePlace {
                // Labs "Settings in one place": everything else lives in the
                // board's Settings drawer. This window stays for when the
                // board can't load.
                Section {
                    Text("Agenda's settings are in the board's Settings drawer (⌘, while the board is open). These are here in case the board can't load.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                dataAndSupport(includeAgentPack: false)
            } else {
                // Only builds that can sync (the official app) show the switch.
                if serverController.cloudSyncAvailable {
                    Section("iPhone and iPad") {
                        Toggle(
                            "Sync with iPhone and iPad",
                            isOn: Binding(
                                get: { serverController.cloudSyncEnabled },
                                set: { serverController.setCloudSyncEnabled($0) }
                            )
                        )
                        Text("Keeps a copy of your board and meeting recordings in your own private iCloud so Agenda for iPhone can show and edit it. Your Mac stays the master copy.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                dataAndSupport(includeAgentPack: true)

                Section("On-device intelligence") {
                    Text("Agenda uses Apple Intelligence locally for concise todo titles and Pulse insights when available. Board evidence and deterministic fallbacks keep these features useful without a model or network connection.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Toggle(
                        "Launch Agenda at login",
                        isOn: Binding(
                            get: { loginItemController.enabled },
                            set: { loginItemController.setEnabled($0) }
                        )
                    )
                    if let message = loginItemController.statusMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if loginItemController.statusMessage?.contains("Approval required") == true {
                        Button("Open Login Items Settings") {
                            loginItemController.openSystemSettings()
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 470)
        .task { await serverController.refreshSettingsInOnePlace() }
    }

    @ViewBuilder
    private func dataAndSupport(includeAgentPack: Bool) -> some View {
        Section("Data and support") {
            Button("Check for Updates…") {
                updater.checkForUpdates()
            }
            .disabled(!updater.canCheckForUpdates)
            Button("Reveal Backups in Finder", action: MacSettingsHost.revealBackups)
            if includeAgentPack {
                Button(
                    "Reveal Agent Integration Pack…",
                    action: MacSettingsHost.revealAgentIntegrationPack
                )
            }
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
}
