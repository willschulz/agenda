package com.willschulz.agenda

import com.willschulz.agenda.contract.CanonicalState
import com.willschulz.agenda.contract.ContractDecision
import com.willschulz.agenda.contract.EntityKind
import com.willschulz.agenda.contract.MutationCodec
import com.willschulz.agenda.contract.Outcome
import com.willschulz.agenda.contract.PriorMutation
import com.willschulz.agenda.contract.StaleGap
import com.willschulz.agenda.contract.SyncContract
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The shared wire-schema-2 vectors (apple/AgendaSyncCore/Tests/.../Fixtures/
 * sync_contract_v2_cases.json), the same file the Python and Swift tests read.
 */
class SyncContractVectorsTest {
    private val fixtures: JsonObject = MutationCodec.json.parseToJsonElement(
        javaClass.classLoader!!.getResource("sync_contract_v2_cases.json")!!.readText(),
    ).jsonObject

    private fun cases(name: String): JsonArray = fixtures[name]!!.jsonArray

    private fun JsonObject.str(key: String) = (this[key] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.contentOrNull
    private fun JsonObject.int(key: String) = (this[key] as? JsonPrimitive)?.takeUnless { it is JsonNull }?.intOrNull

    private fun canonical(o: JsonObject) = CanonicalState(
        schemaVersion = o["schema_version"]!!.jsonPrimitive.int,
        revision = o["revision"]!!.jsonPrimitive.int,
        structureRevision = o.int("structure_revision") ?: 0,
        deleted = (o["deleted"] as? JsonPrimitive)?.booleanOrNull ?: false,
        notes = (o["notes"] as? JsonObject)?.mapValues { it.value.jsonPrimitive.content } ?: emptyMap(),
        exists = (o["exists"] as? JsonPrimitive)?.booleanOrNull ?: true,
    )

    private fun decision(o: JsonObject) = ContractDecision(
        outcome = Outcome.fromWire(o.str("outcome")!!),
        reason = o.str("reason")!!,
        nextRevision = o.int("next_revision"),
        nextStructureRevision = o.int("next_structure_revision"),
    )

    @Test fun mutationDecisionsMatchSharedFixtures() {
        val all = cases("mutation_cases")
        assertTrue(all.size >= 26)
        for (element in all) {
            val case = element.jsonObject
            val actual = SyncContract.evaluate(
                canonical(case["canonical"]!!.jsonObject),
                MutationCodec.proposalFrom(case["mutation"]!!.jsonObject),
                priorMutation = PriorMutation.entries.first { it.wire == (case.str("prior_mutation") ?: "none") },
                staleGap = StaleGap.entries.first { it.wire == (case.str("stale_gap") ?: "none") },
            )
            assertEquals(case.str("name"), decision(case["expected"]!!.jsonObject), actual)
        }
    }

    @Test fun deletionGuardsMatchSharedFixtures() {
        for (element in cases("deletion_cases")) {
            val case = element.jsonObject
            val actual = SyncContract.evaluateDeletionBatch(
                entityKind = EntityKind.fromWire(case.str("entity_kind")!!),
                baselineCount = case.int("baseline_count"),
                deletionCount = case.int("deletion_count")!!,
                zoneDeleted = (case["zone_deleted"] as? JsonPrimitive)?.booleanOrNull ?: false,
            )
            assertEquals(case.str("name"), decision(case["expected"]!!.jsonObject), actual)
        }
    }

    @Test fun semanticFingerprintsMatchSharedFixtures() {
        for (element in cases("fingerprint_cases")) {
            val case = element.jsonObject
            val fields = case["fields"]!!.jsonObject.mapValues { (it.value as? JsonPrimitive)?.takeUnless { v -> v is JsonNull }?.contentOrNull }
            assertEquals(case.str("name"), case.str("expected"), SyncContract.canonicalSemanticFingerprint(fields))
        }
        for (element in cases("mutation_fingerprint_cases")) {
            val case = element.jsonObject
            val mutation = MutationCodec.proposalFrom(case["mutation"]!!.jsonObject)
            assertEquals(case.str("name"), case.str("expected"), SyncContract.fingerprint(mutation))
        }
    }

    @Test fun encodingRoundTripsAndKeepsTheFingerprint() {
        val all = cases("mutation_cases") + cases("mutation_fingerprint_cases")
        for (element in all) {
            val case = element.jsonObject
            val mutation = MutationCodec.proposalFrom(case["mutation"]!!.jsonObject)
            val encoded = MutationCodec.encode(mutation)
            val decoded = MutationCodec.decodeProposal(encoded)
            assertEquals(case.str("name"), mutation, decoded)
            assertEquals(SyncContract.fingerprint(mutation), SyncContract.fingerprint(decoded))
            // Exactly the fields main.SyncMutationApply knows, absent ones left out.
            val keys = MutationCodec.json.parseToJsonElement(encoded).jsonObject.keys
            val allowed = setOf(
                "schema_version", "mutation_id", "device_id", "entity_kind", "entity_id", "operation",
                "base_revision", "base_structure_revision", "note_id", "note_payload", "proposed_payload", "device_sequence",
            )
            assertTrue(case.str("name"), allowed.containsAll(keys))
        }
    }

    @Test fun resultRecordsMatchSharedFixtures() {
        for (element in cases("result_cases")) {
            val case = element.jsonObject
            val result = MutationCodec.resultFrom(case["result"]!!.jsonObject)
            assertEquals(case.str("name"), case.str("record_name"), result.recordName)
            val again = MutationCodec.decodeResult(MutationCodec.encodeResult(result))
            assertEquals(result, again)
        }
    }

    @Test fun payloadsAreWrittenWithSortedKeys() {
        val payload = MutationCodec.sortedObject(
            mapOf("text" to JsonPrimitive("A"), "effort" to JsonNull, "completed" to JsonPrimitive(true)),
        )
        assertEquals("""{"completed":true,"effort":null,"text":"A"}""", payload)
    }
}
