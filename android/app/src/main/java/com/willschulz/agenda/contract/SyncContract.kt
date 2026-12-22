package com.willschulz.agenda.contract

import java.security.MessageDigest

/**
 * Agenda's wire schema 2: the mutation contract every device shares with the
 * Mac. A Kotlin port of `sync_contract.py` and the Swift `SyncContract.swift`,
 * tested against the same vectors (apple/AgendaSyncCore/.../Fixtures).
 *
 * The phone never decides an outcome itself: the Mac does, and replies with
 * one of these. [SyncContract.evaluate] is here so the tests can prove the
 * three implementations agree, and so the fake Mac in the tests behaves like
 * the real one.
 */
const val CONTRACT_SCHEMA_VERSION = 2

enum class Outcome(val wire: String) {
    ACCEPT("accept"),
    IDEMPOTENT("idempotent"),
    CONFLICT("conflict"),
    QUARANTINE("quarantine");

    companion object {
        fun fromWire(value: String): Outcome =
            entries.firstOrNull { it.wire == value } ?: throw IllegalArgumentException("unknown outcome $value")
    }
}

enum class Operation(val wire: String) {
    CREATE("create"),
    SCALAR_EDIT("scalar_edit"),
    NOTE_APPEND("note_append"),
    STRUCTURE_EDIT("structure_edit"),
    DELETE("delete"),
    RESURRECT("resurrect");

    companion object {
        fun fromWire(value: String): Operation =
            entries.firstOrNull { it.wire == value } ?: throw IllegalArgumentException("unknown operation $value")
    }
}

enum class EntityKind(val wire: String) {
    PROJECT("project"),
    TODO("todo"),
    /** A calendar day's workday/holiday override (entity ID "YYYY-MM-DD"). */
    DAY("day"),
    /** One of the Mac's board settings (entity ID: its name, such as "daily_goal"). */
    SETTING("setting");

    companion object {
        fun fromWire(value: String): EntityKind =
            entries.firstOrNull { it.wire == value } ?: throw IllegalArgumentException("unknown entity kind $value")
    }
}

enum class PriorMutation(val wire: String) { NONE("none"), SAME("same"), DIFFERENT("different") }

/** What changed a todo between a stale scalar edit's base and now (sync_contract.StaleGap). */
enum class StaleGap(val wire: String) { NONE("none"), CLEAR("clear"), SUPERSEDED("superseded") }

data class CanonicalState(
    val schemaVersion: Int,
    val revision: Int,
    val structureRevision: Int = 0,
    val deleted: Boolean = false,
    val notes: Map<String, String> = emptyMap(),
    val exists: Boolean = true,
)

data class MutationProposal(
    val schemaVersion: Int,
    val mutationId: String,
    val deviceId: String,
    val entityId: String,
    val operation: Operation,
    val baseRevision: Int,
    val baseStructureRevision: Int? = null,
    val noteId: String? = null,
    val notePayload: String? = null,
    val proposedPayload: String? = null,
    val entityKind: EntityKind? = null,
    /** Rises with every mutation this device makes; lets the Mac chain edits. */
    val deviceSequence: Int? = null,
)

data class ContractDecision(
    val outcome: Outcome,
    val reason: String,
    val nextRevision: Int? = null,
    val nextStructureRevision: Int? = null,
)

/** The Mac's durable answer to one mutation (`sync_recovery._result`). */
data class MutationResult(
    val schemaVersion: Int,
    val mutationId: String,
    val mutationFingerprint: String,
    val deviceId: String,
    val entityId: String,
    val outcome: Outcome,
    val reason: String,
    val canonicalRevision: Int? = null,
    val canonicalStructureRevision: Int? = null,
) {
    val recordName: String get() = "result-$mutationId"
}

object SyncContract {
    /** SHA-256 over the proposal's semantic fields; the mutation ID is left out. */
    fun fingerprint(mutation: MutationProposal): String = canonicalSemanticFingerprint(
        mapOf(
            "schema_version" to mutation.schemaVersion.toString(),
            "device_id" to mutation.deviceId,
            "entity_id" to mutation.entityId,
            "operation" to mutation.operation.wire,
            "base_revision" to mutation.baseRevision.toString(),
            "base_structure_revision" to mutation.baseStructureRevision?.toString(),
            "note_id" to mutation.noteId,
            "note_payload" to mutation.notePayload,
            "proposed_payload" to mutation.proposedPayload,
            "entity_kind" to mutation.entityKind?.wire,
            "device_sequence" to mutation.deviceSequence?.toString(),
        ),
    )

