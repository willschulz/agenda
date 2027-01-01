import SwiftUI

/// One project, drawn like a card on the Mac board: the serif title and a
/// context button, an "Add todo…" field, the main list, an open "Others…"
/// list of what other people are responsible for, and a collapsed "Later…"
/// list at the bottom.
struct AgendaProjectCardView: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.agendaBoardScale) private var scale
    let card: AgendaProjectCardModel

    /// Root todos shown before "Show N more" (sub-items are collapsed anyway).
    static let rootLimit = 12

    private var projectID: String { card.project.id }
    private var projectPending: Bool { sync.store.pendingProjectIDs.contains(projectID) }
    private var hasConflicts: Bool {
        sync.store.conflicts.contains { $0.projectID == projectID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            mainList
            othersSection
            laterSection
        }
        .frame(width: scale.cardWidth, alignment: .topLeading)
        .background(AgendaPalette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: scale.s(12), style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: scale.s(12), style: .continuous)
                .strokeBorder(AgendaPalette.softBorder, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.05), radius: scale.s(6), y: scale.s(2))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(card.project.name), \(card.openCount) open todos")
        .accessibilityIdentifier("card-\(card.project.name)")
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: scale.s(8)) {
            HStack(alignment: .firstTextBaseline, spacing: scale.s(6)) {
                Text(card.project.name)
                    .font(scale.font(18, weight: .semibold, design: .serif))
                    .foregroundStyle(AgendaPalette.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if hasConflicts {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(scale.font(12))
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Needs review")
                }
                Button {
                    board.projectSheetID = projectID
                } label: {
                    Image(systemName: "doc.text")
                        .font(scale.font(14))
                        .foregroundStyle(AgendaPalette.faint)
                        .frame(width: scale.s(32), height: scale.s(28))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, -scale.s(8))
                .accessibilityLabel("Project context")
                .accessibilityIdentifier("project-context-\(card.project.name)")
                .tutorialAnchor(TutorialAnchorID.projectContext + projectID)
            }
            if let deadline = card.deadline {
                AgendaDeadlineChip(deadline: deadline)
            }
            AgendaAddTodoField(projectID: projectID, projectName: card.project.name)
                .tutorialAnchor(TutorialAnchorID.addTodo + projectID)
        }
        .padding(.horizontal, scale.s(16))
        .padding(.top, scale.s(14))
        .padding(.bottom, scale.s(8))
        .tutorialAnchor(TutorialAnchorID.cardHeader + projectID)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
        }
    }

    // MARK: Lists

    private var mainRoots: [AgendaTodoNode] { card.activeRootTodos }

    @ViewBuilder private var mainList: some View {
        let showAll = board.showAllProjectIDs.contains(projectID)
        let visible = showAll ? mainRoots : Array(mainRoots.prefix(Self.rootLimit))
        if mainRoots.isEmpty {
            Text("No open todos")
                .font(scale.font(13))
                .foregroundStyle(AgendaPalette.faint)
                .padding(.horizontal, scale.s(16))
                .padding(.vertical, scale.s(12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(AgendaListEndDrop(projectID: projectID))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
                }
        } else {
            AgendaTodoTree(
                projectID: projectID,
                roots: visible,
                allSiblings: mainRoots,
                parent: nil,
                depth: 0,
                rootForLater: false,
                projectPending: projectPending
            )
            if let last = visible.last, !last.children.isEmpty,
               board.expandedTodoIDs.contains(last.id) {
                // Below open sub-items, a drop on the last row goes among
                // them; this strip is the end of the list itself.
                Color.clear
                    .frame(height: scale.s(16))
                    .modifier(AgendaListEndDrop(projectID: projectID))
            }
            if mainRoots.count > Self.rootLimit {
                Button {
                    withAnimation(.snappy(duration: 0.25)) {
                        board.toggleShowAll(projectID)
                    }
                } label: {
                    Text(showAll
                        ? "Show fewer"
                        : "Show \(mainRoots.count - Self.rootLimit) more")
                        .font(scale.font(12, weight: .medium))
                        .foregroundStyle(AgendaPalette.accent)
                        .padding(.horizontal, scale.s(16))
                        .padding(.vertical, scale.s(9))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
                }
            }
        }
    }

    @ViewBuilder private var othersSection: some View {
        let roots = card.othersRootTodos
        if !roots.isEmpty {
            let open = !board.closedOthersProjectIDs.contains(projectID)
            Button {
                withAnimation(.snappy(duration: 0.25)) { board.toggleOthers(projectID) }
            } label: {
                HStack(spacing: scale.s(5)) {
                    Image(systemName: "chevron.right")
                        .font(scale.font(9, weight: .bold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text("OTHERS… (\(roots.count))")
                        .font(scale.font(11, weight: .semibold))
                        .tracking(scale.s(0.6))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(open ? AgendaPalette.muted : AgendaPalette.faint)
                .padding(.horizontal, scale.s(16))
                .padding(.vertical, scale.s(10))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay(alignment: .top) {
                Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
            }
            .accessibilityLabel("Others, \(roots.count) todos")
            .accessibilityIdentifier("others-\(projectID)")
            if open {
                AgendaTodoTree(
                    projectID: projectID,
                    roots: roots,
                    allSiblings: roots,
                    parent: nil,
                    depth: 0,
                    rootForLater: false,
                    projectPending: projectPending
                )
                .overlay(alignment: .leading) {
                    Rectangle().fill(AgendaPalette.border).frame(width: scale.s(3))
                }
            }
        }
    }

    @ViewBuilder private var laterSection: some View {
        let laterRoots = card.laterRootTodos
        let count = card.laterOpenCount
        let open = !laterRoots.isEmpty && board.openLaterProjectIDs.contains(projectID)
        AgendaLaterToggle(
            projectID: projectID,
            count: count,
            open: open,
            enabled: !laterRoots.isEmpty,
            projectPending: projectPending
        )
        if open {
            AgendaTodoTree(
                projectID: projectID,
                roots: laterRoots,
                allSiblings: laterRoots,
                parent: nil,
                depth: 0,
                rootForLater: true,
                projectPending: projectPending
            )
            .background(AgendaPalette.row)
        }
    }
}

/// A list of sibling todos, each followed by its sub-items when open.
struct AgendaTodoTree: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.agendaBoardScale) private var scale
    let projectID: String
    let roots: [AgendaTodoNode]
    /// Every sibling (roots may be a shortened prefix of these).
    let allSiblings: [AgendaTodoNode]
    let parent: AgendaTodoNode?
    var grandparent: AgendaTodoNode? = nil
    var parentNextSiblingID: String? = nil
    let depth: Int
    let rootForLater: Bool
    let projectPending: Bool

    /// A row of the list: a todo, or the blank row for a new one. One list,
    /// so the blank row keeps the keyboard as it moves down it.
    private enum Item: Identifiable {
        case todo(AgendaTodoNode)
        case add(AgendaInlineAdd)

        var id: String {
            switch self {
            case let .todo(node): node.id
            case .add: "inline-add"
            }
        }
    }

    private var items: [Item] {
        var items = roots.map(Item.todo)
        guard let adding = board.inlineAdd else { return items }
        switch adding.place {
        case let .under(id):
            if id == parent?.id { items.append(.add(adding)) }
        case let .below(id):
            if let index = roots.firstIndex(where: { $0.id == id }) {
                items.insert(.add(adding), at: index + 1)
            }
        }
        return items
    }

    private var addingHere: Bool {
        guard let parent else { return false }
        return board.inlineAdd?.place == .under(parent.id)
    }

    var body: some View {
        // Moves only consider open siblings, as the structure planner does.
        let openSiblings = allSiblings.filter { !$0.todo.completed }.map(\.id)
        ForEach(items) { item in
            switch item {
            case let .todo(node):
                row(node, openSiblings: openSiblings)
            case let .add(adding):
                AgendaInlineAddRow(adding: adding, depth: depth)
            }
        }
        if let parent, !parent.todo.completed, !addingHere {
            addSubItemButton(parent)
        }
    }

    /// The quiet last line of an open sub-item list.
    private func addSubItemButton(_ parent: AgendaTodoNode) -> some View {
        Button {
            board.inlineAdd = AgendaInlineAdd(projectID: projectID, place: .under(parent.id))
        } label: {
            HStack(spacing: 0) {
                Image(systemName: "plus")
                    .font(scale.font(11, weight: .semibold))
                    .frame(width: scale.s(42))
                Text("Add sub-item…")
                    .font(scale.font(13))
                Spacer(minLength: 0)
            }
            .foregroundStyle(AgendaPalette.faint)
            .padding(.vertical, scale.s(8))
            .padding(.leading, scale.s(CGFloat(min(depth, 4)) * 18))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
        }
        .accessibilityIdentifier("add-sub-item-\(parent.id)")
    }

    @ViewBuilder
    private func row(_ node: AgendaTodoNode, openSiblings: [String]) -> some View {
            let index = openSiblings.firstIndex(of: node.id)
            AgendaTodoRowView(
                node: node,
                depth: depth,
                context: AgendaTodoRowContext(
                    projectPending: projectPending,
                    pending: sync.store.pendingTodoIDs.contains(node.id),
                    waiting: sync.store.waitingTodoIDs.contains(node.id),
                    pendingCreate: sync.store.pendingCreateTodoIDs.contains(node.id),
                    locked: sync.store.statusLockedTodoIDs.contains(node.id),
                    previousSiblingID: index.flatMap {
                        $0 > 0 ? openSiblings[$0 - 1] : nil
                    },
                    nextSiblingID: index.flatMap {
                        $0 + 1 < openSiblings.count ? openSiblings[$0 + 1] : nil
                    },
                    nextNextSiblingID: index.flatMap {
                        $0 + 2 < openSiblings.count ? openSiblings[$0 + 2] : nil
                    },
                    parent: parent?.todo,
                    parentNextSiblingID: parentNextSiblingID,
                    grandparentID: grandparent?.id,
                    rootForLater: rootForLater
                )
            )
            if !node.children.isEmpty && board.expandedTodoIDs.contains(node.id)
                || board.inlineAdd?.place == .under(node.id) {
                let nextOpenSibling = index.flatMap {
                    $0 + 1 < openSiblings.count ? openSiblings[$0 + 1] : nil
                }
                AnyView(
                    VStack(spacing: 0) {
                    AgendaTodoTree(
                        projectID: projectID,
                        roots: node.children,
                        allSiblings: node.children,
                        parent: node,
                        grandparent: parent,
                        parentNextSiblingID: nextOpenSibling,
                        depth: depth + 1,
                        rootForLater: rootForLater,
                        projectPending: projectPending
                    )
                    }
                    .modifier(AgendaClosedWhileDragged(drag: board.drag, todoID: node.id))
                )
            }
    }
}

/// "› Later… (3)" at the bottom of a card. Tapping opens the parked list;
/// dropping a todo on it parks that todo.
struct AgendaLaterToggle: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.agendaBoardScale) private var scale
    let projectID: String
    let count: Int
    let open: Bool
    let enabled: Bool
    let projectPending: Bool
    @State private var targeted = false

    var body: some View {
        Button {
            guard enabled else { return }
            withAnimation(.snappy(duration: 0.25)) { board.toggleLater(projectID) }
            if board.openLaterProjectIDs.contains(projectID) { Tutorial.emit("laterOpened", projectID) }
        } label: {
            HStack(spacing: scale.s(5)) {
                Image(systemName: "chevron.right")
                    .font(scale.font(9, weight: .bold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                Text(count > 0 ? "LATER… (\(count))" : "LATER…")
                    .font(scale.font(11, weight: .semibold))
                    .tracking(scale.s(0.6))
                Spacer(minLength: 0)
            }
            .foregroundStyle(targeted ? AgendaPalette.accent : AgendaPalette.faint)
            .padding(.horizontal, scale.s(16))
            .padding(.vertical, scale.s(10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(targeted ? AgendaPalette.accentSoft : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onDrop(of: [.agendaTodo], delegate: AgendaSlotDropDelegate(
            drag: board.drag, targeted: $targeted
        ) { movedID in
            guard sync.dropTodo(movedID, in: projectID, intent: .root(forLater: true), board: board)
            else { return false }
            Tutorial.emit("movedToLater", movedID)
            return true
        })
        .accessibilityLabel(count > 0 ? "Later, \(count) todos" : "Later, empty")
        .accessibilityIdentifier("later-\(projectID)")
        .tutorialAnchor(TutorialAnchorID.later + projectID)
    }
}

/// The Mac card's "Add todo…" field. New todos go to the top of the main
/// list, as on the Mac. The field stays open after adding, for the next one.
struct AgendaAddTodoField: View {
    @EnvironmentObject private var sync: MobileSyncController
    @Environment(\.agendaBoardScale) private var scale
    let projectID: String
    let projectName: String
    @State private var text = ""
    @FocusState private var focused: Bool

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        HStack(spacing: scale.s(6)) {
            TextField("Add todo…", text: $text)
                .font(scale.font(14))
                .foregroundStyle(AgendaPalette.text)
                .focused($focused)
                .submitLabel(.done)
                .onSubmit(add)
                .accessibilityIdentifier("add-todo-\(projectName)")
            Button(action: add) {
                Image(systemName: "plus")
                    .font(scale.font(11, weight: .semibold))
                    .foregroundStyle(trimmed.isEmpty ? AgendaPalette.faint : AgendaPalette.accent)
                    .frame(width: scale.s(22), height: scale.s(22))
                    .overlay {
                        Circle().strokeBorder(
                            trimmed.isEmpty ? AgendaPalette.border : AgendaPalette.accent,
                            lineWidth: 1
                        )
                    }
                    .frame(width: scale.s(32), height: scale.s(30))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty)
            .padding(.trailing, -scale.s(6))
            .accessibilityLabel("Add todo")
        }
        .padding(.vertical, scale.s(2))
        .onChange(of: focused) { _, isFocused in
            if isFocused {
                sync.beginTyping(sessionID: sessionID)
            } else {
                sync.endTyping(sessionID: sessionID)
            }
        }
        .onDisappear {
            if focused { sync.endTyping(sessionID: sessionID) }
        }
    }

    private var sessionID: String { "new-todo-\(projectID)" }

    private func add() {
        let value = trimmed
        guard !value.isEmpty else {
            focused = false
            return
        }
        text = ""
        AgendaHaptics.tap()
        let created = sync.createTodo(projectID: projectID, text: value)
        Tutorial.emit("todoCreated", projectID, value: created)
        // Show the new row now, though the keyboard stays up for the next one.
        sync.refreshUI()
        focused = true
    }
}
