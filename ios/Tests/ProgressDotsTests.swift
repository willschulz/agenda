import AgendaSyncCore
import XCTest
@testable import Agenda

@MainActor
final class ProgressDotsTests: XCTestCase {
    func testBoardOrderCarriesGoalOverridesAndRunning() {
        let store = MobileAgendaStore(inMemory: true)
        XCTAssertEqual(store.dailyGoal, 10)
        store.applyBoardOrder(AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-08T10:00:00Z", rows: [:], dailyGoal: 6,
            dayOverrides: ["2026-12-24"], runningTodoIDs: ["t1"]
        ))
        XCTAssertEqual(store.dailyGoal, 6)
        XCTAssertEqual(store.dayOverrides, ["2026-12-24"])
        XCTAssertEqual(store.runningTodoIDs, ["t1"])
    }

    func testDayChangeStaysPendingUntilTheMacShowsIt() throws {
        let store = MobileAgendaStore(inMemory: true)
        _ = try store.makeDayOverrideMutation(date: "2026-12-24", overridden: true)
        XCTAssertEqual(store.pendingDayOverrides, ["2026-12-24": true])
        XCTAssertEqual(store.pendingMutationCount, 1)
        XCTAssertFalse(store.pendingTodoIDs.contains("2026-12-24"))

        // A board order that doesn't show it yet keeps it pending...
        store.applyBoardOrder(AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-08T10:00:00Z", rows: [:], dayOverrides: []
        ))
        XCTAssertEqual(store.pendingDayOverrides, ["2026-12-24": true])
        // ...and one that does clears it.
        store.applyBoardOrder(AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-08T10:01:00Z", rows: [:], dayOverrides: ["2026-12-24"]
        ))
        XCTAssertTrue(store.pendingDayOverrides.isEmpty)
        XCTAssertEqual(store.pendingMutationCount, 0)
        XCTAssertEqual(store.dayOverrides, ["2026-12-24"])
    }

    func testHistoryCountsPointsLikeTheMac() {
        let now = Date()
        let stamp = ISO8601DateFormatter().string(from: now)
        func done(_ id: String, effort: Int?, parent: String? = nil) -> TodoViewValue {
            TodoViewValue(
                id: id, projectID: "p", parentID: parent, text: id, isBlocker: false,
                forLater: false, inProgress: false, flagged: false, awaitingReview: false,
                displayOrder: 0, completed: true, effort: effort, deadline: nil,
                completedAt: stamp
            )
        }
        let todos = [done("big", effort: 5), done("plain", effort: nil),
                     done("a", effort: 1, parent: "big"), done("b", effort: 1, parent: "big")]
        let project = ProjectViewValue(
            id: "p", name: "Project", category: "top_of_mind", displayOrder: 0, northstars: []
        )
        let key = AgendaProgressHistory.key(now)

        let points = AgendaProgressHistory(todos: todos, projects: [project], pointsEnabled: true)
        XCTAssertEqual(points.effortByDay[key], 7.25)  // 5 + 1 + 1 + 0.25 unpointed
        let big = points.itemsByDay[key]?.first { $0.id == "big" }
        XCTAssertEqual(big?.subtaskCount, 2)
        XCTAssertEqual(big?.projectName, "Project")

        let tasks = AgendaProgressHistory(todos: todos, projects: [project], pointsEnabled: false)
        XCTAssertEqual(tasks.effortByDay[key], 4)
    }
}
