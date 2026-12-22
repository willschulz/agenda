package com.willschulz.agenda

import com.willschulz.agenda.contract.CanonicalState
import com.willschulz.agenda.contract.ContractDecision
import com.willschulz.agenda.contract.EntityKind
import com.willschulz.agenda.contract.MutationCodec
import com.willschulz.agenda.contract.MutationProposal
import com.willschulz.agenda.contract.MutationResult
import com.willschulz.agenda.contract.Operation
import com.willschulz.agenda.contract.Outcome
import com.willschulz.agenda.contract.StaleGap
import com.willschulz.agenda.contract.SyncContract
import com.willschulz.agenda.model.StructurePlanner
import com.willschulz.agenda.model.StructureUpdate
import com.willschulz.agenda.model.TodoRecord
import com.willschulz.agenda.remote.WireFormat
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy

/**
 * A stand-in Mac for the tests: serves canonical-v2 and board-order recorded
 * from a real dev server's starter board (fixtures/), and answers mutations
 * the way sync_recovery.apply_mutation does: the shared contract decides, an
 * accepted change is applied, every answer is stored by mutation ID so a
 * replay gets the same one, and stale field edits are chained per device
 * sequence (stale_gap).
 */
class FakeMac(val token: String = "test-token-0123456789abcdef") {
    private class Record(
        val kind: String,
        var revision: Int,
        var structureRevision: Int,
        var payload: MutableMap<String, JsonElement>,
    )

    private val records = linkedMapOf<String, Record>()
    private val fieldLog = mutableMapOf<Pair<String, Int>, Set<String>>()
    private val stored = mutableMapOf<String, Pair<String, String>>() // mutation id → fingerprint, result json
    private val accepted = mutableListOf<MutationProposal>()
    private var boardOrder: String

    /** Every mutation body the phone posted, in order. */
    val posted = mutableListOf<String>()
    /** While true, nothing answers (the Mac is asleep). */
    @Volatile var offline = false
    /** Answer the next mutation, then drop the connection before the phone reads it. */
    @Volatile var dropNextReply = false
    /** Refuse everything with this status (403: unpaired or revoked). */
    @Volatile var refuseWith: Int? = null
    /** Quarantine every mutation (a Mac on another schema). */
    @Volatile var quarantineAll = false

    val server = MockWebServer()

