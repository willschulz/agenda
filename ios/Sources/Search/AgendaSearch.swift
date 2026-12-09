import AgendaSyncCore
import Foundation

/// One todo found by search, with what the Mac's results show around it.
struct AgendaSearchResult: Identifiable, Hashable {
    let todo: TodoViewValue
    let project: ProjectViewValue
    /// Parent todos, outermost first (root → direct parent).
    let ancestors: [TodoViewValue]
    /// The first note that matched, when the text itself didn't: shown so
    /// it's clear why the todo was found.
    let matchingNote: String?

    var id: String { todo.id }
}

/// The Mac's global search (`GET /api/search` and the board's search pane),
/// run on the phone over the synced board.
///
/// - The query is trimmed, lowercased and split on whitespace into tokens.
/// - A todo matches if ANY token appears (case-insensitively) in its text or
///   in any of its notes.
/// - Completed todos are left out unless `includeCompleted` is on.
/// - Results come in board order (rows, then the projects in each row, then
///   the Mac's order inside a project: active before Later, top-level before
///   sub-items, then display order), with active todos ahead of completed.
///
/// Phone todos have no task numbers, so the Mac's "#123" exact-number match
/// has no counterpart here; such a token just matches text like any other.
enum AgendaSearch {
    static func tokens(_ query: String) -> [String] {
        query.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    /// Whether any token is in the todo's text (first) or notes; returns the
    /// matching note when only a note matched.
    static func match(_ todo: TodoViewValue, tokens: [String]) -> (matches: Bool, note: String?) {
        guard !tokens.isEmpty else { return (false, nil) }
        let text = todo.text.lowercased()
        if tokens.contains(where: text.contains) { return (true, nil) }
        for note in todo.notes {
            let lowered = note.text.lowercased()
            if tokens.contains(where: lowered.contains) { return (true, note.text) }
        }
        return (false, nil)
    }

    static func results(
        query: String,
        includeCompleted: Bool,
        projects: [ProjectViewValue],
        todos: [TodoViewValue],
        boardOrderRows: [String: [String]] = [:],
        rowDefinitions: [AgendaRowDefinition]? = nil
    ) -> [AgendaSearchResult] {
        let tokens = tokens(query)
        guard !tokens.isEmpty else { return [] }

        // Board order of projects, exactly as the board lays them out.
        let orderedProjects = AgendaBoardPresentation(
            projects: projects,
            todos: [],
            boardOrderRows: boardOrderRows,
            rowDefinitions: rowDefinitions
        ).sections.flatMap { $0.projects.map(\.project) }
        let projectRank = Dictionary(
            orderedProjects.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        let projectsByID = Dictionary(
            projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let todosByID = Dictionary(
            todos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )

        var found: [AgendaSearchResult] = []
        for todo in todos {
            if todo.completed && !includeCompleted { continue }
            guard let project = projectsByID[todo.projectID] else { continue }
            let match = match(todo, tokens: tokens)
            guard match.matches else { continue }
            found.append(AgendaSearchResult(
                todo: todo,
                project: project,
                ancestors: ancestors(of: todo, in: todosByID),
                matchingNote: match.note
            ))
        }

        return found.sorted { lhs, rhs in
            if lhs.todo.completed != rhs.todo.completed { return !lhs.todo.completed }
            let leftRank = projectRank[lhs.project.id] ?? .max
            let rightRank = projectRank[rhs.project.id] ?? .max
            if leftRank != rightRank { return leftRank < rightRank }
            let l = lhs.todo, r = rhs.todo
            if l.forLater != r.forLater { return !l.forLater }
            if (l.parentID == nil) != (r.parentID == nil) { return l.parentID == nil }
            if l.displayOrder != r.displayOrder { return l.displayOrder < r.displayOrder }
            return l.id < r.id
        }
    }

    static func ancestors(
        of todo: TodoViewValue,
        in todosByID: [String: TodoViewValue]
    ) -> [TodoViewValue] {
        var chain: [TodoViewValue] = []
        var seen: Set<String> = [todo.id]
        var parentID = todo.parentID
        while let id = parentID, let parent = todosByID[id], seen.insert(id).inserted {
            chain.insert(parent, at: 0)
            parentID = parent.parentID
        }
        return chain
    }

    /// Ranges of `text` that contain any token, for highlighting.
    static func highlightRanges(in text: String, tokens: [String]) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for token in tokens where !token.isEmpty {
            var start = text.startIndex
            while start < text.endIndex,
                  let found = text.range(
                      of: token,
                      options: [.caseInsensitive],
                      range: start..<text.endIndex
                  ) {
                ranges.append(found)
                start = found.upperBound
            }
        }
        return ranges
    }

    /// A short piece of a matching note, centred on the first match.
    static func snippet(of note: String, tokens: [String], radius: Int = 48) -> String {
        let flat = note.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard let first = highlightRanges(in: flat, tokens: tokens)
            .min(by: { $0.lowerBound < $1.lowerBound })
        else { return String(flat.prefix(radius * 2)) }
        let start = flat.index(first.lowerBound, offsetBy: -radius, limitedBy: flat.startIndex)
            ?? flat.startIndex
        let end = flat.index(first.upperBound, offsetBy: radius, limitedBy: flat.endIndex)
            ?? flat.endIndex
        return (start > flat.startIndex ? "…" : "")
            + flat[start..<end].trimmingCharacters(in: .whitespaces)
            + (end < flat.endIndex ? "…" : "")
    }
}
