import AgendaSyncCore
import CloudKit
import Foundation
import SwiftData
#if DEBUG
import os

private let agendaPersistencePerformanceLog = OSLog(
    subsystem: "com.willschulz.Agenda",
    category: "TypingPerformance"
)
#endif

enum MobileAgendaStoreError: LocalizedError {
    case structureMutationPending

    var errorDescription: String? {
        switch self {
        case .structureMutationPending:
            "Wait for the current structure change to finish."
        }
    }
}

struct AgendaTodoConflict: Identifiable, Hashable {
    let mutationID: String
    let todoID: String
    let projectID: String?
    let macValue: String
    let proposedValue: String
    let isStructural: Bool
    let reason: String

    var id: String { mutationID }
    /// A refused delete (also structural).
    var isDelete = false
    /// The todo it was about, when one stands out ("Move “X” not made…").
    var subject: String? = nil

    /// What happened, in a line (the Needs Review list and the sheet).
    var reasonSummary: String {
        let what = AgendaUndo.actionName(
            isDelete ? "Delete" : isStructural ? "Move" : "Edit", subject
        )
        switch reason {
        case "stale_structure_revision":
            return "\(what) not made: this list changed on your Mac first"
        case "stale_revision":
            return isStructural && !isDelete
                ? "\(what) not made: this list changed on your Mac first"
                : "\(what) not made: this todo changed on your Mac first"
        case "invalid_payload":
            return isStructural && !isDelete
                ? "\(what) not made: your Mac couldn’t fit it into this list"
                : "\(what) not made: your Mac couldn’t apply it"
        case "entity_deleted":
            return "\(what) not made: the todo was deleted on your Mac"
        default:
            return "\(what) not made: your Mac couldn’t apply it"
        }
    }

    /// What the two choices do.
    var nextStep: String {
        if isDelete {
            return "Keep Mac keeps the todo. Retry Mine asks your Mac to delete it again."
        }
        if isStructural {
            return "Keep Mac leaves the list as your Mac has it. Retry Mine makes your move "
                + "again, fitted into the list as it is now."
        }
        return "Keep Mac keeps your Mac’s version. Retry Mine sends your change again on top of it."
    }
}

struct AgendaPendingMutationSummary: Equatable {
    let count: Int
    let stalledCount: Int
    let oldestObservedAt: Date?
}

/// Mac deletions that tripped the collapse guard, held for human review
/// instead of failing every sync cycle. Approving applies exactly this set;
/// only the count cap is bypassed, and the explicit-descendant checks still run.
struct AgendaHeldDeletionBatch: Codable, Equatable {
    let tombstones: [AgendaTombstoneRecord]
    let projectCount: Int
    let todoCount: Int
    let heldAt: Date

    var fingerprint: String {
        tombstones.map(\.id).sorted().joined(separator: "|")
    }
}

struct AgendaHeldDeletionItem: Identifiable, Equatable {
    let id: String
    let kind: AgendaContractEntityKind
    let title: String
    let projectName: String?
}

@Model
final class CachedProject {
    @Attribute(.unique) var stableID: String
    var name: String
    var category: String
    var displayOrder: Int
    var archived: Bool
    var payload: Data
    var systemFields: Data?
    var syncRevision: Int = 0
    var structureRevision: Int = 0
    var deletedAt: String?

    init(value: AgendaProjectRecord, payload: Data, systemFields: Data?) {
        stableID = value.stableID
        name = value.name
        category = value.category
        displayOrder = value.displayOrder
        archived = value.archived
        self.payload = payload
        self.systemFields = systemFields
        syncRevision = 0
        structureRevision = value.structureRevision ?? 0
        deletedAt = nil
    }
}

@Model
final class CachedTodo {
    @Attribute(.unique) var stableID: String
    var projectStableID: String
    var parentStableID: String?
    var text: String
    var displayOrder: Int
    var completed: Bool
    var updatedAt: String
    var payload: Data
    var systemFields: Data?
    var syncRevision: Int = 0
    var deletedAt: String?

    init(value: AgendaTodoRecord, payload: Data, systemFields: Data?) {
        stableID = value.stableID
        projectStableID = value.projectStableID
        parentStableID = value.parentStableID
        text = value.text
        displayOrder = value.displayOrder
        completed = value.completed
        updatedAt = value.updatedAt
        self.payload = payload
        self.systemFields = systemFields
        syncRevision = 0
        deletedAt = nil
    }
}

@Model
final class SyncMetadata {
    @Attribute(.unique) var key: String
    var value: Data

    init(key: String, value: Data) {
        self.key = key
        self.value = value
    }
}

@Model
final class CachedTombstone {
    @Attribute(.unique) var recordID: String
    var entityKind: String
    var stableID: String
    var projectStableID: String?
    var parentStableID: String?
    var revision: Int
    var deletedAt: String

    init(value: AgendaTombstoneRecord) {
        recordID = value.id
        entityKind = value.entityKind.rawValue
        stableID = value.stableID
        projectStableID = value.projectStableID
        parentStableID = value.parentStableID
        revision = value.revision
        deletedAt = value.deletedAt
    }
}

