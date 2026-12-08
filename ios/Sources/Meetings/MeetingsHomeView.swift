import AgendaMeetingCore
import SwiftUI

/// Speaker colours, owner first.
enum MeetingSpeakerColors {
    static let palette: [Color] = [
        AgendaPalette.running, AgendaPalette.inProgress, AgendaPalette.flagged,
        AgendaPalette.review, AgendaPalette.blocker, .blue, .green, .pink,
    ]

    static func color(for key: String, in transcript: MeetingTranscript) -> Color {
        if transcript.speaker(key)?.isOwner == true { return AgendaPalette.accent }
        let others = transcript.speakers.filter { !$0.isOwner }.map(\.key)
        let index = others.firstIndex(of: key) ?? 0
        return palette[index % palette.count]
    }
}

/// Entry point: recorded meetings and the button to start a new one.
struct MeetingsHomeView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: MeetingLibrary
    @EnvironmentObject private var sync: MobileSyncController
    var preselectedProjectID: String?
    @State private var showingNew = false
    @State private var showingSettings = false
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if library.voiceProfile == nil {
                    Section {
                        Button {
                            showingSettings = true
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Teach Agenda your voice")
                                        .foregroundStyle(AgendaPalette.text)
                                    Text("Read a short passage once, and transcripts will label you automatically.")
                                        .font(.footnote)
                                        .foregroundStyle(AgendaPalette.muted)
                                }
                            } icon: {
                                Image(systemName: "person.wave.2")
                                    .foregroundStyle(AgendaPalette.accent)
                            }
                        }
                    }
                }
                if library.meetings.isEmpty {
                    Section {
                        Text("No meetings yet. Tap Record to capture an in-person meeting. Audio and transcription stay on this iPhone until you send the transcript to a project on your Mac.")
                            .font(.subheadline)
                            .foregroundStyle(AgendaPalette.muted)
                    }
                } else {
                    Section("Meetings") {
                        ForEach(library.meetings) { meeting in
                            NavigationLink(value: meeting.id) {
                                MeetingRow(meeting: meeting, progress: library.progress)
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                library.delete(library.meetings[index].id)
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AgendaPalette.background)
            .navigationTitle("Meetings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { id in
                MeetingDetailView(meetingID: id)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Meeting settings")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    showingNew = true
                } label: {
                    Label("Record a meeting", systemImage: "record.circle")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(AgendaPalette.accent)
                .padding(.horizontal)
                .padding(.bottom, 8)
                .accessibilityIdentifier("record-meeting")
            }
            .sheet(isPresented: $showingNew) {
                NewMeetingView(preselectedProjectID: preselectedProjectID) { id in
                    showingNew = false
                    path = [id]
                }
            }
            .sheet(isPresented: $showingSettings) {
                MeetingSettingsView()
            }
            .task {
                #if DEBUG
                await loadDebugFixtures()
                #endif
                await library.refreshFilingStatus()
            }
            .refreshable {
                await library.refreshFilingStatus()
            }
        }
        .tint(AgendaPalette.accent)
    }
}

#if DEBUG
extension MeetingsHomeView {
    /// Simulator self-tests: `-AgendaMeetingFixture /path/to/audio`
    /// imports a recording once (as a one-on-one with "Alex");
    /// `-AgendaMeetingEnrollFixture /path` builds the voice profile from a
    /// clip; `-AgendaOpenFirstMeeting YES` opens the newest meeting.
    /// Keep fixtures outside ~/Documents (a hidden privacy prompt blocks
    /// the simulator from reading it).
    func loadDebugFixtures() async {
        let defaults = UserDefaults.standard
        if let enroll = defaults.string(forKey: "AgendaMeetingEnrollFixture"),
           library.voiceProfile == nil {
            library.settings.ownerLabel = defaults.string(forKey: "AgendaMeetingOwner") ?? "Me"
            try? await library.enroll(from: URL(fileURLWithPath: enroll), addToExisting: false)
        }
        if let fixture = defaults.string(forKey: "AgendaMeetingFixture"),
           !library.meetings.contains(where: { $0.title == "Fixture meeting" }) {
            _ = try? library.importRecording(
                from: URL(fileURLWithPath: fixture),
                title: "Fixture meeting",
                projectStableID: sync.store.projects.first?.id,
                projectName: sync.store.projects.first?.name,
                attendees: ["Alex"],
                expectedSpeakers: 2
            )
        }
        if defaults.bool(forKey: "AgendaOpenFirstMeeting"), let first = library.meetings.first {
            path = [first.id]
        }
    }
}
#endif

