import SwiftUI

/// A project's context, like the Mac's project dialog: its northstars,
/// conflicts that need a decision, recording a meeting, and completed todos.
/// Everyday work on todos happens on the board, not here.
struct AgendaProjectSheet: View {
    @EnvironmentObject private var sync: MobileSyncController
    @Environment(\.dismiss) private var dismiss
    let projectID: String
    let recordMeeting: (String) -> Void
    @State private var selectedConflict: AgendaTodoConflict?

    private var project: ProjectViewValue? {
        sync.store.projects.first { $0.id == projectID }
    }

    private var card: AgendaProjectCardModel? {
        guard let project else { return nil }
        return AgendaBoardPresentation(
            projects: [project],
            todos: sync.store.todos.filter { $0.projectID == projectID }
        ).sections.first?.projects.first
    }

    private var conflicts: [AgendaTodoConflict] {
        sync.store.conflicts.filter { $0.projectID == projectID }
    }

    private var completedTodos: [TodoViewValue] {
        sync.store.todos
            .filter { $0.projectID == projectID && $0.completed }
            .sorted { ($0.completedAt ?? "") > ($1.completedAt ?? "") }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List {
                if let card {
                    Section {
                        AgendaProjectMetrics(card: card)
                    }
                }
                Section {
                    Button {
                        dismiss()
                        recordMeeting(projectID)
                    } label: {
                        Label("Record a Meeting", systemImage: "waveform.and.mic")
                    }
                    .accessibilityIdentifier("project-record-meeting")
                }
                if !conflicts.isEmpty {
                    Section("Needs Review") {
                        ForEach(conflicts) { conflict in
                            Button {
                                selectedConflict = conflict
                            } label: {
                                Label(
                                    conflict.reasonSummary,
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                if let project, !project.northstars.isEmpty {
                    Section("Northstars") {
                        ForEach(project.northstars, id: \.self) { northstar in
                            Text(northstar)
                                .font(.subheadline)
                                .foregroundStyle(AgendaPalette.text)
                        }
                    }
                }
                Section {
                    if completedTodos.isEmpty {
                        Text("Nothing completed yet")
                            .foregroundStyle(AgendaPalette.faint)
                            .id(Self.firstCompletedID)
                            .tutorialAnchor(TutorialAnchorID.projectCompleted)
                    } else {
                        ForEach(Array(completedTodos.prefix(100).enumerated()), id: \.element.id) { index, todo in
                            if index == 0 {
                                completedRow(todo)
                                    .id(Self.firstCompletedID)
                                    .tutorialAnchor(TutorialAnchorID.projectCompleted)
                            } else {
                                completedRow(todo)
                            }
                        }
                    }
                } header: {
                    Text("Completed (\(completedTodos.count))")
                } footer: {
                    Text("Tap the check to reopen a todo.")
                }
            }
            .scrollContentBackground(.hidden)
            .refreshable { await sync.refresh() }
            .background(AgendaPalette.background)
            .tutorialAnchor(TutorialAnchorID.projectSheet)
            .onAppear {
                // Learn Agenda's finished-work step: Completed is below the fold.
                TutorialCenter.shared.register(action: "showCompleted") {
                    withAnimation { proxy.scrollTo(Self.firstCompletedID, anchor: .center) }
                }
            }
            }
            .navigationTitle(project?.name ?? "Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .tutorialAnchor(TutorialAnchorID.projectDone)
                }
            }
            .sheet(item: $selectedConflict) { conflict in
                AgendaConflictSheet(conflict: conflict) {
                    sync.keepMacValue(conflictID: conflict.id)
                } retryMine: {
                    sync.retryMine(conflictID: conflict.id)
                }
            }
        }
        .tint(AgendaPalette.accent)
        .onAppear { Tutorial.emit("projectOpened", projectID) }
        .onDisappear { Tutorial.emit("projectClosed", projectID) }
    }

    private static let firstCompletedID = "project-first-completed"

    private func completedRow(_ todo: TodoViewValue) -> some View {
        let pending = sync.store.statusLockedTodoIDs.contains(todo.id)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button {
                AgendaHaptics.tap()
                sync.setCompleted(todoID: todo.id, completed: false)
            } label: {
                AgendaStatusCheck(todo: todo, size: 18)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(pending)
            .accessibilityLabel("Reopen")
            Text(todo.text)
                .font(.subheadline)
                .foregroundStyle(AgendaPalette.muted)
                .strikethrough(color: AgendaPalette.faint)
        }
    }
}
