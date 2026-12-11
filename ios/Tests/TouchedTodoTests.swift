import AgendaSyncCore
import XCTest
@testable import Agenda

/// Touched todos (worked on, not finished, nobody on them now) ride on the
/// Mac's board order and get the Mac's quiet look below every other status.
@MainActor
final class TouchedTodoTests: XCTestCase {
    private func todo(
        _ id: String, inProgress: Bool = false, flagged: Bool = false,
        awaitingReview: Bool = false, completed: Bool = false
    ) -> TodoViewValue {
        TodoViewValue(
            id: id, projectID: "p", parentID: nil, text: id, isBlocker: false,
            forLater: false, inProgress: inProgress, flagged: flagged,
            awaitingReview: awaitingReview, displayOrder: 0, completed: completed,
            effort: nil, deadline: nil
        )
    }

    func testBoardOrderCarriesTouchedTodos() {
        let store = MobileAgendaStore(inMemory: true)
        store.applyBoardOrder(AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-08T10:00:00Z", rows: [:], touchedTodoIDs: ["t1", "t2"]
        ))
        XCTAssertEqual(store.touchedTodoIDs, ["t1", "t2"])
        // An older Mac's snapshot carries none: nothing shows as touched.
        store.applyBoardOrder(AgendaBoardOrderSnapshot(
            generatedAt: "2026-12-08T10:01:00Z", rows: [:], runningTodoIDs: ["t1"]
        ))
        XCTAssertEqual(store.touchedTodoIDs, [])
        XCTAssertEqual(store.runningTodoIDs, ["t1"])
    }

    func testTouchedShowsOnlyBelowEveryOtherStatus() {
        let todos = [
            todo("open"), todo("touched"), todo("running"), todo("working", inProgress: true),
            todo("done", completed: true), todo("flagged", flagged: true),
            todo("review", awaitingReview: true),
        ]
        let touchedIDs: Set = ["touched", "running", "working", "done", "flagged", "review"]
        let marked = ContentView.markRunning(todos, ["running"], touched: touchedIDs)
        let shows = Dictionary(uniqueKeysWithValues: marked.map { ($0.id, $0.showsTouched) })
        XCTAssertEqual(shows, [
            "open": false, "touched": true, "running": false, "working": false,
            "done": false, "flagged": false, "review": false,
        ])
        XCTAssertTrue(marked.first { $0.id == "running" }!.showsRunning)
        XCTAssertEqual(
            AgendaRowTint.background(for: marked.first { $0.id == "touched" }!),
            AgendaPalette.touchedBackground
        )
        XCTAssertNil(AgendaRowTint.bar(for: marked.first { $0.id == "touched" }!))
    }
}
