package com.willschulz.agenda.contract

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * The exact JSON the Mac's `POST /api/sync/mutations` takes
 * (main.SyncMutationApply → sync_recovery.proposal_from_dict), and its reply.
 *
 * Absent optional fields are left out, as Swift's Codable does; the
 * fingerprint skips them either way. A proposal is encoded once, when it is
 * sealed, and the same bytes are sent on every retry, so a replay is always
 * recognised as the same mutation.
 */
object MutationCodec {
    val json = Json { ignoreUnknownKeys = true; explicitNulls = false }

    fun encode(mutation: MutationProposal): String {
        val fields = linkedMapOf<String, JsonElement>(
            "schema_version" to JsonPrimitive(mutation.schemaVersion),
            "mutation_id" to JsonPrimitive(mutation.mutationId),
            "device_id" to JsonPrimitive(mutation.deviceId),
            "entity_id" to JsonPrimitive(mutation.entityId),
            "operation" to JsonPrimitive(mutation.operation.wire),
            "base_revision" to JsonPrimitive(mutation.baseRevision),
        )
        mutation.entityKind?.let { fields["entity_kind"] = JsonPrimitive(it.wire) }
        mutation.baseStructureRevision?.let { fields["base_structure_revision"] = JsonPrimitive(it) }
        mutation.noteId?.let { fields["note_id"] = JsonPrimitive(it) }
        mutation.notePayload?.let { fields["note_payload"] = JsonPrimitive(it) }
        mutation.proposedPayload?.let { fields["proposed_payload"] = JsonPrimitive(it) }
        mutation.deviceSequence?.let { fields["device_sequence"] = JsonPrimitive(it) }
        return json.encodeToString(JsonElement.serializer(), JsonObject(fields))
    }

    fun decodeProposal(text: String): MutationProposal = proposalFrom(json.parseToJsonElement(text).jsonObject)

    fun proposalFrom(o: JsonObject): MutationProposal = MutationProposal(
        schemaVersion = o.int("schema_version")!!,
        mutationId = o.string("mutation_id")!!,
        deviceId = o.string("device_id")!!,
        entityId = o.string("entity_id")!!,
        operation = Operation.fromWire(o.string("operation")!!),
        baseRevision = o.int("base_revision")!!,
        baseStructureRevision = o.int("base_structure_revision"),
        noteId = o.string("note_id"),
        notePayload = o.string("note_payload"),
        proposedPayload = o.string("proposed_payload"),
        entityKind = o.string("entity_kind")?.let(EntityKind::fromWire),
        deviceSequence = o.int("device_sequence"),
    )

    fun decodeResult(text: String): MutationResult = resultFrom(json.parseToJsonElement(text).jsonObject)

    fun resultFrom(o: JsonObject): MutationResult = MutationResult(
        schemaVersion = o.int("schema_version") ?: CONTRACT_SCHEMA_VERSION,
        mutationId = o.string("mutation_id")!!,
        mutationFingerprint = o.string("mutation_fingerprint") ?: "",
        deviceId = o.string("device_id") ?: "",
        entityId = o.string("entity_id") ?: "",
        outcome = Outcome.fromWire(o.string("outcome")!!),
        reason = o.string("reason") ?: "",
        canonicalRevision = o.int("canonical_revision"),
        canonicalStructureRevision = o.int("canonical_structure_revision"),
    )

    fun encodeResult(result: MutationResult): String = json.encodeToString(
        JsonElement.serializer(),
        JsonObject(
            mapOf(
                "schema_version" to JsonPrimitive(result.schemaVersion),
                "mutation_id" to JsonPrimitive(result.mutationId),
                "mutation_fingerprint" to JsonPrimitive(result.mutationFingerprint),
                "device_id" to JsonPrimitive(result.deviceId),
                "entity_id" to JsonPrimitive(result.entityId),
                "outcome" to JsonPrimitive(result.outcome.wire),
                "reason" to JsonPrimitive(result.reason),
                "canonical_revision" to (result.canonicalRevision?.let(::JsonPrimitive) ?: JsonNull),
                "canonical_structure_revision" to
                    (result.canonicalStructureRevision?.let(::JsonPrimitive) ?: JsonNull),
            ),
        ),
    )

    /** A JSON object with its keys sorted, compact: how payloads are written (as Swift's .sortedKeys). */
    fun sortedObject(fields: Map<String, JsonElement>): String =
        json.encodeToString(JsonElement.serializer(), sortDeep(JsonObject(fields)))

    private fun sortDeep(element: JsonElement): JsonElement = when (element) {
        is JsonObject -> JsonObject(element.toSortedMap().mapValues { sortDeep(it.value) })
        is kotlinx.serialization.json.JsonArray -> kotlinx.serialization.json.JsonArray(element.map(::sortDeep))
        else -> element
    }

    private fun JsonObject.string(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.contentOrNull

    private fun JsonObject.int(key: String): Int? =
        (this[key] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.jsonPrimitive?.intOrNull
}
