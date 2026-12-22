import AgendaMeetingCore
import CoreImage.CIFilterBuiltins
import SwiftUI
import VisionKit

// Screens for shared meetings (Labs): the host's code, approvals and people,
// the guest's scan and consent, and the banner everyone sees while the
// meeting is shared.

/// "Blake", "Blake and Casey", "Blake, Casey and Dana".
func sharedNames(_ names: [String]) -> String {
    switch names.count {
    case 0: return "nobody yet"
    case 1: return names[0]
    default: return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }
}

/// "Shared with Blake and Casey · transcripts only, never audio": shown on
/// every phone for as long as a meeting is shared, and while it's being set
/// up.
struct SharedMeetingBanner: View {
    @ObservedObject var shared: SharedMeetingController

    var body: some View {
        if let text {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(text)
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(color)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(color.opacity(0.12)))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("shared-meeting-banner")
        }
    }

    private var who: String { sharedNames(shared.others.map(\.name)) }
    private var sensitive: String { shared.sensitivity == .sensitive ? " · Sensitive" : "" }

    /// "got 1 of 2 transcripts" (people with nothing to send don't count).
    private var progress: String {
        let expected = shared.others.filter { !$0.empty }
        let got = expected.filter(\.receivedTheirs).count
        return "got \(got) of \(expected.count) transcript\(expected.count == 1 ? "" : "s")"
    }

    private var text: String? {
        switch shared.phase {
        case .idle: return nil
        case .hosting:
            if let first = shared.approvals.first { return "\(first.name) wants to join" }
            if shared.others.isEmpty { return "Showing a join code\(sensitive)" }
            return inMeeting
        case .waitingForHost: return "Waiting for \(shared.hostName ?? "the host") to let you in"
        case .joined: return inMeeting
        case .waitingToSwap:
            return "Shared with \(who)\(sensitive) · \(progress) · open Agenda near \(shared.hostName ?? "the host") to finish"
        case .finished: return "Transcripts shared with \(who)\(sensitive)"
        case .over(let message), .failed(let message): return message
        }
    }

    private var inMeeting: String {
        switch shared.localMeeting?.phase {
        case .recording, nil: return "Recording, shared with \(who)\(sensitive) · transcripts only, never audio"
        case .failed: return "Shared with \(who)\(sensitive) · this recording couldn’t be transcribed, so the others won’t wait for it · \(progress)"
        default: return "Shared with \(who)\(sensitive) · \(progress)"
        }
    }

    private var color: Color {
        switch shared.phase {
        case .failed: return AgendaPalette.flagged
        case .finished: return AgendaPalette.green
        case .over: return AgendaPalette.muted
        default: return AgendaPalette.blocker
        }
    }
}

/// "Casey joined": the latest change, under the banner on every phone.
struct SharedMeetingNoticeLine: View {
    @ObservedObject var shared: SharedMeetingController

    var body: some View {
        if let notice = shared.notice {
            Label(notice, systemImage: "person.2")
                .font(.footnote)
                .foregroundStyle(AgendaPalette.muted)
                .accessibilityIdentifier("shared-notice")
        }
    }
}

/// D1: said under the banner when the transcript this iPhone shared
/// doesn't name its owner (their voice profile matched nobody).
struct SharedMeetingVoiceNotice: View {
    @ObservedObject var shared: SharedMeetingController

    var body: some View {
        if shared.voiceUnmatched, shared.isShared {
            Text(Self.text)
                .font(.footnote)
                .foregroundStyle(AgendaPalette.muted)
                .accessibilityIdentifier("shared-voice-unmatched")
        }
    }

    static let text = "Your voice wasn’t recognised in this recording, so others see you as a numbered speaker (\u{201C}Speaker 2\u{201D}). Adding a voice sample in Meetings › Settings helps next time."
}

/// Everyone in the shared meeting, with what this iPhone knows of each.
/// The host can remove anyone, at any time.
struct SharedMeetingPeopleSection: View {
    @ObservedObject var shared: SharedMeetingController
    @State private var removing: SharedMeetingPerson?

