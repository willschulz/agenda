import AgendaSyncCore
import XCTest
@testable import Agenda

/// Notes added and rewritten on the phone.
@MainActor
final class NoteEditTests: XCTestCase {
    private let old = AgendaNote(ts: "2026-12-01T10:00:00+00:00", author: "agent", text: "Old")

    func testShowsAsTheMacWillHaveIt() {
        let added = AgendaNoteEdit(text: " New ")
        let better = AgendaNoteEdit(text: "Better", original: old)
        let notes = AgendaNoteEdit.applying([better.payload, added.payload], to: [old])
        XCTAssertEqual(notes.map(\.text), ["New", "Better"])
        XCTAssertEqual(notes[1].ts, old.ts)
        XCTAssertEqual(notes[1].author, "agent")
        // The Mac has made them and its answer is on the way: still once.
        XCTAssertEqual(AgendaNoteEdit.applying([better.payload, added.payload], to: notes), notes)
    }

    func testKeepsBothWhenTheMacChangedTheNote() {
        let edit = AgendaNoteEdit(text: "Mine", original: old)
        let macs = AgendaNote(ts: old.ts, author: old.author, text: "Mac's")
        XCTAssertEqual(AgendaNoteEdit.applying([edit.payload], to: [macs]).map(\.text), ["Mine", "Mac's"])
    }

    func testALaterEditCarriesEveryNoteOnce() throws {
        let one = AgendaNoteEdit(text: "One"), two = AgendaNoteEdit(text: "Two")
        func payload(_ fields: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        }
        let merged = MobileAgendaStore.mergedScalarFields([
            try payload(["note_edits": [one.payload]]),
            try payload(["note_edits": [one.payload, two.payload]]),
            try payload(["flagged": true]),
        ])
        XCTAssertEqual((merged["note_edits"] as? [[String: Any]])?.compactMap { $0["id"] as? String },
                       [one.id, two.id])
        XCTAssertEqual(merged["flagged"] as? Bool, true)
    }

    func testAddingTwoNotesInARowOnTheBoard() async throws {
        let sync = MobileSyncController(sample: true)
        await sync.seedSample()
        XCTAssertTrue(sync.store.noteEditsSupported)
        let undo = UndoManager()
        sync.undoManager = undo
        let id = try XCTUnwrap(sync.store.todos.first { !$0.completed && $0.notes.isEmpty }?.id)
        for text in ["First", "Second"] {
            sync.updateTodo(todoID: id, fields: ["note_edits": [AgendaNoteEdit(text: text).payload]])
        }
        XCTAssertEqual(sync.store.todos.first { $0.id == id }?.notes.map(\.text), ["Second", "First"])
        XCTAssertFalse(undo.canUndo, "note changes aren't undone by shaking")
    }
}