struct MeetingRow: View {
    let meeting: StoredMeeting
    let progress: MeetingLibrary.Progress?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(meeting.displayTitle)
                .font(.system(.body, design: .serif, weight: .semibold))
                .foregroundStyle(AgendaPalette.text)
            HStack(spacing: 6) {
                Text(meeting.startedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                Text("·")
                Text(MeetingMarkdown.durationText(meeting.durationSeconds))
                if let project = meeting.projectName {
                    Text("·")
                    Text(project).lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(AgendaPalette.muted)
            MeetingStatusLabel(meeting: meeting, progress: progress)
        }
        .padding(.vertical, 2)
    }
}

struct MeetingStatusLabel: View {
    let meeting: StoredMeeting
    let progress: MeetingLibrary.Progress?

    var body: some View {
        let (text, icon, color) = describe()
        Label(text, systemImage: icon)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
    }

    private func describe() -> (String, String, Color) {
        if let progress, progress.meetingID == meeting.id {
            return ("\(progress.stage) \(Int(progress.fraction * 100))%", "waveform", AgendaPalette.running)
        }
        switch meeting.phase {
        case .recording:
            return ("Recording", "record.circle", AgendaPalette.blocker)
        case .recorded:
            return ("Waiting to transcribe", "clock", AgendaPalette.muted)
        case .transcribing, .separatingSpeakers:
            return ("Processing", "waveform", AgendaPalette.running)
        case .failed:
            return ("Failed: \(meeting.failure ?? "unknown")", "exclamationmark.triangle", AgendaPalette.blocker)
        case .ready:
            if let error = meeting.upload.macError {
                return ("Mac couldn't file it: \(error)", "exclamationmark.triangle", AgendaPalette.blocker)
            }
            if meeting.isFiled {
                return ("Filed on Mac", "checkmark.circle", AgendaPalette.running)
            }
            if meeting.upload.revisionSent >= meeting.revision {
                return ("Sent; waiting for your Mac", "icloud.and.arrow.up", AgendaPalette.muted)
            }
            if let error = meeting.upload.sendError {
                return ("Not sent: \(error)", "icloud.slash", AgendaPalette.flagged)
            }
            if meeting.projectStableID == nil {
                return ("Ready · choose a project to file it", "doc.text", AgendaPalette.muted)
            }
            return meeting.upload.revisionSent > 0
                ? ("Edited since sending", "pencil", AgendaPalette.flagged)
                : ("Ready to send", "doc.text", AgendaPalette.muted)
        }
    }
}

/// Picks a project from the synced board.
struct MeetingProjectPicker: View {
    @EnvironmentObject private var sync: MobileSyncController
    @Binding var projectID: String?
    @State private var search = ""

    static let recentKey = "agenda.meetings.recentProjects"

    static func remember(_ id: String?) {
        guard let id else { return }
        var recent = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        UserDefaults.standard.set(Array(recent.prefix(6)), forKey: recentKey)
    }

    var body: some View {
        let recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        let projects = sync.store.projects
        let filtered = projects
            .filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        List {
            Button {
                projectID = nil
            } label: {
                row(name: "No project (keep on iPhone)", selected: projectID == nil)
            }
            if search.isEmpty {
                let recentProjects = recent.compactMap { id in projects.first { $0.id == id } }
                if !recentProjects.isEmpty {
                    Section("Recent") {
                        ForEach(recentProjects) { project in
                            Button { projectID = project.id } label: {
                                row(name: project.name, selected: projectID == project.id)
                            }
                        }
                    }
                }
            }
            Section("All projects") {
                ForEach(filtered) { project in
                    Button { projectID = project.id } label: {
                        row(name: project.name, selected: projectID == project.id)
                    }
                }
            }
        }
        .searchable(text: $search)
        .navigationTitle("Project")
    }

    private func row(name: String, selected: Bool) -> some View {
        HStack {
            Text(name).foregroundStyle(AgendaPalette.text)
            Spacer()
            if selected {
                Image(systemName: "checkmark").foregroundStyle(AgendaPalette.accent)
            }
        }
    }
}

/// Title, project and who's there, then record.
struct NewMeetingView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: MeetingLibrary
    @EnvironmentObject private var sync: MobileSyncController
    var preselectedProjectID: String?
    var onStarted: (String) -> Void

