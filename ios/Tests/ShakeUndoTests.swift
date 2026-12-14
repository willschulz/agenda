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

    // MARK: Undoing a move, through the Mac's confirmation (Agenda todo 2634)

    /// A real board's orders: the Mac puts a new top todo at the lowest
    /// order minus 10, so a list can start below zero and have gaps.
    private func movableStore() async throws -> MobileAgendaStore {
        let store = MobileAgendaStore(inMemory: true)
        let records = try (0..<4).map { try AgendaCloudRecord.project(project($0)) }
            + [
                try canonical("top", text: "Top", order: -10, revision: 3),
                try canonical("sub", text: "Sub", parent: "top", order: 0, revision: 1),
                try canonical("b", text: "B", order: 10, revision: 1),
                try canonical("c", text: "C", order: 70, revision: 1),
                try canonical("done", text: "Done", order: 30, completed: true, revision: 1),
                try canonical("l1", text: "L1", order: 20, forLater: true, revision: 1),
                try canonical("l2", text: "L2", order: 90, forLater: true, revision: 1),
            ]
        await store.applyFetchedCycle(cycle(records))
        return store
    }

    func testUndoingMoveToLaterAfterTheMacConfirmedIsAMoveItAccepts() async throws {
        let store = try await movableStore()
        let before = projectTodos(store)
        let plan = try AgendaStructurePlanner.plan(
            todos: before, movedID: "top", intent: .root(forLater: true)
        )
        XCTAssertNil(AgendaStructurePlanner.contractViolation(plan.updates, todos: before))
        let move = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: plan.updates, pendingTodoIDs: plan.pendingTodoIDs
        ))
        let inverse = AgendaUndo.inverseStructure(of: plan.updates, before: before)
        XCTAssertTrue(store.pendingProjectIDs.contains("project-0"))
        await confirm(store, move, revision: 5, structureRevision: 2)
        XCTAssertFalse(store.pendingProjectIDs.contains("project-0"))
        XCTAssertEqual(roots(store, later: true), ["l1", "l2", "top"])
        XCTAssertEqual(store.todos.first { $0.id == "sub" }?.forLater, true)

        // What the phone sent before the fix: the raw old orders.
        let afterMove = projectTodos(store)
        XCTAssertEqual(
            AgendaStructurePlanner.contractViolation(inverse, todos: afterMove),
            "display order must use non-negative 10s"
        )

        let back = try XCTUnwrap(AgendaUndo.moveBackUpdates(targets: inverse, todos: afterMove))
        XCTAssertNil(AgendaStructurePlanner.contractViolation(back, todos: afterMove))
        let undo = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: back, pendingTodoIDs: Set(back.map(\.stableID))
        ))
        XCTAssertEqual(roots(store, later: false), ["top", "b", "c"], "shows at once")
        await confirm(store, undo, revision: 6, structureRevision: 3)
        XCTAssertEqual(roots(store, later: false), ["top", "b", "c"])
        XCTAssertEqual(roots(store, later: true), ["l1", "l2"])
        let sub = try XCTUnwrap(store.todos.first { $0.id == "sub" })
        XCTAssertEqual(sub.parentID, "top")
        XCTAssertFalse(sub.forLater)

        // Redo: back to Later, again as a move the Mac accepts.
        let redoTargets = AgendaUndo.inverseStructure(of: back, before: afterMove)
        let redo = try XCTUnwrap(
            AgendaUndo.moveBackUpdates(targets: redoTargets, todos: projectTodos(store))
        )
        XCTAssertNil(AgendaStructurePlanner.contractViolation(redo, todos: projectTodos(store)))
        XCTAssertEqual(
            redo.filter { $0.parentStableID == nil && $0.forLater }
                .sorted { $0.displayOrder < $1.displayOrder }.map(\.stableID),
            ["l1", "l2", "top"]
        )
    }

    func testUndoingMoveToMainListPutsItBackInLater() async throws {
        let store = try await movableStore()
        let before = projectTodos(store)
        let plan = try AgendaStructurePlanner.plan(
            todos: before, movedID: "l1", intent: .root(forLater: false)
        )
        let move = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: plan.updates, pendingTodoIDs: plan.pendingTodoIDs
        ))
        await confirm(store, move, revision: 5, structureRevision: 2)
        XCTAssertEqual(roots(store, later: false), ["top", "b", "c", "l1"])

        let inverse = AgendaUndo.inverseStructure(of: plan.updates, before: before)
        let back = try XCTUnwrap(
            AgendaUndo.moveBackUpdates(targets: inverse, todos: projectTodos(store))
        )
        XCTAssertNil(AgendaStructurePlanner.contractViolation(back, todos: projectTodos(store)))
        let undo = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: back, pendingTodoIDs: Set(back.map(\.stableID))
        ))
        await confirm(store, undo, revision: 6, structureRevision: 3)
        XCTAssertEqual(roots(store, later: true), ["l1", "l2"])
        XCTAssertEqual(roots(store, later: false), ["top", "b", "c"])
    }

    func testUndoingADragReorderAfterTheMacConfirmed() async throws {
        let store = try await movableStore()
        let before = projectTodos(store)
        let plan = try AgendaStructurePlanner.plan(
            todos: before, movedID: "c", intent: .before("top")
        )
        let move = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: plan.updates, pendingTodoIDs: plan.pendingTodoIDs
        ))
        await confirm(store, move, revision: 5, structureRevision: 2)
        XCTAssertEqual(roots(store, later: false), ["c", "top", "b"])

        let inverse = AgendaUndo.inverseStructure(of: plan.updates, before: before)
        let afterMove = projectTodos(store)
        XCTAssertNotNil(AgendaStructurePlanner.contractViolation(inverse, todos: afterMove))
        let back = try XCTUnwrap(AgendaUndo.moveBackUpdates(targets: inverse, todos: afterMove))
        XCTAssertNil(AgendaStructurePlanner.contractViolation(back, todos: afterMove))
        let undo = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: back, pendingTodoIDs: Set(back.map(\.stableID))
        ))
        await confirm(store, undo, revision: 6, structureRevision: 3)
        XCTAssertEqual(roots(store, later: false), ["top", "b", "c"])
    }

    func testUndoingAnIndentAfterTheMacConfirmed() async throws {
        let store = try await movableStore()
        let before = projectTodos(store)
        let plan = try AgendaStructurePlanner.plan(
            todos: before, movedID: "b", intent: .childOf("top")
        )
        let move = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: plan.updates, pendingTodoIDs: plan.pendingTodoIDs
        ))
        await confirm(store, move, revision: 5, structureRevision: 2)
        let inverse = AgendaUndo.inverseStructure(of: plan.updates, before: before)
        let back = try XCTUnwrap(
            AgendaUndo.moveBackUpdates(targets: inverse, todos: projectTodos(store))
        )
        XCTAssertNil(AgendaStructurePlanner.contractViolation(back, todos: projectTodos(store)))
        let undo = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: back, pendingTodoIDs: Set(back.map(\.stableID))
        ))
        await confirm(store, undo, revision: 6, structureRevision: 3)
        XCTAssertEqual(roots(store, later: false), ["top", "b", "c"])
        XCTAssertEqual(store.todos.filter { $0.parentID == "top" }.map(\.id), ["sub"])
    }

    func testNothingToMoveBackWhenTheMacRefusedTheMove() async throws {
        let store = try await movableStore()
        let before = projectTodos(store)
        let plan = try AgendaStructurePlanner.plan(
            todos: before, movedID: "top", intent: .root(forLater: true)
        )
        let move = try mutation(store.makeStructureMutation(
            projectID: "project-0", updates: plan.updates, pendingTodoIDs: plan.pendingTodoIDs
        ))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(
                result(move, revision: 3, outcome: .conflict, reason: "stale_structure_revision")
            ),
        ]))
        XCTAssertFalse(store.pendingProjectIDs.contains("project-0"))
        XCTAssertEqual(roots(store, later: false), ["top", "b", "c"])
        let inverse = AgendaUndo.inverseStructure(of: plan.updates, before: before)
        XCTAssertNil(try AgendaUndo.moveBackUpdates(targets: inverse, todos: projectTodos(store)))
        // The refused move reads plainly in Needs Review.
        let conflict = try XCTUnwrap(store.conflicts.first)
        XCTAssertEqual(
            conflict.reasonSummary, "Move “Top” not made: this list changed on your Mac first"
        )
    }

    func testARefusedMoveSaysWhatHappenedInPlainWords() {
        let move = AgendaTodoConflict(
            mutationID: "m", todoID: "p", projectID: "p", macValue: "", proposedValue: "",
            isStructural: true, reason: "invalid_payload", subject: "Top"
        )
        XCTAssertEqual(move.reasonSummary, "Move “Top” not made: your Mac couldn’t fit it into this list")
        XCTAssertTrue(move.nextStep.hasPrefix("Keep Mac leaves the list"))
        let edit = AgendaTodoConflict(
            mutationID: "m", todoID: "t", projectID: "p", macValue: "", proposedValue: "",
            isStructural: false, reason: "something_new"
        )
        XCTAssertEqual(edit.reasonSummary, "Edit not made: your Mac couldn’t apply it")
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

    private func projectTodos(_ store: MobileAgendaStore) -> [TodoViewValue] {
        store.todos.filter { $0.projectID == "project-0" }
    }

    /// Open roots of the main list or Later, in order.
    private func roots(_ store: MobileAgendaStore, later: Bool) -> [String] {
        projectTodos(store)
            .filter { $0.parentID == nil && $0.forLater == later && !$0.completed }
            .sorted { ($0.displayOrder, $0.id) < ($1.displayOrder, $1.id) }
            .map(\.id)
    }

    /// The Mac accepts a structure edit as the phone shows it (sub-items
    /// follow their root in and out of Later): its result, then the
    /// project's canonical record with the new structure.
    private func confirm(
        _ store: MobileAgendaStore,
        _ sent: AgendaMutationProposal,
        revision: Int,
        structureRevision: Int
    ) async {
        let shown = projectTodos(store)
        let byID = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, $0) })
        func rootLater(_ todo: TodoViewValue) -> Bool {
            var current = todo
            while let parent = current.parentID, let next = byID[parent] { current = next }
            return current.forLater
        }
        var accepted = result(sent, revision: revision)
        accepted = AgendaMutationResultRecord(
            schemaVersion: 2, mutationID: accepted.mutationID,
            mutationFingerprint: accepted.mutationFingerprint, deviceID: accepted.deviceID,
            entityID: accepted.entityID, outcome: .accept, reason: "accepted",
            canonicalRevision: revision, canonicalStructureRevision: structureRevision
        )
        do {
            var payload = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(project(0))) as? [String: Any]
            )
            payload["structure"] = shown.map { todo -> [String: Any] in
                [
                    "stable_id": todo.id,
                    "parent_stable_id": todo.parentID ?? NSNull(),
                    "display_order": todo.displayOrder,
                    "for_later": rootLater(todo),
                ]
            }
            let canonical = AgendaCanonicalRecordV2(
                entityKind: .project, stableID: "project-0", revision: revision,
                structureRevision: structureRevision,
                payloadJSON: String(
                    decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self
                )
            )
            await store.applyFetchedCycle(cycle([
                try AgendaCloudRecord.result(accepted),
                try AgendaCloudRecord.canonical(canonical),
            ]))
        } catch {
            XCTFail("confirm failed: \(error)")
        }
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
        order: Int = 0,
        forLater: Bool = false,
        completed: Bool = false,
        revision: Int
    ) throws -> CKRecord {
        let value: [String: Any] = [
            "stable_id": id, "project_stable_id": "project-0",
            "parent_stable_id": parent ?? NSNull(), "text": text,
            "is_blocker": false, "for_later": forLater, "in_progress": false,
            "flagged": false, "awaiting_review": false, "display_order": order,
            "completed": completed,
            "completed_at": completed ? "2026-12-01T20:00:00+00:00" : NSNull(), "notes": [],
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