@MainActor
final class MobileAgendaStore: ObservableObject, AgendaCloudSyncStore, @unchecked Sendable {
    @Published private(set) var projects: [ProjectViewValue] = []
    @Published private(set) var todos: [TodoViewValue] = []
    @Published private(set) var lastError: String?
    /// The sync condition worth showing (offline, signed out, iCloud full
    /// or down for a while), kept apart from `lastError`, which is for real
    /// failures. Offline is shown quietly; see `AgendaSyncNotice`.
    @Published private(set) var syncNotice: AgendaSyncNotice?
    private var syncIssues = AgendaSyncIssueTracker()
    @Published private(set) var pendingTodoIDs = Set<String>()
    /// The pending todos whose change has waited longer than
    /// `quietPendingInterval`: only these show the cloud mark. A change on
    /// its way as usual shows nothing.
    @Published private(set) var waitingTodoIDs = Set<String>()
    /// When each pending todo's oldest unconfirmed change was made.
    private var pendingSince: [String: Date] = [:]
    private var waitingTask: Task<Void, Never>?
    @Published private(set) var pendingCreateTodoIDs = Set<String>()
    /// Todos that can't take another edit until the Mac answers: ones in a
    /// pending delete and, with a Mac that can't chain edits, any todo with
    /// a change still pending (a new todo included). A new todo, one coming
    /// back from an undone delete, or one in a pending move takes edits at
    /// once: they wait on the phone as long as they must (`holdEdit`).
    @Published private(set) var statusLockedTodoIDs = Set<String>()
    /// The Mac accepts sequenced edits that build on this phone's own
    /// unconfirmed ones, so a todo can take several changes in a row.
    @Published private(set) var chainedEditsSupported = false
    @Published private(set) var pendingProjectIDs = Set<String>()
    @Published private(set) var pendingMutationCount = 0
    @Published private(set) var stalledPendingMutationCount = 0
    @Published private(set) var oldestPendingMutationAt: Date?
    @Published private(set) var conflicts: [AgendaTodoConflict] = []
    @Published private(set) var boardOrderRows: [String: [String]] = [:]
    /// The user's rows from the Mac (nil until a snapshot carrying them arrives).
    @Published private(set) var rowDefinitions: [AgendaRowDefinition]?
    /// Effort points are shown unless the Mac has switched them off.
    @Published private(set) var pointsEnabled = true
    /// The Mac's daily goal, for the progress dots.
    @Published private(set) var dailyGoal = 10
    /// Days flipped from their natural workday/weekend status on the Mac.
    @Published private(set) var dayOverrides = Set<String>()
    /// Open todos an agent is working on right now.
    @Published private(set) var runningTodoIDs = Set<String>()
    /// Open todos worked on before and not finished, nobody on them now.
    @Published private(set) var touchedTodoIDs = Set<String>()
    /// Day overrides sent from this phone and not yet shown back by the
    /// Mac: date to the desired state.
    @Published private(set) var pendingDayOverrides: [String: Bool] = [:]
    /// Board settings changed on this phone and not yet shown back by the
    /// Mac: setting name to the desired value.
    @Published private(set) var pendingSettings: [String: AgendaSettingValue] = [:]
    /// The board settings in effect here (the Mac's plus pending changes).
    @Published private(set) var settings = AgendaEffectiveSettings()
    private var boardOrderSnapshot: AgendaBoardOrderSnapshot?
    /// Open todos' numbers from the board order, for todos whose own payload
    /// doesn't carry one yet.
    private var todoNumbersByID: [String: Int] = [:]
    /// Planned days (the calendar, Labs) from the board order, for todos
    /// whose own payload doesn't carry `scheduled_date` yet.
    private var scheduledDatesByID: [String: String] = [:]
    /// Whether the Mac takes `scheduled_date` in this phone's edits: its
    /// board order carries `scheduled_dates` (even empty). Older Macs
    /// refuse the field, so the phone offers planning only when this is on.
    @Published private(set) var scheduledDatesSupported = false
    /// Whether the Mac takes note changes from this phone; an older Mac
    /// refuses them, and the details sheet then only shows notes.
    @Published private(set) var noteEditsSupported = false
    @Published private(set) var heldDeletionBatch: AgendaHeldDeletionBatch?
    /// The Mac's AI usage (read-only): the dials' readings and the panel.
    @Published private(set) var usageLimits: AgendaUsageLimits?
    @Published private(set) var usageSummary: AgendaUsageSummary?

    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }
    private var tombstoneRevisions: [String: Int] = [:]
    /// Each shown todo as last decoded, so a reload decodes only what
    /// changed.
    private struct DecodedTodo {
        let payload: Data
        let record: AgendaTodoRecord
    }
    private var decodedTodos: [String: DecodedTodo] = [:]
    private var loadedTodoRows: [CachedTodo]?
    static let pendingStallInterval: TimeInterval = 120
    /// How long a change waits for the Mac before its todo says so.
    static var quietPendingInterval: TimeInterval {
#if DEBUG
        // UI tests: `-AgendaPendingMarkAfter 0` shows the mark at once.
        if let seconds = UserDefaults.standard.string(forKey: "AgendaPendingMarkAfter")
            .flatMap(Double.init) {
            return seconds
        }
#endif
        return pendingStallInterval
    }

    /// Kept in memory only (the sample board, previews, tests): nothing of
    /// it is written to disk.
    let isInMemoryOnly: Bool

    /// `storeURL` is for tests that reopen a store, as a relaunch does.
    init(inMemory: Bool = false, storeURL: URL? = nil) {
        isInMemoryOnly = storeURL == nil && inMemory
        do {
            let configuration = storeURL.map {
                ModelConfiguration("AgendaOffline", url: $0, cloudKitDatabase: .none)
            } ?? ModelConfiguration(
                "AgendaOffline",
                isStoredInMemoryOnly: inMemory,
                cloudKitDatabase: .none
            )
            container = try ModelContainer(
                for: CachedProject.self,
                CachedTodo.self,
                CachedTombstone.self,
                SyncMetadata.self,
                configurations: configuration
            )
        } catch {
            fatalError("Could not open Agenda's offline store: \(error)")
        }
        reloadTombstoneIndex()
        reloadBoardOrder()
        reloadUsage()
        heldDeletionBatch = metadataValue(key: Self.heldDeletionKey).flatMap {
            try? JSONDecoder().decode(AgendaHeldDeletionBatch.self, from: $0)
        }
        reloadPublishedValues()
    }

    func loadEngineState() async -> CKSyncEngine.State.Serialization? {
        let key = "cksyncengine-state"
        var descriptor = FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard
            let data = try? context.fetch(descriptor).first?.value
        else { return nil }
        return try? JSONDecoder().decode(
            CKSyncEngine.State.Serialization.self,
            from: data
        )
    }

    func applyBoardOrder(_ snapshot: AgendaBoardOrderSnapshot) {
        guard snapshot.schemaVersion == agendaContractSchemaVersion else { return }
        let key = "board-order-v2"
        let cached = metadataValue(key: key).flatMap {
            try? JSONDecoder().decode(AgendaBoardOrderSnapshot.self, from: $0)
        }
        if let cached, cached.generatedAt > snapshot.generatedAt { return }
        if cached != snapshot {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            upsertMetadata(key: key, value: data)
        }
        let wasChained = chainedEditsSupported
        let numbersBefore = todoNumbersByID
        let daysBefore = scheduledDatesByID
        publishBoardOrder(snapshot)
        let settled = [
            reconcilePendingSettings(snapshot: snapshot),
            reconcilePendingDays(snapshot: snapshot),
        ].contains(true)
        if context.hasChanges { try? context.save() }
        if settled || chainedEditsSupported != wasChained || todoNumbersByID != numbersBefore
            || scheduledDatesByID != daysBefore {
            // Which todos wait for the Mac depends on chaining; numbers show
            // on the todos themselves.
            reloadPublishedValues()
        }
    }

    private func publishBoardOrder(_ snapshot: AgendaBoardOrderSnapshot) {
        if boardOrderRows != snapshot.rows {
            boardOrderRows = snapshot.rows
        }
        if rowDefinitions != snapshot.rowDefinitions {
            rowDefinitions = snapshot.rowDefinitions
        }
        boardOrderSnapshot = snapshot
        publishSettings()
        let overrides = Set(snapshot.dayOverrides ?? [])
        if dayOverrides != overrides { dayOverrides = overrides }
        let running = Set(snapshot.runningTodoIDs ?? [])
        if runningTodoIDs != running { runningTodoIDs = running }
        let touched = Set(snapshot.touchedTodoIDs ?? [])
        if touchedTodoIDs != touched { touchedTodoIDs = touched }
        let chained = snapshot.chainedScalarEdits == true
        if chainedEditsSupported != chained { chainedEditsSupported = chained }
        todoNumbersByID = snapshot.todoNumbers ?? [:]
        scheduledDatesByID = snapshot.scheduledDates ?? [:]
        let daysSupported = snapshot.scheduledDates != nil
        if scheduledDatesSupported != daysSupported { scheduledDatesSupported = daysSupported }
        let notes = snapshot.noteEdits == true
        if noteEditsSupported != notes { noteEditsSupported = notes }
    }

    private func reloadBoardOrder() {
        guard
            let data = metadataValue(key: "board-order-v2"),
            let snapshot = try? JSONDecoder().decode(
                AgendaBoardOrderSnapshot.self,
                from: data
            ),
            snapshot.schemaVersion == agendaContractSchemaVersion
        else { return }
        publishBoardOrder(snapshot)
    }

    // MARK: AI usage from the Mac

    /// Keep a usage record (the limits or the summary), unless the cached
    /// one is newer. Unreadable records are ignored: usage is optional.
    func applyUsage(_ record: CKRecord) {
        guard let json = try? AgendaCloudRecord.decodeUsage(record) else { return }
        applyUsage(json: json, recordName: record.recordID.recordName)
    }

    func applyUsage(json: Data, recordName: String) {
        guard let incoming = try? AgendaUsageEnvelope(json: json) else { return }
        if let cached = metadataValue(key: recordName),
           let current = try? AgendaUsageEnvelope(json: cached) {
            if current.contentHash == incoming.contentHash { return }
            if current.generatedAt > incoming.generatedAt { return }
        }
        guard publishUsage(json: json, recordName: recordName) else { return }
        upsertMetadata(key: recordName, value: json)
        try? context.save()
    }

    @discardableResult
    private func publishUsage(json: Data, recordName: String) -> Bool {
        let decoder = JSONDecoder()
        switch recordName {
        case AgendaCloudRecord.usageLimitsID.recordName:
            guard let value = try? decoder.decode(AgendaUsageLimits.self, from: json) else { return false }
            if usageLimits != value { usageLimits = value }
        case AgendaCloudRecord.usageSummaryID.recordName:
            guard let value = try? decoder.decode(AgendaUsageSummary.self, from: json) else { return false }
            if usageSummary != value { usageSummary = value }
        default:
            return false
        }
        return true
    }

    private func reloadUsage() {
        for id in [AgendaCloudRecord.usageLimitsID, AgendaCloudRecord.usageSummaryID] {
            if let json = metadataValue(key: id.recordName) {
                publishUsage(json: json, recordName: id.recordName)
            }
        }
    }

    /// Lay this phone's pending setting changes over the Mac's settings, so
    /// a change shows at once.
    private func publishSettings() {
        let next = AgendaEffectiveSettings(snapshot: boardOrderSnapshot, pending: pendingSettings)
        if settings != next { settings = next }
        if pointsEnabled != next.pointsEnabled { pointsEnabled = next.pointsEnabled }
        if dailyGoal != next.dailyGoal { dailyGoal = next.dailyGoal }
    }

    // MARK: Board settings from the phone

    /// Ask the Mac to set one board setting. Desired value, so a duplicate
    /// delivery changes nothing.
    func makeSettingMutation(name: String, value: AgendaSettingValue) throws -> CKRecord {
        try prepareMutation(
            entityID: name,
            operation: .scalarEdit,
            baseRevision: 0,
            proposedPayload: canonicalJSON(["value": value.jsonValue]),
            entityKind: .setting
        )
    }

    /// A setting change stays pending until the Mac's board order shows it,
    /// or until a board order arrives after the Mac accepted it.
    /// Returns whether any was settled (the board then needs a reload).
    private func reconcilePendingSettings(snapshot: AgendaBoardOrderSnapshot) -> Bool {
        var settled = false
        for proposal in pendingMutations() where proposal.entityKind == .setting {
            let wanted = AgendaSettingValue.from(
                payload: proposal.proposedPayload, name: proposal.entityID
            )
            let shown = AgendaEffectiveSettings.shown(proposal.entityID, in: snapshot)
            let accepted = metadataValue(
                key: "day-mutation-accepted-\(proposal.mutationID)"
            ) != nil
            if wanted == nil || wanted == shown || accepted {
                clearPendingMutationMetadata(mutationID: proposal.mutationID)
                deleteMetadata(key: "day-mutation-accepted-\(proposal.mutationID)")
                settled = true
            }
        }
        return settled
    }

    // MARK: Day overrides from the phone

    /// Ask the Mac to mark `date` ("YYYY-MM-DD") as flipped from its
    /// natural workday/weekend status (or not). Desired state, so a
    /// duplicate delivery can't flip it back.
    func makeDayOverrideMutation(date: String, overridden: Bool) throws -> CKRecord {
        try prepareMutation(
            entityID: date,
            operation: .scalarEdit,
            baseRevision: 0,
            proposedPayload: canonicalJSON(["overridden": overridden]),
            entityKind: .day
        )
    }

    /// A day change stays pending until the Mac's board order shows it, or
    /// until a board order arrives after the Mac accepted it (someone may
    /// have flipped the day back on the Mac meanwhile).
    /// Returns whether any was settled (the board then needs a reload).
    private func reconcilePendingDays(snapshot: AgendaBoardOrderSnapshot) -> Bool {
        var settled = false
        let shown = Set(snapshot.dayOverrides ?? [])
        for proposal in pendingMutations() where proposal.entityKind == .day {
            let wanted = Self.dayOverrideValue(proposal)
            let accepted = metadataValue(
                key: "day-mutation-accepted-\(proposal.mutationID)"
            ) != nil
            if wanted == shown.contains(proposal.entityID) || accepted {
                clearPendingMutationMetadata(mutationID: proposal.mutationID)
                deleteMetadata(key: "day-mutation-accepted-\(proposal.mutationID)")
                settled = true
            }
        }
        return settled
    }

    static func dayOverrideValue(_ proposal: AgendaMutationProposal) -> Bool? {
        guard
            let data = proposal.proposedPayload?.data(using: .utf8),
            let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return payload["overridden"] as? Bool
    }

    func saveEngineState(
        _ state: CKSyncEngine.State.Serialization
    ) async {
        guard let data = try? JSONEncoder().encode(state) else { return }
        upsertMetadata(key: "cksyncengine-state", value: data)
        try? context.save()
    }

    func prepareEngineState(version: Int) {
        cleanupOrphanedConflictMetadata()
        let key = "cksyncengine-state-version"
        let current = metadataValue(key: key).flatMap {
            try? JSONDecoder().decode(Int.self, from: $0)
        } ?? 0
        guard current < version else { return }
        deleteMetadata(key: "cksyncengine-state")
        if let data = try? JSONEncoder().encode(version) {
            upsertMetadata(key: key, value: data)
        }
        try? context.save()
    }

    private func cleanupOrphanedConflictMetadata() {
        let all = (try? context.fetch(FetchDescriptor<SyncMetadata>())) ?? []
        let proposalIDs = Set(
            all.compactMap {
                $0.key.hasPrefix("conflict-proposal-")
                    ? String($0.key.dropFirst("conflict-proposal-".count))
                    : nil
            }
        )
        for metadata in all where metadata.key.hasPrefix("mutation-conflict-") {
            let mutationID = String(
                metadata.key.dropFirst("mutation-conflict-".count)
            )
            if !proposalIDs.contains(mutationID) {
                context.delete(metadata)
            }
        }
        try? context.save()
    }

    @discardableResult
    func applyFetchedCycle(_ cycle: AgendaCloudFetchCycle) async -> Bool {
        if metadataBool(key: "account-quarantined") {
            lastError = "iCloud account changed; remote work is quarantined."
            return false
        }
        for record in cycle.records where record.recordType == AgendaCloudRecord.usageType {
            applyUsage(record)
        }
        var tombstones: [AgendaTombstoneRecord] = []
        var unreadableTombstone = false
        for record in cycle.records where record.recordType == AgendaCloudRecord.tombstoneType {
            do {
                tombstones.append(try AgendaCloudRecord.decodeTombstone(record))
            } catch {
                unreadableTombstone = true
            }
        }

        applyCanonicalV2Records(cycle.records)
        applyResultRecords(cycle.records)
        applyCanonicalRecords(cycle.records)

        var cycleAccepted = false
        if cycle.zoneDeleted {
            lastError = "CloudKit zone deletion quarantined; cached data was preserved."
        } else if !cycle.physicalDeletions.isEmpty {
            lastError = "Physical CloudKit deletions quarantined; cached data was preserved."
        } else if unreadableTombstone {
            lastError = "A newer or unreadable tombstone was quarantined."
        } else {
            cycleAccepted = applyGuardedTombstones(tombstones)
        }
        if cycleAccepted {
            updateLiveCountBaselines()
        }
        // Most checks bring nothing. With no change waiting for the Mac
        // either (how long one has waited shows on the board), the board is
        // already right.
        if cycle.records.isEmpty, !context.hasChanges, pendingMutationCount == 0 {
            return cycleAccepted
        }
        try? context.save()
        reloadPublishedValues()
        return cycleAccepted
    }

    private func applyCanonicalRecords(_ records: [CKRecord]) {
        for record in records {
            do {
                let systemFields = try AgendaCloudRecord.archiveSystemFields(record)
                switch record.recordType {
                case AgendaCloudRecord.projectType:
                    let value = try AgendaCloudRecord.decodeProject(record)
                    try upsert(project: value, systemFields: systemFields)
                case AgendaCloudRecord.todoType:
                    let value = try AgendaCloudRecord.decodeTodo(record)
                    try upsert(todo: value, systemFields: systemFields)
                default:
                    continue
                }
            } catch {
                lastError = "Skipped an unreadable CloudKit record."
            }
        }
    }

    private func applyCanonicalV2Records(_ records: [CKRecord]) {
        for record in records where record.recordType == AgendaCloudRecord.canonicalType {
            do {
                let canonical = try AgendaCloudRecord.decodeCanonical(record)
                let priorTombstone = tombstoneRevision(
                    kind: canonical.entityKind,
                    stableID: canonical.stableID
                ) ?? -1
                let priorLive = liveRevision(
                    kind: canonical.entityKind,
                    stableID: canonical.stableID
                ) ?? -1
                guard
                    canonical.revision > priorTombstone,
                    canonical.revision >= priorLive
                else { continue }
                clearTombstones(
                    kind: canonical.entityKind,
                    stableID: canonical.stableID
                )
                let systemFields = try AgendaCloudRecord.archiveSystemFields(record)
                let payload = Data(canonical.payloadJSON.utf8)
                if canonical.entityKind == .project {
                    let value = try JSONDecoder().decode(
                        AgendaProjectRecord.self, from: payload
                    )
                    try upsert(project: value, systemFields: systemFields)
                    try applyCanonicalStructure(
                        payload: canonical.payloadJSON,
                        projectID: canonical.stableID
                    )
                    setRevision(
                        kind: .project,
                        stableID: canonical.stableID,
                        revision: canonical.revision
                    )
                    setStructureRevision(
                        stableID: canonical.stableID,
                        revision: canonical.structureRevision
                            ?? value.structureRevision
                            ?? 0
                    )
                } else {
                    let value = try JSONDecoder().decode(
                        AgendaTodoRecord.self, from: payload
                    )
                    try upsert(todo: value, systemFields: systemFields)
                    setRevision(
                        kind: .todo,
                        stableID: canonical.stableID,
                        revision: canonical.revision
                    )
                }
                reconcileStoredResults(entityID: canonical.stableID)
            } catch {
                lastError = "A schema-2 canonical record was quarantined."
            }
        }
    }

    private func applyResultRecords(_ records: [CKRecord]) {
        for record in records where record.recordType == AgendaCloudRecord.resultType {
            do {
                let result = try AgendaCloudRecord.decodeResult(record)
                let resultData = try JSONEncoder().encode(result)
                upsertMetadata(
                    key: "mutation-result-\(result.mutationID)",
                    value: resultData
                )
                if let pending = metadataValue(
                    key: "pending-mutation-\(result.mutationID)"
                ),
                   let proposal = try? JSONDecoder().decode(
                       AgendaMutationProposal.self, from: pending
                   ),
                   AgendaSyncContract.fingerprint(mutation: proposal)
                    == result.mutationFingerprint {
                    if result.outcome == .conflict {
                        upsertMetadata(
                            key: "conflict-proposal-\(result.mutationID)",
                            value: pending
                        )
                        clearPendingMutationMetadata(
                            mutationID: result.mutationID,
                            clearStructureScope: false
                        )
                    } else if result.outcome == .quarantine {
                        lastError = "A pending edit was quarantined: \(result.reason)."
                    }
                }
                if result.outcome == .conflict {
                    upsertMetadata(
                        key: "mutation-conflict-\(result.mutationID)",
                        value: resultData
                    )
                }
                reconcilePending(result: result)
            } catch {
                lastError = "An unreadable mutation result was quarantined."
            }
        }
        collapseChainedConflicts()
    }

    /// A todo's chained edits each carry everything before them, so when
    /// several conflict, only the newest needs a decision. Earlier ones are
    /// dropped once a later edit to the same todo is pending or in conflict.
    private func collapseChainedConflicts() {
        let prefix = "conflict-proposal-"
        let conflicted = ((try? context.fetch(FetchDescriptor<SyncMetadata>())) ?? [])
            .filter { $0.key.hasPrefix(prefix) }
            .compactMap {
                try? JSONDecoder().decode(AgendaMutationProposal.self, from: $0.value)
            }
        let chained = (conflicted + pendingMutations()).filter {
            $0.operation == .scalarEdit
                && ($0.entityKind == .todo || $0.entityKind == nil)
                && $0.deviceSequence != nil
        }
        var newest: [String: Int] = [:]
        for mutation in chained {
            newest[mutation.entityID] = max(
                newest[mutation.entityID] ?? .min, mutation.deviceSequence ?? .min
            )
        }
        for conflict in conflicted {
            guard
                conflict.operation == .scalarEdit,
                let sequence = conflict.deviceSequence,
                let latest = newest[conflict.entityID],
                sequence < latest
            else { continue }
            deleteMetadata(key: "conflict-proposal-\(conflict.mutationID)")
            deleteMetadata(key: "mutation-conflict-\(conflict.mutationID)")
        }
    }

    func recordSavesSucceeded(_ records: [CKRecord]) async {
        applyCanonicalRecords(records)
        try? context.save()
        reloadPublishedValues()
    }

    func loadPendingRecords() async throws -> [CKRecord] {
        guard let data = metadataValue(key: "pending-records") else {
            return []
        }
        let archived = try JSONDecoder().decode([String: Data].self, from: data)
        let records = archived.values.compactMap(
            AgendaCloudRecord.unarchiveRecord
        )
        guard records.count == archived.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return records
    }

    func persistPendingRecords(_ records: [CKRecord]) async throws {
        var archived: [String: Data] = [:]
        if let data = metadataValue(key: "pending-records") {
            archived = try JSONDecoder().decode([String: Data].self, from: data)
        }
        for record in records {
            archived[record.recordID.recordName] = try AgendaCloudRecord.archiveRecord(
                record
            )
        }
        upsertMetadata(
            key: "pending-records",
            value: try JSONEncoder().encode(archived)
        )
        try context.save()
    }

    func removePendingRecordIDs(_ recordIDs: [CKRecord.ID]) async {
        guard let data = metadataValue(key: "pending-records") else { return }
        guard var archived = try? JSONDecoder().decode(
            [String: Data].self,
            from: data
        ) else {
            lastError = "The durable CloudKit queue is unreadable and was preserved."
            return
        }
        for recordID in recordIDs {
            archived[recordID.recordName] = nil
        }
        if let value = try? JSONEncoder().encode(archived) {
            upsertMetadata(key: "pending-records", value: value)
            try? context.save()
        }
    }

    func accountChanged() async {
        setMetadataBool(key: "account-quarantined", value: true)
        try? context.save()
    }

    func accountAvailable(accountMarker: String?) async {
        guard let accountMarker else { return }
        let prior: String?
        if let data = metadataValue(key: "account-marker") {
            prior = try? JSONDecoder().decode(String.self, from: data)
        } else {
            prior = nil
        }
        if prior == nil,
           let data = try? JSONEncoder().encode(accountMarker) {
            upsertMetadata(key: "account-marker", value: data)
        }
        if prior == nil || prior == accountMarker {
            setMetadataBool(key: "account-quarantined", value: false)
        }
        try? context.save()
    }

    func reportSyncError(_ message: String) async {
        if lastError != message {
            lastError = message
        }
        print("AgendaMobile: \(message)")
    }

    func clearSyncError() {
        if lastError != nil {
            lastError = nil
        }
    }

    func reportSyncIssue(_ issue: AgendaSyncIssue, detail: String) async {
        noteSyncIssue(issue, detail: detail)
    }

    /// Record why a sync step didn't go through. Expected conditions set
    /// `syncNotice`; real failures (`.failed`) and cancellations leave it
    /// alone (real save failures reach `lastError` through
    /// `reportSyncError`). The system text goes to the log, not the screen.
    func noteSyncIssue(
        _ issue: AgendaSyncIssue,
        detail: String?,
        now: Date = Date()
    ) {
        // `now` is when the failure happened; the notice is judged against
        // the current time.
        if let detail {
            print("AgendaMobile: sync \(issue): \(detail)")
        }
        syncIssues.report(issue, at: now)
        refreshSyncNotice()
    }

    /// A sync check went through: whatever condition there was is over.
    func clearSyncIssue() {
        syncIssues.clear()
        refreshSyncNotice()
    }

    func refreshSyncNotice(now: Date = Date()) {
        let next = syncIssues.notice(at: now)
        if syncNotice != next {
            syncNotice = next
        }
    }

    func cachedTombstoneState(
        entityKind: AgendaContractEntityKind,
        stableID: String
    ) -> (deletedAt: String?, payload: Data)? {
        let id = stableID
        if entityKind == .project {
            var descriptor = FetchDescriptor<CachedProject>(
                predicate: #Predicate { $0.stableID == id }
            )
            descriptor.fetchLimit = 1
            guard let cached = try? context.fetch(descriptor).first else {
                return nil
            }
            return (cached.deletedAt, cached.payload)
        }
        var descriptor = FetchDescriptor<CachedTodo>(
            predicate: #Predicate { $0.stableID == id }
        )
        descriptor.fetchLimit = 1
        guard let cached = try? context.fetch(descriptor).first else {
            return nil
        }
        return (cached.deletedAt, cached.payload)
    }

    func hasTombstoneSuppression(
        entityKind: AgendaContractEntityKind,
        stableID: String
    ) -> Bool {
        tombstoneRevision(kind: entityKind, stableID: stableID) != nil
    }

    func cachePendingMutation(
        _ mutation: AgendaMutationProposal,
        pendingTodoIDs: Set<String> = []
    ) throws {
        upsertMetadata(
            key: "pending-mutation-\(mutation.mutationID)",
            value: try JSONEncoder().encode(mutation)
        )
        let observedAtKey = "pending-mutation-observed-at-\(mutation.mutationID)"
        if metadataValue(key: observedAtKey) == nil {
            upsertMetadata(
                key: observedAtKey,
                value: try JSONEncoder().encode(Date())
            )
        }
        if !pendingTodoIDs.isEmpty {
            upsertMetadata(
                key: "pending-structure-scope-\(mutation.mutationID)",
                value: try JSONEncoder().encode(pendingTodoIDs.sorted())
            )
        }
        try context.save()
        reloadPublishedValues()
    }

    func isMutationPending(_ mutationID: String) -> Bool {
        metadataValue(key: "pending-mutation-\(mutationID)") != nil
    }

    func hasPendingCreate(todoID: String) -> Bool {
        pendingCreateTodoIDs.contains(todoID)
    }

    func pendingMutationRecords() -> [CKRecord] {
        pendingMutations().compactMap { try? AgendaCloudRecord.mutation($0) }
    }

    func replacePendingCreateText(
        todoID: String,
        text: String
    ) throws -> (record: CKRecord, replacedRecordID: CKRecord.ID)? {
        guard
            let prior = pendingMutations().first(where: {
                $0.entityID == todoID && $0.operation == .create
            }),
            let pendingData = metadataValue(key: "pending-records"),
            var archived = try? JSONDecoder().decode(
                [String: Data].self,
                from: pendingData
            ),
            archived["mutation-\(prior.mutationID)"] != nil,
            let raw = prior.proposedPayload?.data(using: .utf8),
            let payload = try? JSONSerialization.jsonObject(with: raw)
                as? [String: Any],
            let projectID = payload["project_stable_id"] as? String
        else { return nil }

        let replacement = AgendaMutationProposal(
            schemaVersion: agendaContractSchemaVersion,
            mutationID: UUID().uuidString.lowercased(),
            deviceID: prior.deviceID,
            entityID: prior.entityID,
            operation: .create,
            baseRevision: 0,
            proposedPayload: try canonicalJSON([
                "project_stable_id": projectID,
                "text": text.trimmingCharacters(in: .whitespacesAndNewlines),
            ]),
            entityKind: .todo
        )
        let oldRecord = try AgendaCloudRecord.mutation(prior)
        let newRecord = try AgendaCloudRecord.mutation(replacement)
        archived[oldRecord.recordID.recordName] = nil
        archived[newRecord.recordID.recordName] = try AgendaCloudRecord.archiveRecord(
            newRecord
        )
        clearPendingMutationMetadata(mutationID: prior.mutationID)
        upsertMetadata(
            key: "pending-mutation-\(replacement.mutationID)",
            value: try JSONEncoder().encode(replacement)
        )
        upsertMetadata(
            key: "pending-mutation-observed-at-\(replacement.mutationID)",
            value: try JSONEncoder().encode(Date())
        )
        upsertMetadata(
            key: "pending-records",
            value: try JSONEncoder().encode(archived)
        )
        replaceStructureChangeAhead(prior.mutationID, with: replacement.mutationID)
        try dropHeldText(todoID: prior.entityID)
        try context.save()
        reloadPublishedValues()
        return (newRecord, oldRecord.recordID)
    }

    func canonicalRecordsNeeded(
        _ entries: [AgendaCanonicalManifestEntry]
    ) -> [AgendaCanonicalManifestEntry] {
        let projects = (
            try? context.fetch(FetchDescriptor<CachedProject>())
        ) ?? []
        let todos = todoRows()
        let projectRevisions = Dictionary(
            uniqueKeysWithValues: projects.map {
                (
                    $0.stableID,
                    (scalar: $0.syncRevision, structure: $0.structureRevision)
                )
            }
        )
        let todoRevisions = Dictionary(
            uniqueKeysWithValues: todos.map {
                ($0.stableID, $0.syncRevision)
            }
        )
        return entries.filter { entry in
            if entry.deleted {
                if let revision = tombstoneRevision(
                    kind: entry.entityKind,
                    stableID: entry.stableID
                ), revision >= entry.revision {
                    return false
                }
                let liveRevision: Int?
                if entry.entityKind == .project {
                    liveRevision = projectRevisions[entry.stableID]?.scalar
                } else {
                    liveRevision = todoRevisions[entry.stableID]
                }
                return (liveRevision ?? -1) <= entry.revision
            }
            if entry.entityKind == .project {
                guard let local = projectRevisions[entry.stableID] else {
                    return true
                }
                return local.scalar < entry.revision
                    || local.structure < (entry.structureRevision ?? 0)
            }
            guard let local = todoRevisions[entry.stableID] else { return true }
            return local < entry.revision
        }
    }

    func makeCreateTodoMutation(
        projectID: String,
        text: String
    ) throws -> CKRecord {
        let payload = try canonicalJSON([
            "project_stable_id": projectID,
            "text": text.trimmingCharacters(in: .whitespacesAndNewlines),
        ])
        return try prepareMutation(
            entityID: UUID().uuidString.lowercased(),
            operation: .create,
            baseRevision: 0,
            proposedPayload: payload
        )
    }

    func makeEditTodoMutation(todoID: String, text: String) throws -> CKRecord {
        try prepareMutation(
            entityID: todoID,
            operation: .scalarEdit,
            baseRevision: try todoRevision(todoID),
            proposedPayload: canonicalJSON([
                "text": text.trimmingCharacters(in: .whitespacesAndNewlines),
            ])
        )
    }

    func makeCompletionMutation(
        todoID: String,
        completed: Bool
    ) throws -> CKRecord {
        try prepareMutation(
            entityID: todoID,
            operation: .scalarEdit,
            baseRevision: try todoRevision(todoID),
            proposedPayload: canonicalJSON(["completed": completed])
        )
    }

    /// A scalar edit carrying only the given fields (any subset the Mac
    /// accepts: text, completed, in_progress, flagged, awaiting_review,
    /// is_blocker, effort, deadline, owner, and scheduled_date when
    /// `scheduledDatesSupported`).
    func makeScalarPatchMutation(
        todoID: String,
        fields: [String: Any]
    ) throws -> CKRecord {
        try prepareMutation(
            entityID: todoID,
            operation: .scalarEdit,
            baseRevision: try todoRevision(todoID),
            proposedPayload: canonicalJSON(fields)
        )
    }

    func makeTodoUpdateMutation(
        todoID: String,
        values: AgendaTodoEditValues
    ) throws -> CKRecord {
        try prepareMutation(
            entityID: todoID,
            operation: .scalarEdit,
            baseRevision: try todoRevision(todoID),
            proposedPayload: canonicalJSON(Self.todoUpdateFields(values))
        )
    }

    /// Every field the details sheet saves.
    static func todoUpdateFields(_ values: AgendaTodoEditValues) -> [String: Any] {
        [
                "text": values.text.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ),
                "is_blocker": values.isBlocker,
                "for_later": values.forLater,
                "in_progress": values.completed ? false : values.inProgress,
                "flagged": values.completed ? false : values.flagged,
                "awaiting_review": values.completed
                    ? false : values.awaitingReview,
                "completed": values.completed,
                "effort": values.effort ?? NSNull(),
                "deadline": values.deadline ?? NSNull(),
                "owner": String(
                    values.owner.split(whereSeparator: \.isWhitespace)
                        .joined(separator: " ").prefix(60)
                ),
        ]
    }

    func makeStructureMutation(
        projectID: String,
        updates: [AgendaStructureUpdate],
        pendingTodoIDs: Set<String>
    ) throws -> CKRecord {
        guard !pendingProjectIDs.contains(projectID) else {
            throw MobileAgendaStoreError.structureMutationPending
        }
        let revisions = try projectRevisions(projectID)
        return try prepareMutation(
            entityID: projectID,
            operation: .structureEdit,
            baseRevision: revisions.scalar,
            baseStructureRevision: revisions.structure,
            proposedPayload: try structurePayload(updates),
            entityKind: .project,
            pendingTodoIDs: pendingTodoIDs
        )
    }

    func makeDeleteTodoMutation(todoID: String) throws -> CKRecord {
        try prepareMutation(
            entityID: todoID,
            operation: .delete,
            baseRevision: try todoRevision(todoID),
            proposedPayload: nil
        )
    }

    func keepMacValue(conflictID: String) {
        deleteMetadata(key: "conflict-proposal-\(conflictID)")
        deleteMetadata(key: "mutation-conflict-\(conflictID)")
        deleteMetadata(key: "pending-structure-scope-\(conflictID)")
        try? context.save()
        reloadPublishedValues()
    }

    func retryConflict(conflictID: String) throws -> CKRecord {
        guard
            let data = metadataValue(key: "conflict-proposal-\(conflictID)"),
            let prior = try? JSONDecoder().decode(
                AgendaMutationProposal.self, from: data
            )
        else { throw CocoaError(.fileNoSuchFile) }
        if prior.entityKind == .project {
            let revisions = try projectRevisions(prior.entityID)
            let pendingScope = structurePendingScope(
                mutationID: conflictID,
                fallback: []
            )
            var proposedPayload = prior.proposedPayload
            if prior.operation == .structureEdit,
               let raw = prior.proposedPayload?.data(using: .utf8),
               let object = try JSONSerialization.jsonObject(with: raw)
                    as? [String: Any],
               let rawUpdates = object["updates"] {
                let data = try JSONSerialization.data(withJSONObject: rawUpdates)
                let updates = try JSONDecoder().decode(
                    [AgendaStructureUpdate].self,
                    from: data
                )
                proposedPayload = try structurePayload(
                    AgendaStructurePlanner.rebasedUpdates(
                        todos: todos.filter {
                            $0.projectID == prior.entityID
                        },
                        proposed: updates,
                        requiredIDs: pendingScope
                    )
                )
            }
            keepMacValue(conflictID: conflictID)
            return try prepareMutation(
                entityID: prior.entityID,
                operation: prior.operation,
                baseRevision: revisions.scalar,
                baseStructureRevision: revisions.structure,
                proposedPayload: proposedPayload,
                entityKind: .project,
                pendingTodoIDs: pendingScope
            )
        }
        keepMacValue(conflictID: conflictID)
        return try prepareMutation(
            entityID: prior.entityID,
            operation: prior.operation,
            baseRevision: try todoRevision(prior.entityID),
            proposedPayload: prior.proposedPayload
        )
    }

    private func prepareMutation(
        entityID: String,
        operation: AgendaMutationOperation,
        baseRevision: Int,
        baseStructureRevision: Int = 0,
        proposedPayload: String?,
        entityKind: AgendaContractEntityKind = .todo,
        pendingTodoIDs: Set<String> = []
    ) throws -> CKRecord {
        var proposedPayload = proposedPayload
        var deviceSequence: Int?
        if chainedEditsSupported,
           operation == .scalarEdit,
           entityKind == .todo {
            // Carry every change still waiting for this todo, so whichever
            // edit the Mac applies last leaves the todo as the phone shows it.
            proposedPayload = try chainedScalarPayload(
                todoID: entityID,
                newest: proposedPayload
            )
            deviceSequence = nextDeviceSequence()
        }
        let mutation = AgendaMutationProposal(
            schemaVersion: agendaContractSchemaVersion,
            mutationID: UUID().uuidString.lowercased(),
            deviceID: deviceID(),
            entityID: entityID,
            operation: operation,
            baseRevision: baseRevision,
            baseStructureRevision: baseStructureRevision,
            proposedPayload: proposedPayload,
            entityKind: entityKind,
            deviceSequence: deviceSequence
        )
        try cachePendingMutation(mutation, pendingTodoIDs: pendingTodoIDs)
        noteStructureChangeAhead(mutation)
        return try AgendaCloudRecord.mutation(mutation)
    }

    private func todoRevision(_ stableID: String) throws -> Int {
        let id = stableID
        var descriptor = FetchDescriptor<CachedTodo>(
            predicate: #Predicate { $0.stableID == id }
        )
        descriptor.fetchLimit = 1
        guard let cached = try context.fetch(descriptor).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return cached.syncRevision
    }

    private func deviceID() -> String {
        if let data = metadataValue(key: "device-id"),
           let value = try? JSONDecoder().decode(String.self, from: data) {
            return value
        }
        let value = UUID().uuidString.lowercased()
        if let data = try? JSONEncoder().encode(value) {
            upsertMetadata(key: "device-id", value: data)
            try? context.save()
        }
        return value
    }

    /// The next number in this phone's edit sequence (stored, so it keeps
    /// rising across launches; the Mac orders a todo's edits by it).
    private func nextDeviceSequence() -> Int {
        var value = 0
        if let data = metadataValue(key: "device-sequence"),
           let stored = try? JSONDecoder().decode(Int.self, from: data) {
            value = stored
        }
        value += 1
        if let data = try? JSONEncoder().encode(value) {
            upsertMetadata(key: "device-sequence", value: data)
        }
        return value
    }

    /// This todo's unconfirmed scalar edits, oldest first.
    private func pendingScalarEdits(todoID: String) -> [AgendaMutationProposal] {
        Self.inSequenceOrder(
            pendingMutations().filter {
                $0.entityID == todoID
                    && $0.operation == .scalarEdit
                    && ($0.entityKind == .todo || $0.entityKind == nil)
            },
            observedAt: { [self] in
                metadataValue(key: "pending-mutation-observed-at-\($0)")
                    .flatMap { try? JSONDecoder().decode(Date.self, from: $0) }
            }
        )
    }

    /// Mutations in the order they were made: by device sequence, then by
    /// when they were first queued (unsequenced ones predate sequences).
    static func inSequenceOrder(
        _ mutations: [AgendaMutationProposal],
        observedAt: (String) -> Date?
    ) -> [AgendaMutationProposal] {
        mutations.sorted { lhs, rhs in
            let left = lhs.deviceSequence ?? Int.min
            let right = rhs.deviceSequence ?? Int.min
            if left != right { return left < right }
            return (observedAt(lhs.mutationID) ?? .distantPast)
                < (observedAt(rhs.mutationID) ?? .distantPast)
        }
    }

    /// The fields of every unconfirmed edit to this todo, oldest first, with
    /// the newest change on top: what the phone now shows for the todo.
    private func chainedScalarPayload(
        todoID: String,
        newest: String?
    ) throws -> String? {
        let earlier = pendingScalarEdits(todoID: todoID).map(\.proposedPayload)
        guard !earlier.isEmpty else { return newest }
        return try canonicalJSON(
            Self.mergedScalarFields(earlier + [newest])
        )
    }

    /// Later fields win. Completing clears in progress, flagged and needs
    /// review, as the Mac does, so a merged edit never asks for both.
    static func mergedScalarFields(_ payloads: [String?]) -> [String: Any] {
        var merged: [String: Any] = [:]
        for payload in payloads {
            guard
                let raw = payload?.data(using: .utf8),
                let fields = try? JSONSerialization.jsonObject(with: raw)
                    as? [String: Any]
            else { continue }
            let notes = AgendaNoteEdit.merged(
                merged[AgendaNoteEdit.field], fields[AgendaNoteEdit.field]
            )
            merged.merge(fields) { _, newer in newer }
            // Each note change is its own: a later one doesn't replace it.
            if !notes.isEmpty { merged[AgendaNoteEdit.field] = notes }
        }
        if merged["completed"] as? Bool == true {
            merged["in_progress"] = false
            merged["flagged"] = false
            merged["awaiting_review"] = false
        }
        return merged
    }

    private func canonicalJSON(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: value,
            options: [.sortedKeys]
        )
        return String(decoding: data, as: UTF8.self)
    }

    private func structurePayload(
        _ updates: [AgendaStructureUpdate]
    ) throws -> String {
        let values: [[String: Any]] = updates.map {
            [
                "stable_id": $0.stableID,
                "parent_stable_id": $0.parentStableID ?? NSNull(),
                "display_order": $0.displayOrder,
                "for_later": $0.forLater,
            ]
        }
        return try canonicalJSON(["updates": values])
    }

    func makeEditedTestTodoRecord(
        stableID: String,
        text: String
    ) throws -> CKRecord {
        let id = stableID
        var descriptor = FetchDescriptor<CachedTodo>(
            predicate: #Predicate { $0.stableID == id }
        )
        descriptor.fetchLimit = 1
        guard let cached = try context.fetch(descriptor).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        var value = try JSONDecoder().decode(
            AgendaTodoRecord.self,
            from: cached.payload
        )
        value.text = text
        let recordID = CKRecord.ID(
            recordName: "todo-\(stableID)",
            zoneID: AgendaCloudRecord.zoneID
        )
        let record = AgendaCloudRecord.restoreRecord(
            systemFields: cached.systemFields ?? Data(),
            fallbackType: AgendaCloudRecord.todoType,
            fallbackID: recordID
        )
        try AgendaCloudRecord.update(record, with: value)
        cached.text = text
        cached.payload = try JSONEncoder().encode(value)
        try context.save()
        reloadPublishedValues()
        return record
    }

    private func applyGuardedTombstones(
        _ tombstones: [AgendaTombstoneRecord],
        bypassCollapseGuard: Bool = false
    ) -> Bool {
        let cachedProjects = (try? context.fetch(FetchDescriptor<CachedProject>())) ?? []
        let cachedTodos = todoRows()
        let projectByID = Dictionary(
            uniqueKeysWithValues: cachedProjects.map { ($0.stableID, $0) }
        )
        let todoByID = Dictionary(
            uniqueKeysWithValues: cachedTodos.map { ($0.stableID, $0) }
        )
        let projectTombstones = tombstones.filter { $0.entityKind == .project }
        let todoTombstones = tombstones.filter { $0.entityKind == .todo }
        let projectDeletionIDs = Set(projectTombstones.map(\.stableID))
        let todoDeletionIDs = Set(todoTombstones.map(\.stableID))
        var trustedOutboundTodoIDs = Set<String>()
        let pendingDeleteRoots = pendingMutations()
            .filter { $0.operation == .delete }
            .map(\.entityID)
        for rootID in pendingDeleteRoots {
            var expected = Set([rootID])
            var changed = true
            while changed {
                changed = false
                for todo in cachedTodos
                where todo.deletedAt == nil
                    && todo.parentStableID.map(expected.contains) == true {
                    if expected.insert(todo.stableID).inserted {
                        changed = true
                    }
                }
            }
            if expected.isSubset(of: todoDeletionIDs) {
                trustedOutboundTodoIDs.formUnion(expected)
            }
        }

        for projectID in projectDeletionIDs {
            let liveChildren = cachedTodos.filter {
                $0.projectStableID == projectID && $0.deletedAt == nil
            }
            if liveChildren.contains(where: { !todoDeletionIDs.contains($0.stableID) }) {
                lastError = "Project tombstone lacked explicit child tombstones; cycle quarantined."
                return false
            }
        }
        if cachedTodos.contains(where: {
            $0.deletedAt == nil
                && $0.parentStableID.map(todoDeletionIDs.contains) == true
                && !todoDeletionIDs.contains($0.stableID)
        }) {
            lastError = "Todo tombstone lacked explicit descendant tombstones; cycle quarantined."
            return false
        }

        let liveProjectTargets = projectDeletionIDs.filter { id in
            guard let cached = projectByID[id] else { return false }
            return cached.deletedAt == nil
        }.count
        let liveTodoTargets = todoDeletionIDs.filter { id in
            guard !trustedOutboundTodoIDs.contains(id) else { return false }
            guard let cached = todoByID[id] else { return false }
            return cached.deletedAt == nil
        }.count
        let projectDecision = AgendaSyncContract.evaluateDeletionBatch(
            entityKind: .project,
            baselineCount: loadBaseline(kind: "project"),
            deletionCount: liveProjectTargets
        )
        let todoDecision = AgendaSyncContract.evaluateDeletionBatch(
            entityKind: .todo,
            baselineCount: loadBaseline(kind: "todo"),
            deletionCount: liveTodoTargets
        )
        let decisions = [projectDecision, todoDecision]
        let onlyCollapseGuard = decisions.allSatisfy {
            $0.outcome == .accept || $0.reason == "collapse_guard"
        }
        if decisions.contains(where: { $0.outcome != .accept }),
           !(onlyCollapseGuard && bypassCollapseGuard) {
            if onlyCollapseGuard {
                holdDeletionBatch(
                    tombstones,
                    projectCount: liveProjectTargets,
                    todoCount: liveTodoTargets
                )
                lastError = Self.heldDeletionMessage(
                    projectCount: liveProjectTargets,
                    todoCount: liveTodoTargets
                )
                return false
            }
            let reason = projectDecision.outcome != .accept
                ? projectDecision.reason
                : todoDecision.reason
            lastError = "Tombstone cycle quarantined: \(reason)."
            return false
        }

        for tombstone in projectTombstones {
            upsert(tombstone: tombstone)
            guard
                let cached = projectByID[tombstone.stableID],
                tombstone.revision >= cached.syncRevision
            else { continue }
            cached.syncRevision = tombstone.revision
            cached.deletedAt = tombstone.deletedAt
        }
        for tombstone in todoTombstones {
            upsert(tombstone: tombstone)
            guard
                let cached = todoByID[tombstone.stableID],
                tombstone.revision >= cached.syncRevision
            else { continue }
            cached.syncRevision = tombstone.revision
            cached.deletedAt = tombstone.deletedAt
            reconcileStoredResults(entityID: tombstone.stableID)
        }
        if !tombstones.isEmpty {
            lastError = nil
        }
        if let held = heldDeletionBatch,
           Set(held.tombstones.map(\.id))
            .isSubset(of: Set(tombstones.map(\.id))) {
            clearHeldDeletionBatch()
        }
        return true
    }

    static let heldDeletionKey = "held-deletion-batch"

    static func heldDeletionMessage(projectCount: Int, todoCount: Int) -> String {
        var parts: [String] = []
        if projectCount > 0 {
            parts.append("\(projectCount) project" + (projectCount == 1 ? "" : "s"))
        }
        if todoCount > 0 {
            parts.append("\(todoCount) todo" + (todoCount == 1 ? "" : "s"))
        }
        let what = parts.isEmpty ? "items" : parts.joined(separator: " and ")
        return "The Mac deleted \(what) while this device was away. "
            + "Review before they are removed here (collapse_guard)."
    }

    private func holdDeletionBatch(
        _ tombstones: [AgendaTombstoneRecord],
        projectCount: Int,
        todoCount: Int
    ) {
        var batch = AgendaHeldDeletionBatch(
            tombstones: tombstones,
            projectCount: projectCount,
            todoCount: todoCount,
            heldAt: Date()
        )
        if let existing = heldDeletionBatch {
            if existing.fingerprint == batch.fingerprint,
               existing.projectCount == projectCount,
               existing.todoCount == todoCount {
                return
            }
            if existing.fingerprint == batch.fingerprint {
                batch = AgendaHeldDeletionBatch(
                    tombstones: tombstones,
                    projectCount: projectCount,
                    todoCount: todoCount,
                    heldAt: existing.heldAt
                )
            }
        }
        guard let data = try? JSONEncoder().encode(batch) else { return }
        upsertMetadata(key: Self.heldDeletionKey, value: data)
        heldDeletionBatch = batch
    }

    private func clearHeldDeletionBatch() {
        deleteMetadata(key: Self.heldDeletionKey)
        if heldDeletionBatch != nil {
            heldDeletionBatch = nil
        }
    }

    /// Human-approved application of the held batch. The fingerprint must
    /// match what the reviewer saw, so a batch that changed underneath the
    /// review sheet is never applied.
    @discardableResult
    func approveHeldDeletions(fingerprint: String) -> Bool {
        guard
            let batch = heldDeletionBatch,
            batch.fingerprint == fingerprint
        else { return false }
        let applied = applyGuardedTombstones(
            batch.tombstones,
            bypassCollapseGuard: true
        )
        if applied {
            clearHeldDeletionBatch()
            updateLiveCountBaselines()
            lastError = nil
        }
        try? context.save()
        reloadPublishedValues()
        return applied
    }

    func heldDeletionItems() -> [AgendaHeldDeletionItem] {
        guard let batch = heldDeletionBatch else { return [] }
        let cachedProjects = (try? context.fetch(FetchDescriptor<CachedProject>())) ?? []
        let cachedTodos = todoRows()
        let projectByID = Dictionary(
            cachedProjects.map { ($0.stableID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let todoByID = Dictionary(
            cachedTodos.map { ($0.stableID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return batch.tombstones.compactMap { tombstone in
            switch tombstone.entityKind {
            case .project:
                guard let project = projectByID[tombstone.stableID],
                      project.deletedAt == nil
                else { return nil }
                return AgendaHeldDeletionItem(
                    id: tombstone.id,
                    kind: .project,
                    title: project.name,
                    projectName: nil
                )
            case .todo:
                guard let todo = todoByID[tombstone.stableID],
                      todo.deletedAt == nil
                else { return nil }
                return AgendaHeldDeletionItem(
                    id: tombstone.id,
                    kind: .todo,
                    title: todo.text,
                    projectName: projectByID[todo.projectStableID]?.name
                )
            case .day, .setting:
                return nil
            }
        }
        .sorted {
            ($0.projectName ?? "", $0.title) < ($1.projectName ?? "", $1.title)
        }
    }

    private func loadBaseline(kind: String) -> Int? {
        let key = "live-\(kind)-baseline"
        var descriptor = FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard
            let data = try? context.fetch(descriptor).first?.value
        else { return nil }
        return try? JSONDecoder().decode(Int.self, from: data)
    }

    private func metadataValue(key: String) -> Data? {
        let lookup = key
        var descriptor = FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key == lookup }
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first?.value
    }

    private func deleteMetadata(key: String) {
        let lookup = key
        var descriptor = FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key == lookup }
        )
        descriptor.fetchLimit = 1
        if let existing = try? context.fetch(descriptor).first {
            context.delete(existing)
        }
    }

    private func pendingMutations() -> [AgendaMutationProposal] {
        let all = (try? context.fetch(FetchDescriptor<SyncMetadata>())) ?? []
        return all
            .filter { $0.key.hasPrefix("pending-mutation-") }
            .compactMap {
                try? JSONDecoder().decode(
                    AgendaMutationProposal.self, from: $0.value
                )
            }
    }

    static func pendingSummary(
        mutations: [AgendaMutationProposal],
        observedAt: [String: Date],
        now: Date
    ) -> AgendaPendingMutationSummary {
        let dates = mutations.compactMap { observedAt[$0.mutationID] }
        let stalled = mutations.reduce(into: 0) { count, mutation in
            guard let date = observedAt[mutation.mutationID] else {
                count += 1
                return
            }
            if now.timeIntervalSince(date) >= pendingStallInterval {
                count += 1
            }
        }
        return AgendaPendingMutationSummary(
            count: mutations.count,
            stalledCount: stalled,
            oldestObservedAt: dates.min()
        )
    }

    private func structurePendingScope(
        mutationID: String,
        fallback: Set<String>
    ) -> Set<String> {
        guard
            let data = metadataValue(
                key: "pending-structure-scope-\(mutationID)"
            ),
            let ids = try? JSONDecoder().decode([String].self, from: data)
        else { return fallback }
        return Set(ids)
    }

    private func clearPendingStructureScope(mutationID: String) {
        deleteMetadata(key: "pending-structure-scope-\(mutationID)")
    }

    private func clearPendingMutationMetadata(
        mutationID: String,
        clearStructureScope: Bool = true
    ) {
        deleteMetadata(key: "pending-mutation-\(mutationID)")
        deleteMetadata(key: "pending-mutation-observed-at-\(mutationID)")
        if clearStructureScope {
            clearPendingStructureScope(mutationID: mutationID)
        }
    }

    private func reconcilePending(result: AgendaMutationResultRecord) {
        if result.outcome == .accept || result.outcome == .idempotent,
           let proposalData = metadataValue(key: "pending-mutation-\(result.mutationID)"),
           let proposal = try? JSONDecoder().decode(
               AgendaMutationProposal.self, from: proposalData
           ),
           proposal.entityKind == .day || proposal.entityKind == .setting {
            // Cleared by the next board order (reconcilePendingDays and
            // reconcilePendingSettings; the key name predates settings).
            upsertMetadata(
                key: "day-mutation-accepted-\(result.mutationID)",
                value: Data([1])
            )
            return
        }
        guard
            result.outcome == .accept || result.outcome == .idempotent,
            let requiredRevision = result.canonicalRevision,
            let proposalData = metadataValue(
                key: "pending-mutation-\(result.mutationID)"
            ),
            let proposal = try? JSONDecoder().decode(
                AgendaMutationProposal.self,
                from: proposalData
            )
        else { return }
        if proposal.operation == .delete {
            guard
                let revision = tombstoneRevision(
                    kind: .todo,
                    stableID: result.entityID
                ),
                revision >= requiredRevision
            else { return }
            clearPendingMutationMetadata(mutationID: result.mutationID)
            return
        }
        guard
            let revision = liveRevision(
                kind: proposal.entityKind ?? .todo,
                stableID: result.entityID
            ),
            revision >= requiredRevision
        else { return }
        if proposal.operation == .structureEdit {
            guard
                let requiredStructureRevision =
                    result.canonicalStructureRevision,
                let local = try? projectRevisions(result.entityID),
                local.structure >= requiredStructureRevision
            else { return }
        }
        clearPendingMutationMetadata(mutationID: result.mutationID)
    }

    private func reconcileStoredResults(entityID: String) {
        let prefix = "mutation-result-"
        let all = (try? context.fetch(FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        ))) ?? []
        for metadata in all where metadata.key.hasPrefix(prefix) {
            if let result = try? JSONDecoder().decode(
                AgendaMutationResultRecord.self, from: metadata.value
            ), result.entityID == entityID {
                reconcilePending(result: result)
            }
        }
    }

    private func metadataBool(key: String) -> Bool {
        guard let data = metadataValue(key: key) else { return false }
        return (try? JSONDecoder().decode(Bool.self, from: data)) ?? false
    }

    private func setMetadataBool(key: String, value: Bool) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        upsertMetadata(key: key, value: data)
    }

    private func updateLiveCountBaselines() {
        let projectCount = (
            (try? context.fetch(FetchDescriptor<CachedProject>())) ?? []
        ).filter { $0.deletedAt == nil }.count
        let todoCount = todoRows().filter { $0.deletedAt == nil }.count
        if let data = try? JSONEncoder().encode(projectCount) {
            upsertMetadata(key: "live-project-baseline", value: data)
        }
        if let data = try? JSONEncoder().encode(todoCount) {
            upsertMetadata(key: "live-todo-baseline", value: data)
        }
    }

    private func upsert(
        project: AgendaProjectRecord,
        systemFields: Data
    ) throws {
        guard tombstoneRevision(kind: .project, stableID: project.stableID) == nil else {
            return
        }
        let id = project.stableID
        var descriptor = FetchDescriptor<CachedProject>(
            predicate: #Predicate { $0.stableID == id }
        )
        descriptor.fetchLimit = 1
        let payload = try JSONEncoder().encode(project)
        if let cached = try context.fetch(descriptor).first {
            guard cached.deletedAt == nil else { return }
            cached.name = project.name
            cached.category = project.category
            cached.displayOrder = project.displayOrder
            cached.archived = project.archived
            if let revision = project.structureRevision {
                cached.structureRevision = revision
            }
            cached.payload = payload
            cached.systemFields = systemFields
        } else {
            context.insert(
                CachedProject(
                    value: project,
                    payload: payload,
                    systemFields: systemFields
                )
            )
        }
    }

    private func upsert(todo: AgendaTodoRecord, systemFields: Data) throws {
        guard tombstoneRevision(kind: .todo, stableID: todo.stableID) == nil else {
            return
        }
        let id = todo.stableID
        var descriptor = FetchDescriptor<CachedTodo>(
            predicate: #Predicate { $0.stableID == id }
        )
        descriptor.fetchLimit = 1
        let payload = try JSONEncoder().encode(todo)
        if let cached = try context.fetch(descriptor).first {
            guard cached.deletedAt == nil else { return }
            cached.projectStableID = todo.projectStableID
            cached.parentStableID = todo.parentStableID
            cached.text = todo.text
            cached.displayOrder = todo.displayOrder
            cached.completed = todo.completed
            cached.updatedAt = todo.updatedAt
            cached.payload = payload
            cached.systemFields = systemFields
        } else {
            context.insert(
                CachedTodo(
                    value: todo,
                    payload: payload,
                    systemFields: systemFields
                )
            )
            loadedTodoRows = nil
        }
    }

    private func applyCanonicalStructure(
        payload: String,
        projectID: String
    ) throws {
        guard
            let data = payload.data(using: .utf8),
            let object = try JSONSerialization.jsonObject(with: data)
                as? [String: Any],
            let updates = object["structure"] as? [[String: Any]]
        else { return }
        let project = projectID
        let cachedTodos = (
            try? context.fetch(FetchDescriptor<CachedTodo>(
                predicate: #Predicate { $0.projectStableID == project }
            ))
        ) ?? []
        let byID = Dictionary(
            uniqueKeysWithValues: cachedTodos.map { ($0.stableID, $0) }
        )
        for update in updates {
            guard
                let stableID = update["stable_id"] as? String,
                let cached = byID[stableID],
                let displayOrder = update["display_order"] as? Int,
                let forLater = update["for_later"] as? Bool,
                var todoPayload = try JSONSerialization.jsonObject(
                    with: cached.payload
                ) as? [String: Any]
            else { continue }
            let parent = update["parent_stable_id"]
            cached.parentStableID = parent as? String
            cached.displayOrder = displayOrder
            todoPayload["parent_stable_id"] = parent ?? NSNull()
            todoPayload["display_order"] = displayOrder
            todoPayload["for_later"] = forLater
            cached.payload = try JSONSerialization.data(
                withJSONObject: todoPayload,
                options: [.sortedKeys]
            )
        }
    }

    private func upsertMetadata(key: String, value: Data) {
        var descriptor = FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        if let existing = try? context.fetch(descriptor).first {
            // The same value again isn't a change to save.
            if existing.value != value { existing.value = value }
        } else {
            context.insert(SyncMetadata(key: key, value: value))
        }
    }

    private func tombstoneRevision(
        kind: AgendaContractEntityKind,
        stableID: String
    ) -> Int? {
        tombstoneRevisions["\(kind.rawValue):\(stableID)"]
    }

    private func clearTombstones(
        kind: AgendaContractEntityKind,
        stableID: String
    ) {
        let key = "\(kind.rawValue):\(stableID)"
        tombstoneRevisions[key] = nil
        let kindValue = kind.rawValue
        let id = stableID
        let matching = (try? context.fetch(FetchDescriptor<CachedTombstone>(
            predicate: #Predicate { $0.entityKind == kindValue && $0.stableID == id }
        ))) ?? []
        for tombstone in matching {
            context.delete(tombstone)
        }
        if kind == .project {
            cachedProject(stableID)?.deletedAt = nil
        } else {
            cachedTodo(stableID)?.deletedAt = nil
        }
    }

    private func setRevision(
        kind: AgendaContractEntityKind,
        stableID: String,
        revision: Int
    ) {
        if kind == .project {
            cachedProject(stableID)?.syncRevision = revision
        } else {
            cachedTodo(stableID)?.syncRevision = revision
        }
    }

    private func setStructureRevision(stableID: String, revision: Int) {
        cachedProject(stableID)?.structureRevision = revision
    }

    private func projectRevisions(_ stableID: String) throws -> (
        scalar: Int,
        structure: Int
    ) {
        let id = stableID
        var descriptor = FetchDescriptor<CachedProject>(
            predicate: #Predicate { $0.stableID == id }
        )
        descriptor.fetchLimit = 1
        guard let cached = try context.fetch(descriptor).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return (cached.syncRevision, cached.structureRevision)
    }

    private func liveRevision(
        kind: AgendaContractEntityKind,
        stableID: String
    ) -> Int? {
        if kind == .project {
            return cachedProject(stableID)?.syncRevision
        }
        return cachedTodo(stableID)?.syncRevision
    }

    // Lookups by stableID (a unique, indexed column). Applying a fetch runs
    // these once or more per record, so they must not load whole tables: a
    // full board refetch did, and blocked the main thread past the 10 s
    // watchdog.
    private func cachedProject(_ stableID: String) -> CachedProject? {
        let id = stableID
        var descriptor = FetchDescriptor<CachedProject>(
            predicate: #Predicate { $0.stableID == id }
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    private func cachedTodo(_ stableID: String) -> CachedTodo? {
        let id = stableID
        var descriptor = FetchDescriptor<CachedTodo>(
            predicate: #Predicate { $0.stableID == id }
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// Every todo row, read from the database once and again only after one
    /// is added. Rows are added only in `upsert(todo:)` and never removed (a
    /// deleted todo keeps its row), and this store's one context hands out
    /// the same live objects each time, so the list stays right without
    /// reading it all on each sync check, tap or drop: on a big board that
    /// froze typing.
    private func todoRows() -> [CachedTodo] {
        if let loadedTodoRows { return loadedTodoRows }
        let rows = (try? context.fetch(FetchDescriptor<CachedTodo>())) ?? []
        // Rows not saved yet have no place in the database's order, which
        // decides between todos at the same position: a relaunch must agree.
        if context.insertedModelsArray.isEmpty { loadedTodoRows = rows }
        return rows
    }

    private func reloadTombstoneIndex() {
        let all = (try? context.fetch(FetchDescriptor<CachedTombstone>())) ?? []
        tombstoneRevisions = all.reduce(into: [:]) { result, tombstone in
            let key = "\(tombstone.entityKind):\(tombstone.stableID)"
            result[key] = max(result[key] ?? 0, tombstone.revision)
        }
    }

    private func upsert(tombstone: AgendaTombstoneRecord) {
        let key = "\(tombstone.entityKind.rawValue):\(tombstone.stableID)"
        tombstoneRevisions[key] = max(
            tombstoneRevisions[key] ?? 0,
            tombstone.revision
        )
        let all = (try? context.fetch(FetchDescriptor<CachedTombstone>())) ?? []
        if let existing = all.first(where: { $0.recordID == tombstone.id }) {
            existing.deletedAt = tombstone.deletedAt
            return
        }
        context.insert(CachedTombstone(value: tombstone))
    }

    private func reloadPublishedValues() {
#if DEBUG
        let signpostID = OSSignpostID(log: agendaPersistencePerformanceLog)
        os_signpost(
            .begin,
            log: agendaPersistencePerformanceLog,
            name: "ReloadPublishedValues",
            signpostID: signpostID
        )
        defer {
            os_signpost(
                .end,
                log: agendaPersistencePerformanceLog,
                name: "ReloadPublishedValues",
                signpostID: signpostID
            )
        }
#endif
        let projectDescriptor = FetchDescriptor<CachedProject>(
            sortBy: [
                SortDescriptor(\.displayOrder),
                SortDescriptor(\.name),
            ]
        )
        // Sorted here, not by the database: SQLite sorts whole rows, notes
        // and all, and on a big board writes them to a temporary file each
        // time (gigabytes a day).
        let cachedTodos = todoRows()
            .sorted { $0.displayOrder < $1.displayOrder }
        let nextProjects = (try? context.fetch(projectDescriptor))?.compactMap {
            cached -> ProjectViewValue? in
            guard !cached.archived, cached.deletedAt == nil else { return nil }
            if let value = try? JSONDecoder().decode(
                AgendaProjectRecord.self,
                from: cached.payload
            ) {
                return ProjectViewValue(
                    id: value.stableID,
                    name: value.name,
                    category: value.category,
                    displayOrder: value.displayOrder,
                    northstars: value.northstars,
                    scalarRevision: cached.syncRevision,
                    structureRevision: cached.structureRevision
                )
            }
            return ProjectViewValue(
                id: cached.stableID,
                name: cached.name,
                category: cached.category,
                displayOrder: cached.displayOrder,
                northstars: [],
                scalarRevision: cached.syncRevision,
                structureRevision: cached.structureRevision
            )
        } ?? []
        // An undone delete shows its todos again while the Mac catches up.
        let restoring = restoringTodoIDs()
        var nextDecoded: [String: DecodedTodo] = [:]
        nextDecoded.reserveCapacity(cachedTodos.count)
        var visibleTodos = cachedTodos.compactMap { cached -> TodoViewValue? in
            guard cached.deletedAt == nil || restoring.contains(cached.stableID)
            else { return nil }
            let payload = cached.payload
            let decoded: DecodedTodo
            if let known = decodedTodos[cached.stableID], known.payload == payload {
                decoded = known
            } else if let record = try? JSONDecoder().decode(
                AgendaTodoRecord.self, from: payload
            ) {
                decoded = DecodedTodo(payload: payload, record: record)
            } else {
                return Self.viewValue(cached, scheduledDates: scheduledDatesByID)
            }
            nextDecoded[cached.stableID] = decoded
            return Self.viewValue(decoded.record, scheduledDates: scheduledDatesByID)
        }
        decodedTodos = nextDecoded

        let pending = pendingMutations()
        let observedAt = Dictionary(
            uniqueKeysWithValues: pending.compactMap { mutation in
                metadataValue(
                    key: "pending-mutation-observed-at-\(mutation.mutationID)"
                ).flatMap {
                    try? JSONDecoder().decode(Date.self, from: $0)
                }.map { (mutation.mutationID, $0) }
            }
        )
        let pendingSummary = Self.pendingSummary(
            mutations: pending,
            observedAt: observedAt,
            now: Date()
        )
        let nextPendingProjectIDs = Set(
            pending.filter { $0.entityKind == .project }.map(\.entityID)
        )
        var nextPendingTodoIDs = Set(
            pending.filter { $0.entityKind == .todo || $0.entityKind == nil }
                .map(\.entityID)
        )
        var nextPendingDays: [String: Bool] = [:]
        for mutation in pending.sorted(by: {
            (observedAt[$0.mutationID] ?? .distantPast)
                < (observedAt[$1.mutationID] ?? .distantPast)
        }) where mutation.entityKind == .day {
            if let value = Self.dayOverrideValue(mutation) {
                nextPendingDays[mutation.entityID] = value
            }
        }
        if pendingDayOverrides != nextPendingDays {
            pendingDayOverrides = nextPendingDays
        }
        var nextPendingSettings: [String: AgendaSettingValue] = [:]
        for mutation in pending.sorted(by: {
            (observedAt[$0.mutationID] ?? .distantPast)
                < (observedAt[$1.mutationID] ?? .distantPast)
        }) where mutation.entityKind == .setting {
            if let value = AgendaSettingValue.from(
                payload: mutation.proposedPayload, name: mutation.entityID
            ) {
                nextPendingSettings[mutation.entityID] = value
            }
        }
        if pendingSettings != nextPendingSettings {
            pendingSettings = nextPendingSettings
            publishSettings()
        }
        let nextPendingCreateTodoIDs = Set(
            pending.filter {
                $0.entityKind == .todo && $0.operation == .create
            }.map(\.entityID)
        )
        // Todos in a pending delete still wait for the Mac. A create, an
        // undone delete or a move doesn't: edits to the todo wait on the
        // phone as needed (`holdEdit`).
        var nextHeldTodoIDs = Set<String>()
        for mutation in pending
        where (mutation.entityKind == .todo || mutation.entityKind == nil)
            && mutation.operation == .delete
            && !restoring.contains(mutation.entityID) {
            nextHeldTodoIDs.insert(mutation.entityID)
        }
        var nextPendingSince: [String: Date] = [:]
        func notePending(_ ids: some Sequence<String>, since date: Date?) {
            guard let date else { return }
            for id in ids { nextPendingSince[id] = min(nextPendingSince[id] ?? date, date) }
        }
        for mutation in pending where mutation.entityKind == .todo || mutation.entityKind == nil {
            notePending([mutation.entityID], since: observedAt[mutation.mutationID])
        }
        // A new todo goes on top of the main list, as on the Mac: each
        // newer one above the last.
        var createOrder = Int.min / 2
        // Oldest first, so the newest of a todo's chained edits shows.
        for mutation in Self.inSequenceOrder(
            pending, observedAt: { observedAt[$0] }
        ) {
            if mutation.entityKind == .day || mutation.entityKind == .setting { continue }
            if mutation.operation == .delete {
                if restoring.contains(mutation.entityID) { continue }
                var suppressed = Set([mutation.entityID])
                var changed = true
                while changed {
                    changed = false
                    for todo in visibleTodos
                    where todo.parentID.map(suppressed.contains) == true {
                        if suppressed.insert(todo.id).inserted {
                            changed = true
                        }
                    }
                }
                nextPendingTodoIDs.formUnion(suppressed)
                nextHeldTodoIDs.formUnion(suppressed)
                visibleTodos.removeAll { suppressed.contains($0.id) }
                continue
            }
            guard
                let raw = mutation.proposedPayload?.data(using: .utf8),
                let payload = try? JSONSerialization.jsonObject(with: raw)
                    as? [String: Any]
            else { continue }
            if mutation.operation == .structureEdit,
               let updates = payload["updates"] as? [[String: Any]] {
                let updateIDs = Set(updates.compactMap {
                    $0["stable_id"] as? String
                })
                let scope = structurePendingScope(
                    mutationID: mutation.mutationID,
                    fallback: updateIDs
                )
                // Shown pending, but not locked: their other changes go out
                // as usual (a completion waits for the move: `holdsEdits`).
                nextPendingTodoIDs.formUnion(scope)
                notePending(scope, since: observedAt[mutation.mutationID])
                for update in updates {
                    guard
                        let stableID = update["stable_id"] as? String,
                        let index = visibleTodos.firstIndex(where: {
                            $0.id == stableID
                        }),
                        let displayOrder = update["display_order"] as? Int,
                        let forLater = update["for_later"] as? Bool
                    else { continue }
                    visibleTodos[index] = Self.placing(
                        visibleTodos[index],
                        parentID: update["parent_stable_id"] as? String,
                        displayOrder: displayOrder,
                        forLater: forLater
                    )
                }
            } else if mutation.operation == .create,
               !visibleTodos.contains(where: { $0.id == mutation.entityID }),
               let projectID = payload["project_stable_id"] as? String,
               let text = payload["text"] as? String {
                visibleTodos.append(
                    TodoViewValue(
                        id: mutation.entityID,
                        projectID: projectID,
                        parentID: nil,
                        text: text,
                        isBlocker: false,
                        forLater: false,
                        inProgress: false,
                        flagged: false,
                        awaitingReview: false,
                        displayOrder: createOrder,
                        completed: false,
                        effort: nil,
                        deadline: nil
                    )
                )
                createOrder -= 10
            } else if mutation.operation == .scalarEdit,
                      let index = visibleTodos.firstIndex(where: {
                          $0.id == mutation.entityID
                      }) {
                visibleTodos[index] = Self.applyingScalarFields(
                    payload, to: visibleTodos[index]
                )
            }
        }
        // Edits waiting on the phone for the Mac to add the todo (or bring
        // it back) show over everything else.
        for edit in heldEdits() {
            guard
                let index = visibleTodos.firstIndex(where: { $0.id == edit.todoID }),
                let raw = edit.payload.data(using: .utf8),
                let payload = try? JSONSerialization.jsonObject(with: raw)
                    as? [String: Any]
            else { continue }
            visibleTodos[index] = Self.applyingScalarFields(
                payload, to: visibleTodos[index]
            )
            nextPendingTodoIDs.insert(edit.todoID)
            notePending([edit.todoID], since: edit.heldAt)
        }
        // Moves waiting on the phone for earlier changes to this list.
        for held in heldStructureEdits() {
            nextPendingTodoIDs.formUnion(held.scopeIDs)
            notePending(held.scopeIDs, since: held.heldAt)
            for update in held.updates {
                guard let index = visibleTodos.firstIndex(where: { $0.id == update.stableID })
                else { continue }
                visibleTodos[index] = Self.placing(
                    visibleTodos[index],
                    parentID: update.parentStableID,
                    displayOrder: update.displayOrder,
                    forLater: update.forLater
                )
            }
        }
        // Deletes waiting on the phone: gone from the board at once.
        for held in heldDeletes() where !restoring.contains(held.todoID) {
            let suppressed = Set(Self.subtree(
                rootID: held.todoID,
                links: visibleTodos.map { ($0.id, $0.parentID) }
            ))
            nextPendingTodoIDs.formUnion(suppressed)
            nextHeldTodoIDs.formUnion(suppressed)
            visibleTodos.removeAll { suppressed.contains($0.id) }
        }
        nextPendingTodoIDs.formUnion(restoring)
        if projects != nextProjects {
            projects = nextProjects
        }
        if pendingProjectIDs != nextPendingProjectIDs {
            pendingProjectIDs = nextPendingProjectIDs
        }
        if pendingTodoIDs != nextPendingTodoIDs {
            pendingTodoIDs = nextPendingTodoIDs
        }
        pendingSince = nextPendingSince
        refreshWaitingTodos()
        if pendingCreateTodoIDs != nextPendingCreateTodoIDs {
            pendingCreateTodoIDs = nextPendingCreateTodoIDs
        }
        let nextLocked = chainedEditsSupported
            ? nextHeldTodoIDs.intersection(nextPendingTodoIDs)
            : nextPendingTodoIDs.union(nextPendingCreateTodoIDs)
        if statusLockedTodoIDs != nextLocked {
            statusLockedTodoIDs = nextLocked
        }
        if pendingMutationCount != pendingSummary.count {
            pendingMutationCount = pendingSummary.count
        }
        if stalledPendingMutationCount != pendingSummary.stalledCount {
            stalledPendingMutationCount = pendingSummary.stalledCount
        }
        if oldestPendingMutationAt != pendingSummary.oldestObservedAt {
            oldestPendingMutationAt = pendingSummary.oldestObservedAt
        }
        // Numbers the todo's own payload doesn't carry yet (its canonical
        // predates them) come from the board order's map of open todos.
        if !todoNumbersByID.isEmpty {
            for index in visibleTodos.indices where visibleTodos[index].number == nil {
                visibleTodos[index].number = todoNumbersByID[visibleTodos[index].id]
            }
        }
        if todos != visibleTodos {
            todos = visibleTodos
        }
        reloadConflicts()
    }

    /// Which pending todos have waited long enough to say so, now, and
    /// again when the next one will have.
    func refreshWaitingTodos(now: Date = Date()) {
        waitingTask?.cancel()
        waitingTask = nil
        let quiet = Self.quietPendingInterval
        let next = Set(pendingSince.filter { now.timeIntervalSince($0.value) >= quiet }.keys)
        if waitingTodoIDs != next { waitingTodoIDs = next }
        guard let due = pendingSince.values
            .map({ $0.addingTimeInterval(quiet) })
            .filter({ $0 > now })
            .min()
        else { return }
        let delay = due.timeIntervalSince(now) + 0.1
        waitingTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.refreshWaitingTodos()
        }
    }

    /// A cached todo as the board shows it (before any pending change).
    /// `scheduledDates` (the board order's map) gives the planned day of a
    /// todo whose payload predates `scheduled_date`.
    static func viewValue(
        _ cached: CachedTodo,
        scheduledDates: [String: String] = [:]
    ) -> TodoViewValue {
        if let value = try? JSONDecoder().decode(
            AgendaTodoRecord.self,
            from: cached.payload
        ) {
            return viewValue(value, scheduledDates: scheduledDates)
        }
        return TodoViewValue(
            id: cached.stableID,
            projectID: cached.projectStableID,
            parentID: cached.parentStableID,
            text: cached.text,
            isBlocker: false,
            forLater: false,
            inProgress: false,
            flagged: false,
            awaitingReview: false,
            displayOrder: cached.displayOrder,
            completed: cached.completed,
            effort: nil,
            deadline: nil
        )
    }

    private static func viewValue(
        _ value: AgendaTodoRecord,
        scheduledDates: [String: String]
    ) -> TodoViewValue {
        TodoViewValue(
            id: value.stableID,
            projectID: value.projectStableID,
            parentID: value.parentStableID,
            text: value.text,
            isBlocker: value.isBlocker,
            forLater: value.forLater,
            inProgress: value.inProgress,
            flagged: value.flagged,
            awaitingReview: value.awaitingReview,
            displayOrder: value.displayOrder,
            completed: value.completed,
            effort: value.effort,
            deadline: value.deadline,
            completedAt: value.completedAt,
            notes: value.notes,
            owner: value.owner,
            brief: value.brief,
            number: value.number,
            scheduledDate: value.scheduledDate ?? scheduledDates[value.stableID]
        )
    }

    /// The todo at a new place in its list.
    static func placing(
        _ current: TodoViewValue,
        parentID: String?,
        displayOrder: Int,
        forLater: Bool
    ) -> TodoViewValue {
        TodoViewValue(
            id: current.id,
            projectID: current.projectID,
            parentID: parentID,
            text: current.text,
            isBlocker: current.isBlocker,
            forLater: forLater,
            inProgress: current.inProgress,
            flagged: current.flagged,
            awaitingReview: current.awaitingReview,
            displayOrder: displayOrder,
            completed: current.completed,
            effort: current.effort,
            deadline: current.deadline,
            completedAt: current.completedAt,
            notes: current.notes,
            owner: current.owner,
            brief: current.brief,
            number: current.number,
            scheduledDate: current.scheduledDate
        )
    }

    /// The todo as it shows with these scalar fields applied (completing
    /// clears in progress, flagged and needs review, as on the Mac).
    static func applyingScalarFields(
        _ payload: [String: Any],
        to current: TodoViewValue
    ) -> TodoViewValue {
        let completed = payload["completed"] as? Bool
            ?? current.completed
        let inProgress = completed
            ? false
            : (payload["in_progress"] as? Bool ?? current.inProgress)
        let flagged = completed
            ? false
            : (payload["flagged"] as? Bool ?? current.flagged)
        let awaitingReview = completed
            ? false
            : (payload["awaiting_review"] as? Bool
                ?? current.awaitingReview)
        return TodoViewValue(
            id: current.id,
            projectID: current.projectID,
            parentID: current.parentID,
            text: payload["text"] as? String ?? current.text,
            isBlocker: payload["is_blocker"] as? Bool
                ?? current.isBlocker,
            forLater: payload["for_later"] as? Bool
                ?? current.forLater,
            inProgress: inProgress,
            flagged: flagged,
            awaitingReview: awaitingReview,
            displayOrder: current.displayOrder,
            completed: completed,
            effort: payload.keys.contains("effort")
                ? payload["effort"] as? Int : current.effort,
            deadline: payload.keys.contains("deadline")
                ? payload["deadline"] as? String : current.deadline,
            completedAt: completed == current.completed
                ? current.completedAt : nil,
            notes: AgendaNoteEdit.applying(payload[AgendaNoteEdit.field], to: current.notes),
            owner: payload["owner"] as? String ?? current.owner,
            brief: current.brief,
            number: current.number,
            scheduledDate: payload.keys.contains("scheduled_date")
                ? payload["scheduled_date"] as? String : current.scheduledDate
        )
    }

    private func reloadConflicts() {
        let all = (try? context.fetch(FetchDescriptor<SyncMetadata>())) ?? []
        let cachedTodos = todoRows()
        let nextConflicts = all
            .filter { $0.key.hasPrefix("conflict-proposal-") }
            .compactMap { metadata -> AgendaTodoConflict? in
                guard
                    let proposal = try? JSONDecoder().decode(
                        AgendaMutationProposal.self, from: metadata.value
                    )
                else { return nil }
                let result = metadataValue(
                    key: "mutation-conflict-\(proposal.mutationID)"
                ).flatMap {
                    try? JSONDecoder().decode(
                        AgendaMutationResultRecord.self,
                        from: $0
                    )
                }
                let reason = result?.reason ?? "conflict"
                if proposal.operation == .delete {
                    let current = todos.first(where: {
                        $0.id == proposal.entityID
                    })
                    return AgendaTodoConflict(
                        mutationID: proposal.mutationID,
                        todoID: proposal.entityID,
                        projectID: cachedTodos.first(where: {
                            $0.stableID == proposal.entityID
                        })?.projectStableID,
                        macValue: current.map {
                            "Keep “\($0.text)” and its current subtree"
                        } ?? "Todo no longer exists on the Mac",
                        proposedValue: "Delete this todo and its descendants",
                        isStructural: true,
                        reason: reason,
                        isDelete: true,
                        subject: current?.text
                    )
                }
                guard
                    let raw = proposal.proposedPayload?.data(using: .utf8),
                    let payload = try? JSONSerialization.jsonObject(with: raw)
                        as? [String: Any]
                else { return nil }
                let current = todos.first(where: {
                    $0.id == proposal.entityID
                })
                let mac: String
                let mine: String
                var subject = current?.text
                if proposal.operation == .structureEdit {
                    // The one todo that changed place, if just one did.
                    let moved = (payload["updates"] as? [[String: Any]] ?? []).compactMap {
                        update -> String? in
                        guard
                            let id = update["stable_id"] as? String,
                            let todo = todos.first(where: { $0.id == id }),
                            todo.parentID != update["parent_stable_id"] as? String
                                || todo.forLater != (update["for_later"] as? Bool ?? todo.forLater)
                        else { return nil }
                        return todo.text
                    }
                    subject = moved.count == 1 ? moved[0] : nil
                    let projectTodos = todos.filter {
                        $0.projectID == proposal.entityID && !$0.completed
                    }
                    let updateIDs = Set(
                        (payload["updates"] as? [[String: Any]] ?? [])
                            .compactMap { $0["stable_id"] as? String }
                    )
                    let scopedIDs = structurePendingScope(
                        mutationID: proposal.mutationID,
                        fallback: updateIDs
                    )
                    mac = structureSummary(
                        todos: projectTodos.filter {
                            scopedIDs.contains($0.id)
                        }
                    )
                    mine = structureProposalSummary(
                        payload: payload,
                        todos: projectTodos,
                        includedIDs: scopedIDs
                    )
                } else if Set(payload.keys) == Set(["text"]) {
                    mac = current?.text ?? "Todo no longer exists"
                    mine = payload["text"] as? String ?? "Change text"
                } else if Set(payload.keys) == Set(["completed"]) {
                    mac = current?.completed == true
                        ? "Completed" : "Open"
                    mine = (payload["completed"] as? Bool) == true
                        ? "Mark completed" : "Mark open"
                } else {
                    mac = conflictSummary(
                        payload: payload,
                        todo: current,
                        proposed: false
                    )
                    mine = conflictSummary(
                        payload: payload,
                        todo: current,
                        proposed: true
                    )
                }
                return AgendaTodoConflict(
                    mutationID: proposal.mutationID,
                    todoID: proposal.entityID,
                    projectID: proposal.entityKind == .project
                        ? proposal.entityID
                        : (
                            current?.projectID
                                ?? cachedTodos.first(where: {
                                    $0.stableID == proposal.entityID
                                })?.projectStableID
                                ?? payload["project_stable_id"] as? String
                        ),
                    macValue: mac,
                    proposedValue: mine,
                    isStructural: proposal.operation == .structureEdit,
                    reason: reason,
                    subject: subject
                )
            }
        if conflicts != nextConflicts {
            conflicts = nextConflicts
        }
    }

    private func structureSummary(todos: [TodoViewValue]) -> String {
        todos.sorted {
            if $0.parentID != $1.parentID {
                return ($0.parentID ?? "") < ($1.parentID ?? "")
            }
            return $0.displayOrder < $1.displayOrder
        }.map {
            let location = $0.parentID.map { "child of \($0)" }
                ?? ($0.forLater ? "Later root" : "Active root")
            return "\($0.text) — \(location), order \($0.displayOrder)"
        }.joined(separator: "\n")
    }

    private func structureProposalSummary(
        payload: [String: Any],
        todos: [TodoViewValue],
        includedIDs: Set<String>
    ) -> String {
        let names = Dictionary(uniqueKeysWithValues: todos.map { ($0.id, $0.text) })
        guard let updates = payload["updates"] as? [[String: Any]] else {
            return "Unreadable structural proposal"
        }
        return updates.compactMap { update in
            guard
                let id = update["stable_id"] as? String,
                includedIDs.contains(id),
                let order = update["display_order"] as? Int,
                let later = update["for_later"] as? Bool
            else { return nil }
            let parent = update["parent_stable_id"] as? String
            let location = parent.map { "child of \(names[$0] ?? $0)" }
                ?? (later ? "Later root" : "Active root")
            return "\(names[id] ?? id) — \(location), order \(order)"
        }.joined(separator: "\n")
    }

    private func conflictSummary(
        payload: [String: Any],
        todo: TodoViewValue?,
        proposed: Bool
    ) -> String {
        guard let todo else { return "Todo no longer exists" }
        let fields: [(String, String, Any?)] = [
            ("text", "Text", todo.text),
            ("in_progress", "In Progress", todo.inProgress),
            ("flagged", "Flagged", todo.flagged),
            ("is_blocker", "Blocker", todo.isBlocker),
            ("awaiting_review", "Needs Review", todo.awaitingReview),
            ("for_later", "Later", todo.forLater),
            ("effort", "Effort", todo.effort),
            ("deadline", "Deadline", todo.deadline),
            ("completed", "Completed", todo.completed),
        ]
        return fields.compactMap { key, label, macValue in
            guard payload.keys.contains(key) else { return nil }
            let value = proposed ? payload[key] : macValue
            return "\(label): \(conflictValue(value))"
        }.joined(separator: "\n")
    }

    private func conflictValue(_ value: Any?) -> String {
        if value == nil || value is NSNull { return "None" }
        if let value = value as? Bool { return value ? "Yes" : "No" }
        return String(describing: value!)
    }
}

// MARK: Undoing a delete

/// A deleted todo the person asked to have back (shake to undo). Stored, so
/// it survives a relaunch while the Mac is away.
///
/// The phone never cancels a delete it has already queued: the mutation may
/// be in CloudKit (or on its way) and the Mac would apply it anyway. Instead
/// the todo keeps showing, and once the Mac has deleted it (its tombstones
/// have arrived) the phone sends one `resurrect` per todo, parents first. The
/// Mac restores each from its tombstone with the same identity, text,
/// status, notes, parent and position.
struct AgendaRestoreIntent: Codable, Equatable {
    let rootID: String
    /// The delete being undone, while the phone still knows it.
    let deleteMutationID: String?
    /// The root and every descendant found so far, parents first.
    var todoIDs: [String]
    /// When the Mac deleted the subtree (its tombstones share it).
    var deletedAt: String?
    /// Todos a resurrect has been queued for. Once any has, the undo can't
    /// be taken back by deleting again until the Mac has answered.
    var sentIDs: [String] = []
    let requestedAt: Date
}

extension MobileAgendaStore {
    static let restoreIntentPrefix = "restore-intent-"

    /// Todos coming back from an undone delete: shown, waiting for the Mac.
    func restoreIntents() -> [AgendaRestoreIntent] {
        let prefix = Self.restoreIntentPrefix
        return ((try? context.fetch(FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        ))) ?? [])
            .compactMap { try? JSONDecoder().decode(AgendaRestoreIntent.self, from: $0.value) }
            .sorted { $0.requestedAt < $1.requestedAt }
    }

    func hasRestoreIntent(todoID: String) -> Bool {
        restoreIntents().contains { $0.todoIDs.contains(todoID) }
    }

    /// Whether a delete of this todo is waiting for the Mac or the Mac has
    /// deleted it (so an undo has something to bring back).
    func canRestore(todoID: String) -> Bool {
        heldDelete(todoID: todoID) != nil
            || pendingDelete(todoID: todoID) != nil
            || (tombstoneRevision(kind: .todo, stableID: todoID) != nil
                && cachedTodo(todoID) != nil)
    }

    /// Bring a deleted todo and its subtree back. Shows them at once; the
    /// resurrects go out (from `advanceRestores`) once the Mac has deleted
    /// them. Returns false if there is nothing to bring back.
    @discardableResult
    func requestRestore(todoID: String) throws -> Bool {
        // A delete still waiting on the phone: nothing went out, so it
        // simply isn't made.
        if heldDelete(todoID: todoID) != nil {
            deleteMetadata(key: Self.heldDeletePrefix + todoID)
            try context.save()
            reloadPublishedValues()
            return true
        }
        guard !hasRestoreIntent(todoID: todoID) else { return true }
        let cached = todoRows()
        var intent: AgendaRestoreIntent
        if let delete = pendingDelete(todoID: todoID) {
            // Still queued: the subtree the Mac will delete is the live one.
            intent = AgendaRestoreIntent(
                rootID: todoID,
                deleteMutationID: delete.mutationID,
                todoIDs: Self.subtree(
                    rootID: todoID,
                    links: cached.filter { $0.deletedAt == nil }
                        .map { ($0.stableID, $0.parentStableID) }
                ),
                requestedAt: Date()
            )
        } else if tombstoneRevision(kind: .todo, stableID: todoID) != nil {
            intent = AgendaRestoreIntent(
                rootID: todoID,
                deleteMutationID: nil,
                todoIDs: [todoID],
                requestedAt: Date()
            )
            discoverTombstonedSubtree(&intent)
        } else {
            return false
        }
        try saveRestoreIntent(intent)
        try context.save()
        reloadPublishedValues()
        return true
    }

    /// Take back an undo whose resurrects haven't gone out (redo the
    /// delete): the queued delete, or the Mac's, simply stands. Returns
    /// false once a resurrect has been queued.
    @discardableResult
    func cancelRestore(todoID: String) -> Bool {
        guard let intent = restoreIntents().first(where: { $0.rootID == todoID }),
              intent.sentIDs.isEmpty
        else { return false }
        deleteMetadata(key: Self.restoreIntentPrefix + intent.rootID)
        // The delete stands, so changes made since the undo go with it.
        dropHeldEdits(todoIDs: intent.todoIDs)
        try? context.save()
        reloadPublishedValues()
        return true
    }

    /// Queue the resurrects each undone delete is ready for, and finish or
    /// drop intents the Mac has answered. Returns the records to send.
    func advanceRestores() -> [CKRecord] {
        let intents = restoreIntents()
        guard !intents.isEmpty else { return [] }
        var records: [CKRecord] = []
        let pending = pendingMutations()
        for var intent in intents {
            let key = Self.restoreIntentPrefix + intent.rootID
            // The delete hasn't reached the Mac (or its tombstones haven't
            // come back): wait.
            if pending.contains(where: {
                $0.operation == .delete && $0.entityID == intent.rootID
            }) {
                continue
            }
            // The Mac refused the delete, so the todo was never deleted:
            // nothing to bring back, and no conflict to ask about.
            if let deleteID = intent.deleteMutationID,
               metadataValue(key: "conflict-proposal-\(deleteID)") != nil {
                deleteMetadata(key: "conflict-proposal-\(deleteID)")
                deleteMetadata(key: "mutation-conflict-\(deleteID)")
                deleteMetadata(key: "pending-structure-scope-\(deleteID)")
                deleteMetadata(key: key)
                continue
            }
            discoverTombstonedSubtree(&intent)
            if let failed = failedResurrect(intent) {
                let text = cachedTodo(failed.entityID).map(\.text)
                lastError = "Couldn't bring back "
                    + (text.map { "“\($0)”" } ?? "a deleted todo")
                    + ": the Mac said \(failed.reason.replacingOccurrences(of: "_", with: " "))."
                    + (dropHeldEdits(todoIDs: intent.todoIDs)
                        ? " The changes you made to it here weren't kept." : "")
                for id in intent.sentIDs {
                    for mutationID in conflictedResurrectIDs(todoID: id) {
                        deleteMetadata(key: "conflict-proposal-\(mutationID)")
                        deleteMetadata(key: "mutation-conflict-\(mutationID)")
                    }
                }
                deleteMetadata(key: key)
                continue
            }
            var waiting = false
            for id in intent.todoIDs {
                guard let revision = tombstoneRevision(kind: .todo, stableID: id) else {
                    continue // live again (or never deleted)
                }
                waiting = true
                if pending.contains(where: {
                    $0.operation == .resurrect && $0.entityID == id
                }) {
                    continue
                }
                // Parents first: the Mac restores a todo only under a live
                // parent, and may read a batch of mutations in any order.
                let parent = latestTombstone(todoID: id)?.parentStableID
                if let parent, tombstoneRevision(kind: .todo, stableID: parent) != nil {
                    continue
                }
                do {
                    records.append(try prepareMutation(
                        entityID: id,
                        operation: .resurrect,
                        baseRevision: revision,
                        proposedPayload: nil
                    ))
                    if !intent.sentIDs.contains(id) { intent.sentIDs.append(id) }
                } catch {
                    lastError = "Could not queue the undo: \(error.localizedDescription)"
                }
            }
            if waiting {
                try? saveRestoreIntent(intent)
            } else {
                deleteMetadata(key: key)
            }
        }
        try? context.save()
        reloadPublishedValues()
        return records
    }

    /// IDs the board shows although deleted or being deleted: every todo of
    /// an undone delete until the Mac has it back.
    func restoringTodoIDs() -> Set<String> {
        Set(restoreIntents().flatMap(\.todoIDs))
    }

    /// `rootID` and its descendants, parents first.
    static func subtree(rootID: String, links: [(id: String, parent: String?)]) -> [String] {
        var children: [String: [String]] = [:]
        for link in links {
            if let parent = link.parent { children[parent, default: []].append(link.id) }
        }
        var ordered = [rootID]
        var index = 0
        while index < ordered.count {
            for child in (children[ordered[index]] ?? []).sorted() where !ordered.contains(child) {
                ordered.append(child)
            }
            index += 1
        }
        return ordered
    }

    private func pendingDelete(todoID: String) -> AgendaMutationProposal? {
        pendingMutations().first { $0.operation == .delete && $0.entityID == todoID }
    }

    private func saveRestoreIntent(_ intent: AgendaRestoreIntent) throws {
        upsertMetadata(
            key: Self.restoreIntentPrefix + intent.rootID,
            value: try JSONEncoder().encode(intent)
        )
    }

    private func todoTombstones() -> [CachedTombstone] {
        let kind = AgendaContractEntityKind.todo.rawValue
        return (try? context.fetch(FetchDescriptor<CachedTombstone>(
            predicate: #Predicate { $0.entityKind == kind }
        ))) ?? []
    }

    private func latestTombstone(todoID: String) -> CachedTombstone? {
        todoTombstones()
            .filter { $0.stableID == todoID }
            .max { $0.revision < $1.revision }
    }

    /// Add the todos the Mac deleted along with the root (they share its
    /// tombstone time), including ones this phone never saw.
    private func discoverTombstonedSubtree(_ intent: inout AgendaRestoreIntent) {
        let tombstones = todoTombstones()
        var latest: [String: CachedTombstone] = [:]
        for tombstone in tombstones where (latest[tombstone.stableID]?.revision ?? .min) < tombstone.revision {
            latest[tombstone.stableID] = tombstone
        }
        if intent.deletedAt == nil {
            intent.deletedAt = latest[intent.rootID]?.deletedAt
        }
        guard let deletedAt = intent.deletedAt else { return }
        let sameDelete = latest.values.filter { $0.deletedAt == deletedAt }
        var known = Set(intent.todoIDs)
        var changed = true
        while changed {
            changed = false
            for tombstone in sameDelete
            where !known.contains(tombstone.stableID)
                && tombstone.parentStableID.map(known.contains) == true {
                known.insert(tombstone.stableID)
                intent.todoIDs.append(tombstone.stableID)
                changed = true
            }
        }
    }

    private func conflictedResurrectIDs(todoID: String) -> [String] {
        let prefix = "conflict-proposal-"
        return ((try? context.fetch(FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        ))) ?? [])
            .compactMap { try? JSONDecoder().decode(AgendaMutationProposal.self, from: $0.value) }
            .filter { $0.operation == .resurrect && $0.entityID == todoID }
            .map(\.mutationID)
    }

    /// A resurrect of this intent the Mac refused, with its reason.
    private func failedResurrect(
        _ intent: AgendaRestoreIntent
    ) -> (entityID: String, reason: String)? {
        for id in intent.sentIDs {
            guard let mutationID = conflictedResurrectIDs(todoID: id).first else { continue }
            let reason = metadataValue(key: "mutation-conflict-\(mutationID)")
                .flatMap { try? JSONDecoder().decode(AgendaMutationResultRecord.self, from: $0) }?
                .reason ?? "conflict"
            return (id, reason)
        }
        return nil
    }
}

// MARK: Edits held until the Mac has the todo

/// Changes to a todo the Mac hasn't added yet (a create still pending) or
/// hasn't brought back yet (an undone delete). A scalar edit sent now could
/// reach the Mac before the create or resurrect does (CloudKit doesn't keep
/// order), and the Mac refuses an edit to a todo it doesn't have. So the
/// phone shows the change at once and keeps it here, merged into one set of
/// fields per todo and stored so it survives a relaunch, until the Mac has
/// the todo; then one ordinary scalar edit goes out against the revision
/// the Mac confirmed (`releaseHeldEdits`).
struct AgendaHeldEdit: Codable, Equatable {
    let todoID: String
    /// Every held field, as a scalar-edit payload (canonical JSON).
    var payload: String
    let heldAt: Date
}

extension MobileAgendaStore {
    static let heldEditPrefix = "held-edit-"

    func heldEdits() -> [AgendaHeldEdit] {
        let prefix = Self.heldEditPrefix
        return ((try? context.fetch(FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        ))) ?? [])
            .compactMap { try? JSONDecoder().decode(AgendaHeldEdit.self, from: $0.value) }
            .sorted { $0.heldAt < $1.heldAt }
    }

    private func heldEdit(todoID: String) -> AgendaHeldEdit? {
        metadataValue(key: Self.heldEditPrefix + todoID)
            .flatMap { try? JSONDecoder().decode(AgendaHeldEdit.self, from: $0) }
    }

    /// Whether a change to this todo has to wait on the phone: the Mac
    /// hasn't added it or brought it back yet, or earlier changes to it are
    /// already waiting (so they all go out together, in order).
    func holdsEdits(todoID: String) -> Bool {
        if heldEdit(todoID: todoID) != nil { return true }
        let pending = pendingMutations()
        if pending.contains(where: {
            $0.entityID == todoID && ($0.operation == .create || $0.operation == .resurrect)
        }) {
            return true
        }
        return restoreUnderway(todoID: todoID, pending: pending)
    }

    /// Coming back from an undone delete and not live on the Mac yet: the
    /// delete is still queued (it reaches the Mac first and takes the
    /// subtree with it), or the Mac hasn't restored the todo.
    private func restoreUnderway(
        todoID: String,
        pending: [AgendaMutationProposal]
    ) -> Bool {
        guard let intent = restoreIntents().first(where: { $0.todoIDs.contains(todoID) })
        else { return false }
        if !isLiveOnMac(todoID: todoID) { return true }
        return pending.contains {
            $0.operation == .delete
                && ($0.entityID == intent.rootID || intent.todoIDs.contains($0.entityID))
        }
    }

    /// The same, for a change of these fields: a completion (or a Later
    /// change) of a todo in a move still waiting for the Mac also waits,
    /// since the Mac checks a move against the open todos it lists.
    func holdsEdits(todoID: String, fields: [String: Any]) -> Bool {
        if holdsEdits(todoID: todoID) { return true }
        guard !Self.structuralScalarKeys.isDisjoint(with: fields.keys) else { return false }
        return pendingStructureListing(todoID: todoID, pending: pendingMutations())
    }

    /// Keep a change to a todo the Mac doesn't have yet. Shown at once;
    /// sent by `releaseHeldEdits` once the Mac has the todo.
    func holdEdit(todoID: String, fields: [String: Any]) throws {
        var fields = fields
        if let text = fields["text"] as? String {
            fields["text"] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let prior = heldEdit(todoID: todoID)
        let merged = Self.mergedScalarFields([prior?.payload, try canonicalJSON(fields)])
        let edit = AgendaHeldEdit(
            todoID: todoID,
            payload: try canonicalJSON(merged),
            heldAt: prior?.heldAt ?? Date()
        )
        upsertMetadata(key: Self.heldEditPrefix + todoID, value: try JSONEncoder().encode(edit))
        try context.save()
        reloadPublishedValues()
    }

    /// Send each held change whose todo the Mac now has, as one scalar edit
    /// against the confirmed revision (chained like any other edit). Drop
    /// held changes to a todo nothing will bring back, saying so when the
    /// Mac refused to add it. Returns the records to send.
    func releaseHeldEdits() -> [CKRecord] {
        let held = heldEdits()
        guard !held.isEmpty else { return [] }
        let pending = pendingMutations()
        var records: [CKRecord] = []
        for edit in held {
            let id = edit.todoID
            let key = Self.heldEditPrefix + id
            // The create, the resurrect, or a delete the undo is waiting
            // out hasn't been answered yet.
            if pending.contains(where: {
                $0.entityID == id
                    && ($0.operation == .create || $0.operation == .resurrect
                        || $0.operation == .delete)
            }) {
                continue
            }
            if restoreUnderway(todoID: id, pending: pending) { continue }
            // A completion waits for the move it's part of; a todo about to
            // be deleted takes no more changes.
            if Self.changesStructuralFields(edit.payload),
               pendingStructureListing(todoID: id, pending: pending) {
                continue
            }
            if heldDeleteSubtreeIDs().contains(id) { continue }
            if isLiveOnMac(todoID: id) {
                do {
                    records.append(try prepareMutation(
                        entityID: id,
                        operation: .scalarEdit,
                        baseRevision: try todoRevision(id),
                        proposedPayload: edit.payload
                    ))
                    deleteMetadata(key: key)
                } catch {
                    lastError = "Could not send a change: \(error.localizedDescription)"
                }
                continue
            }
            // Nothing will bring this todo back: the Mac refused to add it,
            // or it was deleted again.
            if let refused = refusedCreate(todoID: id) {
                lastError = "Your Mac couldn't add “\(refused.text)”, "
                    + "so the changes you made to it here weren't kept."
            }
            deleteMetadata(key: key)
        }
        try? context.save()
        reloadPublishedValues()
        return records
    }

    /// Drop held changes for these todos (an undo taken back, or one the
    /// Mac refused).
    @discardableResult
    func dropHeldEdits(todoIDs: [String]) -> Bool {
        var dropped = false
        for id in todoIDs where heldEdit(todoID: id) != nil {
            deleteMetadata(key: Self.heldEditPrefix + id)
            dropped = true
        }
        return dropped
    }

    /// A pending create replaced with new text: the held text is now in it.
    func dropHeldText(todoID: String) throws {
        guard
            var edit = heldEdit(todoID: todoID),
            let raw = edit.payload.data(using: .utf8),
            var fields = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
            fields["text"] != nil
        else { return }
        fields["text"] = nil
        if fields.isEmpty {
            deleteMetadata(key: Self.heldEditPrefix + todoID)
        } else {
            edit.payload = try canonicalJSON(fields)
            upsertMetadata(key: Self.heldEditPrefix + todoID, value: try JSONEncoder().encode(edit))
        }
    }

    /// The Mac has this todo, not deleted.
    private func isLiveOnMac(todoID: String) -> Bool {
        guard let cached = cachedTodo(todoID) else { return false }
        return cached.deletedAt == nil
            && tombstoneRevision(kind: .todo, stableID: todoID) == nil
    }

    /// A create of this todo the Mac refused (still awaiting a decision).
    private func refusedCreate(todoID: String) -> (text: String, mutationID: String)? {
        let prefix = "conflict-proposal-"
        return ((try? context.fetch(FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        ))) ?? [])
            .compactMap { try? JSONDecoder().decode(AgendaMutationProposal.self, from: $0.value) }
            .first { $0.operation == .create && $0.entityID == todoID }
            .map { proposal in
                let text = proposal.proposedPayload
                    .flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["text"]
                    as? String
                return (text ?? "a new todo", proposal.mutationID)
            }
    }
}