    @State private var title = ""
    @State private var projectID: String?
    @State private var attendeesText = ""
    @State private var oneOnOne = true
    @State private var recording: RecordingSession?
    @State private var problem: String?
    @State private var importing = false

    struct RecordingSession: Identifiable {
        let id: String
        let url: URL
    }

    private var attendees: [String] {
        attendeesText
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private var projectName: String? {
        sync.store.projects.first { $0.id == projectID }?.name
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title (optional)", text: $title)
                        .accessibilityIdentifier("meeting-title")
                    NavigationLink {
                        MeetingProjectPicker(projectID: $projectID)
                    } label: {
                        HStack {
                            Text("Project")
                            Spacer()
                            Text(projectName ?? "None")
                                .foregroundStyle(AgendaPalette.muted)
                        }
                    }
                }
                Section {
                    TextField("Who else is there? (names, comma-separated)", text: $attendeesText)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("meeting-attendees")
                    Toggle("One-on-one", isOn: $oneOnOne)
                } header: {
                    Text("People")
                } footer: {
                    Text(oneOnOne
                        ? "Agenda will look for exactly two voices: yours and \(attendees.first ?? "the other person's")."
                        : "Agenda will work out how many people spoke. Names are given to voices by how much they talk; you can fix them afterwards.")
                }
                if library.voiceProfile == nil {
                    Section {
                        Label("No voice profile yet: you'll be \"Speaker 1\" or \"Speaker 2\" until you say which is you. Set one up in Meeting settings.", systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(AgendaPalette.muted)
                    }
                }
                Section {
                    Label("Ask before recording. Audio stays on this iPhone; only the transcript (and audio, if you choose) goes to your Mac through your own iCloud.", systemImage: "hand.raised")
                        .font(.footnote)
                        .foregroundStyle(AgendaPalette.muted)
                }
                Section {
                    Button {
                        importing = true
                    } label: {
                        Label("Import a recording instead…", systemImage: "square.and.arrow.down")
                    }
                } footer: {
                    Text("For example a Voice Memo. It's transcribed the same way, using the title, project and people above.")
                }
                if let problem {
                    Section {
                        Text(problem).foregroundStyle(AgendaPalette.blocker)
                    }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie]) { result in
                switch result {
                case .success(let url):
                    importFile(url)
                case .failure(let error):
                    problem = error.localizedDescription
                }
            }
            .navigationTitle("New meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Record") { Task { await start() } }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("start-recording")
                }
            }
            .onAppear {
                if projectID == nil { projectID = preselectedProjectID }
            }
            .onChange(of: attendeesText) { _, _ in
                if attendees.count > 1 { oneOnOne = false }
            }
            .fullScreenCover(item: $recording) { session in
                RecordingView(meetingID: session.id, fileURL: session.url) {
                    recording = nil
                    onStarted(session.id)
                }
            }
        }
    }

    private var resolvedTitle: String {
        if !title.trimmingCharacters(in: .whitespaces).isEmpty {
            return title
        } else if let first = attendees.first {
            return attendees.count == 1 ? "Meeting with \(first)" : "Meeting with \(attendees.joined(separator: ", "))"
        }
        return "Meeting " + Date().formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    private func importFile(_ url: URL) {
        MeetingProjectPicker.remember(projectID)
        do {
            let id = try library.importRecording(
                from: url,
                title: resolvedTitle,
                projectStableID: projectID,
                projectName: projectName,
                attendees: attendees,
                expectedSpeakers: oneOnOne ? 2 : nil
            )
            onStarted(id)
        } catch {
            problem = "Couldn't import that file: \(error.localizedDescription)"
        }
    }

    private func start() async {
        guard await MeetingRecorder.requestPermission() else {
            problem = "Agenda needs microphone access. Turn it on in Settings > Agenda > Microphone."
            return
        }
        MeetingProjectPicker.remember(projectID)
        let (meeting, url) = library.beginRecording(
            title: resolvedTitle,
            projectStableID: projectID,
            projectName: projectName,
            attendees: attendees,
            expectedSpeakers: oneOnOne ? 2 : nil
        )
        recording = RecordingSession(id: meeting.id, url: url)
    }
}

