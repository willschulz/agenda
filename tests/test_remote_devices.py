"""Use Agenda on your other devices (Settings › Other devices): remote
requests through tailscale serve, pairing, and hello.

Every request is played through the whole ASGI app (main.app) with the
peer address and headers set by hand, the way tailscale serve would send
them. A temporary database; never the real board, and no Tailscale."""
from __future__ import annotations

import asyncio
import base64
import json
import os
import stat
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import db
import main
import remote_devices

TS = "example-mac.example-tailnet" + remote_devices.TS_SUFFIX  # (privacy gate: no literal tailnet names)


def call(method, path, headers=None, body=None, peer="127.0.0.1"):
    """(status, parsed JSON or None) for one request through the whole app."""
    async def go():
        sent = []
        raw = json.dumps(body).encode() if body is not None else b""
        hdrs = dict(headers or {})
        if body is not None:
            hdrs.setdefault("content-type", "application/json")
        path_only, _, query = path.partition("?")
        scope = {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": method,
                 "path": path_only, "raw_path": path_only.encode(), "query_string": query.encode(),
                 "root_path": "", "scheme": "http", "server": ("127.0.0.1", 8552),
                 "client": (peer, 50000) if peer else None,
                 "headers": [(k.lower().encode(), v.encode()) for k, v in hdrs.items()]}
        done = False

        async def receive():
            nonlocal done
            if done:
                await asyncio.sleep(3600)
            done = True
            return {"type": "http.request", "body": raw, "more_body": False}

        async def send(message):
            sent.append(message)
        await main.app(scope, receive, send)
        status = sent[0]["status"]
        data = b"".join(m.get("body", b"") for m in sent if m["type"] == "http.response.body")
        try:
            return status, json.loads(data) if data else None
        except ValueError:
            return status, None
    return asyncio.run(go())


def remote(path="/api/remote/hello", method="GET", token=None, host=TS, peer="127.0.0.1", extra=None, body=None):
    headers = {"host": host, "x-forwarded-for": "203.0.113.7", "tailscale-user-login": "someone@example.com"}
    if token is not None:
        headers["authorization"] = f"Bearer {token}"
    headers.update(extra or {})
    return call(method, path, headers, body=body, peer=peer)


LOCAL = {"host": "127.0.0.1:8552"}