// MARK: Moves and deletes held until the Mac can take them

/// Moves made while an earlier change to the same list is still on its way
/// to the Mac. The Mac takes a move only against the list as it stands
/// (its structure revision), and an add, a delete or another move changes
/// that, so a move sent now would be refused. The phone shows the move at
/// once and keeps it here, stored so it survives a relaunch: every later
/// move to the list merges in, the newest place of each todo winning, into
/// one final arrangement. Once the earlier changes are confirmed it goes
/// out as one move, fitted to the list as the Mac has it
/// (`releaseHeldStructureEdits`).
struct AgendaHeldStructureEdit: Codable, Equatable {
    let projectID: String
    /// Where each todo of every sibling group the moves touched goes, as
    /// the phone shows it (orders 0, 10, 20… within each group).
    var updates: [AgendaStructureUpdate]
    /// The moved todos and their sub-items: shown pending, and must still
    /// be open for the move to go out.
    var scopeIDs: [String]
    /// The list's revisions on the phone when the first of these moves was
    /// made, and this phone's changes that reach the Mac before it, each
    /// moving the revisions on by one when the Mac takes it. A move sent
    /// against anything else, because the Mac's list also changed, is
    /// refused as stale like any move would be, and goes to Needs Review.
    let baseRevision: Int
    let baseStructureRevision: Int
    var aheadMutationIDs: [String]
    let heldAt: Date
}