/// The screen shown while recording.
struct RecordingView: View {
    @EnvironmentObject private var library: MeetingLibrary
    @StateObject private var recorder = MeetingRecorder()
    let meetingID: String
    let fileURL: URL
    var onFinished: () -> Void

    @State private var bookmarks: [MeetingBookmark] = []
    @State private var notes = ""
    @State private var confirmingStop = false
    @State private var startError: String?
    @FocusState private var notesFocused: Bool

    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 10)
            Text(library.meeting(meetingID)?.displayTitle ?? "Meeting")
                .font(.system(.title3, design: .serif, weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(AgendaPalette.text)
            Text(MeetingMarkdown.timestamp(recorder.elapsed))
                .font(.system(size: 56, weight: .light, design: .rounded).monospacedDigit())
                .foregroundStyle(AgendaPalette.text)
                .accessibilityIdentifier("recording-timer")
            levelMeter
            Text(stateText)
                .font(.footnote)
                .foregroundStyle(recorder.state == .recording ? AgendaPalette.muted : AgendaPalette.flagged)
            if let problem = recorder.lastProblem ?? startError {
                Text(problem)
                    .font(.footnote)
                    .foregroundStyle(AgendaPalette.blocker)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 28) {
                Button {
                    if recorder.state == .recording { recorder.pause() } else { recorder.resume() }
                } label: {
                    Image(systemName: recorder.state == .recording ? "pause.fill" : "play.fill")
                        .font(.title2)
                        .frame(width: 64, height: 64)
                        .background(Circle().fill(AgendaPalette.elevated))
                }
                .accessibilityLabel(recorder.state == .recording ? "Pause" : "Resume")

                Button {
                    confirmingStop = true
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                        .frame(width: 84, height: 84)
                        .background(Circle().fill(AgendaPalette.blocker))
                }
                .accessibilityLabel("Stop recording")
                .accessibilityIdentifier("stop-recording")

                Button {
                    let mark = MeetingBookmark(time: recorder.currentTime)
                    bookmarks.append(mark)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "star.fill").font(.title2)
                        if !bookmarks.isEmpty {
                            Text("\(bookmarks.count)").font(.caption2.weight(.bold))
                        }
                    }
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(AgendaPalette.elevated))
                }
                .accessibilityLabel("Bookmark this moment")
            }
            .foregroundStyle(AgendaPalette.accent)

            VStack(alignment: .leading, spacing: 6) {
                Text("Notes (optional)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AgendaPalette.muted)
                TextEditor(text: $notes)
                    .focused($notesFocused)
                    .frame(minHeight: 80, maxHeight: 140)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 10).fill(AgendaPalette.elevated))
            }
            .padding(.horizontal)
            Text("You can lock the screen; recording continues. Keep the phone between you and the other person, face up.")
                .font(.caption)
                .foregroundStyle(AgendaPalette.faint)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)
            Spacer(minLength: 10)
        }
        .padding()
        .background(AgendaPalette.background.ignoresSafeArea())
        .onTapGesture { notesFocused = false }
        .task {
            guard recorder.state == .idle else { return }
            do {
                try recorder.start(to: fileURL)
            } catch {
                startError = error.localizedDescription
            }
        }
        .confirmationDialog("Stop recording?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop and transcribe") { finish() }
            Button("Keep recording", role: .cancel) {}
        } message: {
            Text("Transcription runs on this iPhone and takes a few minutes for a long meeting. Keep Agenda open while it works.")
        }
        .interactiveDismissDisabled()
    }

    private var stateText: String {
        switch recorder.state {
        case .idle: return "Starting…"
        case .recording: return "Recording"
        case .paused: return "Paused"
        case .interrupted: return "Paused by a call; resumes when it ends"
        }
    }

    private var levelMeter: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(AgendaPalette.softBorder)
                Capsule()
                    .fill(recorder.level > 0.85 ? AgendaPalette.flagged : AgendaPalette.running)
                    .frame(width: max(6, geometry.size.width * recorder.level))
                    .animation(.linear(duration: 0.1), value: recorder.level)
            }
        }
        .frame(height: 8)
        .padding(.horizontal, 50)
        .accessibilityHidden(true)
    }

    private func finish() {
        let duration = recorder.stop()
        library.finishRecording(meetingID, duration: duration, bookmarks: bookmarks, notes: notes)
        onFinished()
    }
}
