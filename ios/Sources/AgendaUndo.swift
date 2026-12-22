import Foundation

/// Shake to undo: what puts a todo back as it was, and what the system's
/// "Undo …" alert calls each change. Every undo is an ordinary new change
/// sent through the usual paths (an edit with the old values, a move back,
/// or a resurrect for a delete), so the Mac's rules apply to it as to any
/// other change.
enum AgendaUndo {
    /// The scalar fields the phone sends that an undo can put back.
    static let undoableFields: Set<String> = [
        "text", "completed", "in_progress", "flagged", "awaiting_review",
        "is_blocker", "for_later", "effort", "deadline", "owner",
        "scheduled_date",
    ]

    /// Completing clears these on the Mac, so undoing a completion sets
    /// them back too.
    static let clearedByCompleting: Set<String> = [
        "in_progress", "flagged", "awaiting_review",
    ]

    /// The fields that put `todo` back as it was before `fields` applied.
    static func inverseFields(
        of fields: [String: Any],
        before todo: TodoViewValue
    ) -> [String: Any] {
        var keys = Set(fields.keys).intersection(undoableFields)
        if fields["completed"] as? Bool == true, !todo.completed {
            keys.formUnion(clearedByCompleting)
        }
        var inverse: [String: Any] = [:]
        for key in keys {
            inverse[key] = value(of: key, in: todo)
        }
        return inverse
    }

    /// Whether applying `fields` would leave `todo` exactly as it is.
    static func changesNothing(_ fields: [String: Any], on todo: TodoViewValue) -> Bool {
        let inverse = inverseFields(of: fields, before: todo)
        return fields.allSatisfy { key, value in
            guard let old = inverse[key] else { return true }
            return same(old, value, key: key)
        } && !(fields["completed"] as? Bool == true && !todo.completed)
    }

    static func value(of key: String, in todo: TodoViewValue) -> Any {
        switch key {
        case "text": return todo.text
        case "completed": return todo.completed
        case "in_progress": return todo.inProgress
        case "flagged": return todo.flagged
        case "awaiting_review": return todo.awaitingReview
        case "is_blocker": return todo.isBlocker
        case "for_later": return todo.forLater
        case "effort": return todo.effort.map { $0 as Any } ?? NSNull()
        case "deadline": return todo.deadline.map { $0 as Any } ?? NSNull()
        case "scheduled_date": return todo.scheduledDate.map { $0 as Any } ?? NSNull()
        case "owner": return todo.owner
        default: return NSNull()
        }
    }

    private static func same(_ lhs: Any, _ rhs: Any, key: String) -> Bool {
        switch (lhs, rhs) {
        case (is NSNull, is NSNull): return true
        case let (l as Bool, r as Bool): return l == r
        case let (l as Int, r as Int): return l == r
        case let (l as String, r as String):
            return key == "text"
                ? l == r.trimmingCharacters(in: .whitespacesAndNewlines)
                : l == r
        default: return false
        }
    }

    /// The verb the alert shows ("Undo Complete …").
    static func verb(for fields: [String: Any], before todo: TodoViewValue) -> String {
        if let completed = fields["completed"] as? Bool, completed != todo.completed {
            return completed ? "Complete" : "Reopen"
        }
        let keys = Set(fields.keys)
        if keys == ["text"] { return "Edit" }
        if let inProgress = fields["in_progress"] as? Bool,
           inProgress != todo.inProgress,
           keys.isSubset(of: clearedByCompleting) {
            return inProgress ? "Start" : "Stop"
        }
        if keys == ["flagged"], let flagged = fields["flagged"] as? Bool {
            return flagged ? "Flag" : "Unflag"
        }
        if keys == ["awaiting_review"], let review = fields["awaiting_review"] as? Bool {
            return review ? "Needs Review" : "Clear Review"
        }
        if keys == ["is_blocker"], let blocker = fields["is_blocker"] as? Bool {
            return blocker ? "Blocker" : "Clear Blocker"
        }
        if keys == ["scheduled_date"] {
            return fields["scheduled_date"] is String ? "Plan" : "Take Off Day"
        }
        return "Edit"
    }

    /// "Delete “Write the release notes”", shortened to fit the alert.
    static func actionName(_ verb: String, _ text: String?) -> String {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return verb }
        let limit = 28
        let short = text.count > limit
            ? String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
            : text
        return "\(verb) “\(short)”"
    }

    /// Where these todos were before a move: parent, Later state and order.
    /// The orders are the raw ones the todos had then, which may be
    /// negative or gapped (the Mac puts a new top todo at the lowest order
    /// minus 10), so they are only for sorting: `moveBackUpdates` turns
    /// them into an edit the Mac accepts.
    static func inverseStructure(
        of updates: [AgendaStructureUpdate],
        before todos: [TodoViewValue]
    ) -> [AgendaStructureUpdate] {
        let byID = Dictionary(todos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return updates.compactMap { update in
            guard let old = byID[update.stableID] else { return nil }
            return AgendaStructureUpdate(
                stableID: old.id,
                parentStableID: old.parentID,
                displayOrder: old.displayOrder,
                forLater: old.forLater
            )
        }
    }

    /// The structure edit that puts todos back where `targets` says, as
    /// the Mac accepts it: every sibling group it touches is renumbered
    /// 0, 10, 20… in the old order, todos added since keep their place,
    /// and sub-items follow their parent in and out of Later. Nil when the
    /// board already looks that way (the move never happened, or was
    /// already undone).
    static func moveBackUpdates(
        targets: [AgendaStructureUpdate],
        todos: [TodoViewValue]
    ) throws -> [AgendaStructureUpdate]? {
        let open = Set(todos.filter { !$0.completed }.map(\.id))
        let targets = targets.filter { open.contains($0.stableID) }
        guard !targets.isEmpty else { return nil }
        let wanted = try AgendaStructurePlanner.rebasedUpdates(todos: todos, proposed: targets)
        // The same groups as they are now, numbered the same way.
        let byID = Dictionary(todos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = try AgendaStructurePlanner.rebasedUpdates(
            todos: todos,
            proposed: wanted.compactMap { update in
                byID[update.stableID].map {
                    AgendaStructureUpdate(
                        stableID: $0.id,
                        parentStableID: $0.parentID,
                        displayOrder: $0.displayOrder,
                        forLater: $0.forLater
                    )
                }
            }
        )
        return Set(wanted) == Set(now) ? nil : wanted
    }
}
