import AgendaSyncCore
import CloudKit
import SwiftUI

// MARK: - Try a sample board

/// "Try a sample board", offered on the Waiting for your Mac screen: a
/// made-up board to try the app on before (or without) Agenda for Mac, for
/// someone setting up, a colleague having a look, or an App Store reviewer.
///
/// It lives in its own in-memory store, beside the real one, and has no
/// sync engine: nothing on it is written to iCloud, mixed into the real
/// board, or sent anywhere. A stand-in Mac on the phone confirms each change
/// a moment after it's made, so ticking, adding and editing todos work as
/// they do with a Mac. Exiting, or quitting the app, discards it.
///
/// The real board always wins: the sample opens only while there is no real
/// board, and when one arrives the banner offers to switch to it.
@MainActor
final class AgendaSampleBoard: ObservableObject {
    /// The sample board's own controller while it's open.
    @Published private(set) var sample: MobileSyncController?
    /// The real board arrived while the sample was open.
    @Published private(set) var liveBoardReady = false
    private var opening = false

    var isOpen: Bool { sample != nil }

    /// Opens a fresh sample board, unless there is a real board already
    /// (it's offered only while waiting for the Mac). Returns whether it
    /// opened.
    @discardableResult
    func open(liveHasBoard: Bool) async -> Bool {
        guard !liveHasBoard, sample == nil, !opening else { return false }
        opening = true
        defer { opening = false }
        let controller = MobileSyncController(sample: true)
        await controller.seedSample()
        sample = controller
        liveBoardReady = false
        return true
    }

    /// Back to the waiting screen (or the real board); the sample and every
    /// change made on it are gone.
    func exit() {
        guard sample != nil else { return }
        if TutorialCenter.shared.isRunning { TutorialCenter.shared.exit() }
        sample = nil
        liveBoardReady = false
    }

    /// The real board's state changed. While the sample is open, a real
    /// board arriving is offered on the banner, never swapped in under the
    /// person mid-edit.
    func liveBoardChanged(hasBoard: Bool) {
        let ready = hasBoard && sample != nil
        if liveBoardReady != ready { liveBoardReady = ready }
    }
}

/// The app's root: the real board, or the sample board while it's open.
struct AgendaRootView: View {
    @ObservedObject var live: MobileSyncController
    @StateObject private var samples = AgendaSampleBoard()
    @Environment(\.scenePhase) private var scenePhase
    /// The app has been on screen since it launched. iOS also launches it
    /// unseen, to sync, and stops it if its first screen takes too long: no
    /// board is drawn until someone can see it. Once drawn, it stays.
    @State private var hasBeenOnScreen = false

    var body: some View {
        Group {
            if !hasBeenOnScreen && scenePhase == .background {
                AgendaPalette.background.ignoresSafeArea()
            } else if let sample = samples.sample {
                ContentView()
                    .environmentObject(sample)
                    .id("sample")
            } else {
                ContentView()
                    .environmentObject(live)
                    .id("live")
            }
        }
        .environmentObject(samples)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase != .background { hasBeenOnScreen = true }
        }
        .onChange(of: live.store.projects.isEmpty, initial: true) { _, empty in
            samples.liveBoardChanged(hasBoard: !empty)
        }
    }
}

/// Always on the sample board, in place of the sync notices: it says the
/// board is a sample and how to leave it, or that the real one is ready.
struct AgendaSampleBanner: View {
    @EnvironmentObject private var samples: AgendaSampleBoard

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: samples.liveBoardReady ? "checkmark.icloud" : "testtube.2")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(AgendaPalette.review)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(
                samples.liveBoardReady
                    ? "Your board is ready. Open it to leave the sample."
                    : "Sample board — not synced"
            )
            .font(.footnote)
            .foregroundStyle(AgendaPalette.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier(samples.liveBoardReady ? "sample-board-live-ready" : "sample-board-banner")
            Button(samples.liveBoardReady ? "Open your board" : "Exit") {
                AgendaHaptics.tap()
                withAnimation(.easeInOut(duration: 0.25)) { samples.exit() }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(AgendaPalette.review)
            .buttonStyle(.plain)
            .accessibilityIdentifier(samples.liveBoardReady ? "sample-board-open-live" : "sample-board-exit")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            AgendaPalette.reviewBackground,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AgendaPalette.reviewBar.opacity(0.35), lineWidth: 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tutorialAnchor(TutorialAnchorID.sampleBanner)
        .padding(.bottom, 12)
    }
}

// MARK: - Records a board on this phone is made of

