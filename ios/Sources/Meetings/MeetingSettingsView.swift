import AgendaMeetingCore
import AgendaMeetingPipeline
import SwiftUI

struct MeetingSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: MeetingLibrary
    @State private var enrolling = false
    @State private var addSample = false
    @State private var downloading = false
    @State private var downloadError: String?
    @State private var confirmingReset = false
    @AppStorage(SharedMeetingsLab.key) private var sharedMeetingsLab = false
    @AppStorage(SensitiveMeetingsLab.key) private var sensitiveMeetingsLab = false

    static let locales: [(String, String)] = [
        ("en_US", "English (US)"), ("en_GB", "English (UK)"), ("en_AU", "English (Australia)"),
        ("en_IN", "English (India)"), ("de_DE", "German"), ("fr_FR", "French"),
        ("es_ES", "Spanish (Spain)"), ("es_US", "Spanish (US)"), ("it_IT", "Italian"),
        ("pt_BR", "Portuguese (Brazil)"), ("ja_JP", "Japanese"), ("zh_CN", "Chinese (Mandarin)"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Your name in transcripts", text: $library.settings.ownerLabel)
                        .textInputAutocapitalization(.words)
                } header: {
                    Text("You")
                } footer: {
                    Text("How you appear in transcripts, for example your first name.")
                }

                Section {
                    if let profile = library.voiceProfile {
                        LabeledContent("Voice profile", value: "\(profile.sampleCount) sample\(profile.sampleCount == 1 ? "" : "s"), \(Int(profile.speechSeconds)) s of speech")
                        Button("Add another sample") {
                            addSample = true
                            enrolling = true
                        }
                        Button("Start over", role: .destructive) { confirmingReset = true }
                    } else {
                        Button {
                            addSample = false
                            enrolling = true
                        } label: {
                            Label("Record your voice (30 seconds)", systemImage: "person.wave.2")
                        }
                    }
                } header: {
                    Text("Your voice")
                } footer: {
                    Text("A voice profile lets Agenda tell which voice is yours. It's a list of numbers describing your voice, kept only on this iPhone. It improves each time you confirm \"This is me\" in a transcript, and with samples from different rooms.")
                }

                Section {
                    Picker("Language", selection: $library.settings.localeIdentifier) {
                        ForEach(Self.locales, id: \.0) { locale in
                            Text(locale.1).tag(locale.0)
                        }
                    }
                    Picker("Two-person meetings", selection: $library.settings.twoSpeakerRefinement) {
                        Text("Use voice profile when needed").tag(TwoSpeakerRefinement.auto)
                        Text("Always use voice profile").tag(TwoSpeakerRefinement.always)
                        Text("Never").tag(TwoSpeakerRefinement.never)
                    }
                    LabeledContent("Speech recognizer", value: MeetingSpeechTranscriber.usesSpeechAnalyzer ? "SpeechAnalyzer (long-form)" : "Legacy on-device recognizer")
                    HStack {
                        Text("Speaker models")
                        Spacer()
                        if library.speakerModelsInstalled {
                            Text("Installed").foregroundStyle(AgendaPalette.muted)
                        } else if downloading {
                            ProgressView()
                        } else {
                            Button("Download") {
                                Task {
                                    downloading = true
                                    defer { downloading = false }
                                    do {
                                        try await library.prepareSpeakerModels()
                                        downloadError = nil
                                    } catch {
                                        downloadError = error.localizedDescription
                                    }
                                }
                            }
                        }
                    }
                    if let downloadError {
                        Text(downloadError).font(.footnote).foregroundStyle(AgendaPalette.blocker)
                    }
                } header: {
                    Text("Transcription")
                } footer: {
                    Text("Everything runs on this iPhone. The speaker models (about 30 MB) download once from Hugging Face; the speech model comes from Apple. Neither download carries your audio.")
                }

                Section {
                    Toggle("Send automatically when ready", isOn: $library.settings.sendAutomatically)
                    Toggle("Include audio", isOn: $library.settings.sendAudio)
                } header: {
                    Text("Filing on your Mac")
                } footer: {
                    Text("Transcripts travel to Agenda on your Mac through your own private iCloud, and land in the project's meetings folder with a note on the project. Audio is about 14 MB an hour; the Mac removes it from iCloud once it's copied.")
                }

                Section {
                    Toggle("Shared meetings", isOn: $sharedMeetingsLab)
                        .accessibilityIdentifier("labs-shared-meetings")
                        .onChange(of: sharedMeetingsLab) { _, on in
                            if !on { library.shared.turnedOff() }
                        }
                    Text("Record a meeting together with up to five other iPhones in the same room: one of you shows a code, the others scan it, and afterwards everyone gets everyone's transcript (never audio) over the local network, encrypted. Each of you keeps your own copy; nothing from your board is shared.")
                        .font(.footnote)
                        .foregroundStyle(AgendaPalette.muted)
                    if sharedMeetingsLab {
                        // Learn Agenda's chapter for it; starting it closes
                        // Meetings and begins on the board.
                        Button("Show me") { TutorialCenter.shared.start(chapterId: "shared-meetings") }
                            .accessibilityIdentifier("labs-shared-meetings-show-me")
                    }
                    Toggle("Sensitive meetings", isOn: $sensitiveMeetingsLab)
                        .accessibilityIdentifier("labs-sensitive-meetings")
                    Text("Mark a meeting Sensitive, before, during or after recording. The mark goes to your Mac with the transcript, and an agent reviewing the meeting there is told to keep the review on your own board.")
                        .font(.footnote)
                        .foregroundStyle(AgendaPalette.muted)
                    if sensitiveMeetingsLab {
                        Button("Show me") { TutorialCenter.shared.start(chapterId: "sensitive-meetings") }
                            .accessibilityIdentifier("labs-sensitive-meetings-show-me")
                    }
                } header: {
                    Text("Labs")
                } footer: {
                    Text("Experimental. Each iPhone chooses for itself.")
                }
            }
            .navigationTitle("Meeting settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $enrolling) {
                VoiceEnrollmentView(addToExisting: addSample)
            }
            .confirmationDialog("Delete your voice profile?", isPresented: $confirmingReset, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { library.setVoiceProfile(nil) }
            }
        }
    }
}

