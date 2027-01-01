import Foundation

public let agendaWireSchemaVersion = 1
public let agendaCloudContainerIdentifier = "iCloud.com.willschulz.Agenda"
public let agendaCloudZoneName = "AgendaV1"
public let agendaSyncTestProjectName = "CloudKit Sync Test"

public struct AgendaNote: Codable, Hashable, Sendable {
    public let ts: String?
    public let author: String?
    public let text: String

    public init(ts: String?, author: String?, text: String) {
        self.ts = ts
        self.author = author
        self.text = text
    }
}

public struct AgendaProjectRecord: Codable, Hashable, Identifiable, Sendable {
    public let stableID: String
    public let name: String
    public let category: String
    public let displayOrder: Int
    public let structureRevision: Int?
    public let notes: [AgendaNote]
    public let northstars: [String]
    public let archived: Bool
    public let createdAt: String
    public let updatedAt: String

    public var id: String { stableID }

    public init(
        stableID: String,
        name: String,
        category: String,
        displayOrder: Int,
        structureRevision: Int? = nil,
        notes: [AgendaNote],
        northstars: [String],
        archived: Bool,
        createdAt: String,
        updatedAt: String
    ) {
        self.stableID = stableID
        self.name = name
        self.category = category
        self.displayOrder = displayOrder
        self.structureRevision = structureRevision
        self.notes = notes
        self.northstars = northstars
        self.archived = archived
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case stableID = "stable_id"
        case name, category
        case displayOrder = "display_order"
        case structureRevision = "structure_revision"
        case notes, northstars, archived
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct AgendaTodoRecord: Codable, Hashable, Identifiable, Sendable {
    public let stableID: String
    /// The todo's number on the Mac (#1234), for display only: never an
    /// identity (that's `stableID`). Optional: older Macs don't send it, and
    /// canonicals published before it existed gain it at their next revision.
    public let number: Int?
    public let projectStableID: String
    public let parentStableID: String?
    public var text: String
    public let isBlocker: Bool
    public let forLater: Bool
    public let inProgress: Bool
    public let flagged: Bool
    public let awaitingReview: Bool
    public let displayOrder: Int
    public let completed: Bool
    public let completedAt: String?
    public let notes: [AgendaNote]
    public let effort: Int?
    public let deadline: String?
    /// The day it's planned for ("YYYY-MM-DD"), from the calendar (Labs).
    /// Two levels on purpose: `nil` when the payload doesn't carry the key
    /// (an older Mac, or a canonical published before it existed), and
    /// `.some(nil)` when the Mac says "not planned". Callers fall back to the
    /// board order's `scheduledDates` only in the first case
    /// (`record.scheduledDate ?? map[id]`). Encoded back as it came, so a
    /// cached copy keeps the difference.
    public let scheduledDate: String??
    /// Someone other than the user who is responsible ("" = the user). A
    /// root todo with an owner shows in its project's Others section.
    public let owner: String
    /// Short markdown pinned atop the todo's dialog ("" = none): what to
    /// open and what to decide, written by an agent or the user.
    public let brief: String
    public let createdAt: String
    public let updatedAt: String

    public var id: String { stableID }

    enum CodingKeys: String, CodingKey {
        case stableID = "stable_id"
        case number
        case projectStableID = "project_stable_id"
        case parentStableID = "parent_stable_id"
        case text
        case isBlocker = "is_blocker"
        case forLater = "for_later"
        case inProgress = "in_progress"
        case flagged
        case awaitingReview = "awaiting_review"
        case displayOrder = "display_order"
        case completed
        case completedAt = "completed_at"
        case notes, effort, deadline, owner, brief
        case scheduledDate = "scheduled_date"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case isFollowup = "is_followup"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        stableID = try values.decode(String.self, forKey: .stableID)
        // A malformed number is dropped rather than failing the whole todo.
        number = (try? values.decodeIfPresent(Int.self, forKey: .number)) ?? nil
        projectStableID = try values.decode(String.self, forKey: .projectStableID)
        parentStableID = try values.decodeIfPresent(String.self, forKey: .parentStableID)
        text = try values.decode(String.self, forKey: .text)
        isBlocker = try values.decode(Bool.self, forKey: .isBlocker)
        forLater = try values.decodeIfPresent(Bool.self, forKey: .forLater)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .isFollowup)
            ?? false
        inProgress = try values.decode(Bool.self, forKey: .inProgress)
        flagged = try values.decode(Bool.self, forKey: .flagged)
        awaitingReview = try values.decode(Bool.self, forKey: .awaitingReview)
        displayOrder = try values.decode(Int.self, forKey: .displayOrder)
        completed = try values.decode(Bool.self, forKey: .completed)
        completedAt = try values.decodeIfPresent(String.self, forKey: .completedAt)
        notes = try values.decode([AgendaNote].self, forKey: .notes)
        effort = try values.decodeIfPresent(Int.self, forKey: .effort)
        deadline = try values.decodeIfPresent(String.self, forKey: .deadline)
        // A malformed day is treated as absent rather than failing the todo.
        if values.contains(.scheduledDate) {
            if try values.decodeNil(forKey: .scheduledDate) {
                scheduledDate = .some(nil)
            } else if let day = try? values.decode(String.self, forKey: .scheduledDate) {
                scheduledDate = .some(day)
            } else {
                scheduledDate = nil
            }
        } else {
            scheduledDate = nil
        }
        owner = try values.decodeIfPresent(String.self, forKey: .owner) ?? ""
        brief = try values.decodeIfPresent(String.self, forKey: .brief) ?? ""
        createdAt = try values.decode(String.self, forKey: .createdAt)
        updatedAt = try values.decode(String.self, forKey: .updatedAt)
    }
}

public struct AgendaSnapshot: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let projects: [AgendaProjectRecord]
    public let todos: [AgendaTodoRecord]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case projects, todos
    }

    public init(
        schemaVersion: Int,
        generatedAt: String,
        projects: [AgendaProjectRecord],
        todos: [AgendaTodoRecord]
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.projects = projects
        self.todos = todos
    }
}

