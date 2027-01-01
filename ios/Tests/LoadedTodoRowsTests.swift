import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

/// The store reads its todo rows once and keeps them, so checks for news
/// don't freeze typing on a big board. What it shows must stay what a
/// relaunch would read from disk.
@MainActor
final class LoadedTodoRowsTests: XCTestCase {
    private let project = "project-0"

    func testKeptRowsMatchWhatARelaunchReads() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rows-\(UUID().uuidString).store")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
        }
        let store = MobileAgendaStore(storeURL: url)
        let first = try (0..<30).map { try todoRecord("t\($0)", "Todo \($0)", order: $0) }
        await store.applyFetchedCycle(cycle([try projectRecord()] + first))
        XCTAssertEqual(store.todos.count, 30)
        try assertSameAfterRelaunch(store, url, "first sync")

        // The Mac adds one, renames one, and moves one under another.
        await store.applyFetchedCycle(cycle([
            try todoRecord("new", "Added on the Mac", order: 99),
            try todoRecord("t1", "Renamed", order: 1),
            try todoRecord("t2", "Todo 2", order: 0, parent: "t1"),
        ]))
        XCTAssertEqual(store.todos.count, 31)
        XCTAssertEqual(store.todos.first { $0.id == "t1" }?.text, "Renamed")
        XCTAssertEqual(store.todos.first { $0.id == "t2" }?.parentID, "t1")
        try assertSameAfterRelaunch(store, url, "add, rename, move")

        // It deletes one that came with the first sync and the one added since.
        let deletions = try ["t5", "new"].map {
            try AgendaCloudRecord.tombstone(AgendaTombstoneRecord(
                entityKind: .todo, stableID: $0, revision: 5,
                deletedAt: "2026-12-31T12:00:00+00:00"
            ))
        }
        await store.applyFetchedCycle(cycle(deletions))
        XCTAssertEqual(store.todos.count, 29)
        XCTAssertFalse(store.todos.contains { $0.id == "t5" || $0.id == "new" })
        try assertSameAfterRelaunch(store, url, "deletes")

        // A change made here, still waiting for the Mac.
        _ = try store.makeScalarPatchMutation(todoID: "t3", fields: ["text": "Changed here"])
        XCTAssertEqual(store.todos.first { $0.id == "t3" }?.text, "Changed here")
        try assertSameAfterRelaunch(store, url, "a change made here")
    }

    private func assertSameAfterRelaunch(
        _ store: MobileAgendaStore, _ url: URL, _ step: String
    ) throws {
        let relaunched = MobileAgendaStore(storeURL: url)
        XCTAssertEqual(
            store.todos.sorted { $0.id < $1.id }, relaunched.todos.sorted { $0.id < $1.id }, step
        )
        XCTAssertEqual(store.pendingTodoIDs, relaunched.pendingTodoIDs, step)
    }

    private func cycle(_ records: [CKRecord]) -> AgendaCloudFetchCycle {
        AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
    }

    private func projectRecord() throws -> CKRecord {
        try AgendaCloudRecord.project(AgendaLocalBoardRecords.projectRecord(ProjectViewValue(
            id: project, name: "P", category: "side_project", displayOrder: 0, northstars: []
        )))
    }

    private func todoRecord(
        _ id: String, _ text: String, order: Int, parent: String? = nil
    ) throws -> CKRecord {
        try AgendaCloudRecord.todo(AgendaLocalBoardRecords.todoRecord(TodoViewValue(
            id: id, projectID: project, parentID: parent, text: text, isBlocker: false,
            forLater: false, inProgress: false, flagged: false, awaitingReview: false,
            displayOrder: order, completed: false, effort: nil, deadline: nil
        )))
    }
}
