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

/// Entry point: a big Record button first, optional details under it, then
/// the meetings already recorded.
struct MeetingsHomeView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: MeetingLibrary
    @EnvironmentObject private var sync: MobileSyncController
    var preselectedProjectID: String?
    @State private var draft = MeetingDraft()
    @State private var recording: RecordingSession?
    @State private var problem: String?
    @State private var importing = false
    @State private var showingSettings = false
    @State private var path: [String] = []
    @AppStorage(SharedMeetingsLab.key) private var sharedMeetingsLab = false
    @State private var joiningShared = false

    struct RecordingSession: Identifiable {
        let id: String
        let url: URL
        let draft: MeetingDraft
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    MeetingRecordHero(
                        link: library.link,
                        summary: summary,
                        record: { Task { await start() } },
                        join: { session in Task { await start(joining: session) } }
                    )
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 4, trailing: 0))
                        .tutorialAnchor(TutorialAnchorID.meetingsRecord)
                    if sharedMeetingsLab {
                        Button {
                            joiningShared = true
                        } label: {
                            Label("Join someone’s meeting…", systemImage: "qrcode.viewfinder")
                                .font(.subheadline)
                                .frame(maxWidth: .infinity)
                        }
                        .foregroundStyle(AgendaPalette.accent)
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("join-shared-meeting")
                        .tutorialAnchor(TutorialAnchorID.meetingsJoin)
                    }
                }
                Section {
                    MeetingDraftFields(draft: $draft, titlePlaceholder: "Title", anchorsSensitive: true)
                    Button {
                        importing = true
                    } label: {
                        Label("Import a recording instead…", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("import-recording")
                } header: {
                    Text("Details · all optional")
                } footer: {
                    Text(modeExplanation + " You can add or change details while recording, or afterwards.")
                        .accessibilityIdentifier("meeting-mode-footer")
                }
                if let problem {
                    Section {
                        Text(problem).foregroundStyle(AgendaPalette.blocker)
                    }
                }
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
                Section {
                    if library.meetings.isEmpty {
                        Text("No meetings yet. Audio and transcription stay on this iPhone until you send the transcript to a project on your Mac.")
                            .font(.subheadline)
                            .foregroundStyle(AgendaPalette.muted)
                    }
                    ForEach(library.meetings) { meeting in
                        NavigationLink(value: meeting.id) {
                            MeetingRow(meeting: meeting, progress: library.progress, unsentShred: library.unsentShredPolicy)
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            library.delete(library.meetings[index].id)
                        }
                    }
                } header: {
                    Text("Past meetings")
                }
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(AgendaPalette.background)
            .navigationTitle("Meetings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { id in
                MeetingDetailView(meetingID: id)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                        .tutorialAnchor(TutorialAnchorID.meetingsDone)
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
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie]) { result in
                switch result {
                case .success(let url):
                    importFile(url)
                case .failure(let error):
                    problem = error.localizedDescription
                }
            }
            .fullScreenCover(item: $recording) { session in
                RecordingView(meetingID: session.id, fileURL: session.url, draft: session.draft) {
                    recording = nil
                    path = [session.id]
                }
            }
            .sheet(isPresented: $showingSettings) {
                MeetingSettingsView()
            }
            .sheet(isPresented: $joiningShared) {
                SharedMeetingJoinSheet(askSensitive: draft.sensitive) { invite, name, sensitivity in
                    Task { await start(sharedWith: invite, name: name, sensitivity: sensitivity) }
                }
            }
            .onAppear {
                if draft.projectID == nil { draft.projectID = preselectedProjectID }
                library.link.watch(true)
                Tutorial.emit("meetingsOpened")
            }
            .onDisappear {
                library.link.watch(false)
                Tutorial.emit("meetingsClosed")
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
        // On the stack, not the list: pushing a detail screen hides the
        // list, which cancels a task attached to it, and a meeting only
        // starts waiting once it's sent, from its detail screen. The stack
        // stays on screen under its detail screens. Restarts when a
        // meeting starts waiting.
        .task(id: library.awaitingMac.map(\.id)) {
            await library.watchFiling()
        }
        .tint(AgendaPalette.accent)
    }

    private var modeExplanation: String {
        switch draft.mode {
        case .justMe:
            return "Just you, for dictation or notes to yourself. Agenda won't look for other voices."
        case .oneOnOne:
            return "Agenda will look for two voices: yours and \(draft.attendees.first ?? "the other person's")."
        case .group:
            return "Agenda will work out how many people spoke."
        }
    }

    /// What pressing Record will start, in words.
    private var summary: String {
        let title = draftTitle
        if let project = projectName {
            return "\(title) · \(project)"
        }
        return title
    }

    private var projectName: String? {
        MeetingProjectPicker.names(draft.projectIDs, in: sync.store.projects)
    }

    private var draftTitle: String {
        MeetingDraft.resolvedTitle(
            draft.title, attendees: draft.attendees, startedAt: Date(),
            expectedSpeakers: draft.expectedSpeakers
        )
    }

    private func start(joining session: MeetingLiveSession? = nil) async {
        guard await MeetingRecorder.requestPermission() else {
            problem = "Agenda needs microphone access. Turn it on in Settings > Agenda > Microphone."
            return
        }
        problem = nil
        draft.commitPendingName()
        if let session {
            // Recording a meeting another device is already recording: take
            // its title and project unless they were set here.
            if draft.title.trimmingCharacters(in: .whitespaces).isEmpty { draft.title = session.title }
            if draft.projectID == nil,
               let stable = session.projectStableID,
               sync.store.projects.contains(where: { $0.id == stable }) {
                draft.projectID = stable
            }
            // Who's talking, as set where it started (older versions don't
            // say: then not "Just me", since another device is in it).
            if let shared = session.mode.flatMap(MeetingMode.init(rawValue:)) {
                draft.select(shared)
            } else if draft.mode == .justMe {
                draft.select(.group)
            }
            if draft.attendees.isEmpty, draft.mode != .justMe {
                draft.attendees = session.attendees ?? []
            }
        }
        MeetingProjectPicker.remember(draft.projectIDs)
        let (meeting, url) = library.beginRecording(
            title: draftTitle,
            projectStableID: draft.projectID,
            moreProjectStableIDs: draft.moreProjectIDs,
            projectName: projectName,
            attendees: draft.attendees,
            expectedSpeakers: draft.expectedSpeakers,
            live: true,
            joiningSession: session?.sessionID,
            sensitive: draft.sensitive
        )
        recording = RecordingSession(id: meeting.id, url: url, draft: draft)
        draft = MeetingDraft(projectID: preselectedProjectID)
    }

    /// Labs: joining another person's shared meeting starts recording here,
    /// in their session, then connects to their phone.
    private func start(sharedWith invite: SharedMeetingInvite, name: String,
                       sensitivity: SharedMeetingSensitivity? = nil) async {
        guard await MeetingRecorder.requestPermission() else {
            problem = "Agenda needs microphone access. Turn it on in Settings > Agenda > Microphone."
            return
        }
        problem = nil
        draft.commitPendingName()
        if draft.title.trimmingCharacters(in: .whitespaces).isEmpty { draft.title = "Meeting with \(invite.hostName)" }
        if draft.attendees.isEmpty { draft.attendees = [invite.hostName] }
        if draft.mode == .justMe { draft.select(.oneOnOne) }
        let (meeting, url) = library.beginRecording(
            title: draftTitle,
            projectStableID: draft.projectID,
            moreProjectStableIDs: draft.moreProjectIDs,
            projectName: projectName,
            attendees: draft.attendees,
            expectedSpeakers: draft.expectedSpeakers,
            live: true,
            joiningSession: invite.meetingID,
            sensitive: draft.sensitive
        )
        library.shared.join(invite, localMeetingID: meeting.id, name: name, sensitivity: sensitivity)
        recording = RecordingSession(id: meeting.id, url: url, draft: draft)
        draft = MeetingDraft(projectID: preselectedProjectID)
    }

    private func importFile(_ url: URL) {
        draft.commitPendingName()
        MeetingProjectPicker.remember(draft.projectIDs)
        do {
            let id = try library.importRecording(
                from: url,
                title: draftTitle,
                projectStableID: draft.projectID,
                moreProjectStableIDs: draft.moreProjectIDs,
                projectName: projectName,
                attendees: draft.attendees,
                expectedSpeakers: draft.expectedSpeakers,
                sensitive: draft.sensitive
            )
            draft = MeetingDraft(projectID: preselectedProjectID)
            path = [id]
        } catch {
            problem = "Couldn't import that file: \(error.localizedDescription)"
        }
    }
}

