"""Feedback from a paired Android phone (android_feedback.py, POST
/api/remote/feedback): bearer auth like every remote route, the size cap,
replays, the local read API and the CLI. A temporary database and feedback
folder; never the real board, and no Tailscale."""
from __future__ import annotations

import asyncio
import base64
import contextlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))  # the shared helpers below, however this is run

import android_feedback  # noqa: E402
import main  # noqa: E402
import remote_devices  # noqa: E402
from test_remote_devices import LOCAL, TS, RemoteDevicesBase, call, remote  # noqa: E402

PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 64  # enough to pass the magic check
FEEDBACK = "/api/remote/feedback"


def item(**extra):
    body = {"id": "0f8e2a6c-1d4b-4c7e-9a10-5b2f3e4d5c6a", "note": "The add field hides behind the keyboard.",
            "screen": "Project", "app_version": "0.1.0-debug", "device_model": "Pixel 8",
            "android_version": "16", "created_at": "2026-12-21T10:00:00Z",
            "screenshot_base64": base64.b64encode(PNG).decode()}
    body.update(extra)
    return body


def raw_post(path, token, data: bytes, content_length=True):
    """POST raw bytes through the whole app, as tailscale serve passes them."""
    async def go():
        sent = []
        headers = {"host": TS, "x-forwarded-for": "203.0.113.7", "authorization": f"Bearer {token}",
                   "content-type": "application/json"}
        if content_length:
            headers["content-length"] = str(len(data))
        scope = {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": "POST",
                 "path": path, "raw_path": path.encode(), "query_string": b"", "root_path": "",
                 "scheme": "http", "server": ("127.0.0.1", 8552), "client": ("127.0.0.1", 50000),
                 "headers": [(k.encode(), v.encode()) for k, v in headers.items()]}
        chunks = [data[i:i + 65536] for i in range(0, len(data), 65536)] or [b""]

        async def receive():
            if chunks:
                chunk = chunks.pop(0)
                return {"type": "http.request", "body": chunk, "more_body": bool(chunks)}
            await asyncio.sleep(3600)

        async def send(message):
            sent.append(message)
        await main.app(scope, receive, send)
        return sent[0]["status"]
    return asyncio.run(go())


