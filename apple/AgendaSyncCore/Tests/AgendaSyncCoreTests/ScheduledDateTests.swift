import CloudKit
import XCTest
@testable import AgendaSyncCore

/// A todo's planned day (the calendar, Labs): an optional, additive field in
/// the todo payload and the board order. Phones and Macs from before it, and
/// canonicals already in iCloud without it, must keep decoding as before, and
/// "absent" must stay distinct from "not planned" through the phone's cache.
final class ScheduledDateTests: XCTestCase {
    private func todoJSON(scheduledDate: String?) -> Data {
        let field = scheduledDate.map { #""scheduled_date": \#($0),"# } ?? ""
        return Data("""
        {
          "stable_id": "22222222-2222-4222-8222-222222222222",
          "project_stable_id": "11111111-1111-4111-8111-111111111111",
          "parent_stable_id": null,
          "text": "Planned",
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
          "deadline": "2026-12-24",
          \(field)
          "created_at": "2026-08-09T00:00:00+00:00",
          "updated_at": "2026-08-09T00:00:00+00:00"
        }
        """.utf8)
    }

    private func decode(_ data: Data) throws -> AgendaTodoRecord {
        try JSONDecoder().decode(AgendaTodoRecord.self, from: data)
    }

    func testPlannedDayDecodes() throws {
        let todo = try decode(todoJSON(scheduledDate: #""2026-12-22""#))
        XCTAssertEqual(todo.scheduledDate, .some("2026-12-22"))
        XCTAssertEqual(todo.deadline, "2026-12-24")
    }

    func testNullMeansNotPlanned() throws {
        let todo = try decode(todoJSON(scheduledDate: "null"))
        XCTAssertNotNil(todo.scheduledDate)
        XCTAssertEqual(todo.scheduledDate, .some(nil))
        // The board order's map is never consulted for a todo the Mac says
        // isn't planned.
        XCTAssertNil(todo.scheduledDate ?? "2026-12-22")
    }

    func testAbsentKeyDecodesAsBefore() throws {
        let todo = try decode(todoJSON(scheduledDate: nil))
        XCTAssertNil(todo.scheduledDate as String??)
        XCTAssertEqual(todo.text, "Planned")
        // Absent: the board order's map fills in.
        XCTAssertEqual(todo.scheduledDate ?? "2026-12-22", "2026-12-22")
    }

    func testMalformedDayIsTreatedAsAbsent() throws {
        for bad in ["20261222", "true", "[]", "{}"] {
            let todo = try decode(todoJSON(scheduledDate: bad))
            XCTAssertNil(todo.scheduledDate as String??, bad)
            XCTAssertEqual(todo.text, "Planned")
        }
    }

    func testAllThreeStatesSurviveThePhonesReencode() throws {
        // The phone caches each todo re-encoded (Persistence.upsert).
        for field in [#""2026-12-22""#, "null", nil] {
            let todo = try decode(todoJSON(scheduledDate: field))
            let data = try JSONEncoder().encode(todo)
            let again = try decode(data)
            XCTAssertEqual(again, todo, field ?? "absent")
            XCTAssertEqual(again.scheduledDate, todo.scheduledDate)
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: data) as? [String: Any]
            )
            XCTAssertEqual(object.keys.contains("scheduled_date"), field != nil)
        }
    }

    func testCanonicalPayloadCarriesIt() throws {
        let canonical = AgendaCanonicalRecordV2(
            entityKind: .todo,
            stableID: "22222222-2222-4222-8222-222222222222",
            revision: 4,
            payloadJSON: String(
                decoding: todoJSON(scheduledDate: #""2026-12-22""#), as: UTF8.self
            )
        )
        let decoded = try AgendaCloudRecord.decodeCanonical(
            try AgendaCloudRecord.canonical(canonical)
        )
        XCTAssertEqual(
            try decode(Data(decoded.payloadJSON.utf8)).scheduledDate,
            .some("2026-12-22")
        )
    }

    func testBoardOrderCarriesScheduledDatesAndOlderSnapshotsOmitThem() throws {
        let snapshot = AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-21T21:00:00+00:00",
            rows: ["top_of_mind": ["project-a"]],
            scheduledDates: ["todo-a": "2026-12-22"]
        )
        let record = try AgendaCloudRecord.boardOrder(snapshot)
        XCTAssertEqual(try AgendaCloudRecord.decodeBoardOrder(record), snapshot)

        // What the Mac's API sends, empty map included (it means "this Mac
        // accepts scheduled_date in the phone's edits").
        let wire = Data(#"""
        {"schema_version": 2, "generated_at": "2026-12-21T21:00:00+00:00",
         "rows": {}, "scheduled_dates": {}}
        """#.utf8)
        XCTAssertEqual(
            try JSONDecoder().decode(AgendaBoardOrderSnapshot.self, from: wire)
                .scheduledDates,
            [:]
        )
        let legacy = Data(#"""
        {"schema_version": 2, "generated_at": "2026-08-14T03:30:00+00:00",
         "rows": {"top_of_mind": ["project-a"]}}
        """#.utf8)
        XCTAssertNil(
            try JSONDecoder().decode(AgendaBoardOrderSnapshot.self, from: legacy)
                .scheduledDates
        )
    }

    func testBoardOrderRepublishesWhenDaysChange() {
        func order(_ days: [String: String]?, at time: String) -> AgendaBoardOrderSnapshot {
            AgendaBoardOrderSnapshot(generatedAt: time, rows: [:], scheduledDates: days)
        }
        let base = order(["todo-a": "2026-12-22"], at: "2026-12-21T21:00:00+00:00")
        XCTAssertTrue(base.hasSameContent(as: order(["todo-a": "2026-12-22"], at: "2026-12-21T21:05:00+00:00")))
        XCTAssertFalse(base.hasSameContent(as: order(["todo-a": "2026-12-23"], at: "2026-12-21T21:05:00+00:00")))
        XCTAssertFalse(base.hasSameContent(as: order(nil, at: "2026-12-21T21:05:00+00:00")))
    }
}
