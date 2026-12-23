import AgendaSyncCore
import CloudKit
import Darwin
import XCTest
@testable import Agenda

@_silgen_name("proc_pid_rusage")
private func agendaProcPidRusage(_ pid: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer) -> Int32

/// What a sync check costs on a big, long-lived board when nothing changed.
/// iOS reported gigabytes of writes a day, and stopped the app at background
/// launch, because each check reloaded every todo several times.
@MainActor
final class SyncChurnTests: XCTestCase {
    private static let todoCount = 2_500

    func testChecksThatFindNothingWriteNextToNothing() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("churn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("agenda.store")

        do {
            let seeding = MobileAgendaStore(storeURL: url)
            await seeding.applyFetchedCycle(cycle(try bigBoard()))
            XCTAssertEqual(seeding.todos.count, Self.todoCount)
        }

        // As a relaunch: nothing in memory yet.
        let clock = ContinuousClock()
        var opened: MobileAgendaStore?
        let launch = clock.measure { opened = MobileAgendaStore(storeURL: url) }
        let store = try XCTUnwrap(opened)
        let snapshot = AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-22T12:00:00+00:00", rows: ["side_project": ["project-0"]]
        )
        store.applyBoardOrder(snapshot)
        let before = store.todos

        let checks = 5
        let written = try logicalWrites()
        let started = clock.now
        for _ in 0..<checks {
            await store.applyFetchedCycle(cycle([]))
            store.applyBoardOrder(snapshot)
            _ = store.advanceRestores() + store.releaseHeldEdits()
                + store.releaseHeldDeletes() + store.releaseHeldStructureEdits()
        }
        let took = (clock.now - started) / checks
        let megabytes = Double(try logicalWrites() - written) / 1_048_576 / Double(checks)
        print("CHURN launch=\(launch) per-check=\(took) written-per-check=\(megabytes) MB")

        XCTAssertEqual(store.todos, before)
        XCTAssertLessThan(megabytes, 0.5)
    }

    func testTiesAndOrderSurviveARelaunch() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("agenda.store")
        let orders = [30, 10, 20, 10, 0]
        let store = MobileAgendaStore(storeURL: url)
        var records = [try AgendaCloudRecord.project(project())]
        for (index, order) in orders.enumerated() {
            records.append(try AgendaCloudRecord.todo(todo(index, order: order)))
        }
        await store.applyFetchedCycle(cycle(records))
        XCTAssertEqual(store.todos.map(\.displayOrder), [0, 10, 10, 20, 30])
        XCTAssertEqual(MobileAgendaStore(storeURL: url).todos, store.todos)
    }

    func testAChangedTodoShowsAfterQuietChecks() async throws {
        let store = MobileAgendaStore(inMemory: true)
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.project(project()),
            try AgendaCloudRecord.todo(todo(0, order: 0)),
        ]))
        await store.applyFetchedCycle(cycle([]))
        await store.applyFetchedCycle(cycle([
            try AgendaCloudRecord.todo(todo(0, order: 0, text: "Renamed")),
        ]))
        XCTAssertEqual(store.todos.map(\.text), ["Renamed"])
    }

    func testTimestampsInEachFormTheMacWrites() {
        let expected = Date(timeIntervalSince1970: 1_786_302_000)
        for raw in [
            "2026-08-09T19:00:00+00:00", "2026-08-09T19:00:00.000+00:00",
            "2026-08-09T19:00:00", "2026-08-09 19:00:00",
        ] {
            XCTAssertEqual(AgendaBoardPresentation.parseTimestamp(raw), expected, raw)
            XCTAssertEqual(AgendaBoardPresentation.parseTimestamp(raw), expected, "again: \(raw)")
        }
        XCTAssertNil(AgendaBoardPresentation.parseTimestamp("not a date"))
        XCTAssertNil(AgendaBoardPresentation.parseTimestamp("not a date"))
    }

    // MARK: Fixtures

    private func bigBoard() throws -> [CKRecord] {
        var records = [try AgendaCloudRecord.project(project())]
        let note = String(repeating: "What changed, and what is next. ", count: 36)
        for index in 0..<Self.todoCount {
            records.append(try AgendaCloudRecord.todo(todo(
                index, order: (index * 7_919) % Self.todoCount,
                completed: index % 4 != 0, note: note
            )))
        }
        return records
    }

    private func logicalWrites() throws -> UInt64 {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            agendaProcPidRusage(getpid(), RUSAGE_INFO_V4, UnsafeMutableRawPointer($0))
        }
        guard status == 0 else { throw XCTSkip("no write counter here") }
        return usage.ri_logical_writes
    }

    private func cycle(_ records: [CKRecord]) -> AgendaCloudFetchCycle {
        AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
    }

    private func project() throws -> AgendaProjectRecord {
        try decode([
            "stable_id": "project-0", "name": "Project", "category": "side_project",
            "display_order": 0, "notes": [], "northstars": [], "archived": false,
            "created_at": "2026-08-09T19:00:00+00:00", "updated_at": "2026-08-09T19:00:00+00:00",
        ])
    }

    private func todo(
        _ index: Int, order: Int, text: String? = nil,
        completed: Bool = false, note: String? = nil
    ) throws -> AgendaTodoRecord {
        try decode([
            "stable_id": "todo-\(index)", "project_stable_id": "project-0",
            "parent_stable_id": NSNull(), "text": text ?? "Todo \(index)", "is_blocker": false,
            "for_later": false, "in_progress": false, "flagged": false, "awaiting_review": false,
            "display_order": order, "completed": completed,
            "completed_at": completed ? "2026-08-09 19:00:00" : NSNull(),
            "notes": note.map { [["ts": "2026-08-09T19:00:00+00:00", "author": "me", "text": $0]] } ?? [],
            "effort": NSNull(), "deadline": NSNull(),
            "created_at": "2026-08-09T19:00:00+00:00", "updated_at": "2026-08-09T19:00:00+00:00",
        ])
    }

    private func decode<T: Decodable>(_ value: [String: Any]) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }
}
