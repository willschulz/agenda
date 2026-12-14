#if DEBUG
import AgendaSyncCore
import Foundation

import CloudKit

/// Sample board for simulators and screenshots (Debug builds, launched with
/// AGENDA_PREVIEW_DATA=1). It is loaded into an in-memory offline store as if
/// it had come from the Mac, so edits on the board run the real pipeline:
/// they show at once and stay pending, since no Mac is there to confirm.
enum AgendaPreviewData {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["AGENDA_PREVIEW_DATA"] == "1"
            || UserDefaults.standard.bool(forKey: "AgendaPreviewData")
    }

    @MainActor
    static func seed(_ store: MobileAgendaStore) async {
        do {
            let (bulkProjects, bulkTodos) = bulk(UserDefaults.standard.integer(forKey: "AgendaPreviewBulk"))
            let records = try (projects + bulkProjects).map { try AgendaCloudRecord.project(projectRecord($0)) }
                + (todos + history + bulkTodos).map { try AgendaCloudRecord.todo(todoRecord($0)) }
            await store.applyFetchedCycle(
                AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
            )
            // What the Mac adds to its board order: the daily goal, one
            // weekday marked as a holiday, a todo an agent is working on, and
            // todos worked on before and left unfinished.
            store.applyBoardOrder(AgendaBoardOrderSnapshot(
                generatedAt: ISO8601DateFormatter().string(from: Date()),
                rows: [:],
                dailyGoal: 8,
                dayOverrides: [holiday],
                runningTodoIDs: ["paper-3"],
                settings: AgendaBoardSettings(
                    velGoal: 1.5, retireHours: 24, boardSort: "activity"
                ),
                // Worked on, not finished; paper-1 is in progress, so it
                // shows as in progress rather than touched.
                touchedTodoIDs: ["paper-1", "paper-4", "site-3"],
                // A current Mac: a todo takes several changes in a row.
                // `-AgendaPreviewOldMac YES` plays one from before that.
                chainedScalarEdits: UserDefaults.standard.bool(forKey: "AgendaPreviewOldMac")
                    ? nil : true
            ))
            AgendaUsagePreviewData.seed(store)
        } catch {
            print("AgendaMobile: preview seed failed: \(error)")
        }
    }

    /// `-AgendaPreviewMacConfirms YES`: a stand-in Mac that confirms every
    /// change a moment after it's made (Learn Agenda's walkthrough).
    static var macConfirms: Bool {
        isEnabled && UserDefaults.standard.bool(forKey: "AgendaPreviewMacConfirms")
    }

    @MainActor
    static func confirmPending(_ store: MobileAgendaStore) async {
        do {
            let now = ISO8601DateFormatter().string(from: Date())
            let records = try store.todos.map { todo -> CKRecord in
                var value = todo
                if value.completed, value.completedAt == nil { value.completedAt = now }
                return try AgendaCloudRecord.todo(todoRecord(value))
            }
            await store.previewAcceptPendingMutations(records: records)
        } catch {
            print("AgendaMobile: preview confirm failed: \(error)")
        }
    }

    /// `-AgendaPreviewSyncIssue <kind>`: play a sync condition the
    /// simulator can't produce (it has no Airplane Mode or iCloud here).
    /// Kinds: offline, serviceDown, notSignedIn, accountNeedsAttention,
    /// storageFull, failed. With offline, `-AgendaPreviewReconnectAfter N`
    /// brings the network back after N seconds.
    @MainActor
    static func playSyncIssue(_ sync: MobileSyncController) {
        let defaults = UserDefaults.standard
        guard isEnabled, let kind = defaults.string(forKey: "AgendaPreviewSyncIssue") else {
            return
        }
        let store = sync.store
        switch kind {
        case "offline":
            sync.networkPathChanged(reachable: false)
            let after = defaults.double(forKey: "AgendaPreviewReconnectAfter")
            if after > 0 {
                Task {
                    try? await Task.sleep(for: .seconds(after))
                    sync.networkPathChanged(reachable: true)
                }
            }
        case "serviceDown":
            store.noteSyncIssue(
                .serviceUnavailable,
                detail: "preview",
                now: Date().addingTimeInterval(-AgendaSyncIssueTracker.serviceOutageNoticeAfter)
            )
        case "notSignedIn":
            store.noteSyncIssue(.notSignedIn, detail: "preview")
        case "accountNeedsAttention":
            store.noteSyncIssue(.accountNeedsAttention, detail: "preview")
        case "storageFull":
            store.noteSyncIssue(.storageFull, detail: "preview")
        case "failed":
            Task { await store.reportSyncError("CloudKit save failed: The record could not be saved.") }
        default:
            break
        }
    }

    /// `-AgendaPreviewBulk N`: N more projects of 12 todos each, spread
    /// over the rows, for checking the board at a real board's size.
    private static func bulk(_ count: Int) -> ([ProjectViewValue], [TodoViewValue]) {
        guard count > 0 else { return ([], []) }
        let rows = ["top_of_mind", "in_development", "near_publication", "early_stage", "side_project"]
        var projects: [ProjectViewValue] = []
        var todos: [TodoViewValue] = []
        for index in 0..<count {
            let id = "bulk-\(index)"
            projects.append(project(id, "Project \(index + 1)", category: rows[index % rows.count], order: 100 + index))
            for item in 0..<12 {
                todos.append(todo(
                    "\(id)-\(item)", id,
                    "Sample task \(item + 1) for project \(index + 1), long enough to wrap onto a second line",
                    inProgress: item == 1, flagged: item == 3, effort: item % 4 == 0 ? 2 : nil,
                    order: item * 10, notes: item % 3 == 0 ? ["A note"] : []
                ))
            }
        }
        return (projects, todos)
    }

    private static func projectRecord(_ value: ProjectViewValue) throws -> AgendaProjectRecord {
        let object: [String: Any] = [
            "stable_id": value.id, "name": value.name, "category": value.category,
            "display_order": value.displayOrder, "notes": [], "northstars": value.northstars,
            "archived": false,
            "created_at": "2026-08-09T19:00:00+00:00", "updated_at": "2026-08-09T19:00:00+00:00",
        ]
        return try JSONDecoder().decode(
            AgendaProjectRecord.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    private static func todoRecord(_ value: TodoViewValue) throws -> AgendaTodoRecord {
        let object: [String: Any] = [
            "stable_id": value.id, "project_stable_id": value.projectID,
            "parent_stable_id": value.parentID ?? NSNull(), "text": value.text,
            "is_blocker": value.isBlocker, "for_later": value.forLater,
            "in_progress": value.inProgress, "flagged": value.flagged,
            "awaiting_review": value.awaitingReview, "display_order": value.displayOrder,
            "completed": value.completed, "completed_at": value.completedAt ?? NSNull(),
            "notes": value.notes.map { note -> [String: Any] in
                ["ts": note.ts as Any? ?? NSNull(), "author": note.author as Any? ?? NSNull(), "text": note.text]
            },
            "effort": value.effort ?? NSNull(), "deadline": value.deadline ?? NSNull(),
            "brief": value.brief, "owner": value.owner,
            "created_at": "2026-08-09T19:00:00+00:00", "updated_at": "2026-08-09T19:00:00+00:00",
        ]
        return try JSONDecoder().decode(
            AgendaTodoRecord.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    static let projects: [ProjectViewValue] = [
        project(
            "agenda",
            "Agenda",
            category: "top_of_mind",
            order: 0,
            northstars: ["Make active work visible without adding friction."]
        ),
        project("paper", "Survey Methods Paper", category: "top_of_mind", order: 10),
        project("site", "Lab Website Refresh", category: "in_development", order: 0),
        project("tool", "Annotation Tool", category: "in_development", order: 10),
        project("grant", "Grant Renewal", category: "near_publication", order: 0),
        project("garden", "Research Garden", category: "early_stage", order: 0),
        project("reading", "Reading Group", category: "side_project", order: 0),
        project("future", "Future Experiments", category: "future_ideas", order: 0),
    ]

    /// A needs-review card's brief, as an agent would write it: link-only
    /// list lines show as buttons, the rest as markdown.
    static let reviewBrief = """
        Open the build on the iPhone and **decide** whether the board is ready for daily use.

        - [Open the test plan](https://example.com/agenda/test-plan)
        - [Release notes draft](https://example.com/agenda/notes)
        - Check the *Later* lists and the dark-mode colors
        - [Local screenshots](file:///tmp/agenda-shots/)

        Reply with `ship` or a list of fixes. <b>Raw HTML</b> shows as text.
        """

    static let todos: [TodoViewValue] = [
        todo("agenda-1", "agenda", "Review iOS board on physical iPhone", review: true, effort: 3, order: 0,
             brief: reviewBrief),
        todo("agenda-2", "agenda", "Harden broad CloudKit editing", blocker: true, effort: 8, order: 10,
             notes: ["Conflicts resolve on the Mac; the phone shows them as Needs Review."]),
        todo("agenda-3", "agenda", "Conflict and deletion safety", parent: "agenda-2", effort: 5, order: 0),
        todo("agenda-4", "agenda", "Held-deletion review sheet", parent: "agenda-2", effort: 2, order: 10,
             completedMinutesAgo: min(40, minutesIntoToday)),
        todo("agenda-5", "agenda", "Offline queue retry backoff", parent: "agenda-2", effort: 3, order: 20),
        todo("agenda-6", "agenda", "Write the release notes", effort: 1, order: 20, deadline: deadline(in: 1)),
        todo("agenda-7", "agenda", "Try a calendar view", forLater: true, effort: 5, order: 0),
        todo("agenda-8", "agenda", "Widgets for the lock screen", forLater: true, effort: 8, order: 10),
        todo("paper-1", "paper", "Revise theory section", inProgress: true, effort: 5, order: 0),
        todo("paper-2", "paper", "Check robustness appendix", flagged: true, effort: 3, order: 10),
        todo("paper-3", "paper", "Rerun models with new weights", effort: 3, order: 20),
        todo("paper-4", "paper", "Respond to co-author comments", effort: 2, order: 30, deadline: deadline(in: 5)),
        todo("paper-5", "paper", "Make figure 3 colorblind-safe", effort: 1, order: 40),
        todo("paper-6", "paper", "Submit to preprint server", order: 50),
        todo("paper-7", "paper", "Ask about a special issue", forLater: true, order: 0),
        todo("site-1", "site", "Polish publications page", inProgress: true, effort: 5, order: 0),
        todo("site-2", "site", "Parked dark-mode idea", forLater: true, effort: 2, order: 0),
        todo("site-3", "site", "Fix broken links on teaching page", effort: 1, order: 10),
        todo("tool-1", "tool", "Review label export", effort: 2, order: 0),
        todo("tool-2", "tool", "Keyboard shortcuts for coders", effort: 3, order: 10),
        todo("tool-3", "tool", "Inter-coder agreement report", flagged: true, effort: 5, order: 20),
        todo("grant-1", "grant", "Incorporate reviewer comments", inProgress: true, effort: 8, order: 0),
        todo("grant-2", "grant", "Budget justification", effort: 3, order: 10, deadline: deadline(in: 12)),
        todo("garden-1", "garden", "Scope next analysis", effort: 3, order: 0),
        todo("reading-1", "reading", "Pick next month's paper", flagged: true, effort: 2, order: 0),
        todo("future-1", "future", "Capture mobile research ideas", effort: 1, order: 0),
    ]

    /// The most recent weekday at least four days ago, shown as a holiday.
    static var holiday: String {
        var days = 4
        while true {
            let date = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
            if !Calendar.current.isDateInWeekend(date) { return dayKey(date) }
            days += 1
        }
    }

    /// Finished work on earlier days, for the progress dots: a few tasks a
    /// day, more on some, and one parent finished with its four sub-tasks.
    static let history: [TodoViewValue] = {
        let pattern: [(day: Int, project: String, effort: Int?)] = [
            (1, "paper", 3), (1, "agenda", 5), (2, "site", 2), (2, "tool", 1), (2, "grant", 3),
            (3, "agenda", 8), (3, "paper", 2), (5, "grant", 5), (6, "reading", 1), (7, "tool", 3),
            (7, "agenda", 2), (8, "paper", 5), (8, "paper", 5), (9, "garden", nil), (10, "site", 3),
            (13, "agenda", 1), (14, "paper", 8), (15, "tool", 2), (16, "grant", 3), (20, "agenda", 5),
        ]
        var values = pattern.enumerated().map { index, item in
            todo("done-\(index)", item.project, "Finished task \(index + 1)",
                 effort: item.effort, order: 1000 + index,
                 completedMinutesAgo: minutesAgo(day: item.day))
        }
        values.append(todo("done-parent", "tool", "Ship the coding manual", effort: 3, order: 2000,
                           completedMinutesAgo: minutesAgo(day: 2)))
        for child in 0..<4 {
            values.append(todo("done-parent-\(child)", "tool", "Manual chapter \(child + 1)",
                               parent: "done-parent", effort: 1, order: child,
                               completedMinutesAgo: minutesAgo(day: 2, earlier: 60)))
        }
        return values
    }()

    /// Minutes since noon `day` days ago (less `earlier` minutes), so each
    /// finished task lands on its intended day whatever the time now. Counting
    /// back from now put a parent and its sub-tasks on different days just
    /// after midnight.
    /// Minutes since midnight, so "finished today" stays today just after midnight.
    private static var minutesIntoToday: Int {
        Int(Date().timeIntervalSince(Calendar.current.startOfDay(for: Date())) / 60)
    }

    private static func minutesAgo(day: Int, earlier: Int = 0) -> Int {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let noon = calendar.date(byAdding: DateComponents(day: -day, hour: 12, minute: -earlier), to: today) ?? today
        return max(0, Int(Date().timeIntervalSince(noon) / 60))
    }

    private static func dayKey(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func deadline(in days: Int) -> String {
        let date = Calendar.current.date(byAdding: .day, value: days, to: Date()) ?? Date()
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func project(
        _ id: String,
        _ name: String,
        category: String,
        order: Int,
        northstars: [String] = []
    ) -> ProjectViewValue {
        ProjectViewValue(
            id: id,
            name: name,
            category: category,
            displayOrder: order,
            northstars: northstars
        )
    }

    private static func todo(
        _ id: String,
        _ project: String,
        _ text: String,
        parent: String? = nil,
        blocker: Bool = false,
        forLater: Bool = false,
        inProgress: Bool = false,
        flagged: Bool = false,
        review: Bool = false,
        effort: Int? = nil,
        order: Int = 0,
        deadline: String? = nil,
        notes: [String] = [],
        completedMinutesAgo: Int? = nil,
        brief: String = ""
    ) -> TodoViewValue {
        TodoViewValue(
            id: id,
            projectID: project,
            parentID: parent,
            text: text,
            isBlocker: blocker,
            forLater: forLater,
            inProgress: inProgress,
            flagged: flagged,
            awaitingReview: review,
            displayOrder: order,
            completed: completedMinutesAgo != nil,
            effort: effort,
            deadline: deadline,
            completedAt: completedMinutesAgo.map {
                ISO8601DateFormatter().string(from: Date().addingTimeInterval(Double(-$0 * 60)))
            },
            notes: notes.map {
                AgendaNote(ts: ISO8601DateFormatter().string(from: Date()), author: "you", text: $0)
            },
            brief: brief
        )
    }
}
#endif
