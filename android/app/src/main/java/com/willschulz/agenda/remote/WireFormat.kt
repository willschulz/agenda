package com.willschulz.agenda.remote

import com.willschulz.agenda.contract.CONTRACT_SCHEMA_VERSION
import com.willschulz.agenda.contract.MutationCodec
import com.willschulz.agenda.model.BoardContent
import com.willschulz.agenda.model.BoardMeta
import com.willschulz.agenda.model.Note
import com.willschulz.agenda.model.ProjectRecord
import com.willschulz.agenda.model.RowDefinition
import com.willschulz.agenda.model.TodoRecord
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject

/** What `GET /api/remote/hello` says about the Mac this phone reached. */
data class MacHello(
    val ok: Boolean,
    val mac: String,
    val agendaVersion: String?,
    val syncSchema: Int,
    val device: String?,
)

/** A pulled board: the records the phone can show, and what it had to skip. */
data class CanonicalPull(
    val content: BoardContent,
    /** Records written by a newer Agenda than this app understands. */
    val skippedNewerSchema: Int,
)

/**
 * Reads the Mac's JSON. Lenient about what it doesn't know (older and newer
 * Macs add optional fields), strict about identities and revisions.
 */
object WireFormat {
    private val json = MutationCodec.json

    fun parseHello(text: String): MacHello {
        val o = json.parseToJsonElement(text).jsonObject
        return MacHello(
            ok = o.bool("ok") ?: false,
            mac = o.str("mac") ?: "your Mac",
            agendaVersion = o.str("agenda_version"),
            syncSchema = o.int("sync_schema") ?: 0,
            device = o.str("device"),
        )
    }

    fun parseCanonical(text: String): CanonicalPull {
        val root = json.parseToJsonElement(text).jsonObject
        val records = root["records"] as? JsonArray ?: JsonArray(emptyList())
        val projects = linkedMapOf<String, ProjectRecord>()
        val todos = linkedMapOf<String, TodoRecord>()
        var skipped = 0
        for (element in records) {
            val record = element as? JsonObject ?: continue
            if ((record.int("schema_version") ?: 0) > CONTRACT_SCHEMA_VERSION) {
                skipped++
                continue
            }
            if (record.bool("deleted") == true) continue
            val id = record.str("stable_id") ?: continue
            val payload = record.str("payload_json")
                ?.let { json.parseToJsonElement(it) as? JsonObject } ?: continue
            val revision = record.int("revision") ?: 0
            when (record.str("entity_kind")) {
                "project" -> projects[id] = ProjectRecord(
                    id = id,
                    name = payload.str("name") ?: "",
                    category = payload.str("category") ?: "top_of_mind",
                    displayOrder = payload.int("display_order") ?: 0,
                    archived = payload.bool("archived") ?: false,
                    northstars = (payload["northstars"] as? JsonArray)
                        ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull } ?: emptyList(),
                    notes = notes(payload["notes"]),
                    revision = revision,
                    structureRevision = record.int("structure_revision")
                        ?: payload.int("structure_revision") ?: 0,
                )
                "todo" -> {
                    val projectId = payload.str("project_stable_id") ?: continue
                    todos[id] = TodoRecord(
                        id = id,
                        projectId = projectId,
                        parentId = payload.str("parent_stable_id"),
                        text = payload.str("text") ?: "",
                        number = payload.int("number"),
                        isBlocker = payload.bool("is_blocker") ?: false,
                        forLater = payload.bool("for_later") ?: payload.bool("is_followup") ?: false,
                        inProgress = payload.bool("in_progress") ?: false,
                        flagged = payload.bool("flagged") ?: false,
                        awaitingReview = payload.bool("awaiting_review") ?: false,
                        owner = payload.str("owner") ?: "",
                        brief = payload.str("brief") ?: "",
                        displayOrder = payload.int("display_order") ?: 0,
                        completed = payload.bool("completed") ?: false,
                        completedAt = payload.str("completed_at"),
                        notes = notes(payload["notes"]),
                        effort = payload.int("effort"),
                        deadline = payload.str("deadline"),
                        createdAt = payload.str("created_at"),
                        revision = revision,
                    )
                }
            }
        }
        // A todo whose project didn't come (archived away, or skipped) can't be shown.
        val shown = todos.filterValues { it.projectId in projects }
        return CanonicalPull(BoardContent(projects, shown), skipped)
    }

    fun parseBoardOrder(text: String, fetchedAtMillis: Long): BoardMeta {
        val o = json.parseToJsonElement(text).jsonObject
        val rows = (o["rows"] as? JsonObject)?.mapValues { (_, value) ->
            (value as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull } ?: emptyList()
        } ?: emptyMap()
        val definitions = (o["row_definitions"] as? JsonArray)?.mapNotNull {
            val row = it as? JsonObject ?: return@mapNotNull null
            val key = row.str("key") ?: return@mapNotNull null
            RowDefinition(key, row.str("label") ?: key)
        }
        val settings = o["settings"] as? JsonObject
        val retire = (settings?.get("retire_hours") as? JsonPrimitive)?.let { it.intOrNull ?: it.doubleOrNull?.toInt() }
        return BoardMeta(
            rows = rows,
            rowDefinitions = definitions,
            pointsEnabled = o.bool("points_enabled") ?: true,
            runningTodoIds = o.strings("running_todo_ids"),
            touchedTodoIds = o.strings("touched_todo_ids"),
            todoNumbers = (o["todo_numbers"] as? JsonObject)?.mapNotNull { (k, v) ->
                (v as? JsonPrimitive)?.intOrNull?.let { k to it }
            }?.toMap() ?: emptyMap(),
            retireHours = retire ?: 24,
            chainedScalarEdits = o.bool("chained_scalar_edits") ?: false,
            fetchedAtMillis = fetchedAtMillis,
        )
    }

    /** The Mac's `detail` for a refused request, if it sent one. */
    fun detail(text: String?): String? = runCatching {
        val o = json.parseToJsonElement(text ?: return null).jsonObject
        when (val d = o["detail"]) {
            is JsonPrimitive -> d.contentOrNull
            is JsonObject -> d.str("reason")
            else -> null
        }
    }.getOrNull()

    private fun notes(element: JsonElement?): List<Note> = (element as? JsonArray)?.mapNotNull { item ->
        when (item) {
            is JsonObject -> item.str("text")?.let { Note(it, item.str("ts"), item.str("author")) }
            is JsonPrimitive -> item.contentOrNull?.let { Note(it) }
            else -> null
        }
    } ?: emptyList()

    private fun JsonObject.str(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.contentOrNull

    private fun JsonObject.int(key: String): Int? =
        (this[key] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.intOrNull

    private fun JsonObject.bool(key: String): Boolean? =
        (this[key] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.let { it.booleanOrNull ?: it.intOrNull?.let { n -> n != 0 } }

    private fun JsonObject.strings(key: String): Set<String> =
        (this[key] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }?.toSet() ?: emptySet()
}
