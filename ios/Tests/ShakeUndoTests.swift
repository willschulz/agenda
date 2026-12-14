import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

/// Shake to undo. A delete is undone with the contract's `resurrect`, sent
/// only once the Mac has deleted the todo (parents first); other changes are
/// undone with an ordinary edit or move carrying the old values.
@MainActor
final class ShakeUndoTests: XCTestCase {
    private let deletedAt = "2026-12-13T20:00:00+00:00"

    // MARK: Undoing a delete

    func testUndoWhileTheDeleteIsPendingShowsTheTodosAndWaits() async throws {
        let store = try await seededStore()
        _ = try store.makeDeleteTodoMutation(todoID: "root")
        XCTAssertFalse(store.todos.contains { $0.id == "root" })

        XCTAssertTrue(try store.requestRestore(todoID: "root"))
        XCTAssertEqual(visible(store), ["child", "other", "root"])
        XCTAssertTrue(store.pendingTodoIDs.isSuperset(of: ["root", "child"]))
        // This board's Mac can't chain edits, so they wait; with one that
        // can, they take changes at once (HeldEditTests).
        XCTAssertTrue(store.statusLockedTodoIDs.isSuperset(of: ["root", "child"]))
        XCTAssertTrue(store.holdsEdits(todoID: "root"))
        XCTAssertTrue(store.holdsEdits(todoID: "child"))
        // The queued delete can't be recalled: nothing goes out until the
        // Mac has deleted it.
        XCTAssertTrue(store.advanceRestores().isEmpty)
    }

    func testResurrectsGoOutParentsFirstOnceTheMacHasDeleted() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        try store.requestRestore(todoID: "root")