/// A delete that has to wait: the Mac hasn't added the todo yet (or
/// brought it back), changes to it or a sub-item are still on their way
/// (a delete sent now would be refused, or would make them fail), or a move
/// in its list is. The todo leaves the board at once; the delete goes out
/// once nothing is ahead of it. Shake to undo takes it back for free, since
/// nothing was sent.
struct AgendaHeldDelete: Codable, Equatable {
    let todoID: String
    let projectID: String
    let heldAt: Date
}

extension MobileAgendaStore {
    static let heldStructurePrefix = "held-structure-"
    static let heldDeletePrefix = "held-delete-"
    /// Scalar fields that decide which todos a move must list.
    static let structuralScalarKeys: Set<String> = ["completed", "for_later"]

    func heldStructureEdits() -> [AgendaHeldStructureEdit] {
        let prefix = Self.heldStructurePrefix
        return ((try? context.fetch(FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        ))) ?? [])
            .compactMap { try? JSONDecoder().decode(AgendaHeldStructureEdit.self, from: $0.value) }
            .sorted { $0.heldAt < $1.heldAt }
    }

    func heldStructureEdit(projectID: String) -> AgendaHeldStructureEdit? {
        metadataValue(key: Self.heldStructurePrefix + projectID)
            .flatMap { try? JSONDecoder().decode(AgendaHeldStructureEdit.self, from: $0) }
    }

    func heldDeletes() -> [AgendaHeldDelete] {
        let prefix = Self.heldDeletePrefix
        return ((try? context.fetch(FetchDescriptor<SyncMetadata>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        ))) ?? [])
            .compactMap { try? JSONDecoder().decode(AgendaHeldDelete.self, from: $0.value) }
            .sorted { $0.heldAt < $1.heldAt }
    }

    func heldDelete(todoID: String) -> AgendaHeldDelete? {
        metadataValue(key: Self.heldDeletePrefix + todoID)
            .flatMap { try? JSONDecoder().decode(AgendaHeldDelete.self, from: $0) }
    }

    // MARK: Moves

    /// Whether a move in this list has to wait on the phone: a move of it
    /// is held already, or an earlier change that alters the list (a move,
    /// an add, a delete, a todo coming back, a completion or Later change)
    /// hasn't been confirmed by the Mac.
    func structureMustWait(projectID: String) -> Bool {
        heldStructureEdit(projectID: projectID) != nil
            || structureBlocked(projectID: projectID, pending: pendingMutations())
    }

    /// Keep a move (complete updates for the sibling groups it touches,
    /// planned against the board as the phone shows it). Merged into the
    /// list's held move, if any. Shown at once.
    func holdStructureEdit(
        projectID: String,
        updates: [AgendaStructureUpdate],
        scopeIDs: Set<String>
    ) throws {
        var held: AgendaHeldStructureEdit
        if let prior = heldStructureEdit(projectID: projectID) {
            held = prior
            held.updates = Self.mergedStructure(prior.updates, updates)
            held.scopeIDs = Array(Set(prior.scopeIDs).union(scopeIDs)).sorted()
        } else {
            let revisions = try projectRevisions(projectID)
            let ahead = pendingMutations()
                .filter { changesStructureRevision($0, projectID: projectID) }
                .filter { !alreadyCounted($0, projectID: projectID) }
            held = AgendaHeldStructureEdit(
                projectID: projectID,
                updates: Self.mergedStructure([], updates),
                scopeIDs: scopeIDs.sorted(),
                baseRevision: revisions.scalar,
                baseStructureRevision: revisions.structure,
                aheadMutationIDs: ahead.map(\.mutationID),
                heldAt: Date()
            )
        }
        try saveHeldStructure(held)
        try context.save()
        reloadPublishedValues()
    }

    /// The newer place of each todo wins. Each move lists every todo of the
    /// sibling groups it touches, so the result is a complete arrangement
    /// of every group any of them touched.
    static func mergedStructure(
        _ older: [AgendaStructureUpdate],
        _ newer: [AgendaStructureUpdate]
    ) -> [AgendaStructureUpdate] {
        var byID: [String: AgendaStructureUpdate] = [:]
        for update in older + newer { byID[update.stableID] = update }
        return byID.values.sorted {
            ($0.parentStableID ?? "", $0.forLater ? 1 : 0, $0.displayOrder, $0.stableID)
                < ($1.parentStableID ?? "", $1.forLater ? 1 : 0, $1.displayOrder, $1.stableID)
        }
    }

    /// Send each held move the Mac can now take, as one move fitted to the
    /// list as the Mac last confirmed it. A held move whose earlier move
    /// was refused joins that refusal in Needs Review. Returns the records
    /// to send.
    func releaseHeldStructureEdits() -> [CKRecord] {
        let waiting = heldStructureEdits()
        guard !waiting.isEmpty else { return [] }
        var records: [CKRecord] = []
        for held in waiting {
            let key = Self.heldStructurePrefix + held.projectID
            let pending = pendingMutations()
            if structureBlocked(projectID: held.projectID, pending: pending) { continue }
            // The earlier move in this list was refused: what came after it
            // was built on it, so it waits with it for a decision.
            if let refused = held.aheadMutationIDs.first(where: { refusedMove($0) != nil }),
               let conflict = refusedMove(refused) {
                foldIntoConflict(held, conflict: conflict)
                deleteMetadata(key: key)
                lastError = "Your Mac didn’t take a move in this list, so the moves after it "
                    + "wait with it in Needs Review."
                continue
            }
            // Each of this phone's changes the Mac took moved the list on by one.
            let taken = held.aheadMutationIDs.filter(macTook).count
            let base = (held.baseRevision + taken, held.baseStructureRevision + taken)
            guard let revisions = try? projectRevisions(held.projectID) else {
                deleteMetadata(key: key)
                continue
            }
            // The Mac's answer hasn't fully arrived yet.
            if revisions.scalar < base.0 || revisions.structure < base.1 { continue }
            let canonical = canonicalTodoValues(projectID: held.projectID)
            let open = Set(canonical.filter { !$0.completed }.map(\.id))
            let proposed = held.updates.filter { open.contains($0.stableID) }
            let required = Set(held.scopeIDs).intersection(open)
            do {
                guard !proposed.isEmpty else {
                    deleteMetadata(key: key)
                    continue
                }
                let updates = try AgendaStructurePlanner.rebasedUpdates(
                    todos: canonical, proposed: proposed, requiredIDs: required
                )
                if Self.sameArrangement(updates, todos: canonical) {
                    // The list already looks this way (moved and moved back).
                    deleteMetadata(key: key)
                    continue
                }
                if AgendaStructurePlanner.contractViolation(updates, todos: canonical) != nil {
                    throw AgendaStructurePlannerError.missingTodo
                }
                deleteMetadata(key: key)
                records.append(try prepareMutation(
                    entityID: held.projectID,
                    operation: .structureEdit,
                    baseRevision: base.0,
                    baseStructureRevision: base.1,
                    proposedPayload: try structurePayload(updates),
                    entityKind: .project,
                    // Only what was moved is waiting, not every todo of
                    // the list (the move lists them all, for their order).
                    pendingTodoIDs: required
                ))
            } catch {
                deleteMetadata(key: key)
                lastError = "Couldn’t make your move: the list changed on your Mac in a way "
                    + "it no longer fits."
            }
        }
        try? context.save()
        reloadPublishedValues()
        return records
    }

    /// Whether these updates leave every todo where it already is (in
    /// order, numbering aside).
    static func sameArrangement(
        _ updates: [AgendaStructureUpdate],
        todos: [TodoViewValue]
    ) -> Bool {
        let byID = Dictionary(todos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let current = updates.compactMap { update in
            byID[update.stableID].map {
                AgendaStructureUpdate(
                    stableID: $0.id,
                    parentStableID: $0.parentID,
                    displayOrder: $0.displayOrder,
                    forLater: $0.forLater
                )
            }
        }
        guard
            current.count == updates.count,
            let now = try? AgendaStructurePlanner.rebasedUpdates(todos: todos, proposed: current)
        else { return false }
        return Set(now) == Set(updates)
    }

    /// The project's todos as the Mac last confirmed them (no pending
    /// change applied).
    func canonicalTodoValues(projectID: String) -> [TodoViewValue] {
        let project = projectID
        return ((try? context.fetch(FetchDescriptor<CachedTodo>(
            predicate: #Predicate { $0.projectStableID == project }
        ))) ?? [])
            .filter { $0.deletedAt == nil }
            .map { Self.viewValue($0, scheduledDates: scheduledDatesByID) }
    }

    /// Something not yet confirmed changes this list: a move of it, an add,
    /// a delete or restore of one of its todos, a completion or Later
    /// change, or a todo still coming back from an undone delete.
    private func structureBlocked(projectID: String, pending: [AgendaMutationProposal]) -> Bool {
        for mutation in pending {
            if mutation.entityKind == .project {
                if mutation.entityID == projectID, mutation.operation == .structureEdit { return true }
                continue
            }
            guard mutation.entityKind == .todo || mutation.entityKind == nil,
                  self.projectID(ofTodo: mutation.entityID, pending: pending) == projectID
            else { continue }
            switch mutation.operation {
            case .create, .delete, .resurrect:
                return true
            case .scalarEdit:
                if changesStructure(payload: mutation.proposedPayload, todoID: mutation.entityID) {
                    return true
                }
            default:
                continue
            }
        }
        // (Not changes to a todo about to be deleted: they go with it.)
        let deleting = heldDeleteSubtreeIDs()
        for edit in heldEdits()
        where !deleting.contains(edit.todoID)
            && self.projectID(ofTodo: edit.todoID, pending: pending) == projectID
            && changesStructure(payload: edit.payload, todoID: edit.todoID) {
            return true
        }
        for intent in restoreIntents()
        where intent.todoIDs.contains(where: {
            self.projectID(ofTodo: $0, pending: pending) == projectID
        }) {
            return true
        }
        return false
    }

    /// Whether these scalar fields complete or reopen the todo, or move it
    /// in or out of Later, compared with what the Mac last confirmed.
    private func changesStructure(payload: String?, todoID: String) -> Bool {
        guard
            let raw = payload?.data(using: .utf8),
            let fields = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        else { return false }
        let confirmed = cachedTodo(todoID).map { Self.viewValue($0, scheduledDates: scheduledDatesByID) }
        if let completed = fields["completed"] as? Bool, completed != confirmed?.completed {
            return true
        }
        if let later = fields["for_later"] as? Bool, later != confirmed?.forLater {
            return true
        }
        return false
    }

    static func changesStructuralFields(_ payload: String) -> Bool {
        guard
            let raw = payload.data(using: .utf8),
            let fields = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        else { return false }
        return !structuralScalarKeys.isDisjoint(with: fields.keys)
    }

    /// A move of this todo's list, sent and unconfirmed, lists the todo.
    private func pendingStructureListing(
        todoID: String,
        pending: [AgendaMutationProposal]
    ) -> Bool {
        guard let projectID = projectID(ofTodo: todoID, pending: pending) else { return false }
        return pending.contains { mutation in
            guard
                mutation.entityKind == .project,
                mutation.entityID == projectID,
                mutation.operation == .structureEdit,
                let raw = mutation.proposedPayload?.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                let updates = object["updates"] as? [[String: Any]]
            else { return false }
            return updates.contains { $0["stable_id"] as? String == todoID }
        }
    }

    /// The project a todo belongs to, a new one's included.
    func projectID(ofTodo todoID: String, pending: [AgendaMutationProposal]? = nil) -> String? {
        if let cached = cachedTodo(todoID) { return cached.projectStableID }
        return (pending ?? pendingMutations())
            .first { $0.entityID == todoID && $0.operation == .create }
            .flatMap { $0.proposedPayload?.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["project_stable_id"]
            as? String
    }

    /// Whether the Mac moves the list's revisions on when it takes this.
    private func changesStructureRevision(
        _ mutation: AgendaMutationProposal,
        projectID: String
    ) -> Bool {
        switch mutation.operation {
        case .structureEdit:
            return mutation.entityKind == .project && mutation.entityID == projectID
        case .create, .delete:
            return (mutation.entityKind == .todo || mutation.entityKind == nil)
                && self.projectID(ofTodo: mutation.entityID) == projectID
        default:
            return false
        }
    }

    /// Already in the phone's copy of the list's revisions: the Mac's
    /// answer arrived before its result did.
    private func alreadyCounted(_ mutation: AgendaMutationProposal, projectID: String) -> Bool {
        switch mutation.operation {
        case .structureEdit:
            let revisions = try? projectRevisions(projectID)
            return (revisions?.structure ?? 0) > (mutation.baseStructureRevision ?? 0)
        case .create:
            return isLiveOnMac(todoID: mutation.entityID)
        case .delete:
            return tombstoneRevision(kind: .todo, stableID: mutation.entityID) != nil
        default:
            return false
        }
    }

    /// A change that moves this list's revisions was queued while a move of
    /// it is held: the held move goes out after it, at the revisions after it.
    func noteStructureChangeAhead(_ mutation: AgendaMutationProposal) {
        let projectID: String?
        if mutation.entityKind == .project {
            projectID = mutation.entityID
        } else {
            projectID = self.projectID(ofTodo: mutation.entityID)
        }
        guard
            let projectID,
            changesStructureRevision(mutation, projectID: projectID),
            var held = heldStructureEdit(projectID: projectID),
            !held.aheadMutationIDs.contains(mutation.mutationID)
        else { return }
        held.aheadMutationIDs.append(mutation.mutationID)
        try? saveHeldStructure(held)
    }

    /// A pending create was replaced before it went out.
    func replaceStructureChangeAhead(_ old: String, with new: String) {
        for var held in heldStructureEdits() where held.aheadMutationIDs.contains(old) {
            held.aheadMutationIDs = held.aheadMutationIDs.map { $0 == old ? new : $0 }
            try? saveHeldStructure(held)
        }
    }

    /// The Mac took this change (no answer at all only happens with the
    /// sample board's stand-in Mac, which moves no revisions).
    private func macTook(_ mutationID: String) -> Bool {
        guard
            let data = metadataValue(key: "mutation-result-\(mutationID)"),
            let result = try? JSONDecoder().decode(AgendaMutationResultRecord.self, from: data)
        else { return false }
        return result.outcome == .accept || result.outcome == .idempotent
    }

    /// The refused move this one, if any.
    private func refusedMove(_ mutationID: String) -> AgendaMutationProposal? {
        guard
            let data = metadataValue(key: "conflict-proposal-\(mutationID)"),
            let proposal = try? JSONDecoder().decode(AgendaMutationProposal.self, from: data),
            proposal.operation == .structureEdit
        else { return nil }
        return proposal
    }

    /// Add a held move to the refused one it was built on: Retry Mine makes
    /// them all, fitted to the list as it is; Keep Mac drops them all.
    private func foldIntoConflict(_ held: AgendaHeldStructureEdit, conflict: AgendaMutationProposal) {
        var earlier: [AgendaStructureUpdate] = []
        if let raw = conflict.proposedPayload?.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
           let rawUpdates = object["updates"],
           let data = try? JSONSerialization.data(withJSONObject: rawUpdates) {
            earlier = (try? JSONDecoder().decode([AgendaStructureUpdate].self, from: data)) ?? []
        }
        guard let payload = try? structurePayload(Self.mergedStructure(earlier, held.updates))
        else { return }
        let merged = AgendaMutationProposal(
            schemaVersion: conflict.schemaVersion,
            mutationID: conflict.mutationID,
            deviceID: conflict.deviceID,
            entityID: conflict.entityID,
            operation: conflict.operation,
            baseRevision: conflict.baseRevision,
            baseStructureRevision: conflict.baseStructureRevision,
            proposedPayload: payload,
            entityKind: conflict.entityKind,
            deviceSequence: conflict.deviceSequence
        )
        if let data = try? JSONEncoder().encode(merged) {
            upsertMetadata(key: "conflict-proposal-\(conflict.mutationID)", value: data)
        }
        let scope = structurePendingScope(mutationID: conflict.mutationID, fallback: [])
            .union(held.scopeIDs)
        if let data = try? JSONEncoder().encode(scope.sorted()) {
            upsertMetadata(key: "pending-structure-scope-\(conflict.mutationID)", value: data)
        }
    }

    private func saveHeldStructure(_ held: AgendaHeldStructureEdit) throws {
        upsertMetadata(
            key: Self.heldStructurePrefix + held.projectID,
            value: try JSONEncoder().encode(held)
        )
    }

    // MARK: Deletes

    /// Whether deleting this todo now could be refused or break other
    /// changes: the Mac doesn't have it (or a sub-item) yet, a change to
    /// one of them is on its way, or a move of its list is.
    func deleteMustWait(todoID: String) -> Bool {
        let pending = pendingMutations()
        guard let projectID = projectID(ofTodo: todoID, pending: pending) else { return true }
        let subtree = Set(macSubtree(rootID: todoID))
        if hasRestoreIntent(todoID: todoID) { return true }
        if subtree.contains(where: { id in
            hasRestoreIntent(todoID: id) || pending.contains { $0.entityID == id }
        }) {
            return true
        }
        if !isLiveOnMac(todoID: todoID) { return true }
        if heldStructureEdit(projectID: projectID) != nil { return true }
        return pending.contains {
            $0.entityKind == .project && $0.entityID == projectID && $0.operation == .structureEdit
        }
    }

    /// Delete this todo once nothing is ahead of it. Gone from the board
    /// at once.
    func holdDelete(todoID: String) throws {
        guard let projectID = projectID(ofTodo: todoID) else { throw CocoaError(.fileNoSuchFile) }
        let held = AgendaHeldDelete(todoID: todoID, projectID: projectID, heldAt: Date())
        upsertMetadata(key: Self.heldDeletePrefix + todoID, value: try JSONEncoder().encode(held))
        try context.save()
        reloadPublishedValues()
    }

    /// Send each held delete nothing is ahead of any more, against the
    /// revision the Mac confirmed. A todo the Mac never added (it refused
    /// the create) or already deleted needs none. Returns the records.
    func releaseHeldDeletes() -> [CKRecord] {
        let waiting = heldDeletes()
        guard !waiting.isEmpty else { return [] }
        var records: [CKRecord] = []
        for held in waiting {
            let key = Self.heldDeletePrefix + held.todoID
            let subtree = macSubtree(rootID: held.todoID)
            if hasRestoreIntent(todoID: held.todoID) || isWaitingForTheMac(held.todoID) {
                continue
            }
            if isLiveOnMac(todoID: held.todoID) {
                if deleteMustWait(todoID: held.todoID) { continue }
                do {
                    records.append(try prepareMutation(
                        entityID: held.todoID,
                        operation: .delete,
                        baseRevision: try todoRevision(held.todoID),
                        proposedPayload: nil
                    ))
                } catch {
                    lastError = "Could not send a delete: \(error.localizedDescription)"
                    continue
                }
            }
            // Sent, or nothing left to delete: changes held for the todo
            // and its sub-items go with it.
            deleteMetadata(key: key)
            dropHeldEdits(todoIDs: subtree)
        }
        try? context.save()
        reloadPublishedValues()
        return records
    }

    /// The todo's create or resurrect is still on its way.
    private func isWaitingForTheMac(_ todoID: String) -> Bool {
        pendingMutations().contains {
            $0.entityID == todoID && ($0.operation == .create || $0.operation == .resurrect)
        }
    }

    /// The todo and its sub-items as the Mac has them (what its delete takes).
    private func macSubtree(rootID: String) -> [String] {
        let cached = todoRows()
        return Self.subtree(
            rootID: rootID,
            links: cached.filter { $0.deletedAt == nil }.map { ($0.stableID, $0.parentStableID) }
        )
    }

    /// Todos in a held delete: their own changes wait with it.
    func heldDeleteSubtreeIDs() -> Set<String> {
        let deletes = heldDeletes()
        guard !deletes.isEmpty else { return [] }
        let cached = todoRows()
        let links = cached.map { ($0.stableID, $0.parentStableID) }
        return Set(deletes.flatMap { Self.subtree(rootID: $0.todoID, links: links) })
    }
}

extension MobileAgendaStore {
    /// Boards that exist only on this phone (Try a sample board, and the
    /// simulator's `AgendaPreviewMacConfirms`), never the real one: what a
    /// Mac would do with every pending change, so the person can make
    /// several changes to one todo. Writes the board as it looks now as
    /// canonical, then drops the pending changes.
    func standInMacAcceptPendingMutations(records: [CKRecord]) async {
        _ = await applyFetchedCycle(
            AgendaCloudFetchCycle(records: records, physicalDeletions: [], zoneDeleted: false)
        )
        // Settings changed here become the board's, as the Mac would
        // publish them.
        if !pendingSettings.isEmpty {
            let current = settings
            let base = boardOrderSnapshot
            applyBoardOrder(AgendaBoardOrderSnapshot(
                generatedAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(1)),
                rows: base?.rows ?? [:],
                rowDefinitions: base?.rowDefinitions,
                pointsEnabled: current.pointsEnabled,
                dailyGoal: current.dailyGoal,
                dayOverrides: base?.dayOverrides,
                runningTodoIDs: base?.runningTodoIDs,
                settings: AgendaBoardSettings(
                    velGoal: current.velGoal, retireHours: current.retireHours, boardSort: current.boardSort
                ),
                touchedTodoIDs: base?.touchedTodoIDs,
                chainedScalarEdits: base?.chainedScalarEdits,
                noteEdits: base?.noteEdits
            ))
        }
        let now = ISO8601DateFormatter().string(from: Date())
        for mutation in pendingMutations() {
            if mutation.operation == .delete {
                // As the Mac would: the todo and its sub-items are gone.
                let cached = todoRows()
                let ids = Set(Self.subtree(
                    rootID: mutation.entityID,
                    links: cached.filter { $0.deletedAt == nil }.map { ($0.stableID, $0.parentStableID) }
                ))
                for todo in cached where ids.contains(todo.stableID) { todo.deletedAt = now }
            }
            clearPendingMutationMetadata(mutationID: mutation.mutationID)
        }
        dropHeldEdits(todoIDs: heldEdits().map(\.todoID))
        // The board as shown is now the Mac's, held moves included.
        for held in heldStructureEdits() {
            deleteMetadata(key: Self.heldStructurePrefix + held.projectID)
        }
        try? context.save()
        reloadPublishedValues()
    }
}
