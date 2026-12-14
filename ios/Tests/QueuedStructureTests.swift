import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

/// Moves never wait for the Mac (Agenda todo 2634). The Mac takes a move only
/// against the list as it stands, so one made while an earlier change to the
/// same list is on its way is shown at once and held on the phone; later
/// moves merge into it, and it goes out as one move, fitted to the list as
/// the Mac confirmed it, once the earlier change is in. Deletes the Mac
/// can't take yet are held the same way.
@MainActor
final class QueuedStructureTests: XCTestCase {
    private let project = "project-0"

    // MARK: Moves

    func testAMoveWhileAnotherIsOnItsWayShowsAtOnceAndGoesOutAfterIt() async throws {
        let store = try await seededStore()
        let first = try XCTUnwrap(try move(store, "c", .before("a")), "nothing ahead: sent")
        XCTAssertTrue(store.structureMustWait(projectID: project))
        XCTAssertNil(try move(store, "b", .root(forLater: true)), "held")
        XCTAssertEqual(roots(store, later: false), ["c", "a"], "shows at once")
        XCTAssertEqual(roots(store, later: true), ["l1", "b"])
        XCTAssertTrue(store.pendingTodoIDs.contains("b"), "shown pending")
        XCTAssertFalse(store.statusLockedTodoIDs.contains("b"), "not locked")
        XCTAssertEqual(store.pendingMutationCount, 1, "only the first went out")
        XCTAssertTrue(store.releaseHeldStructureEdits().isEmpty, "waits for the first")

        await confirm(store, first, revision: 1, structureRevision: 1)
        XCTAssertEqual(roots(store, later: true), ["l1", "b"], "still shown after the first lands")
        let second = try XCTUnwrap(store.releaseHeldStructureEdits().map(mutation).first)
        XCTAssertEqual(second.baseRevision, 1)
        XCTAssertEqual(second.baseStructureRevision, 1)
        XCTAssertNil(AgendaStructurePlanner.contractViolation(try updates(second), todos: mac(store)))
        XCTAssertTrue(store.heldStructureEdits().isEmpty)
        XCTAssertTrue(store.releaseHeldStructureEdits().isEmpty, "sent once")

        await confirm(store, second, revision: 2, structureRevision: 2)
        XCTAssertEqual(roots(store, later: false), ["c", "a"])
        XCTAssertEqual(roots(store, later: true), ["l1", "b"])
        XCTAssertTrue(store.pendingTodoIDs.isEmpty)
        XCTAssertTrue(store.conflicts.isEmpty)
        dump("move-then-held-move", [first, second])
    }

    func testSeveralQueuedMovesCollapseIntoOneFinalArrangement() async throws {
        let store = try await seededStore()
        let first = try XCTUnwrap(try move(store, "a", .root(forLater: true)))
        XCTAssertNil(try move(store, "c", .before("b")))
        XCTAssertNil(try move(store, "b", .childOf("c")))
        XCTAssertNil(try move(store, "l1", .root(forLater: false)))
        XCTAssertNil(try move(store, "b", .root(forLater: false)), "outdent again")
        let shown = (roots(store, later: false), roots(store, later: true))
        XCTAssertEqual(store.heldStructureEdits().count, 1, "one held move for the list")

        await confirm(store, first, revision: 1, structureRevision: 1)
        let released = store.releaseHeldStructureEdits().map { try? mutation($0) }
        XCTAssertEqual(released.count, 1, "one move goes out")
        let second = try XCTUnwrap(released.first ?? nil)
        await confirm(store, second, revision: 2, structureRevision: 2)
        XCTAssertEqual(roots(store, later: false), shown.0)
        XCTAssertEqual(roots(store, later: true), shown.1)
        XCTAssertEqual(store.todos.first { $0.id == "sub" }?.parentID, "a")
        XCTAssertTrue(store.conflicts.isEmpty)
        dump("collapse", [first, second])
    }

