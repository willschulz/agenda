import AgendaSyncCore
import SwiftUI
import UniformTypeIdentifiers

private struct AgendaPointsEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether effort points are shown (the Mac's Settings → Effort points).
    var agendaPointsEnabled: Bool {
        get { self[AgendaPointsEnabledKey.self] }
        set { self[AgendaPointsEnabledKey.self] = newValue }
    }
}

private struct AgendaProjectSheetRoute: Identifiable {
    let id: String
}

/// The iPhone and iPad board: the Mac's board, by touch. Pinch zooms the
/// whole board; todos are changed where they are, on their cards.
struct ContentView: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var samples: AgendaSampleBoard
    @StateObject private var board = AgendaBoardController()
    @State private var showingMeetings = false
    @State private var meetingProjectID: String?
    @State private var showingSearch = false
    @State private var showingUsage = false
    @State private var showingSettings = false
    /// The offline note was shown during this time offline.
    @State private var toldOfflineSave = false
    @ObservedObject private var tutorial = TutorialPresence.shared
    /// The Calendar lab, this iPhone's own switch.
    @AppStorage(AgendaCalendarLab.key) private var calendarOn = false
    /// The window's: shaking the phone undoes the last change made here.
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let presentation = AgendaBoardPresentation(
            projects: sync.store.projects,
            todos: Self.markRunning(
                sync.store.todos, sync.store.runningTodoIDs, touched: sync.store.touchedTodoIDs
            ),
            boardOrderRows: sync.store.boardOrderRows,
            rowDefinitions: sync.store.rowDefinitions,
            now: Date(),
            keepCompletedIDs: sync.store.pendingTodoIDs,
            completedVisible: TimeInterval(sync.store.settings.retireHours) * 3600,
            includeEmptyRows: true
        )

        ZStack {
            AgendaPalette.background.ignoresSafeArea()
            AgendaTapAwayEndsEditing().frame(width: 0, height: 0)
            AgendaShakeToUndoAnchor().frame(width: 0, height: 0)
            if sync.store.projects.isEmpty {
                waitingForMac
            } else {
                AgendaBoardView(presentation: presentation) { [sync] in
                    await sync.refresh()
                    Tutorial.emit("boardRefreshed")
                }
            }
        }
        .onChange(of: Self.firstProjectKey(presentation), initial: true) { _, _ in
            let first = presentation.sections.lazy.compactMap(\.projects.first).first
            TutorialCenter.shared.firstProject = first.map { ($0.project.id, $0.project.name) }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                AgendaTopBar(history: AgendaProgressHistory(
                    todos: sync.store.todos,
                    projects: sync.store.projects,
                    pointsEnabled: sync.store.pointsEnabled
                ), showMeetings: {
                    meetingProjectID = nil
                    openMeetings()
                }, showSearch: {
                    showingSearch = true
                }, showUsage: {
                    showingUsage = true
                }, showSettings: {
                    showingSettings = true
                })
                Group {
                    if sync.isSample {
                        AgendaSampleBanner()
                    } else {
                        AgendaSyncBanner(status: sync.status, error: sync.store.lastError)
                    }
                }
                .padding(.horizontal, 18)
            }
            // The bar's background and rule run under the side safe areas,
            // edge to edge like the board below it.
            .background(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                    AgendaPalette.background
                    Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
                }
                .ignoresSafeArea(.container, edges: .horizontal)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // Hidden during Learn Agenda: it would cover the steps' todos.
            if paceDockShown, let limits = sync.store.usageLimits {
                AgendaPaceDock(limits: limits)
                    .padding(.trailing, 14)
                    .padding(.bottom, 14)
            }
        }
        .overlay(alignment: .bottom) {
            if tutorial.offerVisible, !sync.store.projects.isEmpty {
                TutorialOffer()
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = board.toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AgendaPalette.background)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(AgendaPalette.text.opacity(0.88), in: Capsule())
                    // Clear of the usage dock in the corner when it shows.
                    .padding(.bottom, paceDockShown ? 124 : 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(item: $board.editDraft) { draft in
            AgendaTodoEditSheet(
                draft: draft,
                save: { values, notes in
                    var fields = values.changes(from: draft.values)
                    if !notes.isEmpty { fields[AgendaNoteEdit.field] = notes.map(\.payload) }
                    sync.updateTodo(todoID: draft.todoID, fields: fields)
                },
                typingChanged: {
                    let sessionID = "edit-todo-\(draft.todoID)"
                    if $0 {
                        sync.beginTyping(sessionID: sessionID)
                    } else {
                        sync.endTyping(sessionID: sessionID)
                    }
                }
            )
        }
        .sheet(item: projectSheetRoute) { route in
            AgendaProjectSheet(projectID: route.id) { projectID in
                meetingProjectID = projectID
                // Let the project sheet finish closing first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    openMeetings()
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingMeetings) {
            MeetingsHomeView(preselectedProjectID: meetingProjectID)
        }
        .sheet(isPresented: $showingSearch) {
            AgendaSearchView()
        }
        .sheet(isPresented: $showingUsage) {
            AgendaUsagePanel(summary: sync.store.usageSummary)
        }
        .sheet(isPresented: $showingSettings) {
            AgendaSettingsView()
        }
        .sheet(item: $board.calendarRoute) { route in
            AgendaCalendarSheet(day: route.day)
        }
        .sheet(item: $board.datePick) { request in
            AgendaDatePickSheet(request: request)
        }
        .alert(
            deleteTitle,
            isPresented: deleteAlertShown,
            presenting: board.deleteRequest
        ) { request in
            Button("Delete", role: .destructive) {
                AgendaHaptics.tap()
                sync.deleteTodo(todoID: request.todoID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(
                request.descendantCount == 0
                    ? "The Mac keeps a recoverable copy."
                    : "This also deletes \(request.descendantCount) sub-item"
                        + (request.descendantCount == 1 ? "." : "s.")
                        + " The Mac keeps a recoverable copy."
            )
        }
        #if DEBUG
        .onAppear {
            if UserDefaults.standard.bool(forKey: "AgendaOpenMeetings") {
                showingMeetings = true
            }
        }
        #endif
        .onChange(of: sync.store.pendingMutationCount) { old, new in
            noteOfflineChange(from: old, to: new)
        }
        .onChange(of: sync.store.syncNotice) { _, notice in
            if notice != .offline { toldOfflineSave = false }
        }
        .onAppear(perform: connectTutorial)
        .onAppear(perform: connectUndo)
        .onChange(of: undoManager) { _, _ in connectUndo() }
        .environmentObject(board)
        .tint(AgendaPalette.accent)
        .environment(\.agendaPointsEnabled, sync.store.pointsEnabled)
        .environment(\.agendaCalendarOn, calendarOn)
        .environment(\.agendaPlanningEnabled, calendarOn && sync.store.scheduledDatesSupported)
        .environment(\.tutorialAnchorsActive, tutorial.active)
    }

    /// Meetings record and send audio through iCloud for the Mac to
    /// transcribe, so the sample board, which stays on this phone, has none.
    private func openMeetings() {
        if sync.isSample {
            board.showToast("Meetings need Agenda for Mac, so the sample board has none.")
        } else {
            showingMeetings = true
        }
    }

    private var paceDockShown: Bool {
        sync.store.usageLimits.map { !$0.groups.isEmpty } == true && !tutorial.active
    }

    private static func firstProjectKey(_ presentation: AgendaBoardPresentation) -> String {
        guard let first = presentation.sections.lazy.compactMap(\.projects.first).first else { return "" }
        return first.project.id + "\n" + first.project.name
    }

    /// The first change made while offline gets a brief note that it is
    /// kept here; later ones only show their rows' cloud marks.
    private func noteOfflineChange(from old: Int, to new: Int) {
        guard new > old, sync.store.syncNotice == .offline, !toldOfflineSave else { return }
        toldOfflineSave = true
        board.showToast("Saved on this iPhone until you're back online.")
    }

    /// Shake to undo: the controller registers each change with the
    /// window's undo manager and explains an undo that has to wait.
    private func connectUndo() {
        sync.undoManager = undoManager
        let board = board
        sync.notice = { board.showToast($0) }
    }

    /// What Learn Agenda needs from the board: whether a todo waits for the
    /// Mac, a way to ask iCloud for news, and closing every sheet.
    private func connectTutorial() {
        let center = TutorialCenter.shared
        let store = sync.store
        center.onSampleBoard = sync.isSample
        // A new todo counts until the Mac has added it: the tour shows that
        // happening, and moving it (Later…) needs it on the Mac.
        center.isPending = { id in
            store.statusLockedTodoIDs.contains(id) || store.pendingCreateTodoIDs.contains(id)
        }
        center.syncNow = { [weak sync] in sync?.syncNow() }
        center.register(action: "closeSheets") {
            showingMeetings = false
            showingSearch = false
            showingUsage = false
            showingSettings = false
            board.editDraft = nil
            board.calendarRoute = nil
            board.datePick = nil
            board.projectSheetID = nil
            board.editingTodoID = nil
        }
        center.register(action: "closeLater") {
            if let id = center.firstProject?.id { board.openLaterProjectIDs.remove(id) }
        }
        center.updatePresence()
        #if DEBUG
        // UI tests: start one chapter straight away.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-UITestTutorialChapter"), i + 1 < args.count {
            let chapter = args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                TutorialCenter.shared.start(chapterId: chapter)
            }
        }
        #endif
    }

    /// Scrolls (when it must) and pulls to refresh, like the board.
    private var waitingForMac: some View {
        GeometryReader { geometry in
            ScrollView {
                waitingForMacContent
                    .frame(minHeight: geometry.size.height)
            }
            // It fits the screen, so it wouldn't move under a pull otherwise.
            .scrollBounceBehavior(.always)
            .refreshable { await sync.refresh() }
        }
    }

    private var waitingForMacContent: some View {
        ContentUnavailableView {
            Label("Waiting for your Mac", systemImage: "laptopcomputer.and.iphone")
        } description: {
            Text(
                "Agenda for iPhone and iPad shows the board from Agenda for Mac, "
                + "synced through your own private iCloud. Install Agenda on your Mac, "
                + "sign in to iCloud there with this Apple ID, and open it once while online."
            )
            Text("In Agenda for Mac, open Settings and turn on “Sync with iPhone and iPad”.")
        } actions: {
            Link(
                "Get Agenda for Mac",
                destination: URL(string: "https://willschulz.github.io/agenda-releases/")!
            )
            .buttonStyle(.borderedProminent)
            .tint(AgendaPalette.accent)
            .foregroundStyle(AgendaPalette.background)
            if !sync.isSample {
                VStack(spacing: 6) {
                    Button("Try a sample board") {
                        AgendaHaptics.tap()
                        let hasBoard = !sync.store.projects.isEmpty
                        Task { await samples.open(liveHasBoard: hasBoard) }
                    }
                    .buttonStyle(.bordered)
                    .tint(AgendaPalette.accent)
                    .accessibilityIdentifier("try-sample-board")
                    Text("Made-up projects to try the app on. They stay on this iPhone and are never synced.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 6)
            }
            Text(sync.status)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(AgendaPalette.text)
    }

    private var projectSheetRoute: Binding<AgendaProjectSheetRoute?> {
        Binding(
            get: { board.projectSheetID.map(AgendaProjectSheetRoute.init(id:)) },
            set: { board.projectSheetID = $0?.id }
        )
    }

    private var deleteAlertShown: Binding<Bool> {
        Binding(
            get: { board.deleteRequest != nil },
            set: { if !$0 { board.deleteRequest = nil } }
        )
    }

    private var deleteTitle: String {
        guard let request = board.deleteRequest else { return "Delete todo?" }
        let text = request.text.count > 60
            ? String(request.text.prefix(57)) + "…"
            : request.text
        return "Delete “\(text)”?"
    }
}

/// The Mac's top bar: the serif wordmark, then a few round buttons.
extension ContentView {
    static func markRunning(
        _ todos: [TodoViewValue], _ running: Set<String>, touched: Set<String> = []
    ) -> [TodoViewValue] {
        guard !running.isEmpty || !touched.isEmpty else { return todos }
        return todos.map { todo in
            guard running.contains(todo.id) || touched.contains(todo.id) else { return todo }
            var value = todo
            value.running = running.contains(todo.id)
            value.touched = touched.contains(todo.id)
            return value
        }
    }
}

/// The header: the progress dots, and a "…" button that slides the
/// header's buttons in over the older (rightmost) days and back out.
struct AgendaTopBar: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var meetings: MeetingLibrary
    @Environment(\.agendaCalendarOn) private var calendarOn
    /// Finished work by day, for the progress dots that lead the bar (in
    /// place of a title, as the Mac's header has its dots).
    let history: AgendaProgressHistory
    let showMeetings: () -> Void
    var showSearch: () -> Void = {}
    var showUsage: () -> Void = {}
    var showSettings: () -> Void = {}

    @State private var expanded = false
    @State private var explainingOffline = false

    private enum Item: Int, CaseIterable, Identifiable {
        case record, search, usage, settings
        var id: Int { rawValue }
    }

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if calendarOn {
                    // The calendar (Labs) takes the dots' place: this week.
                    AgendaCalendarWeek(model: AgendaCalendarModel(
                        todos: sync.store.todos,
                        projects: sync.store.projects,
                        history: history,
                        pointsEnabled: sync.store.pointsEnabled,
                        dailyGoal: sync.store.dailyGoal,
                        dayOverrides: sync.store.dayOverrides,
                        pendingDayOverrides: sync.store.pendingDayOverrides
                    ))
                } else {
                    AgendaProgressDots(history: history)
                }
            }
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) { tray }
            if offline {
                offlineButton
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            moreButton
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.8), value: offline)
        .padding(.horizontal, 18)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    /// The buttons, sliding in from the "…" one after another, over a
    /// fade that hides the dots beneath them. Today stays in view.
    private var tray: some View {
        HStack(spacing: 10) {
            ForEach(Item.allCases) { item in
                if expanded {
                    button(item)
                        .transition(
                            .asymmetric(
                                insertion: .offset(x: 26).combined(with: .scale(scale: 0.5))
                                    .combined(with: .opacity)
                                    .animation(.spring(response: 0.34, dampingFraction: 0.72)
                                        .delay(Double(Item.allCases.count - 1 - item.rawValue) * 0.04)),
                                removal: .offset(x: 18).combined(with: .scale(scale: 0.6))
                                    .combined(with: .opacity)
                                    .animation(.easeIn(duration: 0.14)
                                        .delay(Double(item.rawValue) * 0.025))
                            )
                        )
                }
            }
        }
        .padding(.leading, expanded ? 64 : 0)
        .background {
            if expanded {
                LinearGradient(
                    stops: [
                        // A long, eased fade: the dots dissolve well before
                        // the first button rather than running up against it.
                        .init(color: AgendaPalette.background.opacity(0), location: 0),
                        .init(color: AgendaPalette.background.opacity(0.55), location: 0.12),
                        .init(color: AgendaPalette.background.opacity(0.9), location: 0.2),
                        .init(color: AgendaPalette.background, location: 0.26),
                    ],
                    startPoint: .leading, endPoint: .trailing
                )
                .transition(.opacity.animation(.easeOut(duration: 0.2)))
            }
        }
    }

    @ViewBuilder
    private func button(_ item: Item) -> some View {
        switch item {
        case .record:
            Button { collapse(); showMeetings() } label: {
                Image(systemName: "mic")
                    .agendaRoundButton()
                    .overlay(alignment: .topTrailing) { MeetingJoinDot(link: meetings.link) }
            }
            .accessibilityLabel(meetings.link.joinable.isEmpty ? "Meetings" : "Meetings: a recording to join")
            .accessibilityIdentifier("open-meetings")
            .tutorialAnchor(TutorialAnchorID.meetingsButton)
        case .search:
            Button { collapse(); showSearch() } label: {
                Image(systemName: "magnifyingglass").agendaRoundButton()
            }
            .accessibilityLabel("Search")
            .accessibilityIdentifier("open-search")
            .tutorialAnchor(TutorialAnchorID.searchButton)
        case .usage:
            Button { collapse(); showUsage() } label: {
                AgendaUsageGlyph().agendaRoundButton()
            }
            .accessibilityLabel("AI usage")
            .accessibilityIdentifier("open-usage")
        case .settings:
            Button { collapse(); showSettings() } label: {
                Image(systemName: "gearshape").agendaRoundButton()
            }
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("open-settings")
            .tutorialAnchor(TutorialAnchorID.settingsButton)
        }
    }

    private var moreButton: some View {
        Button {
            AgendaHaptics.tap()
            withAnimation(.spring(response: 0.34, dampingFraction: 0.8)) { expanded.toggle() }
            if expanded { Tutorial.emit("headerExpanded") }
        } label: {
            Image(systemName: expanded ? "xmark" : collapsedIcon)
                .contentTransition(.symbolEffect(.replace))
                .agendaRoundButton()
                .overlay(alignment: .topTrailing) {
                    // A recording to join shows even with the buttons away.
                    if !expanded { MeetingJoinDot(link: meetings.link) }
                }
        }
        .accessibilityLabel(expanded ? "Hide header buttons" : "Show header buttons")
        .accessibilityIdentifier("agenda-options")
        .tutorialAnchor(TutorialAnchorID.more)
        .onAppear {
            TutorialCenter.shared.register(action: "collapseHeader") { collapse() }
        }
    }

    private func collapse() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { expanded = false }
    }

    private var offline: Bool { sync.store.syncNotice == .offline }

    /// Being offline is shown by this button alone, folded or not. Tapping
    /// it says what that means; the rows' cloud marks show what is waiting.
    private var offlineButton: some View {
        Button {
            AgendaHaptics.tap()
            explainingOffline = true
        } label: {
            Image(systemName: "icloud.slash").agendaRoundButton()
        }
        .accessibilityLabel("Offline")
        .accessibilityHint("Explains what happens to changes while offline")
        .accessibilityIdentifier("agenda-offline")
        .popover(isPresented: $explainingOffline, arrowEdge: .top) {
            AgendaOfflineExplanation(pending: sync.store.pendingMutationCount)
                .presentationCompactAdaptation(.popover)
        }
        .onChange(of: offline) { _, now in
            if !now { explainingOffline = false }
        }
    }

    /// Offline is not trouble: changes wait, and its button says how many.
    private var syncTrouble: Bool {
        sync.store.lastError != nil
            || sync.store.syncNotice?.isProblem == true
            || (!offline && sync.store.stalledPendingMutationCount > 0)
    }

    /// The "…" shows sync trouble while the buttons are away. Changes on
    /// their way as usual are not trouble, and show nothing.
    private var collapsedIcon: String {
        if syncTrouble { return "exclamationmark.icloud" }
        return "ellipsis"
    }

}

