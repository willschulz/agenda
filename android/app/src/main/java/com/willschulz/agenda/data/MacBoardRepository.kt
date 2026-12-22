package com.willschulz.agenda.data

import com.willschulz.agenda.contract.CONTRACT_SCHEMA_VERSION
import com.willschulz.agenda.contract.EntityKind
import com.willschulz.agenda.contract.MutationCodec
import com.willschulz.agenda.contract.MutationProposal
import com.willschulz.agenda.contract.MutationResult
import com.willschulz.agenda.contract.Operation
import com.willschulz.agenda.contract.Outcome
import com.willschulz.agenda.model.BoardContent
import com.willschulz.agenda.model.BoardMeta
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.model.StructurePlanException
import com.willschulz.agenda.model.StructurePlanner
import com.willschulz.agenda.remote.MacException
import com.willschulz.agenda.remote.MacTransport
import com.willschulz.agenda.remote.WireFormat
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID

/**
 * The board, kept in step with the user's Mac.
 *
 * - **Reads**: `canonical-v2` and `board-order`, stored whole on each pull.
 * - **Writes**: every change is an [OutboxEntry], shown at once on top of the
 *   Mac's records and sent in order. The Mac answers each with accept,
 *   idempotent, conflict or quarantine (sync_recovery.apply_mutation); only an
 *   answer takes an entry out of the queue, so changes made offline wait and
 *   replay ("waiting for your Mac").
 * - **Base revisions**: a field edit carries the revision the person saw, a
 *   rising device sequence, and every still-unconfirmed field of that todo, so
 *   the Mac can chain several edits sent before it answered (stale_gap). Moves
 *   and deletes are planned against the Mac's latest list just before they go.
 */
