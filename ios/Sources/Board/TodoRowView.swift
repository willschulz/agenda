import SwiftUI

/// The round status check at the start of a todo row, drawn like the Mac's:
/// an empty ring when open, filled purple with a play mark when in progress,
/// gold with a star when it needs review, orange with "!" when flagged, and
/// green with a tick when done.
struct AgendaStatusCheck: View {
    let todo: TodoViewValue
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if let fill {
                Circle().fill(fill)
                    .opacity(todo.showsRunning && pulse ? 0.45 : 1)
                mark
            } else {
                Circle()
                    .strokeBorder(
                        todo.isBlocker ? AgendaPalette.blocker : AgendaPalette.faint,
                        lineWidth: max(1, size * 0.085)
                    )
                if todo.showsTouched {
                    Circle().fill(AgendaPalette.touchedDot)
                        .frame(width: size * 0.36, height: size * 0.36)
                }
            }
        }
        .frame(width: size, height: size)
        .onAppear { startPulse() }
        .onChange(of: todo.showsRunning) { _, _ in startPulse() }
    }

    /// Running pulses, as on the Mac (not with Reduce Motion, and not under
    /// UI tests, which wait for the app to stop animating).
    private func startPulse() {
        guard todo.showsRunning, !reduceMotion,
              !UserDefaults.standard.bool(forKey: "AgendaNoPulse")
        else {
            pulse = false
            return
        }
        withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }

    private var fill: Color? {
        if todo.completed { return AgendaPalette.green }
        if todo.inProgress { return AgendaPalette.inProgress }
        if todo.showsRunning { return AgendaPalette.running }
        if todo.awaitingReview { return AgendaPalette.review }
        if todo.flagged { return AgendaPalette.flagged }
        return nil
    }

    @ViewBuilder private var mark: some View {
        let symbol: String? =
            todo.completed ? "checkmark"
            : todo.inProgress ? "play.fill"
            : todo.showsRunning ? "play"
            : todo.awaitingReview ? "star.fill"
            : todo.flagged ? "exclamationmark"
            : nil
        if let symbol {
            Image(systemName: symbol)
                .font(.system(size: size * 0.5, weight: .heavy))
                .foregroundStyle(.white)
                .offset(x: symbol.hasPrefix("play") ? size * 0.04 : 0)
        }
    }
}

enum AgendaRowTint {
    static func bar(for todo: TodoViewValue) -> Color? {
        if todo.completed { return nil }
        if todo.inProgress { return AgendaPalette.inProgress }
        if todo.showsRunning { return AgendaPalette.running }
        if todo.awaitingReview { return AgendaPalette.reviewBar }
        if todo.flagged { return AgendaPalette.flagged }
        return nil
    }

    static func background(for todo: TodoViewValue) -> Color {
        if todo.completed { return AgendaPalette.elevated }
        if todo.inProgress { return AgendaPalette.inProgressBackground }
        if todo.showsRunning { return AgendaPalette.runningBackground }
        if todo.awaitingReview { return AgendaPalette.reviewBackground }
        if todo.flagged { return AgendaPalette.flaggedBackground }
        if todo.showsTouched { return AgendaPalette.touchedBackground }
        return AgendaPalette.elevated
    }
}

/// Everything a row needs to act on its todo, decided by the card.
struct AgendaTodoRowContext {
    let projectPending: Bool
    /// A change to it is still waiting for the Mac.
    let pending: Bool
    /// It has waited longer than usual (shows the cloud mark).
    let waiting: Bool
    let pendingCreate: Bool
    /// It can't take another edit yet: see MobileAgendaStore.statusLockedTodoIDs.
    let locked: Bool
    /// Sibling neighbours, for Move Up / Move Down / Indent.
    let previousSiblingID: String?
    let nextSiblingID: String?
    let nextNextSiblingID: String?
    let parent: TodoViewValue?
    /// The parent's next sibling (for Outdent), and the grandparent.
    let parentNextSiblingID: String?
    let grandparentID: String?
    let rootForLater: Bool
}

