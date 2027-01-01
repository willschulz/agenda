import AgendaSyncCore
import Foundation

/// One change to a todo's notes made on this phone: a new note, or an
/// existing one rewritten. It travels in a scalar edit's `note_edits`. Its
/// id lets the Mac make it once, however often a later edit carries it
/// again (`sync_recovery.py`, `_with_note_edits`).
struct AgendaNoteEdit: Equatable {
    static let field = "note_edits"

    let id: String
    let ts: String
    let text: String
    /// The note it rewrites, as the phone had it. Nil for a new note.
    let original: AgendaNote?

    init(text: String, original: AgendaNote? = nil, now: Date = Date()) {
        id = UUID().uuidString.lowercased()
        ts = ISO8601DateFormatter().string(from: now)
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.original = original
    }

    var payload: [String: Any] {
        var value: [String: Any] = ["id": id, "ts": ts, "text": text]
        if let original {
            value["original"] = [
                "ts": original.ts as Any? ?? NSNull(),
                "author": original.author as Any? ?? NSNull(),
                "text": original.text,
            ]
        }
        return value
    }

    /// Two edits' note changes as one list, each once, oldest first.
    static func merged(_ earlier: Any?, _ later: Any?) -> [[String: Any]] {
        var seen = Set<String>()
        return [earlier, later]
            .flatMap { $0 as? [[String: Any]] ?? [] }
            .filter { ($0["id"] as? String).map { seen.insert($0).inserted } ?? false }
    }

    /// The notes (newest first) as the Mac will have them. Changes the Mac
    /// has already made, its answer still on the way, show once.
    static func applying(_ value: Any?, to notes: [AgendaNote]) -> [AgendaNote] {
        guard let edits = value as? [[String: Any]] else { return notes }
        var notes = notes
        for edit in edits {
            guard let text = edit["text"] as? String, let ts = edit["ts"] as? String
            else { continue }
            let added = AgendaNote(ts: ts, author: "human", text: text)
            if let raw = edit["original"] as? [String: Any], let was = raw["text"] as? String {
                let original = AgendaNote(
                    ts: raw["ts"] as? String, author: raw["author"] as? String, text: was
                )
                let rewritten = AgendaNote(ts: original.ts, author: original.author, text: text)
                if let index = notes.firstIndex(of: original) {
                    notes[index] = rewritten
                    continue
                }
                if notes.contains(rewritten) { continue }
            }
            if !notes.contains(added) { notes.insert(added, at: 0) }
        }
        return notes
    }
}
