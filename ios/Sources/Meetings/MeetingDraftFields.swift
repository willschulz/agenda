import AgendaMeetingCore
import SwiftUI

/// Who is in a recording, which tells processing how many voices to look
/// for.
enum MeetingMode: String, CaseIterable, Identifiable {
    /// Nobody else: dictation or notes to yourself.
    case justMe
    case oneOnOne
    case group

    var id: String { rawValue }

    var name: String {
        switch self {
        case .justMe: return "Just me"
        case .oneOnOne: return "One-on-one"
        case .group: return "Group"
        }
    }

    /// 1 for just me, 2 for a one-on-one; nil lets Agenda work out how
    /// many people spoke.
    static func from(expectedSpeakers: Int?) -> MeetingMode {
        switch expectedSpeakers {
        case 1: return .justMe
        case 2: return .oneOnOne
        default: return .group
        }
    }

    var expectedSpeakers: Int? {
        switch self {
        case .justMe: return 1
        case .oneOnOne: return 2
        case .group: return nil
        }
    }

    init(expectedSpeakers: Int?) {
        switch expectedSpeakers {
        case 1: self = .justMe
        case 2: self = .oneOnOne
        default: self = .group
        }
    }
}

/// The optional details of a meeting: what you can fill in before pressing
/// Record, while recording, or afterwards. Everything here is optional.
struct MeetingDraft: Equatable {
    var title = ""
    var projectID: String?
    /// Further projects, after `projectID`.
    var moreProjectIDs: [String] = []
    var attendees: [String] = []
    /// Change it with `select(_:)`, which keeps the participants in step.
    var mode: MeetingMode = .oneOnOne
    /// A name typed into the participants field but not yet added.
    var pendingName = ""
    /// Marked sensitive (Labs: Sensitive meetings).
    var sensitive = false

    var expectedSpeakers: Int? { mode.expectedSpeakers }

    /// Every chosen project, the first one first.
    var projectIDs: [String] {
        get { (projectID.map { [$0] } ?? []) + moreProjectIDs }
        set {
            projectID = newValue.first
            moreProjectIDs = Array(newValue.dropFirst())
        }
    }

    /// Changes who's in the recording. Just me has no other participants,
    /// so choosing it clears them.
    mutating func select(_ mode: MeetingMode) {
        self.mode = mode
        if mode == .justMe {
            attendees = []
            pendingName = ""
        }
    }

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
        if attendees.count > 1 {
            mode = .group
        } else if mode == .justMe {
            mode = .oneOnOne
        }
    }

    mutating func remove(_ name: String) {
        attendees.removeAll { $0 == name }
    }

    /// The title stored on the meeting: the typed one, else one made from
    /// the people, else the start time ("Note …" when recording alone).
    static func resolvedTitle(
        _ title: String, attendees: [String], startedAt: Date, expectedSpeakers: Int? = nil
    ) -> String {
        let typed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if !attendees.isEmpty {
            return "Meeting with " + attendees.joined(separator: ", ")
        }
        let when = startedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        return (expectedSpeakers == 1 ? "Note " : "Meeting ") + when
    }

    /// Whether a stored title is one Agenda made up rather than one typed.
    static func isGenerated(
        _ title: String, attendees: [String], startedAt: Date, expectedSpeakers: Int? = nil
    ) -> Bool {
        title == resolvedTitle("", attendees: attendees, startedAt: startedAt, expectedSpeakers: expectedSpeakers)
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
    /// Learn Agenda's Sensitive meetings chapter rings this one's toggle
    /// (the New meeting screen's, not the recording sheet's).
    var anchorsSensitive = false
    @State private var pickingProject = false
    @AppStorage(SensitiveMeetingsLab.key) private var sensitiveLab = false

    private var projectName: String? {
        MeetingProjectPicker.names(draft.projectIDs, in: sync.store.projects)
    }

    var body: some View {
        TextField(titlePlaceholder, text: $draft.title)
            .accessibilityIdentifier("meeting-title")
        Button {
            pickingProject = true
        } label: {
            HStack {
                Label(draft.projectIDs.count > 1 ? "Projects" : "Project", systemImage: "folder")
                    .foregroundStyle(AgendaPalette.text)
                Spacer()
                Text(projectName ?? "None")
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(AgendaPalette.muted)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AgendaPalette.faint)
            }
        }
        .accessibilityIdentifier("meeting-project")
        .sheet(isPresented: $pickingProject) {
            NavigationStack {
                MeetingProjectPicker(projectIDs: $draft.projectIDs)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { pickingProject = false }
                        }
                    }
            }
        }
        MeetingParticipantsField(draft: $draft)
        MeetingModePicker(draft: $draft)
        if sensitiveLab || draft.sensitive {
            MeetingSensitiveToggle(isOn: $draft.sensitive, anchored: anchorsSensitive)
        }
    }

}

/// Just me / One-on-one / Group, as one compact segmented control.
struct MeetingModePicker: View {
    @Binding var draft: MeetingDraft

    var body: some View {
        Picker("Who's talking", selection: Binding(
            get: { draft.mode },
            set: { draft.select($0) }
        )) {
            ForEach(MeetingMode.allCases) { mode in
                Text(mode.name).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("meeting-mode")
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
