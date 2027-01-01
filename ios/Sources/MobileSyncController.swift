import AgendaSyncCore
import CloudKit
import Combine
import Foundation
import Network
#if DEBUG
import os

private let agendaInvalidationPerformanceLog = OSLog(
    subsystem: "com.willschulz.Agenda",
    category: "TypingPerformance"
)
#endif

enum AgendaExactStateValidationError: Error {
    case mismatch
}

enum AgendaExactStateValidator {
    static func validate(
        _ record: CKRecord,
        for entry: AgendaCanonicalManifestEntry
    ) throws -> CKRecord {
        if entry.deleted {
            guard record.recordType == AgendaCloudRecord.tombstoneType else {
                throw AgendaExactStateValidationError.mismatch
            }
            let tombstone = try AgendaCloudRecord.decodeTombstone(record)
            guard
                tombstone.entityKind == entry.entityKind,
                tombstone.stableID == entry.stableID,
                tombstone.revision == entry.revision
            else { throw AgendaExactStateValidationError.mismatch }
        } else {
            guard record.recordType == AgendaCloudRecord.canonicalType else {
                throw AgendaExactStateValidationError.mismatch
            }
            let canonical = try AgendaCloudRecord.decodeCanonical(record)
            guard
                !canonical.deleted,
                canonical.entityKind == entry.entityKind,
                canonical.stableID == entry.stableID,
                canonical.revision == entry.revision,
                entry.structureRevision == nil
                    || canonical.structureRevision == entry.structureRevision
            else { throw AgendaExactStateValidationError.mismatch }
        }
        return record
    }
}

@MainActor
final class MobileSyncController: ObservableObject {
    private(set) var status = "Starting offline store…" {
        willSet {
            guard newValue != status else { return }
            requestUIInvalidation()
        }
    }
    private(set) var lastSuccessfulSyncAt: Date? {
        willSet {
            guard newValue != lastSuccessfulSyncAt else { return }
            requestUIInvalidation()
        }
    }
    @Published var draftText: [String: String] = [:]
    /// The window's undo manager: shaking the phone offers "Undo …" for the
    /// last change made here (the board sets it).
    weak var undoManager: UndoManager?
    /// Shows a short message on the board (the board sets it).
    var notice: ((String) -> Void)?

    let store: MobileAgendaStore
    /// Try a sample board's controller: an in-memory store, no sync engine
    /// (nothing reaches iCloud), and a stand-in Mac on the phone.
    let isSample: Bool
    private var sampleSeeded = false
    static let sampleStatus = "Sample board — changes stay on this iPhone"
    private var engine: AgendaSyncEngine?
    /// Whether this controller has a CloudKit sync engine (never, for the
    /// sample board).
    var hasSyncEngine: Bool { engine != nil }
    private var storeObservation: AnyCancellable?
    private var pendingCountObservation: AnyCancellable?
    private var pollTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var typingInvalidationGate = AgendaTypingInvalidationGate()
    private var pathMonitor: NWPathMonitor?
    /// The last network state seen, so only a change acts.
    private var networkReachable = true
    /// Sync checks under way (the first one, polling, pull to refresh).
    private var cyclesRunning = 0
#if DEBUG
    private var previewSeeded = false
#endif
    private lazy var database = CKContainer(
        identifier: agendaCloudContainerIdentifier
    ).privateCloudDatabase

