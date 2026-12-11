import SwiftUI

/// Settings › Learn Agenda: one row that opens the chapter map.
struct TutorialSettingsSection: View {
    @ObservedObject private var center = TutorialCenter.shared
    let close: () -> Void

    var body: some View {
        Section {
            NavigationLink {
                TutorialChapterMap(close: close)
            } label: {
                LabeledContent {
                    Text("\(doneCount) of \(center.chapters.count) done")
                        .foregroundStyle(AgendaPalette.muted)
                } label: {
                    Label("Learn Agenda", systemImage: "graduationcap")
                }
            }
            .accessibilityIdentifier("settings-learn-agenda")
            .tutorialAnchor(TutorialAnchorID.settingsLearn)
        } footer: {
            Text("A hands-on tour, chapter by chapter, on your own board.")
        }
    }

    private var doneCount: Int {
        center.chapters.filter { center.completed.contains($0.id) }.count
    }
}

/// The chapters, with what's done, Resume, and Replay for each.
struct TutorialChapterMap: View {
    @ObservedObject private var center = TutorialCenter.shared
    let close: () -> Void

    var body: some View {
        List {
            Section {
                Text(center.content.mapIntro)
                    .font(.subheadline)
                    .foregroundStyle(AgendaPalette.muted)
                if let next = center.nextChapter {
                    Button {
                        launch(next.id)
                    } label: {
                        Label(
                            center.completed.isEmpty ? "Start the tour" : "Resume: \(next.title)",
                            systemImage: "play.fill"
                        )
                        .font(.body.weight(.semibold))
                    }
                    .accessibilityIdentifier("tutorial.map.resume")
                }
            }
            Section("Chapters") {
                ForEach(Array(center.chapters.enumerated()), id: \.element.id) { index, chapter in
                    chapterRow(chapter, number: index + 1)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AgendaPalette.background)
        .navigationTitle(center.content.mapTitle)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("tutorial.map")
    }

    private func chapterRow(_ chapter: TutorialChapter, number: Int) -> some View {
        let done = center.completed.contains(chapter.id)
        return Button {
            launch(chapter.id)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    if done {
                        TutorialSeal(size: 24)
                    } else {
                        Circle()
                            .strokeBorder(AgendaPalette.border, lineWidth: 1.5)
                            .frame(width: 24, height: 24)
                        Text("\(number)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(AgendaPalette.muted)
                    }
                }
                .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AgendaPalette.text)
                    Text(chapter.summary)
                        .font(.caption)
                        .foregroundStyle(AgendaPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Text(done ? "Replay" : "Start")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AgendaPalette.accent)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(chapter.title), \(done ? "done" : "not done yet")")
        .accessibilityIdentifier("tutorial.chapter.\(chapter.id)")
    }

    private func launch(_ id: String) {
        close()
        // Let Settings finish closing first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            TutorialCenter.shared.start(chapterId: id)
        }
    }
}

/// The first-run offer, at the bottom of a board that has arrived. ✕ hides
/// it for good; Settings › Learn Agenda still has every chapter.
struct TutorialOffer: View {
    @ObservedObject private var center = TutorialCenter.shared

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "graduationcap.fill")
                .font(.title3)
                .foregroundStyle(AgendaPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(center.content.offerTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AgendaPalette.text)
                Text(center.content.offerBody)
                    .font(.caption)
                    .foregroundStyle(AgendaPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button {
                center.start()
            } label: {
                Text("Start")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AgendaPalette.background)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(AgendaPalette.accent))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tutorial.offer.start")
            Button {
                withAnimation { center.offerDismissed = true }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(AgendaPalette.muted)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Not now")
            .accessibilityIdentifier("tutorial.offer.dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(AgendaPalette.elevated)
                .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AgendaPalette.accent.opacity(0.4), lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tutorial.offer")
    }
}
