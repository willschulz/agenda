import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

/// The person's own changes show at once, whatever the keyboard or the sync
/// is doing, and an ordinary change on its way to the Mac shows no mark.
@MainActor
final class InstantBoardTests: XCTestCase {
    private let project = "project-0"

    // MARK: Changes show while typing

    func testOwnChangesDrawWhileATextFieldIsActiveAndNewsFromTheMacWaits() async throws {
        let sync = try await controller()
        sync.beginTyping(sessionID: "new-todo")
        var draws = 0
        let watching = sync.objectWillChange.sink { draws += 1 }

        sync.store.applyBoardOrder(AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-31T12:00:00Z", rows: ["side_project": [project]]
        ))
        XCTAssertEqual(draws, 0, "news from the Mac waits for the typing")

        sync.moveTodo(projectID: project, todoID: "c", intent: .before("a"))
        XCTAssertGreaterThan(draws, 0, "a move shows at once")
        draws = 0
        sync.moveTodo(projectID: project, todoID: "b", intent: .before("c"))
        XCTAssertGreaterThan(draws, 0, "and one held behind it")
        draws = 0
        sync.updateTodo(todoID: "a", fields: ["flagged": true])
        XCTAssertGreaterThan(draws, 0)
        draws = 0
        sync.deleteTodo(todoID: "a")
        XCTAssertGreaterThan(draws, 0)
        withExtendedLifetime(watching) {}
    }

    // MARK: Marks

    func testOnlyAChangeThatHasWaitedIsMarked() async throws {
        let store = try await seeded()
        _ = try store.makeScalarPatchMutation(todoID: "a", fields: ["flagged": true])
        XCTAssertEqual(store.pendingTodoIDs, ["a"])
        XCTAssertTrue(store.waitingTodoIDs.isEmpty, "on its way as usual: no mark")
        store.refreshWaitingTodos(now: Date().addingTimeInterval(119))
        XCTAssertTrue(store.waitingTodoIDs.isEmpty)
        store.refreshWaitingTodos(now: Date().addingTimeInterval(121))
        XCTAssertEqual(store.waitingTodoIDs, ["a"])
    }

    /// Add a todo, then drag another at once: the drag waits for the add,
    /// and when it goes out it lists the whole list. Only the dragged todo
    /// is on its way.
    func testAMoveSentAfterAnAddLeavesTheRestOfTheListAlone() async throws {
        let store = try await seeded()
        let create = try AgendaCloudRecord.decodeMutation(
            store.makeCreateTodoMutation(projectID: project, text: "New")
        )
        let plan = try AgendaStructurePlanner.plan(
            todos: store.todos, movedID: "c", intent: .before("a")
        )
        try store.holdStructureEdit(
            projectID: project, updates: plan.updates, scopeIDs: plan.pendingTodoIDs
        )
        XCTAssertEqual(store.pendingTodoIDs, ["c", create.entityID])

        let accepted = AgendaMutationResultRecord(
            schemaVersion: agendaContractSchemaVersion,
            mutationID: create.mutationID,
            mutationFingerprint: AgendaSyncContract.fingerprint(mutation: create),
            deviceID: create.deviceID,
            entityID: create.entityID,
            outcome: .accept,
            reason: "accepted",
            canonicalRevision: 0,
            canonicalStructureRevision: 1
        )
        var records = try canonicals(structureRevision: 1, extra: (create.entityID, "New"))
        records.append(try AgendaCloudRecord.result(accepted))
        await store.applyFetchedCycle(cycle(records))
        XCTAssertEqual(store.releaseHeldStructureEdits().count, 1, "the move goes out")
        XCTAssertEqual(store.pendingTodoIDs, ["c"], "only what was moved")
    }

    // MARK: Adding in place

    func testAddingInPlaceShowsThereAndIsNotAMoveToUndo() async throws {
        let sync = try await controller()
        let undo = UndoManager()
        sync.undoManager = undo
        let below = try XCTUnwrap(sync.createTodo(projectID: project, text: "After a", at: .after("a")))
        XCTAssertEqual(order(sync.store), ["a", below, "b", "c"])
        let next = try XCTUnwrap(sync.createTodo(projectID: project, text: "Then", at: .after(below)))
        XCTAssertEqual(order(sync.store), ["a", below, next, "b", "c"])
        let child = try XCTUnwrap(sync.createTodo(projectID: project, text: "Under b", at: .childOf("b")))
        XCTAssertEqual(sync.store.todos.first { $0.id == child }?.parentID, "b")
        XCTAssertFalse(undo.canUndo)
        XCTAssertEqual(sync.store.heldStructureEdits().count, 1, "one move, after the adds")
    }

    // MARK: Where a drop lands

    func testAfterPutsATodoRightBelow() throws {
        let todos = [todo("a", 0), todo("b", 10), todo("c", 20)]
        XCTAssertEqual(try place(todos, "a", .after("b")), ["b", "a", "c"])
        XCTAssertEqual(try place(todos, "a", .after("c")), ["b", "c", "a"])
        XCTAssertThrowsError(try place(todos, "b", .after("a"))) {
            XCTAssertEqual($0 as? AgendaStructurePlannerError, .noChange)
        }
    }

    func testNextToAFinishedTodoLandsAmongTheOpenOnes() throws {
        let todos = [todo("a", 0), todo("done", 15, completed: true), todo("b", 10), todo("c", 20)]
        XCTAssertEqual(try place(todos, "a", .after("done")), ["b", "a", "c"])
        XCTAssertEqual(try place(todos, "a", .before("done")), ["b", "a", "c"])
    }

    func testDropZones() {
        let at = { AgendaRowDropZone.at(y: $0, height: 100, canNest: $1) }
        XCTAssertEqual(at(-20, true), .above)
        XCTAssertEqual(at(20, true), .above)
        XCTAssertEqual(at(50, true), .inside)
        XCTAssertEqual(at(80, true), .below)
        XCTAssertEqual(at(130, true), .below)
        XCTAssertEqual(at(40, false), .above)
        XCTAssertEqual(at(60, false), .below)
    }

    // MARK: Helpers

    private func place(
        _ todos: [TodoViewValue], _ id: String, _ intent: AgendaStructureDropIntent
    ) throws -> [String] {
        let updates = try AgendaStructurePlanner.updates(todos: todos, movedID: id, intent: intent)
        XCTAssertNil(AgendaStructurePlanner.contractViolation(updates, todos: todos))
        return updates.sorted { $0.displayOrder < $1.displayOrder }.map(\.stableID)
    }

    private func todo(_ id: String, _ order: Int, completed: Bool = false) -> TodoViewValue {
        TodoViewValue(
            id: id, projectID: project, parentID: nil, text: id, isBlocker: false,
            forLater: false, inProgress: false, flagged: false, awaitingReview: false,
            displayOrder: order, completed: completed, effort: nil, deadline: nil
        )
    }

    private func order(_ store: MobileAgendaStore) -> [String] {
        store.todos.filter { $0.parentID == nil }.sorted { $0.displayOrder < $1.displayOrder }.map(\.id)
    }

    /// The sample board's controller never starts a sync engine.
    private func controller() async throws -> MobileSyncController {
        let sync = MobileSyncController(sample: true)
        try await fill(sync.store)
        return sync
    }

    private func seeded() async throws -> MobileAgendaStore {
        let store = MobileAgendaStore(inMemory: true)
        try await fill(store)
        return store
    }

    private func fill(_ store: MobileAgendaStore) async throws {
        await store.applyFetchedCycle(cycle(try canonicals(structureRevision: 0)))
        store.applyBoardOrder(AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-31T11:00:00Z", rows: [:], chainedScalarEdits: true
        ))
    }

    private func cycle(_ records: [CKRecord]) -> AgendaCloudFetchCycle {
        AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
    }

    private func canonicals(
        structureRevision: Int, extra: (id: String, text: String)? = nil
    ) throws -> [CKRecord] {
        var todos = [todo("a", 0), todo("b", 10), todo("c", 20)]
        if let extra {
            todos.insert(todo(extra.id, -10), at: 0)
        }
        let encoder = JSONEncoder()
        let project = try AgendaLocalBoardRecords.projectRecord(ProjectViewValue(
            id: project, name: "P", category: "side_project", displayOrder: 0, northstars: []
        ))
        var records = [try AgendaCloudRecord.canonical(AgendaCanonicalRecordV2(
            entityKind: .project, stableID: self.project, revision: structureRevision,
            structureRevision: structureRevision,
            payloadJSON: String(decoding: try encoder.encode(project), as: UTF8.self)
        ))]
        for value in todos {
            records.append(try AgendaCloudRecord.canonical(AgendaCanonicalRecordV2(
                entityKind: .todo, stableID: value.id, revision: 0,
                payloadJSON: String(
                    decoding: try encoder.encode(AgendaLocalBoardRecords.todoRecord(value)), as: UTF8.self
                )
            )))
        }
        return records
    }
}