/// The enrollment clock and Done button; only they redraw as time passes.
private struct EnrollmentProgress: View {
    @ObservedObject var meter: MeetingRecorderMeter
    let finish: () -> Void

    var body: some View {
        Text(MeetingMarkdown.timestamp(meter.elapsed))
            .font(.title.monospacedDigit())
        ProgressView(value: min(1, meter.elapsed / 30))
            .tint(AgendaPalette.running)
        Button(action: finish) {
            Text(meter.elapsed < 15 ? "Keep reading…" : "Done").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(AgendaPalette.accent)
        .disabled(meter.elapsed < 15)
    }
}

/// Records ~30 s of the owner reading a passage and builds the profile.
struct VoiceEnrollmentView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: MeetingLibrary
    @StateObject private var recorder = MeetingRecorder()
    let addToExisting: Bool

    enum Step { case intro, recording, analysing, done, failed(String) }
    @State private var step: Step = .intro
    @State private var url: URL?

    static let passage = """
    When the sunlight strikes raindrops in the air, they act as a prism and form a rainbow. \
    The rainbow is a division of white light into many beautiful colors. These take the shape \
    of a long round arch, with its path high above, and its two ends apparently beyond the horizon. \
    There is, according to legend, a boiling pot of gold at one end. People look, but no one ever finds it. \
    When a man looks for something beyond his reach, his friends say he is looking for the pot of gold at the end of the rainbow.
    """

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                switch step {
                case .intro:
                    Text("Find a quiet spot, hold the phone as you would in a meeting, and read the passage aloud at your normal pace.")
                        .foregroundStyle(AgendaPalette.muted)
                    passageView
                    Button {
                        Task { await begin() }
                    } label: {
                        Label("Start reading", systemImage: "mic.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AgendaPalette.accent)
                case .recording:
                    passageView
                    EnrollmentProgress(meter: recorder.meter) {
                        Task { await finish() }
                    }
                case .analysing:
                    ProgressView("Learning your voice…")
                    if !library.speakerModelsInstalled {
                        Text("Downloading speaker models the first time (about 30 MB).")
                            .font(.footnote)
                            .foregroundStyle(AgendaPalette.muted)
                    }
                case .done:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(AgendaPalette.running)
                    Text("Voice profile saved. New transcripts will label you as \(library.settings.ownerLabel).")
                        .multilineTextAlignment(.center)
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .tint(AgendaPalette.accent)
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 44))
                        .foregroundStyle(AgendaPalette.blocker)
                    Text(message).multilineTextAlignment(.center)
                    Button("Try again") { step = .intro }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Your voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        recorder.stop()
                        dismiss()
                    }
                }
            }
        }
        .interactiveDismissDisabled()
    }

    private var passageView: some View {
        ScrollView {
            Text(Self.passage)
                .font(.system(.title3, design: .serif))
                .lineSpacing(6)
                .foregroundStyle(AgendaPalette.text)
                .padding()
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(AgendaPalette.elevated))
    }

    private func begin() async {
        guard await MeetingRecorder.requestPermission() else {
            step = .failed("Agenda needs microphone access. Turn it on in Settings > Agenda > Microphone.")
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("enrol-\(UUID().uuidString).wav")
        self.url = url
        do {
            try recorder.start(to: url)
            step = .recording
        } catch {
            step = .failed(error.localizedDescription)
        }
    }

    private func finish() async {
        recorder.stop()
        guard let url else { return }
        step = .analysing
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try await library.enroll(from: url, addToExisting: addToExisting)
            step = .done
        } catch {
            step = .failed(error.localizedDescription)
        }
    }
}