public struct AgendaTombstoneRecord: Codable, Hashable, Identifiable, Sendable {
    public let schemaVersion: Int
    public let entityKind: AgendaContractEntityKind
    public let stableID: String
    public let projectStableID: String?
    public let parentStableID: String?
    public let revision: Int
    public let deletedAt: String

    public var id: String {
        "\(entityKind.rawValue)-\(stableID)-r\(revision)"
    }

    public init(
        schemaVersion: Int = agendaContractSchemaVersion,
        entityKind: AgendaContractEntityKind,
        stableID: String,
        projectStableID: String? = nil,
        parentStableID: String? = nil,
        revision: Int,
        deletedAt: String
    ) {
        self.schemaVersion = schemaVersion
        self.entityKind = entityKind
        self.stableID = stableID
        self.projectStableID = projectStableID
        self.parentStableID = parentStableID
        self.revision = revision
        self.deletedAt = deletedAt
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case entityKind = "entity_kind"
        case stableID = "stable_id"
        case projectStableID = "project_stable_id"
        case parentStableID = "parent_stable_id"
        case revision
        case deletedAt = "deleted_at"
    }
}

public struct AgendaTombstoneSnapshot: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let tombstones: [AgendaTombstoneRecord]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case tombstones
    }
}

public struct AgendaCanonicalRecordV2: Codable, Hashable, Identifiable, Sendable {
    public let schemaVersion: Int
    public let entityKind: AgendaContractEntityKind
    public let stableID: String
    public let revision: Int
    public let structureRevision: Int?
    public let deleted: Bool
    public let payloadJSON: String

    public var id: String {
        "\(entityKind.rawValue)-\(stableID)-r\(revision)"
    }

    public init(
        schemaVersion: Int = agendaContractSchemaVersion,
        entityKind: AgendaContractEntityKind,
        stableID: String,
        revision: Int,
        structureRevision: Int? = nil,
        deleted: Bool = false,
        payloadJSON: String
    ) {
        self.schemaVersion = schemaVersion
        self.entityKind = entityKind
        self.stableID = stableID
        self.revision = revision
        self.structureRevision = structureRevision
        self.deleted = deleted
        self.payloadJSON = payloadJSON
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case entityKind = "entity_kind"
        case stableID = "stable_id"
        case revision, deleted
        case structureRevision = "structure_revision"
        case payloadJSON = "payload_json"
    }
}

public struct AgendaCanonicalManifestEntry: Codable, Hashable, Sendable {
    public let entityKind: AgendaContractEntityKind
    public let stableID: String
    public let revision: Int
    public let structureRevision: Int?
    public let deleted: Bool

