"""The crypto-shredding trial's ledger (meeting_crypto_trial.py).

The native shadow worker is played here by FakeWorker: it "seals" by
copying each member's plaintext hash into a fake shadow under a fake
keychain, and checks by recomputing the digest from that copy. That is
enough to drive every path the ledger classifies (key loss, decryption
failure, the shred-time check, key sync from another device). The real
cryptography is tested in Swift (MeetingShadowTests).
"""

import asyncio
import hashlib
import json
import os
import sqlite3
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

import db
import main
import meeting_crypto_trial as trial
import meeting_shred
import meeting_store

SECRET = "the walrus password is gooseberry"
T0 = datetime(2026, 3, 1, 12, 0, tzinfo=timezone.utc)


def _transcript(title="Weekly sync", started="2026-03-01T10:00:00Z"):
    return {
        "title": title,
        "startedAt": started,
        "durationSeconds": 600,
        "speakers": [{"key": "S1", "label": "Alex", "speakingSeconds": 300}],
        "turns": [{"speakerKey": "S1", "start": 3, "end": 9, "text": f"Remember {SECRET}."}],
        "notes": "typed during the call",
        "bookmarks": [],
    }


class FakeWorker:
    """Plays the Mac app's shadow worker against the ledger."""

    def __init__(self, conn, paths, device="mac-1", platform="mac"):
        self.conn, self.paths, self.device, self.platform = conn, paths, device, platform
        self.keychain: dict[str, bytes] = {}
        self.shadows: dict[str, list[trial.Member]] = {}
        self.corrupt: set[str] = set()  # authentication would fail

    def _open(self, key_name):
        """(result, digest) of decrypting the shadow."""
        if key_name not in self.keychain:
            return "key_missing", None
        if key_name not in self.shadows:
            return "ciphertext_missing", None
        if key_name in self.corrupt:
            return "decrypt_failed", None
        return "ok", trial.digest(self.shadows[key_name])

    def run(self, now):
        work = trial.work(self.conn, device=self.device, platform=self.platform, now=now, **self.paths)
        filed = []
        for item in work["items"]:
            key, base = item["key_name"], {"device": self.device, "platform": self.platform,
                                           "meeting_id": item["meeting_id"]}
            action = item["action"]
            if action == "seal":
                if key not in self.keychain:
                    if not item["create_key"]:
                        filed.append(trial.report(self.conn, {**base, "event": "seal_failed", "result": "key_missing"}, now))
                        continue
                    self.keychain[key] = os.urandom(32)
                members = []
                for m in item["members"]:
                    data = Path(m["path"]).read_bytes() if m.get("path") else trial.member_bytes(self.conn, item["meeting_id"], m["name"])
                    assert hashlib.sha256(data).hexdigest() == m["sha256"], m["name"]
                    members.append(trial.Member(m["name"], m["sha256"], len(data)))
                self.shadows[key] = members
                self.corrupt.discard(key)
                filed.append(trial.report(self.conn, {**base, "event": "sealed", "digest": trial.digest(members)}, now))
            elif action in ("verify", "check_key"):
                result, dig = self._open(key) if action == "verify" else (
                    ("ok" if key in self.keychain and key in self.shadows else
                     "key_missing" if key not in self.keychain else "ciphertext_missing"), None)
                filed.append(trial.report(self.conn, {**base, "event": "check", "phase": "verify" if action == "verify" else "key",
                                                      "result": result, "digest": dig}, now))
            elif action == "final":
                result, dig = self._open(key)
                # Destroyed on the next pass, once this report is filed.
                filed.append(trial.report(self.conn, {**base, "event": "final", "result": result, "digest": dig}, now))
            elif action in ("destroy", "discard"):
                self._destroy(key, base, now, filed, item.get("reason"))
        return work, filed

    def _destroy(self, key, base, now, filed, reason=None):
        self.keychain.pop(key, None)
        self.shadows.pop(key, None)
        filed.append(trial.report(self.conn, {**base, "event": "destroyed", "reason": reason}, now))


class CryptoTrialTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = self.root / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.conn = db.get_conn()
        self.env = mock.patch.dict(os.environ, {
            "AGENDA_MEETINGS_DIR": str(self.root / "meetings"),
            "AGENDA_SKIP_TMUTIL": "1",
        })
        self.env.start()
        self.ai = mock.patch.dict(main._local_ai_availability, {"status": "unavailable"})
        self.ai.start()
        self.paths = main._shred_paths()
        self.mac = FakeWorker(self.conn, self.paths)

    async def asyncTearDown(self):
        self.ai.stop()
        self.env.stop()
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks), return_exceptions=True)
        self.conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.temp.cleanup()

    async def _import(self, external="p-1", source="iphone", **kw):
        result = await main.import_meeting(main.MeetingImport(
            meeting_id=external, source=source, revision=1, markdown=f"# {SECRET}",
            transcript=_transcript(**kw), audio_path=None,
        ))
        while main._meeting_tasks:
            await asyncio.gather(*list(main._meeting_tasks), return_exceptions=True)
        return result["meeting_id"]

    def _events(self, severity=None):
        sql, args = "SELECT kind FROM meeting_trial_events", ()
        if severity:
            sql, args = sql + " WHERE severity = ?", (severity,)
        return [r[0] for r in self.conn.execute(sql + " ORDER BY id", args).fetchall()]

    def _shred(self, mid, now):
        return meeting_shred.shred(self.conn, mid, reason="reviewed", now=now, **self.paths)

    # -- format agreement with the native code ---------------------------------

    def test_digest_matches_the_shared_vector(self):
        members = [
            trial.Member("folder/audio.m4a", hashlib.sha256(b"audio").hexdigest(), 5),
            trial.Member("field/transcript", hashlib.sha256(b"hello").hexdigest(), 5),
        ]
        # Same vector as MeetingShadowTests.testDigestMatchesTheServer (Swift).
        self.assertEqual(trial.digest(members), "bfb22313a51cd584a5a6a7d5f455c2ac0969fc0835fd595c0a0c516d668d62c0")
        self.assertEqual(trial.digest(members), trial.digest(list(reversed(members))))
        self.assertEqual(
            trial.digest(members),
            hashlib.sha256(
                ("field/transcript\t" + hashlib.sha256(b"hello").hexdigest() + "\t5\n"
                 "folder/audio.m4a\t" + hashlib.sha256(b"audio").hexdigest() + "\t5\n").encode()
            ).hexdigest(),
        )

    # -- switching on, migration ------------------------------------------------

    async def test_off_by_default_then_existing_meetings_are_sealed_a_few_per_pass(self):
        ids = [await self._import(f"p-{n}", started=f"2026-03-0{n}T10:00:00Z") for n in range(1, 6)]
        work, _ = self.mac.run(T0)
        self.assertFalse(work["enabled"])
        self.assertEqual(work["items"], [])
        self.assertEqual(trial.summary(self.conn, T0)["verdict"], "Trial not started.")
        # Off: the worker's pass leaves no trace (no device, no event, no log).
        for table in ("meeting_trial", "meeting_trial_devices", "meeting_trial_events"):
            self.assertEqual(self.conn.execute(f"SELECT count(*) FROM {table}").fetchone()[0], 0, table)
        log = trial.log_path(self.conn)
        self.assertFalse(log is not None and log.exists())

        trial.set_enabled(self.conn, True, T0)
        work, _ = self.mac.run(T0)
        self.assertEqual([i["action"] for i in work["items"]], ["seal"] * trial.FIRST_SEALS_PER_PASS)
        work, _ = self.mac.run(T0 + timedelta(minutes=15))
        actions = sorted(i["action"] for i in work["items"])
        self.assertEqual(actions, ["check_key"] * 3 + ["seal"] * 2)
        self.assertEqual(trial.summary(self.conn, T0)["meetings"]["sealed"], len(ids))
        # All sealed and current: nothing left to seal.
        work = trial.work(self.conn, device="x", platform="mac", now=T0 + timedelta(minutes=30), **self.paths)
        self.assertNotIn("seal", {i["action"] for i in work["items"]})
        self.assertEqual(self._events(trial.WOULD_LOSE), [])

    async def test_an_edit_is_resealed_and_a_daily_verify_decrypts(self):
        mid = await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        meeting_store.apply_corrections(self.conn, mid, [{"from": "walrus", "to": "Walrus"}])
        work, _ = self.mac.run(T0 + timedelta(minutes=15))
        self.assertEqual(work["items"][0]["action"], "seal")
        self.assertIn("resealed", self._events())
        work, _ = self.mac.run(T0 + timedelta(hours=25))
        self.assertEqual(work["items"][0]["action"], "verify")
        self.assertEqual(self._events(trial.WOULD_LOSE), [])

    # -- would-be losses ----------------------------------------------------------

    async def test_key_loss_is_a_would_be_loss_once_and_resolves(self):
        mid = await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        key = trial._row(self.conn, mid)["key_name"]
        lost = self.mac.keychain.pop(key)
        for minutes in (15, 30, 45):
            self.mac.run(T0 + timedelta(minutes=minutes))
        self.assertEqual(self._events(trial.WOULD_LOSE), ["key_missing"])  # logged once, not every pass
        s = trial.summary(self.conn, T0 + timedelta(hours=1))
        self.assertEqual(s["would_be_losses"]["meetings"], 1)
        self.assertEqual(s["would_be_losses"]["unresolved_meetings"], 1)
        self.assertFalse(s["switch_bar"]["met"])
        self.mac.keychain[key] = lost
        self.mac.run(T0 + timedelta(hours=1))
        self.assertEqual(self._events()[-1], "resolved")
        s = trial.summary(self.conn, T0 + timedelta(hours=1))
        self.assertEqual(s["would_be_losses"]["unresolved_meetings"], 0)
        self.assertEqual(s["would_be_losses"]["events"], 1)  # it still counts against the trial

    async def test_decrypt_failure_and_missing_ciphertext_are_detected(self):
        a = await self._import("p-1")
        b = await self._import("p-2", started="2026-03-02T10:00:00Z")
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        self.mac.corrupt.add(trial._row(self.conn, a)["key_name"])
        del self.mac.shadows[trial._row(self.conn, b)["key_name"]]
        self.mac.run(T0 + timedelta(hours=25))  # the daily verify of both
        self.assertEqual(sorted(self._events(trial.WOULD_LOSE)), ["ciphertext_missing", "decrypt_failed"])

    async def test_a_shadow_that_decrypts_to_something_else_is_a_mismatch(self):
        mid = await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        key = trial._row(self.conn, mid)["key_name"]
        self.mac.shadows[key] = [trial.Member("field/transcript", "0" * 64, 3)]
        self.mac.run(T0 + timedelta(hours=25))
        self.assertEqual(self._events(trial.WOULD_LOSE), ["mismatch"])

    # -- the shred-time check -------------------------------------------------------

    async def test_shred_time_check_passes_then_key_and_shadow_are_destroyed(self):
        mid = await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        key = trial._row(self.conn, mid)["key_name"]
        self._shred(mid, T0 + timedelta(days=2))
        self.assertIsNotNone(trial._row(self.conn, mid)["final_digest"])
        work, filed = self.mac.run(T0 + timedelta(days=2, minutes=5))
        self.assertEqual([i["action"] for i in work["items"]], ["final"])
        self.assertEqual(filed[0], {"kind": "final_ok", "severity": "ok"})
        # The key goes on the next pass, after the final check was filed (a
        # lost report then can't turn into a false key_missing_at_shred).
        self.assertIn(key, self.mac.keychain)
        work, _ = self.mac.run(T0 + timedelta(days=2, minutes=20))
        self.assertEqual([i["action"] for i in work["items"]], ["destroy"])
        self.assertNotIn(key, self.mac.keychain)
        self.assertNotIn(key, self.mac.shadows)
        row = trial._row(self.conn, mid)
        self.assertIsNotNone(row["destroyed_at"])
        # No plaintext hash outlives the key.
        self.assertIsNone(row["plain_digest"])
        self.assertIsNone(row["final_digest"])
        self.assertEqual(row["digest_history"], "[]")
        self.assertIsNone(self.conn.execute("SELECT 1 FROM meeting_trial_hashes WHERE meeting_id = ?", (mid,)).fetchone())
        self.assertEqual(self.mac.run(T0 + timedelta(days=3))[0]["items"], [])
        s = trial.summary(self.conn, T0 + timedelta(days=3))
        self.assertEqual((s["meetings"]["final_ok"], s["meetings"]["destroyed"]), (1, 1))
        self.assertEqual(s["verdict"], "1 meetings, 1 device(s), 0 would-be loss(es) over 3 days")

    async def test_shred_time_failures(self):
        lost = await self._import("p-1")
        stale = await self._import("p-2", started="2026-03-02T10:00:00Z")
        unsealed = await self._import("p-3", started="2026-03-03T10:00:00Z")
        trial.set_enabled(self.conn, True, T0)
        with mock.patch.object(trial, "FIRST_SEALS_PER_PASS", 2):
            self.mac.run(T0)  # p-3 waits for the next pass
        self.mac.keychain.pop(trial._row(self.conn, lost)["key_name"])
        # Edited after its last seal, shredded before the worker resealed.
        meeting_store.apply_corrections(self.conn, stale, [{"from": "walrus", "to": "Walrus"}])
        when = T0 + timedelta(minutes=5)
        for mid in (lost, stale, unsealed):
            self._shred(mid, when)
        _, filed = self.mac.run(when + timedelta(minutes=1))
        kinds = {f["kind"]: f["severity"] for f in filed if f["kind"] != "destroyed"}
        self.assertEqual(kinds, {
            "key_missing_at_shred": "would_lose",
            "stale_at_shred": "coverage",
            "never_sealed_at_shred": "coverage",
        })

    async def test_the_shred_hook_does_nothing_while_the_trial_is_off(self):
        mid = await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        trial.set_enabled(self.conn, False, T0 + timedelta(hours=1))
        with mock.patch.object(trial, "members_of", return_value=[]) as hashed:
            self._shred(mid, T0 + timedelta(hours=2))
        hashed.assert_not_called()
        self.assertIsNotNone(meeting_store.get(self.conn, mid)["shredded_at"])
        self.assertIsNone(trial._row(self.conn, mid)["final_digest"])

    async def test_a_failing_trial_hook_never_stops_a_shred(self):
        mid = await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        with mock.patch.object(trial, "members_of", side_effect=RuntimeError("boom")), \
                self.assertLogs("meeting_shred", level="ERROR"):
            self._shred(mid, T0 + timedelta(hours=1))
        self.assertIsNotNone(meeting_store.get(self.conn, mid)["shredded_at"])
        _, filed = self.mac.run(T0 + timedelta(hours=2))
        self.assertEqual(filed[0]["kind"], "final_unchecked")  # no digest at shred: the trial couldn't tell

    async def test_final_check_overdue_is_a_coverage_gap(self):
        mid = await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        self._shred(mid, T0)
        trial.work(self.conn, device="other", platform="iphone", now=T0 + timedelta(days=8), **self.paths)
        self.assertIn("final_overdue", self._events(trial.COVERAGE))

    # -- a key made on another device -----------------------------------------------

    async def test_iphone_key_wait_then_not_synced_then_arrives(self):
        sent = T0
        # The Mac inbox opens the sealed payload before filing; the key isn't here yet.
        trial.report(self.conn, {"event": "import_check", "device": "mac-1", "external_id": "p-9",
                                 "key_name": "m-p-9", "result": "key_missing", "sent_at": sent.isoformat()}, sent)
        mid = await self._import("p-9")
        trial.set_enabled(self.conn, True, sent)
        work, filed = self.mac.run(sent + timedelta(minutes=10))
        self.assertEqual(trial._row(self.conn, mid)["key_origin"], "iphone")
        self.assertFalse(work["items"][0]["create_key"])  # the Mac never makes an iPhone's key
        self.assertEqual(self._events(trial.WOULD_LOSE), [])
        self.assertIn("key_sync_wait", self._events(trial.INFO))
        self.mac.run(sent + timedelta(hours=25))
        self.assertEqual(self._events(trial.WOULD_LOSE), ["key_not_synced"])
        self.mac.keychain["m-p-9"] = os.urandom(32)  # iCloud Keychain delivers it
        _, filed = self.mac.run(sent + timedelta(hours=26))
        self.assertEqual(filed[0]["kind"], "sealed")
        sealed = self.conn.execute(
            "SELECT detail_json FROM meeting_trial_events WHERE kind = 'sealed'").fetchone()[0]
        self.assertEqual(json.loads(sealed)["key_arrived_after_hours"], 26.0)
        self.assertEqual(trial.summary(self.conn)["would_be_losses"]["unresolved_meetings"], 0)

    async def test_iphone_import_check_failure_is_a_would_be_loss(self):
        mid = await self._import("p-4")
        trial.set_enabled(self.conn, True, T0)
        out = trial.report(self.conn, {"event": "import_check", "device": "mac-1", "external_id": "p-4",
                                       "key_name": "m-p-4", "result": "decrypt_failed"}, T0)
        self.assertEqual(out, {"kind": "import_failed", "severity": "would_lose"})
        self.assertEqual(trial._row(self.conn, mid)["key_origin"], "iphone")

    async def test_iphone_checks_forwarded_by_external_id(self):
        trial.report(self.conn, {"event": "import_check", "device": "mac-1", "external_id": "p-5",
                                 "key_name": "m-p-5", "result": "ok"}, T0)
        await self._import("p-5")
        trial.set_enabled(self.conn, True, T0)
        out = trial.report(self.conn, {"event": "check", "device": "iphone-1", "platform": "iphone",
                                       "external_id": "p-5", "phase": "iphone", "result": "key_missing"}, T0)
        self.assertEqual(out["severity"], "would_lose")
        self.assertEqual(self._events(trial.WOULD_LOSE), ["key_missing"])

    async def test_an_iphone_key_is_discarded_even_with_the_trial_off(self):
        trial.report(self.conn, {"event": "import_check", "device": "mac-1", "external_id": "p-6",
                                 "key_name": "m-p-6", "result": "ok"}, T0)
        await self._import("p-6")
        self.mac.keychain["m-p-6"] = os.urandom(32)  # arrived from the iPhone
        work, _ = self.mac.run(T0)
        self.assertEqual([(i["action"], i["key_name"]) for i in work["items"]], [("discard", "m-p-6")])
        self.assertEqual(self.mac.keychain, {})

    async def test_device_without_keychain_is_a_coverage_gap(self):
        out = trial.report(self.conn, {"event": "capability", "device": "dev", "capability": "no-keychain"}, T0)
        self.assertEqual(out["severity"], "coverage")
        self.assertEqual(trial.summary(self.conn, T0)["devices"][0]["capability"], "no-keychain")

    # -- switching off -------------------------------------------------------------

    async def test_switching_off_destroys_every_shadow(self):
        await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        trial.set_enabled(self.conn, False, T0 + timedelta(hours=1))
        work, _ = self.mac.run(T0 + timedelta(hours=1))
        self.assertEqual([(i["action"], i["reason"]) for i in work["items"]], [("discard", "trial off")])
        self.assertEqual(self.mac.keychain, {})
        self.assertEqual(trial.settings(self.conn)["started_at"], T0.isoformat())
        # Back on: the meeting gets a new shadow.
        trial.set_enabled(self.conn, True, T0 + timedelta(hours=2))
        work, _ = self.mac.run(T0 + timedelta(hours=2))
        self.assertEqual([i["action"] for i in work["items"]], ["seal"])
        self.assertEqual(trial.summary(self.conn)["meetings"]["sealed"], 1)

    # -- the log, backups, the API ----------------------------------------------------

    async def test_log_file_has_events_and_no_content_or_hashes(self):
        mid = await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        self.mac.keychain.clear()
        self.mac.run(T0 + timedelta(minutes=15))
        path = self.root / "ShredTrial" / "events.jsonl"
        lines = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertEqual([l["kind"] for l in lines if l["severity"] == "would_lose"], ["key_missing"])
        text = path.read_text()
        self.assertNotIn("gooseberry", text)
        self.assertNotIn(trial._row(self.conn, mid)["plain_digest"], text)

    async def test_backups_drop_the_plaintext_hashes(self):
        await self._import()
        trial.set_enabled(self.conn, True, T0)
        self.mac.run(T0)
        meeting_shred.update_settings(self.conn, {"enabled": True})
        backup = db.create_backup(backup_dir=self.root / "backups", prefix="t")
        copy = sqlite3.connect(backup)
        self.assertEqual(copy.execute("SELECT count(*) FROM meeting_trial_hashes").fetchone()[0], 0)
        self.assertEqual(copy.execute("SELECT plain_digest, sealed_digest FROM meeting_trial").fetchone(), (None, None))
        copy.close()

    async def test_api(self):
        mid = await self._import()
        out = await main.update_meeting_shred_trial(main.MeetingTrialSwitch(enabled=True))
        self.assertTrue(out["enabled"])
        work = await main.meeting_shred_trial_work(device="mac-1", platform="mac")
        item = work["items"][0]
        self.assertEqual(item["action"], "seal")
        field = next(m for m in item["members"] if m["name"] == "field/transcript")
        body = await main.meeting_shred_trial_member(meeting_id=mid, name="field/transcript")
        self.assertEqual(hashlib.sha256(body.body).hexdigest(), field["sha256"])
        report = main.MeetingTrialReports(reports=[main.MeetingTrialReport(
            event="sealed", device="mac-1", meeting_id=mid, digest=item["digest"], key_created=True)])
        self.assertEqual((await main.meeting_shred_trial_report(report))["filed"], [{"kind": "sealed", "severity": "info"}])
        summary = await main.meeting_shred_trial()
        self.assertEqual(summary["meetings"]["sealed"], 1)
        self.assertIn("0 would-be loss(es)", summary["verdict"])


if __name__ == "__main__":
    unittest.main()