class FeedbackRouteTests(RemoteDevicesBase):
    def setUp(self):
        super().setUp()
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        env = mock.patch.dict(os.environ, {"AGENDA_FEEDBACK_DIR": self.folder.name})
        env.start()
        self.addCleanup(env.stop)
        self.root = Path(self.folder.name)

    def test_a_paired_device_saves_feedback_beside_the_board(self):
        token = self.pair("Pixel")
        status, body = remote(FEEDBACK, "POST", token=token, body=item())
        self.assertEqual(status, 200, body)
        self.assertEqual(body["duplicate"], False)
        folders = [p for p in self.root.iterdir() if p.is_dir()]
        self.assertEqual(len(folders), 1)
        meta = json.loads((folders[0] / "feedback.json").read_text())
        self.assertEqual(meta["device"], "Pixel")
        self.assertEqual(meta["screen"], "Project")
        self.assertEqual(meta["screenshot"], "screenshot.png")
        self.assertEqual((folders[0] / "screenshot.png").read_bytes(), PNG)

    def test_a_replay_is_kept_once(self):
        token = self.pair()
        self.assertEqual(remote(FEEDBACK, "POST", token=token, body=item())[0], 200)
        status, body = remote(FEEDBACK, "POST", token=token, body=item())
        self.assertEqual((status, body["duplicate"]), (200, True))
        self.assertEqual(len(android_feedback.list_items(self.root)), 1)

    def test_no_token_or_a_revoked_one_is_refused_and_nothing_is_saved(self):
        token = self.pair()
        self.assertEqual(remote(FEEDBACK, "POST", token=None, body=item())[0], 403)
        self.assertEqual(remote(FEEDBACK, "POST", token="not-a-real-token", body=item())[0], 403)
        device = remote_devices.list_devices(self.conn)[0]
        remote_devices.revoke_device(self.conn, device["id"])
        self.assertEqual(remote(FEEDBACK, "POST", token=token, body=item())[0], 403)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_closed_remote_access_refuses_it(self):
        # A name saved but no device paired: remote access is closed, as for every remote route.
        remote_devices.set_configured_name(self.conn, TS)
        self.assertFalse(remote_devices.enabled(self.conn))
        self.assertEqual(remote(FEEDBACK, "POST", token="A" * 43, body=item())[0], 403)
        # Revoking the last device closes it again.
        token = self.pair()
        remote_devices.revoke_device(self.conn, remote_devices.list_devices(self.conn)[0]["id"])
        self.assertFalse(remote_devices.enabled(self.conn))
        self.assertEqual(remote(FEEDBACK, "POST", token=token, body=item())[0], 403)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_too_large_is_refused_by_its_declared_length_and_by_what_arrives(self):
        token = self.pair()
        big = json.dumps(item(note="x" * (android_feedback.MAX_BODY_BYTES + 10))).encode()
        self.assertEqual(raw_post(FEEDBACK, token, big), 413)
        self.assertEqual(raw_post(FEEDBACK, token, big, content_length=False), 413)
        self.assertEqual(list(self.root.iterdir()), [])
        # Just under the cap is fine.
        ok = json.dumps(item(note="ok")).encode()
        self.assertEqual(raw_post(FEEDBACK, token, ok), 200)

    def test_bad_bodies_are_refused(self):
        token = self.pair()
        for body in (item(id="../../etc"), item(note="", screenshot_base64=None),
                     item(screenshot_base64=base64.b64encode(b"GIF89a....").decode()),
                     item(screenshot_base64="not base64!")):
            self.assertEqual(remote(FEEDBACK, "POST", token=token, body=body)[0], 400, body.get("id"))
        self.assertEqual(raw_post(FEEDBACK, token, b"[1,2]"), 400)
        self.assertEqual(raw_post(FEEDBACK, token, b"{nope"), 400)

    def test_a_local_program_cant_post_as_a_device(self):
        self.pair()
        status, _ = call("POST", FEEDBACK, LOCAL, body=item())
        self.assertEqual(status, 403)

    def test_reading_it_back_is_local_only(self):
        token = self.pair()
        remote(FEEDBACK, "POST", token=token, body=item())
        for path in ("/api/feedback", f"/api/feedback/{item()['id']}", f"/api/feedback/{item()['id']}/screenshot"):
            self.assertEqual(remote(path, "GET", token=token)[0], 403, path)
        status, listing = call("GET", "/api/feedback", LOCAL)
        self.assertEqual(status, 200)
        self.assertEqual([i["id"] for i in listing["items"]], [item()["id"]])
        status, one = call("GET", f"/api/feedback/{item()['id']}", LOCAL)
        self.assertEqual((status, one["note"]), (200, item()["note"]))
        self.assertEqual(call("GET", "/api/feedback/nope-not-there", LOCAL)[0], 404)

    def test_too_many_items_is_refused(self):
        token = self.pair()
        with mock.patch.object(android_feedback, "MAX_ITEMS", 1):
            self.assertEqual(remote(FEEDBACK, "POST", token=token, body=item())[0], 200)
            self.assertEqual(remote(FEEDBACK, "POST", token=token, body=item(id="second-item-0001"))[0], 507)

    def test_the_cli_lists_and_shows(self):
        token = self.pair()
        remote(FEEDBACK, "POST", token=token, body=item())
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(android_feedback.main(["list"]), 0)
        self.assertIn(item()["id"], out.getvalue())
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(android_feedback.main(["show", item()["id"]]), 0)
        self.assertIn("screenshot.png", out.getvalue())
        self.assertIn("keyboard", out.getvalue())
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(android_feedback.main(["show", "missing-id-0000"]), 1)


if __name__ == "__main__":
    unittest.main()