class RemoteDevicesBase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.old_path, cls.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(cls.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()

    @classmethod
    def tearDownClass(cls):
        db._conn.close()
        db.DB_PATH, db._conn = cls.old_path, cls.old_conn
        cls.temp.cleanup()

    def setUp(self):
        self.conn = db.get_conn()
        with self.conn:
            self.conn.execute("DELETE FROM feature_flags")
            self.conn.execute("DELETE FROM remote_devices")
            self.conn.execute("DELETE FROM remote_settings")
        remote_devices.failures.clear()
        # Never ask this computer's own Tailscale.
        env = mock.patch.dict(os.environ, {"AGENDA_TAILSCALE_CLI": "none"})
        env.start()
        self.addCleanup(env.stop)
        patcher = mock.patch.object(remote_devices, "mac_name", return_value="Example Mac")
        patcher.start()
        self.addCleanup(patcher.stop)

    def pair(self, name="Pixel"):
        """Set the name and pair one device (which opens remote access); its token."""
        remote_devices.set_configured_name(self.conn, TS)
        return remote_devices.add_device(self.conn, name)["pairing"]["token"]

    def assertClosed(self, token="A" * 43):
        """Remote access closed: every request gets exactly what
        request_refusal gave before the feature (same status, same words),
        the remote check never runs, and hello says nothing."""
        cases = [
            ("GET", "/api/remote/hello", {"host": TS, "authorization": f"Bearer {token}"}),
            ("GET", "/api/sync/canonical-v2", {"host": TS, "authorization": f"Bearer {token}",
                                               "x-forwarded-for": "203.0.113.7"}),
            ("POST", "/api/sync/mutations", {"host": TS, "authorization": f"Bearer {token}"}),
            ("GET", "/api/projects", {"host": "rebound.example:8552"}),
            ("GET", "/api/projects", {**LOCAL, "x-forwarded-for": "203.0.113.7"}),
            ("DELETE", "/api/todos/1", {**LOCAL, "origin": "https://example.com"}),
        ]
        self.assertFalse(remote_devices.enabled(self.conn))
        with mock.patch.object(remote_devices, "remote_refusal", side_effect=AssertionError("ran while closed")):
            for method, path, headers in cases:
                status, body = call(method, path, headers, peer="127.0.0.1")
                reason = main.request_refusal(method, headers.get("host"), headers.get("origin"))
                if reason:
                    self.assertEqual((status, body), (403, {"detail": reason}), (method, path, headers))
                else:
                    self.assertNotEqual(status, 403, (method, path, headers))
            self.assertEqual(call("GET", "/api/projects", LOCAL)[0], 200)
            self.assertEqual(call("GET", "/api/remote/hello", LOCAL)[0], 404)
            status, body = call("GET", "/api/remote?detect=false", LOCAL)
            self.assertEqual((status, body["enabled"]), (200, False))


class ClosedTests(RemoteDevicesBase):
    """Nothing remote is accepted until the user has both saved this Mac's
    Tailscale name and paired a device; revoking the last device closes it."""

    def test_fresh_board_refuses_everything_remote(self):
        self.assertIsNone(remote_devices.configured_name(self.conn))
        self.assertEqual(remote_devices.list_devices(self.conn), [])
        self.assertClosed()

    def test_the_old_labs_switch_opens_nothing(self):
        # A board that had the retired switch on, and an older script still sending it.
        with self.conn:
            self.conn.execute("INSERT INTO feature_flags (key, value) VALUES ('remote_devices', 'true')")
        status, _ = call("PATCH", "/api/features", {**LOCAL, "origin": "http://127.0.0.1:8552"},
                         body={"remote_devices": True})
        self.assertEqual(status, 200)
        self.assertClosed()

    def test_name_without_a_device_stays_closed(self):
        self.assertEqual(call("PUT", "/api/remote/config", LOCAL, body={"tailscale_name": TS})[0], 200)
        self.assertClosed()
        self.assertEqual(remote(token="x")[0], 403)

    def test_device_without_a_name_stays_closed(self):
        token = self.pair()
        with self.conn:
            self.conn.execute("DELETE FROM remote_settings")
        self.assertClosed(token)

    def test_revoking_the_last_device_closes_it(self):
        token = self.pair()
        second = remote_devices.add_device(self.conn, "Tablet")
        self.assertEqual(remote(token=token)[0], 200)
        remote_devices.revoke_device(self.conn, second["device"]["id"])
        self.assertEqual(remote(token=token)[0], 200)  # one device left: still open
        device = remote_devices.list_devices(self.conn)[0]
        self.assertEqual(call("DELETE", f"/api/remote/devices/{device['id']}", LOCAL)[0], 200)
        self.assertClosed(token)
        # The name and the revoked rows are kept; pairing again reopens it.
        self.assertEqual(remote_devices.configured_name(self.conn), TS)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM remote_devices").fetchone()[0], 2)
        fresh = remote_devices.add_device(self.conn, "Pixel again")["pairing"]["token"]
        self.assertEqual(remote(token=fresh)[0], 200)
        self.assertEqual(remote(token=token)[0], 403)


class RemoteRequestTests(RemoteDevicesBase):
    def test_happy_path(self):
        token = self.pair("Pixel")
        status, body = remote(token=token)
        self.assertEqual(status, 200)
        self.assertEqual(body["ok"], True)
        self.assertEqual(body["device"], "Pixel")
        self.assertEqual(body["sync_schema"], 2)
        self.assertEqual(body["mac"], "Example Mac")
        self.assertIn("agenda_version", body)
        for path in ("/api/sync/canonical-v2", "/api/sync/board-order", "/api/sync/results", "/api/sync/conflicts"):
            self.assertEqual(remote(path, token=token)[0], 200, path)
        # A mutation reaches its route (which rejects this empty one itself).
        self.assertIn(remote("/api/sync/mutations", "POST", token=token, body={})[0], (400, 422))
        seen = remote_devices.list_devices(self.conn)[0]["last_seen_at"]
        self.assertTrue(seen)

    def test_host_without_proxy_headers_and_with_port_or_dot(self):
        token = self.pair()
        for host in (TS, TS + ":443", TS.upper(), TS + "."):
            status, _ = call("GET", "/api/remote/hello", {"host": host, "authorization": f"Bearer {token}"})
            self.assertEqual(status, 200, host)

    def test_refusals(self):
        token = self.pair()
        revoked = remote_devices.add_device(self.conn, "Old phone")
        remote_devices.revoke_device(self.conn, revoked["device"]["id"])
        cases = {
            "peer not loopback": remote(token=token, peer="203.0.113.7"),
            "no peer": remote(token=token, peer=None),
            "wrong host": remote(token=token, host="other-mac.example-tailnet" + remote_devices.TS_SUFFIX),
            "rebinding host": remote(token=token, host="rebound.example"),
            "no token": remote(),
            "not bearer": remote(extra={"authorization": f"Basic {token}"}),
            "bad token": remote(token="A" * 43),
            "empty token": remote(token=""),
            "revoked token": remote(token=revoked["pairing"]["token"]),
            "not allowlisted": remote("/api/projects", token=token),
            "settings": remote("/api/features", "PATCH", token=token, body={"remote_devices": False}),
            "pairing": remote("/api/remote/devices", "POST", token=token, body={"name": "More"}),
            "other sync route": remote("/api/sync/test-todo", "POST", token=token),
            "web page": remote(token=token, extra={"origin": f"https://{TS}"}),
        }
        for name, (status, body) in cases.items():
            self.assertEqual(status, 403, name)
            self.assertTrue(body["detail"], name)
        # Nothing refused got through to change anything.
        self.assertEqual(len(remote_devices.list_devices(self.conn)), 1)
        self.assertTrue(remote_devices.enabled(self.conn))

    def test_proxied_request_with_a_local_host_is_remote(self):
        """If a proxy rewrote Host to look local, its headers still give it
        away: no token, no entry."""
        self.pair()
        status, _ = call("GET", "/api/projects", {**LOCAL, "x-forwarded-for": "203.0.113.7"})
        self.assertEqual(status, 403)
        status, _ = call("GET", "/api/projects", {**LOCAL, "tailscale-user-login": "someone@example.com"})
        self.assertEqual(status, 403)

    def test_local_requests_unchanged_while_open(self):
        self.pair()
        self.assertEqual(call("GET", "/api/projects", LOCAL)[0], 200)
        self.assertEqual(call("GET", "/api/projects", {})[0], 200)  # programs without a Host
        self.assertEqual(call("DELETE", "/api/todos/1", {**LOCAL, "origin": "https://example.com"}),
                         (403, {"detail": "Agenda accepts changes only from its own page."}))
        status, body = call("GET", "/api/remote/hello", LOCAL)
        self.assertEqual((status, body["device"]), (200, None))

    def test_guessing_is_slowed_but_real_tokens_are_not(self):
        token = self.pair()
        with mock.patch.object(main.asyncio, "sleep", new=mock.AsyncMock()) as slept:
            statuses = [remote(token=f"guess{i}")[0] for i in range(remote_devices.FAILURE_LIMIT + 3)]
            self.assertEqual(statuses[:remote_devices.FAILURE_LIMIT], [403] * remote_devices.FAILURE_LIMIT)
            self.assertEqual(set(statuses[remote_devices.FAILURE_LIMIT:]), {429})
            self.assertTrue(slept.await_count >= 1)
            self.assertEqual(remote(token=token)[0], 200)

    def test_tokens_never_logged(self):
        token = self.pair()
        with self.assertLogs("agenda", level="DEBUG") as logs:
            remote("/api/projects", token=token)
            remote(token=token + "x")
            main.log.debug("marker")
        text = "\n".join(logs.output)
        self.assertNotIn(token, text)
        self.assertNotIn("Bearer", text)


class PairingTests(RemoteDevicesBase):
    def test_config_validation(self):
        for good in (TS, f"https://{TS}/", TS.upper() + ".", f"{TS}:443"):
            status, body = call("PUT", "/api/remote/config", LOCAL, body={"tailscale_name": good})
            self.assertEqual((status, body), (200, {"tailscale_name": TS}), good)
        for bad in ("", "localhost", "127.0.0.1", "example.com", "a b" + remote_devices.TS_SUFFIX, remote_devices.TS_SUFFIX, "-x" + remote_devices.TS_SUFFIX):
            status, _ = call("PUT", "/api/remote/config", LOCAL, body={"tailscale_name": bad})
            self.assertEqual(status, 400, bad)

    def test_create_list_revoke(self):
        self.assertEqual(call("POST", "/api/remote/devices", LOCAL, body={"name": "Pixel"})[0], 400)  # no name yet
        call("PUT", "/api/remote/config", LOCAL, body={"tailscale_name": TS})
        self.assertEqual(call("POST", "/api/remote/devices", LOCAL, body={"name": "  "})[0], 400)
        status, body = call("POST", "/api/remote/devices", LOCAL, body={"name": "  Pixel   8 "})
        self.assertEqual(status, 200)
        pairing = body["pairing"]
        self.assertEqual(set(pairing), {"v", "url", "token", "mac"})
        self.assertEqual(pairing["v"], 1)
        self.assertEqual(pairing["url"], f"https://{TS}")
        self.assertEqual(pairing["mac"], "Example Mac")
        self.assertEqual(len(base64.urlsafe_b64decode(pairing["token"] + "=")), 32)
        self.assertEqual(json.loads(body["qr_text"]), pairing)
        code = body["code"]
        self.assertNotIn("=", code)
        self.assertEqual(json.loads(base64.urlsafe_b64decode(code + "=" * (-len(code) % 4))), pairing)
        self.assertEqual(body["device"]["name"], "Pixel 8")
        # Only the hash is stored, and the token is never shown again.
        stored = self.conn.execute("SELECT token_hash FROM remote_devices").fetchone()[0]
        self.assertEqual(stored, remote_devices.hash_token(pairing["token"]))
        dump = "\n".join(self.conn.iterdump())
        self.assertNotIn(pairing["token"], dump)
        status, listing = call("GET", "/api/remote?detect=false", LOCAL)
        self.assertEqual(status, 200)
        self.assertNotIn(pairing["token"], json.dumps(listing))
        self.assertEqual([d["name"] for d in listing["devices"]], ["Pixel 8"])
        self.assertEqual(listing["tailscale_name"], TS)
        self.assertIn("tailscale serve --bg http://127.0.0.1:", listing["serve_command"])
        self.assertNotIn("funnel", listing["serve_command"])
        # Revoke: gone from the list, refused at once, row kept.
        dev_id = body["device"]["id"]
        self.assertEqual(remote(token=pairing["token"])[0], 200)
        self.assertEqual(call("DELETE", f"/api/remote/devices/{dev_id}", LOCAL)[0], 200)
        self.assertEqual(call("DELETE", f"/api/remote/devices/{dev_id}", LOCAL)[0], 404)
        self.assertEqual(remote(token=pairing["token"])[0], 403)
        self.assertEqual(call("GET", "/api/remote?detect=false", LOCAL)[1]["devices"], [])
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM remote_devices").fetchone()[0], 1)

    def test_tokens_differ(self):
        self.pair()
        a = remote_devices.add_device(self.conn, "A")["pairing"]["token"]
        b = remote_devices.add_device(self.conn, "B")["pairing"]["token"]
        self.assertNotEqual(a, b)
        self.assertEqual(remote(token=a)[1]["device"], "A")
        self.assertEqual(remote(token=b)[1]["device"], "B")

    def test_migration_is_idempotent_and_keeps_rows(self):
        self.pair()
        db.init_schema()
        db.init_schema()
        self.assertEqual(len(remote_devices.list_devices(self.conn)), 1)
        self.assertEqual(remote_devices.configured_name(self.conn), TS)


class TailscaleDetectionTests(unittest.TestCase):
    def fake_cli(self, output: str, code: int = 0) -> str:
        d = tempfile.mkdtemp()
        self.addCleanup(lambda: __import__("shutil").rmtree(d, ignore_errors=True))
        path = os.path.join(d, "tailscale")
        Path(path).write_text(f"#!/bin/sh\ncat <<'EOF'\n{output}\nEOF\nexit {code}\n")
        os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)
        return path

    def test_override_none_never_asks(self):
        with mock.patch.dict(os.environ, {"AGENDA_TAILSCALE_CLI": "none"}), \
                mock.patch.object(remote_devices.subprocess, "run", side_effect=AssertionError("ran")):
            self.assertIsNone(remote_devices.detect_tailscale()["name"])

    def test_missing_cli(self):
        with mock.patch.object(remote_devices, "tailscale_cli", return_value=None):
            found = remote_devices.detect_tailscale()
        self.assertEqual((found["cli"], found["name"]), (None, None))
        self.assertIn("isn't installed", found["error"])

    def test_reads_the_name(self):
        cli = self.fake_cli(json.dumps({"BackendState": "Running", "Self": {"DNSName": TS + "."}}))
        with mock.patch.object(remote_devices, "tailscale_cli", return_value=cli):
            found = remote_devices.detect_tailscale()
        self.assertEqual((found["name"], found["error"]), (TS, None))

    def test_signed_out_or_garbage(self):
        for out in (json.dumps({"BackendState": "NeedsLogin", "Self": {"DNSName": ""}}), "not json"):
            cli = self.fake_cli(out, 1)
            with mock.patch.object(remote_devices, "tailscale_cli", return_value=cli):
                found = remote_devices.detect_tailscale()
            self.assertIsNone(found["name"])
            self.assertTrue(found["error"])

    def test_app_store_cli_inside_the_app(self):
        app = remote_devices.TAILSCALE_CANDIDATES[0]
        with mock.patch.dict(os.environ, {"AGENDA_TAILSCALE_CLI": ""}), \
                mock.patch.object(remote_devices.shutil, "which", return_value=None), \
                mock.patch.object(remote_devices.Path, "is_file", lambda p: str(p) == app):
            self.assertEqual(remote_devices.tailscale_cli(), app)
            self.assertEqual(remote_devices.serve_command(app, 8552),
                             "/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg http://127.0.0.1:8552")
        self.assertEqual(remote_devices.serve_command(None, 8552), "tailscale serve --bg http://127.0.0.1:8552")


if __name__ == "__main__":
    unittest.main()
