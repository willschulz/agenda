import AgendaSyncCore
import XCTest
@testable import Agenda

/// Try a sample board: a made-up board in its own in-memory store, with no
/// sync engine, that a stand-in Mac confirms. It never reaches iCloud, never
/// mixes with the real board, and gives way to the real board.
@MainActor
final class SampleBoardTests: XCTestCase {
    func testSampleHasGenericContentOfEveryKind() async {
        let sample = MobileSyncController(sample: true)
        await sample.seedSample()
        let store = sample.store
        XCTAssertGreaterThanOrEqual(store.projects.count, 4)
        XCTAssertEqual(store.projects.map(\.id).sorted(), AgendaSampleBoardContent.projects.map(\.id).sorted())
        XCTAssertTrue(store.todos.contains { $0.parentID != nil }, "sub-todos")
        XCTAssertTrue(store.todos.contains { $0.deadline != nil }, "a deadline")
        XCTAssertTrue(store.todos.contains { $0.flagged && !$0.completed }, "an urgent flag")
        XCTAssertTrue(store.todos.contains { $0.inProgress }, "in progress")
        XCTAssertEqual(store.pendingMutationCount, 0)
        XCTAssertEqual(sample.status, MobileSyncController.sampleStatus)
    }

    func testSampleStoreIsInMemoryAndHasNoSyncEngine() async {
        let sample = MobileSyncController(sample: true)
        XCTAssertTrue(sample.isSample)
        XCTAssertTrue(sample.store.isInMemoryOnly)
        sample.start()
        await sample.seedSample()
        sample.syncNow()
        await sample.refresh()
        XCTAssertFalse(sample.hasSyncEngine, "start, sync and refresh never make a CloudKit engine")
    }

    /// Ticking, adding and editing work: the change shows at once, nothing
    /// is staged for iCloud, and the stand-in Mac confirms it.
    func testEditsStayLocalAndTheStandInMacConfirmsThem() async throws {
        let sample = MobileSyncController(sample: true)
        await sample.seedSample()
        let todo = try XCTUnwrap(sample.store.todos.first { $0.id == "start-1" })

        sample.setCompleted(todoID: todo.id, completed: true)
        let newID = try XCTUnwrap(sample.createTodo(projectID: "sample-start", text: "Something new"))
        sample.updateTodo(todoID: "web-1", fields: ["text": "Rewrite the About page (short)"])
        XCTAssertTrue(sample.store.todos.first { $0.id == todo.id }?.completed == true, "shown at once")
        XCTAssertTrue(sample.store.todos.contains { $0.id == newID })
        XCTAssertGreaterThan(sample.store.pendingMutationCount, 0)

        try await waitUntil(timeout: 12) { sample.store.pendingMutationCount == 0 }
        XCTAssertFalse(sample.hasSyncEngine, "no change ever went to an engine")
        XCTAssertTrue(sample.store.todos.first { $0.id == todo.id }?.completed == true)
        XCTAssertEqual(sample.store.todos.first { $0.id == newID }?.text, "Something new")
        XCTAssertEqual(sample.store.todos.first { $0.id == "web-1" }?.text, "Rewrite the About page (short)")
        XCTAssertEqual(sample.status, MobileSyncController.sampleStatus)

        // A second change to the same todo goes too.
        sample.setCompleted(todoID: todo.id, completed: false)
        try await waitUntil(timeout: 12) { sample.store.pendingMutationCount == 0 }
        XCTAssertTrue(sample.store.todos.first { $0.id == todo.id }?.completed == false)
    }

    func testSettingsChangedOnTheSampleStick() async throws {
        let sample = MobileSyncController(sample: true)
        await sample.seedSample()
        sample.setSetting(AgendaBoardSettingName.dailyGoal, .int(9))
        XCTAssertEqual(sample.store.settings.dailyGoal, 9)
        try await waitUntil(timeout: 12) { sample.store.pendingMutationCount == 0 }
        XCTAssertEqual(sample.store.settings.dailyGoal, 9, "kept after the stand-in Mac confirms")
    }

    // MARK: The real board

    func testSampleNeverTouchesTheRealStore() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sample-isolation-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        let live = MobileAgendaStore(storeURL: url)
        try await AgendaLocalBoardRecords.load(
            live,
            projects: [ProjectViewValue(id: "real", name: "Real project", category: "top_of_mind",
                                        displayOrder: 0, northstars: [])],
            todos: [],
            boardOrder: AgendaBoardOrderSnapshot(generatedAt: "2026-12-01T00:00:00Z", rows: [:])
        )
        XCTAssertFalse(live.isInMemoryOnly)

        let sample = MobileSyncController(sample: true)
        await sample.seedSample()
        XCTAssertFalse(sample.store === live)
        sample.createTodo(projectID: "sample-start", text: "Only on the sample")
        try await waitUntil(timeout: 12) { sample.store.pendingMutationCount == 0 }

        XCTAssertEqual(live.projects.map(\.id), ["real"])
        XCTAssertTrue(live.todos.isEmpty)
        XCTAssertEqual(live.pendingMutationCount, 0)
        let reopened = MobileAgendaStore(storeURL: url)
        XCTAssertEqual(reopened.projects.map(\.id), ["real"], "nothing of the sample on disk")
        XCTAssertFalse(sample.store.projects.contains { $0.id == "real" })
    }

    func testRealBoardTakesPrecedence() async {
        let samples = AgendaSampleBoard()
        let opened = await samples.open(liveHasBoard: true)
        XCTAssertFalse(opened, "a real board is never replaced by the sample")
        XCTAssertNil(samples.sample)

        let openedWhileWaiting = await samples.open(liveHasBoard: false)
        XCTAssertTrue(openedWhileWaiting)
        XCTAssertNotNil(samples.sample)
        XCTAssertFalse(samples.liveBoardReady)

        // The Mac's board arrives: offered, not swapped in mid-edit.
        samples.liveBoardChanged(hasBoard: true)
        XCTAssertTrue(samples.liveBoardReady)
        XCTAssertNotNil(samples.sample)

        samples.exit()
        XCTAssertNil(samples.sample)
        XCTAssertFalse(samples.liveBoardReady)
        samples.liveBoardChanged(hasBoard: true)
        XCTAssertFalse(samples.liveBoardReady, "nothing to offer with no sample open")
    }

    func testExitDiscardsTheSample() async throws {
        let samples = AgendaSampleBoard()
        await samples.open(liveHasBoard: false)
        let first = try XCTUnwrap(samples.sample)
        let id = try XCTUnwrap(first.createTodo(projectID: "sample-start", text: "Gone after exit"))
        XCTAssertTrue(first.store.todos.contains { $0.id == id })

        samples.exit()
        XCTAssertNil(samples.sample)

        await samples.open(liveHasBoard: false)
        let second = try XCTUnwrap(samples.sample)
        XCTAssertFalse(second === first, "a fresh sample")
        XCTAssertFalse(second.store.todos.contains { $0.text == "Gone after exit" })
        XCTAssertEqual(second.store.pendingMutationCount, 0)
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out")
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}