/// Builds the Mac's records for a board that exists only on this phone (the
/// sample board, and the simulator's preview data), and plays the Mac's
/// part for it.
enum AgendaLocalBoardRecords {
    static func projectRecord(_ value: ProjectViewValue) throws -> AgendaProjectRecord {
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

    static func todoRecord(_ value: TodoViewValue) throws -> AgendaTodoRecord {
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
            "brief": value.brief, "owner": value.owner, "number": value.number ?? NSNull(),
            "scheduled_date": value.scheduledDate ?? NSNull(),
            "created_at": "2026-08-09T19:00:00+00:00", "updated_at": "2026-08-09T19:00:00+00:00",
        ]
        return try JSONDecoder().decode(
            AgendaTodoRecord.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    /// Load a board into a store as if it had come from the Mac.
    @MainActor
    static func load(
        _ store: MobileAgendaStore,
        projects: [ProjectViewValue],
        todos: [TodoViewValue],
        boardOrder: AgendaBoardOrderSnapshot
    ) async throws {
        let records = try projects.map { try AgendaCloudRecord.project(projectRecord($0)) }
            + todos.map { try AgendaCloudRecord.todo(todoRecord($0)) }
        await store.applyFetchedCycle(
            AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
        )
        store.applyBoardOrder(boardOrder)
    }

    /// The stand-in Mac: accepts every change waiting on the phone, as the
    /// Mac would, so the next change to the same todo can go too.
    @MainActor
    static func confirmPending(_ store: MobileAgendaStore) async {
        do {
            let now = ISO8601DateFormatter().string(from: Date())
            // On a board whose todos have Mac numbers (the simulator's
            // preview board), the stand-in Mac numbers new todos as it adds
            // them. The sample board has none and stays without.
            let numbers = store.todos.compactMap(\.number)
            var nextNumber = (numbers.max() ?? 0) + 1
            let records = try store.todos.map { todo -> CKRecord in
                var value = todo
                if value.completed, value.completedAt == nil { value.completedAt = now }
                if !numbers.isEmpty, value.number == nil {
                    value.number = nextNumber
                    nextNumber += 1
                }
                return try AgendaCloudRecord.todo(todoRecord(value))
            }
            await store.standInMacAcceptPendingMutations(records: records)
        } catch {
            print("AgendaMobile: stand-in Mac could not confirm: \(error)")
        }
    }
}

// MARK: - What's on the sample board

/// Generic, made-up content: a few projects in different rows, todos with
/// sub-todos, a deadline, an urgent flag, and some finished work on earlier
/// days for the progress dots.
enum AgendaSampleBoardContent {
    @MainActor
    static func seed(_ store: MobileAgendaStore) async {
        do {
            try await AgendaLocalBoardRecords.load(
                store,
                projects: projects,
                todos: todos + history,
                boardOrder: AgendaBoardOrderSnapshot(
                    generatedAt: ISO8601DateFormatter().string(from: Date()),
                    rows: [:],
                    pointsEnabled: true,
                    dailyGoal: 6,
                    settings: AgendaBoardSettings(velGoal: 1.0, retireHours: 24, boardSort: "manual"),
                    // Several changes in a row to one todo, as a current Mac allows.
                    chainedScalarEdits: true,
                    // A current Mac takes planned days (the calendar, Labs).
                    scheduledDates: [:],
                    noteEdits: true
                )
            )
        } catch {
            print("AgendaMobile: sample board could not load: \(error)")
        }
    }

    static let firstProjectName = "Getting Started"

    static let projects: [ProjectViewValue] = [
        project("sample-start", firstProjectName, "top_of_mind", 0,
                northstars: ["Find your way around Agenda in a few minutes."]),
        project("sample-report", "Quarterly Report", "top_of_mind", 10,
                northstars: ["A clear, short report the team can act on."]),
        project("sample-kitchen", "Kitchen Renovation", "in_development", 0),
        project("sample-website", "Website Update", "in_development", 10),
        project("sample-trip", "Conference Trip", "near_publication", 0),
        project("sample-spanish", "Learn Spanish", "side_project", 0),
        project("sample-garden", "Garden Ideas", "future_ideas", 0),
    ]

    static let todos: [TodoViewValue] = [
        todo("start-1", "sample-start", "Tap a todo's circle to start it, and again to finish it", effort: 1, order: 0),
        todo("start-2", "sample-start", "Touch and hold a todo for its menu", effort: 1, order: 10),
        todo("start-3", "sample-start", "Pinch the board to see every project at once", effort: 1, order: 20),
        todo("start-4", "sample-start", "Learn Agenda in Settings walks you through the rest", effort: 1, order: 30),

        todo("report-1", "sample-report", "Collect numbers from each team", inProgress: true, effort: 3, order: 0),
        todo("report-1a", "sample-report", "Sales", parent: "report-1", effort: 1, order: 0,
             completedMinutesAgo: 90),
        todo("report-1b", "sample-report", "Support", parent: "report-1", effort: 1, order: 10),
        todo("report-1c", "sample-report", "Operations", parent: "report-1", effort: 1, order: 20),
        todo("report-2", "sample-report", "Draft the summary page", effort: 3, order: 10,
             deadline: deadline(in: 3), notes: ["Keep it to one page."]),
        todo("report-3", "sample-report", "Make charts for the slides", flagged: true, effort: 2, order: 20),
        todo("report-4", "sample-report", "Send the draft for review", effort: 1, order: 30),
        todo("report-5", "sample-report", "Book a room for the presentation", effort: 1, order: 40,
             completedMinutesAgo: 30),

        todo("kitchen-1", "sample-kitchen", "Get three quotes from contractors", inProgress: true, effort: 3, order: 0),
        todo("kitchen-2", "sample-kitchen", "Pick tiles for the backsplash", effort: 2, order: 10,
             deadline: deadline(in: 9)),
        todo("kitchen-3", "sample-kitchen", "Order cabinet handles", effort: 1, order: 20),
        todo("kitchen-4", "sample-kitchen", "Paint the hallway too", forLater: true, effort: 3, order: 0),

        todo("web-1", "sample-website", "Rewrite the About page", effort: 3, order: 0),
        todo("web-2", "sample-website", "Fix broken links", effort: 1, order: 10),
        todo("web-3", "sample-website", "Add a contact form", effort: 2, order: 20),

        todo("trip-1", "sample-trip", "Book flights and hotel", flagged: true, effort: 2, order: 0,
             deadline: deadline(in: 5)),
        todo("trip-2", "sample-trip", "Prepare a ten-minute talk", effort: 5, order: 10),
        todo("trip-2a", "sample-trip", "Outline", parent: "trip-2", effort: 1, order: 0),
        todo("trip-2b", "sample-trip", "Slides", parent: "trip-2", effort: 3, order: 10),
        todo("trip-2c", "sample-trip", "Practice run", parent: "trip-2", effort: 1, order: 20),

        todo("spanish-1", "sample-spanish", "Practice fifteen minutes a day", effort: 1, order: 0),
        todo("spanish-2", "sample-spanish", "Finish chapter 4", effort: 2, order: 10),

        todo("garden-1", "sample-garden", "Plant a herb box", effort: 2, order: 0),
    ]

    /// Finished work on earlier days, for the progress dots.
    static let history: [TodoViewValue] = {
        let pattern: [(day: Int, project: String, effort: Int)] = [
            (1, "sample-report", 3), (1, "sample-kitchen", 2), (2, "sample-website", 2),
            (2, "sample-trip", 1), (3, "sample-report", 5), (4, "sample-spanish", 1),
            (6, "sample-kitchen", 3), (7, "sample-website", 1), (8, "sample-report", 2),
            (9, "sample-trip", 3), (10, "sample-spanish", 1), (13, "sample-website", 3),
        ]
        return pattern.enumerated().map { index, item in
            todo("sample-done-\(index)", item.project, "Finished task \(index + 1)",
                 effort: item.effort, order: 1000 + index,
                 completedMinutesAgo: minutesAgo(day: item.day))
        }
    }()

    // MARK: Helpers

    private static func project(
        _ id: String, _ name: String, _ category: String, _ order: Int, northstars: [String] = []
    ) -> ProjectViewValue {
        ProjectViewValue(id: id, name: name, category: category, displayOrder: order, northstars: northstars)
    }

    private static func todo(
        _ id: String,
        _ project: String,
        _ text: String,
        parent: String? = nil,
        forLater: Bool = false,
        inProgress: Bool = false,
        flagged: Bool = false,
        effort: Int? = nil,
        order: Int = 0,
        deadline: String? = nil,
        notes: [String] = [],
        completedMinutesAgo: Int? = nil
    ) -> TodoViewValue {
        // Finished "today" stays today just after midnight.
        let minutes = completedMinutesAgo.map { min($0, minutesIntoToday) }
        return TodoViewValue(
            id: id,
            projectID: project,
            parentID: parent,
            text: text,
            isBlocker: false,
            forLater: forLater,
            inProgress: inProgress,
            flagged: flagged,
            awaitingReview: false,
            displayOrder: order,
            completed: minutes != nil,
            effort: effort,
            deadline: deadline,
            completedAt: minutes.map {
                ISO8601DateFormatter().string(from: Date().addingTimeInterval(Double(-$0 * 60)))
            },
            notes: notes.map {
                AgendaNote(ts: ISO8601DateFormatter().string(from: Date()), author: "you", text: $0)
            }
        )
    }

    private static var minutesIntoToday: Int {
        Int(Date().timeIntervalSince(Calendar.current.startOfDay(for: Date())) / 60)
    }

    /// Minutes since noon `day` days ago.
    private static func minutesAgo(day: Int) -> Int {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let noon = calendar.date(byAdding: DateComponents(day: -day, hour: 12), to: today) ?? today
        return max(0, Int(Date().timeIntervalSince(noon) / 60))
    }

    private static func deadline(in days: Int) -> String {
        let date = Calendar.current.date(byAdding: .day, value: days, to: Date()) ?? Date()
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
