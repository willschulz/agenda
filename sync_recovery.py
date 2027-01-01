"""Durable schema-2 mutation evaluation for the Mac-canonical Agenda store."""

from __future__ import annotations

import json
import sqlite3
from datetime import date, datetime, timezone
from typing import Any

import sync_tombstones
import todo_structure
from sync_contract import (
    CanonicalState,
    ContractDecision,
    ContractOutcome,
    MutationOperation,
    MutationProposal,
    MutationResultRecord,
    EntityKind,
    StaleGap,
    PriorMutation,
    evaluate_mutation,
    fingerprint_mutation,
)


# Who else is responsible for a todo; matches main.MAX_OWNER_LENGTH.
MAX_OWNER_LENGTH = 60

def _now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def proposal_from_dict(payload: dict[str, Any]) -> MutationProposal:
    return MutationProposal(
        schema_version=int(payload["schema_version"]),
        mutation_id=str(payload["mutation_id"]),
        device_id=str(payload["device_id"]),
        entity_id=str(payload["entity_id"]),
        operation=MutationOperation(payload["operation"]),
        base_revision=int(payload["base_revision"]),
        base_structure_revision=payload.get("base_structure_revision"),
        note_id=payload.get("note_id"),
        note_payload=payload.get("note_payload"),
        proposed_payload=payload.get("proposed_payload"),
        entity_kind=EntityKind(payload["entity_kind"])
        if payload.get("entity_kind") else None,
        device_sequence=_optional_int(payload.get("device_sequence")),
    )


def _optional_int(value: Any) -> int | None:
    if value is None:
        return None
    if type(value) is not int:
        raise ValueError("device_sequence must be an integer")
    return value


def stale_gap(
    conn: sqlite3.Connection,
    entity_kind: str,
    canonical: CanonicalState,
    canonical_payload: dict[str, Any] | None,
    mutation: MutationProposal,
) -> StaleGap:
    """Account for every revision between a stale scalar edit's base and now.

    Each revision in the gap must be either an accepted edit from the same
    device with a lower device_sequence (the phone sent several changes
    before hearing back), or a change that touched none of the fields this
    edit would change (an agent's note, a move, an edit to another field).
    Then the edit is CLEAR to apply on top. SUPERSEDED when this device
    already had a later edit to the entity accepted. Otherwise NONE, and the
    edit is a conflict as before, including any revision with no record of
    what it changed (sync_revision_fields began on 2026-12-13).
    """
    if (
        entity_kind != "todo"
        or mutation.operation is not MutationOperation.SCALAR_EDIT
        or not canonical.exists
        or canonical.deleted
        or canonical_payload is None
        or not 0 <= mutation.base_revision < canonical.revision
    ):
        return StaleGap.NONE
    try:
        proposed = json.loads(mutation.proposed_payload or "")
    except (TypeError, json.JSONDecodeError):
        return StaleGap.NONE
    if not isinstance(proposed, dict) or not proposed:
        return StaleGap.NONE
    # Fields this edit would actually change; setting what's already there
    # can't undo anyone's change.
    changing = _with_status_group({
        key for key, value in proposed.items()
        if not _same_value(key, value, canonical_payload)
    })

    own_revisions: set[int] = set()
    if mutation.device_sequence is not None:
        rows = conn.execute(
            """
            SELECT m.device_id, m.payload_json, r.result_json
            FROM sync_mutations m
            JOIN sync_results r ON r.mutation_id = m.mutation_id
            WHERE m.entity_kind = ? AND m.entity_uuid = ? AND m.operation = ?
              AND m.device_id = ?
            """,
            (
                entity_kind,
                mutation.entity_id,
                MutationOperation.SCALAR_EDIT.value,
                mutation.device_id,
            ),
        ).fetchall()
        for row in rows:
            try:
                result = json.loads(row["result_json"])
                sequence = json.loads(row["payload_json"]).get("device_sequence")
            except (TypeError, json.JSONDecodeError):
                continue
            if result.get("outcome") != ContractOutcome.ACCEPT.value:
                continue
            if type(sequence) is not int:
                continue
            if sequence > mutation.device_sequence:
                return StaleGap.SUPERSEDED
            if sequence < mutation.device_sequence:
                revision = result.get("canonical_revision")
                if type(revision) is int:
                    own_revisions.add(revision)

    gap = range(mutation.base_revision + 1, canonical.revision + 1)
    try:
        logged = {
            int(row["revision"]): set(filter(None, row["fields"].split(",")))
            for row in conn.execute(
                "SELECT revision, fields FROM sync_revision_fields "
                "WHERE entity_uuid = ? AND revision > ? AND revision <= ?",
                (mutation.entity_id, mutation.base_revision, canonical.revision),
            )
        }
    except sqlite3.OperationalError:
        logged = {}
    for revision in gap:
        if revision in own_revisions:
            continue
        fields = logged.get(revision)
        if fields is None or _with_status_group(fields) & changing:
            return StaleGap.NONE
    return StaleGap.CLEAR