struct AgendaTodoRowView: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.agendaBoardScale) private var scale
    @Environment(\.agendaPointsEnabled) private var pointsEnabled
    @Environment(\.agendaCalendarOn) private var calendarOn
    let node: AgendaTodoNode
    let depth: Int
    let context: AgendaTodoRowContext
    @State private var drop = AgendaRowDropState()
    @State private var height = AgendaRowHeight()

    private var todo: TodoViewValue { node.todo }
    private var canChangeStatus: Bool { !context.locked }
    /// Moves never wait: one the Mac can't take yet is held on the phone.
    private var canMove: Bool { !todo.completed }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            checkButton
            VStack(alignment: .leading, spacing: scale.s(4)) {
                AgendaTodoTextView(todo: todo, editable: canEditText)
                    .accessibilityValue(statusDescription)
                    .accessibilityAction(named: "Details") { openDetails() }
                if hasAccessories {
                    accessories
                }
            }
            .padding(.top, scale.s(8))
            .padding(.bottom, scale.s(10))
            if pointsEnabled, node.children.isEmpty, let effort = todo.effort {
                Text("\(effort)")
                    .font(scale.font(11, weight: .medium).monospacedDigit())
                    .foregroundStyle(AgendaPalette.faint)
                    .padding(.top, scale.s(10.5))
                    .padding(.leading, scale.s(8))
                    .accessibilityLabel("Effort \(effort)")
            }
            Spacer(minLength: 0).frame(width: scale.s(14))
        }
        .padding(.leading, scale.s(CGFloat(min(depth, 4)) * 18))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AgendaRowTint.background(for: todo))
        .overlay(alignment: .leading) {
            if let bar = AgendaRowTint.bar(for: todo) {
                Rectangle().fill(bar).frame(width: max(2, scale.s(3)))
            }
        }
        .overlay {
            if drop.nests {
                RoundedRectangle(cornerRadius: scale.s(6))
                    .fill(AgendaPalette.accent.opacity(0.12))
                    .strokeBorder(AgendaPalette.accent, lineWidth: max(1.5, scale.s(2)))
                    .padding(scale.s(2))
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
        }
        .opacity(todo.completed ? 0.5 : 1)
        .modifier(AgendaDraggedRowFade(drag: board.drag, todoID: todo.id))
        .contentShape(Rectangle())
        .tutorialAnchor(TutorialAnchorID.row + todo.id)
        .contextMenu { menu }
        .modifier(AgendaRowDrag(todo: todo, drag: board.drag, height: height, enabled: canMove))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [height] in
            height.value = $0
        }
        // The gap belongs to the row, so the finger over it is still here.
        .padding(.top, drop.gap == .top ? gapHeight : 0)
        .padding(.bottom, drop.gap == .bottom ? gapHeight : 0)
        .background(drop.gap == nil ? Color.clear : AgendaPalette.accentSoft)
        .onDrop(of: [.agendaTodo], delegate: AgendaRowDropDelegate(
            drag: board.drag,
            todoID: todo.id,
            height: height,
            canNest: !todo.completed,
            state: $drop,
            allows: { canDrop($0, $1) },
            drop: { movedID, zone in
                // On itself: put back where it was.
                guard movedID != todo.id else { return false }
                guard inSameList(movedID, zone) else {
                    board.showToast("Others… lists what someone else is responsible for")
                    return false
                }
                if zone == .inside { board.expandedTodoIDs.insert(todo.id) }
                return sync.dropTodo(
                    movedID, in: todo.projectID, intent: intent(for: zone), board: board
                )
            }
        ))
        .modifier(AgendaClosedWhileDragged(drag: board.drag, todoID: todo.id))
    }

    // MARK: Drag and drop

    private var gapHeight: CGFloat { board.drag.liftedHeight }

    private func intent(for zone: AgendaRowDropZone) -> AgendaStructureDropIntent {
        switch zone {
        case .above: return .before(todo.id)
        case .inside: return .childOf(todo.id)
        case .below:
            // Right below a todo with its sub-items open is their top.
            if board.expandedTodoIDs.contains(todo.id), let first = node.children.first {
                return .before(first.id)
            }
            return .after(todo.id)
        }
    }

    /// The main list and Others… are drawn apart by who is responsible, so
    /// a top-level todo can't be dropped from one into the other.
    private func inSameList(_ movedID: String, _ zone: AgendaRowDropZone) -> Bool {
        guard zone != .inside, context.parent == nil,
              let moved = sync.store.todos.first(where: { $0.id == movedID })
        else { return true }
        if case .before(todo.id) = intent(for: zone) {} else if case .after = intent(for: zone) {} else {
            return true
        }
        return moved.owner.isEmpty == todo.owner.isEmpty
    }

    private func canDrop(_ movedID: String, _ zone: AgendaRowDropZone) -> Bool {
        guard inSameList(movedID, zone) else { return false }
        do {
            _ = try AgendaStructurePlanner.plan(
                todos: sync.store.todos.filter { $0.projectID == todo.projectID },
                movedID: movedID,
                intent: intent(for: zone)
            )
            return true
        } catch {
            return error as? AgendaStructurePlannerError == .noChange
        }
    }

    private func addHere(_ place: AgendaInlineAdd.Place) {
        switch place {
        case let .under(id):
            board.expandedTodoIDs.insert(id)
        case .below:
            // Past the card's first few, the new row would be out of sight.
            if context.parent == nil { board.showAllProjectIDs.insert(todo.projectID) }
        }
        board.inlineAdd = AgendaInlineAdd(projectID: todo.projectID, place: place)
    }

    // MARK: Check

    private var checkButton: some View {
        Button {
            cycleStatus()
        } label: {
            AgendaStatusCheck(todo: todo, size: scale.s(18))
                // Learn Agenda rings the circle itself, not the wider tap area.
                .tutorialAnchor(TutorialAnchorID.check + todo.id)
                .padding(.top, scale.s(9))
                .frame(width: scale.s(42), alignment: .top)
                .frame(minHeight: scale.s(38), alignment: .top)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(checkLabel)
        .accessibilityIdentifier("check-\(todo.id)")
    }

    private var checkLabel: String {
        if todo.completed { return "Reopen" }
        if todo.inProgress { return "Complete" }
        return "Start working"
    }

    /// The Mac's click cycle: open → in progress → complete → open.
    private func cycleStatus() {
        guard canChangeStatus else {
            explainPending()
            return
        }
        if todo.completed {
            setCompleted(false)
        } else if todo.inProgress {
            setCompleted(true)
        } else {
            AgendaHaptics.tap()
            sync.updateTodo(
                todoID: todo.id,
                fields: [
                    "in_progress": true,
                    "flagged": false,
                    "awaiting_review": false,
                ],
                statusText: "Starting todo…"
            )
            Tutorial.emit("todoStarted", todo.id)
        }
    }

    /// With a Mac too old to chain edits, a todo with a pending change (a
    /// new todo's included) takes its next status change once the Mac
    /// has the last one.
    private func explainPending() {
        board.showToast(
            context.pendingCreate
                ? "New todo — waiting for your Mac to add it"
                : "Waiting for your Mac to confirm the last change"
        )
    }

    /// Why the status actions are dimmed (the menu's section title).
    private var lockedReason: String {
        context.pendingCreate
            ? "Status changes: once your Mac has this todo"
            : "Status changes: once your Mac has the last one"
    }

    private func setCompleted(_ completed: Bool) {
        guard canChangeStatus else {
            explainPending()
            return
        }
        if completed { AgendaHaptics.success() } else { AgendaHaptics.tap() }
        sync.setCompleted(todoID: todo.id, completed: completed)
        if completed { Tutorial.emit("todoCompleted", todo.id) }
    }

    // MARK: Accessories (sub-items, effort, deadline, notes)

    private var hasAccessories: Bool {
        !node.children.isEmpty
            || todo.deadline != nil
            || (calendarOn && todo.scheduledDate != nil)
            || !todo.notes.isEmpty
            || context.waiting
    }

    private var accessories: some View {
        HStack(spacing: scale.s(8)) {
            if !node.children.isEmpty {
                AgendaSubItemToggle(
                    node: node,
                    expanded: board.expandedTodoIDs.contains(todo.id)
                ) {
                    withAnimation(.snappy(duration: 0.2)) {
                        board.toggleExpanded(todo.id)
                    }
                }
            }
            if calendarOn {
                // The calendar (Labs): one date button for the planned day
                // and the deadline, in place of the deadline clock.
                if todo.scheduledDate != nil || todo.deadline != nil {
                    AgendaTodoDateButton(todo: todo)
                }
            } else if let deadline = todo.deadline {
                AgendaDeadlineChip(deadline: deadline)
            }
            if !todo.notes.isEmpty {
                Button(action: openDetails) {
                    Image(systemName: "note.text")
                        .font(scale.font(11))
                        .foregroundStyle(AgendaPalette.faint)
                        .frame(minWidth: scale.s(24), minHeight: scale.s(20))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Notes")
            }
            if context.waiting {
                AgendaPendingMark(size: scale.s(11))
            }
        }
    }

    // MARK: Text

    private var canEditText: Bool {
        !todo.completed && (!context.locked || context.pendingCreate)
    }

    // MARK: Menu

    @ViewBuilder private var menu: some View {
        if !canChangeStatus {
            // Shown, dimmed, with why: only a Mac too old to chain edits
            // makes a todo wait for its last change to be confirmed.
            Section(lockedReason) {
                Button(
                    todo.completed ? "Reopen" : "Complete",
                    systemImage: todo.completed ? "arrow.uturn.backward.circle" : "checkmark.circle"
                ) {}
                .disabled(true)
                if !todo.completed {
                    Button("Working", systemImage: "play.fill") {}
                        .disabled(true)
                }
                if !canEditText, !todo.completed {
                    Button("Edit Text", systemImage: "pencil") {}
                        .disabled(true)
                }
            }
        }
        if canChangeStatus {
            Section {
                if todo.completed {
                    Button("Reopen", systemImage: "arrow.uturn.backward.circle") {
                        setCompleted(false)
                    }
                } else {
                    Button("Complete", systemImage: "checkmark.circle") {
                        setCompleted(true)
                    }
                    // One row of icons, like the Mac's status picker.
                    ControlGroup {
                        Button(
                            todo.inProgress ? "Stop" : "Working",
                            systemImage: todo.inProgress ? "pause.fill" : "play.fill"
                        ) {
                            patch(todo.inProgress
                                ? ["in_progress": false]
                                : ["in_progress": true, "flagged": false, "awaiting_review": false])
                            if !todo.inProgress { Tutorial.emit("todoStarted", todo.id) }
                        }
                        Button(
                            todo.flagged ? "Unflag" : "Flag",
                            systemImage: todo.flagged ? "flag.slash.fill" : "flag.fill"
                        ) {
                            patch(["flagged": !todo.flagged])
                        }
                        Button(
                            todo.awaitingReview ? "Reviewed" : "Review",
                            systemImage: todo.awaitingReview ? "star.slash.fill" : "star.fill"
                        ) {
                            patch(todo.awaitingReview
                                ? ["awaiting_review": false]
                                : ["awaiting_review": true, "in_progress": false])
                        }
                        Button(
                            todo.isBlocker ? "Unblock" : "Blocker",
                            systemImage: "exclamationmark.octagon.fill"
                        ) {
                            patch(["is_blocker": !todo.isBlocker])
                        }
                    }
                    .controlGroupStyle(.compactMenu)
                    if calendarOn {
                        // The same menu as the row's date button.
                        Menu("Date", systemImage: "calendar") {
                            AgendaTodoDateMenu(todo: todo)
                        }
                    }
                    if pointsEnabled, node.children.isEmpty {
                        Menu("Effort", systemImage: "gauge.with.dots.needle.33percent") {
                            Picker("Effort", selection: effortBinding) {
                                Text("None").tag(Int?.none)
                                ForEach([1, 2, 3, 5, 8, 13], id: \.self) {
                                    Text("\($0)").tag(Optional($0))
                                }
                            }
                        }
                    }
                }
            }
        }
        if canMove {
            Section {
                Button("Add Sub-item", systemImage: "text.badge.plus") {
                    addHere(.under(todo.id))
                }
                // (A new todo is the person's own, so not in Others….)
                if context.parent != nil || todo.owner.isEmpty {
                    Button("Add Below", systemImage: "plus") {
                        addHere(.below(todo.id))
                    }
                }
            }
            Section {
                if context.previousSiblingID != nil {
                    Button("Move Up", systemImage: "arrow.up") {
                        _ = move(todo.id, intent: .before(context.previousSiblingID!))
                    }
                }
                if context.nextSiblingID != nil {
                    Button("Move Down", systemImage: "arrow.down") {
                        if let target = context.nextNextSiblingID {
                            _ = move(todo.id, intent: .before(target))
                        } else if let parent = context.parent {
                            _ = move(todo.id, intent: .childOf(parent.id))
                        } else {
                            _ = move(todo.id, intent: .root(forLater: context.rootForLater))
                        }
                    }
                }
                if let previous = context.previousSiblingID {
                    Button("Indent", systemImage: "increase.indent") {
                        _ = move(todo.id, intent: .childOf(previous))
                        board.expandedTodoIDs.insert(previous)
                    }
                }
                if context.parent != nil {
                    Button("Outdent", systemImage: "decrease.indent") { outdent() }
                }
                if context.parent == nil {
                    Button(
                        todo.forLater ? "Move to Main List" : "Move to Later",
                        systemImage: todo.forLater ? "tray.and.arrow.up" : "archivebox"
                    ) {
                        if move(todo.id, intent: .root(forLater: !todo.forLater)), !todo.forLater {
                            Tutorial.emit("movedToLater", todo.id)
                        }
                    }
                }
            }
        }
        Section {
            if canEditText {
                Button("Edit Text", systemImage: "pencil") {
                    board.editingTodoID = todo.id
                }
            }
            Button("Details…", systemImage: "slider.horizontal.3") { openDetails() }
            Button("Copy Text", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = todo.text
            }
            if let number = todo.number, let label = todo.copyLabel {
                // As the Mac board's hover number: what agents are told. A
                // plain String, so the number gets no thousands separator.
                let title: String = "Copy Task #" + String(number)
                Button(title, systemImage: "number") {
                    UIPasteboard.general.string = label
                }
            }
        }
        // A delete the Mac can't take yet is held on the phone.
        Section {
            Button("Delete…", systemImage: "trash", role: .destructive) {
                requestDelete()
            }
        }
    }

    private var effortBinding: Binding<Int?> {
        Binding(
            get: { todo.effort },
            set: { patch(["effort": $0 ?? NSNull()]) }
        )
    }

    private func patch(_ fields: [String: Any]) {
        AgendaHaptics.tap()
        sync.updateTodo(todoID: todo.id, fields: fields)
    }

    private func outdent() {
        guard let parent = context.parent else { return }
        if let next = context.parentNextSiblingID {
            _ = move(todo.id, intent: .before(next))
        } else if let grandparent = context.grandparentID {
            _ = move(todo.id, intent: .childOf(grandparent))
        } else {
            _ = move(todo.id, intent: .root(forLater: parent.forLater))
        }
    }

    @discardableResult
    private func move(_ movedID: String, intent: AgendaStructureDropIntent) -> Bool {
        withAnimation(.snappy(duration: 0.28)) {
            sync.dropTodo(movedID, in: todo.projectID, intent: intent, board: board)
        }
    }

    private func openDetails() {
        board.editDraft = AgendaTodoEditDraft(
            todoID: todo.id,
            values: AgendaTodoEditValues(todo: todo),
            statusEditingDisabled: context.locked,
            pending: context.pending,
            notes: todo.notes,
            notesEditable: sync.store.noteEditsSupported,
            brief: todo.brief,
            number: todo.number
        )
    }

    private func requestDelete() {
        var selected = Set([todo.id])
        var changed = true
        while changed {
            changed = false
            for candidate in sync.store.todos
            where candidate.projectID == todo.projectID
                && candidate.parentID.map(selected.contains) == true {
                if selected.insert(candidate.id).inserted { changed = true }
            }
        }
        board.deleteRequest = AgendaTodoDeleteRequest(
            todoID: todo.id,
            text: todo.text,
            descendantCount: max(0, selected.count - 1)
        )
    }

    private var statusDescription: String {
        var parts: [String] = []
        if todo.completed { parts.append("completed") }
        if todo.inProgress { parts.append("in progress") }
        if todo.showsRunning { parts.append("an agent is working on it") }
        if todo.flagged { parts.append("flagged") }
        if todo.awaitingReview { parts.append("needs review") }
        if todo.showsTouched { parts.append("worked on, not finished") }
        if todo.isBlocker { parts.append("blocker") }
        if !node.children.isEmpty { parts.append("\(node.children.count) sub-items") }
        return parts.joined(separator: ", ")
    }
}

/// The dragged todo's own row, faint while it's over a place to land.
private struct AgendaDraggedRowFade: ViewModifier {
    let drag: AgendaTodoDrag
    let todoID: String

    func body(content: Content) -> some View {
        content.opacity(drag.movingID == todoID ? 0.35 : 1)
    }
}

/// The dragged todo's row (or its open sub-items) closed up while the todo
/// is over another row.
struct AgendaClosedWhileDragged: ViewModifier {
    let drag: AgendaTodoDrag
    let todoID: String

    func body(content: Content) -> some View {
        let closed = drag.closedID == todoID
        content
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: closed ? 0 : nil, alignment: .top)
            .clipped()
            .opacity(closed ? 0 : 1)
            .allowsHitTesting(!closed)
    }
}