    /** Cross-language SHA-256 over a sorted, UTF-8 length-prefixed field map. */
    fun canonicalSemanticFingerprint(fields: Map<String, String?>): String {
        val digest = MessageDigest.getInstance("SHA-256")
        for (key in fields.keys.sortedWith(Comparator { a, b -> compareUtf8(a, b) })) {
            val value = fields[key] ?: continue
            val keyBytes = key.toByteArray(Charsets.UTF_8)
            val valueBytes = value.toByteArray(Charsets.UTF_8)
            digest.update(keyBytes.size.toString().toByteArray(Charsets.US_ASCII))
            digest.update(':'.code.toByte())
            digest.update(keyBytes)
            digest.update(valueBytes.size.toString().toByteArray(Charsets.US_ASCII))
            digest.update(':'.code.toByte())
            digest.update(valueBytes)
            digest.update(';'.code.toByte())
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    // Python sorts str by code point and Swift by Unicode scalars; for the
    // ASCII keys used here both equal a plain comparison, kept explicit.
    private fun compareUtf8(a: String, b: String): Int {
        val ac = a.codePoints().toArray()
        val bc = b.codePoints().toArray()
        for (i in 0 until minOf(ac.size, bc.size)) {
            if (ac[i] != bc[i]) return ac[i].compareTo(bc[i])
        }
        return ac.size.compareTo(bc.size)
    }

    fun evaluate(
        canonical: CanonicalState,
        mutation: MutationProposal,
        priorMutation: PriorMutation = PriorMutation.NONE,
        staleGap: StaleGap = StaleGap.NONE,
    ): ContractDecision {
        if (canonical.schemaVersion > CONTRACT_SCHEMA_VERSION) return quarantine("newer_canonical_schema")
        if (mutation.schemaVersion > CONTRACT_SCHEMA_VERSION) return quarantine("newer_mutation_schema")
        if (mutation.schemaVersion < canonical.schemaVersion) return quarantine("schema_downgrade")
        if (canonical.schemaVersion < CONTRACT_SCHEMA_VERSION) return quarantine("canonical_upgrade_required")

        when (priorMutation) {
            PriorMutation.SAME -> return ContractDecision(
                Outcome.IDEMPOTENT, "mutation_replay", canonical.revision, canonical.structureRevision,
            )
            PriorMutation.DIFFERENT -> return conflict(canonical, "mutation_id_reuse")
            PriorMutation.NONE -> Unit
        }

        if (mutation.operation == Operation.CREATE) {
            if (mutation.entityKind != EntityKind.TODO) return conflict(canonical, "create_kind_not_enabled")
            if (canonical.exists) return conflict(canonical, "entity_exists")
            if (mutation.baseRevision != 0) return conflict(canonical, "invalid_create_revision")
            return accept(canonical, incrementStructure = false)
        }

        if (!canonical.exists) return conflict(canonical, "entity_missing")
        if (mutation.baseRevision > canonical.revision) return conflict(canonical, "future_revision")

        if (canonical.deleted) {
            if (mutation.operation == Operation.RESURRECT && mutation.baseRevision == canonical.revision) {
                return accept(canonical, incrementStructure = false)
            }
            return conflict(canonical, "entity_deleted")
        }
        if (mutation.operation == Operation.RESURRECT) return conflict(canonical, "entity_not_deleted")

        if (mutation.operation == Operation.NOTE_APPEND) {
            val noteId = mutation.noteId
            val notePayload = mutation.notePayload
            if (noteId.isNullOrEmpty() || notePayload == null) return conflict(canonical, "invalid_note_append")
            val existing = canonical.notes[noteId]
            if (existing != null) {
                if (existing == notePayload) {
                    return ContractDecision(
                        Outcome.IDEMPOTENT, "note_replay", canonical.revision, canonical.structureRevision,
                    )
                }
                return conflict(canonical, "note_id_reuse")
            }
            return accept(canonical, incrementStructure = false)
        }

        if (mutation.baseRevision != canonical.revision) {
            if (mutation.operation == Operation.SCALAR_EDIT) {
                if (staleGap == StaleGap.SUPERSEDED && mutation.deviceSequence != null) {
                    return ContractDecision(
                        Outcome.IDEMPOTENT, "superseded", canonical.revision, canonical.structureRevision,
                    )
                }
                if (staleGap == StaleGap.CLEAR) return accept(canonical, incrementStructure = false)
            }
            return conflict(canonical, "stale_revision")
        }

        return when (mutation.operation) {
            Operation.STRUCTURE_EDIT -> when {
                mutation.entityKind != EntityKind.PROJECT -> conflict(canonical, "structure_kind_not_enabled")
                mutation.baseStructureRevision != canonical.structureRevision ->
                    conflict(canonical, "stale_structure_revision")
                else -> accept(canonical, incrementStructure = true)
            }
            Operation.SCALAR_EDIT, Operation.DELETE -> accept(canonical, incrementStructure = false)
            else -> conflict(canonical, "unsupported_operation")
        }
    }

    fun evaluateDeletionBatch(
        entityKind: EntityKind,
        baselineCount: Int?,
        deletionCount: Int,
        zoneDeleted: Boolean = false,
    ): ContractDecision {
        if (deletionCount < 0 || (baselineCount != null && baselineCount < 0)) return quarantine("invalid_count")
        if (zoneDeleted) return quarantine("zone_deletion")
        if (deletionCount == 0) return ContractDecision(Outcome.ACCEPT, "empty_batch")
        if (baselineCount == null) return quarantine("baseline_required")
        val absoluteCap = if (entityKind == EntityKind.PROJECT) 5 else 50
        val relativeCap = baselineCount / 4
        if (deletionCount > minOf(absoluteCap, relativeCap)) return quarantine("collapse_guard")
        return ContractDecision(Outcome.ACCEPT, "within_guard")
    }

    private fun accept(canonical: CanonicalState, incrementStructure: Boolean) = ContractDecision(
        Outcome.ACCEPT,
        "accepted",
        canonical.revision + 1,
        canonical.structureRevision + if (incrementStructure) 1 else 0,
    )

    private fun conflict(canonical: CanonicalState, reason: String) =
        ContractDecision(Outcome.CONFLICT, reason, canonical.revision, canonical.structureRevision)

    private fun quarantine(reason: String) = ContractDecision(Outcome.QUARANTINE, reason)
}