# A todo's status is one thing, set across these columns (completing clears
# the rest): a change to any of them meets a change to any other.
_STATUS_GROUP = frozenset({
    "completed", "completed_at", "in_progress", "flagged", "awaiting_review",
})


def _with_status_group(fields: set[str]) -> set[str]:
    return fields | _STATUS_GROUP if fields & _STATUS_GROUP else fields


_BOOLEAN_FIELDS = {
    "completed", "in_progress", "flagged", "is_blocker",
    "awaiting_review", "for_later",
}


def _is_day_or_none(value: Any) -> bool:
    """A deadline or planned day: None, or a real "YYYY-MM-DD" date."""
    if value is None:
        return True
    if type(value) is not str:
        return False
    try:
        return date.fromisoformat(value).isoformat() == value
    except ValueError:
        return False


# A phone's note changes. Each is {"id", "ts", "text"}, a new note, or the
# same with "original": {"ts", "author", "text"}, the note it rewrites.
MAX_NOTE_LENGTH = 50_000


def _valid_note_edits(value: Any) -> bool:
    if type(value) is not list or not value:
        return False
    for edit in value:
        if type(edit) is not dict or not (
            {"id", "ts", "text"} <= set(edit) <= {"id", "ts", "text", "original"}
        ):
            return False
        if any(type(edit[key]) is not str or not edit[key].strip()
               for key in ("id", "ts", "text")):
            return False
        if len(edit["text"]) > MAX_NOTE_LENGTH:
            return False
        try:
            datetime.fromisoformat(edit["ts"].replace("Z", "+00:00"))
        except ValueError:
            return False
        original = edit.get("original")
        if original is not None and (
            type(original) is not dict or type(original.get("text")) is not str
        ):
            return False
    return True


def _applied_note_edit_ids(conn: sqlite3.Connection, entity_uuid: str) -> set[str]:
    """Note changes already made to this todo. A phone's later edits carry its
    unconfirmed earlier ones again, and each may be made only once."""
    applied: set[str] = set()
    for row in conn.execute(
        "SELECT m.payload_json, r.result_json FROM sync_mutations m "
        "JOIN sync_results r ON r.mutation_id = m.mutation_id "
        "WHERE m.entity_kind = 'todo' AND m.entity_uuid = ? AND m.operation = ? "
        "AND m.payload_json LIKE '%note_edits%'",
        (entity_uuid, MutationOperation.SCALAR_EDIT.value),
    ):
        if json.loads(row["result_json"]).get("outcome") != ContractOutcome.ACCEPT.value:
            continue
        proposed = json.loads(json.loads(row["payload_json"])["proposed_payload"])
        applied.update(edit["id"] for edit in proposed.get("note_edits", []))
    return applied


def _with_note_edits(
    stored: str | None, edits: list[dict[str, Any]], applied: set[str]
) -> list[Any]:
    """The todo's notes (newest first) with a phone's changes made. A note that
    changed or went away here meanwhile is left alone, and the phone's version
    is added beside it, so neither is lost."""
    try:
        notes = json.loads(stored or "[]")
    except json.JSONDecodeError:
        notes = []
    if not isinstance(notes, list):
        notes = []
    for edit in edits:
        if edit["id"] in applied:
            continue
        text = edit["text"].strip()
        original = edit.get("original")
        if original is not None:
            index = next((
                i for i, note in enumerate(notes)
                if isinstance(note, dict)
                and all(note.get(key) == original.get(key) for key in ("ts", "author", "text"))
            ), None)
            if index is not None:
                notes[index] = {**notes[index], "text": text}
                continue
        notes.insert(0, {"ts": edit["ts"], "author": "human", "text": text})
    return notes