#if DEBUG
@MainActor private var meetingsResetThisLaunch = false

extension MeetingsHomeView {
    static var didResetMeetings: Bool {
        get { meetingsResetThisLaunch }
        set { meetingsResetThisLaunch = newValue }
    }

    /// Simulator self-tests: `-AgendaMeetingFixture /path/to/audio`
    /// imports a recording once (as a one-on-one with "Alex", or as Just
    /// me with `-AgendaMeetingFixtureSpeakers 1`);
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
            let justMe = defaults.integer(forKey: "AgendaMeetingFixtureSpeakers") == 1
            _ = try? library.importRecording(
                from: URL(fileURLWithPath: fixture),
                title: "Fixture meeting",
                projectStableID: sync.store.projects.first?.id,
                projectName: sync.store.projects.first?.name,
                attendees: justMe ? [] : ["Alex"],
                expectedSpeakers: justMe ? 1 : 2
            )
        }
        if defaults.object(forKey: "AgendaMeetingShredDays") != nil {
            // As if the Mac had shredding on with these days, heard long
            // ago (no notice period left).
            let days = defaults.integer(forKey: "AgendaMeetingShredDays")
            library.heardShredSetting(.init(enabled: true, daysAfterReview: days), now: .distantPast)
        }
        // Once per launch: this runs each time Meetings appears, and coming
        // back from a meeting mustn't wipe it.
        if defaults.bool(forKey: "AgendaResetMeetings"), !Self.didResetMeetings {
            Self.didResetMeetings = true
            for meeting in library.meetings { library.delete(meeting.id) }
        }
        if defaults.bool(forKey: "AgendaMeetingSamples"), library.meetings.isEmpty {
            // Past meetings without audio, for screenshots and UI tests.
            let samples: [(String, [String], Double)] = [
                ("Weekly sync", ["Alex", "Sam"], 1),
                ("Meeting with Alex", ["Alex"], 3),
                ("Design review", ["Priya", "Sam", "Jordan"], 6),
                ("Planning call", ["Jordan"], 57),
            ]
            for (title, people, daysAgo) in samples {
                try? MeetingFiles.save(StoredMeeting(
                    id: UUID().uuidString, title: title,
                    startedAt: Date().addingTimeInterval(-daysAgo * 86_400),
                    durationSeconds: 1_800, projectStableID: nil, projectName: nil,
                    attendees: people, expectedSpeakers: people.count == 1 ? 2 : nil,
                    bookmarks: [], notes: "", phase: .ready, revision: 1, upload: .init()
                ))
            }
            library.reload()
        }
        // Shared meetings across two simulators without a UI test on the
        // guest: `-AgendaSharedJoinCodeFile /path -AgendaSharedJoinName Blake`
        // joins with the code in that file as soon as it appears.
        if let file = defaults.string(forKey: "AgendaSharedJoinCodeFile"), recording == nil {
            while !FileManager.default.fileExists(atPath: file) {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if let code = try? String(contentsOfFile: file, encoding: .utf8),
               let invite = try? SharedMeetingController.read(code: code) {
                await start(sharedWith: invite, name: defaults.string(forKey: "AgendaSharedJoinName") ?? "Guest",
                            sensitivity: defaults.bool(forKey: "AgendaSharedJoinSensitive") ? .sensitive : nil)
            }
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
    var unsentShred: MeetingUnsentShred.Policy? = nil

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
            if meeting.isSensitive {
                MeetingSensitiveLabel()
            }
            MeetingStatusLabel(meeting: meeting, progress: progress, unsentShred: unsentShred)
        }
        .padding(.vertical, 2)
    }
}

