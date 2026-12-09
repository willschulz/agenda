import AgendaSyncCore
import XCTest
@testable import Agenda

@MainActor
final class BoardSettingsTests: XCTestCase {
    private func snapshot(
        _ at: String, goal: Int = 8, points: Bool = true, retire: Int = 24
    ) -> AgendaBoardOrderSnapshot {
        AgendaBoardOrderSnapshot(
            generatedAt: at, rows: [:], pointsEnabled: points, dailyGoal: goal,
            settings: AgendaBoardSettings(
                velGoal: 1.5, retireHours: retire, ipEffortLimit: 13, boardSort: "activity"
            )
        )
    }

    func testMacSettingsArrive() {
        let store = MobileAgendaStore(inMemory: true)
        XCTAssertFalse(store.settings.fromMac)
        store.applyBoardOrder(snapshot("2026-12-09T10:00:00Z", retire: 48))
        XCTAssertTrue(store.settings.fromMac)
        XCTAssertEqual(store.settings.retireHours, 48)
        XCTAssertEqual(store.settings.velGoal, 1.5)
    }

    func testChangeShowsAtOnceAndStaysPendingUntilTheMacShowsIt() throws {
        let store = MobileAgendaStore(inMemory: true)
        store.applyBoardOrder(snapshot("2026-12-09T10:00:00Z"))
        _ = try store.makeSettingMutation(name: "daily_goal", value: .int(12))
        _ = try store.makeSettingMutation(name: "points_enabled", value: .bool(false))
        // Shown here at once, including on the board.
        XCTAssertEqual(store.dailyGoal, 12)
        XCTAssertFalse(store.pointsEnabled)
        XCTAssertEqual(store.pendingSettings["daily_goal"], .int(12))
        XCTAssertEqual(store.pendingMutationCount, 2)
        XCTAssertTrue(store.pendingTodoIDs.isEmpty)

        // A board order without the change keeps it pending (and shown)...
        store.applyBoardOrder(snapshot("2026-12-09T10:01:00Z"))
        XCTAssertEqual(store.dailyGoal, 12)
        XCTAssertEqual(store.pendingMutationCount, 2)
        // ...and one with it clears it.
        store.applyBoardOrder(snapshot("2026-12-09T10:02:00Z", goal: 12, points: false))
        XCTAssertTrue(store.pendingSettings.isEmpty)
        XCTAssertEqual(store.pendingMutationCount, 0)
        XCTAssertEqual(store.dailyGoal, 12)
        XCTAssertFalse(store.pointsEnabled)
    }

    func testSettingValuesReadBackFromTheirPayload() {
        XCTAssertEqual(AgendaSettingValue.from(payload: #"{"value":1.5}"#, name: "vel_goal"), .double(1.5))
        XCTAssertEqual(AgendaSettingValue.from(payload: #"{"value":2}"#, name: "vel_goal"), .double(2))
        XCTAssertEqual(AgendaSettingValue.from(payload: #"{"value":36}"#, name: "retire_hours"), .int(36))
        XCTAssertEqual(AgendaSettingValue.from(payload: #"{"value":false}"#, name: "points_enabled"), .bool(false))
        XCTAssertEqual(AgendaSettingValue.from(payload: #"{"value":"manual"}"#, name: "board_sort"), .text("manual"))
        XCTAssertNil(AgendaSettingValue.from(payload: #"{"value":"x"}"#, name: "points_enabled"))
    }
}