    public init(
        entityKind: AgendaContractEntityKind,
        stableID: String,
        revision: Int,
        structureRevision: Int? = nil,
        deleted: Bool = false
    ) {
        self.entityKind = entityKind
        self.stableID = stableID
        self.revision = revision
        self.structureRevision = structureRevision
        self.deleted = deleted
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        entityKind = try values.decode(
            AgendaContractEntityKind.self,
            forKey: .entityKind
        )
        stableID = try values.decode(String.self, forKey: .stableID)
        revision = try values.decode(Int.self, forKey: .revision)
        structureRevision = try values.decodeIfPresent(
            Int.self,
            forKey: .structureRevision
        )
        deleted = try values.decodeIfPresent(Bool.self, forKey: .deleted)
            ?? false
    }

    public static func latestStates(
        canonicals: [AgendaCanonicalRecordV2],
        tombstones: [AgendaTombstoneRecord]
    ) -> [AgendaCanonicalManifestEntry] {
        var entries: [String: AgendaCanonicalManifestEntry] = [:]
        for canonical in canonicals {
            let key = "\(canonical.entityKind.rawValue):\(canonical.stableID)"
            let entry = AgendaCanonicalManifestEntry(
                entityKind: canonical.entityKind,
                stableID: canonical.stableID,
                revision: canonical.revision,
                structureRevision: canonical.structureRevision
            )
            if entry.revision >= (entries[key]?.revision ?? -1) {
                entries[key] = entry
            }
        }
        for tombstone in tombstones {
            let key = "\(tombstone.entityKind.rawValue):\(tombstone.stableID)"
            let entry = AgendaCanonicalManifestEntry(
                entityKind: tombstone.entityKind,
                stableID: tombstone.stableID,
                revision: tombstone.revision,
                deleted: true
            )
            if entry.revision >= (entries[key]?.revision ?? -1) {
                entries[key] = entry
            }
        }
        return entries.values.sorted {
            ($0.entityKind.rawValue, $0.stableID)
                < ($1.entityKind.rawValue, $1.stableID)
        }
    }

    enum CodingKeys: String, CodingKey {
        case entityKind = "entity_kind"
        case stableID = "stable_id"
        case revision
        case structureRevision = "structure_revision"
        case deleted
    }
}

public struct AgendaCanonicalSnapshotV2: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let records: [AgendaCanonicalRecordV2]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case records
    }
}

/// One user-defined board row ("priority tier"), in display order.
public struct AgendaRowDefinition: Codable, Hashable, Sendable {
    public let key: String
    public let label: String

    public init(key: String, label: String) {
        self.key = key
        self.label = label
    }
}

/// The Mac's other board settings, for the phone's settings pane. The daily
/// goal and points switch travel in their own snapshot fields.
public struct AgendaBoardSettings: Codable, Hashable, Sendable {
    /// Points (or tasks) a day that earns a fully green velocity pill.
    public let velGoal: Double
    /// Hours a completed todo stays on the board.
    public let retireHours: Int
    /// "activity" or "manual": how projects are ordered in each row.
    public let boardSort: String

    public init(velGoal: Double, retireHours: Int, boardSort: String) {
        self.velGoal = velGoal
        self.retireHours = retireHours
        self.boardSort = boardSort
    }

    enum CodingKeys: String, CodingKey {
        case velGoal = "vel_goal"
        case retireHours = "retire_hours"
        case boardSort = "board_sort"
    }
}