    /// The real-iPhone case: undo a move, then drag at once.
    func testUndoAMoveThenDragAtOnce() async throws {
        let store = try await seededStore()
        let before = projectTodos(store)
        let plan = try AgendaStructurePlanner.plan(todos: before, movedID: "a", intent: .root(forLater: true))
        let first = try mutation(store.makeStructureMutation(
            projectID: project, updates: plan.updates, pendingTodoIDs: plan.pendingTodoIDs
        ))
        // Shake, Undo: put it back, against the board as shown.
        let back = try XCTUnwrap(AgendaUndo.moveBackUpdates(
            targets: AgendaUndo.inverseStructure(of: plan.updates, before: before),
            todos: projectTodos(store)
        ))
        XCTAssertTrue(store.structureMustWait(projectID: project))
        try store.holdStructureEdit(projectID: project, updates: back, scopeIDs: Set(back.map(\.stableID)))
        XCTAssertEqual(roots(store, later: false), ["a", "b", "c"], "back at once")
        // And drag straight away.
        XCTAssertNil(try move(store, "c", .before("a")))
        XCTAssertEqual(roots(store, later: false), ["c", "a", "b"])

        await confirm(store, first, revision: 1, structureRevision: 1)
        let second = try XCTUnwrap(store.releaseHeldStructureEdits().map(mutation).first)
        XCTAssertNil(AgendaStructurePlanner.contractViolation(try updates(second), todos: mac(store)))
        await confirm(store, second, revision: 2, structureRevision: 2)
        XCTAssertEqual(roots(store, later: false), ["c", "a", "b"])
        XCTAssertEqual(roots(store, later: true), ["l1"])
        let sub = try XCTUnwrap(store.todos.first { $0.id == "sub" })
        XCTAssertEqual(sub.parentID, "a")
        XCTAssertFalse(sub.forLater, "back out of Later with its parent")
        dump("undo-then-drag", [first, second])
    }

    func testMovedThereAndBackSendsNothingMore() async throws {
        let store = try await seededStore()
        let first = try XCTUnwrap(try move(store, "c", .before("a")))
        XCTAssertNil(try move(store, "b", .root(forLater: true)))
        XCTAssertNil(try move(store, "b", .root(forLater: false)))
        XCTAssertNil(try move(store, "b", .before("c")))
        XCTAssertEqual(roots(store, later: false), ["b", "c", "a"])
        await confirm(store, first, revision: 1, structureRevision: 1)
        // b before c is not where the first move left it, so one move goes.
        XCTAssertEqual(store.releaseHeldStructureEdits().count, 1)

        let other = try await seededStore()
        let only = try XCTUnwrap(try move(other, "c", .before("a")))
        XCTAssertNil(try move(other, "b", .root(forLater: true)))
        XCTAssertNil(try move(other, "b", .root(forLater: false)))
        XCTAssertEqual(roots(other, later: false), ["c", "a", "b"])
        await confirm(other, only, revision: 1, structureRevision: 1)
        XCTAssertTrue(other.releaseHeldStructureEdits().isEmpty, "back where it was: nothing to send")
        XCTAssertTrue(other.heldStructureEdits().isEmpty)
        XCTAssertTrue(other.pendingTodoIDs.isEmpty)
    }