    init {
        val canonical = WireFormat.javaClass.classLoader!!.getResource("fixtures/starter_canonical_v2.json")!!.readText()
        boardOrder = WireFormat.javaClass.classLoader!!.getResource("fixtures/starter_board_order.json")!!.readText()
        val root = MutationCodec.json.parseToJsonElement(canonical).jsonObject
        for (element in root["records"]!!.jsonArray) {
            val r = element.jsonObject
            records[r["stable_id"]!!.jsonPrimitive.content] = Record(
                kind = r["entity_kind"]!!.jsonPrimitive.content,
                revision = r["revision"]!!.jsonPrimitive.int,
                structureRevision = (r["structure_revision"] as? JsonPrimitive)?.int ?: 0,
                payload = MutationCodec.json.parseToJsonElement(r["payload_json"]!!.jsonPrimitive.content).jsonObject.toMutableMap(),
            )
        }
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = handle(request)
        }
        server.start()
    }

    val url: String get() = server.url("/").toString().trimEnd('/')

    fun shutdown() = server.shutdown()

    // ---- What the tests look at --------------------------------------------------------

    fun todo(id: String): Map<String, JsonElement>? = records[id]?.takeIf { it.kind == "todo" }?.payload
    fun revision(id: String): Int? = records[id]?.revision
    fun structureRevision(id: String): Int? = records[id]?.structureRevision
    fun todoIdByText(text: String): String = records.entries.first { it.value.payload["text"]?.jsonPrimitive?.contentOrNull == text }.key
    fun projectIdByName(name: String): String = records.entries.first { it.value.payload["name"]?.jsonPrimitive?.contentOrNull == name }.key
    fun postedProposals(): List<MutationProposal> = posted.map(MutationCodec::decodeProposal)

    /** Someone edits a todo on the Mac (a new revision, with the fields it changed logged). */
    fun editOnMac(todoId: String, vararg fields: Pair<String, JsonElement>) = synchronized(this) {
        val record = records.getValue(todoId)
        record.revision += 1
        fields.forEach { (k, v) -> record.payload[k] = v }
        fieldLog[todoId to record.revision] = fields.map { it.first }.toSet()
    }

    // ---- The HTTP side -----------------------------------------------------------------

    private fun handle(request: RecordedRequest): MockResponse = synchronized(this) {
        if (offline) return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AT_START)
        refuseWith?.let { return MockResponse().setResponseCode(it).setBody("""{"detail":"not paired"}""") }
        if (request.getHeader("Authorization") != "Bearer $token") {
            return MockResponse().setResponseCode(403).setBody("""{"detail":"not paired"}""")
        }
        when (request.method to request.path) {
            "GET" to "/api/remote/hello" -> ok("""{"ok":true,"mac":"Test Mac","agenda_version":"test","sync_schema":2,"device":"Pixel"}""")
            "GET" to "/api/sync/canonical-v2" -> ok(canonicalJson())
            "GET" to "/api/sync/board-order" -> ok(boardOrder)
            "POST" to "/api/sync/mutations" -> {
                val body = request.body.readUtf8()
                posted += body
                val result = apply(MutationCodec.decodeProposal(body))
                if (dropNextReply) {
                    dropNextReply = false
                    MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
                } else {
                    ok(result)
                }
            }
            else -> MockResponse().setResponseCode(404).setBody("""{"detail":"Not Found"}""")
        }
    }

    private fun ok(body: String) = MockResponse().setResponseCode(200).setHeader("Content-Type", "application/json").setBody(body)

    private fun canonicalJson(): String {
        val out = records.map { (id, r) ->
            JsonObject(
                buildMap {
                    put("schema_version", JsonPrimitive(2))
                    put("entity_kind", JsonPrimitive(r.kind))
                    put("stable_id", JsonPrimitive(id))
                    put("revision", JsonPrimitive(r.revision))
                    if (r.kind == "project") put("structure_revision", JsonPrimitive(r.structureRevision))
                    put("deleted", JsonPrimitive(false))
                    put("payload_json", JsonPrimitive(MutationCodec.sortedObject(r.payload)))
                },
            )
        }
        return MutationCodec.sortedObject(mapOf("schema_version" to JsonPrimitive(2), "records" to JsonArray(out)))
    }

    // ---- The Mac's rules -----------------------------------------------------------------

    private fun apply(m: MutationProposal): String {
        val fingerprint = SyncContract.fingerprint(m)
        stored[m.mutationId]?.let { (fp, result) ->
            if (fp == fingerprint) return result
            return result(m, fingerprint, ContractDecision(Outcome.CONFLICT, "mutation_id_reuse"))
        }
        if (quarantineAll) return remember(m, fingerprint, ContractDecision(Outcome.QUARANTINE, "newer_mutation_schema"))
        val record = records[m.entityId]
        val canonical = if (record == null) CanonicalState(2, -1, exists = false)
        else CanonicalState(2, record.revision, record.structureRevision)
        var decision = SyncContract.evaluate(canonical, m, staleGap = staleGap(m, record))
        if (decision.outcome == Outcome.ACCEPT) decision = applyAccepted(m, decision)
        if (decision.outcome == Outcome.ACCEPT) accepted += m
        return remember(m, fingerprint, decision)
    }

    private fun remember(m: MutationProposal, fingerprint: String, decision: ContractDecision): String {
        val result = result(m, fingerprint, decision)
        stored[m.mutationId] = fingerprint to result
        return result
    }

    private fun result(m: MutationProposal, fingerprint: String, d: ContractDecision) = MutationCodec.encodeResult(
        MutationResult(2, m.mutationId, fingerprint, m.deviceId, m.entityId, d.outcome, d.reason, d.nextRevision, d.nextStructureRevision),
    )

    private fun staleGap(m: MutationProposal, record: Record?): StaleGap {
        if (record == null || m.operation != Operation.SCALAR_EDIT || m.baseRevision >= record.revision) return StaleGap.NONE
        val proposed = MutationCodec.json.parseToJsonElement(m.proposedPayload ?: "{}").jsonObject
        val changing = proposed.filter { (k, v) -> record.payload[k] != v }.keys
        val own = mutableSetOf<Int>()
        if (m.deviceSequence != null) {
            for ((mine, revision) in acceptedRevisions) {
                if (mine.deviceId != m.deviceId || mine.entityId != m.entityId || mine.operation != Operation.SCALAR_EDIT) continue
                val seq = mine.deviceSequence ?: continue
                if (seq > m.deviceSequence) return StaleGap.SUPERSEDED
                if (seq < m.deviceSequence) own += revision
            }
        }
        for (revision in (m.baseRevision + 1)..record.revision) {
            if (revision in own) continue
            val fields = fieldLog[m.entityId to revision] ?: return StaleGap.NONE
            if (fields.any { it in changing }) return StaleGap.NONE
        }
        return StaleGap.CLEAR
    }

    private val acceptedRevisions = mutableListOf<Pair<MutationProposal, Int>>()

    private fun conflict(d: ContractDecision, reason: String) =
        ContractDecision(Outcome.CONFLICT, reason, d.nextRevision?.minus(1), d.nextStructureRevision)

    private fun applyAccepted(m: MutationProposal, d: ContractDecision): ContractDecision {
        val payload = m.proposedPayload?.let { MutationCodec.json.parseToJsonElement(it).jsonObject }
        when (m.operation) {
            Operation.CREATE -> {
                if (payload == null || payload.keys != setOf("project_stable_id", "text")) return conflict(d, "invalid_payload")
                val projectId = payload["project_stable_id"]!!.jsonPrimitive.content
                val project = records[projectId] ?: return conflict(d, "invalid_payload")
                val top = todos(projectId).filter { it.parentId == null && !it.forLater }.minOfOrNull { it.displayOrder } ?: 10
                records[m.entityId] = Record(
                    "todo", 0, 0,
                    mutableMapOf(
                        "stable_id" to JsonPrimitive(m.entityId), "project_stable_id" to JsonPrimitive(projectId),
                        "parent_stable_id" to JsonNull, "text" to payload["text"]!!, "display_order" to JsonPrimitive(top - 10),
                        "completed" to JsonPrimitive(false), "for_later" to JsonPrimitive(false), "notes" to JsonArray(emptyList()),
                    ),
                )
                project.revision += 1
                project.structureRevision += 1
            }
            Operation.SCALAR_EDIT -> {
                val record = records.getValue(m.entityId)
                if (m.entityKind != EntityKind.TODO || payload.isNullOrEmpty()) return conflict(d, "invalid_payload")
                payload.forEach { (k, v) -> record.payload[k] = v }
                if ((payload["completed"] as? JsonPrimitive)?.booleanOrNull == true) {
                    listOf("in_progress", "flagged", "awaiting_review").forEach { record.payload[it] = JsonPrimitive(false) }
                }
                record.revision = d.nextRevision!!
                fieldLog[m.entityId to record.revision] = payload.keys
                acceptedRevisions += m to record.revision
            }
            Operation.STRUCTURE_EDIT -> {
                val updates = MutationCodec.json.decodeFromJsonElement(
                    ListSerializer(StructureUpdate.serializer()), payload!!["updates"]!!.jsonArray,
                )
                payload["updates"]!!.jsonArray.forEach {
                    if (it.jsonObject.keys != setOf("stable_id", "parent_stable_id", "display_order", "for_later")) {
                        return ContractDecision(Outcome.CONFLICT, "invalid_payload", d.nextRevision!! - 1, d.nextStructureRevision!! - 1)
                    }
                }
                val todos = todos(m.entityId)
                if (StructurePlanner.contractViolation(updates, todos) != null) {
                    return ContractDecision(Outcome.CONFLICT, "invalid_payload", d.nextRevision!! - 1, d.nextStructureRevision!! - 1)
                }
                updates.forEach { u ->
                    val r = records.getValue(u.stableId)
                    r.payload["parent_stable_id"] = u.parentStableId?.let(::JsonPrimitive) ?: JsonNull
                    r.payload["display_order"] = JsonPrimitive(u.displayOrder)
                    r.payload["for_later"] = JsonPrimitive(u.forLater)
                }
                val project = records.getValue(m.entityId)
                project.revision = d.nextRevision!!
                project.structureRevision = d.nextStructureRevision!!
            }
            Operation.DELETE -> {
                val record = records[m.entityId] ?: return conflict(d, "delete_target_missing")
                val projectId = record.payload["project_stable_id"]!!.jsonPrimitive.content
                val doomed = mutableSetOf(m.entityId)
                var grew = true
                while (grew) {
                    grew = false
                    todos(projectId).forEach { if (it.parentId in doomed && doomed.add(it.id)) grew = true }
                }
                doomed.forEach { records.remove(it) }
                records[projectId]?.let { it.revision += 1; it.structureRevision += 1 }
            }
            else -> return conflict(d, "runtime_operation_not_enabled")
        }
        return d
    }

    private fun todos(projectId: String): List<TodoRecord> = records.filter {
        it.value.kind == "todo" && it.value.payload["project_stable_id"]?.jsonPrimitive?.contentOrNull == projectId
    }.map { (id, r) ->
        TodoRecord(
            id = id,
            projectId = projectId,
            parentId = (r.payload["parent_stable_id"] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.contentOrNull,
            text = r.payload["text"]?.jsonPrimitive?.contentOrNull ?: "",
            displayOrder = r.payload["display_order"]?.jsonPrimitive?.int ?: 0,
            completed = (r.payload["completed"] as? JsonPrimitive)?.booleanOrNull ?: false,
            forLater = (r.payload["for_later"] as? JsonPrimitive)?.booleanOrNull ?: false,
            revision = r.revision,
        )
    }
}
