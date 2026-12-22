import AgendaMeetingCore
import SwiftUI

/// One meeting: status, speakers, transcript, and sending to the Mac.
struct MeetingDetailView: View {
    @EnvironmentObject private var library: MeetingLibrary
    @EnvironmentObject private var sync: MobileSyncController
    let meetingID: String

    @State private var renaming: MeetingSpeaker?
    @State private var renameText = ""
    @State private var editingNotes = false
    @State private var confirmingDelete = false
    @State private var showingProjectPicker = false
    @State private var pickedProjects: [String] = []
    @State private var editingPeople = false
    @State private var peopleDraft = MeetingDraft()
    @AppStorage(SensitiveMeetingsLab.key) private var sensitiveLab = false
    @Environment(\.dismiss) private var dismiss

    private var meeting: StoredMeeting? { library.meeting(meetingID) }

    var body: some View {
        Group {
            if let meeting {
                content(meeting)
            } else {
                ContentUnavailableView("Meeting deleted", systemImage: "trash")
            }
        }
        .background(AgendaPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func content(_ meeting: StoredMeeting) -> some View {
        List {
            headerSection(meeting)
            if library.shared.localMeetingID == meetingID {
                Section {
                    SharedMeetingBanner(shared: library.shared)
                    SharedMeetingNoticeLine(shared: library.shared)
                    SharedMeetingVoiceNotice(shared: library.shared)
                    SharedMeetingStopWaiting(shared: library.shared)
                }
                SharedMeetingPeopleSection(shared: library.shared)
            }
            if let shredded = meeting.shreddedAt {
                Section {
                    Label(
                        meeting.shreddedUnsent
                            ? "Recording and transcript deleted from this iPhone on \(shredded.formatted(date: .abbreviated, time: .omitted)). It was never sent to your Mac."
                            : "Recording and transcript shredded on \(shredded.formatted(date: .abbreviated, time: .omitted)), after review on your Mac. The review is kept there.",
                        systemImage: "scissors"
                    )
                    .font(.footnote)
                    .foregroundStyle(AgendaPalette.muted)
                }
            } else {
                statusSection(meeting)
            }
            if let transcript = meeting.transcript {
                speakersSection(meeting, transcript)
                transcriptSection(meeting, transcript)
            }
            Section {
                Button("Delete meeting", role: .destructive) { confirmingDelete = true }
            } footer: {
                Text("Deletes the recording and transcript from this iPhone. Files already on your Mac stay.")
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle(meeting.displayTitle)
        .toolbar {
            if let transcript = meeting.transcript {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(
                        item: MeetingMarkdown.render(transcript),
                        subject: Text(meeting.displayTitle),
                        preview: SharePreview(meeting.displayTitle)
                    ) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share transcript")
                }
            }
        }
        .alert("Rename speaker", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Name", text: $renameText)
            Button("Save") {
                if let speaker = renaming {
                    let name = renameText.trimmingCharacters(in: .whitespaces)
                    library.editTranscript(meetingID) { transcript in
                        if let index = transcript.speakers.firstIndex(where: { $0.key == speaker.key }), !name.isEmpty {
                            transcript.speakers[index].label = name
                            transcript.speakers[index].labelSource = "user"
                        }
                    }
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Delete this meeting?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                library.delete(meetingID)
                dismiss()
            }
        }
        .sheet(isPresented: $editingPeople, onDismiss: savePeople) {
            NavigationStack {
                List {
                    Section {
                        MeetingParticipantsField(draft: $peopleDraft)
                    } footer: {
                        Text("Names go to voices by how much each person talks. Speakers you've already named keep their names.")
                    }
                }
                .navigationTitle("Participants")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { editingPeople = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $editingNotes) {
            MeetingNotesEditor(meetingID: meetingID)
        }
        .sheet(isPresented: $showingProjectPicker, onDismiss: {
            let name = MeetingProjectPicker.names(pickedProjects, in: sync.store.projects)
            // Read again: the meeting may have changed while the sheet was up.
            if pickedProjects != library.meeting(meetingID)?.projectStableIDs {
                MeetingProjectPicker.remember(pickedProjects)
                library.edit(meetingID) {
                    $0.projectStableIDs = pickedProjects
                    $0.projectName = name
                }
            }
        }) {
            NavigationStack {
                MeetingProjectPicker(projectIDs: $pickedProjects)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingProjectPicker = false }
                        }
                    }
            }
        }
    }

    /// Saves edited participants; a title Agenda made up follows the new
    /// names, and unnamed voices are relabelled with them.
    private func savePeople() {
        peopleDraft.commitPendingName()
        guard let meeting, peopleDraft.attendees != meeting.attendees else { return }
        let attendees = peopleDraft.attendees
        library.edit(meetingID) {
            if MeetingDraft.isGenerated(
                $0.title, attendees: $0.attendees, startedAt: $0.startedAt, expectedSpeakers: $0.expectedSpeakers
            ) {
                $0.title = MeetingDraft.resolvedTitle(
                    "", attendees: attendees, startedAt: $0.startedAt, expectedSpeakers: $0.expectedSpeakers
                )
            }
            $0.attendees = attendees
        }
        let handNamed = meeting.transcript?.speakers.contains { $0.labelSource == "user" } ?? true
        if meeting.phase == .ready, !handNamed {
            library.relabel(meetingID)
        }
    }

    // MARK: Sections

    private func headerSection(_ meeting: StoredMeeting) -> some View {
        Section {
            TextField("Title", text: Binding(
                get: { meeting.title },
                set: { value in library.edit(meetingID) { $0.title = value } }
            ))
            .font(.system(.title3, design: .serif, weight: .semibold))
            Button {
                pickedProjects = meeting.projectStableIDs
                showingProjectPicker = true
            } label: {
                HStack {
                    Label(meeting.projectStableIDs.count > 1 ? "Projects" : "Project", systemImage: "folder")
                    Spacer()
                    Text(meeting.projectName ?? "None")
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(AgendaPalette.muted)
                }
            }
            Button {
                peopleDraft = MeetingDraft(attendees: meeting.attendees)
                editingPeople = true
            } label: {
                HStack(alignment: .top) {
                    Label("Participants", systemImage: "person.2")
                    Spacer()
                    Text(meeting.attendees.isEmpty ? "Add" : meeting.attendees.joined(separator: ", "))
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(AgendaPalette.muted)
                }
            }
            .accessibilityIdentifier("meeting-participants")
            // Labs: Sensitive meetings. A meeting marked here keeps its row
            // with the switch off, so it can still be unmarked.
            if sensitiveLab || meeting.sensitive == true {
                MeetingSensitiveToggle(
                    isOn: Binding(
                        get: { meeting.sensitive == true },
                        set: { on in library.edit(meetingID) { $0.setSensitive(on) } }
                    ),
                    locked: meeting.sharedSensitive
                )
            }
            HStack {
                Label(meeting.startedAt.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                Spacer()
                Text(MeetingMarkdown.durationText(meeting.durationSeconds))
                    .foregroundStyle(AgendaPalette.muted)
            }
            .font(.subheadline)
            Button {
                editingNotes = true
            } label: {
                HStack(alignment: .top) {
                    Label("Notes", systemImage: "note.text")
                    Spacer()
                    Text(meeting.notes.isEmpty ? "Add" : meeting.notes)
                        .lineLimit(2)
                        .foregroundStyle(AgendaPalette.muted)
                }
            }
        }
    }

    @ViewBuilder
    private func statusSection(_ meeting: StoredMeeting) -> some View {
        Section {
            MeetingStatusLabel(meeting: meeting, progress: library.progress, unsentShred: library.unsentShredPolicy)
            if let progress = library.progress, progress.meetingID == meetingID {
                ProgressView(value: progress.fraction)
                    .tint(AgendaPalette.running)
                Text("Keep Agenda open until this finishes.")
                    .font(.caption)
                    .foregroundStyle(AgendaPalette.muted)
            }
            switch meeting.phase {
            case .failed:
                Button("Try again") { library.retry(meetingID) }
            case .recorded:
                Button("Transcribe now") { library.startQueue() }
            case .ready:
                sendControls(meeting)
            default:
                EmptyView()
            }
            if let transcript = meeting.transcript {
                ForEach(transcript.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.bubble")
                        .font(.footnote)
                        .foregroundStyle(AgendaPalette.flagged)
                }
            }
        }
    }

    @ViewBuilder
    private func sendControls(_ meeting: StoredMeeting) -> some View {
        if meeting.isFiled, let path = meeting.upload.filedPath {
            VStack(alignment: .leading, spacing: 4) {
                Text("Filed on your Mac").font(.subheadline.weight(.medium))
                Text(path)
                    .font(.caption.monospaced())
                    .foregroundStyle(AgendaPalette.muted)
                    .textSelection(.enabled)
            }
        }
        if meeting.projectStableID == nil {
            Text("Choose a project to file this transcript on your Mac.")
                .font(.footnote)
                .foregroundStyle(AgendaPalette.muted)
        } else if !library.cloudAvailable {
            Text("iCloud is off for this build, so the transcript can't be sent. Use Share instead.")
                .font(.footnote)
                .foregroundStyle(AgendaPalette.muted)
        } else if meeting.needsSending || meeting.upload.sendError != nil || meeting.upload.macError != nil {
            Button {
                Task { await library.send(meetingID) }
            } label: {
                Label(meeting.upload.revisionSent > 0 ? "Send update to Mac" : "Send to Mac", systemImage: "icloud.and.arrow.up")
            }
            .accessibilityIdentifier("send-to-mac")
        } else if !meeting.isFiled {
            HStack(spacing: 8) {
                ProgressView()
                Text("Waiting for your Mac to file it")
                    .font(.subheadline)
            }
            .accessibilityIdentifier("awaiting-mac")
            Text("Your Mac files it within a minute or two while Agenda is open there. This updates by itself.")
                .font(.caption)
                .foregroundStyle(AgendaPalette.muted)
        }
    }

    @ViewBuilder
    private func speakersSection(_ meeting: StoredMeeting, _ transcript: MeetingTranscript) -> some View {
        Section {
            ForEach(transcript.speakers) { speaker in
                HStack {
                    Circle()
                        .fill(MeetingSpeakerColors.color(for: speaker.key, in: transcript))
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(speaker.label + (speaker.isOwner ? " (you)" : ""))
                            .foregroundStyle(AgendaPalette.text)
                        Text(speakerDetail(speaker))
                            .font(.caption)
                            .foregroundStyle(AgendaPalette.muted)
                    }
                    Spacer()
                    speakerMenu(speaker, transcript)
                }
            }
            if transcript.speakers.count == 2 {
                Button {
                    let keys = transcript.speakers.map(\.key)
                    library.editTranscript(meetingID) { $0.swapSpeakerLabels(keys[0], keys[1]) }
                } label: {
                    Label("Swap the two names", systemImage: "arrow.left.arrow.right")
                }
            }
            Menu {
                Button("Just me (nobody else)") {
                    Task { await library.redoSpeakers(meetingID, expectedSpeakers: 1) }
                }
                Button("One-on-one (2 voices)") {
                    Task { await library.redoSpeakers(meetingID, expectedSpeakers: 2) }
                }
                Button("Group (find the number of voices)") {
                    Task { await library.redoSpeakers(meetingID, expectedSpeakers: nil) }
                }
                ForEach(3...6, id: \.self) { count in
                    Button("\(count) people") {
                        Task { await library.redoSpeakers(meetingID, expectedSpeakers: count) }
                    }
                }
            } label: {
                Label("Redo speaker separation…", systemImage: "person.2.wave.2")
            }
        } header: {
            Text("Speakers")
        } footer: {
            Text("Touch and hold a line in the transcript to move it to another speaker. Redoing separation discards those per-line changes.")
        }
    }

    private func speakerDetail(_ speaker: MeetingSpeaker) -> String {
        var parts = [MeetingMarkdown.durationText(speaker.speakingSeconds) + " talking"]
        if let similarity = speaker.ownerSimilarity {
            parts.append(String(format: "voice match %.0f%%", max(0, similarity) * 100))
        }
        return parts.joined(separator: " · ")
    }

    private func speakerMenu(_ speaker: MeetingSpeaker, _ transcript: MeetingTranscript) -> some View {
        Menu {
            Button("Rename…") {
                renameText = speaker.label
                renaming = speaker
            }
            if !speaker.isOwner {
                Button("This is me (and learn my voice)") {
                    library.confirmOwner(meetingID, speakerKey: speaker.key, learn: true)
                }
                Button("This is me (don't learn)") {
                    library.confirmOwner(meetingID, speakerKey: speaker.key, learn: false)
                }
            }
            let others = transcript.speakers.filter { $0.key != speaker.key }
            if !others.isEmpty {
                Menu("Merge into…") {
                    ForEach(others) { other in
                        Button(other.label) {
                            library.editTranscript(meetingID) { $0.mergeSpeaker(speaker.key, into: other.key) }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(AgendaPalette.accent)
        }
    }

    private func transcriptSection(_ meeting: StoredMeeting, _ transcript: MeetingTranscript) -> some View {
        Section("Transcript · \(transcript.wordCount) words") {
            if transcript.turns.isEmpty {
                Text("No speech was recognized.")
                    .foregroundStyle(AgendaPalette.muted)
            }
            ForEach(transcript.turns) { turn in
                MeetingTurnRow(turn: turn, transcript: transcript, bookmarked: transcript.bookmarks.contains {
                    $0.time >= turn.start - 1 && $0.time <= turn.end
                })
                .contextMenu {
                    ForEach(transcript.speakers.filter { $0.key != turn.speakerKey }) { speaker in
                        Button("Move to \(speaker.label)") {
                            library.editTranscript(meetingID) { $0.reassignTurn(turn.id, to: speaker.key) }
                        }
                    }
                    Button("Move to a new speaker") {
                        library.editTranscript(meetingID) { transcript in
                            let key = transcript.addSpeaker(label: "Speaker \(transcript.speakers.count + 1)")
                            transcript.reassignTurn(turn.id, to: key)
                        }
                    }
                }
            }
        }
    }
}

struct MeetingTurnRow: View {
    let turn: MeetingTurn
    let transcript: MeetingTranscript
    let bookmarked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(transcript.speaker(turn.speakerKey)?.label ?? "Unknown")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(MeetingSpeakerColors.color(for: turn.speakerKey, in: transcript))
                Text(MeetingMarkdown.timestamp(turn.start))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AgendaPalette.faint)
                if bookmarked {
                    Image(systemName: "bookmark.fill")
                        .font(.caption2)
                        .foregroundStyle(AgendaPalette.review)
                }
                if turn.speakerEdited {
                    Image(systemName: "pencil")
                        .font(.caption2)
                        .foregroundStyle(AgendaPalette.faint)
                }
            }
            Text(turn.text)
                .font(.body)
                .foregroundStyle(AgendaPalette.text)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }
}

struct MeetingNotesEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: MeetingLibrary
    let meetingID: String
    @State private var text = ""

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .padding()
                .navigationTitle("Notes")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            library.edit(meetingID) { $0.notes = text }
                            dismiss()
                        }
                    }
                }
        }
        .onAppear { text = library.meeting(meetingID)?.notes ?? "" }
    }
}