struct MeetingStatusLabel: View {
    let meeting: StoredMeeting
    let progress: MeetingLibrary.Progress?
    var unsentShred: MeetingUnsentShred.Policy? = nil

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
        if meeting.shreddedUnsent {
            return ("Recording deleted; it was never sent to the Mac", "scissors", AgendaPalette.muted)
        }
        if let warning = MeetingUnsentShred.warning(meeting, policy: unsentShred, now: Date()) {
            return (warning, "clock.badge.exclamationmark", AgendaPalette.flagged)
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
/// Chooses the projects a meeting is about: tap to add or remove one; the
/// first chosen is listed first.
struct MeetingProjectPicker: View {
    @EnvironmentObject private var sync: MobileSyncController
    @Binding var projectIDs: [String]
    @State private var search = ""

    static let recentKey = "agenda.meetings.recentProjects"

    static func remember(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var recent = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        recent.removeAll { ids.contains($0) }
        recent.insert(contentsOf: ids, at: 0)
        UserDefaults.standard.set(Array(recent.prefix(6)), forKey: recentKey)
    }

    /// The chosen projects' names, in order ("A, B"), or nil for none.
    static func names(_ ids: [String], in projects: [ProjectViewValue]) -> String? {
        let names = ids.compactMap { id in projects.first { $0.id == id }?.name }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    private func toggle(_ id: String) {
        if let index = projectIDs.firstIndex(of: id) {
            projectIDs.remove(at: index)
        } else {
            projectIDs.append(id)
        }
    }

    var body: some View {
        let recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        let projects = sync.store.projects
        let filtered = projects
            .filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        List {
            Button {
                projectIDs = []
            } label: {
                row(name: "No project (keep on iPhone)", selected: projectIDs.isEmpty)
            }
            if search.isEmpty {
                let recentProjects = recent.compactMap { id in projects.first { $0.id == id } }
                if !recentProjects.isEmpty {
                    Section("Recent") {
                        ForEach(recentProjects) { project in
                            Button { toggle(project.id) } label: {
                                row(name: project.name, selected: projectIDs.contains(project.id))
                            }
                        }
                    }
                }
            }
            Section("All projects") {
                ForEach(filtered) { project in
                    Button { toggle(project.id) } label: {
                        row(name: project.name, selected: projectIDs.contains(project.id))
                    }
                }
            }
        }
        .searchable(text: $search)
        .navigationTitle("Projects")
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

/// The screen shown while recording.
struct RecordingView: View {
    @EnvironmentObject private var library: MeetingLibrary
    @EnvironmentObject private var sync: MobileSyncController
    @StateObject private var recorder = MeetingRecorder()
    let meetingID: String
    let fileURL: URL
    @State var draft: MeetingDraft
    var onFinished: () -> Void

    @State private var bookmarks: [MeetingBookmark] = []
    @State private var notes = ""
    @State private var confirmingStop = false
    @State private var startError: String?
    @State private var editingDetails = false
    @AppStorage(SharedMeetingsLab.key) private var sharedMeetingsLab = false
    @FocusState private var notesFocused: Bool

    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 10)
            Text(library.meeting(meetingID)?.displayTitle ?? "Meeting")
                .font(.system(.title3, design: .serif, weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(AgendaPalette.text)
            Button {
                editingDetails = true
            } label: {
                Label(detailsSummary, systemImage: "pencil")
                    .font(.subheadline)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(AgendaPalette.elevated))
            }
            .foregroundStyle(AgendaPalette.accent)
            .accessibilityIdentifier("recording-details")
            if sharedMeetingsLab {
                SharedMeetingRecordingControls(shared: library.shared, meetingID: meetingID)
            }
            RecordingClock(meter: recorder.meter)
            RecordingLevelMeter(meter: recorder.meter)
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
                        Image(systemName: "bookmark.fill").font(.title2)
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
            Text(draft.mode == .justMe
                ? "You can lock the screen; recording continues. Hold the phone near your mouth or set it down facing you."
                : "You can lock the screen; recording continues. Keep the phone between you and the other person, face up.")
                .accessibilityIdentifier("recording-hint")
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
            // While recording, board updates from sync wait instead of
            // redrawing the whole board behind this screen every 30 s; the
            // board catches up in one redraw when recording ends.
            sync.beginTyping(sessionID: Self.boardHoldID)
            do {
                try recorder.start(to: fileURL)
            } catch {
                startError = error.localizedDescription
            }
            #if DEBUG
            // `-AgendaStopRecordingAfter <seconds>`: simulator self-tests.
            let seconds = UserDefaults.standard.double(forKey: "AgendaStopRecordingAfter")
            if seconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if recorder.state != .idle { finish() }
            }
            #endif
        }
        .onDisappear { sync.endTyping(sessionID: Self.boardHoldID) }
        .confirmationDialog("Stop recording?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop and transcribe") { finish() }
            Button("Keep recording", role: .cancel) {}
        } message: {
            Text("Transcription runs on this iPhone and takes a few minutes for a long meeting. Keep Agenda open while it works.")
        }
        .interactiveDismissDisabled()
        .sheet(isPresented: $editingDetails, onDismiss: {
            draft.commitPendingName()
        }) {
            NavigationStack {
                List {
                    Section {
                        MeetingDraftFields(draft: $draft, titlePlaceholder: "Title")
                    } footer: {
                        Text("Recording continues while you edit.")
                    }
                }
                .accessibilityIdentifier("details-sheet")
                .navigationTitle("Meeting details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { editingDetails = false }
                            .accessibilityIdentifier("details-done")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: draft) { _, draft in save(draft) }
    }

    private var detailsSummary: String {
        let project = MeetingProjectPicker.names(draft.projectIDs, in: sync.store.projects)
        var parts: [String] = []
        if let project { parts.append(project) }
        if !draft.attendees.isEmpty { parts.append(draft.attendees.joined(separator: ", ")) }
        return parts.isEmpty ? "Add details" : parts.joined(separator: " · ")
    }

    /// Writes edited details onto the meeting being recorded.
    private func save(_ draft: MeetingDraft) {
        let projectName = MeetingProjectPicker.names(draft.projectIDs, in: sync.store.projects)
        library.updateDraft(meetingID) { meeting in
            meeting.title = MeetingDraft.resolvedTitle(
                draft.title, attendees: draft.attendees, startedAt: meeting.startedAt,
                expectedSpeakers: draft.expectedSpeakers
            )
            if meeting.projectStableIDs != draft.projectIDs {
                MeetingProjectPicker.remember(draft.projectIDs)
            }
            meeting.projectStableIDs = draft.projectIDs
            meeting.projectName = projectName
            meeting.attendees = draft.attendees
            meeting.expectedSpeakers = draft.expectedSpeakers
            meeting.setSensitive(draft.sensitive)
        }
    }

    private var stateText: String {
        switch recorder.state {
        case .idle: return "Starting…"
        case .recording: return "Recording"
        case .paused: return "Paused"
        case .interrupted: return "Paused by a call; resumes when it ends"
        }
    }

    private static let boardHoldID = "meeting-recording"

    private func finish() {
        var duration = recorder.stop()
        #if DEBUG
        // `-AgendaRecordingFixtureAudio /path`: simulator self-tests record
        // silence; this puts a known recording in its place.
        if let fixture = UserDefaults.standard.string(forKey: "AgendaRecordingFixtureAudio"),
           let seconds = try? MeetingAudioImporter.convert(URL(fileURLWithPath: fixture), to: fileURL) {
            duration = seconds
        }
        #endif
        sync.endTyping(sessionID: Self.boardHoldID)
        library.finishRecording(meetingID, duration: duration, bookmarks: bookmarks, notes: notes)
        onFinished()
    }
}

/// The recording clock. It observes only the meter, so it redraws 10 times
/// a second without redrawing the rest of the recording screen.
private struct RecordingClock: View {
    @ObservedObject var meter: MeetingRecorderMeter

    var body: some View {
        Text(MeetingMarkdown.timestamp(meter.elapsed))
            .font(.system(size: 56, weight: .light, design: .rounded).monospacedDigit())
            .foregroundStyle(AgendaPalette.text)
            .accessibilityIdentifier("recording-timer")
    }
}

private struct RecordingLevelMeter: View {
    @ObservedObject var meter: MeetingRecorderMeter

    var body: some View {
        MeetingWaveform(history: meter.history)
            .frame(height: 44)
            .padding(.horizontal, 30)
            .accessibilityHidden(true)
    }
}

/// "Your Mac is recording 'Weekly sync' · Join": shown while another of the
/// user's devices records, so this iPhone can record the same meeting.
/// The big button at the top of Meetings: Record, or, while another of
/// your devices is recording a meeting, Join (recording it here too, as
/// the same meeting). Recording separately stays possible, but small.
struct MeetingRecordHero: View {
    @ObservedObject var link: MeetingDeviceLink
    let summary: String
    let record: () -> Void
    let join: (MeetingLiveSession) -> Void

    var body: some View {
        VStack(spacing: 12) {
            if let session = link.joinable.first {
                bigButton(
                    symbol: session.platform == "mac" ? "laptopcomputer" : "iphone",
                    title: "Join",
                    label: "Join the recording on \(session.deviceName)",
                    identifier: "join-recording"
                ) { join(session) }
                Text("\(session.deviceName) has been recording “\(session.title)” since \(session.startedAt.formatted(date: .omitted, time: .shortened)).")
                    .font(.subheadline)
                    .foregroundStyle(AgendaPalette.muted)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("join-summary")
                Text("Join to record it here too, as the same meeting.")
                    .font(.caption)
                    .foregroundStyle(AgendaPalette.faint)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                ForEach(link.joinable.dropFirst()) { other in
                    Button("Join \(other.deviceName)’s recording instead") { join(other) }
                        .font(.footnote)
                        .foregroundStyle(AgendaPalette.accent)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 24)
                }
                Button("Record separately", action: record)
                    .font(.footnote)
                    .foregroundStyle(AgendaPalette.faint)
                    .accessibilityIdentifier("record-meeting")
            } else {
                bigButton(symbol: "mic.fill", title: "Record", label: "Record a meeting", identifier: "record-meeting", action: record)
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(AgendaPalette.muted)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("record-summary")
                Text("Ask before recording.")
                    .font(.caption)
                    .foregroundStyle(AgendaPalette.faint)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .buttonStyle(.plain)
    }

    private func bigButton(
        symbol: String, title: String, label: String, identifier: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(AgendaPalette.blocker.opacity(0.14))
                    .frame(width: 150, height: 150)
                Circle()
                    .fill(AgendaPalette.blocker)
                    .frame(width: 116, height: 116)
                    .shadow(color: AgendaPalette.blocker.opacity(0.35), radius: 12, y: 4)
                VStack(spacing: 4) {
                    Image(systemName: symbol)
                        .font(.system(size: 34, weight: .semibold))
                    Text(title)
                        .font(.headline)
                }
                .foregroundStyle(.white)
            }
            .contentShape(Circle())
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}