        // The Mac deletes the tree, including a sub-item this phone never saw.
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(delete, revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("root", revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("child", parent: "root", revision: 2)),
            try AgendaCloudRecord.tombstone(tombstone("mac-only", parent: "root", revision: 1)),
        ]))
        XCTAssertFalse(store.isMutationPending(delete.mutationID))
        XCTAssertEqual(visible(store), ["child", "other", "root"], "still shown while restoring")

        let first = try store.advanceRestores().map(mutation)
        XCTAssertEqual(first.map(\.entityID), ["root"])
        XCTAssertEqual(first.first?.operation, .resurrect)
        XCTAssertEqual(first.first?.baseRevision, 4)
        XCTAssertNil(first.first?.proposedPayload)
        XCTAssertTrue(store.advanceRestores().isEmpty, "waits for the root's answer")

        // The Mac restores the root at the next revision.
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(first[0], revision: 5)),
            try canonical("root", text: "Root", revision: 5),
        ]))
        let second = try store.advanceRestores().map(mutation)
        XCTAssertEqual(Set(second.map(\.entityID)), ["child", "mac-only"])
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: second.map { ($0.entityID, $0.baseRevision) }),
            ["child": 2, "mac-only": 1]
        )

        await store.applyFetchedCycle(cycle(try second.flatMap { sent in
            [
                try AgendaCloudRecord.result(result(sent, revision: sent.baseRevision + 1)),
                try canonical(
                    sent.entityID, text: sent.entityID, parent: "root",
                    revision: sent.baseRevision + 1
                ),
            ]
        }))
        XCTAssertTrue(store.advanceRestores().isEmpty)
        XCTAssertTrue(store.restoreIntents().isEmpty)
        XCTAssertEqual(store.pendingMutationCount, 0)
        XCTAssertEqual(visible(store), ["child", "mac-only", "other", "root"])
        XCTAssertTrue(store.statusLockedTodoIDs.isEmpty)
    }

    func testUndoAfterTheMacDeletedStillBringsItBack() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(delete, revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("root", revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("child", parent: "root", revision: 2)),
        ]))
        XCTAssertEqual(visible(store), ["other"])
        XCTAssertTrue(store.canRestore(todoID: "root"))

        try store.requestRestore(todoID: "root")
        XCTAssertEqual(visible(store), ["child", "other", "root"])
        let sent = try store.advanceRestores().map(mutation)
        XCTAssertEqual(sent.map(\.entityID), ["root"])
    }

    func testAnEarlierSeparateDeleteIsNotBroughtBack() async throws {
        let store = try await seededStore()
        let childDelete = try mutation(store.makeDeleteTodoMutation(todoID: "child"))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(childDelete, revision: 2)),
            try AgendaCloudRecord.tombstone(
                tombstone("child", parent: "root", revision: 2, at: "2026-12-13T19:00:00+00:00")
            ),
        ]))
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(delete, revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("root", revision: 4)),
        ]))
        try store.requestRestore(todoID: "root")
        XCTAssertEqual(store.restoreIntents().first?.todoIDs, ["root"])
        XCTAssertEqual(visible(store), ["other", "root"])
    }

    func testARefusedDeleteNeedsNoRestoreAndNoConflict() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        try store.requestRestore(todoID: "root")
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(
                result(delete, revision: 3, outcome: .conflict, reason: "stale_revision")
            ),
        ]))
        XCTAssertTrue(store.advanceRestores().isEmpty)
        XCTAssertTrue(store.restoreIntents().isEmpty)
        XCTAssertTrue(store.conflicts.isEmpty, "the undo already settled it")
        XCTAssertEqual(visible(store), ["child", "other", "root"])
    }

    func testARefusedResurrectSaysSoAndStops() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        try store.requestRestore(todoID: "root")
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
        XCTAssertTrue(store.restoreIntents().isEmpty)
        XCTAssertTrue(store.lastError?.contains("Couldn't bring back “Root”") == true, store.lastError ?? "")
        XCTAssertEqual(visible(store), ["other"])
        XCTAssertTrue(store.conflicts.isEmpty)
    }

    func testRedoBeforeAnythingWentOutLetsTheDeleteStand() async throws {
        let store = try await seededStore()
        _ = try store.makeDeleteTodoMutation(todoID: "root")
        try store.requestRestore(todoID: "root")
        XCTAssertTrue(store.cancelRestore(todoID: "root"))
        XCTAssertEqual(visible(store), ["other"])
        XCTAssertEqual(store.pendingMutationCount, 1, "just the original delete")
    }

    func testRedoAfterAResurrectWentOutHasToWait() async throws {
        let store = try await seededStore()
        let delete = try mutation(store.makeDeleteTodoMutation(todoID: "root"))
        try store.requestRestore(todoID: "root")
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(result(delete, revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("root", revision: 4)),
            try AgendaCloudRecord.tombstone(tombstone("child", parent: "root", revision: 2)),
        ]))
        XCTAssertEqual(store.advanceRestores().count, 1)
        XCTAssertFalse(store.cancelRestore(todoID: "root"))
        XCTAssertTrue(store.hasRestoreIntent(todoID: "root"))
    }

    func testNothingToRestoreForALiveTodo() async throws {
        let store = try await seededStore()
        XCTAssertFalse(store.canRestore(todoID: "other"))
        XCTAssertFalse(try store.requestRestore(todoID: "other"))
    }

    func testRestoreSurvivesARelaunchOfTheStoreState() async throws {
        let store = try await seededStore()
        _ = try store.makeDeleteTodoMutation(todoID: "root")
        try store.requestRestore(todoID: "root")
        let intent = try XCTUnwrap(store.restoreIntents().first)
        XCTAssertEqual(intent.todoIDs, ["root", "child"])
        XCTAssertNotNil(intent.deleteMutationID)
    }

    // MARK: Undoing edits

    func testUndoingACompletionPutsBackTheStatusItCleared() {
        let todo = value(inProgress: true, flagged: true)
        let inverse = AgendaUndo.inverseFields(of: ["completed": true], before: todo)
        XCTAssertEqual(inverse as NSDictionary, [
            "completed": false, "in_progress": true, "flagged": true, "awaiting_review": false,
        ] as NSDictionary)
        XCTAssertEqual(AgendaUndo.verb(for: ["completed": true], before: todo), "Complete")
    }

    func testUndoingAReopenCompletesAgain() {
        let todo = value(completed: true)
        let inverse = AgendaUndo.inverseFields(of: ["completed": false], before: todo)
        XCTAssertEqual(inverse as NSDictionary, ["completed": true] as NSDictionary)
        XCTAssertEqual(AgendaUndo.verb(for: ["completed": false], before: todo), "Reopen")
    }

    func testUndoingStartAndDetails() {
        let todo = value(effort: 3)
        let start: [String: Any] = ["in_progress": true, "flagged": false, "awaiting_review": false]
        XCTAssertEqual(AgendaUndo.verb(for: start, before: todo), "Start")
        XCTAssertEqual(
            AgendaUndo.inverseFields(of: start, before: todo) as NSDictionary,
            ["in_progress": false, "flagged": false, "awaiting_review": false] as NSDictionary
        )
        let details: [String: Any] = ["effort": NSNull(), "deadline": "2026-12-20", "owner": "Sam"]
        XCTAssertEqual(AgendaUndo.verb(for: details, before: todo), "Edit")
        XCTAssertEqual(
            AgendaUndo.inverseFields(of: details, before: todo) as NSDictionary,
            ["effort": 3, "deadline": NSNull(), "owner": ""] as NSDictionary
        )
        XCTAssertEqual(AgendaUndo.verb(for: ["text": "New"], before: todo), "Edit")
        XCTAssertEqual(AgendaUndo.verb(for: ["flagged": true], before: todo), "Flag")
    }

    func testAChangeThatChangesNothingIsNotUndoable() {
        let todo = value()
        XCTAssertTrue(AgendaUndo.changesNothing(["text": "Todo "], on: todo))
        XCTAssertTrue(AgendaUndo.changesNothing(["flagged": false], on: todo))
        XCTAssertFalse(AgendaUndo.changesNothing(["flagged": true], on: todo))
        XCTAssertFalse(AgendaUndo.changesNothing(["completed": true], on: todo))
    }

    func testActionNamesQuoteAShortenedTodo() {
        XCTAssertEqual(AgendaUndo.actionName("Delete", "Buy stamps"), "Delete “Buy stamps”")
        XCTAssertEqual(
            AgendaUndo.actionName("Delete", "Write the release notes for the next version"),
            "Delete “Write the release notes for…”"
        )
        XCTAssertEqual(AgendaUndo.actionName("Move", nil), "Move")
    }

    func testMovingBackRestoresParentOrderAndLater() {
        let todos = [
            value(id: "a", order: 10),
            value(id: "b", parent: "a", order: 0, forLater: false),
        ]
        let moved = [
            AgendaStructureUpdate(stableID: "b", parentStableID: nil, displayOrder: 0, forLater: true),
            AgendaStructureUpdate(stableID: "gone", parentStableID: nil, displayOrder: 5, forLater: false),
        ]
        XCTAssertEqual(
            AgendaUndo.inverseStructure(of: moved, before: todos),
            [AgendaStructureUpdate(stableID: "b", parentStableID: "a", displayOrder: 0, forLater: false)]
        )
    }

    // MARK: Helpers

    /// "root" with sub-item "child", and "other", in one project.
    private func seededStore() async throws -> MobileAgendaStore {
        let store = MobileAgendaStore(inMemory: true)
        let records = try (0..<4).map { try AgendaCloudRecord.project(project($0)) }
            + [
                try canonical("root", text: "Root", revision: 3),
                try canonical("child", text: "Child", parent: "root", revision: 1),
                try canonical("other", text: "Other", revision: 0),
            ]
        await store.applyFetchedCycle(cycle(records))
        XCTAssertEqual(visible(store), ["child", "other", "root"])
        return store
    }

    private func visible(_ store: MobileAgendaStore) -> [String] {
        store.todos.map(\.id).sorted()
    }

    private func cycle(_ records: [CKRecord]) -> AgendaCloudFetchCycle {
        AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
    }

    private func mutation(_ record: CKRecord) throws -> AgendaMutationProposal {
        try AgendaCloudRecord.decodeMutation(record)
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
        revision: Int,
        at time: String? = nil
    ) -> AgendaTombstoneRecord {
        AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: id,
            projectStableID: "project-0",
            parentStableID: parent,
            revision: revision,
            deletedAt: time ?? deletedAt
        )
    }

    private func canonical(
        _ id: String,
        text: String,
        parent: String? = nil,
        revision: Int
    ) throws -> CKRecord {
        let value: [String: Any] = [
            "stable_id": id, "project_stable_id": "project-0",
            "parent_stable_id": parent ?? NSNull(), "text": text,
            "is_blocker": false, "for_later": false, "in_progress": false,
            "flagged": false, "awaiting_review": false, "display_order": 0,
            "completed": false, "completed_at": NSNull(), "notes": [],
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

    private func value(
        id: String = "todo",
        parent: String? = nil,
        order: Int = 0,
        forLater: Bool = false,
        inProgress: Bool = false,
        flagged: Bool = false,
        completed: Bool = false,
        effort: Int? = nil
    ) -> TodoViewValue {
        TodoViewValue(
            id: id, projectID: "project-0", parentID: parent, text: "Todo",
            isBlocker: false, forLater: forLater, inProgress: inProgress,
            flagged: flagged, awaitingReview: false, displayOrder: order,
            completed: completed, effort: effort, deadline: nil
        )
    }
}
