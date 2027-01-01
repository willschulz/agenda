import json
import sqlite3
import unittest

import db
import sync_recovery
from sync_contract import EntityKind, MutationOperation, MutationProposal


class SyncRecoveryScratchTests(unittest.TestCase):
    def setUp(self):
        self.conn = sqlite3.connect(":memory:", isolation_level=None)
        self.conn.row_factory = sqlite3.Row
        self.conn.executescript(db.SCHEMA_SQL)
        db._migrate_add_sync_identity(self.conn)
        db._migrate_add_sync_tombstones(self.conn)
        db._migrate_add_sync_structure_revision(self.conn)
        db._migrate_add_sync_recovery(self.conn)
        db._migrate_add_project_northstars(self.conn)
        db._migrate_add_todo_flagged(self.conn)
        db._migrate_add_todo_process_statuses(self.conn)
        db._migrate_add_todo_deadline(self.conn)
        db._migrate_add_todo_effort(self.conn)
        db._migrate_add_sync_revision_triggers(self.conn)
        now = "2026-08-09T20:00:00+00:00"
        self.conn.execute(
            """
            INSERT INTO projects (
                name, category, created_at, updated_at, stable_uuid
            ) VALUES ('Recovery', 'side_project', ?, ?, 'project-1')
            """,
            (now, now),
        )
        self.conn.execute(
            """
            INSERT INTO todos (
                project_id, text, created_at, updated_at, stable_uuid
            ) VALUES (1, 'Before', ?, ?, 'todo-1')
            """,
            (now, now),
        )

    def tearDown(self):
        self.conn.close()

    def proposal(
        self,
        mutation_id: str,
        *,
        base_revision: int = 0,
        text: str = "After",
        payload=None,
        operation: MutationOperation = MutationOperation.SCALAR_EDIT,
    ) -> MutationProposal:
        return MutationProposal(
            schema_version=2,
            mutation_id=mutation_id,
            device_id="device-a",
            entity_id="todo-1",
            operation=operation,
            base_revision=base_revision,
            proposed_payload=json.dumps(payload or {"text": text}, sort_keys=True)
            if operation is MutationOperation.SCALAR_EDIT else None,
        )

    def apply(self, proposal: MutationProposal):
        self.conn.execute("BEGIN")
        try:
            result = sync_recovery.apply_mutation(
                self.conn,
                entity_kind=(
                    proposal.entity_kind.value
                    if proposal.entity_kind is not None
                    else "todo"
                ),
                mutation=proposal,
            )
            self.conn.execute("COMMIT")
            return result
        except Exception:
            self.conn.execute("ROLLBACK")
            raise

    def seed_structure_todos(self):
        now = "2026-08-09T20:00:00+00:00"
        self.conn.execute(
            """
            INSERT INTO todos (
                project_id, text, display_order, created_at, updated_at,
                stable_uuid
            ) VALUES (1, 'Second root', 10, ?, ?, 'todo-2')
            """,
            (now, now),
        )
        self.conn.execute(
            """
            INSERT INTO todos (
                project_id, parent_id, text, display_order, created_at,
                updated_at, stable_uuid
            ) VALUES (1, 1, 'Child', 0, ?, ?, 'todo-3')
            """,
            (now, now),
        )

    def structure_proposal(
        self,
        mutation_id: str,
        updates: list[dict],
        *,
        base_revision: int = 0,
        base_structure_revision: int = 0,
    ) -> MutationProposal:
        return MutationProposal(
            schema_version=2,
            mutation_id=mutation_id,
            device_id="device-a",
            entity_id="project-1",
            entity_kind=EntityKind.PROJECT,
            operation=MutationOperation.STRUCTURE_EDIT,
            base_revision=base_revision,
            base_structure_revision=base_structure_revision,
            proposed_payload=json.dumps({"updates": updates}, sort_keys=True),
        )

    def test_accept_persists_result_before_idempotent_replay(self):
        proposal = self.proposal("mutation-1")
        first = self.apply(proposal)
        second = self.apply(proposal)
        row = self.conn.execute(
            "SELECT text, sync_revision FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()
        self.assertEqual(first, second)
        self.assertEqual(first["outcome"], "accept")
        self.assertEqual(row["text"], "After")
        self.assertEqual(row["sync_revision"], 1)
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM sync_results").fetchone()[0], 1
        )

    def test_ordinary_mac_edit_advances_canonical_revision(self):
        self.conn.execute(
            "UPDATE todos SET text='Mac edit', updated_at='later' "
            "WHERE stable_uuid='todo-1'"
        )
        row = self.conn.execute(
            "SELECT sync_revision FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()
        self.assertEqual(row["sync_revision"], 1)

    def test_full_status_edit_applies_atomically(self):
        result = self.apply(
            self.proposal(
                "mutation-statuses",
                payload={
                    "in_progress": True,
                    "flagged": True,
                    "is_blocker": True,
                    "awaiting_review": True,
                    "for_later": True,
                    "effort": 8,
                    "deadline": "2026-08-31",
                },
            )
        )
        row = self.conn.execute(
            """
            SELECT in_progress, flagged, is_blocker, awaiting_review,
                   for_later, effort, deadline, sync_revision
            FROM todos WHERE stable_uuid='todo-1'
            """
        ).fetchone()
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(tuple(row), (1, 1, 1, 1, 1, 8, "2026-08-31", 1))

    def test_effort_and_deadline_can_be_cleared_explicitly(self):
        self.conn.execute(
            "UPDATE todos SET effort=5, deadline='2026-08-20' "
            "WHERE stable_uuid='todo-1'"
        )
        revision = self.conn.execute(
            "SELECT sync_revision FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()["sync_revision"]
        result = self.apply(
            self.proposal(
                "mutation-clear-metadata",
                base_revision=revision,
                payload={"effort": None, "deadline": None},
            )
        )
        row = self.conn.execute(
            "SELECT effort, deadline FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(tuple(row), (None, None))

    def test_completion_matches_api_side_effects(self):
        self.conn.execute(
            """
            UPDATE todos
            SET in_progress=1, flagged=1, running=1, awaiting_review=1,
                is_blocker=1, for_later=1
            WHERE stable_uuid='todo-1'
            """
        )
        revision = self.conn.execute(
            "SELECT sync_revision FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()["sync_revision"]
        result = self.apply(
            self.proposal(
                "mutation-complete",
                base_revision=revision,
                payload={
                    "completed": True,
                    "in_progress": True,
                    "flagged": True,
                    "awaiting_review": True,
                },
            )
        )
        row = self.conn.execute(
            """
            SELECT completed, completed_at, in_progress, flagged, running,
                   awaiting_review, is_blocker, for_later
            FROM todos WHERE stable_uuid='todo-1'
            """
        ).fetchone()
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(row["completed"], 1)
        self.assertIsNotNone(row["completed_at"])
        self.assertEqual(tuple(row)[2:], (0, 0, 0, 0, 1, 1))

    def test_invalid_status_payload_is_rejected_without_partial_update(self):
        invalid_payloads = [
            {"flagged": 1},
            {"in_progress": "true"},
            {"effort": 4},
            {"effort": True},
            {"deadline": "08/31/2026"},
            {"deadline": "2026-02-30"},
            {"text": 42},
            {"running": True},
        ]
        for index, payload in enumerate(invalid_payloads):
            with self.subTest(payload=payload):
                result = self.apply(
                    self.proposal(f"mutation-invalid-{index}", payload=payload)
                )
                self.assertEqual(result["outcome"], "conflict")
                self.assertEqual(result["reason"], "invalid_payload")
        row = self.conn.execute(
            """
            SELECT text, flagged, in_progress, effort, deadline, sync_revision
            FROM todos WHERE stable_uuid='todo-1'
            """
        ).fetchone()
        self.assertEqual(tuple(row), ("Before", 0, 0, None, None, 0))

    def test_stale_status_edit_preserves_canonical_status(self):
        self.apply(
            self.proposal("mutation-flag", payload={"flagged": True})
        )
        result = self.apply(
            self.proposal(
                "mutation-stale-flag",
                base_revision=0,
                payload={"flagged": False, "effort": 13},
            )
        )
        row = self.conn.execute(
            "SELECT flagged, effort FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()
        self.assertEqual(result["outcome"], "conflict")
        self.assertEqual(result["reason"], "stale_revision")
        self.assertEqual(tuple(row), (1, None))

    def test_project_structure_edit_applies_complete_sibling_group(self):
        self.seed_structure_todos()
        proposal = self.structure_proposal(
            "mutation-structure",
            [
                {
                    "stable_id": "todo-2",
                    "parent_stable_id": None,
                    "display_order": 0,
                    "for_later": False,
                },
                {
                    "stable_id": "todo-1",
                    "parent_stable_id": None,
                    "display_order": 10,
                    "for_later": False,
                },
            ],
        )
        first = self.apply(proposal)
        replay = self.apply(proposal)
        project = self.conn.execute(
            """
            SELECT sync_revision, sync_structure_revision
            FROM projects WHERE stable_uuid='project-1'
            """
        ).fetchone()
        roots = self.conn.execute(
            """
            SELECT stable_uuid, display_order FROM todos
            WHERE project_id=1 AND parent_id IS NULL
            ORDER BY display_order
            """
        ).fetchall()
        self.assertEqual(first, replay)
        self.assertEqual(first["outcome"], "accept")
        self.assertEqual(first["canonical_revision"], 1)
        self.assertEqual(first["canonical_structure_revision"], 1)
        self.assertEqual(tuple(project), (1, 1))
        self.assertEqual(
            [(row["stable_uuid"], row["display_order"]) for row in roots],
            [("todo-2", 0), ("todo-1", 10)],
        )

    def test_project_structure_edit_can_reparent_within_project(self):
        self.seed_structure_todos()
        result = self.apply(
            self.structure_proposal(
                "mutation-reparent",
                [
                    {
                        "stable_id": "todo-1",
                        "parent_stable_id": None,
                        "display_order": 0,
                        "for_later": False,
                    },
                    {
                        "stable_id": "todo-3",
                        "parent_stable_id": "todo-1",
                        "display_order": 0,
                        "for_later": False,
                    },
                    {
                        "stable_id": "todo-2",
                        "parent_stable_id": "todo-1",
                        "display_order": 10,
                        "for_later": False,
                    },
                ],
            )
        )
        moved = self.conn.execute(
            """
            SELECT parent.stable_uuid AS parent_uuid, child.display_order
            FROM todos child JOIN todos parent ON parent.id=child.parent_id
            WHERE child.stable_uuid='todo-2'
            """
        ).fetchone()
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(tuple(moved), ("todo-1", 10))

    def test_structure_edit_cascades_root_later_state_to_descendants(self):
        self.seed_structure_todos()
        result = self.apply(
            self.structure_proposal(
                "mutation-later-root",
                [
                    {
                        "stable_id": "todo-1",
                        "parent_stable_id": None,
                        "display_order": 0,
                        "for_later": True,
                    },
                    {
                        "stable_id": "todo-2",
                        "parent_stable_id": None,
                        "display_order": 0,
                        "for_later": False,
                    },
                ],
            )
        )
        child_later = self.conn.execute(
            "SELECT for_later FROM todos WHERE stable_uuid='todo-3'"
        ).fetchone()["for_later"]
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(child_later, 1)

    def test_structure_edit_ignores_completed_and_other_root_section(self):
        self.seed_structure_todos()
        now = "2026-08-09T20:00:00+00:00"
        self.conn.executemany(
            """
            INSERT INTO todos (
                project_id, text, display_order, completed, for_later,
                created_at, updated_at, stable_uuid
            ) VALUES (1, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                ("Completed root", 0, 1, 0, now, now, "todo-completed"),
                ("Later root", 0, 0, 1, now, now, "todo-later"),
            ],
        )
        result = self.apply(
            self.structure_proposal(
                "mutation-visible-roots-only",
                [
                    {
                        "stable_id": "todo-2",
                        "parent_stable_id": None,
                        "display_order": 0,
                        "for_later": False,
                    },
                    {
                        "stable_id": "todo-1",
                        "parent_stable_id": None,
                        "display_order": 10,
                        "for_later": False,
                    },
                ],
            )
        )
        rows = self.conn.execute(
            """
            SELECT stable_uuid, display_order, completed, for_later
            FROM todos
            WHERE stable_uuid IN (
                'todo-1', 'todo-2', 'todo-completed', 'todo-later'
            )
            ORDER BY stable_uuid
            """
        ).fetchall()
        by_id = {row["stable_uuid"]: tuple(row)[1:] for row in rows}
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(by_id["todo-1"], (10, 0, 0))
        self.assertEqual(by_id["todo-2"], (0, 0, 0))
        self.assertEqual(by_id["todo-completed"], (0, 1, 0))
        self.assertEqual(by_id["todo-later"], (0, 0, 1))

    def test_structure_edit_preserves_completed_ancestor_for_open_children(self):
        now = "2026-08-09T20:00:00+00:00"
        parent_id = self.conn.execute(
            """
            INSERT INTO todos (
                project_id, text, display_order, completed,
                created_at, updated_at, stable_uuid
            ) VALUES (1, 'Completed parent', 0, 1, ?, ?, 'done-parent')
            """,
            (now, now),
        ).lastrowid
        self.conn.executemany(
            """
            INSERT INTO todos (
                project_id, parent_id, text, display_order,
                created_at, updated_at, stable_uuid
            ) VALUES (1, ?, ?, ?, ?, ?, ?)
            """,
            [
                (parent_id, "Child A", 0, now, now, "child-a"),
                (parent_id, "Child B", 10, now, now, "child-b"),
            ],
        )

        result = self.apply(
            self.structure_proposal(
                "mutation-completed-ancestor",
                [
                    {
                        "stable_id": "child-b",
                        "parent_stable_id": "done-parent",
                        "display_order": 0,
                        "for_later": False,
                    },
                    {
                        "stable_id": "child-a",
                        "parent_stable_id": "done-parent",
                        "display_order": 10,
                        "for_later": False,
                    },
                ],
            )
        )

        self.assertEqual(result["outcome"], "accept")
        rows = self.conn.execute(
            """
            SELECT stable_uuid, display_order FROM todos
            WHERE stable_uuid IN ('child-a', 'child-b')
            ORDER BY display_order
            """
        ).fetchall()
        self.assertEqual(
            [(row["stable_uuid"], row["display_order"]) for row in rows],
            [("child-b", 0), ("child-a", 10)],
        )

    def test_stale_structure_revision_preserves_hierarchy(self):
        self.seed_structure_todos()
        self.conn.execute(
            """
            UPDATE projects
            SET sync_revision=1, sync_structure_revision=1
            WHERE stable_uuid='project-1'
            """
        )
        result = self.apply(
            self.structure_proposal(
                "mutation-stale-structure",
                [
                    {
                        "stable_id": "todo-2",
                        "parent_stable_id": None,
                        "display_order": 0,
                        "for_later": False,
                    },
                    {
                        "stable_id": "todo-1",
                        "parent_stable_id": None,
                        "display_order": 10,
                        "for_later": False,
                    },
                ],
                base_revision=1,
                base_structure_revision=0,
            )
        )
        order = self.conn.execute(
            "SELECT display_order FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()["display_order"]
        self.assertEqual(result["outcome"], "conflict")
        self.assertEqual(result["reason"], "stale_structure_revision")
        self.assertEqual(order, 0)

    def test_invalid_structure_payloads_do_not_partially_apply(self):
        self.seed_structure_todos()
        now = "2026-08-09T20:00:00+00:00"
        self.conn.execute(
            """
            INSERT INTO projects (
                name, category, created_at, updated_at, stable_uuid
            ) VALUES ('Other', 'side_project', ?, ?, 'project-2')
            """,
            (now, now),
        )
        self.conn.execute(
            """
            INSERT INTO todos (
                project_id, text, created_at, updated_at, stable_uuid
            ) VALUES (2, 'Outside', ?, ?, 'outside-project')
            """,
            (now, now),
        )
        invalid_updates = [
            [
                {
                    "stable_id": "todo-1",
                    "parent_stable_id": "todo-3",
                    "display_order": 0,
                    "for_later": False,
                },
                {
                    "stable_id": "todo-3",
                    "parent_stable_id": "todo-1",
                    "display_order": 0,
                    "for_later": False,
                },
                {
                    "stable_id": "todo-2",
                    "parent_stable_id": None,
                    "display_order": 0,
                    "for_later": False,
                },
            ],
            [
                {
                    "stable_id": "todo-1",
                    "parent_stable_id": None,
                    "display_order": 0,
                    "for_later": False,
                }
            ],
            [
                {
                    "stable_id": "todo-2",
                    "parent_stable_id": "outside-project",
                    "display_order": 0,
                    "for_later": False,
                },
                {
                    "stable_id": "todo-1",
                    "parent_stable_id": None,
                    "display_order": 10,
                    "for_later": False,
                },
            ],
        ]
        for index, updates in enumerate(invalid_updates):
            with self.subTest(index=index):
                result = self.apply(
                    self.structure_proposal(
                        f"mutation-invalid-structure-{index}",
                        updates,
                    )
                )
                self.assertEqual(result["outcome"], "conflict")
                self.assertEqual(result["reason"], "invalid_payload")
        project = self.conn.execute(
            """
            SELECT sync_revision, sync_structure_revision
            FROM projects WHERE stable_uuid='project-1'
            """
        ).fetchone()
        self.assertEqual(tuple(project), (0, 0))

    def test_structure_transaction_rollback_restores_rows_and_counters(self):
        self.seed_structure_todos()
        self.conn.execute("BEGIN")
        sync_recovery.apply_mutation(
            self.conn,
            entity_kind="project",
            mutation=self.structure_proposal(
                "mutation-structure-rollback",
                [
                    {
                        "stable_id": "todo-2",
                        "parent_stable_id": None,
                        "display_order": 0,
                        "for_later": False,
                    },
                    {
                        "stable_id": "todo-1",
                        "parent_stable_id": None,
                        "display_order": 10,
                        "for_later": False,
                    },
                ],
            ),
        )
        self.conn.execute("ROLLBACK")
        project = self.conn.execute(
            """
            SELECT sync_revision, sync_structure_revision
            FROM projects WHERE stable_uuid='project-1'
            """
        ).fetchone()
        order = self.conn.execute(
            "SELECT display_order FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()["display_order"]
        self.assertEqual(tuple(project), (0, 0))
        self.assertEqual(order, 0)
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM sync_mutations").fetchone()[0],
            0,
        )

    def test_project_tombstone_defeats_structure_edit(self):
        self.conn.execute("BEGIN")
        import sync_tombstones
        sync_tombstones.delete_project(self.conn, 1)
        self.conn.execute("COMMIT")
        result = self.apply(
            self.structure_proposal(
                "mutation-structure-deleted-project",
                [
                    {
                        "stable_id": "todo-1",
                        "parent_stable_id": None,
                        "display_order": 0,
                        "for_later": False,
                    }
                ],
                base_revision=1,
            )
        )
        self.assertEqual(result["outcome"], "conflict")
        self.assertEqual(result["reason"], "entity_deleted")

    def test_launch_revision_rekey_is_bounded_and_idempotent(self):
        db._migrate_rekey_schema2_launch_revisions(self.conn)
        db._migrate_rekey_schema2_launch_revisions(self.conn)
        project_revision = self.conn.execute(
            "SELECT sync_revision FROM projects WHERE stable_uuid='project-1'"
        ).fetchone()["sync_revision"]
        todo_revision = self.conn.execute(
            "SELECT sync_revision FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()["sync_revision"]
        self.assertEqual(project_revision, 1)
        self.assertEqual(todo_revision, 1)

        self.conn.execute(
            """
            INSERT INTO todos (
                project_id, text, created_at, updated_at, stable_uuid
            ) VALUES (1, 'Future', ?, ?, 'todo-future')
            """,
            (
                "2026-08-13T19:40:00+00:00",
                "2026-08-13T19:40:00+00:00",
            ),
        )
        db._migrate_rekey_schema2_launch_revisions(self.conn)
        future_revision = self.conn.execute(
            "SELECT sync_revision FROM todos WHERE stable_uuid='todo-future'"
        ).fetchone()["sync_revision"]
        self.assertEqual(future_revision, 0)

    def test_create_top_level_todo_is_idempotent(self):
        proposal = MutationProposal(
            schema_version=2,
            mutation_id="mutation-create",
            device_id="device-a",
            entity_id="todo-created",
            entity_kind=EntityKind.TODO,
            operation=MutationOperation.CREATE,
            base_revision=0,
            proposed_payload=json.dumps({
                "project_stable_id": "project-1",
                "text": "Created on iPhone",
            }, sort_keys=True),
        )
        first = self.apply(proposal)
        second = self.apply(proposal)
        self.assertEqual(first, second)
        self.assertEqual(first["canonical_revision"], 0)
        row = self.conn.execute(
            "SELECT text, parent_id, sync_revision FROM todos "
            "WHERE stable_uuid='todo-created'"
        ).fetchone()
        self.assertEqual(tuple(row), ("Created on iPhone", None, 0))

    def test_create_rejects_missing_project_without_inserting(self):
        proposal = MutationProposal(
            schema_version=2,
            mutation_id="mutation-bad-create",
            device_id="device-a",
            entity_id="todo-bad",
            entity_kind=EntityKind.TODO,
            operation=MutationOperation.CREATE,
            base_revision=0,
            proposed_payload=json.dumps({
                "project_stable_id": "missing",
                "text": "No project",
            }, sort_keys=True),
        )
        result = self.apply(proposal)
        self.assertEqual(result["outcome"], "conflict")
        self.assertEqual(result["reason"], "invalid_payload")

    def test_stale_edit_preserves_canonical_and_records_actionable_conflict(self):
        self.apply(self.proposal("mutation-1"))
        result = self.apply(
            self.proposal("mutation-2", base_revision=0, text="Stale")
        )
        self.assertEqual(result["outcome"], "conflict")
        self.assertEqual(result["reason"], "stale_revision")
        self.assertEqual(
            self.conn.execute(
                "SELECT text FROM todos WHERE stable_uuid='todo-1'"
            ).fetchone()["text"],
            "After",
        )
        conflict = sync_recovery.list_conflicts(self.conn)[0]
        self.assertEqual(conflict["proposed_payload"]["text"], "Stale")
        self.assertEqual(conflict["canonical_payload"]["text"], "After")

    def test_mutation_id_reuse_does_not_replace_immutable_result(self):
        original = self.apply(self.proposal("mutation-1"))
        reused = self.apply(self.proposal("mutation-1", text="Different"))
        self.assertEqual(reused["reason"], "mutation_id_reuse")
        stored = sync_recovery.list_results(self.conn)
        self.assertEqual(stored, [original])

    def test_transaction_rollback_leaves_no_partial_acknowledgement(self):
        self.conn.execute("BEGIN")
        sync_recovery.apply_mutation(
            self.conn,
            entity_kind="todo",
            mutation=self.proposal("mutation-crash"),
        )
        self.conn.execute("ROLLBACK")
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM sync_mutations").fetchone()[0],
            0,
        )
        row = self.conn.execute(
            "SELECT text, sync_revision FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()
        self.assertEqual((row["text"], row["sync_revision"]), ("Before", 0))

    def test_delete_mutation_tombstones_subtree_and_bumps_project_once(self):
        self.seed_structure_todos()
        deleted = self.apply(
            self.proposal(
                "mutation-delete",
                operation=MutationOperation.DELETE,
            )
        )
        replay = self.apply(
            self.proposal(
                "mutation-delete",
                operation=MutationOperation.DELETE,
            )
        )
        self.assertEqual(deleted, replay)
        self.assertEqual(deleted["outcome"], "accept")
        self.assertEqual(deleted["canonical_revision"], 1)
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM todos WHERE stable_uuid IN ('todo-1','todo-3')"
            ).fetchone()[0],
            0,
        )
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM sync_tombstones "
                "WHERE stable_uuid IN ('todo-1','todo-3') AND restored_at IS NULL"
            ).fetchone()[0],
            2,
        )
        project = self.conn.execute(
            "SELECT sync_revision, sync_structure_revision FROM projects WHERE id=1"
        ).fetchone()
        self.assertEqual(tuple(project), (1, 1))

    def test_stale_delete_preserves_live_subtree(self):
        self.seed_structure_todos()
        self.conn.execute("UPDATE todos SET text='Mac newer' WHERE id=1")
        deleted = self.apply(
            self.proposal(
                "mutation-stale-delete",
                operation=MutationOperation.DELETE,
            )
        )
        self.assertEqual(deleted["outcome"], "conflict")
        self.assertEqual(deleted["reason"], "stale_revision")
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM todos WHERE stable_uuid IN ('todo-1','todo-3')"
            ).fetchone()[0],
            2,
        )

    def test_project_delete_mutation_remains_disabled(self):
        proposal = MutationProposal(
            schema_version=2,
            mutation_id="mutation-project-delete",
            device_id="device-a",
            entity_id="project-1",
            entity_kind=EntityKind.PROJECT,
            operation=MutationOperation.DELETE,
            base_revision=0,
        )
        deleted = self.apply(proposal)
        self.assertEqual(deleted["outcome"], "conflict")
        self.assertEqual(deleted["reason"], "runtime_operation_not_enabled")
        self.assertIsNotNone(
            self.conn.execute(
                "SELECT id FROM projects WHERE stable_uuid='project-1'"
            ).fetchone()
        )

    def test_delete_transaction_rollback_restores_subtree_and_counters(self):
        self.seed_structure_todos()
        self.conn.execute("BEGIN")
        sync_recovery.apply_mutation(
            self.conn,
            entity_kind="todo",
            mutation=self.proposal(
                "mutation-delete-rollback",
                operation=MutationOperation.DELETE,
            ),
        )
        self.conn.execute("ROLLBACK")
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM todos").fetchone()[0],
            3,
        )
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM sync_tombstones").fetchone()[0],
            0,
        )
        project = self.conn.execute(
            "SELECT sync_revision, sync_structure_revision FROM projects WHERE id=1"
        ).fetchone()
        self.assertEqual(tuple(project), (0, 0))
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM sync_results").fetchone()[0],
            0,
        )

    def test_explicit_resurrection_advances_revision(self):
        self.conn.execute("BEGIN")
        import sync_tombstones
        sync_tombstones.delete_todo_tree(self.conn, 1)
        self.conn.execute("COMMIT")
        resurrected = self.apply(
            self.proposal(
                "mutation-resurrect",
                base_revision=1,
                operation=MutationOperation.RESURRECT,
            )
        )
        self.assertEqual(resurrected["outcome"], "accept")
        self.assertEqual(resurrected["canonical_revision"], 2)
        self.assertEqual(
            self.conn.execute(
                "SELECT sync_revision FROM todos WHERE stable_uuid='todo-1'"
            ).fetchone()["sync_revision"],
            2,
        )

    def test_phone_undo_of_a_delete_restores_the_tree_parents_first(self):
        """Shake to undo on the phone (Agenda todo 2634): after its delete,
        the phone resurrects the todo, then its sub-items, each at its
        tombstone revision. Everything comes back as it was."""
        self.seed_structure_todos()
        self.conn.execute(
            "UPDATE todos SET notes = 'Kept notes', in_progress = 1, "
            "flagged = 1, display_order = 30 WHERE stable_uuid = 'todo-1'"
        )
        before = {
            row["stable_uuid"]: dict(row)
            for row in self.conn.execute("SELECT * FROM todos")
        }
        root_revision = before["todo-1"]["sync_revision"]
        child_revision = before["todo-3"]["sync_revision"]

        def mutation(mutation_id, entity_id, operation, base_revision):
            return MutationProposal(
                schema_version=2,
                mutation_id=mutation_id,
                device_id="device-a",
                entity_id=entity_id,
                operation=operation,
                base_revision=base_revision,
                entity_kind=EntityKind.TODO,
            )

        deleted = self.apply(
            mutation("delete", "todo-1", MutationOperation.DELETE, root_revision)
        )
        self.assertEqual(deleted["outcome"], "accept")
        self.assertIsNone(self.conn.execute(
            "SELECT 1 FROM todos WHERE stable_uuid IN ('todo-1', 'todo-3')"
        ).fetchone())

        # A sub-item can't come back before its parent.
        early = self.apply(mutation(
            "child-first", "todo-3", MutationOperation.RESURRECT, child_revision + 1
        ))
        self.assertEqual(early["outcome"], "conflict")

        root = self.apply(mutation(
            "root", "todo-1", MutationOperation.RESURRECT, root_revision + 1
        ))
        self.assertEqual(root["outcome"], "accept")
        self.assertEqual(root["canonical_revision"], root_revision + 2)
        child = self.apply(mutation(
            "child", "todo-3", MutationOperation.RESURRECT, child_revision + 1
        ))
        self.assertEqual(child["outcome"], "accept")

        after = {
            row["stable_uuid"]: dict(row)
            for row in self.conn.execute("SELECT * FROM todos")
        }
        for stable_id in ("todo-1", "todo-3"):
            for column in (
                "text", "notes", "in_progress", "flagged", "completed",
                "display_order", "created_at",
            ):
                self.assertEqual(
                    after[stable_id][column], before[stable_id][column], column
                )
        self.assertEqual(after["todo-3"]["parent_id"], after["todo-1"]["id"])
        self.assertIsNone(self.conn.execute(
            "SELECT 1 FROM sync_tombstones WHERE restored_at IS NULL"
        ).fetchone())



class SameDeviceChainTests(unittest.TestCase):
    """A phone sends several edits to one todo before the Mac confirms any.

    Each carries a rising device_sequence, the same base revision, and every
    field the phone still has unconfirmed for that todo.
    """

    # The scratch database and helpers, without re-running those tests.
    setUp = SyncRecoveryScratchTests.setUp
    tearDown = SyncRecoveryScratchTests.tearDown
    proposal = SyncRecoveryScratchTests.proposal
    apply = SyncRecoveryScratchTests.apply

    def chained(self, mutation_id, sequence, payload, *, base=0, device="device-a"):
        return MutationProposal(
            schema_version=2,
            mutation_id=mutation_id,
            device_id=device,
            entity_id="todo-1",
            operation=MutationOperation.SCALAR_EDIT,
            base_revision=base,
            proposed_payload=json.dumps(payload, sort_keys=True),
            device_sequence=sequence,
        )

    def row(self):
        return self.conn.execute(
            "SELECT in_progress, flagged, completed, completed_at IS NOT NULL "
            "AS stamped, sync_revision FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()

    START = {"in_progress": True, "flagged": False, "awaiting_review": False}
    COMPLETE = {
        "in_progress": False, "flagged": False, "awaiting_review": False,
        "completed": True,
    }

    def test_start_then_complete_in_order_both_apply(self):
        first = self.apply(self.chained("m1", 1, self.START))
        second = self.apply(self.chained("m2", 2, self.COMPLETE))
        self.assertEqual(first["outcome"], "accept")
        self.assertEqual(second["outcome"], "accept")
        self.assertEqual(second["canonical_revision"], 2)
        self.assertEqual(tuple(self.row()), (0, 0, 1, 1, 2))
        self.assertEqual(sync_recovery.list_conflicts(self.conn), [])

    def test_later_edit_first_then_earlier_is_superseded(self):
        second = self.apply(self.chained("m2", 2, self.COMPLETE))
        first = self.apply(self.chained("m1", 1, self.START))
        self.assertEqual(second["outcome"], "accept")
        self.assertEqual(first["outcome"], "idempotent")
        self.assertEqual(first["reason"], "superseded")
        self.assertEqual(first["canonical_revision"], 1)
        # The earlier start did not reopen the completed todo.
        self.assertEqual(tuple(self.row()), (0, 0, 1, 1, 1))
        self.assertEqual(sync_recovery.list_conflicts(self.conn), [])
        # A replay returns the same stored answer.
        self.assertEqual(self.apply(self.chained("m1", 1, self.START)), first)

    def test_three_edits_chain(self):
        self.apply(self.chained("m1", 1, self.START))
        self.apply(self.chained("m2", 2, self.COMPLETE))
        third = self.apply(
            self.chained("m3", 3, {**self.COMPLETE, "completed": False})
        )
        self.assertEqual(third["outcome"], "accept")
        self.assertEqual(tuple(self.row()), (0, 0, 0, 0, 3))

    def test_mac_edit_to_a_field_it_sets_in_between_is_a_conflict(self):
        self.apply(self.chained("m1", 1, self.START))
        self.conn.execute("UPDATE todos SET flagged = 1 WHERE stable_uuid='todo-1'")
        second = self.apply(self.chained("m2", 2, self.COMPLETE))
        self.assertEqual(second["outcome"], "conflict")
        self.assertEqual(second["reason"], "stale_revision")
        self.assertEqual(tuple(self.row())[2], 0)

    def test_mac_edit_to_a_field_it_sets_first_is_a_conflict(self):
        self.conn.execute("UPDATE todos SET flagged = 1 WHERE stable_uuid='todo-1'")
        result = self.apply(self.chained("m1", 1, self.START))
        self.assertEqual(result["reason"], "stale_revision")

    def test_another_devices_edit_in_between_is_a_conflict(self):
        self.apply(self.chained("other", 50, {"flagged": True}, device="device-b"))
        result = self.apply(self.chained("m1", 1, self.START))
        self.assertEqual(result["outcome"], "conflict")
        self.assertEqual(result["reason"], "stale_revision")

    def test_another_devices_later_sequence_does_not_supersede(self):
        self.apply(self.chained("other", 50, {"flagged": True}, device="device-b"))
        result = self.apply(self.chained("m1", 1, self.START, base=1))
        self.assertEqual(result["outcome"], "accept")

    def test_edit_without_sequence_conflicts_on_the_same_field(self):
        self.apply(self.chained("m1", 1, self.START))
        legacy = self.apply(
            self.proposal("m2", base_revision=0, payload={"in_progress": False})
        )
        self.assertEqual(legacy["reason"], "stale_revision")

    def test_chain_needs_sequenced_predecessors(self):
        # The intervening edit came from this device but without a sequence
        # (an older build), so it can't be ordered: conflict.
        self.apply(self.proposal("m1", payload=self.START))
        result = self.apply(self.chained("m2", 2, self.COMPLETE))
        self.assertEqual(result["reason"], "stale_revision")

    def test_conflicted_later_edit_does_not_supersede(self):
        self.conn.execute("UPDATE todos SET flagged = 1 WHERE stable_uuid='todo-1'")
        later = self.apply(self.chained("m2", 2, self.COMPLETE))
        self.assertEqual(later["outcome"], "conflict")
        earlier = self.apply(self.chained("m1", 1, self.START, base=1))
        self.assertEqual(earlier["outcome"], "accept")

    def test_sequence_is_part_of_the_replay_fingerprint(self):
        first = self.apply(self.chained("m1", 1, self.START))
        reused = self.apply(self.chained("m1", 2, self.START))
        self.assertEqual(first["outcome"], "accept")
        self.assertEqual(reused["reason"], "mutation_id_reuse")

    def test_api_model_accepts_device_sequence(self):
        mutation = sync_recovery.proposal_from_dict(
            {
                "schema_version": 2,
                "mutation_id": "m1",
                "device_id": "device-a",
                "entity_id": "todo-1",
                "operation": "scalar_edit",
                "base_revision": 0,
                "proposed_payload": "{}",
                "device_sequence": 7,
            }
        )
        self.assertEqual(mutation.device_sequence, 7)
        with self.assertRaises(ValueError):
            sync_recovery.proposal_from_dict(
                {
                    "schema_version": 2, "mutation_id": "m1",
                    "device_id": "d", "entity_id": "t",
                    "operation": "scalar_edit", "base_revision": 0,
                    "device_sequence": "7",
                }
            )



class FieldLevelConflictTests(unittest.TestCase):
    """A stale phone edit conflicts only when something since its base set
    a field it would change (sync_recovery.stale_gap)."""

    setUp = SyncRecoveryScratchTests.setUp
    tearDown = SyncRecoveryScratchTests.tearDown
    proposal = SyncRecoveryScratchTests.proposal
    apply = SyncRecoveryScratchTests.apply
    chained = SameDeviceChainTests.chained
    row = SameDeviceChainTests.row
    START = SameDeviceChainTests.START
    COMPLETE = SameDeviceChainTests.COMPLETE

    def mac(self, assignments):
        self.conn.execute(f"UPDATE todos SET {assignments} WHERE stable_uuid='todo-1'")

    def logged(self):
        return [
            (r["revision"], r["fields"])
            for r in self.conn.execute(
                "SELECT revision, fields FROM sync_revision_fields "
                "WHERE entity_uuid='todo-1' ORDER BY revision"
            )
        ]

    def test_each_revision_records_what_it_changed(self):
        self.mac("notes = '[{\"text\": \"agent note\"}]'")
        self.apply(self.chained("m1", 1, self.START, base=1))
        self.mac("text = 'Renamed', display_order = 5")
        self.assertEqual(
            self.logged(),
            [(1, "notes"), (2, "in_progress"), (3, "text,display_order")],
        )

    def test_agent_note_since_base_does_not_block_a_status_change(self):
        # The 2026-12-13 phone test: the todo was created, an agent's note
        # bumped it, and every tap on the phone (made on the first revision)
        # came back a conflict.
        self.mac("notes = '[{\"text\": \"agent note\"}]'")
        result = self.apply(self.chained("m1", 1, self.COMPLETE))
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(result["canonical_revision"], 2)
        row = self.conn.execute(
            "SELECT completed, notes FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()
        self.assertEqual(row["completed"], 1)
        self.assertIn("agent note", row["notes"])
        self.assertEqual(sync_recovery.list_conflicts(self.conn), [])

    def test_mac_rename_and_move_do_not_block_a_status_change(self):
        self.mac("text = 'Renamed on the Mac'")
        self.mac("display_order = 40")
        result = self.apply(self.chained("m1", 1, self.START))
        self.assertEqual(result["outcome"], "accept")
        row = self.conn.execute(
            "SELECT text, in_progress FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()
        self.assertEqual(tuple(row), ("Renamed on the Mac", 1))

    def test_mac_status_change_blocks_a_different_phone_status(self):
        self.mac("completed = 1, completed_at = '2026-12-13T00:00:00+00:00'")
        result = self.apply(self.chained("m1", 1, self.START))
        self.assertEqual(result["reason"], "stale_revision")
        self.assertEqual(tuple(self.row())[:3], (0, 0, 1))

    def test_status_fields_count_as_one(self):
        # Flagged on the Mac, completed on the phone: completing clears the
        # flag, so the two meet even though the columns differ.
        self.mac("flagged = 1")
        result = self.apply(self.chained("m1", 1, {"completed": True}))
        self.assertEqual(result["reason"], "stale_revision")
        # A status change on the phone still passes a Mac edit elsewhere.
        self.mac("effort = 5")
        later = self.apply(self.chained("m2", 2, {"in_progress": True}, base=1))
        self.assertEqual(later["outcome"], "accept")
        # And the same field on both sides is a conflict.
        self.mac("effort = 8")
        effort = self.apply(self.chained("m3", 3, {"effort": 3}, base=3))
        self.assertEqual(effort["reason"], "stale_revision")

    def test_both_sides_making_the_same_change_is_fine(self):
        self.mac("completed = 1, completed_at = '2026-12-13T00:00:00+00:00'")
        result = self.apply(
            self.chained("m1", 1, {"completed": True, "in_progress": False})
        )
        self.assertEqual(result["outcome"], "accept")

    def test_phone_text_edit_conflicts_with_mac_text_edit(self):
        self.mac("text = 'Mac words'")
        result = self.apply(self.proposal("m1", base_revision=0, text="Phone words"))
        self.assertEqual(result["reason"], "stale_revision")

    def test_revision_with_no_record_stays_a_conflict(self):
        self.mac("notes = '[]'")
        self.conn.execute("DELETE FROM sync_revision_fields")
        result = self.apply(self.chained("m1", 1, self.START))
        self.assertEqual(result["reason"], "stale_revision")

    def test_unsequenced_edit_across_an_unrelated_change(self):
        # An older phone build (no device_sequence) benefits too.
        self.mac("deadline = '2027-01-01'")
        result = self.apply(self.proposal("m1", base_revision=0, payload=self.START))
        self.assertEqual(result["outcome"], "accept")

    def test_chain_with_an_agent_note_in_between(self):
        self.apply(self.chained("m1", 1, self.START))
        self.mac("notes = '[{\"text\": \"agent note\"}]'")
        second = self.apply(self.chained("m2", 2, self.COMPLETE))
        self.assertEqual(second["outcome"], "accept")
        self.assertEqual(tuple(self.row()), (0, 0, 1, 1, 3))

    def test_delete_and_structure_mutations_keep_the_exact_rule(self):
        self.mac("notes = '[]'")
        deleted = self.apply(
            self.proposal("d1", base_revision=0, operation=MutationOperation.DELETE)
        )
        self.assertEqual(deleted["reason"], "stale_revision")


class HeldPhoneEditTests(unittest.TestCase):
    """Changes the phone made to a todo before the Mac had it: one it added,
    or one it brought back with shake to undo (Agenda todo 2634).

    The phone holds them until the Mac has confirmed the create or
    resurrect, then sends one merged, sequenced scalar edit against the
    revision the Mac confirmed (ios HeldEditTests builds these mutations).
    Whatever order the rest arrives in, the Mac ends where the phone shows,
    with no conflicts.
    """

    setUp = SyncRecoveryScratchTests.setUp
    tearDown = SyncRecoveryScratchTests.tearDown
    apply = SyncRecoveryScratchTests.apply
    seed_structure_todos = SyncRecoveryScratchTests.seed_structure_todos

    START = {"in_progress": True, "flagged": False, "awaiting_review": False}
    COMPLETE = {
        "completed": True, "in_progress": False, "flagged": False,
        "awaiting_review": False,
    }

    def mutation(self, mutation_id, entity_id, operation, base, payload=None, sequence=None):
        return MutationProposal(
            schema_version=2,
            mutation_id=mutation_id,
            device_id="phone",
            entity_id=entity_id,
            operation=operation,
            base_revision=base,
            proposed_payload=json.dumps(payload, sort_keys=True)
            if payload is not None else None,
            entity_kind=EntityKind.TODO,
            device_sequence=sequence,
        )

    def create(self, mutation_id="create", entity_id="new-todo"):
        return self.mutation(
            mutation_id, entity_id, MutationOperation.CREATE, 0,
            {"project_stable_id": "project-1", "text": "New"},
        )

    def edit(self, mutation_id, entity_id, base, payload, sequence):
        return self.mutation(
            mutation_id, entity_id, MutationOperation.SCALAR_EDIT, base, payload, sequence
        )

    def row(self, stable_id):
        return self.conn.execute(
            "SELECT text, completed, in_progress, flagged, awaiting_review, "
            "sync_revision FROM todos WHERE stable_uuid = ?",
            (stable_id,),
        ).fetchone()

    def conflicts(self):
        return self.conn.execute("SELECT COUNT(*) FROM sync_conflicts").fetchone()[0]

    def test_an_edit_ahead_of_its_create_is_refused(self):
        """Why the phone holds: CloudKit may deliver an edit before the
        create, and the Mac refuses an edit to a todo it doesn't have."""
        early = self.apply(self.edit("early", "new-todo", 0, self.START, 1))
        self.assertEqual(early["outcome"], "conflict")
        self.assertEqual(early["reason"], "entity_missing")

    def test_new_todo_started_and_completed_before_the_mac_added_it(self):
        created = self.apply(self.create())
        self.assertEqual(created["outcome"], "accept")
        self.assertEqual(created["canonical_revision"], 0)
        # Start then complete, held and merged into one edit.
        held = self.apply(self.edit("held", "new-todo", 0, self.COMPLETE, 1))
        self.assertEqual(held["outcome"], "accept")
        row = self.row("new-todo")
        self.assertEqual(
            (row["completed"], row["in_progress"], row["flagged"]), (1, 0, 0)
        )
        self.assertEqual(self.conflicts(), 0)

    def test_released_edit_and_a_later_one_land_in_either_order(self):
        for first_released in (True, False):
            with self.subTest(first_released=first_released):
                self.tearDown()
                self.setUp()
                self.apply(self.create())
                released = self.edit("released", "new-todo", 0, self.START, 1)
                later = self.edit("later", "new-todo", 0, self.COMPLETE, 2)
                for mutation in (
                    (released, later) if first_released else (later, released)
                ):
                    outcome = self.apply(mutation)["outcome"]
                    self.assertIn(outcome, ("accept", "idempotent"))
                row = self.row("new-todo")
                self.assertEqual((row["completed"], row["in_progress"]), (1, 0))
                self.assertEqual(self.conflicts(), 0)

    def test_an_edit_ahead_of_its_resurrect_is_refused(self):
        revision = self.row("todo-1")["sync_revision"]
        self.apply(self.mutation("delete", "todo-1", MutationOperation.DELETE, revision))
        early = self.apply(self.edit("early", "todo-1", revision + 1, self.START, 1))
        self.assertEqual(early["outcome"], "conflict")
        self.assertEqual(early["reason"], "entity_deleted")

    def test_restored_tree_with_held_edits_in_every_allowed_order(self):
        """Delete a todo with a sub-item, undo, start the todo and complete
        the sub-item before the Mac has them back. The phone sends the root's
        resurrect; once it's back, the sub-item's resurrect and the root's
        held edit (either order); once the sub-item is back, its edit."""
        self.seed_structure_todos()
        root_revision = self.row("todo-1")["sync_revision"]
        child_revision = self.row("todo-3")["sync_revision"]

        def plan():
            return {
                "delete": self.mutation(
                    "delete", "todo-1", MutationOperation.DELETE, root_revision
                ),
                "root back": self.mutation(
                    "root-back", "todo-1", MutationOperation.RESURRECT, root_revision + 1
                ),
                "child back": self.mutation(
                    "child-back", "todo-3", MutationOperation.RESURRECT, child_revision + 1
                ),
                "root edit": self.edit(
                    "root-edit", "todo-1", root_revision + 2, self.START, 1
                ),
                "child edit": self.edit(
                    "child-edit", "todo-3", child_revision + 2, self.COMPLETE, 2
                ),
            }

        orders = [
            ["child back", "root edit", "child edit"],
            ["root edit", "child back", "child edit"],
            ["child back", "child edit", "root edit"],
        ]
        for order in orders:
            with self.subTest(order=order):
                self.tearDown()
                self.setUp()
                self.seed_structure_todos()
                mutations = plan()
                for name in ["delete", "root back", *order]:
                    result = self.apply(mutations[name])
                    self.assertEqual(result["outcome"], "accept", (name, result))
                root, child = self.row("todo-1"), self.row("todo-3")
                self.assertEqual((root["in_progress"], root["completed"]), (1, 0))
                self.assertEqual((child["completed"], child["in_progress"]), (1, 0))
                self.assertEqual(self.conflicts(), 0)



class QueuedPhoneMoveTests(unittest.TestCase):
    """Moves the phone made while an earlier change to the same list was on
    its way to the Mac (Agenda todo 2634).

    The phone holds such a move, merging later ones into it, and sends one
    move once the earlier change is confirmed: fitted to the list as the Mac
    confirmed it, against the revisions that change left (ios
    QueuedStructureTests builds these mutations). The Mac ends where the
    phone shows with no conflicts; if the Mac's own list changed meanwhile,
    the held move is refused as stale like any other, and the Mac's change
    stays.
    """

    setUp_base = SyncRecoveryScratchTests.setUp
    tearDown = SyncRecoveryScratchTests.tearDown
    apply = SyncRecoveryScratchTests.apply

    def setUp(self):
        self.setUp_base()
        now = "2026-08-09T20:00:00+00:00"
        rows = [
            ("todo-2", None, 10, 0),
            ("todo-3", None, 20, 0),
            ("todo-sub", "todo-1", 0, 0),
            ("todo-later", None, 0, 1),
        ]
        for stable_id, parent, order, later in rows:
            parent_id = (
                self.conn.execute(
                    "SELECT id FROM todos WHERE stable_uuid = ?", (parent,)
                ).fetchone()[0]
                if parent
                else None
            )
            self.conn.execute(
                """
                INSERT INTO todos (
                    project_id, parent_id, text, display_order, for_later,
                    created_at, updated_at, stable_uuid
                ) VALUES (1, ?, ?, ?, ?, ?, ?, ?)
                """,
                (parent_id, stable_id, order, later, now, now, stable_id),
            )

    @staticmethod
    def update(stable_id, order, *, parent=None, later=False):
        return {
            "stable_id": stable_id,
            "parent_stable_id": parent,
            "display_order": order,
            "for_later": later,
        }

    def move(self, mutation_id, updates, base, device="phone"):
        return MutationProposal(
            schema_version=2,
            mutation_id=mutation_id,
            device_id=device,
            entity_id="project-1",
            entity_kind=EntityKind.PROJECT,
            operation=MutationOperation.STRUCTURE_EDIT,
            base_revision=base,
            base_structure_revision=base,
            proposed_payload=json.dumps({"updates": updates}, sort_keys=True),
        )

    def todo_mutation(self, mutation_id, entity_id, operation, payload=None):
        return MutationProposal(
            schema_version=2,
            mutation_id=mutation_id,
            device_id="phone",
            entity_id=entity_id,
            operation=operation,
            base_revision=0,
            proposed_payload=json.dumps(payload, sort_keys=True) if payload else None,
            entity_kind=EntityKind.TODO,
        )

    def board(self):
        return [
            tuple(row)
            for row in self.conn.execute(
                """
                SELECT t.stable_uuid, p.stable_uuid, t.display_order, t.for_later
                FROM todos t LEFT JOIN todos p ON p.id = t.parent_id
                WHERE t.sync_deleted_at IS NULL
                ORDER BY p.stable_uuid IS NOT NULL, p.stable_uuid, t.for_later,
                    t.display_order
                """
            )
        ]

    def conflicts(self):
        return self.conn.execute("SELECT COUNT(*) FROM sync_conflicts").fetchone()[0]

    def first_move(self):
        """The first move: todo-3 to the top of the main list."""
        return self.move("first", [
            self.update("todo-3", 0),
            self.update("todo-1", 10),
            self.update("todo-2", 20),
        ], 0)

    def test_a_held_move_goes_out_after_the_first_with_no_conflict(self):
        first = self.apply(self.first_move())
        self.assertEqual(first["outcome"], "accept")
        # Then todo-2 to Later, made while the first was on its way.
        held = self.apply(self.move("held", [
            self.update("todo-3", 0),
            self.update("todo-1", 10),
            self.update("todo-later", 0, later=True),
            self.update("todo-2", 10, later=True),
        ], 1))
        self.assertEqual(held["outcome"], "accept", held)
        self.assertEqual(self.board(), [
            ("todo-3", None, 0, 0), ("todo-1", None, 10, 0),
            ("todo-later", None, 0, 1), ("todo-2", None, 10, 1),
            ("todo-sub", "todo-1", 0, 0),
        ])
        self.assertEqual(self.conflicts(), 0)

    def test_the_same_move_sent_without_waiting_would_be_refused(self):
        """Why the phone holds it: sent against the list it saw, it reaches
        the Mac after the first and is stale."""
        self.apply(self.first_move())
        early = self.apply(self.move("early", [
            self.update("todo-1", 0),
            self.update("todo-3", 10),
            self.update("todo-later", 0, later=True),
            self.update("todo-2", 10, later=True),
        ], 0))
        self.assertEqual(early["outcome"], "conflict")

    def test_undo_then_drag_goes_out_as_one_move(self):
        """Move todo-1 (with its sub-item) to Later; undo; drag todo-3 to the
        top. The undo and the drag merge into one held move."""
        self.apply(self.move("to-later", [
            self.update("todo-2", 0),
            self.update("todo-3", 10),
            self.update("todo-later", 0, later=True),
            self.update("todo-1", 10, later=True),
        ], 0))
        self.assertEqual(
            self.conn.execute(
                "SELECT for_later FROM todos WHERE stable_uuid = 'todo-sub'"
            ).fetchone()[0],
            1,
        )
        held = self.apply(self.move("undo-and-drag", [
            self.update("todo-3", 0),
            self.update("todo-1", 10),
            self.update("todo-2", 20),
            self.update("todo-later", 0, later=True),
        ], 1))
        self.assertEqual(held["outcome"], "accept", held)
        self.assertEqual(self.board(), [
            ("todo-3", None, 0, 0), ("todo-1", None, 10, 0), ("todo-2", None, 20, 0),
            ("todo-later", None, 0, 1), ("todo-sub", "todo-1", 0, 0),
        ])
        self.assertEqual(self.conflicts(), 0)

    def test_a_new_todo_moved_before_the_mac_added_it(self):
        created = self.apply(self.todo_mutation(
            "create", "new-todo", MutationOperation.CREATE,
            {"project_stable_id": "project-1", "text": "New"},
        ))
        self.assertEqual(created["outcome"], "accept")
        moved = self.apply(self.move("held", [
            self.update("todo-1", 0),
            self.update("todo-2", 10),
            self.update("todo-3", 20),
            self.update("todo-later", 0, later=True),
            self.update("new-todo", 10, later=True),
        ], 1))
        self.assertEqual(moved["outcome"], "accept", moved)
        self.assertIn(("new-todo", None, 10, 1), self.board())
        self.assertEqual(self.conflicts(), 0)

    def test_a_new_todo_deleted_before_the_mac_added_it(self):
        self.apply(self.todo_mutation(
            "create", "new-todo", MutationOperation.CREATE,
            {"project_stable_id": "project-1", "text": "New"},
        ))
        deleted = self.apply(
            self.todo_mutation("delete", "new-todo", MutationOperation.DELETE)
        )
        self.assertEqual(deleted["outcome"], "accept", deleted)
        self.assertNotIn("new-todo", [row[0] for row in self.board()])
        self.assertEqual(self.conflicts(), 0)

    def test_a_mac_move_after_the_first_makes_the_held_move_a_conflict(self):
        self.apply(self.first_move())
        # On the Mac (another writer): todo-2 under todo-1.
        mac = self.apply(self.move("mac", [
            self.update("todo-3", 0),
            self.update("todo-1", 10),
            self.update("todo-sub", 0, parent="todo-1"),
            self.update("todo-2", 10, parent="todo-1"),
        ], 1, device="mac"))
        self.assertEqual(mac["outcome"], "accept", mac)
        # The held move goes out at the revisions after the first.
        held = self.apply(self.move("held", [
            self.update("todo-3", 0),
            self.update("todo-1", 10),
            self.update("todo-later", 0, later=True),
            self.update("todo-2", 10, later=True),
        ], 1))
        self.assertEqual(held["outcome"], "conflict")
        self.assertIn(("todo-2", "todo-1", 10, 0), self.board(), "the Mac's change stays")
        self.assertEqual(self.conflicts(), 1)

    def test_a_mac_move_before_the_first_refuses_it_and_the_phone_sends_no_more(self):
        mac = self.apply(self.move("mac", [
            self.update("todo-2", 0),
            self.update("todo-1", 10),
            self.update("todo-3", 20),
        ], 0, device="mac"))
        self.assertEqual(mac["outcome"], "accept")
        first = self.apply(self.first_move())
        self.assertEqual(first["outcome"], "conflict")
        self.assertEqual(first["reason"], "stale_revision")
        # The held move joins the refused one in Needs Review on the phone.
        self.assertEqual(
            [row[0] for row in self.board() if row[1] is None and not row[3]],
            ["todo-2", "todo-1", "todo-3"],
        )


class NoteEditTests(unittest.TestCase):
    """A phone adds and rewrites todo notes (the board order's note_edits)."""

    setUp = SyncRecoveryScratchTests.setUp
    tearDown = SyncRecoveryScratchTests.tearDown
    proposal = SyncRecoveryScratchTests.proposal
    apply = SyncRecoveryScratchTests.apply
    chained = SameDeviceChainTests.chained

    OLD = {"ts": "2026-12-01T10:00:00+00:00", "author": "agent", "text": "Old"}

    def set_notes(self, *notes):
        self.conn.execute(
            "UPDATE todos SET notes = ? WHERE stable_uuid='todo-1'", (json.dumps(notes),)
        )

    def notes(self):
        return json.loads(self.conn.execute(
            "SELECT notes FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()[0])

    def texts(self):
        return [note["text"] for note in self.notes()]

    def revision(self):
        return self.conn.execute(
            "SELECT sync_revision FROM todos WHERE stable_uuid='todo-1'"
        ).fetchone()[0]

    def note(self, id, text, original=None):
        value = {"id": id, "ts": "2026-12-31T12:00:00Z", "text": text}
        return {**value, "original": original} if original else value

    def test_a_new_note_goes_on_top(self):
        self.set_notes(self.OLD)
        result = self.apply(self.chained(
            "m1", 1, {"note_edits": [self.note("n1", " New ")]}, base=self.revision()))
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(self.notes(), [
            {"ts": "2026-12-31T12:00:00Z", "author": "human", "text": "New"}, self.OLD,
        ])

    def test_a_rewritten_note_keeps_its_place_time_and_author(self):
        top = {**self.OLD, "text": "Top"}
        self.set_notes(top, self.OLD)
        self.apply(self.chained(
            "m1", 1, {"note_edits": [self.note("n1", "Better", self.OLD)]}, base=self.revision()))
        self.assertEqual(self.notes(), [top, {**self.OLD, "text": "Better"}])

    def test_a_note_changed_here_meanwhile_keeps_both(self):
        self.set_notes(self.OLD)
        base = self.revision()
        self.set_notes({**self.OLD, "text": "Changed on the Mac"})
        result = self.apply(self.chained(
            "m1", 1, {"note_edits": [self.note("n1", "Changed on the phone", self.OLD)]}, base=base))
        self.assertEqual(result["outcome"], "accept", "a note change never conflicts")
        self.assertEqual(self.texts(), ["Changed on the phone", "Changed on the Mac"])

    def test_a_later_edit_carrying_it_again_makes_it_once(self):
        first = self.note("n1", "One")
        self.apply(self.chained("m1", 1, {"note_edits": [first]}))
        self.apply(self.chained(
            "m2", 2, {"note_edits": [first, self.note("n2", "Two")], "flagged": True}))
        self.assertEqual(self.texts(), ["Two", "One"])

    def test_carried_again_after_the_mac_changed_it_leaves_the_macs(self):
        first = self.note("n1", "One")
        self.apply(self.chained("m1", 1, {"note_edits": [first]}))
        self.set_notes({**self.notes()[0], "text": "Edited on the Mac"})
        result = self.apply(self.chained("m2", 2, {"note_edits": [first], "flagged": True}))
        self.assertEqual(result["outcome"], "accept")
        self.assertEqual(self.texts(), ["Edited on the Mac"])

    def test_out_of_order_makes_each_once(self):
        first = self.note("n1", "One")
        self.apply(self.chained("m2", 2, {"note_edits": [first, self.note("n2", "Two")]}))
        earlier = self.apply(self.chained("m1", 1, {"note_edits": [first]}))
        self.assertEqual(earlier["reason"], "superseded")
        self.assertEqual(self.texts(), ["Two", "One"])

    def test_rewriting_a_note_the_phone_just_added(self):
        first = self.note("n1", "One")
        again = self.note("n2", "One, better", {
            "ts": first["ts"], "author": "human", "text": "One"})
        self.apply(self.chained("m1", 1, {"note_edits": [first]}))
        self.apply(self.chained("m2", 2, {"note_edits": [first, again]}))
        self.assertEqual(self.texts(), ["One, better"])

    def test_malformed_note_edits_change_nothing(self):
        self.set_notes(self.OLD)
        for index, bad in enumerate([
            [], "x", [{}], [self.note("n", "  ")], [{**self.note("n", "a"), "extra": 1}],
            [{**self.note("n", "a"), "ts": "yesterday"}], [{**self.note("n", "a"), "original": "x"}],
            [self.note("n", "a" * 50_001)],
        ]):
            result = self.apply(self.chained(
                f"bad-{index}", index + 1, {"note_edits": bad}, base=self.revision()))
            self.assertEqual(result["reason"], "invalid_payload", bad)
        self.assertEqual(self.notes(), [self.OLD])


if __name__ == "__main__":
    unittest.main()