private extension View {
    func agendaRoundButton() -> some View {
        font(.system(size: 15, weight: .medium))
            .foregroundStyle(AgendaPalette.muted)
            .frame(width: 38, height: 38)
            .overlay { Circle().strokeBorder(AgendaPalette.border, lineWidth: 1) }
            .contentShape(Circle())
    }
}

struct AgendaTodoEditDraft: Identifiable {
    let todoID: String
    var values: AgendaTodoEditValues
    let statusEditingDisabled: Bool
    /// A change to it is saved here and not yet on the Mac.
    var pending = false
    /// Newest first, as on the Mac.
    var notes: [AgendaNote] = []
    var notesEditable = false
    /// Shown read-only atop the sheet; the phone never edits or sends it.
    var brief: String = ""
    /// The todo's number on the Mac, shown beside the "Todo" header.
    var number: Int? = nil
    var id: String { todoID }
}

struct AgendaTodoEditSheet: View {
    @Environment(\.agendaPointsEnabled) private var pointsEnabled
    @Environment(\.agendaPlanningEnabled) private var planningEnabled
    @Environment(\.dismiss) private var dismiss
    @State private var values: AgendaTodoEditValues
    @State private var textBuffer: AgendaTodoTextBuffer
    @State private var textIsValid: Bool
    let draft: AgendaTodoEditDraft
    /// Notes rewritten here, by their place in `draft.notes`.
    @State private var rewritten: [Int: String] = [:]
    @State private var newNote = ""
    @FocusState private var focusedNote: Int?
    let save: (AgendaTodoEditValues, [AgendaNoteEdit]) -> Void
    let typingChanged: (Bool) -> Void