    var body: some View {
        if !shared.people.isEmpty {
            Section {
                ForEach(shared.people) { person in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.isMe ? "\(person.name) (you)" : person.name)
                            Text(detail(person))
                                .font(.caption)
                                .foregroundStyle(AgendaPalette.muted)
                        }
                        Spacer()
                        if shared.isHost, !person.isMe, shared.phase == .hosting {
                            Button("Remove", role: .destructive) { removing = person }
                                .buttonStyle(.borderless)
                                .font(.subheadline)
                                .accessibilityIdentifier("shared-remove-\(person.name)")
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("shared-person-\(person.name)")
                }
            } header: {
                Text("People")
            } footer: {
                Text(shared.isHost
                     ? "Each person gets everyone else’s transcript. You let each of them in; their code is under their name."
                     : "\(shared.hostName ?? "The host") let each of these people in. Each gets everyone else’s transcript.")
            }
            .confirmationDialog(
                "Remove \(removing?.name ?? "them")?", isPresented: Binding(
                    get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    if let id = removing?.id { shared.remove(id) }
                    removing = nil
                }
                .accessibilityIdentifier("shared-confirm-remove")
            } message: {
                Text("They get nothing further, and transcripts on their way to them are dropped. Anything that already reached their iPhone can’t be taken back.")
            }
        }
    }

    private func detail(_ person: SharedMeetingPerson) -> String {
        var parts: [String] = []
        if person.isHost { parts.append("host") }
        if !person.isMe {
            if person.empty {
                parts.append("nothing to send")
            } else if person.receivedTheirs {
                parts.append("got their transcript")
            }
        }
        if let from = person.from { parts.append("only from \(from.formatted(date: .omitted, time: .shortened))") }
        if person.arrival == .airdrop { parts.append("joined by AirDrop") }
        if shared.isHost, !person.isMe { parts.append(person.fingerprint) }
        return parts.joined(separator: " · ")
    }
}

/// "Stop waiting", under the banner while a guest's meeting waits for the
/// host: stops sharing on this iPhone (after a confirmation). The person's
/// own recording and transcript stay.
struct SharedMeetingStopWaiting: View {
    @ObservedObject var shared: SharedMeetingController
    @State private var confirming = false

    var body: some View {
        if shared.canStopWaiting {
            Button("Stop waiting", role: .destructive) { confirming = true }
                .accessibilityIdentifier("shared-stop-waiting")
                .confirmationDialog(
                    "Stop waiting to finish sharing?",
                    isPresented: $confirming,
                    titleVisibility: .visible
                ) {
                    Button("Stop waiting", role: .destructive) { shared.stopWaiting() }
                } message: {
                    Text("This iPhone stops sharing this meeting, so transcripts still missing won’t arrive. Your own recording, and transcripts you already got, stay.")
                }
        }
    }
}

/// Host: "Invite people in the room" while recording, then the code, the
/// approvals and the people in the meeting.
struct SharedMeetingHostSheet: View {
    @EnvironmentObject private var library: MeetingLibrary
    @ObservedObject var shared: SharedMeetingController
    let meetingID: String
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var sensitive = false
    @State private var confirmingEnd = false

    var body: some View {
        NavigationStack {
            List {
                switch shared.phase {
                case .idle where library.voiceProfile == nil, .failed where library.voiceProfile == nil,
                     .over where library.voiceProfile == nil, .finished where library.voiceProfile == nil:
                    SharedMeetingNeedsVoice(whileRecording: true)
                case .idle, .failed, .over, .finished:
                    start
                case .hosting:
                    ForEach(shared.approvals) { approval($0) }
                    SharedMeetingNoticeLine(shared: shared)
                    SharedMeetingPeopleSection(shared: shared)
                    code
                    Section {
                        Button("End for everyone", role: .destructive) { confirmingEnd = true }
                            .accessibilityIdentifier("shared-end-for-everyone")
                    } footer: {
                        Text("Stops sharing for everyone now. Transcripts already shared stay with the people who got them.")
                    }
                default:
                    Section { SharedMeetingBanner(shared: shared) }
                }
            }
            .navigationTitle("Share this meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .confirmationDialog("End this meeting for everyone?", isPresented: $confirmingEnd, titleVisibility: .visible) {
                Button("End for everyone", role: .destructive) { shared.endForEveryone(); dismiss() }
            } message: {
                Text("Nobody gets anything further. Your own recording stays, and so do transcripts already shared.")
            }
            .onAppear {
                if name.isEmpty, library.settings.ownerLabel != "Me" { name = library.settings.ownerLabel }
            }
        }
    }

