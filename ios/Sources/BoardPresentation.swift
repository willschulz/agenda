import AgendaSyncCore
import Foundation
#if DEBUG
import os

private let agendaPresentationLog = OSLog(
    subsystem: "com.willschulz.Agenda",
    category: "TypingPerformance"
)
#endif

enum AgendaCategory: String, CaseIterable, Identifiable {
    case topOfMind = "top_of_mind"
    case nearPublication = "near_publication"
    case inDevelopment = "in_development"
    case earlyStage = "early_stage"
    case sideProject = "side_project"
    case futureIdeas = "future_ideas"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .topOfMind: "Top of Mind"
        case .nearPublication: "Nearly Done"
        case .inDevelopment: "In Development"
        case .earlyStage: "Early Stage"
        case .sideProject: "Side Projects"
        case .futureIdeas: "Future Ideas"
        }
    }
}

struct ProjectViewValue: Identifiable, Hashable {
    let id: String
    let name: String
    let category: String
    let displayOrder: Int
    let northstars: [String]
    let scalarRevision: Int
    let structureRevision: Int

    init(
        id: String,
        name: String,
        category: String,
        displayOrder: Int,
        northstars: [String],
        scalarRevision: Int = 0,
        structureRevision: Int = 0
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.displayOrder = displayOrder
        self.northstars = northstars
        self.scalarRevision = scalarRevision
        self.structureRevision = structureRevision
    }
}

struct TodoViewValue: Identifiable, Hashable {
    let id: String
    let projectID: String
    let parentID: String?
    let text: String
    let isBlocker: Bool
    let forLater: Bool
    let inProgress: Bool
    let flagged: Bool
    let awaitingReview: Bool
    let displayOrder: Int
    let completed: Bool
    let effort: Int?
    let deadline: String?
    /// ISO-8601 time the Mac recorded the completion (nil while pending).
    var completedAt: String? = nil
    /// Lab notes, oldest first, as the Mac synced them.
    var notes: [AgendaNote] = []
    /// Someone other than the user who is responsible ("" = the user).
    var owner: String = ""
    /// An agent is working on it right now (from the Mac's board order).
    var running: Bool = false
    /// Worked on before and not finished (from the Mac's board order).
    var touched: Bool = false
    /// Markdown the Mac pins atop the todo's dialog ("" = none). Read-only
    /// on the phone: never part of the edit values or a scalar change.
    var brief: String = ""
    /// The todo's number on the Mac (#1234), for display only (nil until the
    /// Mac has sent it). Never an identity: that's `id`.
    var number: Int? = nil
    /// The day it's planned for ("YYYY-MM-DD", the calendar, Labs), or nil.
    /// Separate from `deadline`: a planned day never makes a todo overdue.
    var scheduledDate: String? = nil

    /// The Mac board's "Copy Task #…" text: `Task #12 "Title"`.
    var copyLabel: String? {
        guard let number else { return nil }
        let title = text.replacingOccurrences(
            of: "[\\r\\n]+", with: " ", options: .regularExpression
        ).trimmingCharacters(in: .whitespaces)
        return "Task #\(number) \"\(title)\""
    }

    /// What the row shows, in the Mac's order of precedence.
    var showsRunning: Bool { running && !inProgress && !completed }
    /// The quiet touched look, below every coloured status.
    var showsTouched: Bool {
        touched && !running && !inProgress && !completed && !awaitingReview && !flagged
    }
}

struct AgendaTodoEditValues: Hashable {
    var text: String
    var isBlocker: Bool
    var forLater: Bool
    var inProgress: Bool
    var flagged: Bool
    var awaitingReview: Bool
    var completed: Bool
    var effort: Int?
    var deadline: String?
    var owner: String
    /// The planned day (calendar, Labs). The details sheet shows it only
    /// with the switch on and a Mac that takes it, so otherwise it stays as
    /// it came and `changes(from:)` never sends it.
    var scheduledDate: String?

    init(todo: TodoViewValue) {
        text = todo.text
        isBlocker = todo.isBlocker
        forLater = todo.forLater
        inProgress = todo.inProgress
        flagged = todo.flagged
        awaitingReview = todo.awaitingReview
        completed = todo.completed
        effort = todo.effort
        deadline = todo.deadline
        owner = todo.owner
        scheduledDate = todo.scheduledDate
    }
}

extension AgendaTodoEditValues {
    /// The scalar fields that differ from `original`, as the Mac's mutation
    /// payload expects them. Later placement is a structure change and is
    /// never sent from here.
    func changes(from original: AgendaTodoEditValues) -> [String: Any] {
        var fields: [String: Any] = [:]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != original.text, !trimmed.isEmpty { fields["text"] = trimmed }
        if completed != original.completed { fields["completed"] = completed }
        if !completed {
            if inProgress != original.inProgress { fields["in_progress"] = inProgress }
            if flagged != original.flagged { fields["flagged"] = flagged }
            if awaitingReview != original.awaitingReview {
                fields["awaiting_review"] = awaitingReview
            }
        }
        if isBlocker != original.isBlocker { fields["is_blocker"] = isBlocker }
        if effort != original.effort { fields["effort"] = effort ?? NSNull() }
        if deadline != original.deadline { fields["deadline"] = deadline ?? NSNull() }
        if scheduledDate != original.scheduledDate {
            fields["scheduled_date"] = scheduledDate ?? NSNull()
        }
        let cleanOwner = owner.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if cleanOwner != original.owner { fields["owner"] = String(cleanOwner.prefix(60)) }
        return fields
    }
}

