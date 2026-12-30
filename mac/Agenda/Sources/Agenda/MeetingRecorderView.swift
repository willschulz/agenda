import AgendaMeetingCore
import AppKit
import SwiftUI
import WebKit

/// The meeting recorder, shown in a popover under the board's round mic
/// button: laid out like the iPhone's recorder (a big Record button, or
/// Join while another device records; then a big timer, the waveform and
/// round Pause / Stop / Bookmark buttons), in Agenda's colours.
struct MeetingRecorderView: View {
    @ObservedObject var controller = MeetingRecorderController.shared
    @State private var notes = ""
    @State private var editingDetails = false
    @State private var showingMore = false
    @State private var titleDraft = ""
    @State private var copiedReview: Int?
    @State private var lastTrashed: MeetingRecorderController.PendingReview?

    init(lastTrashed: MeetingRecorderController.PendingReview? = nil) {
        _lastTrashed = State(initialValue: lastTrashed)
    }
    @FocusState private var titleFocused: Bool

    private typealias P = AgendaMacPalette

    var body: some View {
        VStack(spacing: 14) {
            if controller.recorderState == .idle {
                hero
                details(live: false)
            } else {
                recording
            }
            if let problem = controller.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(P.blocker)
                    .fixedSize(horizontal: false, vertical: true)
            }
            more
        }
        .padding(16)
        .frame(width: 300)
        .background(P.background)
        .foregroundStyle(P.text)
        .task { await controller.refreshProjects() }
        .onAppear {
            controller.watchForOtherDevices(true)
            Task { await controller.refreshReviews() }
        }
        .onDisappear {
            controller.watchForOtherDevices(false)
            commitTitle()
            if controller.current != nil { controller.updateCurrentNotes(notes) }
        }
    }

    // MARK: Record or Join

    private var hero: some View {
        VStack(spacing: 10) {
            if let session = controller.joinable.first {
                bigButton(
                    symbol: session.platform == "iphone" ? "iphone" : "laptopcomputer",
                    title: "Join",
                    help: "Record \(session.deviceName)’s meeting here too"
                ) {
                    Task { await controller.startRecording(joining: session) }
                }
                Text("\(session.deviceName) is recording “\(session.title)” since \(session.startedAt.formatted(date: .omitted, time: .shortened)). Join to record it here too, as the same meeting.")
                    .font(.callout)
                    .foregroundStyle(P.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(controller.joinable.dropFirst()) { other in
                    Button("Join \(other.deviceName)’s recording instead") {
                        Task { await controller.startRecording(joining: other) }
                    }
                    .buttonStyle(.plain)
                    .font(.footnote)
                    .foregroundStyle(P.accent)
                }
                Button("Record separately") { Task { await controller.startRecording() } }
                    .buttonStyle(.plain)
                    .font(.footnote)
                    .foregroundStyle(P.faint)
            } else {
                bigButton(symbol: "mic.fill", title: "Record", help: "Record a meeting (⌘↩)") {
                    Task { await controller.startRecording() }
                }
                .keyboardShortcut(.return, modifiers: .command)
                Text("Ask before recording.")
                    .font(.caption)
                    .foregroundStyle(P.faint)
            }
            if !controller.isSupported {
                Text("Recording meetings needs macOS 14 or later.")
                    .font(.caption)
                    .foregroundStyle(P.muted)
            }
        }
        .frame(maxWidth: .infinity)
        .disabled(!controller.isSupported || controller.enrolling)
    }

    private func bigButton(symbol: String, title: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(P.blocker.opacity(0.14)).frame(width: 118, height: 118)
                Circle().fill(P.blocker).frame(width: 92, height: 92)
                    .shadow(color: P.blocker.opacity(0.35), radius: 10, y: 3)
                VStack(spacing: 3) {
                    Image(systemName: symbol).font(.system(size: 26, weight: .semibold))
                    Text(title).font(.headline)
                }
                .foregroundStyle(.white)
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(title)
    }

    // MARK: Details (before, and while recording)

    /// Title, project, who's talking and participants: all optional.
    /// Before recording they set up the next recording; while recording
    /// they change it.
    private func details(live: Bool) -> some View {
        let mode = live ? (controller.current?.mode ?? .group) : controller.draftMode
        return VStack(alignment: .leading, spacing: 8) {
            Text(live ? "Details" : "Optional details")
                .font(.caption.weight(.semibold))
                .foregroundStyle(P.faint)
                .textCase(.uppercase)
            TextField("Title", text: live ? $titleDraft : $controller.draftTitle)
                .textFieldStyle(.roundedBorder)
                .focused($titleFocused)
                .onSubmit { if live { commitTitle() } }
                .onChange(of: titleFocused) { focused in if live && !focused { commitTitle() } }
            projectMenu(live ? liveProjects : $controller.draftProjectIDs)
            HStack(spacing: 8) {
                Image(systemName: "person.2")
                    .foregroundStyle(P.muted)
                    .help("How many people are talking")
                Picker("How many people", selection: live ? liveMode : $controller.draftMode) {
                    ForEach([MacRecording.Mode.justMe, .oneOnOne, .group]) { mode in
                        Text(Self.count(mode)).tag(mode).help(mode.label)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 120)
                Text(Self.explanation(mode))
                    .font(.caption)
                    .foregroundStyle(P.muted)
                    .lineLimit(1)
            }
            if mode != .justMe {
                TextField(
                    mode == .oneOnOne ? "Their name" : "Names, separated by commas",
                    text: live ? liveAttendees : $controller.draftAttendees
                )
                .textFieldStyle(.roundedBorder)
            }
            if !live {
                systemAudioOption
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(P.elevated.opacity(0.6)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(P.softBorder))
    }

    /// The projects the meeting is about: pick one or several (each pick
    /// adds or removes one).
    private func projectMenu(_ ids: Binding<[Int]>) -> some View {
        Menu {
            Button("No project") { ids.wrappedValue = [] }
            Divider()
            ForEach(controller.projects) { project in
                Toggle(project.name, isOn: Binding(
                    get: { ids.wrappedValue.contains(project.id) },
                    set: { on in
                        if on {
                            if !ids.wrappedValue.contains(project.id) { ids.wrappedValue.append(project.id) }
                        } else {
                            ids.wrappedValue.removeAll { $0 == project.id }
                        }
                    }
                ))
            }
        } label: {
            Text(controller.projectNames(ids.wrappedValue) ?? "No project")
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("The projects this meeting is about; pick again to add another. Without one, Agenda suggests one.")
    }

    private var liveProjects: Binding<[Int]> {
        Binding(
            get: {
                guard let current = controller.current else { return [] }
                return (current.projectID.map { [$0] } ?? []) + (current.moreProjectIDs ?? [])
            },
            set: { controller.updateCurrent(projectIDs: $0) }
        )
    }

    private var liveMode: Binding<MacRecording.Mode> {
        Binding(
            get: { controller.current?.mode ?? .group },
            set: { controller.updateCurrent(mode: $0) }
        )
    }

    private var liveAttendees: Binding<String> {
        Binding(
            get: { controller.current?.attendees.joined(separator: ", ") ?? "" },
            set: { controller.updateCurrent(attendees: MeetingRecorderController.names($0)) }
        )
    }

    private func commitTitle() {
        guard controller.current != nil else { return }
        let trimmed = titleDraft.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed != controller.current?.title {
            controller.updateCurrent(title: trimmed)
        }
    }

    static func count(_ mode: MacRecording.Mode) -> String {
        switch mode {
        case .justMe: return "1"
        case .oneOnOne: return "2"
        case .group: return "3+"
        }
    }

    static func explanation(_ mode: MacRecording.Mode) -> String {
        switch mode {
        case .justMe: return "Just me"
        case .oneOnOne: return "One-on-one"
        case .group: return "Group"
        }
    }

    // MARK: While recording

    /// "Also record this Mac's audio": the far end of a call. Off until
    /// the user turns it on; on macOS before 14.2 it is shown, disabled,
    /// with the reason.
    private var systemAudioOption: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle("Also record this Mac’s audio (for calls)", isOn: $controller.captureSystemAudio)
                .toggleStyle(.checkbox)
                .font(.callout)
                .disabled(!MacSystemAudio.isSupported)
                .help("Records what this Mac plays, such as the other people on a Zoom, Meet or Teams call, so they’re transcribed too, even with headphones on. It stays on this Mac and is shredded with the meeting. macOS asks once to allow System Audio Recording.")
            if !MacSystemAudio.isSupported {
                Text("Needs macOS 14.2 or later.")
                    .font(.caption)
                    .foregroundStyle(P.muted)
            } else if controller.captureSystemAudio {
                Text("Records every sound this Mac plays while recording, not just the call.")
                    .font(.caption)
                    .foregroundStyle(P.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Under the waveform while this Mac's audio is recorded: its level,
    /// and a hint when it has stayed silent.
    private var systemAudioLevel: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2")
                    .foregroundStyle(P.muted)
                ProgressView(value: controller.systemLevel)
                    .progressViewStyle(.linear)
                    .frame(width: 90)
            }
            .font(.caption)
            .help("This Mac’s audio (the call) is being recorded too.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("This Mac’s audio level")
            if controller.systemAudioSilent {
                VStack(spacing: 2) {
                    Text("Nothing from this Mac’s audio yet. If others on the call are talking, Agenda may not be allowed to record it.")
                        .font(.caption)
                        .foregroundStyle(P.flagged)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Privacy & Security") {
                        NSWorkspace.shared.open(MacSystemAudio.privacySettingsURL)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Allow Agenda under Screen & System Audio Recording. The microphone keeps recording meanwhile.")
                }
            }
        }
    }

    private var recording: some View {
        VStack(spacing: 12) {
            Button {
                titleDraft = controller.current?.title ?? ""
                editingDetails.toggle()
            } label: {
                Label(detailsSummary, systemImage: editingDetails ? "chevron.up" : "pencil")
                    .font(.callout)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(P.elevated))
                    .overlay(Capsule().strokeBorder(P.border))
            }
            .buttonStyle(.plain)
            .foregroundStyle(P.accent)
            .help("Change the title, project or who's talking")
            if editingDetails {
                details(live: true)
            }
            Text(Self.clock(controller.elapsed))
                .font(.system(size: 46, weight: .light, design: .rounded).monospacedDigit())
            MeetingWaveform(history: controller.history)
                .frame(height: 40)
                .padding(.horizontal, 8)
                .accessibilityHidden(true)
            if controller.current?.systemAudio == true {
                systemAudioLevel
            }
            Text(controller.recorderState == .recording ? "Recording" : "Paused")
                .font(.footnote)
                .foregroundStyle(controller.recorderState == .recording ? P.muted : P.flagged)
            HStack(spacing: 24) {
                roundButton(
                    symbol: controller.recorderState == .recording ? "pause.fill" : "play.fill",
                    size: 52,
                    label: controller.recorderState == .recording ? "Pause" : "Resume"
                ) {
                    if controller.recorderState == .recording { controller.pause() } else { controller.resume() }
                }
                Button {
                    commitTitle()
                    controller.updateCurrentNotes(notes)
                    notes = ""
                    editingDetails = false
                    controller.stopRecording()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(width: 68, height: 68)
                        .background(Circle().fill(P.blocker))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(".", modifiers: .command)
                .help("Stop recording (⌘.)")
                .accessibilityLabel("Stop recording")
                ZStack(alignment: .bottom) {
                    roundButton(symbol: "bookmark.fill", size: 52, label: "Bookmark this moment (⌘B)") {
                        controller.addBookmark()
                    }
                    .keyboardShortcut("b", modifiers: .command)
                    if let count = controller.current?.bookmarks.count, count > 0 {
                        Text("\(count)")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(P.accent)
                            .offset(y: 14)
                    }
                }
            }
            .padding(.bottom, 6)
            TextField("Notes (optional)", text: $notes, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
        }
        .frame(maxWidth: .infinity)
    }

    private func roundButton(symbol: String, size: CGFloat, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(P.accent)
                .frame(width: size, height: size)
                .background(Circle().fill(P.elevated))
                .overlay(Circle().strokeBorder(P.border))
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private var detailsSummary: String {
        guard let current = controller.current else { return "Details" }
        var parts = [current.title, current.mode.label]
        if let project = current.projectName { parts.append(project) }
        return parts.joined(separator: " · ")
    }

    // MARK: Meetings, your name and voice

    /// One fixed row, so the popover never changes size here: Meetings
    /// opens the board's meetings list; the voice button shows your name
    /// and voice settings in their own small popover. Above it, a line
    /// only while a recording is being transcribed or has failed.
    private var more: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if !controller.toReview.isEmpty || lastTrashed != nil {
                toReview
                Divider()
            }
            if let busy = controller.recordings.first(where: { $0.id != controller.current?.id && ($0.state == .processing || $0.state == .recorded || $0.state == .failed) }) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(busy.title): \(status(busy))")
                        .font(.caption)
                        .foregroundStyle(busy.state == .failed ? P.flagged : P.muted)
                        .lineLimit(2)
                    Spacer()
                    if busy.state == .failed {
                        Button("Retry") { controller.retry(busy.id) }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
            if let dropped = controller.dropProgress {
                // A dropped recording (e.g. Zoom audio) being transcribed.
                Text(dropped)
                    .font(.caption)
                    .foregroundStyle(P.muted)
                    .lineLimit(2)
            }
            HStack {
                Button {
                    MeetingRecorderPopover.shared.openMeetingsList()
                } label: {
                    Label("Past Meetings", systemImage: "text.bubble")
                        .font(.callout)
                }
                .buttonStyle(.plain)
                .foregroundStyle(P.accent)
                .help("Recorded meetings and their transcripts")
                Spacer()
                Button {
                    showingMore.toggle()
                } label: {
                    Label(controller.voiceProfile == nil ? "Your voice" : (controller.ownerName.isEmpty ? "Me" : controller.ownerName), systemImage: "person.wave.2")
                        .font(.callout)
                }
                .buttonStyle(.plain)
                .foregroundStyle(P.muted)
                .help("Your name and voice, so your lines are labelled with your name")
                .popover(isPresented: $showingMore, arrowEdge: .bottom) {
                    voice
                        .padding(14)
                        .frame(width: 280)
                }
            }
        }
    }

    /// Meetings that haven't had their post-meeting review: each with a
    /// button that copies the prompt that starts it in an agent.
    private var toReview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("To review")
                .font(.caption.weight(.semibold))
                .foregroundStyle(P.faint)
                .textCase(.uppercase)
                .help("Meetings whose transcript hasn't been checked and turned into todos and lab notes yet")
            ForEach(controller.toReview.prefix(5)) { meeting in
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(meeting.title).font(.callout).lineLimit(1)
                        Text(Self.reviewDetail(meeting))
                            .font(.caption)
                            .foregroundStyle(P.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(meeting.prompt, forType: .string)
                        copiedReview = meeting.id
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            if copiedReview == meeting.id { copiedReview = nil }
                        }
                    } label: {
                        Text(copiedReview == meeting.id ? "Copied ✓" : "Copy prompt")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(P.elevated))
                            .overlay(Capsule().strokeBorder(P.border))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(P.accent)
                    .fixedSize()
                    .help("Copy a prompt that has an agent review this meeting: fix the transcript, ask you about anything unclear, and file todos and lab notes in the right projects")
                    Button {
                        Task {
                            if await controller.trash(meeting) { lastTrashed = meeting }
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundStyle(P.faint)
                            .frame(width: 20, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Move to Trash: for test or accidental recordings. Restorable for 30 days from Past Meetings ▸ Trash.")
                    .accessibilityLabel("Move \(meeting.title) to Trash")
                }
            }
            if let trashed = lastTrashed {
                HStack(spacing: 6) {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(P.faint)
                    Text("“\(trashed.title)” moved to Trash")
                        .font(.caption)
                        .foregroundStyle(P.muted)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Undo") {
                        lastTrashed = nil
                        Task { await controller.restore(trashed) }
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(P.accent)
                }
                .help("Trashed meetings can be restored for 30 days from Past Meetings ▸ Trash")
            }
            if controller.toReview.count > 5 {
                Text("and \(controller.toReview.count - 5) more in Past Meetings")
                    .font(.caption)
                    .foregroundStyle(P.faint)
            }
        }
    }

    static func reviewDetail(_ meeting: MeetingRecorderController.PendingReview) -> String {
        var parts: [String] = []
        if let date = meeting.startedAt {
            parts.append(Calendar.current.isDateInToday(date)
                ? date.formatted(date: .omitted, time: .shortened)
                : date.formatted(.dateTime.month(.abbreviated).day()))
        }
        if !meeting.sources.isEmpty { parts.append(meeting.sources.joined(separator: " + ")) }
        return parts.joined(separator: " · ")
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

    private var voice: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Your name").font(.callout)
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
                        .foregroundStyle(P.muted)
                    Spacer()
                    Button("Record your voice") { Task { await controller.enrollVoice() } }
                        .disabled(controller.recorderState != .idle || controller.speakerModelsInstalled != true)
                }
            }
            if controller.speakerModelsInstalled == false {
                Text("Speaker models aren't installed on this Mac, so recordings here are transcribed without separating speakers.")
                    .font(.caption)
                    .foregroundStyle(P.muted)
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

/// Shows the recorder in a popover under the board's mic button.
@MainActor
final class MeetingRecorderPopover: NSObject, NSPopoverDelegate {
    static let shared = MeetingRecorderPopover()
    private var popover: NSPopover?
    private weak var webView: WKWebView?

    /// `rect` is the button's frame in the page (CSS pixels from the top
    /// left of the web view).
    func toggle(from webView: WKWebView, rect: CGRect) {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let host = NSHostingController(rootView: MeetingRecorderView())
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        var anchor = rect
        if !webView.isFlipped {
            anchor.origin.y = webView.bounds.height - rect.maxY
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: anchor, of: webView, preferredEdge: .maxY)
        self.popover = popover
        self.webView = webView
    }

    /// Closes the recorder and opens the board's meetings list.
    func openMeetingsList() {
        popover?.performClose(nil)
        webView?.evaluateJavaScript("document.getElementById('meetings-btn')?.click()")
    }

    func popoverDidClose(_ notification: Notification) {
        popover = nil
    }
}

/// File ▸ Record a Meeting… (⇧⌘R): opens the recorder under the board's
/// mic button.
struct RecordMeetingCommand: View {
    var body: some View {
        Button("Record a Meeting…") {
            NotificationCenter.default.post(name: .agendaOpenMeetingRecorder, object: nil)
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
    }
}

extension Notification.Name {
    /// ⇧⌘R asks the board to open the recorder from its mic button.
    static let agendaOpenMeetingRecorder = Notification.Name("AgendaOpenMeetingRecorder")
}

/// `window.webkit.messageHandlers.agendaRecordMeeting`: {"open": rect}
/// shows the recorder under the button at `rect`; "state" (sent when the
/// page loads) re-sends whether a recording is running and whether one
/// elsewhere can be joined, so the button shows both after a reload too.
final class RecordMeetingBridge: NSObject, WKScriptMessageHandler {
    static let name = "agendaRecordMeeting"

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.name else { return }
        let body = message.body
        Task { @MainActor in
            if let open = (body as? [String: Any])?["open"] as? [String: Any], let webView = message.webView {
                func number(_ key: String) -> CGFloat { CGFloat((open[key] as? NSNumber)?.doubleValue ?? 0) }
                let rect = CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height"))
                MeetingRecorderPopover.shared.toggle(from: webView, rect: rect)
                return
            }
            guard (body as? String) == "state" else { return }
            let controller = MeetingRecorderController.shared
            let on = controller.recorderState != .idle
            _ = try? await message.webView?.evaluateJavaScript("window.agendaSetRecording && window.agendaSetRecording(\(on))")
            let name = controller.joinable.first.map { "\"\($0.deviceName.replacingOccurrences(of: "\"", with: ""))\"" } ?? "null"
            _ = try? await message.webView?.evaluateJavaScript("window.agendaSetJoinable && window.agendaSetJoinable(\(name))")
            _ = try? await message.webView?.evaluateJavaScript("window.agendaSetReviewCount && window.agendaSetReviewCount(\(controller.toReview.count))")
        }
    }
}