    init(sample: Bool = false) {
        isSample = sample
#if DEBUG
        store = sample || AgendaPreviewData.isEnabled
            ? MobileAgendaStore(inMemory: true)
            : MobileAgendaStore()
#else
        store = sample ? MobileAgendaStore(inMemory: true) : MobileAgendaStore()
#endif
        storeObservation = store.objectWillChange.sink { [weak self] _ in
            self?.requestUIInvalidation()
        }
        // The Mac confirmed something: changes held on the phone for it
        // (moves, deletes, edits) may be able to go now.
        pendingCountObservation = store.$pendingMutationCount
            .removeDuplicates()
            .scan((0, 0)) { ($0.1, $1) }
            .filter { $0.1 < $0.0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.sendQueuedChanges() }
            }
    }

    func beginTyping(sessionID: String) {
        typingInvalidationGate.begin(sessionID: sessionID)
    }

    func endTyping(sessionID: String) {
        if typingInvalidationGate.end(sessionID: sessionID) {
            objectWillChange.send()
        }
    }

    private func requestUIInvalidation() {
        let forwarded = typingInvalidationGate.receiveInvalidation()
#if DEBUG
        os_signpost(
            .event,
            log: agendaInvalidationPerformanceLog,
            name: "UIInvalidation",
            "forwarded=%{public}s",
            forwarded ? "yes" : "deferred"
        )
#endif
        if forwarded {
            objectWillChange.send()
        }
    }

    /// Loads the sample board (sample controllers only).
    func seedSample() async {
        guard isSample, !sampleSeeded else { return }
        sampleSeeded = true
        status = Self.sampleStatus
        await AgendaSampleBoardContent.seed(store)
    }

    func start() {
        guard engine == nil else { return }
        if isSample {
            // Never a sync engine: the sample board stays on this phone.
            status = Self.sampleStatus
            if !sampleSeeded { Task { await seedSample() } }
            return
        }
#if DEBUG
        if AgendaPreviewData.isEnabled {
            status = "Offline preview — private iCloud is not connected"
            if !previewSeeded {
                previewSeeded = true
                Task { await AgendaPreviewData.seed(store) }
                AgendaPreviewData.playSyncIssue(self)
            }
            return
        }
#endif
        if !AgendaCloudKit.isAvailable {
            status = "Offline test — showing only cached Agenda data"
            return
        }
        status = store.projects.isEmpty
            ? "Connecting to private iCloud…"
            : "Showing offline data; checking iCloud…"
        store.prepareEngineState(version: 4)
        let engine = AgendaSyncEngine(store: store)
        self.engine = engine
        startPolling()
        startWatchingNetwork()
        startTask = Task {
            do {
                await engine.start()
                let account = try await engine.accountStatus()
                if let issue = AgendaSyncIssue.forAccountStatus(account) {
                    store.noteSyncIssue(
                        issue,
                        detail: "iCloud account status \(account.rawValue)"
                    )
                    status = Self.statusText(for: issue)
                    return
                }
                try await runSyncCycle(engine: engine)
                print("AgendaMobile: CloudKit fetch completed")
                try await runConfiguredTestEditIfNeeded(engine: engine)
            } catch {
                noteFailure(error)
            }
        }
    }

    /// One sync pass for a background wake (iCloud push or background
    /// refresh). Starts sync first if the app was launched in the background.
    func syncInBackground() async -> Bool {
        if engine == nil {
            start()
            await startTask?.value
            return engine != nil
        }
        await startTask?.value
        guard let engine else { return false }
        do {
            try await runSyncCycle(engine: engine)
            return true
        } catch {
            noteFailure(error)
            return false
        }
    }

    func syncNow() {
        guard let engine else {
            start()
            return
        }
        status = "Checking private iCloud…"
        Task {
            do {
                try await runSyncCycle(engine: engine)
            } catch {
                noteFailure(error)
            }
        }
    }

    /// Pull to refresh: one sync check now, unless one is already running
    /// (then it does nothing). Returns once the check is done or after
    /// `maxWait`, whichever comes first: when iCloud is throttling, a check
    /// can take minutes, and the status line shows the rest of it.
    func refresh(maxWait: Duration = .seconds(4)) async {
        if isSample {
            // Nothing to fetch; hold the spinner a moment.
            try? await Task.sleep(for: .seconds(1))
            return
        }
#if DEBUG
        if AgendaPreviewData.isEnabled {
            // Preview data: nothing to fetch; hold the spinner a moment.
            try? await Task.sleep(for: .seconds(2))
            return
        }
#endif
        guard let engine else {
            start()
            return
        }
        guard cyclesRunning == 0 else { return }
        status = "Checking private iCloud…"
        // Its own task, so the check carries on after the gesture ends.
        Task {
            do {
                try await runSyncCycle(engine: engine)
            } catch {
                noteFailure(error)
            }
        }
        let deadline = ContinuousClock.now + maxWait
        repeat {
            try? await Task.sleep(for: .milliseconds(150))
        } while cyclesRunning > 0 && ContinuousClock.now < deadline && !Task.isCancelled
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, let engine = self.engine else {
                    return
                }
                do {
                    try await self.runSyncCycle(engine: engine)
                } catch {
                    self.noteFailure(error)
                }
            }
        }
    }

    /// One sync pass. Network and CloudKit failures propagate and show as
    /// Offline. A store safety guard rejecting the manifest cycle does not:
    /// the remaining steps still run, so mutation results and board order
    /// keep arriving while held work waits, and the status names the reason.
    private func runSyncCycle(engine: AgendaSyncEngine) async throws {
        cyclesRunning += 1
        defer { cyclesRunning -= 1 }
        try await flushPending(engine: engine)
        try await engine.fetchNow()
        var rejection: AgendaSyncCycleRejected?
        var macHasNotPublished = false
        do {
            try await fetchCanonicalManifest()
        } catch let error as AgendaSyncCycleRejected {
            rejection = error
        } catch let error as CKError where Self.isNotPublishedYet(error) {
            // No zone or no manifest yet: the Mac hasn't published to this
            // iCloud database (a new account, or its first launch on this
            // environment). That's a wait, not a failure.
            macHasNotPublished = true
        }
        try await fetchBoardOrder()
        await fetchUsage()
        do {
            try await fetchPendingResults()
        } catch let error as CKError where Self.isNotPublishedYet(error) {
            macHasNotPublished = true
        }
        if let rejection {
            markPaused(reason: rejection.reason)
        } else if macHasNotPublished {
            markSynced()
            let time = Date().formatted(date: .omitted, time: .shortened)
            status = "Checked \(time) · waiting for your Mac to publish"
        } else {
            markSynced()
        }
        // After marking the check done, so a refusal it reports stays shown.
        sendQueuedChanges()
    }

    /// The record zone or the Mac's manifest doesn't exist yet.
    static func isNotPublishedYet(_ error: CKError) -> Bool {
        switch error.code {
        case .zoneNotFound, .unknownItem:
            return true
        case .partialFailure:
            return error.partialErrorsByItemID?.values.contains {
                ($0 as? CKError).map(isNotPublishedYet) ?? false
            } ?? false
        default:
            return false
        }
    }

    func approveHeldDeletions(fingerprint: String) {
        guard store.approveHeldDeletions(fingerprint: fingerprint) else { return }
        syncNow()
    }

    private func fetchCanonicalManifest() async throws {
        let manifestResult = try await database.records(
            for: [AgendaCloudRecord.canonicalManifestID]
        )[AgendaCloudRecord.canonicalManifestID]
        guard let manifest = try manifestResult?.get() else { return }
        let entries = try AgendaCloudRecord.decodeCanonicalManifest(manifest)
        let needed = store.canonicalRecordsNeeded(entries)
        let ids = needed.map(AgendaCloudRecord.stateRecordID)
        guard !ids.isEmpty else { return }
        let fetched = try await database.agendaRecords(for: ids)
        let records = try needed.map { entry in
            let id = AgendaCloudRecord.stateRecordID(for: entry)
            guard let result = fetched[id] else {
                throw URLError(.badServerResponse)
            }
            let record = try result.get()
            return try AgendaExactStateValidator.validate(record, for: entry)
        }
        let accepted = await store.applyFetchedCycle(
            AgendaCloudFetchCycle(
                records: records,
                physicalDeletions: [],
                zoneDeleted: false
            )
        )
        guard accepted else {
            throw AgendaSyncCycleRejected(
                reason: store.lastError ?? "A sync safety check held this cycle."
            )
        }
    }

    private func fetchBoardOrder() async throws {
        do {
            guard
                let result = try await database.records(
                for: [AgendaCloudRecord.boardOrderID]
                )[AgendaCloudRecord.boardOrderID]
            else { return }
            let record = try result.get()
            store.applyBoardOrder(
                try AgendaCloudRecord.decodeBoardOrder(record)
            )
        } catch let error as CKError where error.code == .unknownItem {
            // Older Mac builds do not publish this optional presentation hint.
            return
        } catch {
            // Ordering is an optional presentation hint. Preserve the last
            // good cached order without blocking mutation/result sync.
            print("AgendaMobile: ignored board-order record: \(error)")
        }
    }

    private var usageSummaryFetchedAt: Date?

    /// The Mac's AI usage. Changes also arrive with the sync engine's fetch;
    /// this read by ID catches records the engine had already passed. The
    /// small limits record is read every cycle, the summary every ten
    /// minutes. Usage is optional: errors are ignored.
    private func fetchUsage() async {
        var ids = [AgendaCloudRecord.usageLimitsID]
        if store.usageSummary == nil
            || usageSummaryFetchedAt.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
            ids.append(AgendaCloudRecord.usageSummaryID)
            usageSummaryFetchedAt = Date()
        }
        guard let results = try? await database.records(for: ids) else { return }
        for id in ids {
            if let record = try? results[id]?.get() {
                store.applyUsage(record)
            }
        }
    }

    private func fetchPendingResults() async throws {
        let ids: [CKRecord.ID] = store.pendingMutationRecords().compactMap {
            record -> CKRecord.ID? in
            guard
                let mutation = try? AgendaCloudRecord.decodeMutation(record)
            else { return nil }
            return CKRecord.ID(
                recordName: "result-\(mutation.mutationID)",
                zoneID: AgendaCloudRecord.zoneID
            )
        }
        guard !ids.isEmpty else { return }
        let fetched = try await database.agendaRecords(for: ids)
        let records = fetched.values.compactMap { try? $0.get() }
        guard !records.isEmpty else { return }
        await store.applyFetchedCycle(
            AgendaCloudFetchCycle(
                records: records,
                physicalDeletions: [],
                zoneDeleted: false
            )
        )
    }

    private func markPaused(reason: String) {
        let time = Date().formatted(date: .omitted, time: .shortened)
        status = store.heldDeletionBatch != nil
            ? "Checked \(time) · Mac deletions need review"
            : "Checked \(time) · sync paused"
        print("AgendaMobile: sync paused: \(reason)")
    }

    /// A sync step failed: say why, quietly when it's only the network.
    /// Real failures keep the status line; data problems reach `lastError`
    /// through the store, as before.
    private func noteFailure(_ error: Error) {
        let issue = AgendaSyncIssue.classify(error)
        store.noteSyncIssue(issue, detail: String(describing: error))
        guard issue != .cancelled else { return }
        status = Self.statusText(for: issue)
    }

    static func statusText(for issue: AgendaSyncIssue) -> String {
        switch issue {
        case .offline, .cancelled:
            return "Offline — cached Agenda data remains available"
        case .serviceUnavailable:
            return "iCloud is busy — cached Agenda data remains available"
        case .notSignedIn:
            return "Not signed in to iCloud — cached Agenda data remains available"
        case .accountNeedsAttention:
            return "iCloud needs attention in Settings — cached Agenda data remains available"
        case .storageFull:
            return "iCloud storage is full — cached Agenda data remains available"
        case .failed:
            return "Sync check failed — cached Agenda data remains available"
        }
    }

    /// Watch for the network going and coming back. Going offline shows
    /// the quiet offline state at once; coming back checks iCloud right
    /// away (rather than at the next 30-second poll), which clears it.
    private func startWatchingNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor in
                self?.networkPathChanged(reachable: reachable)
            }
        }
        monitor.start(queue: DispatchQueue(label: "AgendaMobile.network"))
        pathMonitor = monitor
    }

    func networkPathChanged(reachable: Bool) {
        guard reachable != networkReachable else { return }
        networkReachable = reachable
        guard reachable else {
            store.noteSyncIssue(.offline, detail: "No network connection")
            status = Self.statusText(for: .offline)
            return
        }
#if DEBUG
        if AgendaPreviewData.isEnabled {
            // No iCloud in preview: coming back online stands in for the
            // check that would succeed.
            markSynced()
            return
        }
#endif
        syncNow()
    }

    private func markSynced() {
        let now = Date()
        store.clearSyncError()
        store.clearSyncIssue()
        lastSuccessfulSyncAt = now
        let time = now.formatted(date: .omitted, time: .shortened)
        if store.pendingMutationCount > 0 {
            let waiting = store.stalledPendingMutationCount > 0
                ? "\(store.stalledPendingMutationCount) stalled"
                : "\(store.pendingMutationCount) waiting for Mac"
            status = "Checked \(time) · \(waiting)"
        } else {
            status = "Last synced \(time)"
        }
    }

    /// Returns the new todo's id (Learn Agenda follows the todos it asks
    /// the person to add). With `place`, it goes there rather than on top
    /// of the main list: the add is followed by a move, which waits on the
    /// phone until the Mac has the todo.
    @discardableResult
    func createTodo(
        projectID: String,
        text: String,
        at place: AgendaStructureDropIntent? = nil
    ) -> String? {
        let before = store.pendingCreateTodoIDs
        submit(statusText: "Creating todo…") {
            try self.store.makeCreateTodoMutation(
                projectID: projectID,
                text: text
            )
        }
        let created = store.pendingCreateTodoIDs.subtracting(before).first
        if let created, let place {
            // Not its own step to undo: the person only added a todo.
            moveTodo(projectID: projectID, todoID: created, intent: place, undoable: false)
        }
        return created
    }

    func editTodo(todoID: String, text: String) {
        updateTodo(todoID: todoID, fields: ["text": text], statusText: "Saving edit…")
    }

    /// A text edit. One to a todo whose create hasn't gone out yet
    /// replaces that create instead.
    @discardableResult
    private func submitText(todoID: String, text: String) -> Bool {
        do {
            if let replacement = try store.replacePendingCreateText(
                todoID: todoID,
                text: text
            ) {
                submitReplacement(
                    statusText: "Updating offline create…",
                    replacement: replacement
                )
                return true
            }
        } catch {
            status = "Edit could not be queued: \(error.localizedDescription)"
            return false
        }
        return submitFields(todoID: todoID, fields: ["text": text], statusText: "Saving edit…") {
            try self.store.makeEditTodoMutation(todoID: todoID, text: text)
        }
    }

    func saveTodo(todoID: String, values: AgendaTodoEditValues) {
        if store.holdsEdits(todoID: todoID, fields: MobileAgendaStore.todoUpdateFields(values)) {
            // The text can still go in a create that hasn't gone out; the
            // rest waits for the Mac to have the todo.
            var fields = MobileAgendaStore.todoUpdateFields(values)
            do {
                if let replacement = try store.replacePendingCreateText(
                    todoID: todoID,
                    text: values.text
                ) {
                    submitReplacement(
                        statusText: "Updating offline create…",
                        replacement: replacement
                    )
                    fields["text"] = nil
                }
            } catch {
                status = "Edit could not be queued: \(error.localizedDescription)"
                return
            }
            hold(todoID: todoID, fields: fields)
            return
        }
        do {
            if let replacement = try store.replacePendingCreateText(
                todoID: todoID,
                text: values.text
            ) {
                submitReplacement(
                    statusText: "Updating offline create…",
                    replacement: replacement
                )
                return
            }
        } catch {
            status = "Edit could not be queued: \(error.localizedDescription)"
            return
        }
        submit(statusText: "Saving todo…") {
            try self.store.makeTodoUpdateMutation(
                todoID: todoID,
                values: values
            )
        }
    }

    /// Send only the changed fields. Text-only edits to a todo whose create
    /// is still pending replace that create instead.
    func updateTodo(
        todoID: String,
        fields: [String: Any],
        statusText: String = "Saving todo…",
        undoName: String? = nil
    ) {
        guard !fields.isEmpty else { return }
        let before = store.todos.first { $0.id == todoID }
        let sent: Bool
        if fields.count == 1, let text = fields["text"] as? String {
            sent = submitText(todoID: todoID, text: text)
        } else {
            sent = submitFields(todoID: todoID, fields: fields, statusText: statusText) {
                try self.store.makeScalarPatchMutation(
                    todoID: todoID,
                    fields: fields
                )
            }
        }
        if sent, let before {
            // (Note changes have no undo: shaking takes back the rest.)
            registerFieldUndo(
                todoID: todoID, fields: fields.filter { $0.key != AgendaNoteEdit.field },
                before: before, name: undoName
            )
        }
    }

    /// Mark a day as flipped from its natural workday/weekend status (or
    /// not), as a click on a Mac progress dot does.
    func setDayOverride(date: String, overridden: Bool) {
        submit(statusText: overridden ? "Changing the day…" : "Changing the day back…") {
            try self.store.makeDayOverrideMutation(date: date, overridden: overridden)
        }
    }

    /// Change one of the Mac's board settings (as its Settings pane does).
    func setSetting(_ name: String, _ value: AgendaSettingValue) {
        submit(statusText: "Changing a setting…") {
            try self.store.makeSettingMutation(name: name, value: value)
        }
    }

    /// Push deferred store changes to the UI now, even mid-typing. Every
    /// change the person makes here calls this: only news from the Mac
    /// waits for them to finish typing.
    func refreshUI() {
        objectWillChange.send()
    }

    func setCompleted(todoID: String, completed: Bool) {
        let before = store.todos.first { $0.id == todoID }
        let sent = submitFields(
            todoID: todoID,
            fields: ["completed": completed],
            statusText: completed ? "Completing todo…" : "Reopening todo…"
        ) {
            try self.store.makeCompletionMutation(
                todoID: todoID,
                completed: completed
            )
        }
        if sent, let before {
            registerFieldUndo(
                todoID: todoID, fields: ["completed": completed], before: before, name: nil
            )
        }
    }

    func moveTodo(
        projectID: String,
        todoID: String,
        intent: AgendaStructureDropIntent,
        undoable: Bool = true
    ) {
        let before = store.todos.filter { $0.projectID == projectID }
        let plan: AgendaStructurePlan
        do {
            plan = try AgendaStructurePlanner.plan(todos: before, movedID: todoID, intent: intent)
        } catch {
            status = "Edit could not be queued: \(error.localizedDescription)"
            return
        }
        guard submitStructure(
            projectID: projectID,
            updates: plan.updates,
            pendingTodoIDs: plan.pendingTodoIDs,
            statusText: "Saving structure…"
        ), undoable else { return }
        let text = before.first { $0.id == todoID }?.text
        registerStructureUndo(
            projectID: projectID,
            inverse: AgendaUndo.inverseStructure(of: plan.updates, before: before),
            pendingTodoIDs: plan.pendingTodoIDs,
            name: AgendaUndo.actionName("Move", text)
        )
    }

    func deleteTodo(todoID: String, undoName: String? = nil) {
        let text = store.todos.first { $0.id == todoID }?.text
        let name = undoName ?? AgendaUndo.actionName("Delete", text)
        // Redoing a delete whose undo hasn't gone out: the delete stands.
        if store.hasRestoreIntent(todoID: todoID), store.cancelRestore(todoID: todoID) {
            registerRestoreUndo(todoID: todoID, name: name)
            return
        }
        // The Mac can't take the delete yet (it doesn't have the todo, or
        // a change to it or its list is on its way): gone here at once,
        // sent once it can be.
        if store.deleteMustWait(todoID: todoID) {
            do {
                try store.holdDelete(todoID: todoID)
            } catch {
                status = "Delete could not be queued: \(error.localizedDescription)"
                return
            }
            status = "Deleted — goes to your Mac after the change before it"
            refreshUI()
            registerRestoreUndo(todoID: todoID, name: name)
            sendQueuedChanges()
            return
        }
        let sent = submit(statusText: "Deleting todo…") {
            try self.store.makeDeleteTodoMutation(todoID: todoID)
        }
        if sent {
            registerRestoreUndo(todoID: todoID, name: name)
        }
    }

    /// Undo a delete: the todo and its sub-items show again at once and
    /// come back on the Mac (same todo, notes and place) once it has
    /// deleted them.
    func restoreTodo(todoID: String, undoName: String) {
        do {
            guard try store.requestRestore(todoID: todoID) else {
                notice?("Nothing to bring back: your Mac kept that todo")
                return
            }
        } catch {
            status = "Undo could not be queued: \(error.localizedDescription)"
            return
        }
        status = "Bringing the todo back…"
        refreshUI()
        registerUndo(name: undoName, waitMessage: { [weak self] in
            guard let self else { return nil }
            return self.store.restoreIntents().contains(where: {
                $0.rootID == todoID && !$0.sentIDs.isEmpty
            }) ? "Waiting for your Mac to bring it back first" : nil
        }) { target in
            target.deleteTodo(todoID: todoID, undoName: undoName)
        }
        sendQueuedChanges()
    }

    // MARK: Undo

    private func registerFieldUndo(
        todoID: String,
        fields: [String: Any],
        before: TodoViewValue,
        name: String?
    ) {
        guard !fields.isEmpty, !AgendaUndo.changesNothing(fields, on: before) else { return }
        let inverse = AgendaUndo.inverseFields(of: fields, before: before)
        guard !inverse.isEmpty else { return }
        let name = name ?? AgendaUndo.actionName(
            AgendaUndo.verb(for: fields, before: before), before.text
        )
        let textOnly = Set(inverse.keys) == ["text"]
        registerUndo(name: name, waitMessage: { [weak self] in
            self?.waitMessage(todoIDs: [todoID], textOnly: textOnly, fieldsOnly: true)
        }) { target in
            target.updateTodo(
                todoID: todoID, fields: inverse, statusText: "Undoing…", undoName: name
            )
        }
    }

    /// Queue a move: sent now, or, while an earlier change to the list is
    /// still on its way to the Mac, shown at once and held on the phone
    /// (merged with any other held move of the list) until it can go.
    @discardableResult
    private func submitStructure(
        projectID: String,
        updates: [AgendaStructureUpdate],
        pendingTodoIDs: Set<String>,
        statusText: String
    ) -> Bool {
        guard store.structureMustWait(projectID: projectID) else {
            return submit(statusText: statusText) {
                try self.store.makeStructureMutation(
                    projectID: projectID,
                    updates: updates,
                    pendingTodoIDs: pendingTodoIDs
                )
            }
        }
        do {
            try store.holdStructureEdit(
                projectID: projectID, updates: updates, scopeIDs: pendingTodoIDs
            )
        } catch {
            status = "Edit could not be queued: \(error.localizedDescription)"
            return false
        }
        status = "Saved — goes to your Mac after the change before it"
        refreshUI()
        sendQueuedChanges()
        return true
    }

    /// Undo a move: put the todos back where they were, at once (held on
    /// the phone like any move while the one it takes back is on its way).
    private func registerStructureUndo(
        projectID: String,
        inverse: [AgendaStructureUpdate],
        pendingTodoIDs: Set<String>,
        name: String
    ) {
        guard !inverse.isEmpty else { return }
        let ids = Set(inverse.map(\.stableID))
        registerUndo(name: name, waitMessage: { [weak self] in
            guard let self else { return nil }
            return ids.allSatisfy { id in self.store.todos.contains { $0.id == id } }
                ? nil : "Can’t undo: that todo is no longer on the board"
        }) { target in
            target.moveBack(projectID: projectID, targets: inverse, pendingTodoIDs: pendingTodoIDs, name: name)
        }
    }

    private func moveBack(
        projectID: String,
        targets: [AgendaStructureUpdate],
        pendingTodoIDs: Set<String>,
        name: String
    ) {
        let before = store.todos.filter { $0.projectID == projectID }
        let updates: [AgendaStructureUpdate]
        do {
            guard let made = try AgendaUndo.moveBackUpdates(targets: targets, todos: before) else {
                notice?("Nothing to undo: it’s already where it was")
                return
            }
            updates = made
        } catch {
            notice?("Can’t undo the move: this list has changed since")
            return
        }
        // A last check against the Mac's own rules, so an undo it would
        // refuse never goes out.
        if AgendaStructurePlanner.contractViolation(updates, todos: before) != nil {
            notice?("Can’t undo the move: this list has changed since")
            return
        }
        let sent = submitStructure(
            projectID: projectID,
            updates: updates,
            pendingTodoIDs: pendingTodoIDs,
            statusText: "Undoing…"
        )
        guard sent else {
            notice?("Can’t undo the move right now")
            return
        }
        registerStructureUndo(
            projectID: projectID,
            inverse: AgendaUndo.inverseStructure(of: updates, before: before),
            pendingTodoIDs: pendingTodoIDs,
            name: name
        )
    }

    private func registerRestoreUndo(todoID: String, name: String) {
        registerUndo(name: name, waitMessage: { [weak self] in
            guard let self else { return nil }
            return self.store.canRestore(todoID: todoID)
                ? nil : "Can’t undo: that todo is back or no longer deleted"
        }) { target in
            target.restoreTodo(todoID: todoID, undoName: name)
        }
    }

    /// Why an undo touching these todos has to wait, or nil if it can run.
    /// Changing fields of a todo coming back from an undone delete needn't
    /// wait (the change is held until the Mac has it); moving it must.
    private func waitMessage(
        todoIDs: Set<String>,
        textOnly: Bool,
        fieldsOnly: Bool = false
    ) -> String? {
        for id in todoIDs {
            guard store.todos.contains(where: { $0.id == id }) else {
                return "Can’t undo: that todo is no longer on the board"
            }
            if !fieldsOnly, store.hasRestoreIntent(todoID: id) {
                return "Can’t undo yet: waiting for your Mac to bring the todo back"
            }
            if textOnly, store.hasPendingCreate(todoID: id) { continue }
            if store.statusLockedTodoIDs.contains(id) {
                return store.hasPendingCreate(todoID: id)
                    ? "Can’t undo yet: waiting for your Mac to add the todo"
                    : "Can’t undo yet: waiting for your Mac to confirm the last change"
            }
        }
        return nil
    }

    /// Register one undoable change. An undo that has to wait for the Mac
    /// says so and stays available, to shake again in a moment.
    private func registerUndo(
        name: String,
        waitMessage: @escaping @MainActor () -> String?,
        action: @escaping @MainActor (MobileSyncController) -> Void
    ) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                if let message = waitMessage() {
                    target.notice?(message)
                    // An undo goes back on the undo stack once this one
                    // ends; a redo that can't run yet is dropped.
                    if target.undoManager?.isUndoing == true {
                        DispatchQueue.main.async {
                            target.registerUndo(name: name, waitMessage: waitMessage, action: action)
                        }
                    }
                    return
                }
                action(target)
            }
        }
        undoManager.setActionName(name)
    }

    /// Send the resurrects undone deletes are ready for, and the changes
    /// held for todos the Mac now has. A refusal found on the way is also
    /// shown as a toast.
    func sendQueuedChanges() {
        let errorBefore = store.lastError
        // In this order: a delete waits for the edits ahead of it, a move
        // for the deletes and edits ahead of it.
        let records = store.advanceRestores() + store.releaseHeldEdits()
            + store.releaseHeldDeletes() + store.releaseHeldStructureEdits()
        if let error = store.lastError, error != errorBefore {
            notice?(error)
        }
        guard !records.isEmpty else { return }
        scheduleStandInConfirmation()
        Task {
            guard let engine else {
                status = noEngineStatus
                return
            }
            do {
                try await engine.stage(records)
                try await engine.sendNow()
                status = "Sent — waiting for Mac confirmation"
            } catch {
                status = "Saved offline — will retry automatically"
            }
        }
    }

    func keepMacValue(conflictID: String) {
        store.keepMacValue(conflictID: conflictID)
        status = "Kept the Mac value"
    }

    func retryMine(conflictID: String) {
        submit(statusText: "Retrying against the latest Mac value…") {
            try self.store.retryConflict(conflictID: conflictID)
        }
    }

    /// Queue a change to some of a todo's fields: sent now, or, while the
    /// Mac hasn't added the todo (or brought it back) yet, shown at once and
    /// held on the phone until it has. Returns whether it was taken.
    @discardableResult
    private func submitFields(
        todoID: String,
        fields: [String: Any],
        statusText: String,
        makeRecord: @escaping @MainActor () throws -> CKRecord
    ) -> Bool {
        if store.holdsEdits(todoID: todoID, fields: fields) {
            return hold(todoID: todoID, fields: fields)
        }
        return submit(statusText: statusText, makeRecord: makeRecord)
    }

    @discardableResult
    private func hold(todoID: String, fields: [String: Any]) -> Bool {
        guard !fields.isEmpty else { return true }
        do {
            try store.holdEdit(todoID: todoID, fields: fields)
        } catch {
            status = "Edit could not be queued: \(error.localizedDescription)"
            return false
        }
        status = "Saved — goes to your Mac after the change before it"
        refreshUI()
        // The Mac may have it by now: send at once if so.
        sendQueuedChanges()
        return true
    }

    /// Queue one change and send it. Returns whether it was queued.
    @discardableResult
    private func submit(
        statusText: String,
        makeRecord: @escaping @MainActor () throws -> CKRecord
    ) -> Bool {
        status = statusText
        let record: CKRecord
        do {
            // Cache the optimistic mutation before yielding so overlapping
            // SwiftUI drop destinations cannot submit against the same base.
            record = try makeRecord()
        } catch {
            status = "Edit could not be queued: \(error.localizedDescription)"
            return false
        }
        refreshUI()
        scheduleStandInConfirmation()
        Task {
            if engine == nil {
                start()
            }
            guard let engine else {
                status = noEngineStatus
                return
            }
            do {
                try await engine.stage([record])
                try await engine.sendNow()
                status = "Sent — waiting for Mac confirmation"
            } catch {
                store.noteSyncIssue(
                    AgendaSyncIssue.classify(error),
                    detail: String(describing: error)
                )
                status = "Saved offline — will retry automatically"
            }
        }
        return true
    }

    private func submitReplacement(
        statusText: String,
        replacement: (record: CKRecord, replacedRecordID: CKRecord.ID)
    ) {
        status = statusText
        refreshUI()
        scheduleStandInConfirmation()
        Task {
            if engine == nil {
                start()
            }
            guard let engine else {
                status = noEngineStatus
                return
            }
            await engine.replaceStagedRecord(
                replacement.replacedRecordID,
                with: replacement.record
            )
            do {
                try await engine.sendNow()
                status = "Sent — waiting for Mac confirmation"
            } catch {
                store.noteSyncIssue(
                    AgendaSyncIssue.classify(error),
                    detail: String(describing: error)
                )
                status = "Saved offline — will retry automatically"
            }
        }
    }

    /// What the status says when a change can't go to iCloud now.
    private var noEngineStatus: String {
        isSample ? Self.sampleStatus : "Saved offline — will send when iCloud reconnects"
    }

    /// The sample board's stand-in Mac (and the simulator's
    /// `-AgendaPreviewMacConfirms`): confirms what's waiting a moment
    /// later, as a Mac would. Never on the real board.
    private var standInMacConfirms: Bool {
        guard store.isInMemoryOnly else { return false }
        if isSample { return true }
#if DEBUG
        return AgendaPreviewData.macConfirms
#else
        return false
#endif
    }

    private func scheduleStandInConfirmation() {
        guard standInMacConfirms else { return }
        let delay: Duration = isSample ? .seconds(3) : .seconds(8)
        Task {
            try? await Task.sleep(for: delay)
            await AgendaLocalBoardRecords.confirmPending(store)
            if isSample { status = Self.sampleStatus }
        }
    }

    private func flushPending(engine: AgendaSyncEngine) async throws {
        let records = store.pendingMutationRecords()
        guard !records.isEmpty else { return }
        try await engine.stage(records)
        do {
            try await engine.sendNow()
        } catch {
            // CKSyncEngine can report serverRecordChanged even after the
            // delegate recognizes a semantic replay and clears the durable
            // outbound body. Fetch authoritative results regardless.
            status = "Checking Mac confirmation after retry…"
        }
    }

    func saveTestTodo(_ todo: TodoViewValue) {
        guard let engine else { return }
        let text = (draftText[todo.id] ?? todo.text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        status = "Sending guarded test edit…"
        Task {
            do {
                let record = try store.makeEditedTestTodoRecord(
                    stableID: todo.id,
                    text: text
                )
                try await engine.stage([record])
                try await engine.sendNow()
                status = "Test edit sent; Mac will conflict-check it"
            } catch {
                status = "Test edit was not sent: \(error.localizedDescription)"
            }
        }
    }

    private func runConfiguredTestEditIfNeeded(
        engine: AgendaSyncEngine
    ) async throws {
        guard
            let text = ProcessInfo.processInfo.environment["AGENDA_TEST_EDIT_TEXT"],
            let project = store.projects.first(where: {
                $0.name == agendaSyncTestProjectName
            }),
            let todo = store.todos.first(where: {
                $0.projectID == project.id
            })
        else { return }
        let record = try store.makeEditedTestTodoRecord(
            stableID: todo.id,
            text: text
        )
        try await engine.stage([record])
        print("AgendaMobile: staged test edit \(todo.id)")
        try await engine.sendNow()
        status = "On-device test edit sent to CloudKit"
        print("AgendaMobile: test edit send completed")
    }
}

struct AgendaSyncCycleRejected: Error {
    let reason: String
}
