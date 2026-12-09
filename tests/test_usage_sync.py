import sqlite3
import unittest
from datetime import date

import usage_quota
import usage_ledger

H = 3600
NOW = 1_800_000_000.0


def _conn():
    conn = sqlite3.connect(":memory:", isolation_level=None)
    conn.row_factory = sqlite3.Row
    usage_quota.ensure_schema(conn)
    return conn


def _snap(used, resets_at, at):
    return {"provider": "claude", "source": "claude_statusline", "session_id": "s",
            "windows": {"five_hour": {"used_percentage": used, "resets_at": resets_at}},
            "changed_at": at, "seen_at": at}


class LimitsPayloadTests(unittest.TestCase):
    def setUp(self):
        self.conn = _conn()
        self.reset = int(NOW + 2 * H)
        usage_quota.ingest_snapshot(self.conn, _snap(40, self.reset, NOW - 60))

    def _payload(self, now):
        return usage_ledger.sync_limits_payload(usage_quota.state(self.conn, now=now), "t")

    def test_carries_the_reading_without_time_dependent_fields(self):
        five = self._payload(NOW)["providers"]["claude"][0]
        self.assertEqual(five["window"], "five_hour")
        self.assertEqual(five["used_pct"], 40)
        self.assertEqual(five["resets_at"], self.reset)
        self.assertIn("window_start", five)
        for field in ("elapsed_pct", "pace", "pace_delta", "age_seconds"):
            self.assertNotIn(field, five)
        week = self._payload(NOW)["providers"]["claude"][1]
        self.assertEqual(week["status"], "unavailable")

    def test_hash_holds_while_time_passes_and_changes_with_a_reading(self):
        first = self._payload(NOW)["content_hash"]
        self.assertEqual(first, self._payload(NOW + 120)["content_hash"])
        usage_quota.ingest_snapshot(self.conn, _snap(45, self.reset, NOW))
        self.assertNotEqual(first, self._payload(NOW + 120)["content_hash"])


class SummaryPayloadTests(unittest.TestCase):
    def _by_project(self, calls):
        def run(since, until):
            calls.append((since, until))
            return {
                "totals": {"estimate_micros": 3_000_000, "events": 12, "unpriced_events": 0,
                           "output_tokens": 900},
                "by_source": {"claude_code": {"estimate_micros": 3_000_000, "share_bp": 10000}},
                "billing": {"configured": False, "by_source": {}},
                "by_method": {"todo": {"estimate_micros": 2_000_000}, "cwd": {"estimate_micros": 1_000_000}},
                "projects": [
                    {"project_id": 4, "name": "Paper", "share_bp": 6667, "estimate_micros": 2_000_000,
                     "output_tokens": 600, "by_source": {"claude_code": {"share_bp": 6667}},
                     "by_day": {"2026-12-01": 1_500_000, "2026-12-02": 500_000, "2026-12-03": 0}},
                    {"project_id": None, "name": None, "share_bp": 3333, "estimate_micros": 1_000_000,
                     "output_tokens": 300, "by_day": {"2026-12-02": 1_000_000}},
                    {"project_id": 9, "name": "Idle", "share_bp": 0, "estimate_micros": 0,
                     "output_tokens": 0, "by_day": {}},
                ],
            }
        return run

    def test_off_sends_only_that_it_is_off(self):
        out = usage_ledger.sync_summary_payload(
            config={"enabled": False}, by_project=lambda *_: self.fail("not called"),
            colors={}, today=date(2026, 12, 8), generated_at="t")
        self.assertFalse(out["enabled"])
        self.assertNotIn("windows", out)

    def test_history_and_windows_ending_today(self):
        calls = []
        out = usage_ledger.sync_summary_payload(
            config={"enabled": True, "last_scan_at": "x"}, by_project=self._by_project(calls),
            colors={4: "#ff0000"}, today=date(2026, 12, 8), generated_at="t")
        self.assertEqual(calls[0], ("2025-11-04", "2026-12-08"))
        self.assertEqual(calls[1:], [("2026-11-09", "2026-12-08"), ("2026-09-10", "2026-12-08"),
                                     ("2025-12-14", "2026-12-08")])
        self.assertEqual([p["project_id"] for p in out["history"]], [4, None])
        self.assertEqual(out["history"][0]["by_day"], {"2026-12-01": 1_500_000, "2026-12-02": 500_000})
        win = out["windows"]["30"]
        self.assertEqual([r["project_id"] for r in win["projects"]], [4, None])
        self.assertEqual(win["totals"]["events"], 12)
        self.assertEqual(out["colors"], {"4": "#ff0000"})
        again = usage_ledger.sync_summary_payload(
            config={"enabled": True, "last_scan_at": "x"}, by_project=self._by_project([]),
            colors={4: "#ff0000"}, today=date(2026, 12, 8), generated_at="later")
        self.assertEqual(out["content_hash"], again["content_hash"])


if __name__ == "__main__":
    unittest.main()