def _same_value(key: str, value: Any, row: dict[str, Any]) -> bool:
    """Whether a proposed field already holds this value on the Mac."""
    if key not in row:
        return False
    current = row[key]
    if key in _BOOLEAN_FIELDS:
        return type(value) is bool and current is not None and bool(current) == value
    if key in {"text", "owner"}:
        return (
            isinstance(value, str)
            and isinstance(current, str)
            and value.strip() == current.strip()
        )
    return current == value


def apply_mutation(
    conn: sqlite3.Connection,
    *,
    entity_kind: str,
    mutation: MutationProposal,
) -> dict[str, Any]:
    """Evaluate and durably record exactly one outcome in the caller transaction."""
    fingerprint = fingerprint_mutation(mutation)
    prior = conn.execute(
        "SELECT fingerprint FROM sync_mutations WHERE mutation_id = ?",
        (mutation.mutation_id,),
    ).fetchone()
    if prior is not None:
        if prior["fingerprint"] == fingerprint:
            result = conn.execute(
                "SELECT result_json FROM sync_results WHERE mutation_id = ?",
                (mutation.mutation_id,),
            ).fetchone()
            if result is None:
                raise sqlite3.IntegrityError("mutation exists without durable result")
            return json.loads(result["result_json"])
        canonical, canonical_payload = _canonical(
            conn, entity_kind, mutation.entity_id
        )
        decision = ContractDecision(
            ContractOutcome.CONFLICT,
            "mutation_id_reuse",
            canonical.revision if canonical else None,
            canonical.structure_revision if canonical else None,
        )
        _persist_conflict(
            conn,
            mutation,
            entity_kind,
            decision.reason,
            canonical_payload,
        )
        return _result(mutation, fingerprint, decision)

    canonical, canonical_payload = _canonical(
        conn, entity_kind, mutation.entity_id
    )
    decision = evaluate_mutation(
        canonical,
        mutation,
        prior_mutation=PriorMutation.NONE,
        stale_gap=stale_gap(
            conn, entity_kind, canonical, canonical_payload, mutation
        ),
    )

    if decision.outcome is ContractOutcome.ACCEPT:
        decision = _apply_accepted(
            conn, entity_kind, mutation, decision, canonical_payload
        )
    result = _result(mutation, fingerprint, decision)
    now = _now()
    conn.execute(
        """
        INSERT INTO sync_mutations (
            mutation_id, fingerprint, device_id, entity_kind, entity_uuid,
            operation, payload_json, received_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (
            mutation.mutation_id,
            fingerprint,
            mutation.device_id,
            entity_kind,
            mutation.entity_id,
            mutation.operation.value,
            json.dumps(mutation.__dict__, default=_json_default, sort_keys=True),
            now,
        ),
    )
    if decision.outcome is ContractOutcome.CONFLICT:
        _persist_conflict(
            conn,
            mutation,
            entity_kind,
            decision.reason,
            canonical_payload,
        )
    conn.execute(
        """
        INSERT INTO sync_results (
            mutation_id, fingerprint, result_json, created_at
        ) VALUES (?, ?, ?, ?)
        """,
        (mutation.mutation_id, fingerprint, json.dumps(result, sort_keys=True), now),
    )
    return result


def apply_day_mutation(
    conn: sqlite3.Connection,
    *,
    mutation: MutationProposal,
) -> dict[str, Any]:
    """Set one day's workday/holiday override from a phone, idempotently.

    The proposal carries the desired state, {"overridden": bool}, not a
    toggle, so a replay or a late duplicate can't flip the day back. Days
    have no revisions: the last proposal applied wins.
    """
    date = mutation.entity_id
    datetime.strptime(date, "%Y-%m-%d")  # ValueError on anything else
    if mutation.operation is not MutationOperation.SCALAR_EDIT:
        raise ValueError("day mutations are scalar edits")
    payload = json.loads(mutation.proposed_payload or "{}")
    overridden = payload["overridden"]
    if not isinstance(overridden, bool):
        raise ValueError("overridden must be a boolean")

    fingerprint = fingerprint_mutation(mutation)
    prior = conn.execute(
        "SELECT fingerprint, result_json FROM sync_day_mutations WHERE mutation_id = ?",
        (mutation.mutation_id,),
    ).fetchone()
    if prior is not None:
        if prior["fingerprint"] == fingerprint:
            return json.loads(prior["result_json"])
        decision = ContractDecision(ContractOutcome.CONFLICT, "mutation_id_reuse")
        return _result(mutation, fingerprint, decision)

    if overridden:
        conn.execute(
            "INSERT OR IGNORE INTO day_overrides (date) VALUES (?)", (date,)
        )
    else:
        conn.execute("DELETE FROM day_overrides WHERE date = ?", (date,))
    result = _result(
        mutation, fingerprint, ContractDecision(ContractOutcome.ACCEPT, "day_override")
    )
    conn.execute(
        """
        INSERT INTO sync_day_mutations (
            mutation_id, fingerprint, device_id, date, payload_json,
            result_json, received_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        (
            mutation.mutation_id,
            fingerprint,
            mutation.device_id,
            date,
            json.dumps(mutation.__dict__, default=_json_default, sort_keys=True),
            json.dumps(result, sort_keys=True),
            _now(),
        ),
    )
    return result


# Board settings a phone may change, and how each value is checked (the same
# limits as the Mac's settings pane, PATCH /api/settings).
SETTING_RULES: dict[str, Any] = {
    "daily_goal": (int, 1, 50),
    "vel_goal": (float, 0.1, 20.0),
    "retire_hours": (int, 1, 720),
    "points_enabled": (bool, None, None),
    "board_sort": (str, ("activity", "manual"), None),
}


def setting_value(name: str, value: Any) -> Any:
    """``value`` checked and converted for setting ``name``; ValueError if not."""
    if name not in SETTING_RULES:
        raise ValueError(f"unknown setting {name!r}")
    kind, low, high = SETTING_RULES[name]
    if kind is bool:
        if not isinstance(value, bool):
            raise ValueError(f"{name} must be a boolean")
        return value
    if kind is str:
        if value not in low:
            raise ValueError(f"{name} must be one of {low}")
        return value
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"{name} must be a number")
    if kind is int and float(value) != int(value):
        raise ValueError(f"{name} must be a whole number")
    value = kind(value)
    if not low <= value <= high:
        raise ValueError(f"{name} must be between {low} and {high}")
    return value