    init(
        draft: AgendaTodoEditDraft,
        save: @escaping (AgendaTodoEditValues, [AgendaNoteEdit]) -> Void,
        typingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.draft = draft
        self.save = save
        self.typingChanged = typingChanged
        _values = State(initialValue: draft.values)
        _textBuffer = State(
            initialValue: AgendaTodoTextBuffer(text: draft.values.text)
        )
        _textIsValid = State(
            initialValue: !draft.values.text.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty
        )
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                if !draft.brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        AgendaTodoBriefView(markdown: draft.brief)
                            .listRowBackground(
                                AgendaPalette.accentSoft
                                    .overlay(alignment: .leading) {
                                        AgendaPalette.accent.frame(width: 3)
                                    }
                            )
                    }
                }
                Section {
                    AgendaTodoTextEditor(
                        initialText: draft.values.text,
                        buffer: textBuffer,
                        isValid: $textIsValid,
                        typingChanged: typingChanged
                    )
                } header: {
                    HStack {
                        Text("Todo")
                        Spacer()
                        if let number = draft.number {
                            Text(verbatim: "#\(number)")
                                .monospacedDigit()
                                .foregroundStyle(AgendaPalette.faint)
                                .accessibilityLabel(Text(verbatim: "Task " + String(number)))
                                .accessibilityIdentifier("todo-number")
                                .tutorialAnchor(TutorialAnchorID.detailsNumber)
                        }
                    }
                } footer: {
                    if draft.pending {
                        Label {
                            Text("Saved on this iPhone; on its way to your Mac.")
                        } icon: {
                            AgendaPendingMark(size: 11)
                        }
                    }
                }
                if draft.notesEditable || !draft.notes.isEmpty {
                    Section("Notes") {
                        if draft.notesEditable {
                            TextField("Add note…", text: $newNote, axis: .vertical)
                                .font(.subheadline)
                                .focused($focusedNote, equals: -1)
                                .accessibilityIdentifier("details-add-note")
                                .tutorialAnchor(TutorialAnchorID.detailsAddNote)
                        }
                        ForEach(Array(draft.notes.enumerated()), id: \.offset) { index, note in
                            VStack(alignment: .leading, spacing: 3) {
                                noteText(index, note)
                                if let stamp = note.ts.flatMap(AgendaBoardPresentation.parseTimestamp) {
                                    Text(stamp.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2)
                                        .foregroundStyle(AgendaPalette.faint)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                Section("Workflow") {
                    Toggle("In Progress", isOn: $values.inProgress)
                    Toggle("Flagged", isOn: $values.flagged)
                    Toggle("Needs Review", isOn: $values.awaitingReview)
                }
                .disabled(values.completed || draft.statusEditingDisabled)
                Section("Classification") {
                    Toggle("Blocker", isOn: $values.isBlocker)
                }
                .disabled(draft.statusEditingDisabled)
                Section {
                    TextField("You", text: $values.owner)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("todo-owner-field")
                } header: {
                    Text("Who's responsible")
                } footer: {
                    Text(
                        "Someone else's name moves this to the project's "
                            + "Others list, a reminder of what to expect from "
                            + "them. Leave empty for your own tasks."
                    )
                }
                Section {
                    Label(
                        values.forLater ? "Later" : "Active",
                        systemImage: values.forLater ? "archivebox" : "tray"
                    )
                } footer: {
                    Text(
                        "To park a todo, use Move to Later in its menu on the "
                            + "board (touch and hold it), or drag it onto Later."
                    )
                }
                Section("Planning") {
                    if pointsEnabled {
                        Picker("Effort", selection: $values.effort) {
                            Text("None").tag(Int?.none)
                            ForEach([1, 2, 3, 5, 8, 13], id: \.self) { effort in
                                Text("\(effort)").tag(Optional(effort))
                            }
                        }
                    }
                    if planningEnabled {
                        // The calendar (Labs): the day it's planned for,
                        // as the Mac's context window has it.
                        Toggle("Plan for a day", isOn: hasPlannedDay)
                            .accessibilityIdentifier("details-plan-day")
                        if values.scheduledDate != nil {
                            DatePicker("Day", selection: plannedDate, displayedComponents: .date)
                        }
                    }
                    Toggle("Deadline", isOn: hasDeadline)
                        .tutorialAnchor(TutorialAnchorID.detailsDeadline)
                        .id("details-deadline")
                    if values.deadline != nil {
                        DatePicker(
                            "Due",
                            selection: deadlineDate,
                            displayedComponents: .date
                        )
                    }
                }
                .disabled(draft.statusEditingDisabled)
                Section {
                    Toggle("Completed", isOn: $values.completed)
                } footer: {
                    if draft.statusEditingDisabled {
                        Text(
                            "Status fields become editable once your Mac "
                                + "has the last change to this todo."
                        )
                    } else if values.completed {
                        Text(
                            "Completing clears In Progress, Flagged, and "
                                + "Needs Review."
                        )
                    }
                }
            }
            .onAppear {
                // Learn Agenda's deadline step: the row sits below the fold.
                TutorialCenter.shared.register(action: "showDeadline") {
                    withAnimation { proxy.scrollTo("details-deadline", anchor: .center) }
                }
            }
            }
            .navigationTitle("Todo Details")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: values.completed) { _, completed in
                if completed {
                    values.inProgress = false
                    values.flagged = false
                    values.awaitingReview = false
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .tutorialAnchor(TutorialAnchorID.detailsCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var submitted = values
                        submitted.text = textBuffer.text
                        save(submitted, noteEdits)
                        Tutorial.emit("detailsSaved", draft.todoID)
                        dismiss()
                    }
                    .disabled(!textIsValid)
                    .tutorialAnchor(TutorialAnchorID.detailsSave)
                }
            }
        }
        .onAppear { Tutorial.emit("detailsOpened", draft.todoID) }
        .onDisappear { Tutorial.emit("detailsClosed", draft.todoID) }
    }

    /// A note: tap it to rewrite it, when the Mac takes note changes.
    @ViewBuilder
    private func noteText(_ index: Int, _ note: AgendaNote) -> some View {
        if rewritten[index] != nil {
            TextField("Note", text: Binding(
                get: { rewritten[index] ?? note.text },
                set: { rewritten[index] = $0 }
            ), axis: .vertical)
                .font(.subheadline)
                .focused($focusedNote, equals: index)
                .accessibilityIdentifier("details-note-field")
        } else if draft.notesEditable {
            Text(note.text)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    rewritten[index] = note.text
                    DispatchQueue.main.async { focusedNote = index }
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Edits this note")
        } else {
            Text(note.text)
                .font(.subheadline)
                .textSelection(.enabled)
        }
    }

    /// What changed in the notes. One emptied is left as it was: notes are
    /// deleted on the Mac.
    private var noteEdits: [AgendaNoteEdit] {
        var edits = rewritten.sorted { $0.key > $1.key }.compactMap { index, text -> AgendaNoteEdit? in
            let edit = AgendaNoteEdit(text: text, original: draft.notes[index])
            return edit.text.isEmpty || edit.text == draft.notes[index].text ? nil : edit
        }
        let added = AgendaNoteEdit(text: newNote)
        if !added.text.isEmpty { edits.append(added) }
        return edits
    }

    private var hasDeadline: Binding<Bool> {
        Binding(
            get: { values.deadline != nil },
            set: { enabled in
                values.deadline = enabled
                    ? Self.dateString(from: Date()) : nil
                if enabled { Tutorial.emit("deadlineOn", draft.todoID) }
            }
        )
    }

    private var hasPlannedDay: Binding<Bool> {
        Binding(
            get: { values.scheduledDate != nil },
            set: { values.scheduledDate = $0 ? Self.dateString(from: Date()) : nil }
        )
    }

    private var plannedDate: Binding<Date> {
        Binding(
            get: {
                values.scheduledDate.flatMap(Self.date(from:))
                    ?? Calendar.current.startOfDay(for: Date())
            },
            set: { values.scheduledDate = Self.dateString(from: $0) }
        )
    }

    private var deadlineDate: Binding<Date> {
        Binding(
            get: {
                values.deadline.flatMap(Self.date(from:))
                    ?? Calendar.current.startOfDay(for: Date())
            },
            set: { values.deadline = Self.dateString(from: $0) }
        )
    }

    private static func date(from value: String) -> Date? {
        let parts = value.split(separator: "-").compactMap {
            Int($0)
        }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(
            from: DateComponents(
                year: parts[0],
                month: parts[1],
                day: parts[2]
            )
        )
    }

    private static func dateString(from date: Date) -> String {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day],
            from: date
        )
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }
}