public struct AgendaBoardOrderSnapshot: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let rows: [String: [String]]
    /// The user's rows, top to bottom. Optional: snapshots published before
    /// rows became editable don't carry it, and clients then fall back to the
    /// default rows.
    public let rowDefinitions: [AgendaRowDefinition]?
    /// Whether the Mac uses effort points. Optional: older snapshots omit it,
    /// and clients then treat points as on. Stored efforts are never dropped.
    public let pointsEnabled: Bool?
    /// The Mac's daily goal in points (or tasks, with points off), for the
    /// progress dots. Optional: older snapshots omit it.
    public let dailyGoal: Int?
    /// Dates ("YYYY-MM-DD") whose workday/holiday status is flipped from
    /// the natural weekday/weekend one. Optional: older snapshots omit it.
    public let dayOverrides: [String]?
    /// Open todos an agent is working on right now. Carried here, not on
    /// the todos, so starting or stopping never changes a todo's revision.
    public let runningTodoIDs: [String]?
    /// Open todos worked on before and not finished, with no agent on them
    /// now (the Mac's "touched" look). Display only, like runningTodoIDs.
    /// Optional: older snapshots omit it, and clients then show none.
    public let touchedTodoIDs: [String]?
    /// The rest of the board settings. Optional: older snapshots omit it.
    public let settings: AgendaBoardSettings?
    /// Whether the Mac accepts a phone's sequenced scalar edits that build on
    /// the same phone's unconfirmed ones. Optional: older Macs omit it, and
    /// the phone then waits for each change to be confirmed.
    public let chainedScalarEdits: Bool?
    /// Open todos' numbers (#1234) by stable id, for display. Todos also carry
    /// `number` in their canonical payload; this covers open todos whose
    /// canonical predates it. Optional: older snapshots omit it.
    public let todoNumbers: [String: Int]?
    /// Planned days ("YYYY-MM-DD", the calendar, Labs) by stable id, for
    /// todos whose canonical may predate the payload's `scheduled_date`:
    /// open todos, and finished ones planned for recent days. Present (even
    /// empty) means the Mac accepts `scheduled_date` in the phone's scalar
    /// edits; older Macs omit it and refuse the field.
    public let scheduledDates: [String: String]?
    /// Whether the Mac accepts `note_edits` (new and rewritten todo notes)
    /// in the phone's scalar edits. Optional: older Macs omit it and refuse
    /// the field, so the phone shows notes read-only.
    public let noteEdits: Bool?

    public init(
        schemaVersion: Int = agendaContractSchemaVersion,
        generatedAt: String,
        rows: [String: [String]],
        rowDefinitions: [AgendaRowDefinition]? = nil,
        pointsEnabled: Bool? = nil,
        dailyGoal: Int? = nil,
        dayOverrides: [String]? = nil,
        runningTodoIDs: [String]? = nil,
        settings: AgendaBoardSettings? = nil,
        touchedTodoIDs: [String]? = nil,
        chainedScalarEdits: Bool? = nil,
        todoNumbers: [String: Int]? = nil,
        scheduledDates: [String: String]? = nil,
        noteEdits: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.rows = rows
        self.rowDefinitions = rowDefinitions
        self.pointsEnabled = pointsEnabled
        self.dailyGoal = dailyGoal
        self.dayOverrides = dayOverrides
        self.runningTodoIDs = runningTodoIDs
        self.touchedTodoIDs = touchedTodoIDs
        self.settings = settings
        self.chainedScalarEdits = chainedScalarEdits
        self.todoNumbers = todoNumbers
        self.scheduledDates = scheduledDates
        self.noteEdits = noteEdits
    }

    /// Whether two snapshots say the same thing (ignoring when each was
    /// generated): the Mac republishes only when this is false.
    public func hasSameContent(as other: AgendaBoardOrderSnapshot) -> Bool {
        rows == other.rows
            && rowDefinitions == other.rowDefinitions
            && pointsEnabled == other.pointsEnabled
            && dailyGoal == other.dailyGoal
            && dayOverrides == other.dayOverrides
            && runningTodoIDs == other.runningTodoIDs
            && touchedTodoIDs == other.touchedTodoIDs
            && settings == other.settings
            && chainedScalarEdits == other.chainedScalarEdits
            && todoNumbers == other.todoNumbers
            && scheduledDates == other.scheduledDates
            && noteEdits == other.noteEdits
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case rows
        case rowDefinitions = "row_definitions"
        case pointsEnabled = "points_enabled"
        case dailyGoal = "daily_goal"
        case dayOverrides = "day_overrides"
        case runningTodoIDs = "running_todo_ids"
        case touchedTodoIDs = "touched_todo_ids"
        case settings
        case chainedScalarEdits = "chained_scalar_edits"
        case todoNumbers = "todo_numbers"
        case scheduledDates = "scheduled_dates"
        case noteEdits = "note_edits"
    }
}


/// What the Mac compares before republishing a usage record: the payload's
/// content hash, which leaves out when it was generated.
public struct AgendaUsageEnvelope: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let contentHash: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case contentHash = "content_hash"
    }

    public init(json: Data) throws {
        self = try JSONDecoder().decode(AgendaUsageEnvelope.self, from: json)
    }
}
