import SwiftUI

struct ContentView: View {
    @EnvironmentObject var webState: WebViewState
    @EnvironmentObject var serverController: LocalServerController
    @ObservedObject private var recorder = MeetingRecorderController.shared

    var body: some View {
        ZStack {
            if let url = serverController.activeURL {
                WebView(url: url, state: webState)
            } else if case .error(let message) = serverController.supervisor.status {
                StartupFailureView(
                    message: message,
                    logLines: serverController.supervisor.logLines,
                    retry: {
                        Task { await serverController.retry() }
                    },
                    killStale: message.contains("already in use") ? {
                        Task {
                            await serverController.supervisor.killStaleServer()
                            await serverController.retry()
                        }
                    } : nil
                )
            } else {
                ProgressView(serverController.supervisor.status.message)
            }

            if let error = webState.loadError, serverController.activeURL != nil {
                OfflineFallbackView(
                    error: error,
                    status: serverController.supervisor.status,
                    retry: {
                        Task { await serverController.retry() }
                    },
                    killStale: {
                        Task {
                            await serverController.supervisor.killStaleServer()
                            await serverController.retry()
                        }
                    }
                )
                .task(id: error) {
                    serverController.navigationFailed()
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            OwnCodeBadge(state: serverController.supervisor.ownCode) {
                Task { await serverController.useBuiltInCode() }
            }
            .padding(10)
        }
        .onReceive(NotificationCenter.default.publisher(for: .agendaOpenMeetingRecorder)) { _ in
            // The recorder opens under the board's mic button.
            NSApp.activate(ignoringOtherApps: true)
            webState.webView?.evaluateJavaScript("document.getElementById('record-meeting-btn')?.click()")
        }
        .onReceive(recorder.$recorderState) { state in
            webState.webView?.evaluateJavaScript(
                "window.agendaSetRecording && window.agendaSetRecording(\(state != .idle))"
            )
        }
        .onReceive(recorder.$joinable) { sessions in
            // The board's record button offers Join while another device
            // records (the device's name, or null).
            let name = sessions.first.map { "\"\($0.deviceName.replacingOccurrences(of: "\"", with: ""))\"" } ?? "null"
            webState.webView?.evaluateJavaScript(
                "window.agendaSetJoinable && window.agendaSetJoinable(\(name))"
            )
        }
        .onReceive(recorder.$toReview) { pending in
            // A count on the record button while meetings wait for review.
            webState.webView?.evaluateJavaScript(
                "window.agendaSetReviewCount && window.agendaSetReviewCount(\(pending.count))"
            )
        }
    }
}

/// Actionable failure state for errors that happen before WKWebView can load.
struct StartupFailureView: View {
    let message: String
    let logLines: [String]
    let retry: () -> Void
    let killStale: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Agenda couldn't start")
                .font(.title2)
                .fontWeight(.semibold)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            if !logLines.isEmpty {
                ScrollView {
                    Text(logLines.suffix(12).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxWidth: 560, maxHeight: 180)
                .background(.quaternary.opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button("Retry", action: retry)
                    .keyboardShortcut("r", modifiers: .command)
                if let killStale {
                    Button("Stop stale server and retry", action: killStale)
                }
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

/// Native SwiftUI placeholder shown when the local server navigation fails.
struct OfflineFallbackView: View {
    let error: String
    let status: PythonStatus
    let retry: () -> Void
    let killStale: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("Can't reach Agenda")
                .font(.title2)
                .fontWeight(.semibold)
            Text(error)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Retry", action: retry)
                .keyboardShortcut("r", modifiers: .command)
            if case .error(let message) = status, message.contains("already in use") {
                Button("Stop stale local server and retry", action: killStale)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

/// A small marker while the board runs from the user's own copy of
/// Agenda's code, or when a copy is set but couldn't be used. Hidden when
/// the app runs its built-in code, as it does for nearly everyone.
struct OwnCodeBadge: View {
    let state: OwnCodeState
    let useBuiltIn: () -> Void
    @State private var showingDetail = false

    var body: some View {
        switch state {
        case .off:
            EmptyView()
        case .running(let path):
            badge(
                symbol: "hammer.fill",
                title: "Your own code",
                detail: "Agenda is running the code in \(path). Sync and your iPhone work as usual.",
                tint: .accentColor
            )
        case .notUsed(let reason):
            badge(
                symbol: "exclamationmark.triangle.fill",
                title: "Built-in code",
                detail: reason,
                tint: .orange
            )
        }
    }

    private func badge(symbol: String, title: String, detail: String, tint: Color) -> some View {
        Button {
            showingDetail.toggle()
        } label: {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("own-code-badge")
        .help(detail)
        .popover(isPresented: $showingDetail, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text(detail)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Use built-in code") {
                    showingDetail = false
                    useBuiltIn()
                }
            }
            .padding(14)
            .frame(width: 300)
        }
    }
}
