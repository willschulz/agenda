package com.willschulz.agenda.data

import com.willschulz.agenda.contract.MutationCodec
import com.willschulz.agenda.model.BoardContent
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.model.StructurePlanException
import com.willschulz.agenda.model.StructurePlanner
import com.willschulz.agenda.model.StructureUpdate
import com.willschulz.agenda.model.TodoRecord
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** One change the person made on the phone, waiting in the outbox until the Mac answers. */
@Serializable
sealed class Change {
    abstract val todoId: String

    /** A new top-level todo at the top of the project's main list. */
    @Serializable @SerialName("create")
    data class Create(override val todoId: String, val projectId: String, val text: String) : Change()

    /** Some of a todo's scalar fields (text, statuses, effort, deadline, owner), as the Mac names them. */
    @Serializable @SerialName("fields")
    data class Fields(override val todoId: String, val fields: JsonObject) : Change()

    /** A move inside one project. Planned against the Mac's list when it is sent. */
    @Serializable @SerialName("move")
    data class Move(val projectId: String, override val todoId: String, val intent: DropIntent) : Change()

    /** Deleting a todo and its sub-items (the Mac keeps a recoverable copy). */
    @Serializable @SerialName("delete")
    data class Delete(override val todoId: String, val projectId: String) : Change()
}

/**
 * A queued change. [sealedBody] is the exact mutation JSON once it exists:
 * creates and field edits are sealed when they're made (their base revision is
 * what the person saw), moves and deletes just before their first send (they
 * are planned against the Mac's list as it is then). Once sealed, the same
 * bytes go out on every retry.
 */
@Serializable
data class OutboxEntry(
    val seq: Long,
    val mutationId: String,
    val change: Change,
    val sealedBody: String? = null,
    val createdAtMillis: Long,
    /** Sends started; >0 means the Mac may already have it. */
    val attempts: Int = 0,
    val lastError: String? = null,
    /** A move the Mac refused because its list had just changed is re-planned once, automatically. */
    val autoRetried: Boolean = false,
)

/** A change the Mac didn't take, for the person to decide on (iPhone: AgendaTodoConflict). */
@Serializable
data class SyncIssue(
    val id: String,
    val kind: Kind,
    val reason: String,
    val change: Change,
    /** The todo's text when the change was made, so the issue still reads well if it's gone. */
    val subject: String,
    val projectId: String?,
    val createdAtMillis: Long,
) {
    enum class Kind { CONFLICT, QUARANTINE, REJECTED }

    val isDelete: Boolean get() = change is Change.Delete
    val isMove: Boolean get() = change is Change.Move

    private val what: String
        get() = "${if (isDelete) "Delete" else if (isMove) "Move" else "Edit"} “${short(subject)}”"

    /** One line on what happened, in the iPhone's words. */
    val summary: String
        get() = when (kind) {
            Kind.QUARANTINE -> "$what not made: your Mac runs a different version of Agenda"
            Kind.REJECTED -> "$what not made: your Mac couldn’t read it"
            Kind.CONFLICT -> when (reason) {
                "stale_structure_revision" -> "$what not made: this list changed on your Mac first"
                "stale_revision" -> if (isMove) "$what not made: this list changed on your Mac first"
                else "$what not made: this todo changed on your Mac first"
                "invalid_payload" -> if (isMove) "$what not made: your Mac couldn’t fit it into this list"
                else "$what not made: your Mac couldn’t apply it"
                "entity_deleted", "entity_missing", "delete_target_missing" ->
                    "$what not made: the todo was deleted on your Mac"
                else -> "$what not made: your Mac couldn’t apply it"
            }
        }

    /** What the two choices do. */
    val nextStep: String
        get() = when {
            kind != Kind.CONFLICT -> "Dismiss removes this message. Updating Agenda on your Mac or this phone may fix it."
            isDelete -> "Keep Mac keeps the todo. Retry Mine asks your Mac to delete it again."
            isMove -> "Keep Mac leaves the list as your Mac has it. Retry Mine makes your move again, fitted into the list as it is now."
            else -> "Keep Mac keeps your Mac’s version. Retry Mine sends your change again on top of it."
        }

    val canRetry: Boolean get() = kind == Kind.CONFLICT && reason !in setOf("entity_deleted", "entity_missing", "delete_target_missing")

    private fun short(text: String) = if (text.length > 40) text.take(39).trimEnd() + "…" else text
}

