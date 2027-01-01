import SwiftUI

/// The Mac's search pane, as a sheet: type to find todos across the board
/// (text and notes), optionally including completed ones. Tapping a result
/// opens that todo's details over the results, so a search can be refined
/// or reused after looking at one.
struct AgendaSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sync: MobileSyncController
    @State private var includeCompleted = false
    @State private var query = ""
    /// `query`, after a short pause in typing.
    @State private var activeQuery = ""
    @State private var editDraft: AgendaTodoEditDraft?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                controls
                content
            }
            .background(AgendaPalette.background.ignoresSafeArea())
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("search-done")
                        .tutorialAnchor(TutorialAnchorID.searchDone)
                }
            }
        }
        .tint(AgendaPalette.accent)
        .presentationDetents([.large])
        .presentationBackground(AgendaPalette.background)
        .task(id: query) {
            // Live, but not on every keystroke of a fast typist.
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                activeQuery = query
                return
            }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            activeQuery = query
        }
        .onDisappear { Tutorial.emit("searchClosed") }
        .onChange(of: activeQuery) { _, _ in
            if !AgendaSearch.tokens(activeQuery).isEmpty, !results.isEmpty {
                Tutorial.emit("searchResults")
            }
        }
        .onAppear {
            Tutorial.emit("searchOpened")
            // Focus once the sheet is up, so the keyboard rises with it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { fieldFocused = true }
        }
        .sheet(item: $editDraft) { draft in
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
    }

    private var results: [AgendaSearchResult] {
        AgendaSearch.results(
            query: activeQuery,
            includeCompleted: includeCompleted,
            projects: sync.store.projects,
            todos: sync.store.todos,
            boardOrderRows: sync.store.boardOrderRows,
            rowDefinitions: sync.store.rowDefinitions
        )
    }

    // MARK: Field and toggle

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(AgendaPalette.faint)
                TextField("Search todos…", text: $query)
                    .font(.system(size: 16))
                    .foregroundStyle(AgendaPalette.text)
                    .focused($fieldFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { activeQuery = query; fieldFocused = false }
                    .accessibilityIdentifier("search-field")
                if !query.isEmpty {
                    Button {
                        query = ""
                        fieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(AgendaPalette.faint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                    .accessibilityIdentifier("search-clear")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 42)
            .background(AgendaPalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .tutorialAnchor(TutorialAnchorID.searchField)
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(fieldFocused ? AgendaPalette.accent : AgendaPalette.border, lineWidth: 1)
            }
            .animation(.easeOut(duration: 0.15), value: fieldFocused)

            Toggle(isOn: $includeCompleted) {
                Text("Include completed")
                    .font(.system(size: 14))
                    .foregroundStyle(AgendaPalette.muted)
            }
            .toggleStyle(.switch)
            .tint(AgendaPalette.green)
            .accessibilityIdentifier("search-include-completed")
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
        }
    }

    // MARK: Results

    @ViewBuilder
    private var content: some View {
        let tokens = AgendaSearch.tokens(activeQuery)
        let results = results
        if tokens.isEmpty {
            message("Type to search your todos.", detail: "Matches any word, in todo text or notes.")
        } else if results.isEmpty {
            message(
                "No matching todos found.",
                detail: includeCompleted ? nil : "Completed todos aren't searched unless you include them."
            )
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(results.count == 1 ? "1 todo" : "\(results.count) todos")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AgendaPalette.faint)
                        .textCase(.uppercase)
                        .padding(.leading, 4)
                        .accessibilityIdentifier("search-results-count")
                    LazyVStack(spacing: 0) {
                        ForEach(results) { result in
                            Button { open(result) } label: {
                                AgendaSearchResultRow(
                                    result: result,
                                    tokens: tokens,
                                    pending: sync.store.waitingTodoIDs.contains(result.todo.id)
                                )
                            }
                            .buttonStyle(AgendaSearchRowButtonStyle())
                            .accessibilityIdentifier("search-result-\(result.id)")
                            .tutorialAnchor(result.id == results.first?.id ? TutorialAnchorID.searchFirstResult : nil)
                            if result.id != results.last?.id {
                                Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(AgendaPalette.border, lineWidth: 1)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private func message(_ title: String, detail: String?) -> some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(AgendaPalette.muted)
            if let detail {
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(AgendaPalette.faint)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("search-message")
    }

    private func open(_ result: AgendaSearchResult) {
        AgendaHaptics.tap()
        fieldFocused = false
        let todo = result.todo
        editDraft = AgendaTodoEditDraft(
            todoID: todo.id,
            values: AgendaTodoEditValues(todo: todo),
            statusEditingDisabled: sync.store.statusLockedTodoIDs.contains(todo.id),
            pending: sync.store.pendingTodoIDs.contains(todo.id),
            notes: todo.notes,
            notesEditable: sync.store.noteEditsSupported,
            brief: todo.brief,
            number: todo.number
        )
    }
}

private struct AgendaSearchRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                if configuration.isPressed { AgendaPalette.hover.opacity(0.7) }
            }
    }
}

/// One result: the board's status circle and row tint, the todo's text with
/// matches marked, then where it lives (project › parents) and its status.
struct AgendaSearchResultRow: View {
    @Environment(\.agendaPointsEnabled) private var pointsEnabled
    let result: AgendaSearchResult
    let tokens: [String]
    /// A change to it is saved here and not yet on the Mac.
    var pending = false

    private var todo: TodoViewValue { result.todo }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AgendaStatusCheck(todo: todo, size: 16)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(highlighted(todo.text))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(todo.completed ? AgendaPalette.muted : AgendaPalette.text)
                    .strikethrough(todo.completed, color: AgendaPalette.faint)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text(location)
                    .font(.system(size: 12))
                    .foregroundStyle(AgendaPalette.faint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let note = result.matchingNote {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "text.alignleft")
                            .font(.system(size: 10, weight: .medium))
                        Text(highlighted(AgendaSearch.snippet(of: note, tokens: tokens)))
                            .lineLimit(2)
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(AgendaPalette.muted)
                }
                if !badges.isEmpty || todo.deadline != nil {
                    HStack(spacing: 6) {
                        ForEach(badges, id: \.text) { badge in
                            AgendaSearchBadge(text: badge.text, color: badge.color)
                        }
                        if let deadline = todo.deadline, !todo.completed {
                            AgendaDeadlineChip(deadline: deadline)
                        }
                    }
                    .padding(.top, 1)
                }
            }
            Spacer(minLength: 4)
            if pending {
                AgendaPendingMark(size: 11)
                    .padding(.top, 3)
            }
            if pointsEnabled, let effort = todo.effort {
                Text("\(effort)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(AgendaPalette.faint)
                    .padding(.top, 3)
                    .accessibilityLabel("Effort \(effort)")
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AgendaPalette.faint.opacity(0.7))
                .padding(.top, 4)
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AgendaRowTint.background(for: todo))
        .overlay(alignment: .leading) {
            if let bar = AgendaRowTint.bar(for: todo) {
                Rectangle().fill(bar).frame(width: 3)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the todo's details")
    }

    /// Project › parent › parent, as the Mac's result meta line.
    private var location: String {
        ([result.project.name] + result.ancestors.map(\.text)).joined(separator: " › ")
    }

    private var badges: [(text: String, color: Color)] {
        var out: [(String, Color)] = []
        if todo.completed {
            let day = todo.completedAt
                .flatMap(AgendaBoardPresentation.parseTimestamp)
                .map { " " + $0.formatted(.dateTime.month(.abbreviated).day()) } ?? ""
            out.append(("✓ completed" + day, AgendaPalette.green))
            return out
        }
        if todo.isBlocker { out.append(("Blocker", AgendaPalette.blocker)) }
        if todo.inProgress { out.append(("In progress", AgendaPalette.inProgress)) }
        if todo.showsRunning { out.append(("Agent working", AgendaPalette.running)) }
        if todo.awaitingReview { out.append(("Needs review", AgendaPalette.review)) }
        if todo.flagged { out.append(("Flagged", AgendaPalette.flagged)) }
        if !todo.owner.isEmpty { out.append((todo.owner, AgendaPalette.muted)) }
        if todo.forLater { out.append(("Later", AgendaPalette.muted)) }
        return out
    }

    private func highlighted(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        for range in AgendaSearch.highlightRanges(in: text, tokens: tokens) {
            guard
                let lower = AttributedString.Index(range.lowerBound, within: attributed),
                let upper = AttributedString.Index(range.upperBound, within: attributed)
            else { continue }
            attributed[lower..<upper].backgroundColor = AgendaPalette.review.opacity(0.22)
            attributed[lower..<upper].foregroundColor = todo.completed ? AgendaPalette.muted : AgendaPalette.text
        }
        return attributed
    }
}

private struct AgendaSearchBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}
