import AgendaMeetingCore
import CoreImage.CIFilterBuiltins
import SwiftUI
import VisionKit

// Screens for shared meetings (Labs): the host's code, the guest's scan and
// consent, and the banner both see while the meeting is shared.

/// "Shared with Avery · transcripts only, never audio": shown on both phones
/// for as long as a meeting is shared, and while it's being set up.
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

    private var who: String { shared.peerName ?? "the other person" }

    private var text: String? {
        switch shared.phase {
        case .idle: return nil
        case .inviting: return "Showing a join code"
        case .approving(let name, _): return "\(name) wants to join"
        case .waitingForHost: return "Waiting for \(who) to let you in"
        case .connected:
            if shared.sentTranscript { return "Sent your transcript to \(who) · waiting for theirs" }
            if shared.receivedTranscript { return "Got \(who)’s transcript · sending yours once it’s ready" }
            switch shared.localMeeting?.phase {
            case .recording, nil: return "Recording, shared with \(who) · transcripts only, never audio"
            case .failed: return "Shared with \(who) · this recording couldn’t be transcribed, so there’s nothing to send yet"
            default: return "Shared with \(who) · swapping transcripts once this one is ready"
            }
        case .waitingToSwap:
            if shared.sentTranscript && !shared.receivedTranscript {
                return "Waiting for \(who)’s transcript: open Agenda near them"
            }
            return "Waiting to swap with \(who): open Agenda near them"
        case .finished: return "Transcripts swapped with \(who)"
        case .failed(let message): return message
        }
    }

    private var color: Color {
        switch shared.phase {
        case .failed: return AgendaPalette.flagged
        case .finished: return AgendaPalette.green
        default: return AgendaPalette.blocker
        }
    }
}

/// "Stop waiting", under the banner while a swap waits for the other
/// phone: forgets the pairing on this iPhone (after a confirmation). The
/// person's own recording and transcript stay.
struct SharedMeetingStopWaiting: View {
    @ObservedObject var shared: SharedMeetingController
    @State private var confirming = false

    var body: some View {
        if shared.canStopWaiting {
            Button("Stop waiting", role: .destructive) { confirming = true }
                .accessibilityIdentifier("shared-stop-waiting")
                .confirmationDialog(
                    "Stop waiting to swap with \(who)?",
                    isPresented: $confirming,
                    titleVisibility: .visible
                ) {
                    Button("Stop waiting", role: .destructive) { shared.stopWaiting() }
                } message: {
                    Text("This iPhone forgets the pairing, so the transcripts can’t be swapped later. Your own recording and transcript stay.")
                }
        }
    }

    private var who: String { shared.peerName ?? "the other person" }
}