struct AgendaTodoTextEditor: View {
    @State private var text: String
    @FocusState private var isFocused: Bool
    let buffer: AgendaTodoTextBuffer
    @Binding var isValid: Bool
    let typingChanged: (Bool) -> Void

    init(
        initialText: String,
        buffer: AgendaTodoTextBuffer,
        isValid: Binding<Bool>,
        typingChanged: @escaping (Bool) -> Void
    ) {
        _text = State(initialValue: initialText)
        self.buffer = buffer
        _isValid = isValid
        self.typingChanged = typingChanged
    }

    var body: some View {
        TextField("Todo text", text: $text, axis: .vertical)
            .lineLimit(2...6)
            .focused($isFocused)
            .onChange(of: text) { _, value in
                buffer.text = value
                let valid = !value.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty
                if isValid != valid {
                    isValid = valid
                }
            }
            .onChange(of: isFocused) { _, focused in
                typingChanged(focused)
            }
            .onDisappear {
                if isFocused {
                    typingChanged(false)
                }
            }
    }
}

struct AgendaConflictSheet: View {
    @Environment(\.dismiss) private var dismiss
    let conflict: AgendaTodoConflict
    let keepMac: () -> Void
    let retryMine: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(conflict.reasonSummary)
                }
                Section("Mac kept") {
                    Text(conflict.macValue)
                }
                Section("Your proposed change") {
                    Text(conflict.proposedValue)
                }
                Section {
                    Button("Keep Mac") {
                        keepMac()
                        dismiss()
                    }
                    Button("Retry Mine") {
                        retryMine()
                        dismiss()
                    }
                } footer: {
                    Text(conflict.nextStep)
                }
            }
            .navigationTitle("Resolve Conflict")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