class MacBoardRepository(
    private val store: BoardStore,
    private val transport: () -> MacTransport?,
    private val scope: CoroutineScope,
    private val clock: () -> Long = System::currentTimeMillis,
    private val newId: () -> String = { UUID.randomUUID().toString().lowercase() },
    /** Send each change as soon as it's made (off in tests, which call [sync] themselves). */
    private val syncOnChange: Boolean = true,
) : BoardRepository {

    private data class State(
        val canonical: BoardContent = BoardContent(),
        val meta: BoardMeta = BoardMeta(),
        val outbox: List<OutboxEntry> = emptyList(),
        val issues: List<SyncIssue> = emptyList(),
        val values: Map<String, String> = emptyMap(),
    )

    private val stateLock = Mutex()
    private val syncLock = Mutex()
    private var state = State()
    private val loaded = CompletableDeferred<Unit>()
    private val triggers = Channel<Unit>(Channel.CONFLATED)

    private val _board = MutableStateFlow(BoardData())
    override val board: StateFlow<BoardData> = _board.asStateFlow()
    private val _status = MutableStateFlow(SyncStatus())
    override val status: StateFlow<SyncStatus> = _status.asStateFlow()

    init {
        scope.launch {
            val stored = store.load()
            stateLock.withLock {
                state = State(stored.content, stored.meta, stored.outbox.sortedBy { it.seq }, stored.issues, stored.values)
                publish()
            }
            loaded.complete(Unit)
        }
        if (syncOnChange) {
            scope.launch {
                for (trigger in triggers) sync()
            }
        }
    }

    // ---- Reading -------------------------------------------------------------------------

    private fun display(s: State): BoardContent {
        val now = isoNow()
        return s.outbox.fold(s.canonical) { content, entry -> ChangeApplier.apply(content, entry, now) }
    }

    private fun publish() {
        val s = state
        val pendingTodos = mutableSetOf<String>()
        val pendingProjects = mutableSetOf<String>()
        for (entry in s.outbox) {
            pendingTodos += entry.change.todoId
            (entry.change as? Change.Move)?.let { pendingProjects += it.projectId }
        }
        _board.value = BoardData(
            content = display(s),
            meta = s.meta,
            macContent = s.canonical,
            pendingTodoIds = pendingTodos,
            pendingCreateIds = s.outbox.mapNotNull { (it.change as? Change.Create)?.todoId }.toSet(),
            pendingProjectIds = pendingProjects,
            issues = s.issues.sortedByDescending { it.createdAtMillis },
            loaded = true,
        )
        _status.update { it.copy(pendingCount = s.outbox.size, lastFetchMillis = s.meta.fetchedAtMillis) }
    }

    private suspend fun <T> withState(block: suspend () -> T): T {
        loaded.await()
        return stateLock.withLock {
            val result = block()
            publish()
            result
        }
    }

    // ---- Changes -------------------------------------------------------------------------

    override suspend fun createTodo(projectId: String, text: String): String? {
        val clean = text.trim()
        if (clean.isEmpty()) return null
        val id = newId()
        withState {
            if (projectId !in display(state).projects) return@withState
            val mutationId = newId()
            val payload = MutationCodec.sortedObject(
                mapOf("project_stable_id" to JsonPrimitive(projectId), "text" to JsonPrimitive(clean)),
            )
            val body = MutationCodec.encode(
                MutationProposal(
                    schemaVersion = CONTRACT_SCHEMA_VERSION,
                    mutationId = mutationId,
                    deviceId = deviceId(),
                    entityId = id,
                    operation = Operation.CREATE,
                    baseRevision = 0,
                    proposedPayload = payload,
                    entityKind = EntityKind.TODO,
                ),
            )
            enqueue(OutboxEntry(nextSeq(), mutationId, Change.Create(id, projectId, clean), body, clock()))
        }
        requestSync()
        return id
    }

    override suspend fun updateTodo(todoId: String, fields: Map<String, JsonElement>): String? {
        if (fields.isEmpty()) return null
        val message = withState {
            if (todoId !in display(state).todos) return@withState "That todo is no longer on the board"
            // A text edit to a todo the Mac hasn't been sent yet goes into its create.
            val unsentCreate = state.outbox.firstOrNull {
                it.change is Change.Create && it.change.todoId == todoId && it.attempts == 0
            }
            if (unsentCreate != null && fields.keys == setOf("text")) {
                val text = (fields["text"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()
                if (text.isEmpty()) return@withState null
                val create = unsentCreate.change as Change.Create
                val proposal = MutationCodec.decodeProposal(unsentCreate.sealedBody!!).copy(
                    proposedPayload = MutationCodec.sortedObject(
                        mapOf("project_stable_id" to JsonPrimitive(create.projectId), "text" to JsonPrimitive(text)),
                    ),
                )
                replace(unsentCreate.copy(change = create.copy(text = text), sealedBody = MutationCodec.encode(proposal)))
                return@withState null
            }
            val chained = linkedMapOf<String, JsonElement>()
            for (entry in state.outbox) {
                val change = entry.change
                if (change is Change.Fields && change.todoId == todoId) chained.putAll(change.fields)
            }
            chained.putAll(fields)
            val mutationId = newId()
            val body = MutationCodec.encode(
                MutationProposal(
                    schemaVersion = CONTRACT_SCHEMA_VERSION,
                    mutationId = mutationId,
                    deviceId = deviceId(),
                    entityId = todoId,
                    operation = Operation.SCALAR_EDIT,
                    // What the person saw: the Mac's revision, or 0 for a todo it hasn't added yet.
                    baseRevision = state.canonical.todos[todoId]?.revision ?: 0,
                    proposedPayload = MutationCodec.sortedObject(chained),
                    entityKind = EntityKind.TODO,
                    deviceSequence = nextDeviceSequence(),
                ),
            )
            enqueue(OutboxEntry(nextSeq(), mutationId, Change.Fields(todoId, JsonObject(fields)), body, clock()))
            null
        }
        requestSync()
        return message
    }

    override suspend fun moveTodo(projectId: String, todoId: String, intent: DropIntent): String? {
        val message = withState {
            try {
                StructurePlanner.plan(display(state).todosOf(projectId), todoId, intent)
            } catch (error: StructurePlanException) {
                return@withState if (error.kind == StructurePlanException.Kind.NO_CHANGE) null else error.message
            }
            enqueue(OutboxEntry(nextSeq(), newId(), Change.Move(projectId, todoId, intent), null, clock()))
            null
        }
        requestSync()
        return message
    }

    override suspend fun deleteTodo(todoId: String): String? {
        val message = withState {
            val todo = display(state).todos[todoId] ?: return@withState null
            val unsentCreate = state.outbox.firstOrNull {
                it.change is Change.Create && it.change.todoId == todoId && it.attempts == 0
            }
            if (unsentCreate != null) {
                // Never reached the Mac: forget it and its unsent changes here.
                val drop = state.outbox.filter { it.change.todoId == todoId && it.attempts == 0 }.map { it.seq }
                state = state.copy(outbox = state.outbox.filter { it.seq !in drop })
                store.deleteOutbox(drop)
                return@withState null
            }
            enqueue(OutboxEntry(nextSeq(), newId(), Change.Delete(todoId, todo.projectId), null, clock()))
            null
        }
        requestSync()
        return message
    }

    override suspend fun keepMac(issueId: String) {
        withState {
            state = state.copy(issues = state.issues.filter { it.id != issueId })
            store.deleteIssue(issueId)
        }
    }

    override suspend fun retryMine(issueId: String): String? {
        val issue = withState { state.issues.firstOrNull { it.id == issueId } } ?: return null
        keepMac(issueId)
        return when (val change = issue.change) {
            is Change.Fields -> updateTodo(change.todoId, change.fields)
            is Change.Move -> moveTodo(change.projectId, change.todoId, change.intent)
            is Change.Delete -> deleteTodo(change.todoId)
            is Change.Create -> createTodo(change.projectId, change.text).let { null }
        }
    }

    override suspend fun forget() {
        syncLock.withLock {
            withState {
                store.clear()
                state = State()
            }
        }
        _status.value = SyncStatus()
    }

    private suspend fun enqueue(entry: OutboxEntry) {
        state = state.copy(outbox = state.outbox + entry)
        store.putOutbox(entry)
    }

    private suspend fun replace(entry: OutboxEntry) {
        state = state.copy(outbox = state.outbox.map { if (it.seq == entry.seq) entry else it })
        store.putOutbox(entry)
    }

    private suspend fun remove(entry: OutboxEntry) {
        state = state.copy(outbox = state.outbox.filter { it.seq != entry.seq })
        store.deleteOutbox(listOf(entry.seq))
    }

    private suspend fun addIssue(entry: OutboxEntry, kind: SyncIssue.Kind, reason: String, subject: String) {
        val projectId = when (val c = entry.change) {
            is Change.Create -> c.projectId
            is Change.Move -> c.projectId
            is Change.Delete -> c.projectId
            is Change.Fields -> state.canonical.todos[c.todoId]?.projectId ?: display(state).todos[c.todoId]?.projectId
        }
        val issue = SyncIssue(entry.mutationId, kind, reason, entry.change, subject, projectId, clock())
        state = state.copy(issues = state.issues.filter { it.id != issue.id } + issue)
        store.putIssue(issue)
    }

    private suspend fun value(key: String): String? = state.values[key]

    private suspend fun setValue(key: String, value: String) {
        state = state.copy(values = state.values + (key to value))
        store.putValue(key, value)
    }

    private suspend fun deviceId(): String = value("device_id") ?: newId().also { setValue("device_id", it) }

    private suspend fun nextDeviceSequence(): Int {
        val next = (value("device_sequence")?.toIntOrNull() ?: 0) + 1
        setValue("device_sequence", next.toString())
        return next
    }

    private suspend fun nextSeq(): Long {
        val next = maxOf(value("outbox_seq")?.toLongOrNull() ?: 0, state.outbox.maxOfOrNull { it.seq } ?: 0) + 1
        setValue("outbox_seq", next.toString())
        return next
    }

    private fun isoNow(): String = Instant.ofEpochMilli(clock()).truncatedTo(ChronoUnit.SECONDS).toString()

    // ---- Syncing -------------------------------------------------------------------------

    override fun requestSync() {
        triggers.trySend(Unit)
    }

    override suspend fun sync() {
        loaded.await()
        syncLock.withLock {
            val mac = transport() ?: return
            _status.update { it.copy(syncing = true) }
            try {
                drain(mac)
                pull(mac)
                _status.update { it.copy(connection = Connection.ONLINE, detail = null) }
            } catch (error: MacException.Refused) {
                _status.update { it.copy(connection = Connection.REFUSED, detail = error.detail) }
            } catch (error: MacException) {
                noteSendError(error)
                _status.update { it.copy(connection = Connection.UNREACHABLE, detail = error.message) }
            } catch (error: Exception) {
                // A reply that isn't what the contract says: keep everything, try again later.
                _status.update { it.copy(connection = Connection.UNREACHABLE, detail = error.message) }
            } finally {
                _status.update { it.copy(syncing = false) }
            }
        }
    }

    private suspend fun noteSendError(error: Exception) {
        withState {
            state.outbox.firstOrNull()?.let { replace(it.copy(lastError = error.message)) }
        }
    }

    private suspend fun pull(mac: MacTransport) {
        val canonicalText = mac.canonical()
        val orderText = mac.boardOrder()
        val pulled = WireFormat.parseCanonical(canonicalText)
        val meta = WireFormat.parseBoardOrder(orderText, clock())
        withState {
            state = state.copy(canonical = pulled.content, meta = meta)
            store.replaceContent(pulled.content, meta)
        }
        _status.update { it.copy(newerMac = pulled.skippedNewerSchema > 0) }
    }

    /** Sends the queue in order until it's empty or the Mac can't be reached. */
    private suspend fun drain(mac: MacTransport) {
        var pulled = false
        var stale = false
        while (true) {
            val entry = withState { state.outbox.firstOrNull() } ?: return
            var body = entry.sealedBody
            if (body == null) {
                // Planned against the Mac's list as it is now.
                if (!pulled || stale) {
                    pull(mac)
                    pulled = true
                    stale = false
                }
                body = withState { seal(entry) } ?: continue
            }
            withState { state.outbox.firstOrNull { it.seq == entry.seq }?.let { replace(it.copy(attempts = it.attempts + 1)) } }
            val result = try {
                mac.postMutation(body)
            } catch (error: MacException.Rejected) {
                withState {
                    addIssue(entry, SyncIssue.Kind.REJECTED, error.detail ?: "invalid mutation", subjectOf(entry))
                    remove(entry)
                    dropDependents(entry)
                }
                stale = true
                continue
            }
            val changedStructure = withState { handle(entry, body, result) }
            if (changedStructure) stale = true
        }
    }

    /** Builds a move's or delete's mutation from the Mac's current records; null if it no longer applies. */
    private suspend fun seal(entry: OutboxEntry): String? {
        val current = state.outbox.firstOrNull { it.seq == entry.seq } ?: return null
        val body = when (val change = current.change) {
            is Change.Move -> {
                val project = state.canonical.projects[change.projectId]
                val todos = state.canonical.todosOf(change.projectId)
                val updates = try {
                    if (project == null) null else StructurePlanner.plan(todos, change.todoId, change.intent)
                } catch (_: StructurePlanException) {
                    null
                }
                if (project == null || updates == null || StructurePlanner.contractViolation(updates, todos) != null) {
                    // Already there, or the todo or its target is gone on the Mac: nothing to send.
                    remove(current)
                    return null
                }
                val payload = MutationCodec.sortedObject(
                    mapOf(
                        "updates" to JsonArray(
                            updates.map {
                                JsonObject(
                                    mapOf(
                                        "display_order" to JsonPrimitive(it.displayOrder),
                                        "for_later" to JsonPrimitive(it.forLater),
                                        "parent_stable_id" to (it.parentStableId?.let(::JsonPrimitive) ?: JsonNull),
                                        "stable_id" to JsonPrimitive(it.stableId),
                                    ),
                                )
                            },
                        ),
                    ),
                )
                MutationCodec.encode(
                    MutationProposal(
                        schemaVersion = CONTRACT_SCHEMA_VERSION,
                        mutationId = current.mutationId,
                        deviceId = deviceId(),
                        entityId = change.projectId,
                        operation = Operation.STRUCTURE_EDIT,
                        baseRevision = project.revision,
                        baseStructureRevision = project.structureRevision,
                        proposedPayload = payload,
                        entityKind = EntityKind.PROJECT,
                    ),
                )
            }
            is Change.Delete -> {
                val todo = state.canonical.todos[change.todoId]
                if (todo == null) {
                    remove(current)
                    return null
                }
                MutationCodec.encode(
                    MutationProposal(
                        schemaVersion = CONTRACT_SCHEMA_VERSION,
                        mutationId = current.mutationId,
                        deviceId = deviceId(),
                        entityId = change.todoId,
                        operation = Operation.DELETE,
                        baseRevision = todo.revision,
                        entityKind = EntityKind.TODO,
                    ),
                )
            }
            else -> return current.sealedBody
        }
        replace(current.copy(sealedBody = body))
        return body
    }

    /** Records the Mac's answer. Returns whether the Mac's lists changed (so the next move re-plans). */
    private suspend fun handle(entry: OutboxEntry, body: String, result: MutationResult): Boolean {
        val change = entry.change
        val structural = change !is Change.Fields
        when (result.outcome) {
            Outcome.ACCEPT, Outcome.IDEMPOTENT -> {
                if (result.reason != "superseded") commit(entry, body, result)
                remove(entry)
                return structural
            }
            Outcome.CONFLICT -> {
                val retryable = change is Change.Move && !entry.autoRetried &&
                    result.reason in setOf("stale_revision", "stale_structure_revision")
                if (retryable) {
                    // The list changed on the Mac just before the move arrived: plan it again, once.
                    replace(entry.copy(mutationId = newId(), sealedBody = null, autoRetried = true))
                } else {
                    addIssue(entry, SyncIssue.Kind.CONFLICT, result.reason, subjectOf(entry))
                    remove(entry)
                    if (change is Change.Create) dropDependents(entry)
                }
                return true
            }
            Outcome.QUARANTINE -> {
                addIssue(entry, SyncIssue.Kind.QUARANTINE, result.reason, subjectOf(entry))
                remove(entry)
                if (change is Change.Create) dropDependents(entry)
                return true
            }
        }
    }

    /** After a create the Mac refused, the todo's later changes can't apply either. */
    private suspend fun dropDependents(entry: OutboxEntry) {
        if (entry.change !is Change.Create) return
        val id = entry.change.todoId
        val drop = state.outbox.filter { it.change.todoId == id }.map { it.seq }
        state = state.copy(outbox = state.outbox.filter { it.seq !in drop })
        store.deleteOutbox(drop)
    }

    private fun subjectOf(entry: OutboxEntry): String {
        val id = entry.change.todoId
        return display(state).todos[id]?.text ?: state.canonical.todos[id]?.text
            ?: (entry.change as? Change.Create)?.text ?: "a todo"
    }

    /** Puts an accepted change into the Mac's records here, until the next pull confirms it. */
    private suspend fun commit(entry: OutboxEntry, body: String, result: MutationResult) {
        val before = state.canonical
        val now = isoNow()
        var after = when (val change = entry.change) {
            is Change.Fields -> {
                // The fields the Mac applied: this edit and the earlier ones it carried.
                val proposed = runCatching {
                    MutationCodec.json.parseToJsonElement(
                        MutationCodec.json.parseToJsonElement(body).jsonObject["proposed_payload"]!!.jsonPrimitive.content,
                    ).jsonObject
                }.getOrDefault(change.fields)
                ChangeApplier.apply(before, change.copy(fields = proposed), body, now)
            }
            else -> ChangeApplier.apply(before, change, body, now)
        }
        when (val change = entry.change) {
            is Change.Create, is Change.Fields -> after.todos[change.todoId]?.let { todo ->
                after = after.withTodo(todo.copy(revision = result.canonicalRevision ?: todo.revision))
            }
            is Change.Move -> after.projects[change.projectId]?.let { project ->
                after = after.withProject(
                    project.copy(
                        revision = result.canonicalRevision ?: project.revision,
                        structureRevision = result.canonicalStructureRevision ?: project.structureRevision,
                    ),
                )
            }
            is Change.Delete -> Unit
        }
        state = state.copy(canonical = after)
        val changedTodos = after.todos.values.filter { before.todos[it.id] != it }
        val changedProjects = after.projects.values.filter { before.projects[it.id] != it }
        val deleted = before.todos.keys - after.todos.keys
        store.upsert(changedProjects, changedTodos, deleted)
    }
}