/// Host: "Invite someone in the room" while recording, then the code and
/// the approval.
struct SharedMeetingHostSheet: View {
    @EnvironmentObject private var library: MeetingLibrary
    @ObservedObject var shared: SharedMeetingController
    let meetingID: String
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        NavigationStack {
            List {
                switch shared.phase {
                case .idle, .failed:
                    Section {
                        TextField("Your name", text: $name)
                            .textInputAutocapitalization(.words)
                            .accessibilityIdentifier("shared-host-name")
                        Button("Show the join code") { start() }
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                            .accessibilityIdentifier("shared-show-code")
                    } footer: {
                        Text("The other person records this meeting on their own iPhone. When you've both stopped, your phones swap transcripts (words and timings, never audio) over the local network, and each of you gets both. Nothing from your board is shared.")
                    }
                    if case .failed(let message) = shared.phase {
                        Section { Text(message).foregroundStyle(AgendaPalette.flagged) }
                    }
                case .inviting:
                    Section {
                        if let invite = shared.invite, let image = Self.qrImage(invite.encoded) {
                            Image(uiImage: image)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 260)
                                .frame(maxWidth: .infinity)
                                .accessibilityLabel("Join code")
                                .accessibilityIdentifier("shared-qr")
                        }
                    } footer: {
                        Text("On their iPhone: Agenda › Meetings › Join someone’s meeting, then scan this. The code works once, for 15 minutes.")
                    }
                    #if DEBUG
                    if let invite = shared.invite {
                        Section("Code as text (simulator)") {
                            Text(invite.encoded).font(.caption2.monospaced()).textSelection(.enabled)
                                .accessibilityIdentifier("shared-code-text")
                            Button("Copy") { UIPasteboard.general.string = invite.encoded }
                        }
                    }
                    #endif
                case .approving(let guestName, let fingerprint):
                    Section {
                        Text("\(guestName) wants to join").font(.headline)
                        LabeledContent("Their code") { Text(fingerprint).font(.body.monospaced()) }
                            .accessibilityIdentifier("shared-guest-fingerprint")
                        Button("Let them join") { shared.approve(); dismiss() }
                            .accessibilityIdentifier("shared-approve")
                        Button("Don’t let them join", role: .destructive) { shared.decline() }
                    } footer: {
                        Text("Check that their screen shows the same code under “Your code”. If it doesn’t, someone else scanned it: don’t let them join.")
                    }
                default:
                    Section {
                        SharedMeetingBanner(shared: shared)
                    }
                }
            }
            .navigationTitle("Share this meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(shared.phase == .inviting ? "Stop sharing" : "Close") {
                        if shared.phase == .inviting { shared.end() }
                        dismiss()
                    }
                }
            }
            .onAppear {
                if name.isEmpty, library.settings.ownerLabel != "Me" { name = library.settings.ownerLabel }
            }
        }
    }

    private func start() {
        guard let sessionID = library.meeting(meetingID)?.sessionID else { return }
        shared.startHosting(localMeetingID: meetingID, sessionID: sessionID,
                            name: name.trimmingCharacters(in: .whitespaces))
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

/// Guest: scan (or paste) the host's code, then agree.
struct SharedMeetingJoinSheet: View {
    @EnvironmentObject private var library: MeetingLibrary
    @Environment(\.dismiss) private var dismiss
    /// Starts recording and joins (`MeetingsHomeView`).
    let onAgree: (SharedMeetingInvite, String) -> Void
    @State private var code = ""
    @State private var invite: SharedMeetingInvite?
    @State private var problem: String?
    @State private var name = ""
    @State private var scanning = false

    var body: some View {
        NavigationStack {
            List {
                if let invite {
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
            Label("When you've both stopped, your transcript (words and timings) goes to \(invite.hostName), and theirs comes to you, over the local network, encrypted.", systemImage: "arrow.left.arrow.right")
            Label("Audio never leaves this iPhone. Nothing from your board is shared.", systemImage: "lock")
            Label("\(invite.hostName) can keep what you share. Only join if you're fine with that.", systemImage: "person.2")
        }
        .font(.subheadline)
        Section {
            TextField("Your name", text: $name)
                .textInputAutocapitalization(.words)
                .submitLabel(.done)
                .accessibilityIdentifier("shared-guest-name")
            LabeledContent("Your code") { Text(library.shared.myFingerprint).font(.body.monospaced()) }
                .accessibilityIdentifier("shared-my-fingerprint")
        } footer: {
            Text("\(invite.hostName) will see your name and this code, and checks it before letting you in.")
        }
        Section {
            Button("Agree and start recording") {
                onAgree(invite, name.trimmingCharacters(in: .whitespaces))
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
        } catch {
            problem = "That isn't an Agenda meeting code."
        }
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

/// On the recording screen (switch on): "Invite someone in the room", or,
/// once a share is under way, its banner. Tapping the banner reopens the
/// host's sheet (to approve someone).
struct SharedMeetingRecordingControls: View {
    @ObservedObject var shared: SharedMeetingController
    let meetingID: String
    @State private var showingHost = false

    var body: some View {
        Group {
            if shared.phase != .idle, shared.localMeetingID == meetingID {
                Button { showingHost = isHost } label: { SharedMeetingBanner(shared: shared) }
                    .buttonStyle(.plain)
            } else if shared.canStartNew {
                Button {
                    showingHost = true
                } label: {
                    Label("Invite someone in the room", systemImage: "person.2.wave.2")
                        .font(.subheadline)
                }
                .foregroundStyle(AgendaPalette.accent)
                .accessibilityIdentifier("shared-invite")
            }
        }
        .sheet(isPresented: $showingHost) {
            SharedMeetingHostSheet(shared: shared, meetingID: meetingID)
        }
        .onChange(of: shared.phase) { _, phase in
            if case .approving = phase { showingHost = true }
        }
    }

    private var isHost: Bool {
        switch shared.phase {
        case .inviting, .approving: return true
        default: return false
        }
    }
}
