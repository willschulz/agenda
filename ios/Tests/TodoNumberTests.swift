import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

/// The todo's number on the Mac (#1234), shown on the phone for display. It
/// comes in the todo's canonical payload, or, for todos whose canonical in
/// iCloud predates it, from the board order's map of open todos.
@MainActor
final class TodoNumberTests: XCTestCase {
    func testCanonicalPayloadNumberShows() async throws {
        let store = try await seededStore(payloadNumbers: [0: 1201, 1: 1202])
        XCTAssertEqual(number(store, "todo-0"), 1201)
        XCTAssertEqual(number(store, "todo-1"), 1202)
        XCTAssertNil(number(store, "todo-2"), "no number from an older Mac")
    }

    func testBoardOrderMapFillsTodosWithoutOne() async throws {
        let store = try await seededStore(payloadNumbers: [0: 1201])
        store.applyBoardOrder(snapshot(numbers: ["todo-1": 1202, "todo-0": 9999]))
        XCTAssertEqual(number(store, "todo-1"), 1202)
        // The todo's own payload wins.
        XCTAssertEqual(number(store, "todo-0"), 1201)
        XCTAssertNil(number(store, "todo-2"))
    }

    func testOlderBoardOrderWithoutMapShowsNothingExtra() async throws {
        let store = try await seededStore(payloadNumbers: [:])
        store.applyBoardOrder(snapshot(numbers: nil))
        XCTAssertTrue(store.todos.allSatisfy { $0.number == nil })
    }

    func testPendingChangeKeepsTheNumber() async throws {
        let store = try await seededStore(payloadNumbers: [0: 1201])
        _ = try store.makeScalarPatchMutation(
            todoID: "todo-0", fields: ["in_progress": true]
        )
        _ = try store.makeCompletionMutation(todoID: "todo-0", completed: true)
        let shown = try XCTUnwrap(store.todos.first { $0.id == "todo-0" })
        XCTAssertTrue(shown.completed)
        XCTAssertEqual(shown.number, 1201)
    }

    func testCopyLabelMatchesTheMacBoard() {
        var todo = TodoViewValue(
            id: "a", projectID: "p", parentID: nil, text: "Line one\nline two ",
            isBlocker: false, forLater: false, inProgress: false, flagged: false,
            awaitingReview: false, displayOrder: 0, completed: false,
            effort: nil, deadline: nil
        )
        XCTAssertNil(todo.copyLabel)
        todo.number = 42
        XCTAssertEqual(todo.copyLabel, #"Task #42 "Line one line two""#)
    }

    // MARK: Fixtures

    private func number(_ store: MobileAgendaStore, _ id: String) -> Int? {
        store.todos.first { $0.id == id }?.number
    }

    private func seededStore(payloadNumbers: [Int: Int]) async throws -> MobileAgendaStore {
        let store = MobileAgendaStore(inMemory: true)
        var records = [try AgendaCloudRecord.project(project())]
        for index in 0..<3 {
            var value = todoJSON(index)
            if let number = payloadNumbers[index] { value["number"] = number }
            let payload = try JSONSerialization.data(withJSONObject: value)
            records.append(try AgendaCloudRecord.canonical(
                AgendaCanonicalRecordV2(
                    entityKind: .todo,
                    stableID: "todo-\(index)",
                    revision: 1,
                    payloadJSON: String(decoding: payload, as: UTF8.self)
                )
            ))
        }
        await store.applyFetchedCycle(
            AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
        )
        return store
    }

    private func snapshot(numbers: [String: Int]?) -> AgendaBoardOrderSnapshot {
        AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-17T12:00:00Z", rows: [:],
            chainedScalarEdits: true, todoNumbers: numbers
        )
    }

    private func project() throws -> AgendaProjectRecord {
        let value: [String: Any] = [
            "stable_id": "project-0", "name": "Project 0",
            "category": "side_project", "display_order": 0,
            "notes": [], "northstars": [], "archived": false,
            "created_at": "2026-08-09T19:00:00+00:00",
            "updated_at": "2026-08-09T19:00:00+00:00",
        ]
        return try JSONDecoder().decode(
            AgendaProjectRecord.self,
            from: JSONSerialization.data(withJSONObject: value)
        )
    }

    private func todoJSON(_ index: Int) -> [String: Any] {
        [
            "stable_id": "todo-\(index)", "project_stable_id": "project-0",
            "parent_stable_id": NSNull(), "text": "Todo \(index)",
            "is_blocker": false, "for_later": false, "in_progress": false,
            "flagged": false, "awaiting_review": false, "display_order": index,
            "completed": false, "completed_at": NSNull(), "notes": [],
            "effort": NSNull(), "deadline": NSNull(),
            "created_at": "2026-08-09T19:00:00+00:00",
            "updated_at": "2026-08-09T19:00:00+00:00",
        ]
    }
}