struct AgendaTodoNode: Identifiable, Hashable {
    let todo: TodoViewValue
    let children: [AgendaTodoNode]

    var id: String { todo.id }

    func flattened(depth: Int = 0) -> [AgendaTodoPlacement] {
        [AgendaTodoPlacement(todo: todo, depth: depth)]
            + children.flatMap { $0.flattened(depth: depth + 1) }
    }
}

struct AgendaTodoPlacement: Identifiable, Hashable {
    let todo: TodoViewValue
    let depth: Int

    var id: String { todo.id }
}

struct AgendaProjectCardModel: Identifiable, Hashable {
    let project: ProjectViewValue
    /// Open todos plus recently completed ones (shown struck through for a
    /// day, as on the Mac), as a tree.
    let rootTodos: [AgendaTodoNode]
    let openTodos: [TodoViewValue]

    var id: String { project.id }
    var openCount: Int { openTodos.count }
    var inProgressCount: Int { openTodos.count(where: \.inProgress) }
    var blockerCount: Int { openTodos.count(where: \.isBlocker) }
    var flaggedCount: Int { openTodos.count(where: \.flagged) }
    var reviewCount: Int { openTodos.count(where: \.awaitingReview) }
    var effort: Int { openTodos.reduce(0) { $0 + ($1.effort ?? 1) } }

    var flattenedTodos: [AgendaTodoPlacement] {
        rootTodos.flatMap { $0.flattened() }
    }

    /// The user's own main list (not parked, nobody else responsible).
    var activeRootTodos: [AgendaTodoNode] {
        rootTodos.filter { !$0.todo.forLater && $0.todo.owner.isEmpty }
    }

    /// Others…: what other people are responsible for (open by default).
    var othersRootTodos: [AgendaTodoNode] {
        rootTodos.filter { !$0.todo.forLater && !$0.todo.owner.isEmpty }
    }

    var laterRootTodos: [AgendaTodoNode] {
        rootTodos.filter(\.todo.forLater)
    }

    var activePlacements: [AgendaTodoPlacement] {
        activeRootTodos.flatMap { $0.flattened() }
    }

    var laterPlacements: [AgendaTodoPlacement] {
        laterRootTodos.flatMap { $0.flattened() }
    }

    /// Open todos parked in Later (roots and their descendants).
    var laterOpenCount: Int {
        laterPlacements.count(where: { !$0.todo.completed })
    }

    var deadline: String? {
        openTodos.compactMap(\.deadline).min()
    }
}

struct AgendaBoardSection: Identifiable, Hashable {
    /// The row key stored in each project's `category`.
    let key: String
    /// The row's display name: the user's label when the Mac has synced one.
    let title: String
    let projects: [AgendaProjectCardModel]

    var id: String { key }
}

extension AgendaBoardSection {
    /// Rows in display order: the user's synced rows when available, else the
    /// six defaults. Any category used by a project but missing from that list
    /// (a row created after this snapshot, or an older Mac) is appended so its
    /// projects are never hidden.
    static func rowOrder(
        definitions: [AgendaRowDefinition]?,
        usedCategories: Set<String>
    ) -> [(key: String, title: String)] {
        var rows: [(key: String, title: String)]
        if let definitions, !definitions.isEmpty {
            rows = definitions.map { ($0.key, $0.label) }
        } else {
            rows = AgendaCategory.allCases.map { ($0.rawValue, $0.title) }
        }
        let known = Set(rows.map(\.key))
        for key in usedCategories.subtracting(known).sorted() {
            rows.append((key, fallbackTitle(for: key)))
        }
        return rows
    }

