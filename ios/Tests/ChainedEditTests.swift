import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

/// Several changes to one todo before the Mac confirms any (open → in
/// progress → done with the Mac asleep). Each edit carries a rising device
/// sequence and every field still unconfirmed for that todo; the Mac applies
/// them in any order (sync_recovery.own_chain).
@MainActor
final class ChainedEditTests: XCTestCase {
    private let todoID = "todo-0"

    // MARK: Capability

    func testOlderMacKeepsOneChangeAtATime() async throws {
        let store = try await seededStore(chained: false)
        let record = try store.makeScalarPatchMutation(todoID: todoID, fields: start)
        XCTAssertNil(try AgendaCloudRecord.decodeMutation(record).deviceSequence)
        XCTAssertTrue(store.statusLockedTodoIDs.contains(todoID))
    }

    func testCapableMacLetsTheNextChangeThrough() async throws {
        let store = try await seededStore(chained: true)
        let record = try store.makeScalarPatchMutation(todoID: todoID, fields: start)
        XCTAssertEqual(try AgendaCloudRecord.decodeMutation(record).deviceSequence, 1)
        XCTAssertTrue(store.pendingTodoIDs.contains(todoID), "still shows the clock")
        XCTAssertFalse(store.statusLockedTodoIDs.contains(todoID))
    }

    func testCapabilityArrivingUnlocksAlreadyPendingTodos() async throws {
        let store = try await seededStore(chained: false)
        _ = try store.makeScalarPatchMutation(todoID: todoID, fields: start)
        XCTAssertTrue(store.statusLockedTodoIDs.contains(todoID))
        store.applyBoardOrder(snapshot(chained: true, at: "2026-12-13T12:00:00Z"))
        XCTAssertFalse(store.statusLockedTodoIDs.contains(todoID))
    }

    // MARK: Chaining

    func testStartThenCompleteCarriesBothAndRises() async throws {
        let store = try await seededStore(chained: true)
        let first = try mutation(store.makeScalarPatchMutation(todoID: todoID, fields: start))
        let second = try mutation(store.makeCompletionMutation(todoID: todoID, completed: true))

        XCTAssertEqual(first.deviceSequence, 1)
        XCTAssertEqual(second.deviceSequence, 2)
        XCTAssertEqual(first.baseRevision, second.baseRevision)
        XCTAssertEqual(try fields(second), [
            "completed": true, "in_progress": false,
            "flagged": false, "awaiting_review": false,
        ])
        let shown = try XCTUnwrap(store.todos.first { $0.id == todoID })
        XCTAssertTrue(shown.completed)
        XCTAssertFalse(shown.inProgress)
    }

    func testPhoneShowsTheNewestOfManyChanges() async throws {
        let store = try await seededStore(chained: true)
        _ = try store.makeScalarPatchMutation(todoID: todoID, fields: start)
        _ = try store.makeCompletionMutation(todoID: todoID, completed: true)
        _ = try store.makeCompletionMutation(todoID: todoID, completed: false)
        let last = try mutation(
            store.makeScalarPatchMutation(todoID: todoID, fields: ["flagged": true, "effort": 3])
        )
        XCTAssertEqual(last.deviceSequence, 4)
        XCTAssertEqual(try fields(last), [
            "completed": false, "in_progress": false, "flagged": true,
            "awaiting_review": false, "effort": 3,
        ])
        let shown = try XCTUnwrap(store.todos.first { $0.id == todoID })
        XCTAssertFalse(shown.completed)
        XCTAssertFalse(shown.inProgress)
        XCTAssertTrue(shown.flagged)
        XCTAssertEqual(shown.effort, 3)
        XCTAssertEqual(store.pendingMutationCount, 4)
    }

    func testOnlyThatTodosChangesAreCarried() async throws {
        let store = try await seededStore(chained: true)
        _ = try store.makeScalarPatchMutation(todoID: "todo-1", fields: ["flagged": true])
        let other = try mutation(store.makeScalarPatchMutation(todoID: todoID, fields: start))
        XCTAssertEqual(try fields(other), [
            "in_progress": true, "flagged": false, "awaiting_review": false,
        ])
    }