struct AgendaProjectMetrics: View {
    @Environment(\.agendaPointsEnabled) private var pointsEnabled
    let card: AgendaProjectCardModel
    var condensed = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            metricsRow
            Text(summary)
                .font(condensed ? .caption2 : .caption)
                .foregroundStyle(AgendaPalette.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var metricsRow: some View {
        HStack(spacing: condensed ? 5 : 8) {
            Label("\(card.openCount)", systemImage: "circle")
            if card.inProgressCount > 0 {
                Label("\(card.inProgressCount)", systemImage: "play.fill")
                    .foregroundStyle(AgendaPalette.inProgress)
            }
            if card.blockerCount > 0 {
                Label("\(card.blockerCount)", systemImage: "exclamationmark")
                    .foregroundStyle(AgendaPalette.blocker)
            }
            if card.reviewCount > 0 {
                Label("\(card.reviewCount)", systemImage: "star.fill")
                    .foregroundStyle(AgendaPalette.review)
            }
            if pointsEnabled && card.effort > 0 && !condensed {
                Spacer(minLength: 2)
                Label("\(card.effort)", systemImage: "gauge.with.dots.needle.33percent")
            }
        }
        .font(condensed ? .caption2 : .caption)
        .foregroundStyle(AgendaPalette.muted)
        .labelStyle(.titleAndIcon)
    }

    private var summary: String {
        var parts = ["\(card.openCount) open"]
        if card.inProgressCount > 0 {
            parts.append("\(card.inProgressCount) active")
        }
        if card.blockerCount > 0 {
            parts.append("\(card.blockerCount) blocked")
        }
        if card.reviewCount > 0 {
            parts.append("\(card.reviewCount) review")
        }
        if pointsEnabled && card.effort > 0 && !condensed {
            parts.append("\(card.effort) effort")
        }
        return parts.joined(separator: " · ")
    }
}

/// Sync problems that need the person: not signed in, storage full, a long
/// iCloud outage, a real failure, changes stuck, deletions held. Each is a
/// small card under the header. Being offline is not one of them: the
/// header's offline button shows it.
struct AgendaSyncBanner: View {
    @EnvironmentObject private var sync: MobileSyncController
    @State private var reviewingDeletions = false
    let status: String
    let error: String?