    static func fallbackTitle(for key: String) -> String {
        if let category = AgendaCategory(rawValue: key) { return category.title }
        return key
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

struct AgendaBoardPresentation: Hashable {
    let sections: [AgendaBoardSection]

    init(
        projects: [ProjectViewValue],
        todos: [TodoViewValue],
        boardOrderRows: [String: [String]] = [:],
        rowDefinitions: [AgendaRowDefinition]? = nil,
        now: Date? = nil,
        keepCompletedIDs: Set<String> = [],
        completedVisible: TimeInterval = AgendaBoardPresentation.completedVisibleInterval,
        includeEmptyRows: Bool = false
    ) {
#if DEBUG
        let signpostID = OSSignpostID(log: agendaPresentationLog)
        os_signpost(
            .begin,
            log: agendaPresentationLog,
            name: "BoardPresentation",
            signpostID: signpostID,
            "projects=%d todos=%d",
            projects.count,
            todos.count
        )
        defer {
            os_signpost(
                .end,
                log: agendaPresentationLog,
                name: "BoardPresentation",
                signpostID: signpostID
            )
        }
#endif
        let shown = todos.filter {
            !$0.completed
                || keepCompletedIDs.contains($0.id)
                || Self.recentlyCompleted($0, now: now, visibleFor: completedVisible)
        }
        let todosByProject = Dictionary(grouping: shown) { $0.projectID }
        let cards = projects.map { project in
            let projectTodos = (todosByProject[project.id] ?? [])
                .sorted(by: Self.todoOrder)
            return AgendaProjectCardModel(
                project: project,
                rootTodos: Self.makeTree(from: projectTodos),
                openTodos: projectTodos.filter { !$0.completed }
            )
        }

        let rowOrder = AgendaBoardSection.rowOrder(
            definitions: rowDefinitions,
            usedCategories: Set(cards.map(\.project.category))
        )
        sections = rowOrder.compactMap { row in
            let ranks = Dictionary(
                (boardOrderRows[row.key] ?? []).enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
            let categoryProjects = cards
                .filter { $0.project.category == row.key }
                .sorted {
                    let leftRank = ranks[$0.id]
                    let rightRank = ranks[$1.id]
                    if leftRank != rightRank {
                        if let leftRank, let rightRank {
                            return leftRank < rightRank
                        }
                        return leftRank != nil
                    }
                    if $0.project.displayOrder != $1.project.displayOrder {
                        return $0.project.displayOrder < $1.project.displayOrder
                    }
                    return $0.project.name.localizedCaseInsensitiveCompare(
                        $1.project.name
                    ) == .orderedAscending
                }
            // The board shows every row, empty ones too, as the Mac does.
            guard includeEmptyRows || !categoryProjects.isEmpty else { return nil }
            return AgendaBoardSection(
                key: row.key,
                title: row.title,
                projects: categoryProjects
            )
        }
    }

    /// How long a completed todo stays on the board, struck through, until
    /// the Mac's setting arrives (the Mac's default retire time).
    static let completedVisibleInterval: TimeInterval = 24 * 60 * 60

    static func recentlyCompleted(
        _ todo: TodoViewValue,
        now: Date?,
        visibleFor: TimeInterval = completedVisibleInterval
    ) -> Bool {
        guard
            todo.completed,
            let now,
            let raw = todo.completedAt,
            let date = parseTimestamp(raw)
        else { return false }
        return now.timeIntervalSince(date) < visibleFor
    }

    static func parseTimestamp(_ raw: String) -> Date? {
        timestamps.date(raw)
    }

    private static let timestamps = AgendaTimestampReader()

    private static func makeTree(from todos: [TodoViewValue]) -> [AgendaTodoNode] {
        let byID = Dictionary(uniqueKeysWithValues: todos.map { ($0.id, $0) })
        let childrenByParent = Dictionary(
            grouping: todos.filter { todo in
                guard let parentID = todo.parentID else { return false }
                return byID[parentID] != nil
            },
            by: { $0.parentID! }
        )

        func node(for todo: TodoViewValue, ancestors: Set<String>) -> AgendaTodoNode {
            guard !ancestors.contains(todo.id) else {
                return AgendaTodoNode(todo: todo, children: [])
            }
            var nextAncestors = ancestors
            nextAncestors.insert(todo.id)
            let children = (childrenByParent[todo.id] ?? [])
                .sorted(by: todoOrder)
                .map { node(for: $0, ancestors: nextAncestors) }
            return AgendaTodoNode(todo: todo, children: children)
        }

        return todos
            .filter { todo in
                guard let parentID = todo.parentID else { return true }
                return byID[parentID] == nil
            }
            .sorted(by: todoOrder)
            .map { node(for: $0, ancestors: []) }
    }

    private static func todoOrder(_ lhs: TodoViewValue, _ rhs: TodoViewValue) -> Bool {
        if lhs.displayOrder != rhs.displayOrder {
            return lhs.displayOrder < rhs.displayOrder
        }
        return lhs.id < rhs.id
    }
}

private extension Collection {
    func count(where predicate: (Element) throws -> Bool) rethrows -> Int {
        try reduce(into: 0) { count, element in
            if try predicate(element) {
                count += 1
            }
        }
    }
}

/// Reads the Mac's timestamps. Making a formatter is slow and the board reads
/// every finished todo's time on each draw, so the formatters are made once
/// and the times already read are remembered.
private final class AgendaTimestampReader: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [String: Date?] = [:]
    private let plain = ISO8601DateFormatter()
    private let fractional = ISO8601DateFormatter()
    private let naive = ISO8601DateFormatter()

    init() {
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // A naive timestamp: the Mac writes UTC.
        naive.formatOptions = [
            .withFullDate, .withTime, .withColonSeparatorInTime,
            .withDashSeparatorInDate,
        ]
        naive.timeZone = TimeZone(identifier: "UTC")
    }

    func date(_ raw: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        if let seen = known[raw] { return seen }
        let date = plain.date(from: raw) ?? fractional.date(from: raw)
            ?? naive.date(from: raw.replacingOccurrences(of: " ", with: "T"))
        if known.count > 20_000 { known.removeAll() }
        known.updateValue(date, forKey: raw)
        return date
    }
}