/** Applies changes to board records: for showing pending changes, and for recording accepted ones. */
object ChangeApplier {
    fun apply(content: BoardContent, entry: OutboxEntry, nowIso: String): BoardContent =
        apply(content, entry.change, entry.sealedBody, nowIso)

    fun apply(content: BoardContent, change: Change, sealedBody: String?, nowIso: String): BoardContent = when (change) {
        is Change.Create -> {
            if (change.todoId in content.todos || change.projectId !in content.projects) content
            else {
                // As the Mac does: above the first open root of the main list.
                val top = content.todosOf(change.projectId)
                    .filter { it.parentId == null && !it.forLater }
                    .minOfOrNull { it.displayOrder } ?: 10
                content.withTodo(
                    TodoRecord(
                        id = change.todoId,
                        projectId = change.projectId,
                        text = change.text.trim(),
                        displayOrder = top - 10,
                        createdAt = nowIso,
                    ),
                )
            }
        }
        is Change.Fields -> content.todos[change.todoId]?.let { content.withTodo(withFields(it, change.fields, nowIso)) }
            ?: content
        is Change.Move -> {
            val updates = sealedBody?.let(::sealedStructureUpdates) ?: try {
                StructurePlanner.plan(content.todosOf(change.projectId), change.todoId, change.intent)
            } catch (_: StructurePlanException) {
                emptyList()
            }
            if (updates.isEmpty()) content
            else {
                val projectTodos = content.todosOf(change.projectId).associateBy { it.id }
                content.copy(todos = content.todos + StructurePlanner.apply(projectTodos, updates))
            }
        }
        is Change.Delete -> content.withoutTodos(content.subtreeIds(change.todoId))
    }

    /** The Mac's scalar-edit rules (sync_recovery._apply_accepted), on a record. */
    fun withFields(todo: TodoRecord, fields: JsonObject, nowIso: String): TodoRecord {
        var t = todo
        fun bool(key: String) = (fields[key] as? JsonPrimitive)?.booleanOrNull
        (fields["text"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }?.let { t = t.copy(text = it) }
        bool("in_progress")?.let { t = t.copy(inProgress = it) }
        bool("flagged")?.let { t = t.copy(flagged = it) }
        bool("awaiting_review")?.let { t = t.copy(awaitingReview = it) }
        bool("is_blocker")?.let { t = t.copy(isBlocker = it) }
        bool("for_later")?.let { t = t.copy(forLater = it) }
        if ("effort" in fields) t = t.copy(effort = (fields["effort"] as? JsonPrimitive)?.intOrNull)
        if ("deadline" in fields) {
            t = t.copy(deadline = (fields["deadline"] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.contentOrNull)
        }
        (fields["owner"] as? JsonPrimitive)?.contentOrNull?.let { t = t.copy(owner = it.trim()) }
        bool("completed")?.let { completed ->
            t = if (completed) {
                t.copy(
                    completed = true,
                    completedAt = if (todo.completed) todo.completedAt ?: nowIso else nowIso,
                    inProgress = false,
                    flagged = false,
                    awaitingReview = false,
                )
            } else {
                t.copy(completed = false, completedAt = null)
            }
        }
        return t
    }

    fun sealedStructureUpdates(body: String): List<StructureUpdate>? = runCatching {
        val proposal = MutationCodec.json.parseToJsonElement(body).jsonObject
        val payload = proposal["proposed_payload"]?.jsonPrimitive?.contentOrNull ?: return null
        val updates = MutationCodec.json.parseToJsonElement(payload).jsonObject["updates"]!!.jsonArray
        MutationCodec.json.decodeFromJsonElement(ListSerializer(StructureUpdate.serializer()), updates)
    }.getOrNull()
}