    @ViewBuilder
    private var start: some View {
        Section {
            TextField("Your name", text: $name)
                .textInputAutocapitalization(.words)
                .accessibilityIdentifier("shared-host-name")
            Toggle("Sensitive meeting", isOn: Binding(
                get: { sensitive || markedHere },
                set: { sensitive = $0 }
            ))
                .disabled(markedHere)
                .accessibilityIdentifier("shared-sensitive")
            Button("Show the join code") { begin() }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("shared-show-code")
        } footer: {
            Text((markedHere ? "You marked this meeting sensitive, so it's shared as Sensitive. " : "")
                 + "People in the room record this meeting on their own iPhones. You let each of them in. Once each of you stops, your transcripts (words and timings, never audio) go to everyone over the local network. Nothing from your board is shared. Sensitive asks everyone’s Agenda to keep the meeting’s review on their own board; it can’t stop someone ignoring that.")
        }
        if case .failed(let message) = shared.phase {
            Section { Text(message).foregroundStyle(AgendaPalette.flagged) }
        }
    }

    @ViewBuilder
    private var code: some View {
        if let invite = shared.invite {
            Section {
                if let image = Self.qrImage(invite.encoded) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 240)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Join code")
                        .accessibilityIdentifier("shared-qr")
                }
                Button("Stop showing the code") { shared.closeCode() }
                    .accessibilityIdentifier("shared-close-code")
            } footer: {
                Text("On their iPhone: Agenda › Meetings › Join someone’s meeting, then scan this. Each person can use it once, for 15 minutes; up to six people in all.")
            }
            #if DEBUG
            Section("Code as text (simulator)") {
                Text(invite.encoded).font(.caption2.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("shared-code-text")
                Button("Copy") { UIPasteboard.general.string = invite.encoded }
            }
            #endif
        } else if !shared.isFull {
            Section {
                Button("Invite someone else") { shared.showCode() }
                    .accessibilityIdentifier("shared-invite-more")
            }
        } else {
            Section { Text("Six people is the most a shared meeting can have.").foregroundStyle(AgendaPalette.muted) }
        }
    }

    private func approval(_ approval: SharedMeetingController.Approval) -> some View {
        Section {
            Text("\(approval.name) wants to join").font(.headline)
            LabeledContent("Their code") { Text(approval.fingerprint).font(.body.monospaced()) }
                .accessibilityIdentifier("shared-guest-fingerprint")
            if approval.raisesSensitivity {
                Label("They asked for a Sensitive meeting. Letting them in marks it Sensitive for everyone.",
                      systemImage: "lock.shield")
                    .font(.footnote)
            }
            Button("Share the whole meeting") { shared.approve(approval.id) }
                .accessibilityIdentifier("shared-approve")
            Button("Only from now") { shared.approve(approval.id, onlyFromNow: true) }
                .accessibilityIdentifier("shared-approve-from-now")
            Button("Don’t let them join", role: .destructive) { shared.decline(approval.id) }
                .accessibilityIdentifier("shared-decline")
        } footer: {
            Text("Check that their screen shows the same code under “Your code”. If it doesn’t, someone else scanned it: don’t let them join. “Share the whole meeting” gives them everything said so far too; “Only from now” starts their copy here.")
        }
    }

    /// Marked sensitive on this iPhone (Labs: Sensitive meetings): shared
    /// as Sensitive, so the others' Agendas keep it on their boards too.
    private var markedHere: Bool { library.meeting(meetingID)?.sensitive == true }

    private func begin() {
        guard let sessionID = library.meeting(meetingID)?.sessionID else { return }
        shared.startHosting(localMeetingID: meetingID, sessionID: sessionID,
                            name: name.trimmingCharacters(in: .whitespaces),
                            sensitivity: sensitive || markedHere ? .sensitive : .normal)
    }

    static func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Guest: who's in the meeting, and stopping sharing.
