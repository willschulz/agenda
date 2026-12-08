import AgendaMeetingCore
import SwiftUI

/// The optional details of a meeting: what you can fill in before pressing
/// Record, while recording, or afterwards. Everything here is optional.
struct MeetingDraft: Equatable {
    var title = ""
    var projectID: String?
    var attendees: [String] = []
    var oneOnOne = true
    /// A name typed into the participants field but not yet added.
    var pendingName = ""

    /// 2 for a one-on-one; nil lets Agenda work out how many people spoke.
    var expectedSpeakers: Int? { oneOnOne ? 2 : nil }

    /// Adds the half-typed name, if any.
    mutating func commitPendingName() {
        let name = pendingName.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingName = ""
        guard !name.isEmpty else { return }
        add(name)
    }

    mutating func add(_ name: String) {
        guard !attendees.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { return }
        attendees.append(name)
        if attendees.count > 1 { oneOnOne = false }
    }

    mutating func remove(_ name: String) {
        attendees.removeAll { $0 == name }
    }

    /// The title stored on the meeting: the typed one, else one made from
    /// the people, else the start time.
    static func resolvedTitle(_ title: String, attendees: [String], startedAt: Date) -> String {
        let typed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if !attendees.isEmpty {
            return "Meeting with " + attendees.joined(separator: ", ")
        }
        return "Meeting " + startedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    /// Whether a stored title is one Agenda made up rather than one typed.
    static func isGenerated(_ title: String, attendees: [String], startedAt: Date) -> Bool {
        title == resolvedTitle("", attendees: attendees, startedAt: startedAt)
    }
}

extension MeetingLibrary {
    /// People from earlier meetings, most frequent first (recent breaks
    /// ties): attendees, and speakers you named by hand.
    func recentParticipants(excluding owner: String, limit: Int = 12) -> [String] {
        var score: [String: (count: Int, last: Date)] = [:]
        var display: [String: String] = [:]
        for meeting in meetings {
            var names = Set(meeting.attendees)
            for speaker in meeting.transcript?.speakers ?? []
            where !speaker.isOwner && speaker.labelSource == "user" {
                names.insert(speaker.label)
            }
            for name in names {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = trimmed.lowercased()
                guard !trimmed.isEmpty, key != owner.lowercased() else { continue }
                display[key] = display[key] ?? trimmed
                let old = score[key] ?? (0, .distantPast)
                score[key] = (old.count + 1, max(old.last, meeting.startedAt))
            }
        }
        return score
            .sorted { a, b in
                a.value.count != b.value.count ? a.value.count > b.value.count : a.value.last > b.value.last
            }
            .prefix(limit)
            .compactMap { display[$0.key] }
    }
}

/// Title, project and participant rows, for use inside a List.
struct MeetingDraftFields: View {
    @EnvironmentObject private var library: MeetingLibrary
    @EnvironmentObject private var sync: MobileSyncController
    @Binding var draft: MeetingDraft
    /// Shown in the title field when it's empty.
    var titlePlaceholder = "Title"
    @State private var pickingProject = false

    private var projectName: String? {
        sync.store.projects.first { $0.id == draft.projectID }?.name
    }

    var body: some View {
        TextField(titlePlaceholder, text: $draft.title)
            .accessibilityIdentifier("meeting-title")
        Button {
            pickingProject = true
        } label: {
            HStack {
                Label("Project", systemImage: "folder")
                    .foregroundStyle(AgendaPalette.text)
                Spacer()
                Text(projectName ?? "None")
                    .foregroundStyle(AgendaPalette.muted)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AgendaPalette.faint)
            }
        }
        .accessibilityIdentifier("meeting-project")
        .sheet(isPresented: $pickingProject) {
            NavigationStack {
                MeetingProjectPicker(projectID: $draft.projectID)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { pickingProject = false }
                        }
                    }
            }
            .onChange(of: draft.projectID) { _, _ in pickingProject = false }
        }
        MeetingParticipantsField(draft: $draft)
        Toggle("One-on-one", isOn: $draft.oneOnOne)
            .accessibilityIdentifier("meeting-one-on-one")
    }

}

/// Participant pills: people in this meeting (tap to remove), people from
/// earlier meetings (tap to add), and a field for someone new.
struct MeetingParticipantsField: View {
    @EnvironmentObject private var library: MeetingLibrary
    @Binding var draft: MeetingDraft

    var body: some View {
        let suggestions = library.recentParticipants(excluding: library.settings.ownerLabel)
            .filter { name in !draft.attendees.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
        return VStack(alignment: .leading, spacing: 10) {
            Label("Participants", systemImage: "person.2")
                .foregroundStyle(AgendaPalette.text)
            if !draft.attendees.isEmpty || !suggestions.isEmpty {
                MeetingFlowLayout(spacing: 8) {
                    ForEach(draft.attendees, id: \.self) { name in
                        pill(name, selected: true) { draft.remove(name) }
                    }
                    ForEach(suggestions, id: \.self) { name in
                        pill(name, selected: false) { draft.add(name) }
                    }
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AgendaPalette.muted)
                TextField("Add someone", text: $draft.pendingName)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { draft.commitPendingName() }
                    .accessibilityIdentifier("meeting-add-person")
            }
            .font(.subheadline)
        }
        .padding(.vertical, 4)
    }

    private func pill(_ name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if selected {
                    Image(systemName: "checkmark").font(.caption2.weight(.bold))
                }
                Text(name).lineLimit(1)
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(selected ? Color.white : AgendaPalette.text)
            .background(
                Capsule().fill(selected ? AgendaPalette.accent : AgendaPalette.elevated)
            )
            .overlay(Capsule().strokeBorder(selected ? Color.clear : AgendaPalette.softBorder))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(selected ? "In this meeting" : "")
        .accessibilityHint(selected ? "Removes \(name)" : "Adds \(name)")
        .accessibilityIdentifier("person-\(name)")
    }
}

/// Lays out pills left to right, wrapping onto new lines.
struct MeetingFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row {
        var indices: [Int] = []
        var y: CGFloat = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row(y: current.y + current.height + spacing)
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
