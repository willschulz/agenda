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
            let records = try projects.map { try AgendaCloudRecord.project(projectRecord($0)) }
                + todos.map { try AgendaCloudRecord.todo(todoRecord($0)) }
            await store.applyFetchedCycle(
                AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
            )
        } catch {
            print("AgendaMobile: preview seed failed: \(error)")
        }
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

    static let todos: [TodoViewValue] = [
        todo("agenda-1", "agenda", "Review iOS board on physical iPhone", review: true, effort: 3, order: 0),
        todo("agenda-2", "agenda", "Harden broad CloudKit editing", blocker: true, effort: 8, order: 10,
             notes: ["Conflicts resolve on the Mac; the phone shows them as Needs Review."]),
        todo("agenda-3", "agenda", "Conflict and deletion safety", parent: "agenda-2", effort: 5, order: 0),
        todo("agenda-4", "agenda", "Held-deletion review sheet", parent: "agenda-2", effort: 2, order: 10,
             completedMinutesAgo: 40),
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
        completedMinutesAgo: Int? = nil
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
            }
        )
    }
}
#endif