struct SharedMeetingGuestSheet: View {
    @ObservedObject var shared: SharedMeetingController
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    SharedMeetingBanner(shared: shared)
                    SharedMeetingNoticeLine(shared: shared)
                }
                SharedMeetingPeopleSection(shared: shared)
                if [.joined, .waitingToSwap].contains(shared.phase) {
                    Section {
                        Button("Stop sharing", role: .destructive) { confirming = true }
                            .accessibilityIdentifier("shared-stop-sharing")
                    } footer: {
                        Text("Nothing more goes to or comes from the others. Transcripts already shared stay with the people who got them.")
                    }
                }
            }
            .navigationTitle("Shared meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .confirmationDialog("Stop sharing this meeting?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Stop sharing", role: .destructive) { shared.stopSharing(); dismiss() }
            }
        }
    }
}

/// Guest: scan (or paste) the host's code, then agree.
struct SharedMeetingJoinSheet: View {
    @EnvironmentObject private var library: MeetingLibrary
    @Environment(\.dismiss) private var dismiss
    /// Starts recording and joins (`MeetingsHomeView`).
    let onAgree: (SharedMeetingInvite, String, SharedMeetingSensitivity) -> Void
    @State private var code = ""
    @State private var invite: SharedMeetingInvite?
    @State private var problem: String?
    @State private var name = ""
    @State private var sensitive: Bool
    @State private var scanning = false

    /// `askSensitive`: the meeting is marked Sensitive on the New meeting
    /// screen (Labs: Sensitive meetings), so joining asks for it.
    init(askSensitive: Bool = false,
         onAgree: @escaping (SharedMeetingInvite, String, SharedMeetingSensitivity) -> Void) {
        self.onAgree = onAgree
        _sensitive = State(initialValue: askSensitive)
    }

    var body: some View {
        NavigationStack {
            List {
                if library.voiceProfile == nil {
                    SharedMeetingNeedsVoice(whileRecording: false)
                } else if let invite {
                    consent(invite)
                } else {
                    Section {
                        if DataScannerViewController.isSupported {
                            Button {
                                scanning = true
                            } label: {
                                Label("Scan their code", systemImage: "qrcode.viewfinder")
                            }
                        }
                        TextField("Or paste the code", text: $code, axis: .vertical)
                            .font(.caption.monospaced())
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("shared-code-field")
                        Button("Use this code") { read(code) }
                            .disabled(code.isEmpty)
                            .accessibilityIdentifier("shared-use-code")
                    } footer: {
                        Text("The person hosting the meeting shows a code on their iPhone (Share this meeting, while recording).")
                    }
                    if let problem {
                        Section { Text(problem).foregroundStyle(AgendaPalette.flagged) }
                    }
                }
            }
            .navigationTitle("Join someone’s meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .sheet(isPresented: $scanning) {
                SharedMeetingScanner { text in
                    scanning = false
                    read(text)
                }
                .ignoresSafeArea()
            }
            .onAppear {
                if name.isEmpty, library.settings.ownerLabel != "Me" { name = library.settings.ownerLabel }
            }
        }
    }

    @ViewBuilder
    private func consent(_ invite: SharedMeetingInvite) -> some View {
        Section {
            Text("Join \(invite.hostName)’s meeting?").font(.headline)
            Label("This iPhone records and transcribes the meeting, as usual.", systemImage: "mic")
            Label("When you stop, your transcript (words and timings) goes to everyone \(invite.hostName) lets into this meeting, including people who join later, and theirs come to you, over the local network, encrypted.", systemImage: "arrow.left.arrow.right")
            Label("Audio never leaves this iPhone. Nothing from your board is shared.", systemImage: "lock")
            Label("The others can keep what you share. Only join if you’re fine with that.", systemImage: "person.2")
            if invite.sensitivity == .sensitive {
                Label("\(invite.hostName) marked this meeting Sensitive: everyone’s Agenda keeps its review on their own board. It can’t stop someone ignoring that.", systemImage: "lock.shield")
            }
        }
        .font(.subheadline)
        Section {
            TextField("Your name", text: $name)
                .textInputAutocapitalization(.words)
                .submitLabel(.done)
                .accessibilityIdentifier("shared-guest-name")
            LabeledContent("Your code") { Text(library.shared.myFingerprint).font(.body.monospaced()) }
                .accessibilityIdentifier("shared-my-fingerprint")
            if invite.sensitivity == .normal {
                Toggle("Ask for a Sensitive meeting", isOn: $sensitive)
                    .accessibilityIdentifier("shared-guest-sensitive")
            }
        } footer: {
            Text("\(invite.hostName) will see your name and this code, and checks it before letting you in.\(invite.sensitivity == .normal ? " If you ask for Sensitive and they let you in, it’s Sensitive for everyone." : "")")
        }
        Section {
            Button("Agree and start recording") {
                onAgree(invite, name.trimmingCharacters(in: .whitespaces),
                        sensitive ? .sensitive : invite.sensitivity)
                dismiss()
            }
            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityIdentifier("shared-agree")
            Button("Cancel", role: .cancel) { dismiss() }
        }
    }