private struct AgendaRowDrag: ViewModifier {
    let todo: TodoViewValue
    let drag: AgendaTodoDrag
    let height: AgendaRowHeight
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.onDrag {
                drag.lift(todo.id, height: height.value)
            } preview: {
                Text(todo.text)
                    .font(.subheadline)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: 260, alignment: .leading)
                    .background(AgendaPalette.elevated, in: RoundedRectangle(cornerRadius: 8))
            }
        } else {
            content
        }
    }
}

/// The todo's text. A tap edits it in place, like the Mac's editable text;
/// Return or tapping elsewhere saves.
struct AgendaTodoTextView: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.agendaBoardScale) private var scale
    let todo: TodoViewValue
    let editable: Bool
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var isEditing: Bool { board.editingTodoID == todo.id }

    var body: some View {
        Group {
            if isEditing {
                TextField("Todo", text: $draft, axis: .vertical)
                    .font(scale.font(14))
                    .foregroundStyle(AgendaPalette.text)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(commit)
                    .onChange(of: draft) { _, value in
                        // Return in a vertical field inserts a newline; treat it as done.
                        if value.contains("\n") {
                            draft = value.replacingOccurrences(of: "\n", with: "")
                            focused = false
                        }
                    }
                    .onAppear {
                        draft = todo.text
                        focused = true
                        sync.beginTyping(sessionID: sessionID)
                    }
                    .onChange(of: focused) { _, isFocused in
                        if !isFocused { commit() }
                    }
                    .onDisappear {
                        sync.endTyping(sessionID: sessionID)
                    }
                    .padding(.horizontal, scale.s(4))
                    .padding(.vertical, scale.s(1))
                    .background(
                        RoundedRectangle(cornerRadius: scale.s(4))
                            .fill(AgendaPalette.accentSoft)
                    )
                    .padding(.horizontal, -scale.s(4))
                    .accessibilityIdentifier("todo-text-field")
            } else {
                // Someone else's todo: their name in a pill, the text quieter.
                HStack(alignment: .firstTextBaseline, spacing: scale.s(6)) {
                    if !todo.owner.isEmpty {
                        Text(todo.owner)
                            .font(scale.font(11, weight: .semibold))
                            .foregroundStyle(AgendaPalette.muted)
                            .lineLimit(1)
                            .padding(.horizontal, scale.s(7))
                            .padding(.vertical, scale.s(1))
                            .overlay(
                                Capsule().strokeBorder(AgendaPalette.softBorder, lineWidth: 1)
                            )
                            .accessibilityLabel("\(todo.owner) is responsible")
                    }
                    Text(todo.text)
                        .font(scale.font(14))
                        .italic(!todo.owner.isEmpty)
                        .foregroundStyle(todo.owner.isEmpty ? AgendaPalette.text : AgendaPalette.muted)
                        .strikethrough(todo.completed, color: AgendaPalette.faint)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    guard editable else { return }
                    board.editingTodoID = todo.id
                }
            }
        }
        .lineSpacing(scale.s(2))
    }

    private var sessionID: String { "inline-todo-\(todo.id)" }

    private func commit() {
        guard isEditing else { return }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        board.editingTodoID = nil
        sync.endTyping(sessionID: sessionID)
        if !trimmed.isEmpty, trimmed != todo.text {
            sync.editTodo(todoID: todo.id, text: trimmed)
        }
    }
}