    private var notice: AgendaSyncNotice? { sync.store.syncNotice }
    private var offline: Bool { notice == .offline }

    private var problem: String? {
        if let error { return error }
        if let notice, notice.isProblem { return notice.message }
        return nil
    }

    /// Stuck changes, unless being offline already explains the wait.
    private var stalled: Int {
        offline ? 0 : sync.store.stalledPendingMutationCount
    }

    var body: some View {
        cards
            .sheet(isPresented: $reviewingDeletions) {
                if let held = sync.store.heldDeletionBatch {
                    AgendaHeldDeletionReview(
                        fingerprint: held.fingerprint,
                        items: sync.store.heldDeletionItems(),
                        apply: { sync.approveHeldDeletions(fingerprint: $0) }
                    )
                }
            }
    }

    @ViewBuilder
    private var cards: some View {
        let held = sync.store.heldDeletionBatch
        if held != nil || problem != nil || stalled > 0 {
            VStack(alignment: .leading, spacing: 8) {
                if let held {
                    AgendaSyncProblemCard(
                        text: "The Mac deleted \(held.projectCount + held.todoCount) "
                            + "item\(held.projectCount + held.todoCount == 1 ? "" : "s")"
                            + " while this device was away.",
                        systemImage: "trash",
                        action: ("Review", { reviewingDeletions = true })
                    )
                } else if let problem {
                    AgendaSyncProblemCard(text: problem, systemImage: "exclamationmark.icloud")
                        .accessibilityIdentifier("agenda-sync-notice")
                }
                if stalled > 0 {
                    AgendaSyncProblemCard(
                        text: "\(stalled) change" + (stalled == 1 ? " has" : "s have")
                            + " not reached the Mac.",
                        systemImage: AgendaPendingMark.symbol,
                        action: ("Retry now", { sync.syncNow() })
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
        }
    }
}

/// One sync problem: an orange icon and plain text on a faint orange card,
/// with a button when there is something to do about it.
private struct AgendaSyncProblemCard: View {
    let text: String
    let systemImage: String
    var action: (String, () -> Void)?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(AgendaPalette.flagged)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .foregroundStyle(AgendaPalette.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                Button(action.0, action: action.1)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AgendaPalette.flagged)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            AgendaPalette.flaggedBackground,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AgendaPalette.flagged.opacity(0.28), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// What the offline button says: one sentence, and how much is waiting.
struct AgendaOfflineExplanation: View {
    let pending: Int

    static func detail(pending: Int) -> String {
        switch pending {
        case 0:
            return "Changes you make stay on this iPhone and sync when you're back online."
        case 1:
            return "1 change is saved on this iPhone and will sync when you're back online."
        default:
            return "\(pending) changes are saved on this iPhone and will sync when you're back online."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Offline")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AgendaPalette.text)
            Text(Self.detail(pending: pending))
                .font(.footnote)
                .foregroundStyle(AgendaPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 236, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .presentationBackground(AgendaPalette.elevated)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agenda-offline-explanation")
    }
}

struct AgendaHeldDeletionReview: View {
    @Environment(\.dismiss) private var dismiss
    let fingerprint: String
    let items: [AgendaHeldDeletionItem]
    let apply: (String) -> Void

    private var groups: [(String, [AgendaHeldDeletionItem])] {
        let grouped = Dictionary(grouping: items) {
            $0.kind == .project ? "Projects" : ($0.projectName ?? "Other")
        }
        return grouped.keys.sorted().map { ($0, grouped[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(
                        "While this device was away, the Mac deleted more items "
                            + "than a single sync may remove automatically. "
                            + "Nothing here has been removed yet."
                    )
                }
                ForEach(groups, id: \.0) { group in
                    Section(group.0) {
                        ForEach(group.1) { item in
                            Text(item.title)
                        }
                    }
                }
                Section {
                    Button("Remove \(items.count) from this device", role: .destructive) {
                        apply(fingerprint)
                        dismiss()
                    }
                    Button("Not now") { dismiss() }
                } footer: {
                    Text(
                        "These items are already deleted on the Mac. If any "
                            + "should not be, restore them on the Mac instead."
                    )
                }
            }
            .navigationTitle("Review Mac Deletions")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

enum AgendaStatus {
    static func color(for todo: TodoViewValue) -> Color {
        if todo.completed { return AgendaPalette.muted }
        if todo.awaitingReview { return AgendaPalette.review }
        if todo.inProgress { return AgendaPalette.inProgress }
        if todo.flagged { return AgendaPalette.flagged }
        if todo.isBlocker { return AgendaPalette.blocker }
        if todo.forLater { return AgendaPalette.running }
        return AgendaPalette.border
    }

    static func icon(for todo: TodoViewValue) -> String {
        if todo.completed { return "checkmark.circle.fill" }
        if todo.awaitingReview { return "star.fill" }
        if todo.inProgress { return "play.fill" }
        if todo.flagged { return "flag.fill" }
        if todo.isBlocker { return "exclamationmark" }
        if todo.forLater { return "archivebox" }
        return "circle"
    }
}

private extension View {
    func agendaDetailSection(padded: Bool = true) -> some View {
        Group {
            if padded {
                padding(14)
            } else {
                self
            }
        }
        .background(AgendaPalette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AgendaPalette.softBorder, lineWidth: 1)
        }
    }
}


/// The Mac's AI-usage icon: three bars on a baseline, drawn in outline.
struct AgendaUsageGlyph: View {
    var body: some View {
        Canvas { context, size in
            let unit = size.width / 20
            var path = Path()
            path.move(to: CGPoint(x: 3 * unit, y: 17 * unit))
            path.addLine(to: CGPoint(x: 17 * unit, y: 17 * unit))
            for (x, top) in [(5.0, 11.0), (9.0, 6.0), (13.0, 9.0)] {
                path.move(to: CGPoint(x: x * unit, y: 14 * unit))
                path.addLine(to: CGPoint(x: x * unit, y: top * unit))
            }
            context.stroke(
                path,
                with: .foreground,
                style: StrokeStyle(lineWidth: 1.6 * unit, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(width: 19, height: 19)
    }
}