    func testARefusedEarlierMoveTakesTheQueuedOnesToNeedsReview() async throws {
        let store = try await seededStore()
        let first = try XCTUnwrap(try move(store, "c", .before("a")))
        XCTAssertNil(try move(store, "b", .root(forLater: true)))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(
                result(first, revision: 0, outcome: .conflict, reason: "stale_structure_revision")
            ),
        ]))
        XCTAssertTrue(store.releaseHeldStructureEdits().isEmpty, "nothing goes out")
        XCTAssertTrue(store.heldStructureEdits().isEmpty)
        XCTAssertEqual(
            store.lastError,
            "Your Mac didn’t take a move in this list, so the moves after it wait with it in Needs Review."
        )
        // One decision for both, naming what the Mac has and what the phone asked.
        XCTAssertEqual(store.conflicts.count, 1)
        let conflict = try XCTUnwrap(store.conflicts.first)
        XCTAssertTrue(conflict.isStructural)
        XCTAssertEqual(conflict.projectID, project)
        XCTAssertEqual(roots(store, later: false), ["a", "b", "c"], "the Mac's list shows")

        // Retry Mine makes both moves, fitted to the list as it is.
        let retry = try mutation(store.retryConflict(conflictID: conflict.id))
        let wanted = try updates(retry)
        XCTAssertNil(AgendaStructurePlanner.contractViolation(wanted, todos: mac(store)))
        XCTAssertEqual(roots(store, later: false), ["c", "a"])
        XCTAssertEqual(roots(store, later: true), ["l1", "b"])

        // Keep Mac instead drops them both.
        let other = try await seededStore()
        let refused = try XCTUnwrap(try move(other, "c", .before("a")))
        XCTAssertNil(try move(other, "b", .root(forLater: true)))
        await other.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(
                result(refused, revision: 0, outcome: .conflict, reason: "stale_structure_revision")
            ),
        ]))
        _ = other.releaseHeldStructureEdits()
        other.keepMacValue(conflictID: try XCTUnwrap(other.conflicts.first).id)
        XCTAssertEqual(roots(other, later: false), ["a", "b", "c"])
        XCTAssertEqual(roots(other, later: true), ["l1"])
        XCTAssertTrue(other.conflicts.isEmpty)
    }

    /// The Mac's list also changed after it took the first move: the held
    /// one goes out against the revisions the phone expected, so the Mac
    /// refuses it as stale, as it would any move made before the phone saw
    /// that change, and nothing of the Mac's is overwritten.
    func testAMacChangeInBetweenMakesTheQueuedMoveAConflictNotAnOverwrite() async throws {
        let store = try await seededStore()
        let first = try XCTUnwrap(try move(store, "c", .before("a")))
        XCTAssertNil(try move(store, "b", .root(forLater: true)))
        // The Mac takes the first move (revision 1) and then moves b under a
        // itself (revision 2) before the phone hears back.
        await confirm(store, first, revision: 1, structureRevision: 1)
        await macMoves(store, "b", parent: "a", revision: 2, structureRevision: 2)
        let second = try XCTUnwrap(store.releaseHeldStructureEdits().map(mutation).first)
        XCTAssertEqual(second.baseRevision, 1, "what the phone expected, not what it now has")
        XCTAssertEqual(second.baseStructureRevision, 1)
        dump("mac-change-in-between", [first, second])
    }

    func testHeldMovesSurviveARelaunch() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("queued-structure-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        var store: MobileAgendaStore? = MobileAgendaStore(storeURL: url)
        try await seed(try XCTUnwrap(store))
        let first = try XCTUnwrap(try move(try XCTUnwrap(store), "c", .before("a")))
        XCTAssertNil(try move(try XCTUnwrap(store), "b", .root(forLater: true)))
        store = nil

        let reopened = MobileAgendaStore(storeURL: url)
        XCTAssertEqual(reopened.heldStructureEdits().count, 1)
        XCTAssertEqual(roots(reopened, later: true), ["l1", "b"], "still shown after a relaunch")
        XCTAssertTrue(reopened.pendingTodoIDs.contains("b"))
        await confirm(reopened, first, revision: 1, structureRevision: 1)
        let second = try XCTUnwrap(reopened.releaseHeldStructureEdits().map(mutation).first)
        XCTAssertEqual(second.baseStructureRevision, 1)
        XCTAssertNil(AgendaStructurePlanner.contractViolation(try updates(second), todos: mac(reopened)))
    }

    func testOlderMacQueuesMovesTheSameWay() async throws {
        let store = try await seededStore(chained: false)
        let first = try XCTUnwrap(try move(store, "c", .before("a")))
        XCTAssertNil(try move(store, "b", .root(forLater: true)))
        XCTAssertEqual(roots(store, later: true), ["l1", "b"])
        // An older Mac takes one change per todo at a time, so the moved
        // todos' other changes still wait (as with any pending change there).
        XCTAssertTrue(store.statusLockedTodoIDs.contains("b"))
        await confirm(store, first, revision: 1, structureRevision: 1)
        let second = try XCTUnwrap(store.releaseHeldStructureEdits().map(mutation).first)
        XCTAssertNil(second.deviceSequence, "a move is the same for any Mac")
        XCTAssertNil(AgendaStructurePlanner.contractViolation(try updates(second), todos: mac(store)))
    }

    func testMovingANewTodoWaitsForTheMacToAddIt() async throws {
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: project, text: "New"))
        let id = create.entityID
        XCTAssertEqual(roots(store, later: false).first, id, "a new todo shows on top")
        XCTAssertTrue(store.structureMustWait(projectID: project), "the list changes when it's added")
        XCTAssertNil(try move(store, id, .root(forLater: true)))
        XCTAssertEqual(roots(store, later: true), ["l1", id])
        XCTAssertTrue(store.releaseHeldStructureEdits().isEmpty)

        // The Mac adds it on top (lowest order minus 10) and moves the list on.
        await macCreates(store, create, order: -10, revision: 1, structureRevision: 1)
        XCTAssertEqual(store.pendingMutationCount, 0)
        let moved = try XCTUnwrap(store.releaseHeldStructureEdits().map(mutation).first)
        XCTAssertEqual(moved.baseRevision, 1, "after the add")
        XCTAssertEqual(moved.baseStructureRevision, 1)
        XCTAssertNil(AgendaStructurePlanner.contractViolation(try updates(moved), todos: mac(store)))
        dump("create-then-move", [create, moved])
    }

    func testTwoNewTodosShowNewestOnTopAsTheMacPutsThem() async throws {
        let store = try await seededStore()
        let one = try mutation(store.makeCreateTodoMutation(projectID: project, text: "One"))
        let two = try mutation(store.makeCreateTodoMutation(projectID: project, text: "Two"))
        XCTAssertEqual(Array(roots(store, later: false).prefix(2)), [two.entityID, one.entityID])
    }

    func testACompletionInAMoveOnItsWayWaitsForTheMove() async throws {
        let store = try await seededStore()
        let first = try XCTUnwrap(try move(store, "c", .before("a")))
        // The move lists b; were b's completion to land first, the Mac
        // would refuse the move (it lists only open todos).
        XCTAssertTrue(store.holdsEdits(todoID: "b", fields: ["completed": true]))
        XCTAssertFalse(store.holdsEdits(todoID: "b", fields: ["flagged": true]), "other changes go")
        try store.holdEdit(todoID: "b", fields: ["completed": true])
        XCTAssertTrue(store.todos.first { $0.id == "b" }?.completed == true, "shows at once")
        XCTAssertTrue(store.releaseHeldEdits().isEmpty)
        await confirm(store, first, revision: 1, structureRevision: 1)
        let edit = try XCTUnwrap(store.releaseHeldEdits().map(mutation).first)
        XCTAssertEqual(edit.entityID, "b")
        // And a move made meanwhile waits for that completion in turn.
        XCTAssertTrue(store.structureMustWait(projectID: project))
    }

    // MARK: Deletes

    func testDeletingANewTodoGoesOnceTheMacHasIt() async throws {
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: project, text: "New"))
        let id = create.entityID
        XCTAssertTrue(store.deleteMustWait(todoID: id))
        try store.holdDelete(todoID: id)
        XCTAssertFalse(store.todos.contains { $0.id == id }, "gone at once")
        XCTAssertTrue(store.releaseHeldDeletes().isEmpty, "nothing to delete on the Mac yet")
        await macCreates(store, create, order: -10, revision: 1, structureRevision: 1)
        XCTAssertFalse(store.todos.contains { $0.id == id }, "still gone once the Mac has it")
        let delete = try XCTUnwrap(store.releaseHeldDeletes().map(mutation).first)
        XCTAssertEqual(delete.operation, .delete)
        XCTAssertEqual(delete.entityID, id)
        XCTAssertEqual(delete.baseRevision, 0)
        XCTAssertTrue(store.heldDeletes().isEmpty)
        dump("create-then-delete", [create, delete])
    }

    func testUndoingAHeldDeleteSendsNothing() async throws {
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: project, text: "New"))
        let id = create.entityID
        try store.holdEdit(todoID: id, fields: ["flagged": true])
        try store.holdDelete(todoID: id)
        XCTAssertTrue(store.canRestore(todoID: id))
        XCTAssertTrue(try store.requestRestore(todoID: id))
        XCTAssertTrue(store.todos.first { $0.id == id }?.flagged == true, "back with its change")
        await macCreates(store, create, order: -10, revision: 1, structureRevision: 1)
        XCTAssertTrue(store.releaseHeldDeletes().isEmpty)
        XCTAssertEqual(store.releaseHeldEdits().count, 1, "its change goes as usual")
    }

    func testARefusedCreateNeedsNoDelete() async throws {
        let store = try await seededStore()
        let create = try mutation(store.makeCreateTodoMutation(projectID: project, text: "New"))
        try store.holdDelete(todoID: create.entityID)
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.result(
                result(create, revision: -1, outcome: .conflict, reason: "invalid_payload")
            ),
        ]))
        XCTAssertTrue(store.releaseHeldDeletes().isEmpty)
        XCTAssertTrue(store.heldDeletes().isEmpty)
    }

    func testADeleteWaitsForAMoveOfItsListAndChangesToItsSubItems() async throws {
        let store = try await seededStore()
        // A move on its way: a delete landing first would make it stale.
        let first = try XCTUnwrap(try move(store, "c", .before("a")))
        XCTAssertTrue(store.deleteMustWait(todoID: "b"))
        try store.holdDelete(todoID: "b")
        XCTAssertFalse(store.todos.contains { $0.id == "b" })
        XCTAssertTrue(store.releaseHeldDeletes().isEmpty)
        await confirm(store, first, revision: 1, structureRevision: 1)
        let delete = try XCTUnwrap(store.releaseHeldDeletes().map(mutation).first)
        XCTAssertEqual(delete.entityID, "b")

        // A change to a sub-item on its way: the delete would make it fail.
        let other = try await seededStore()
        _ = try other.makeScalarPatchMutation(todoID: "sub", fields: ["flagged": true])
        XCTAssertTrue(other.deleteMustWait(todoID: "a"))
        XCTAssertFalse(other.deleteMustWait(todoID: "c"), "nothing ahead: sent at once")
    }

    // MARK: Helpers

    /// Main list a (with sub-item "sub"), b, c; Later l1. Revisions 0.
    private func seededStore(chained: Bool = true) async throws -> MobileAgendaStore {
        let store = MobileAgendaStore(inMemory: true)
        try await seed(store, chained: chained)
        return store
    }

    private func seed(_ store: MobileAgendaStore, chained: Bool = true) async throws {
        let records = try [AgendaCloudRecord.project(projectRecord())]
            + [
                try canonical("a", text: "A", order: 0, revision: 1),
                try canonical("sub", text: "Sub", parent: "a", order: 0, revision: 1),
                try canonical("b", text: "B", order: 10, revision: 1),
                try canonical("c", text: "C", order: 20, revision: 1),
                try canonical("l1", text: "L1", order: 0, forLater: true, revision: 1),
            ]
        await store.applyFetchedCycle(cycle(records))
        store.applyBoardOrder(AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-14T10:00:00Z", rows: [:],
            chainedScalarEdits: chained ? true : nil
        ))
    }

    /// What the board does: plan against the board as shown; send, or hold
    /// while an earlier change to the list is on its way. Returns what was
    /// sent (nil when held).
    private func move(
        _ store: MobileAgendaStore,
        _ id: String,
        _ intent: AgendaStructureDropIntent
    ) throws -> AgendaMutationProposal? {
        let plan = try AgendaStructurePlanner.plan(todos: projectTodos(store), movedID: id, intent: intent)
        if store.structureMustWait(projectID: project) {
            try store.holdStructureEdit(projectID: project, updates: plan.updates, scopeIDs: plan.pendingTodoIDs)
            return nil
        }
        return try mutation(store.makeStructureMutation(
            projectID: project, updates: plan.updates, pendingTodoIDs: plan.pendingTodoIDs
        ))
    }

    private func projectTodos(_ store: MobileAgendaStore) -> [TodoViewValue] {
        store.todos.filter { $0.projectID == project }
    }

    /// The list as the Mac has it (the phone's last confirmed copy).
    private func mac(_ store: MobileAgendaStore) -> [TodoViewValue] {
        store.canonicalTodoValues(projectID: project)
    }

    private func roots(_ store: MobileAgendaStore, later: Bool) -> [String] {
        projectTodos(store)
            .filter { $0.parentID == nil && $0.forLater == later && !$0.completed }
            .sorted { ($0.displayOrder, $0.id) < ($1.displayOrder, $1.id) }
            .map(\.id)
    }

    private func updates(_ mutation: AgendaMutationProposal) throws -> [AgendaStructureUpdate] {
        let raw = try XCTUnwrap(mutation.proposedPayload?.data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: try XCTUnwrap(object["updates"]))
        return try JSONDecoder().decode([AgendaStructureUpdate].self, from: data)
    }

    /// The Mac takes a move: the list as it had it, with the move applied
    /// (sub-items follow their root in and out of Later).
    private func confirm(
        _ store: MobileAgendaStore,
        _ sent: AgendaMutationProposal,
        revision: Int,
        structureRevision: Int
    ) async {
        do {
            var todos = mac(store)
            for update in try updates(sent) {
                guard let index = todos.firstIndex(where: { $0.id == update.stableID }) else { continue }
                todos[index] = MobileAgendaStore.placing(
                    todos[index], parentID: update.parentStableID,
                    displayOrder: update.displayOrder, forLater: update.forLater
                )
            }
            await publish(
                store, todos: todos, results: [accepted(sent, revision, structureRevision)],
                revision: revision, structureRevision: structureRevision
            )
        } catch {
            XCTFail("confirm failed: \(error)")
        }
    }

    /// The Mac itself moves a todo under a parent.
    private func macMoves(
        _ store: MobileAgendaStore,
        _ id: String,
        parent: String,
        revision: Int,
        structureRevision: Int
    ) async {
        var todos = mac(store)
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return XCTFail("no \(id)") }
        let children = todos.filter { $0.parentID == parent }.count
        todos[index] = MobileAgendaStore.placing(
            todos[index], parentID: parent, displayOrder: children * 10, forLater: false
        )
        await publish(store, todos: todos, results: [], revision: revision, structureRevision: structureRevision)
    }

    /// The Mac adds a phone's new todo on top of the main list.
    private func macCreates(
        _ store: MobileAgendaStore,
        _ create: AgendaMutationProposal,
        order: Int,
        revision: Int,
        structureRevision: Int
    ) async {
        do {
            let text = try XCTUnwrap(
                (try JSONSerialization.jsonObject(with: Data((create.proposedPayload ?? "{}").utf8))
                    as? [String: Any])?["text"] as? String
            )
            await store.applyFetchedCycle(cycle([
                try AgendaCloudRecord.result(result(create, revision: 0)),
                try canonical(create.entityID, text: text, order: order, revision: 0),
            ]))
            await publish(
                store, todos: mac(store), results: [],
                revision: revision, structureRevision: structureRevision
            )
        } catch {
            XCTFail("create failed: \(error)")
        }
    }

    private func publish(
        _ store: MobileAgendaStore,
        todos: [TodoViewValue],
        results: [AgendaMutationResultRecord],
        revision: Int,
        structureRevision: Int
    ) async {
        let byID = Dictionary(uniqueKeysWithValues: todos.map { ($0.id, $0) })
        func rootLater(_ todo: TodoViewValue) -> Bool {
            var current = todo
            while let parent = current.parentID, let next = byID[parent] { current = next }
            return current.forLater
        }
        do {
            var payload = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(projectRecord())) as? [String: Any]
            )
            payload["structure"] = todos.map { todo -> [String: Any] in
                [
                    "stable_id": todo.id,
                    "parent_stable_id": todo.parentID ?? NSNull(),
                    "display_order": todo.displayOrder,
                    "for_later": rootLater(todo),
                ]
            }
            let canonical = AgendaCanonicalRecordV2(
                entityKind: .project, stableID: project, revision: revision,
                structureRevision: structureRevision,
                payloadJSON: String(
                    decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self
                )
            )
            await store.applyFetchedCycle(cycle(
                try results.map(AgendaCloudRecord.result) + [try AgendaCloudRecord.canonical(canonical)]
            ))
        } catch {
            XCTFail("publish failed: \(error)")
        }
    }

    private func accepted(
        _ mutation: AgendaMutationProposal,
        _ revision: Int,
        _ structureRevision: Int
    ) -> AgendaMutationResultRecord {
        AgendaMutationResultRecord(
            schemaVersion: 2, mutationID: mutation.mutationID,
            mutationFingerprint: AgendaSyncContract.fingerprint(mutation: mutation),
            deviceID: mutation.deviceID, entityID: mutation.entityID,
            outcome: .accept, reason: "accepted",
            canonicalRevision: revision, canonicalStructureRevision: structureRevision
        )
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

    /// The mutations a scenario built, for replaying through the Mac's
    /// sync_recovery (tests/test_sync_recovery.py, QueuedPhoneMoveTests).
    private func dump(_ scenario: String, _ mutations: [AgendaMutationProposal]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for mutation in mutations {
            if let data = try? encoder.encode(mutation) {
                print("AGENDA-XCHECK \(scenario) \(String(decoding: data, as: UTF8.self))")
            }
        }
    }

    private func cycle(_ records: [CKRecord]) -> AgendaCloudFetchCycle {
        AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
    }

    private func mutation(_ record: CKRecord) throws -> AgendaMutationProposal {
        try AgendaCloudRecord.decodeMutation(record)
    }

    private func canonical(
        _ id: String,
        text: String,
        parent: String? = nil,
        order: Int = 0,
        forLater: Bool = false,
        revision: Int
    ) throws -> CKRecord {
        let value: [String: Any] = [
            "stable_id": id, "project_stable_id": project,
            "parent_stable_id": parent ?? NSNull(), "text": text,
            "is_blocker": false, "for_later": forLater, "in_progress": false,
            "flagged": false, "awaiting_review": false, "display_order": order,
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

    private func projectRecord() throws -> AgendaProjectRecord {
        let data = """
        {
          "stable_id":"project-0","name":"Project 0",
          "category":"side_project","display_order":0,
          "notes":[],"northstars":[],"archived":false,
          "created_at":"2026-08-09T19:00:00+00:00",
          "updated_at":"2026-08-09T19:00:00+00:00"
        }
        """.data(using: .utf8)!
        return try JSONDecoder().decode(AgendaProjectRecord.self, from: data)
    }
}
