import AgendaMeetingCore
import SwiftUI
import WebKit

/// The "Record a Meeting" window: details and a big Record button, the
/// recording controls while it runs, and recent recordings below.
struct MeetingRecorderView: View {
    @ObservedObject var controller = MeetingRecorderController.shared
    @State private var notes = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if controller.recorderState == .idle {
                setup
            } else {
                recording
            }
            if let problem = controller.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            recent
            Divider()
            voice
        }
        .padding(20)
        .frame(minWidth: 400, idealWidth: 440, minHeight: 480)
        .task { await controller.refreshProjects() }
        .onAppear { controller.watchForOtherDevices(true) }
        .onDisappear { controller.watchForOtherDevices(false) }
    }

    // MARK: Before recording

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(controller.joinable) { session in
                joinBanner(session)
            }
            TextField("Title (optional)", text: $controller.draftTitle)
                .textFieldStyle(.roundedBorder)
            Picker("Project", selection: $controller.draftProjectID) {
                Text("None (Agenda suggests one)").tag(Int?.none)
                ForEach(controller.projects) { project in
                    Text(project.name).tag(Int?.some(project.id))
                }
            }
            Picker("Who's talking", selection: $controller.draftMode) {
                ForEach(MacRecording.Mode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            if controller.draftMode != .justMe {
                TextField(
                    controller.draftMode == .oneOnOne ? "The other person's name" : "Attendees, separated by commas",
                    text: $controller.draftAttendees
                )
                .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button {
                    Task { await controller.startRecording() }
                } label: {
                    Label("Record", systemImage: "record.circle")
                        .font(.title2)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!controller.isSupported || controller.enrolling)
                Spacer()
            }
            if !controller.isSupported {
                Text("Recording meetings needs macOS 14 or later.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Another device is recording: record this meeting here too, so the
    /// recordings can fill each other's gaps.
    private func joinBanner(_ session: MeetingLiveSession) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: session.platform == "iphone" ? "iphone" : "laptopcomputer")
                .font(.title3)
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(session.deviceName) is recording “\(session.title)”")
                    .font(.callout.weight(.semibold))
                Text("Since \(session.startedAt.formatted(date: .omitted, time: .shortened))\(session.projectName.map { " · \($0)" } ?? ""). Record here too, as the same meeting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Join") {
                Task { await controller.startRecording(joining: session) }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.08)))
    }

    // MARK: While recording

    private var recording: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Circle()
                    .fill(controller.recorderState == .recording ? Color.red : Color.secondary)
                    .frame(width: 10, height: 10)
                Text(controller.current?.title ?? "Recording")
                    .font(.headline)
                Spacer()
                Text(Self.clock(controller.elapsed))
                    .font(.system(.title2, design: .monospaced))
            }
            MeetingWaveform(history: controller.history)
                .frame(height: 40)
                .accessibilityHidden(true)
            HStack {
                if controller.recorderState == .recording {
                    Button { controller.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                } else {
                    Button { controller.resume() } label: { Label("Resume", systemImage: "record.circle") }
                }
                Button { controller.addBookmark() } label: { Label("Bookmark", systemImage: "bookmark") }
                    .keyboardShortcut("b", modifiers: .command)
                Spacer()
                Button {
                    controller.updateCurrentNotes(notes)
                    notes = ""
                    controller.stopRecording()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(".", modifiers: .command)
            }
            if let count = controller.current?.bookmarks.count, count > 0 {
                Text("\(count) bookmark\(count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField("Notes (optional)", text: $notes, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: Recent recordings

    private var recent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent recordings")
                .font(.subheadline.weight(.semibold))
            let shown = controller.recordings.filter { $0.id != controller.current?.id }.prefix(6)
            if shown.isEmpty {
                Text("Meetings you record here are transcribed on this Mac and filed in Agenda.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(shown)) { recording in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(recording.title).lineLimit(1)
                        Text(status(recording))
                            .font(.caption)
                            .foregroundStyle(recording.state == .failed ? .orange : .secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    switch recording.state {
                    case .filed:
                        Button("Show") { controller.revealInFinder(recording) }
                            .buttonStyle(.link)
                    case .failed:
                        Button("Retry") { controller.retry(recording.id) }
                            .buttonStyle(.link)
                    default:
                        EmptyView()
                    }
                }
            }
        }
    }

    private func status(_ recording: MacRecording) -> String {
        let length = Self.clock(recording.durationSeconds)
        switch recording.state {
        case .recording: return "Recording…"
        case .recorded: return "\(length) · waiting to transcribe"
        case .processing: return "\(length) · \(controller.progress[recording.id] ?? "Transcribing")"
        case .filed:
            let project = recording.projectName.map { " in \($0)" } ?? ""
            return "\(length) · filed\(project)"
        case .failed: return recording.problem ?? "Failed"
        }
    }

    // MARK: Your voice

    private var voice: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Your name")
                TextField("Me", text: $controller.ownerName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
            }
            HStack(alignment: .firstTextBaseline) {
                if controller.enrolling {
                    ProgressView().controlSize(.small)
                    Text("Read aloud for 25 seconds: anything, at your normal pace…")
                        .font(.caption)
                } else if let profile = controller.voiceProfile {
                    Label("Agenda knows your voice (\(Int(profile.speechSeconds)) s of speech)", systemImage: "person.wave.2")
                        .font(.caption)
                    Spacer()
                    Button("Record again") { Task { await controller.enrollVoice() } }
                        .buttonStyle(.link)
                        .disabled(controller.recorderState != .idle)
                } else {
                    Text("Teach Agenda your voice so your lines are labelled with your name.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Record your voice") { Task { await controller.enrollVoice() } }
                        .disabled(controller.recorderState != .idle || controller.speakerModelsInstalled != true)
                }
            }
            if controller.speakerModelsInstalled == false {
                Text("Speaker models aren't installed on this Mac, so recordings here are transcribed without separating speakers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

enum MeetingRecorderWindow {
    static let id = "meeting-recorder"
}

/// File ▸ Record a Meeting… (⇧⌘R).
struct RecordMeetingCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Record a Meeting…") {
            openWindow(id: MeetingRecorderWindow.id)
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
    }
}

extension Notification.Name {
    /// The board's round Record button (static/index.html) asks for the
    /// recorder window through the web view's `agendaRecordMeeting` bridge.
    static let agendaOpenMeetingRecorder = Notification.Name("AgendaOpenMeetingRecorder")
}

/// `window.webkit.messageHandlers.agendaRecordMeeting`: "open" shows the
/// recorder window; "state" (sent when the page loads) re-sends whether a
/// recording is running and whether one elsewhere can be joined, so the
/// button shows both after a reload too.
final class RecordMeetingBridge: NSObject, WKScriptMessageHandler {
    static let name = "agendaRecordMeeting"

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.name, let body = message.body as? String else { return }
        Task { @MainActor in
            switch body {
            case "open":
                NSApp.activate(ignoringOtherApps: true)
                NotificationCenter.default.post(name: .agendaOpenMeetingRecorder, object: nil)
            case "state":
                let controller = MeetingRecorderController.shared
                let on = controller.recorderState != .idle
                _ = try? await message.webView?.evaluateJavaScript("window.agendaSetRecording && window.agendaSetRecording(\(on))")
                let name = controller.joinable.first.map { "\"\($0.deviceName.replacingOccurrences(of: "\"", with: ""))\"" } ?? "null"
                _ = try? await message.webView?.evaluateJavaScript("window.agendaSetJoinable && window.agendaSetJoinable(\(name))")
            default:
                break
            }
        }
    }
}