/// "› 3" under a todo with sub-items, with a ring showing how much of them is
/// done, as on the Mac. Tapping it opens or closes the sub-items.
struct AgendaSubItemToggle: View {
    @Environment(\.agendaBoardScale) private var scale
    let node: AgendaTodoNode
    let expanded: Bool
    let toggle: () -> Void

    private var doneFraction: Double {
        let all = node.flattened().dropFirst()
        guard !all.isEmpty else { return 0 }
        return Double(all.filter(\.todo.completed).count) / Double(all.count)
    }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: scale.s(4)) {
                Image(systemName: "chevron.right")
                    .font(scale.font(9, weight: .bold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                ZStack {
                    Circle()
                        .stroke(AgendaPalette.border, lineWidth: max(1, scale.s(1.6)))
                    Circle()
                        .trim(from: 0, to: doneFraction)
                        .stroke(
                            AgendaPalette.green,
                            style: StrokeStyle(lineWidth: max(1, scale.s(1.6)), lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    Text("\(node.children.count)")
                        .font(scale.font(9, weight: .bold).monospacedDigit())
                }
                .frame(width: scale.s(17), height: scale.s(17))
            }
            .foregroundStyle(AgendaPalette.muted)
            .padding(.vertical, scale.s(3))
            .padding(.trailing, scale.s(6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            (expanded ? "Hide" : "Show") + " \(node.children.count) sub-items"
        )
        .accessibilityIdentifier("subitems-\(node.todo.id)")
    }
}

/// A change saved on this iPhone that isn't on the Mac yet: a cloud with
/// an up arrow, as for a recording on its way, in the quiet text colour.
/// (Not a clock: the deadline chip has that, and the old clock with an
/// arrow read as "history".)
struct AgendaPendingMark: View {
    static let symbol = "icloud.and.arrow.up"
    static let label = "Waiting for the Mac"
    var size: CGFloat = 11

    var body: some View {
        Image(systemName: Self.symbol)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(AgendaPalette.muted)
            .accessibilityLabel(Self.label)
    }
}

struct AgendaDeadlineChip: View {
    @Environment(\.agendaBoardScale) private var scale
    let deadline: String

    var body: some View {
        let info = AgendaDeadline.describe(deadline)
        HStack(spacing: scale.s(3)) {
            Image(systemName: "clock")
            Text(info.text)
        }
        .font(scale.font(11, weight: .medium))
        .foregroundStyle(info.urgent ? AgendaPalette.blocker : AgendaPalette.muted)
        .accessibilityLabel("Due \(info.text)")
    }
}

enum AgendaDeadline {
    static func describe(_ raw: String, now: Date = Date()) -> (text: String, urgent: Bool) {
        let parts = raw.split(separator: "-").compactMap { Int($0) }
        guard
            parts.count == 3,
            let date = Calendar.current.date(
                from: DateComponents(year: parts[0], month: parts[1], day: parts[2])
            )
        else { return (raw, false) }
        let today = Calendar.current.startOfDay(for: now)
        let days = Calendar.current.dateComponents([.day], from: today, to: date).day ?? 0
        let text: String
        switch days {
        case ..<(-1): text = "\(-days)d overdue"
        case -1: text = "Yesterday"
        case 0: text = "Today"
        case 1: text = "Tomorrow"
        case 2..<7: text = date.formatted(.dateTime.weekday(.abbreviated))
        default: text = date.formatted(.dateTime.month(.abbreviated).day())
        }
        return (text, days <= 2)
    }
}
