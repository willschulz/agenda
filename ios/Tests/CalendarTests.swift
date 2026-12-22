import AgendaSyncCore
import CloudKit
import XCTest
@testable import Agenda

/// Calendar (an iPhone Labs switch, docs/features/calendar.md): a todo's
/// planned day, synced as `scheduled_date`. It comes in the todo's canonical
/// payload or, for todos whose canonical predates it, from the board order's
/// `scheduled_dates` map; the map's presence says the Mac takes the field in
/// this phone's edits.
@MainActor
final class CalendarTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: AgendaCalendarLab.key)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: AgendaCalendarLab.key)
        super.tearDown()
    }

    // MARK: Off

    /// Off by default. A store fed by a current Mac (planned days in the
    /// payloads and the map) shows the board as before: the planned day is
    /// carried on the value, but nothing the phone sends without the switch
    /// carries `scheduled_date` (the details sheet's changes, every status
    /// edit), and the board order's other fields read as before.
    func test_calendar_off_unchanged() async throws {
        XCTAssertFalse(AgendaCalendarLab.isOn)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "agenda.labs.calendar"))
        let store = try await seededStore(payloadDays: [0: "2026-12-22"])
        store.applyBoardOrder(snapshot(days: ["todo-1": "2026-12-23"]))
        let todo = try XCTUnwrap(store.todos.first { $0.id == "todo-0" })
        // The details sheet, unchanged by the person, sends nothing; any edit
        // it makes leaves the day out.
        let values = AgendaTodoEditValues(todo: todo)
        XCTAssertTrue(values.changes(from: values).isEmpty)
        var edited = values
        edited.text = "Renamed"
        edited.deadline = "2026-12-30"
        XCTAssertEqual(Set(edited.changes(from: values).keys), ["text", "deadline"])
        // The every-field save older builds use has no day either.
        XCTAssertNil(MobileAgendaStore.todoUpdateFields(values)["scheduled_date"])
        // The rest of the board order is read as before.
        XCTAssertTrue(store.chainedEditsSupported)
    }

    // MARK: Mac to iPhone

    func testPayloadDayShowsAndNullMeansNotPlanned() async throws {
        let store = try await seededStore(payloadDays: [0: "2026-12-22"], unplanned: [1])
        store.applyBoardOrder(snapshot(days: ["todo-1": "2026-12-24", "todo-2": "2026-12-25"]))
        XCTAssertEqual(day(store, "todo-0"), "2026-12-22")
        // The Mac said "not planned" in the payload: the map doesn't override it.
        XCTAssertNil(day(store, "todo-1"))
        // No key in the payload (a canonical from before it): the map fills in.
        XCTAssertEqual(day(store, "todo-2"), "2026-12-25")
    }

    func testSupportFollowsTheBoardOrderMap() async throws {
        let store = try await seededStore(payloadDays: [:])
        XCTAssertFalse(store.scheduledDatesSupported)
        store.applyBoardOrder(snapshot(days: nil, at: "2026-12-21T12:00:00Z"))
        XCTAssertFalse(store.scheduledDatesSupported, "an older Mac sends no map")
        store.applyBoardOrder(snapshot(days: [:], at: "2026-12-21T12:01:00Z"))
        XCTAssertTrue(store.scheduledDatesSupported, "an empty map still means a current Mac")
        XCTAssertTrue(store.todos.allSatisfy { $0.scheduledDate == nil })
    }

    func testMapChangeUpdatesTheBoard() async throws {
        let store = try await seededStore(payloadDays: [:])
        store.applyBoardOrder(snapshot(days: [:], at: "2026-12-21T12:00:00Z"))
        XCTAssertNil(day(store, "todo-0"))
        store.applyBoardOrder(snapshot(days: ["todo-0": "2026-12-22"], at: "2026-12-21T12:01:00Z"))
        XCTAssertEqual(day(store, "todo-0"), "2026-12-22")
    }

    // MARK: iPhone to Mac

    func testPlanningSendsOnlyTheDayAndShowsAtOnce() async throws {
        let store = try await seededStore(payloadDays: [:], unplanned: [0])
        store.applyBoardOrder(snapshot(days: [:]))
        let record = try store.makeScalarPatchMutation(
            todoID: "todo-0", fields: ["scheduled_date": "2026-12-22"]
        )
        let mutation = try AgendaCloudRecord.decodeMutation(record)
        let raw = try XCTUnwrap(mutation.proposedPayload)
        let object = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        let payload = try XCTUnwrap(object as? [String: Any])
        XCTAssertEqual(payload.keys.sorted(), ["scheduled_date"])
        XCTAssertEqual(payload["scheduled_date"] as? String, "2026-12-22")
        XCTAssertEqual(day(store, "todo-0"), "2026-12-22", "pending, shown at once")
        // Taking it off the day sends null.
        _ = try store.makeScalarPatchMutation(todoID: "todo-0", fields: ["scheduled_date": NSNull()])
        XCTAssertNil(day(store, "todo-0"))
    }

    func testOtherEditsKeepThePlannedDay() async throws {
        let store = try await seededStore(payloadDays: [0: "2026-12-22"])
        _ = try store.makeScalarPatchMutation(todoID: "todo-0", fields: ["in_progress": true])
        _ = try store.makeCompletionMutation(todoID: "todo-0", completed: true)
        let shown = try XCTUnwrap(store.todos.first { $0.id == "todo-0" })
        XCTAssertTrue(shown.completed)
        XCTAssertEqual(shown.scheduledDate, "2026-12-22")
    }

    func testDetailsSheetSendsTheDayOnlyWhenChanged() {
        let todo = value(day: "2026-12-22")
        let original = AgendaTodoEditValues(todo: todo)
        var edited = original
        XCTAssertNil(edited.changes(from: original)["scheduled_date"])
        edited.scheduledDate = "2026-12-23"
        XCTAssertEqual(edited.changes(from: original)["scheduled_date"] as? String, "2026-12-23")
        edited.scheduledDate = nil
        XCTAssertTrue(edited.changes(from: original)["scheduled_date"] is NSNull)
    }

    func testUndoPutsTheDayBack() {
        let todo = value(day: "2026-12-22")
        let inverse = AgendaUndo.inverseFields(of: ["scheduled_date": "2026-12-25"], before: todo)
        XCTAssertEqual(inverse["scheduled_date"] as? String, "2026-12-22")
        let unplanned = value(day: nil)
        XCTAssertTrue(
            AgendaUndo.inverseFields(of: ["scheduled_date": "2026-12-25"], before: unplanned)["scheduled_date"]
                is NSNull
        )
        XCTAssertEqual(AgendaUndo.verb(for: ["scheduled_date": "2026-12-25"], before: unplanned), "Plan")
        XCTAssertEqual(AgendaUndo.verb(for: ["scheduled_date": NSNull()], before: todo), "Take Off Day")
    }

    // MARK: The calendar's numbers and words

    func testModelCountsDonePlannedAndAlsoFinished() {
        let today = AgendaDay.today()
        let finishedPlanned = value(id: "a", day: today, effort: 3, completedAt: Date())
        let openPlanned = value(id: "b", day: today, effort: 5)
        let unpointed = value(id: "c", day: today, effort: nil)
        let finishedElsewhere = value(id: "d", day: nil, effort: 2, completedAt: Date())
        let todos = [finishedPlanned, openPlanned, unpointed, finishedElsewhere]
        let projects = [ProjectViewValue(
            id: "p", name: "Project", category: "side_project", displayOrder: 0, northstars: []
        )]
        let model = AgendaCalendarModel(
            todos: todos, projects: projects,
            history: AgendaProgressHistory(todos: todos, projects: projects, pointsEnabled: true),
            pointsEnabled: true, dailyGoal: 8, dayOverrides: [], pendingDayOverrides: [:]
        )
        XCTAssertEqual(model.done(today), 5)
        XCTAssertEqual(model.plannedOpenPoints(today), 5.25)
        XCTAssertEqual(model.planned(today).map { $0.id }, ["b", "c", "a"], "open first, finished last")
        XCTAssertEqual(model.alsoFinished(today).map { $0.id }, ["d"])
    }

    func testDayOffFollowsWeekendsAndOverrides() {
        let model = AgendaCalendarModel(
            todos: [], projects: [],
            history: AgendaProgressHistory(todos: [], projects: [], pointsEnabled: true),
            pointsEnabled: true, dailyGoal: 8,
            dayOverrides: ["2026-12-22"], pendingDayOverrides: ["2026-12-26": true]
        )
        XCTAssertFalse(model.isDayOff("2026-12-21"))  // Monday
        XCTAssertTrue(model.isDayOff("2026-12-22"))   // a Tuesday marked off
        XCTAssertTrue(model.isDayOff("2026-12-27"))   // Sunday
        XCTAssertFalse(model.isDayOff("2026-12-26"))  // a Saturday being marked a workday
    }

    func testShortAndLongLabelsMatchTheMac() {
        let now = AgendaDay.date("2026-12-21")!  // a Monday
        XCTAssertEqual(AgendaDay.short("2026-12-21", now: now), "Today")
        XCTAssertEqual(AgendaDay.short("2026-12-22", now: now), "Tmrw")
        XCTAssertEqual(AgendaDay.short("2026-12-20", now: now), "Yest.")
        XCTAssertEqual(AgendaDay.long("2026-12-22", now: now), "Tomorrow")
        XCTAssertEqual(AgendaDay.relative("2026-12-24", now: now), "In 3 days")
        XCTAssertEqual(AgendaDay.relative("2026-12-19", now: now), "2 days ago")
        XCTAssertEqual(AgendaDay.adding(11, to: "2026-12-21"), "2027-01-01")
        XCTAssertEqual(AgendaDay.key(AgendaDay.gridStart(month: AgendaDay.date("2026-12-15")!)), "2026-11-29")
        XCTAssertEqual(AgendaDay.key(AgendaDay.weekStart(now)), "2026-12-20")
    }

    func testDateLabelSaysBothDates() {
        var todo = value(day: AgendaDay.today())
        XCTAssertEqual(AgendaTodoDateLabel.spoken(todo), "Planned for Today")
        todo = value(day: nil)
        XCTAssertEqual(AgendaTodoDateLabel.spoken(todo), "Plan for a day or set a deadline")
    }

    // MARK: Fixtures

    private func day(_ store: MobileAgendaStore, _ id: String) -> String? {
        store.todos.first { $0.id == id }?.scheduledDate
    }

    private func value(
        id: String = "t", day: String?, effort: Int? = nil, completedAt: Date? = nil
    ) -> TodoViewValue {
        TodoViewValue(
            id: id, projectID: "p", parentID: nil, text: "Todo \(id)",
            isBlocker: false, forLater: false, inProgress: false, flagged: false,
            awaitingReview: false, displayOrder: 0, completed: completedAt != nil,
            effort: effort, deadline: nil,
            completedAt: completedAt.map { ISO8601DateFormatter().string(from: $0) },
            scheduledDate: day
        )
    }

    /// `payloadDays`: planned days in the payload; `unplanned`: payloads
    /// carrying `scheduled_date: null`; the rest carry no key (older Macs).
    private func seededStore(
        payloadDays: [Int: String], unplanned: Set<Int> = []
    ) async throws -> MobileAgendaStore {
        let store = MobileAgendaStore(inMemory: true)
        var records = [try AgendaCloudRecord.project(project())]
        for index in 0..<3 {
            var value = todoJSON(index)
            if let day = payloadDays[index] { value["scheduled_date"] = day }
            if unplanned.contains(index) { value["scheduled_date"] = NSNull() }
            let payload = try JSONSerialization.data(withJSONObject: value)
            records.append(try AgendaCloudRecord.canonical(
                AgendaCanonicalRecordV2(
                    entityKind: .todo,
                    stableID: "todo-\(index)",
                    revision: 1,
                    payloadJSON: String(decoding: payload, as: UTF8.self)
                )
            ))
        }
        await store.applyFetchedCycle(
            AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
        )
        return store
    }

    private func snapshot(
        days: [String: String]?, at time: String = "2026-12-21T12:00:00Z"
    ) -> AgendaBoardOrderSnapshot {
        AgendaBoardOrderSnapshot(
            generatedAt: time, rows: [:],
            chainedScalarEdits: true, scheduledDates: days
        )
    }

    private func project() throws -> AgendaProjectRecord {
        let value: [String: Any] = [
            "stable_id": "project-0", "name": "Project 0",
            "category": "side_project", "display_order": 0,
            "notes": [], "northstars": [], "archived": false,
            "created_at": "2026-08-09T19:00:00+00:00",
            "updated_at": "2026-08-09T19:00:00+00:00",
        ]
        return try JSONDecoder().decode(
            AgendaProjectRecord.self,
            from: JSONSerialization.data(withJSONObject: value)
        )
    }

    private func todoJSON(_ index: Int) -> [String: Any] {
        [
            "stable_id": "todo-\(index)", "project_stable_id": "project-0",
            "parent_stable_id": NSNull(), "text": "Todo \(index)",
            "is_blocker": false, "for_later": false, "in_progress": false,
            "flagged": false, "awaiting_review": false, "display_order": index,
            "completed": false, "completed_at": NSNull(), "notes": [],
            "effort": NSNull(), "deadline": NSNull(),
            "created_at": "2026-08-09T19:00:00+00:00",
            "updated_at": "2026-08-09T19:00:00+00:00",
        ]
    }
}