def apply_setting_mutation(
    conn: sqlite3.Connection,
    *,
    mutation: MutationProposal,
    patch_settings: Any,
) -> dict[str, Any]:
    """Set one board setting from a phone, idempotently.

    The proposal carries the desired value, {"value": ...}; the last one
    applied wins. ``patch_settings`` writes it (``db.patch_settings``).
    """
    name = mutation.entity_id
    if mutation.operation is not MutationOperation.SCALAR_EDIT:
        raise ValueError("setting mutations are scalar edits")
    payload = json.loads(mutation.proposed_payload or "{}")
    value = setting_value(name, payload["value"])

    fingerprint = fingerprint_mutation(mutation)
    prior = conn.execute(
        "SELECT fingerprint, result_json FROM sync_setting_mutations WHERE mutation_id = ?",
        (mutation.mutation_id,),
    ).fetchone()
    if prior is not None:
        if prior["fingerprint"] == fingerprint:
            return json.loads(prior["result_json"])
        decision = ContractDecision(ContractOutcome.CONFLICT, "mutation_id_reuse")
        return _result(mutation, fingerprint, decision)

    patch_settings({name: value})
    result = _result(
        mutation, fingerprint, ContractDecision(ContractOutcome.ACCEPT, "setting")
    )
    conn.execute(
        """
        INSERT INTO sync_setting_mutations (
            mutation_id, fingerprint, device_id, setting, payload_json,
            result_json, received_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        (
            mutation.mutation_id,
            fingerprint,
            mutation.device_id,
            name,
            json.dumps(mutation.__dict__, default=_json_default, sort_keys=True),
            json.dumps(result, sort_keys=True),
            _now(),
        ),
    )
    return result


def list_results(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    tables = {
        r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")
    }
    parts = ["SELECT result_json, created_at, mutation_id FROM sync_results"]
    for table in ("sync_day_mutations", "sync_setting_mutations"):
        if table in tables:
            parts.append(f"SELECT result_json, received_at, mutation_id FROM {table}")
    rows = conn.execute(" UNION ALL ".join(parts) + " ORDER BY 2, 3").fetchall()
    return [json.loads(row["result_json"]) for row in rows]


def list_conflicts(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    rows = conn.execute(
        """
        SELECT id, mutation_id, entity_kind, entity_uuid, reason,
               canonical_payload_json, proposed_payload_json,
               created_at, resolved_at
        FROM sync_conflicts ORDER BY id DESC
        """
    ).fetchall()
    return [
        {
            **dict(row),
            "canonical_payload": json.loads(row["canonical_payload_json"])
            if row["canonical_payload_json"] else None,
            "proposed_payload": json.loads(row["proposed_payload_json"])
            if row["proposed_payload_json"] else None,
        }
        for row in rows
    ]


def _canonical(
    conn: sqlite3.Connection,
    entity_kind: str,
    stable_uuid: str,
) -> tuple[CanonicalState, dict[str, Any] | None]:
    table = "projects" if entity_kind == "project" else "todos"
    row = conn.execute(
        f"SELECT * FROM {table} WHERE stable_uuid = ?", (stable_uuid,)
    ).fetchone()
    if row is not None:
        payload = dict(row)
        return (
            CanonicalState(
                schema_version=2,
                revision=int(row["sync_revision"]),
                structure_revision=(
                    int(row["sync_structure_revision"])
                    if entity_kind == "project"
                    else 0
                ),
                deleted=False,
            ),
            payload,
        )
    tombstone = conn.execute(
        """
        SELECT revision, payload_json FROM sync_tombstones
        WHERE entity_kind = ? AND stable_uuid = ? AND restored_at IS NULL
        ORDER BY revision DESC LIMIT 1
        """,
        (entity_kind, stable_uuid),
    ).fetchone()
    if tombstone is None:
        return (
            CanonicalState(
                schema_version=2,
                revision=-1,
                exists=False,
            ),
            None,
        )
    return (
        CanonicalState(
            schema_version=2,
            revision=int(tombstone["revision"]),
            deleted=True,
        ),
        json.loads(tombstone["payload_json"]),
    )


def _apply_accepted(
    conn: sqlite3.Connection,
    entity_kind: str,
    mutation: MutationProposal,
    decision: ContractDecision,
    canonical_payload: dict[str, Any] | None,
) -> ContractDecision:
    table = "projects" if entity_kind == "project" else "todos"
    if mutation.operation is MutationOperation.CREATE:
        if entity_kind != "todo" or mutation.proposed_payload is None:
            return _conflict(decision, "runtime_operation_not_enabled")
        try:
            proposed = json.loads(mutation.proposed_payload)
        except (TypeError, json.JSONDecodeError):
            return _conflict(decision, "invalid_payload")
        if set(proposed) != {"project_stable_id", "text"}:
            return _conflict(decision, "invalid_payload")
        text = str(proposed["text"]).strip()
        project = conn.execute(
            "SELECT id FROM projects WHERE stable_uuid = ? AND sync_deleted_at IS NULL",
            (proposed["project_stable_id"],),
        ).fetchone()
        if not text or project is None:
            return _conflict(decision, "invalid_payload")
        order = conn.execute(
            "SELECT COALESCE(MIN(display_order), 10) - 10 FROM todos "
            "WHERE project_id = ? AND parent_id IS NULL AND for_later = 0",
            (project["id"],),
        ).fetchone()[0]
        now = _now()
        conn.execute(
            """
            INSERT INTO todos (
                project_id, parent_id, text, display_order, completed,
                created_at, updated_at, stable_uuid, sync_revision
            ) VALUES (?, NULL, ?, ?, 0, ?, ?, ?, 0)
            """,
            (project["id"], text, order, now, now, mutation.entity_id),
        )
        todo_structure.bump_project_structure_revisions(
            conn,
            [int(project["id"])],
            updated_at=now,
        )
        return decision
    if mutation.operation is MutationOperation.SCALAR_EDIT:
        if entity_kind != "todo" or mutation.proposed_payload is None:
            return _conflict(decision, "runtime_operation_not_enabled")
        try:
            proposed = json.loads(mutation.proposed_payload)
        except (TypeError, json.JSONDecodeError):
            return _conflict(decision, "invalid_payload")
        boolean_fields = {
            "completed",
            "in_progress",
            "flagged",
            "is_blocker",
            "awaiting_review",
            "for_later",
        }
        # scheduled_date (the calendar, Labs): only phones that saw this
        # Mac's board order carry scheduled_dates send it; an older Mac
        # refuses it here as invalid_payload.
        # note_edits likewise: only after seeing this Mac's note_edits flag.
        allowed = boolean_fields | {
            "text", "effort", "deadline", "owner", "scheduled_date",
            "note_edits",
        }
        if not proposed or not set(proposed).issubset(allowed):
            return _conflict(decision, "invalid_payload")
        if any(type(proposed[key]) is not bool for key in boolean_fields & proposed.keys()):
            return _conflict(decision, "invalid_payload")
        if "effort" in proposed and (
            proposed["effort"] is not None
            and (
                type(proposed["effort"]) is not int
                or proposed["effort"] not in {1, 2, 3, 5, 8, 13}
            )
        ):
            return _conflict(decision, "invalid_payload")
        if "owner" in proposed and (
            type(proposed["owner"]) is not str
            or len(proposed["owner"].strip()) > MAX_OWNER_LENGTH
        ):
            return _conflict(decision, "invalid_payload")
        for key in ("deadline", "scheduled_date"):
            if key in proposed and not _is_day_or_none(proposed[key]):
                return _conflict(decision, "invalid_payload")

        if "note_edits" in proposed and not _valid_note_edits(proposed["note_edits"]):
            return _conflict(decision, "invalid_payload")

        fields: dict[str, Any] = {}
        if "note_edits" in proposed:
            row = conn.execute(
                "SELECT notes FROM todos WHERE stable_uuid = ?",
                (mutation.entity_id,),
            ).fetchone()
            fields["notes"] = json.dumps(_with_note_edits(
                row["notes"],
                proposed["note_edits"],
                _applied_note_edit_ids(conn, mutation.entity_id),
            ))
        if "text" in proposed:
            if type(proposed["text"]) is not str:
                return _conflict(decision, "invalid_payload")
            text = proposed["text"].strip()
            if not text:
                return _conflict(decision, "invalid_payload")
            fields["text"] = text
        for key in boolean_fields - {"completed"}:
            if key in proposed:
                fields[key] = int(proposed[key])
        if "effort" in proposed:
            fields["effort"] = proposed["effort"]
        if "deadline" in proposed:
            fields["deadline"] = proposed["deadline"]
        if "owner" in proposed:
            fields["owner"] = proposed["owner"].strip()
        if "scheduled_date" in proposed:
            fields["scheduled_date"] = proposed["scheduled_date"]
        if "completed" in proposed:
            completed = proposed["completed"]
            current = conn.execute(
                "SELECT completed FROM todos WHERE stable_uuid = ?",
                (mutation.entity_id,),
            ).fetchone()
            fields["completed"] = int(completed)
            if completed and current is not None and not current["completed"]:
                fields["completed_at"] = _now()
            elif not completed:
                fields["completed_at"] = None
            if completed:
                fields["in_progress"] = 0
                fields["flagged"] = 0
                fields["running"] = 0
                fields["awaiting_review"] = 0
        fields["sync_revision"] = decision.next_revision
        fields["updated_at"] = _now()
        assignments = ", ".join(f"{key} = ?" for key in fields)
        values = [*fields.values(), mutation.entity_id]
        conn.execute(
            f"UPDATE todos SET {assignments} WHERE stable_uuid = ?",
            values,
        )
        return decision
    if mutation.operation is MutationOperation.STRUCTURE_EDIT:
        if entity_kind != "project" or mutation.proposed_payload is None:
            return _conflict(
                decision,
                "runtime_operation_not_enabled",
                decrement_structure=True,
            )
        try:
            proposed = json.loads(mutation.proposed_payload)
        except (TypeError, json.JSONDecodeError):
            return _conflict(
                decision,
                "invalid_payload",
                decrement_structure=True,
            )
        if not isinstance(proposed, dict):
            return _conflict(
                decision,
                "invalid_payload",
                decrement_structure=True,
            )
        try:
            todo_structure.apply_project_structure_edit(
                conn,
                project_stable_uuid=mutation.entity_id,
                proposed_payload=proposed,
                next_revision=int(decision.next_revision),
                next_structure_revision=int(decision.next_structure_revision),
                updated_at=_now(),
            )
        except todo_structure.StructureValidationError:
            return _conflict(
                decision,
                "invalid_payload",
                decrement_structure=True,
            )
        return decision
    if mutation.operation is MutationOperation.DELETE:
        if entity_kind != "todo" or canonical_payload is None:
            return _conflict(decision, "runtime_operation_not_enabled")
        row = conn.execute(
            "SELECT id, project_id FROM todos WHERE stable_uuid = ?",
            (mutation.entity_id,),
        ).fetchone()
        if row is None:
            return _conflict(decision, "delete_target_missing")
        deleted = sync_tombstones.delete_todo_tree(conn, int(row["id"]))
        if deleted < 1:
            return _conflict(decision, "delete_target_missing")
        todo_structure.bump_project_structure_revisions(
            conn,
            [int(row["project_id"])],
            updated_at=_now(),
        )
        return decision
    if mutation.operation is MutationOperation.RESURRECT:
        try:
            sync_tombstones.restore(conn, entity_kind, mutation.entity_id)
        except sync_tombstones.TombstoneConflict:
            return _conflict(decision, "resurrection_failed")
        return decision
    return _conflict(decision, "runtime_operation_not_enabled")


def _conflict(
    prior: ContractDecision,
    reason: str,
    *,
    decrement_structure: bool = False,
) -> ContractDecision:
    return ContractDecision(
        ContractOutcome.CONFLICT,
        reason,
        prior.next_revision - 1 if prior.next_revision is not None else None,
        (
            prior.next_structure_revision - 1
            if decrement_structure
            and prior.next_structure_revision is not None
            else prior.next_structure_revision
        ),
    )


def _persist_conflict(
    conn: sqlite3.Connection,
    mutation: MutationProposal,
    entity_kind: str,
    reason: str,
    canonical_payload: dict[str, Any] | None,
) -> None:
    proposed = None
    if mutation.proposed_payload:
        try:
            proposed = json.loads(mutation.proposed_payload)
        except json.JSONDecodeError:
            proposed = {"raw": mutation.proposed_payload}
    conn.execute(
        """
        INSERT INTO sync_conflicts (
            mutation_id, entity_kind, entity_uuid, reason,
            canonical_payload_json, proposed_payload_json, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        (
            mutation.mutation_id,
            entity_kind,
            mutation.entity_id,
            reason,
            json.dumps(canonical_payload, sort_keys=True)
            if canonical_payload is not None else None,
            json.dumps(proposed, sort_keys=True) if proposed is not None else None,
            _now(),
        ),
    )


def _result(
    mutation: MutationProposal,
    fingerprint: str,
    decision: ContractDecision,
) -> dict[str, Any]:
    record = MutationResultRecord(
        schema_version=2,
        mutation_id=mutation.mutation_id,
        mutation_fingerprint=fingerprint,
        device_id=mutation.device_id,
        entity_id=mutation.entity_id,
        outcome=decision.outcome,
        reason=decision.reason,
        canonical_revision=decision.next_revision,
        canonical_structure_revision=decision.next_structure_revision,
    )
    return {
        "schema_version": record.schema_version,
        "mutation_id": record.mutation_id,
        "mutation_fingerprint": record.mutation_fingerprint,
        "device_id": record.device_id,
        "entity_id": record.entity_id,
        "outcome": record.outcome.value,
        "reason": record.reason,
        "canonical_revision": record.canonical_revision,
        "canonical_structure_revision": record.canonical_structure_revision,
    }


def _json_default(value: object) -> str:
    return value.value if hasattr(value, "value") else str(value)