    private func read(_ text: String) {
        do {
            invite = try SharedMeetingController.read(code: text)
            problem = nil
        } catch MeetingTrustError.expired {
            problem = "That code has expired. Ask for a new one."
        } catch MeetingTrustError.unsupportedVersion {
            problem = "That code is from an older Agenda. Both of you need the latest version."
        } catch {
            problem = "That isn't an Agenda meeting code."
        }
    }
}

/// D1: hosting or joining needs a voice profile, so the transcript this
/// iPhone shares can name its owner. Shown instead of the host's and the
/// guest's first step until there is one.
struct SharedMeetingNeedsVoice: View {
    /// Recording now: the microphone is busy, so the profile is made after.
    let whileRecording: Bool
    @State private var showingSettings = false

    var body: some View {
        Section {
            Label("First, teach Agenda your voice", systemImage: "person.wave.2")
                .font(.headline)
                .accessibilityIdentifier("shared-needs-voice")
            Text("In a shared meeting, everyone's transcript names the person who sent it by their voice. Without a voice profile, your words could end up under someone else's name, so a profile is needed to host or join. It takes about 30 seconds and stays on this iPhone.")
                .font(.subheadline)
            if whileRecording {
                Text("You can record it in Meetings › Settings once this recording has stopped.")
                    .font(.footnote)
                    .foregroundStyle(AgendaPalette.muted)
            } else {
                Button("Record your voice") { showingSettings = true }
                    .accessibilityIdentifier("shared-record-voice")
            }
        }
        .sheet(isPresented: $showingSettings) { MeetingSettingsView() }
    }
}

/// The camera, looking for a QR code.
struct SharedMeetingScanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
            isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                if case .barcode(let code) = item, let text = code.payloadStringValue,
                   text.hasPrefix(SharedMeetingInvite.prefix), !done {
                    done = true
                    scanner.stopScanning()
                    found(text)
                }
            }
        }
    }
}

/// On the recording screen (switch on): "Invite people in the room", or,
/// once a share is under way, its banner and the latest notice. Tapping
/// the banner opens the host's sheet (to let someone in, see everyone or
/// remove someone) or, for a guest, who's in the meeting.
struct SharedMeetingRecordingControls: View {
    @ObservedObject var shared: SharedMeetingController
    let meetingID: String
    @State private var showingHost = false
    @State private var showingGuest = false

    var body: some View {
        Group {
            if shared.phase != .idle, shared.localMeetingID == meetingID {
                VStack(spacing: 4) {
                    Button {
                        if shared.isHost { showingHost = true } else if shared.isShared { showingGuest = true }
                    } label: { SharedMeetingBanner(shared: shared) }
                        .buttonStyle(.plain)
                    SharedMeetingNoticeLine(shared: shared)
                }
            } else if shared.canStartNew {
                Button {
                    showingHost = true
                } label: {
                    Label("Invite people in the room", systemImage: "person.2.wave.2")
                        .font(.subheadline)
                }
                .foregroundStyle(AgendaPalette.accent)
                .accessibilityIdentifier("shared-invite")
            }
        }
        .sheet(isPresented: $showingHost) {
            SharedMeetingHostSheet(shared: shared, meetingID: meetingID)
        }
        .sheet(isPresented: $showingGuest) {
            SharedMeetingGuestSheet(shared: shared)
        }
        .onChange(of: shared.approvals.count) { old, new in
            if new > old, shared.isHost { showingHost = true }
        }
    }
}