    func testSequenceKeepsRisingAcrossTodos() async throws {
        let store = try await seededStore(chained: true)
        let a = try mutation(store.makeScalarPatchMutation(todoID: "todo-1", fields: start))
        let b = try mutation(store.makeScalarPatchMutation(todoID: todoID, fields: start))
        XCTAssertEqual(a.deviceSequence, 1)
        XCTAssertEqual(b.deviceSequence, 2)
    }

    func testCompletingClearsWorkflowFlagsInTheMerge() {
        let merged = MobileAgendaStore.mergedScalarFields([
            #"{"flagged":true,"in_progress":true}"#,
            #"{"completed":true}"#,
        ])
        XCTAssertEqual(merged["in_progress"] as? Bool, false)
        XCTAssertEqual(merged["flagged"] as? Bool, false)
        XCTAssertEqual(merged["awaiting_review"] as? Bool, false)
    }

    // MARK: The Mac's answers

    func testInOrderAcceptsClearEverything() async throws {
        let store = try await seededStore(chained: true)
        let first = try mutation(store.makeScalarPatchMutation(todoID: todoID, fields: start))
        let second = try mutation(store.makeCompletionMutation(todoID: todoID, completed: true))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(first, .accept, "accepted", revision: 1)),
            try AgendaCloudRecord.result(result(second, .accept, "accepted", revision: 2)),
            try canonical(revision: 2, completed: true),
        ]))
        XCTAssertEqual(store.pendingMutationCount, 0)
        XCTAssertTrue(store.conflicts.isEmpty)
        XCTAssertTrue(try XCTUnwrap(store.todos.first { $0.id == todoID }).completed)
    }

    func testSupersededEarlierEditClearsWithoutConflict() async throws {
        let store = try await seededStore(chained: true)
        let first = try mutation(store.makeScalarPatchMutation(todoID: todoID, fields: start))
        let second = try mutation(store.makeCompletionMutation(todoID: todoID, completed: true))
        // The Mac saw the second first, then skipped the first.
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(second, .accept, "accepted", revision: 1)),
            try AgendaCloudRecord.result(result(first, .idempotent, "superseded", revision: 1)),
            try canonical(revision: 1, completed: true),
        ]))
        XCTAssertEqual(store.pendingMutationCount, 0)
        XCTAssertTrue(store.conflicts.isEmpty)
        let shown = try XCTUnwrap(store.todos.first { $0.id == todoID })
        XCTAssertTrue(shown.completed)
        XCTAssertFalse(shown.inProgress)
    }

    func testPhoneKeepsShowingNewestWhileOnlyTheFirstIsConfirmed() async throws {
        let store = try await seededStore(chained: true)
        let first = try mutation(store.makeScalarPatchMutation(todoID: todoID, fields: start))
        _ = try store.makeCompletionMutation(todoID: todoID, completed: true)
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(first, .accept, "accepted", revision: 1)),
            try canonical(revision: 1, inProgress: true),
        ]))
        XCTAssertEqual(store.pendingMutationCount, 1)
        XCTAssertTrue(try XCTUnwrap(store.todos.first { $0.id == todoID }).completed)
        XCTAssertFalse(store.statusLockedTodoIDs.contains(todoID))
    }

    func testChainedConflictsCollapseToTheNewest() async throws {
        let store = try await seededStore(chained: true)
        let first = try mutation(store.makeScalarPatchMutation(todoID: todoID, fields: start))
        let second = try mutation(store.makeCompletionMutation(todoID: todoID, completed: true))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(first, .conflict, "stale_revision", revision: 1)),
        ]))
        XCTAssertTrue(store.conflicts.isEmpty, "the pending second edit carries it")
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(second, .conflict, "stale_revision", revision: 1)),
        ]))
        XCTAssertEqual(store.conflicts.map(\.mutationID), [second.mutationID])
    }

    // MARK: Still waits

    func testDeleteStillHoldsTheTodo() async throws {
        let store = try await seededStore(chained: true)
        _ = try store.makeDeleteTodoMutation(todoID: todoID)
        XCTAssertTrue(store.statusLockedTodoIDs.contains(todoID))
    }

    func testNewTodoTakesChangesWithoutWaiting() async throws {
        // Its changes wait on the phone until the Mac has added it
        // (HeldEditTests), so the row itself doesn't wait.
        let store = try await seededStore(chained: true)
        let record = try store.makeCreateTodoMutation(projectID: "project-0", text: "New")
        let created = try mutation(record)
        XCTAssertFalse(store.statusLockedTodoIDs.contains(created.entityID))
        XCTAssertTrue(store.pendingTodoIDs.contains(created.entityID))
        XCTAssertTrue(store.holdsEdits(todoID: created.entityID))
    }

    // MARK: Helpers

    private let start: [String: Any] = [
        "in_progress": true, "flagged": false, "awaiting_review": false,
    ]

    private func seededStore(chained: Bool) async throws -> MobileAgendaStore {
        let store = MobileAgendaStore(inMemory: true)
        let records = try (0..<4).map { try AgendaCloudRecord.project(project($0)) }
            + (0..<4).map { try AgendaCloudRecord.todo(todo($0)) }
        await store.applyFetchedCycle(cycle(records))
        store.applyBoardOrder(snapshot(chained: chained, at: "2026-12-13T10:00:00Z"))
        return store
    }

    private func snapshot(chained: Bool, at time: String) -> AgendaBoardOrderSnapshot {
        AgendaBoardOrderSnapshot(
            generatedAt: time, rows: [:],
            chainedScalarEdits: chained ? true : nil
        )
    }

    private func mutation(_ record: CKRecord) throws -> AgendaMutationProposal {
        try AgendaCloudRecord.decodeMutation(record)
    }

    private func fields(_ mutation: AgendaMutationProposal) throws -> [String: AnyHashable] {
        let raw = try XCTUnwrap(mutation.proposedPayload?.data(using: .utf8))
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: raw) as? [String: Any]
        )
        return object.compactMapValues { value -> AnyHashable? in
            if let number = value as? NSNumber,
               CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            return value as? AnyHashable
        }
    }

    private func result(
        _ mutation: AgendaMutationProposal,
        _ outcome: AgendaContractOutcome,
        _ reason: String,
        revision: Int
    ) -> AgendaMutationResultRecord {
        AgendaMutationResultRecord(
            schemaVersion: 2,
            mutationID: mutation.mutationID,
            mutationFingerprint: AgendaSyncContract.fingerprint(mutation: mutation),
            deviceID: mutation.deviceID,
            entityID: mutation.entityID,
            outcome: outcome,
            reason: reason,
            canonicalRevision: revision,
            canonicalStructureRevision: 0
        )
    }

    private func canonical(
        revision: Int,
        completed: Bool = false,
        inProgress: Bool = false
    ) throws -> CKRecord {
        var value = todoJSON(0)
        value["completed"] = completed
        value["in_progress"] = inProgress
        let payload = try JSONSerialization.data(withJSONObject: value)
        return try AgendaCloudRecord.canonical(
            AgendaCanonicalRecordV2(
                entityKind: .todo,
                stableID: todoID,
                revision: revision,
                payloadJSON: String(decoding: payload, as: UTF8.self)
            )
        )
    }

    private func cycle(_ records: [CKRecord]) -> AgendaCloudFetchCycle {
        AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
    }

    private func project(_ index: Int) throws -> AgendaProjectRecord {
        let value: [String: Any] = [
            "stable_id": "project-\(index)", "name": "Project \(index)",
            "category": "side_project", "display_order": index,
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

    private func todo(_ index: Int) throws -> AgendaTodoRecord {
        try JSONDecoder().decode(
            AgendaTodoRecord.self,
            from: JSONSerialization.data(withJSONObject: todoJSON(index))
        )
    }
}
