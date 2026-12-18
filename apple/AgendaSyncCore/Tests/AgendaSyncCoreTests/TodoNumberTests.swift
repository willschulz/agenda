import CloudKit
import XCTest
@testable import AgendaSyncCore

/// The todo number (#1234) the Mac sends for display: an optional, additive
/// field. Phones and Macs from before it, and canonicals already in iCloud
/// without it, must keep decoding exactly as before.
final class TodoNumberTests: XCTestCase {
    private func todoJSON(number: String?) -> Data {
        let numberField = number.map { #""number": \#($0),"# } ?? ""
        return Data("""
        {
          "stable_id": "22222222-2222-4222-8222-222222222222",
          \(numberField)
          "project_stable_id": "11111111-1111-4111-8111-111111111111",
          "parent_stable_id": null,
          "text": "Numbered",
          "is_blocker": false,
          "for_later": false,
          "in_progress": false,
          "flagged": false,
          "awaiting_review": false,
          "display_order": 0,
          "completed": false,
          "completed_at": null,
          "notes": [],
          "effort": null,
          "deadline": null,
          "created_at": "2026-08-09T00:00:00+00:00",
          "updated_at": "2026-08-09T00:00:00+00:00"
        }
        """.utf8)
    }

    func testTodoDecodesNumberWhenPresent() throws {
        let todo = try JSONDecoder().decode(
            AgendaTodoRecord.self, from: todoJSON(number: "1234")
        )
        XCTAssertEqual(todo.number, 1234)
    }

    func testTodoWithoutNumberDecodesAsBefore() throws {
        let todo = try JSONDecoder().decode(
            AgendaTodoRecord.self, from: todoJSON(number: nil)
        )
        XCTAssertNil(todo.number)
        XCTAssertEqual(todo.text, "Numbered")
    }

    func testMalformedNumberIsDroppedNotFatal() throws {
        for bad in [#""1234""#, "12.5", "null", "true"] {
            let todo = try JSONDecoder().decode(
                AgendaTodoRecord.self, from: todoJSON(number: bad)
            )
            XCTAssertNil(todo.number, bad)
            XCTAssertEqual(todo.text, "Numbered")
        }
    }

    func testNumberSurvivesThePhonesReencodeOfItsCache() throws {
        // The phone stores each todo re-encoded; the number must survive.
        let todo = try JSONDecoder().decode(
            AgendaTodoRecord.self, from: todoJSON(number: "77")
        )
        let again = try JSONDecoder().decode(
            AgendaTodoRecord.self, from: JSONEncoder().encode(todo)
        )
        XCTAssertEqual(again, todo)
        XCTAssertEqual(again.number, 77)
    }

    func testCanonicalRecordDecodesPayloadWithAndWithoutNumber() throws {
        for number in ["9", nil] {
            let canonical = AgendaCanonicalRecordV2(
                entityKind: .todo,
                stableID: "22222222-2222-4222-8222-222222222222",
                revision: 3,
                payloadJSON: String(decoding: todoJSON(number: number), as: UTF8.self)
            )
            let record = try AgendaCloudRecord.canonical(canonical)
            let decoded = try AgendaCloudRecord.decodeCanonical(record)
            // The record name is revision-keyed and doesn't depend on payload.
            XCTAssertEqual(
                record.recordID.recordName,
                "canonical-todo-22222222-2222-4222-8222-222222222222-r3"
            )
            let todo = try JSONDecoder().decode(
                AgendaTodoRecord.self, from: Data(decoded.payloadJSON.utf8)
            )
            XCTAssertEqual(todo.number, number.flatMap(Int.init))
        }
    }

    func testBoardOrderCarriesTodoNumbersAndOlderSnapshotsOmitThem() throws {
        let snapshot = AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-17T21:00:00+00:00",
            rows: ["top_of_mind": ["project-a"]],
            todoNumbers: ["todo-a": 12, "todo-b": 1234]
        )
        let record = try AgendaCloudRecord.boardOrder(snapshot)
        XCTAssertEqual(try AgendaCloudRecord.decodeBoardOrder(record), snapshot)

        let wire = Data(#"""
        {"schema_version": 2, "generated_at": "2026-12-17T21:00:00+00:00",
         "rows": {"top_of_mind": ["project-a"]},
         "todo_numbers": {"todo-a": 12}}
        """#.utf8)
        XCTAssertEqual(
            try JSONDecoder().decode(AgendaBoardOrderSnapshot.self, from: wire)
                .todoNumbers,
            ["todo-a": 12]
        )

        let legacy = Data(#"""
        {"schema_version": 2, "generated_at": "2026-08-14T03:30:00+00:00",
         "rows": {"top_of_mind": ["project-a"]}}
        """#.utf8)
        XCTAssertNil(
            try JSONDecoder().decode(AgendaBoardOrderSnapshot.self, from: legacy)
                .todoNumbers
        )
    }

    func testBoardOrderRepublishesWhenNumbersChange() {
        let base = AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-17T21:00:00+00:00",
            rows: [:],
            todoNumbers: ["todo-a": 12]
        )
        let same = AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-17T21:05:00+00:00",
            rows: [:],
            todoNumbers: ["todo-a": 12]
        )
        let added = AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-17T21:05:00+00:00",
            rows: [:],
            todoNumbers: ["todo-a": 12, "todo-b": 13]
        )
        XCTAssertTrue(base.hasSameContent(as: same))
        XCTAssertFalse(base.hasSameContent(as: added))
    }
}
