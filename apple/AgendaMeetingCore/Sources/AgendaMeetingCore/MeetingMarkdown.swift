import Foundation

/// Renders a transcript as the Markdown file that lands in the project's
/// meetings folder (and in the iPhone share sheet).
public enum MeetingMarkdown {
    public static func render(
        _ transcript: MeetingTranscript,
        timeZone: TimeZone = .current
    ) -> String {
        var lines: [String] = []
        lines.append("# \(transcript.title)")
        lines.append("")

        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = timeZone
        date.dateFormat = "yyyy-MM-dd HH:mm zzz"
        lines.append("- **When:** \(date.string(from: transcript.startedAt)) · \(durationText(transcript.durationSeconds))")
        if let project = transcript.projectName, !project.isEmpty {
            lines.append("- **Project:** \(project)")
        }
        if !transcript.attendees.isEmpty {
            lines.append("- **Attendees (as entered):** \(transcript.attendees.joined(separator: ", "))")
        }
        if !transcript.speakers.isEmpty {
            let usedKeys = Set(transcript.turns.map(\.speakerKey))
            let speakerText = transcript.speakers
                .filter { $0.speakingSeconds > 0 || usedKeys.contains($0.key) }
                .map { speaker -> String in
                    var parts = ["\(speaker.label) (\(durationText(speaker.speakingSeconds))"]
                    if speaker.isOwner { parts.append("recorder") }
                    if let similarity = speaker.ownerSimilarity, speaker.labelSource == "voice-profile" {
                        parts.append(String(format: "voice match %.2f", similarity))
                    }
                    return parts.joined(separator: ", ") + ")"
                }
                .joined(separator: "; ")
            lines.append("- **Speakers:** \(speakerText)")
        }
        var engine = "\(transcript.engine.transcription), \(transcript.engine.locale)"
        if let diarization = transcript.engine.diarization {
            engine += "; speakers: \(diarization)"
        }
        lines.append("- **Transcribed on device:** \(engine)")
        lines.append("- **Meeting ID:** `\(transcript.meetingID)`")
        if let session = transcript.sessionID {
            // Other devices' recordings of this meeting share it.
            lines.append("- **Recording session:** `\(session)`")
        }
        lines.append("")
        lines.append("> Speaker labels and words are automatic. Names, jargon and numbers may be wrong; check anything you act on against the audio.")
        for warning in transcript.warnings {
            lines.append(">")
            lines.append("> ⚠️ \(warning)")
        }
        lines.append("")

        let notes = transcript.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            lines.append("## Notes")
            lines.append("")
            lines.append(notes)
            lines.append("")
        }

        if !transcript.bookmarks.isEmpty {
            lines.append("## Bookmarks")
            lines.append("")
            for bookmark in transcript.bookmarks.sorted(by: { $0.time < $1.time }) {
                let label = bookmark.label.isEmpty ? "Bookmark" : bookmark.label
                lines.append("- [\(timestamp(bookmark.time))] \(label)")
            }
            lines.append("")
        }

        lines.append("## Transcript")
        lines.append("")
        if transcript.turns.isEmpty {
            lines.append("_No speech was recognized._")
            lines.append("")
        }
        let labels = Dictionary(
            transcript.speakers.map { ($0.key, $0.label) },
            uniquingKeysWith: { first, _ in first }
        )
        let bookmarks = transcript.bookmarks.sorted { $0.time < $1.time }
        var nextBookmark = 0
        for turn in transcript.turns.sorted(by: { $0.start < $1.start }) {
            while nextBookmark < bookmarks.count, bookmarks[nextBookmark].time <= turn.start {
                let bookmark = bookmarks[nextBookmark]
                let label = bookmark.label.isEmpty ? "" : " \(bookmark.label)"
                lines.append("— ★ [\(timestamp(bookmark.time))]\(label) —")
                lines.append("")
                nextBookmark += 1
            }
            let speaker = labels[turn.speakerKey] ?? "Unknown speaker"
            lines.append("**[\(timestamp(turn.start))] \(speaker):** \(turn.text)")
            lines.append("")
        }
        while nextBookmark < bookmarks.count {
            let bookmark = bookmarks[nextBookmark]
            let label = bookmark.label.isEmpty ? "" : " \(bookmark.label)"
            lines.append("— ★ [\(timestamp(bookmark.time))]\(label) —")
            lines.append("")
            nextBookmark += 1
        }
        return lines.joined(separator: "\n")
    }

    /// "1:02:03" or "02:03".
    public static func timestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    /// "42 min", "1 h 5 min", "35 s".
    public static func durationText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }

    /// A filesystem-safe slug from a title: "Weekly sync: Q3!" → "weekly-sync-q3".
    public static func slug(_ title: String, maxLength: Int = 48) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .init(identifier: "en_US_POSIX"))
        var slug = ""
        var lastWasDash = false
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                slug.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !slug.isEmpty {
                slug.append("-")
                lastWasDash = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.count > maxLength {
            slug = String(slug.prefix(maxLength))
            while slug.hasSuffix("-") { slug.removeLast() }
        }
        return slug.isEmpty ? "meeting" : slug
    }
}
