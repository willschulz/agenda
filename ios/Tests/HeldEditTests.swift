import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

/// A todo added on the phone, or brought back with shake to undo, takes
/// changes at once (start, complete, flag, edit). They show immediately and
/// wait on the phone until the Mac has the todo, then go out as one scalar
/// edit against the revision the Mac confirmed: sent earlier, the edit could
/// reach the Mac before the create or resurrect and be refused.
@MainActor
final class HeldEditTests: XCTestCase {
    private let deletedAt = "2026-12-13T20:00:00+00:00"

    // MARK: A new todo

    func testNewTodoStartsAndCompletesWithoutWaiting() async throws {
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: "project-0", text: "New"))
        let id = create.entityID
        XCTAssertFalse(store.statusLockedTodoIDs.contains(id), "no waiting message")
        XCTAssertTrue(store.holdsEdits(todoID: id))

        try store.holdEdit(todoID: id, fields: start)
        XCTAssertTrue(try shown(store, id).inProgress)
        try store.holdEdit(todoID: id, fields: ["completed": true])
        let done = try shown(store, id)
        XCTAssertTrue(done.completed)
        XCTAssertFalse(done.inProgress)
        XCTAssertTrue(store.pendingTodoIDs.contains(id), "the clock shows")
        XCTAssertFalse(store.statusLockedTodoIDs.contains(id))

        // Nothing goes out before the Mac has added it.
        XCTAssertTrue(store.releaseHeldEdits().isEmpty)
        XCTAssertEqual(store.pendingMutationCount, 1, "just the create")

        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(create, revision: 0)),
            try canonical(id, text: "New", revision: 0),
        ]))
        XCTAssertEqual(store.pendingMutationCount, 0)
        XCTAssertTrue(try shown(store, id).completed, "still shown done after the create lands")

        let released = try store.releaseHeldEdits().map(mutation)
        XCTAssertEqual(released.count, 1, "one merged edit")
        let edit = try XCTUnwrap(released.first)
        XCTAssertEqual(edit.operation, .scalarEdit)
        XCTAssertEqual(edit.entityID, id)
        XCTAssertEqual(edit.baseRevision, 0)
        XCTAssertNotNil(edit.deviceSequence)
        XCTAssertEqual(try fields(edit), [
            "completed": true, "in_progress": false, "flagged": false, "awaiting_review": false,
        ])
        XCTAssertTrue(store.heldEdits().isEmpty)
        XCTAssertFalse(store.holdsEdits(todoID: id))
        XCTAssertTrue(store.releaseHeldEdits().isEmpty, "sent once")

        // The Mac applies it.
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(edit, revision: 1)),
            try canonical(id, text: "New", revision: 1, completed: true),
        ]))
        XCTAssertEqual(store.pendingMutationCount, 0)
        XCTAssertTrue(store.pendingTodoIDs.isEmpty)
        XCTAssertTrue(try shown(store, id).completed)
        XCTAssertTrue(store.conflicts.isEmpty)
        dump("create-start-complete", [create, edit])
    }

    func testTextAndDetailsOfANewTodoAreHeldToo() async throws {
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: "project-0", text: "New"))
        let id = create.entityID
        try store.holdEdit(todoID: id, fields: ["text": "  Renamed  "])
        try store.holdEdit(todoID: id, fields: ["flagged": true, "effort": 3, "deadline": "2026-12-20"])
        let todo = try shown(store, id)
        XCTAssertEqual(todo.text, "Renamed")
        XCTAssertTrue(todo.flagged)
        XCTAssertEqual(todo.effort, 3)
        XCTAssertEqual(todo.deadline, "2026-12-20")

        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(create, revision: 0)),
            try canonical(id, text: "New", revision: 0),
        ]))
        let edit = try XCTUnwrap(store.releaseHeldEdits().map(mutation).first)
        XCTAssertEqual(try fields(edit), [
            "text": "Renamed", "flagged": true, "effort": 3, "deadline": "2026-12-20",
        ])
    }

    func testAChangeAfterTheReleaseChainsOnIt() async throws {
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: "project-0", text: "New"))
        let id = create.entityID
        try store.holdEdit(todoID: id, fields: start)
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(create, revision: 0)),
            try canonical(id, text: "New", revision: 0),
        ]))
        let released = try XCTUnwrap(store.releaseHeldEdits().map(mutation).first)
        XCTAssertFalse(store.holdsEdits(todoID: id), "the Mac has it: changes go straight out")
        let next = try mutation(store.makeCompletionMutation(todoID: id, completed: true))
        XCTAssertEqual(next.baseRevision, 0)
        XCTAssertGreaterThan(next.deviceSequence ?? 0, released.deviceSequence ?? .max)
        XCTAssertEqual(try fields(next), [
            "completed": true, "in_progress": false, "flagged": false, "awaiting_review": false,
        ])
        dump("create-start-then-complete-after-release", [create, released, next])
    }

    func testARefusedCreateDropsTheHeldChangesAndSaysSo() async throws {
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: "project-0", text: "New"))
        let id = create.entityID
        try store.holdEdit(todoID: id, fields: start)
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(
                result(create, revision: -1, outcome: .conflict, reason: "invalid_payload")
            ),
        ]))
        XCTAssertTrue(store.releaseHeldEdits().isEmpty)
        XCTAssertTrue(store.heldEdits().isEmpty)
        XCTAssertTrue(
            store.lastError?.contains("Your Mac couldn't add “New”") == true, store.lastError ?? ""
        )
        XCTAssertFalse(store.todos.contains { $0.id == id })
        XCTAssertFalse(store.pendingTodoIDs.contains(id))
    }

    // MARK: A todo brought back with shake to undo

    func testRestoredTodoAndSubItemTakeChangesAtOnce() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        try store.requestRestore(todoID: "root")
        XCTAssertFalse(store.statusLockedTodoIDs.contains("root"))
        XCTAssertFalse(store.statusLockedTodoIDs.contains("child"))
        XCTAssertTrue(store.holdsEdits(todoID: "root"))
        XCTAssertTrue(store.holdsEdits(todoID: "child"))

        try store.holdEdit(todoID: "root", fields: start)
        try store.holdEdit(todoID: "child", fields: ["completed": true])
        XCTAssertTrue(try shown(store, "root").inProgress)
        XCTAssertTrue(try shown(store, "child").completed)
        XCTAssertTrue(store.releaseHeldEdits().isEmpty, "the delete hasn't reached the Mac")

        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(delete, revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("root", revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("child", parent: "root", revision: 2)),
        ]))
        XCTAssertTrue(try shown(store, "root").inProgress, "still shown with the change")
        let rootBack = try XCTUnwrap(store.advanceRestores().map(mutation).first)
        XCTAssertTrue(store.releaseHeldEdits().isEmpty, "not back on the Mac yet")

        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(rootBack, revision: 5)),
            try canonical("root", text: "Root", revision: 5),
        ]))
        let childBack = try XCTUnwrap(store.advanceRestores().map(mutation).first)
        XCTAssertEqual(childBack.entityID, "child")
        // The root is back: its change goes now; the sub-item's waits.
        let rootEdit = try XCTUnwrap(store.releaseHeldEdits().map(mutation).first)
        XCTAssertEqual(rootEdit.entityID, "root")
        XCTAssertEqual(rootEdit.baseRevision, 5)
        XCTAssertEqual(try fields(rootEdit), start)
        XCTAssertEqual(store.heldEdits().map(\.todoID), ["child"])
        XCTAssertFalse(store.holdsEdits(todoID: "root"))
        XCTAssertTrue(store.holdsEdits(todoID: "child"))

        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(childBack, revision: 3)),
            try canonical("child", text: "Child", parent: "root", revision: 3),
        ]))
        XCTAssertTrue(store.advanceRestores().isEmpty)
        let childEdit = try XCTUnwrap(store.releaseHeldEdits().map(mutation).first)
        XCTAssertEqual(childEdit.entityID, "child")
        XCTAssertEqual(childEdit.baseRevision, 3)
        XCTAssertEqual(try fields(childEdit), [
            "completed": true, "in_progress": false, "flagged": false, "awaiting_review": false,
        ])
        XCTAssertTrue(store.heldEdits().isEmpty)
        XCTAssertTrue(store.restoreIntents().isEmpty)
        XCTAssertTrue(try shown(store, "root").inProgress)
        XCTAssertTrue(try shown(store, "child").completed)
        XCTAssertTrue(store.statusLockedTodoIDs.isEmpty)
        dump("restore-root-child", [delete, rootBack, childBack, rootEdit, childEdit])
    }

    func testRestoreAfterTheMacDeletedHoldsUntilItIsBack() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(delete, revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("root", revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("child", parent: "root", revision: 2)),
        ]))
        try store.requestRestore(todoID: "root")
        try store.holdEdit(todoID: "root", fields: start)
        XCTAssertTrue(try shown(store, "root").inProgress)
        let back = try XCTUnwrap(store.advanceRestores().map(mutation).first)
        XCTAssertTrue(store.releaseHeldEdits().isEmpty)
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(back, revision: 5)),
            try canonical("root", text: "Root", revision: 5),
        ]))
        let edit = try XCTUnwrap(store.releaseHeldEdits().map(mutation).first)
        XCTAssertEqual(edit.baseRevision, 5)
    }

    func testARefusedDeleteReleasesTheHeldChangeAgainstTheLiveTodo() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        try store.requestRestore(todoID: "root")
        try store.holdEdit(todoID: "root", fields: ["flagged": true])
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(
                result(delete, revision: 3, outcome: .conflict, reason: "stale_revision")
            ),
        ]))
        XCTAssertTrue(store.advanceRestores().isEmpty)
        let edit = try XCTUnwrap(store.releaseHeldEdits().map(mutation).first)
        XCTAssertEqual(edit.baseRevision, 3)
        XCTAssertEqual(try fields(edit), ["flagged": true])
        XCTAssertTrue(try shown(store, "root").flagged)
    }

    func testARefusedResurrectDropsTheHeldChangesAndSaysSo() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        try store.requestRestore(todoID: "root")
        try store.holdEdit(todoID: "root", fields: start)
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(delete, revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("root", revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("child", parent: "root", revision: 2)),
        ]))
        let sent = try XCTUnwrap(store.advanceRestores().map(mutation).first)
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(
                result(sent, revision: 4, outcome: .conflict, reason: "resurrection_failed")
            ),
        ]))
        XCTAssertTrue(store.advanceRestores().isEmpty)
        XCTAssertTrue(store.releaseHeldEdits().isEmpty)
        XCTAssertTrue(store.heldEdits().isEmpty)
        XCTAssertTrue(
            store.lastError?.contains("weren't kept") == true, store.lastError ?? ""
        )
        XCTAssertFalse(store.todos.contains { $0.id == "root" })
    }

    func testRedoingTheDeleteDropsTheHeldChanges() async throws {
        let store = try await seededStore()
        _ = try store.makeDeleteTodoMutation(todoID: "root")
        try store.requestRestore(todoID: "root")
        try store.holdEdit(todoID: "root", fields: start)
        XCTAssertTrue(store.cancelRestore(todoID: "root"))
        XCTAssertTrue(store.heldEdits().isEmpty)
        XCTAssertFalse(store.todos.contains { $0.id == "root" })
        XCTAssertNil(store.lastError)
    }

    func testALiveTodoIsNeverHeld() async throws {
        let store = try await seededStore()
        XCTAssertFalse(store.holdsEdits(todoID: "other"))
        XCTAssertFalse(store.holdsEdits(todoID: "root"))
    }

    // MARK: Relaunch

    func testHeldChangesSurviveARelaunch() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("held-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("offline.store")

        var create: AgendaMutationProposal!
        do {
            let store = MobileAgendaStore(storeURL: url)
            try await seed(store)
            create = try mutation(store.makeCreateTodoMutation(projectID: "project-0", text: "New"))
            try store.holdEdit(todoID: create.entityID, fields: start)
            try store.holdEdit(todoID: create.entityID, fields: ["completed": true])
        }

        let reopened = MobileAgendaStore(storeURL: url)
        let id = create.entityID
        XCTAssertTrue(try shown(reopened, id).completed, "shown as left")
        XCTAssertTrue(reopened.pendingTodoIDs.contains(id))
        XCTAssertFalse(reopened.statusLockedTodoIDs.contains(id))
        XCTAssertEqual(reopened.heldEdits().map(\.todoID), [id])
        XCTAssertTrue(reopened.releaseHeldEdits().isEmpty)

        await reopened.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(create, revision: 0)),
            try canonical(id, text: "New", revision: 0),
        ]))
        let edit = try XCTUnwrap(reopened.releaseHeldEdits().map(mutation).first)
        XCTAssertEqual(edit.baseRevision, 0)
        XCTAssertEqual(try fields(edit), [
            "completed": true, "in_progress": false, "flagged": false, "awaiting_review": false,
        ])
    }

    // MARK: An older Mac

    func testOlderMacStillWaitsForTheNewTodo() async throws {
        let store = try await seededStore(chained: false)
        let create = try mutation(store.makeCreateTodoMutation(projectID: "project-0", text: "New"))
        XCTAssertTrue(store.statusLockedTodoIDs.contains(create.entityID))
        _ = try store.makeDeleteTodoMutation(todoID: "root")
        try store.requestRestore(todoID: "root")
        XCTAssertTrue(store.statusLockedTodoIDs.contains("root"))
    }

    func testOlderMacGetsAnUnsequencedEdit() async throws {
        // A change held while the Mac could chain, released after it
        // went back to an older build: a plain edit, as that Mac expects.
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: "project-0", text: "New"))
        try store.holdEdit(todoID: create.entityID, fields: start)
        store.applyBoardOrder(snapshot(chained: false, at: "2026-12-13T12:00:00Z"))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(create, revision: 0)),
            try canonical(create.entityID, text: "New", revision: 0),
        ]))
        let edit = try XCTUnwrap(store.releaseHeldEdits().map(mutation).first)
        XCTAssertNil(edit.deviceSequence)
        XCTAssertEqual(edit.baseRevision, 0)
        XCTAssertTrue(store.statusLockedTodoIDs.contains(create.entityID), "one at a time again")
    }

    // MARK: Helpers

    private let start: [String: AnyHashable] = [
        "in_progress": true, "flagged": false, "awaiting_review": false,
    ]

    /// "root" (revision 3) with sub-item "child" (revision 1), and "other".
    private func seededStore(chained: Bool = true) async throws -> MobileAgendaStore {
        let store = MobileAgendaStore(inMemory: true)
        try await seed(store, chained: chained)
        return store
    }

    private func seed(_ store: MobileAgendaStore, chained: Bool = true) async throws {
        let records = try (0..<2).map { try AgendaCloudRecord.project(project($0)) }
            + [
                try canonical("root", text: "Root", revision: 3),
                try canonical("child", text: "Child", parent: "root", revision: 1),
                try canonical("other", text: "Other", revision: 0),
            ]
        await store.applyFetchedCycle(cycle(records))
        store.applyBoardOrder(snapshot(chained: chained, at: "2026-12-13T10:00:00Z"))
    }

    /// The mutations a scenario built, for replaying through the Mac's
    /// sync_recovery (tests/test_sync_recovery.py, HeldPhoneEditTests).
    private func dump(_ scenario: String, _ mutations: [AgendaMutationProposal]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for mutation in mutations {
            if let data = try? encoder.encode(mutation) {
                print("AGENDA-XCHECK \(scenario) \(String(decoding: data, as: UTF8.self))")
            }
        }
    }

    private func shown(_ store: MobileAgendaStore, _ id: String) throws -> TodoViewValue {
        try XCTUnwrap(store.todos.first { $0.id == id }, "\(id) not shown")
    }

    private func snapshot(chained: Bool, at time: String) -> AgendaBoardOrderSnapshot {
        AgendaBoardOrderSnapshot(
            generatedAt: time, rows: [:],
            chainedScalarEdits: chained ? true : nil
        )
    }

    private func cycle(_ records: [CKRecord]) -> AgendaCloudFetchCycle {
        AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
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
        revision: Int,
        outcome: AgendaContractOutcome = .accept,
        reason: String = "accepted"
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

    private func tombstone(
        _ id: String,
        parent: String? = nil,
        revision: Int
    ) -> AgendaTombstoneRecord {
        AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: id,
            projectStableID: "project-0",
            parentStableID: parent,
            revision: revision,
            deletedAt: deletedAt
        )
    }

    private func canonical(
        _ id: String,
        text: String,
        parent: String? = nil,
        revision: Int,
        completed: Bool = false
    ) throws -> CKRecord {
        let value: [String: Any] = [
            "stable_id": id, "project_stable_id": "project-0",
            "parent_stable_id": parent ?? NSNull(), "text": text,
            "is_blocker": false, "for_later": false, "in_progress": false,
            "flagged": false, "awaiting_review": false, "display_order": 0,
            "completed": completed, "completed_at": NSNull(), "notes": [],
            "effort": NSNull(), "deadline": NSNull(),
            "created_at": "2026-12-01T19:00:00+00:00",
            "updated_at": "2026-12-01T19:00:00+00:00",
        ]
        let payload = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return try AgendaCloudRecord.canonical(
            AgendaCanonicalRecordV2(
                entityKind: .todo,
                stableID: id,
                revision: revision,
                payloadJSON: String(decoding: payload, as: UTF8.self)
            )
        )
    }

    private func project(_ index: Int) throws -> AgendaProjectRecord {
        let data = """
        {
          "stable_id":"project-\(index)","name":"Project \(index)",
          "category":"side_project","display_order":\(index),
          "notes":[],"northstars":[],"archived":false,
          "created_at":"2026-08-09T19:00:00+00:00",
          "updated_at":"2026-08-09T19:00:00+00:00"
        }
        """.data(using: .utf8)!
        return try JSONDecoder().decode(AgendaProjectRecord.self, from: data)
    }
}
