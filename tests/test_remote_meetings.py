"""Meetings sent from Agenda for Android over remote mode (remote_meetings.py).

Most tests play requests through the whole ASGI app with the headers
tailscale serve sends. RealServerTests runs the same upload through a real
uvicorn server started the way Agenda starts it (--no-proxy-headers),
over a socket, because some problems (proxy headers, how bodies are
streamed) only show there. A temporary database and meetings folder;
never the real board, and no Tailscale."""
from __future__ import annotations

import asyncio
import hashlib
import http.client
import json
import os
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

import db
import main
import meeting_store
import remote_devices
import remote_meetings

TS = "example-mac.example-tailnet" + remote_devices.TS_SUFFIX  # (privacy gate: no literal tailnet names)
MEETING = "6f1c2a4e-8d3b-4c5a-9e7f-0123456789ab"
OTHER = "0a1b2c3d-4e5f-4a6b-8c7d-9e8f7a6b5c4d"


def adts(seconds: float = 2.0) -> bytes:
    """A made-up ADTS stream: valid frame headers (16 kHz mono AAC-LC),
    filler payloads. Enough for the Mac's checks, which read headers only."""
    frames = int(seconds * 16000 / 1024)
    out = bytearray()
    for i in range(frames):
        payload = bytes([(i * 7 + j) % 251 for j in range(90)])
        length = 7 + len(payload)
        # syncword, MPEG-4, layer 0, no CRC; LC, 16 kHz (index 8), mono
        header = bytes([
            0xFF, 0xF1,
            (1 << 6) | (8 << 2) | 0,
            (1 << 6) | ((length >> 11) & 0x3),
            (length >> 3) & 0xFF,
            ((length & 0x7) << 5) | 0x1F,
            0xFC,
        ])
        out += header + payload
    return bytes(out)


def call(method, path, headers=None, body=b"", peer="127.0.0.1"):
    """(status, parsed JSON or None) for one request through the whole app."""
    async def go():
        sent = []
        hdrs = dict(headers or {})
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
            return {"type": "http.request", "body": body, "more_body": False}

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


class Base(unittest.TestCase):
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
            for table in ("feature_flags", "remote_devices", "remote_settings", "meeting_projects",
                          "meetings", "meetings_removed"):
                self.conn.execute(f"DELETE FROM {table}")
        remote_devices.failures.clear()
        self.root = Path(tempfile.mkdtemp(dir=self.temp.name))
        env = mock.patch.dict(os.environ, {
            "AGENDA_TAILSCALE_CLI": "none",
            "AGENDA_MEETINGS_DIR": str(self.root / "meetings"),
            "AGENDA_REMOTE_UPLOADS_DIR": str(self.root / "uploads"),
        })
        env.start()
        self.addCleanup(env.stop)
        patcher = mock.patch.object(remote_devices, "mac_name", return_value="Example Mac")
        patcher.start()
        self.addCleanup(patcher.stop)
        self.audio = adts()
        self.sha = hashlib.sha256(self.audio).hexdigest()
        self.project = self.conn.execute(
            "SELECT id, stable_uuid, name FROM projects WHERE sync_deleted_at IS NULL ORDER BY id LIMIT 1"
        ).fetchone()
        if self.project is None:
            self.conn.execute(
                "INSERT INTO projects (name, category, stable_uuid, created_at, updated_at) "
                "VALUES ('Example project', 'Research', ?, '2026-12-01', '2026-12-01')",
                ("11111111-2222-4333-8444-555555555555",))
            self.project = self.conn.execute(
                "SELECT id, stable_uuid, name FROM projects ORDER BY id LIMIT 1").fetchone()

    def pair(self, name="Pixel"):
        """Save the name and pair a device, which opens remote access."""
        remote_devices.set_configured_name(self.conn, TS)
        self.token = remote_devices.add_device(self.conn, name)["pairing"]["token"]
        return self.token

    def remote(self, method, path, body=None, raw=None, token=None, extra=None):
        headers = {"host": TS, "x-forwarded-for": "203.0.113.7"}
        token = self.token if token is None else token
        if token:
            headers["authorization"] = f"Bearer {token}"
        data = b""
        if body is not None:
            data = json.dumps(body).encode()
            headers["content-type"] = "application/json"
        elif raw is not None:
            data = raw
            headers["content-type"] = "application/octet-stream"
            headers["content-length"] = str(len(raw))
        headers.update(extra or {})
        return call(method, path, headers, body=data)

    def declare(self, **over):
        body = {"meeting_id": MEETING, "size": len(self.audio), "sha256": self.sha, "content_type": "audio/aac"}
        body.update(over)
        return self.remote("POST", "/api/remote/meetings/upload", body=body)

    def chunk(self, offset, data, meeting=MEETING, **kw):
        return self.remote("PUT", f"/api/remote/meetings/audio?meeting_id={meeting}&offset={offset}", raw=data, **kw)

    def details(self, **over):
        body = {
            "meeting_id": MEETING, "title": "Weekly sync", "project_stable_id": self.project["stable_uuid"],
            "attendees": ["Sam", "Robin"], "expected_speakers": None, "sensitive": False,
            "started_at": "2026-12-21T15:00:00Z", "duration_seconds": 2.0,
            "pauses": [{"at_seconds": 1.0, "gap_seconds": 95, "reason": "call"}],
        }
        body.update(over)
        return body

    def upload_all(self, size=1000, **over):
        status, reply = self.declare()
        self.assertEqual(status, 200, reply)
        offset = reply["received"]
        while offset < len(self.audio):
            status, reply = self.chunk(offset, self.audio[offset:offset + size])
            self.assertEqual(status, 200, reply)
            offset = reply["received"]
        return self.remote("POST", "/api/remote/meetings/finish", body=self.details(**over))


class ClosedAndAuthTests(Base):
    def assertClosed(self):
        """Remote access closed: the routes don't exist for this Mac, and a
        remote request is refused as every remote request is."""
        status, _ = call("GET", f"/api/remote/meetings/status?ids={MEETING}", {"host": "127.0.0.1:8552"})
        self.assertEqual(status, 404)
        status, reply = self.declare()
        self.assertEqual(status, 403)
        self.assertFalse((self.root / "uploads").exists())
        self.assertEqual(meeting_store.pending_transcriptions(self.conn), [])

    def test_fresh_board_refuses(self):
        self.token = "A" * 43
        self.assertClosed()

    def test_no_name_refuses(self):
        self.pair()
        with self.conn:
            self.conn.execute("DELETE FROM remote_settings")
        self.assertClosed()

    def test_no_device_refuses(self):
        self.pair()
        device = self.conn.execute("SELECT id FROM remote_devices").fetchone()["id"]
        remote_devices.revoke_device(self.conn, device)
        self.assertClosed()

    def test_needs_a_paired_device(self):
        self.pair()
        body = {"meeting_id": MEETING, "size": len(self.audio), "sha256": self.sha, "content_type": "audio/aac"}
        status, _ = self.remote("POST", "/api/remote/meetings/upload", body=body, token="not-a-token")
        self.assertEqual(status, 403)
        status, _ = self.remote("POST", "/api/remote/meetings/upload", token="",
                                body={"meeting_id": MEETING})
        self.assertEqual(status, 403)
        device = self.conn.execute("SELECT id FROM remote_devices").fetchone()["id"]
        remote_devices.revoke_device(self.conn, device)
        status, _ = self.declare()
        self.assertEqual(status, 403)

    def test_routes_are_on_the_allowlist(self):
        for route in [("POST", "/api/remote/meetings/upload"), ("PUT", "/api/remote/meetings/audio"),
                      ("POST", "/api/remote/meetings/finish"), ("GET", "/api/remote/meetings/status"),
                      ("POST", "/api/remote/meetings/details")]:
            self.assertIn(route, remote_devices.REMOTE_ROUTES)
        # Other meeting routes stay out of a phone's reach.
        self.pair()
        status, _ = self.remote("GET", "/api/meetings")
        self.assertEqual(status, 403)


class UploadTests(Base):
    def setUp(self):
        super().setUp()
        self.pair()

    def test_files_like_a_drop_tagged_and_waiting_for_the_mac(self):
        status, reply = self.upload_all()
        self.assertEqual(status, 200, reply)
        self.assertEqual(reply["state"], "filed")
        row = self.conn.execute("SELECT * FROM meetings WHERE id = ?", (reply["mac_meeting_id"],)).fetchone()
        self.assertEqual(row["source"], "android")
        self.assertEqual(row["external_id"], MEETING)
        self.assertEqual(row["title"], "Weekly sync")
        self.assertEqual(row["duration_seconds"], 2.0)
        self.assertIn("phone call", row["notes_text"])
        folder = Path(row["folder"])
        self.assertEqual(folder.parent, self.root / "meetings")
        self.assertEqual(folder.name, reply["folder"])
        self.assertEqual((folder / "audio.aac").read_bytes(), self.audio)
        details = json.loads((folder / "android.json").read_text())
        self.assertEqual(details["recordedOn"], "android")
        self.assertEqual(details["device"], "Pixel")
        tags = self.conn.execute("SELECT project_id, status, source FROM meeting_projects WHERE meeting_id = ?",
                                 (row["id"],)).fetchall()
        self.assertEqual([(t["project_id"], t["status"], t["source"]) for t in tags],
                         [(self.project["id"], "tagged", "phone")])
        # The staged upload is gone; the Mac's meeting helper is asked to transcribe it.
        self.assertEqual(list((self.root / "uploads").iterdir()), [])
        pending = meeting_store.pending_transcriptions(self.conn)
        self.assertEqual([p["meeting_id"] for p in pending], [row["id"]])
        self.assertEqual(pending[0]["recorded_on"], "android")
        self.assertEqual(pending[0]["recording_id"], MEETING)
        self.assertEqual(pending[0]["audio"], str(folder / "audio.aac"))
        self.assertEqual(pending[0]["attendees"], ["Sam", "Robin"])
        self.assertEqual(pending[0]["project_name"], self.project["name"])
        self.assertEqual(pending[0]["duration_seconds"], 2.0)
        # Not yet a recording to combine or review: it has no transcript.
        self.assertEqual(meeting_store.combine_groups(self.conn), [])
        self.assertNotIn(row["id"], [p.get("meeting_id") for p in meeting_store.pending_reviews(self.conn)])

    def test_transcribed_by_the_mac(self):
        _, reply = self.upload_all()
        mac_id = reply["mac_meeting_id"]
        transcript = {"speakers": [{"key": "S1", "label": "Me", "speakingSeconds": 2}],
                      "turns": [{"speakerKey": "S1", "start": 0, "end": 1.5, "text": "Ship it on Friday."}],
                      "recordedOn": "mac", "durationSeconds": 1.5}
        status, saved = call("PUT", f"/api/meeting-transcriptions/{mac_id}", {"host": "127.0.0.1:8552",
                             "content-type": "application/json"},
                             body=json.dumps({"transcript": transcript, "markdown": "# Weekly sync"}).encode())
        self.assertEqual(status, 200, saved)
        status, reply = self.remote("GET", f"/api/remote/meetings/status?ids={MEETING},{OTHER},nonsense")
        self.assertEqual(status, 200)
        self.assertEqual(reply["meetings"][MEETING]["state"], "transcribed")
        self.assertEqual(reply["meetings"][OTHER], {"state": "unknown"})
        self.assertNotIn("nonsense", reply["meetings"])
        row = self.conn.execute("SELECT * FROM meetings WHERE id = ?", (mac_id,)).fetchone()
        meta = json.loads((Path(row["folder"]) / "meeting.json").read_text())
        self.assertEqual(meta["meetingID"], MEETING)       # the phone's id, so backfill matches the row
        self.assertEqual(meta["recordedOn"], "android")
        self.assertEqual(meta["durationSeconds"], 2.0)
        # The phone's start time stands (a drop's is moved back by its length).
        from datetime import datetime
        self.assertEqual(datetime.fromisoformat(row["started_at"]),
                         datetime.fromisoformat("2026-12-21T15:00:00+00:00"))
        self.assertEqual(main.backfill_meetings(self.root / "meetings")["imported"], 0)
        self.assertEqual(meeting_store.pending_transcriptions(self.conn), [])

    def test_finish_is_idempotent(self):
        _, first = self.upload_all()
        status, again = self.remote("POST", "/api/remote/meetings/finish", body=self.details())
        self.assertEqual(status, 200)
        self.assertEqual(again["mac_meeting_id"], first["mac_meeting_id"])
        status, declared = self.declare()
        self.assertEqual(declared["state"], "filed")
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM meetings").fetchone()[0], 1)
        self.assertEqual(len(list((self.root / "meetings").iterdir())), 1)

    def test_resumes_where_it_stopped(self):
        self.declare()
        status, reply = self.chunk(0, self.audio[:500])
        self.assertEqual(reply["received"], 500)
        # The phone lost the reply and sends the same chunk again.
        status, reply = self.chunk(0, self.audio[:500])
        self.assertEqual(status, 409)
        self.assertEqual(reply["received"], 500)
        # Declaring again (after the app restarted) says where to go on.
        _, reply = self.declare()
        self.assertEqual(reply, {"state": "uploading", "received": 500})
        status, reply = self.remote("GET", f"/api/remote/meetings/status?ids={MEETING}")
        self.assertEqual(reply["meetings"][MEETING], {"state": "uploading", "received": 500})
        status, reply = self.remote("POST", "/api/remote/meetings/finish", body=self.details())
        self.assertEqual(status, 409)
        self.assertEqual(reply["received"], 500)
        self.chunk(500, self.audio[500:])
        status, reply = self.remote("POST", "/api/remote/meetings/finish", body=self.details())
        self.assertEqual((status, reply["state"]), (200, "filed"))

    def test_a_changed_file_starts_over(self):
        self.declare()
        self.chunk(0, self.audio[:500])
        self.audio = self.audio[:-97]
        self.sha = hashlib.sha256(self.audio).hexdigest()
        _, reply = self.declare()
        self.assertEqual(reply["received"], 0)

    def test_size_caps(self):
        status, reply = self.declare(size=remote_meetings.MAX_AUDIO_BYTES + 1)
        self.assertEqual(status, 413)
        self.assertIn("MB", reply["detail"])
        self.declare()
        status, _ = self.chunk(0, self.audio + b"\x00" * 10)
        self.assertEqual(status, 413)
        with mock.patch.object(remote_meetings, "MAX_CHUNK_BYTES", 100):
            status, _ = self.chunk(0, self.audio[:101])
        self.assertEqual(status, 413)
        self.assertEqual(remote_meetings.received(MEETING), 0)

    def test_content_types(self):
        status, _ = self.declare(content_type="audio/ogg")
        self.assertEqual(status, 415)
        status, _ = self.declare(content_type="text/plain")
        self.assertEqual(status, 415)
        self.declare()
        status, _ = self.chunk(0, self.audio[:100], extra={"content-type": "audio/aac"})
        self.assertEqual(status, 415)
        status, _ = self.remote("POST", "/api/remote/meetings/finish", raw=b"{}")
        self.assertEqual(status, 415)

    def test_rejects_bad_ids_and_damaged_audio(self):
        status, _ = self.declare(meeting_id="../../etc")
        self.assertEqual(status, 422)
        status, _ = self.declare(sha256="abc")
        self.assertEqual(status, 422)
        # Bytes that don't match the SHA-256: thrown away, sent again.
        self.declare()
        self.chunk(0, b"\x00" * len(self.audio))
        status, reply = self.remote("POST", "/api/remote/meetings/finish", body=self.details())
        self.assertEqual((status, reply["received"]), (409, 0))
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM meetings").fetchone()[0], 0)
        # Matching SHA-256 but not AAC: refused too.
        self.audio = b"not audio at all" * 10
        self.sha = hashlib.sha256(self.audio).hexdigest()
        status, reply = self.upload_all()
        self.assertEqual(status, 409)

    def test_removed_on_the_mac_stops_the_phone(self):
        _, reply = self.upload_all()
        meeting_store.delete(self.conn, reply["mac_meeting_id"])
        _, status_reply = self.remote("GET", f"/api/remote/meetings/status?ids={MEETING}")
        self.assertEqual(status_reply["meetings"][MEETING], {"state": "removed"})
        _, declared = self.declare()
        self.assertEqual(declared["state"], "removed")
        # "Send again" on the phone brings it back.
        _, declared = self.declare(resend=True)
        self.assertEqual(declared, {"state": "uploading", "received": 0})

    def test_details_after_filing(self):
        _, reply = self.upload_all(sensitive=False)
        mac_id = reply["mac_meeting_id"]
        other = self.conn.execute(
            "INSERT INTO projects (name, category, stable_uuid, created_at, updated_at) VALUES "
            "('Second project', 'Research', '99999999-2222-4333-8444-555555555555', '2026-12-01', '2026-12-01')"
        ).lastrowid
        status, reply = self.remote("POST", "/api/remote/meetings/details", body={
            "meeting_id": MEETING, "title": "Planning", "attendees": ["Sam"], "sensitive": True,
            "project_stable_id": "99999999-2222-4333-8444-555555555555", "expected_speakers": 2})
        self.assertEqual((status, reply["state"]), (200, "filed"))
        row = self.conn.execute("SELECT * FROM meetings WHERE id = ?", (mac_id,)).fetchone()
        self.assertEqual(row["title"], "Planning")
        self.assertIsNotNone(row["sensitive_at"])
        self.assertEqual([p["name"] for p in json.loads(row["participants_json"])], ["Sam"])
        tagged = {r[0] for r in self.conn.execute(
            "SELECT project_id FROM meeting_projects WHERE meeting_id = ? AND status = 'tagged'", (mac_id,))}
        self.assertEqual(tagged, {self.project["id"], other})
        self.assertEqual(meeting_store.pending_transcriptions(self.conn)[0]["expected_speakers"], 2)
        status, _ = self.remote("POST", "/api/remote/meetings/details", body={"meeting_id": OTHER})
        self.assertEqual(status, 404)

    def test_just_me_and_a_made_up_title(self):
        _, reply = self.upload_all(title="", attendees=["Sam"], expected_speakers=1, sensitive=True)
        row = self.conn.execute("SELECT * FROM meetings WHERE id = ?", (reply["mac_meeting_id"],)).fetchone()
        self.assertTrue(row["title"].startswith("Note "))
        self.assertIsNotNone(row["sensitive_at"])
        pending = meeting_store.pending_transcriptions(self.conn)[0]
        self.assertEqual((pending["expected_speakers"], pending["attendees"]), (1, []))

    def test_pause_notes_read_plainly(self):
        notes = remote_meetings.pause_notes([
            {"at_seconds": 95, "gap_seconds": 61, "reason": "call"},
            {"at_seconds": 300, "gap_seconds": 0, "reason": "interrupted"},
            "junk",
        ])
        self.assertEqual(notes.splitlines(), [
            "[0:01:35] Recording paused: a phone call, for 0:01:01.",
            "[0:05:00] Recording stopped unexpectedly; the phone kept what it had.",
        ])

    def test_stale_uploads_are_swept(self):
        self.declare()
        self.chunk(0, self.audio[:100])
        self.assertEqual(remote_meetings.sweep_stale(time.time() + 31 * 86400), 2)
        _, reply = self.declare()
        self.assertEqual(reply["received"], 0)


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class RealServerTests(Base):
    """The upload through a real uvicorn server, as Agenda for Mac starts it
    (--no-proxy-headers), with the headers tailscale serve adds."""

    def setUp(self):
        super().setUp()
        self.pair()
        import uvicorn
        self.port = _free_port()
        config = uvicorn.Config(main.app, host="127.0.0.1", port=self.port, proxy_headers=False,
                                log_level="warning", lifespan="off")
        self.server = uvicorn.Server(config)
        thread = threading.Thread(target=self.server.run, daemon=True)
        thread.start()
        deadline = time.time() + 10
        while not self.server.started and time.time() < deadline:
            time.sleep(0.05)
        self.assertTrue(self.server.started)

        def stop():
            self.server.should_exit = True
            thread.join(timeout=10)
        self.addCleanup(stop)

    def request(self, method, path, body=b"", headers=None, chunked=False):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        hdrs = {"Host": TS, "X-Forwarded-For": "203.0.113.7", "X-Forwarded-Host": TS,
                "Tailscale-User-Login": "someone@example.com", "Authorization": f"Bearer {self.token}"}
        hdrs.update(headers or {})
        if chunked:
            conn.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
            for k, v in hdrs.items():
                conn.putheader(k, v)
            conn.putheader("Transfer-Encoding", "chunked")
            conn.endheaders()
            for i in range(0, len(body), 300):
                piece = body[i:i + 300]
                conn.send(f"{len(piece):x}\r\n".encode() + piece + b"\r\n")
            conn.send(b"0\r\n\r\n")
        else:
            conn.request(method, path, body=body, headers=hdrs)
        response = conn.getresponse()
        data = response.read()
        conn.close()
        return response.status, json.loads(data) if data else None

    def test_upload_through_uvicorn(self):
        js = {"Content-Type": "application/json"}
        status, reply = self.request("POST", "/api/remote/meetings/upload", json.dumps({
            "meeting_id": MEETING, "size": len(self.audio), "sha256": self.sha, "content_type": "audio/aac",
        }).encode(), js)
        self.assertEqual(status, 200, reply)
        half = len(self.audio) // 2
        octet = {"Content-Type": "application/octet-stream"}
        status, reply = self.request("PUT", f"/api/remote/meetings/audio?meeting_id={MEETING}&offset=0",
                                     self.audio[:half], octet)
        self.assertEqual((status, reply["received"]), (200, half), reply)
        # A proxy may stream the body without a length.
        status, reply = self.request("PUT", f"/api/remote/meetings/audio?meeting_id={MEETING}&offset={half}",
                                     self.audio[half:], octet, chunked=True)
        self.assertEqual((status, reply["received"]), (200, len(self.audio)), reply)
        status, reply = self.request("POST", "/api/remote/meetings/finish", json.dumps(self.details()).encode(), js)
        self.assertEqual((status, reply["state"]), (200, "filed"), reply)
        status, reply = self.request("GET", f"/api/remote/meetings/status?ids={MEETING}")
        self.assertEqual(reply["meetings"][MEETING]["state"], "filed")
        # A browser page can't use these routes, even with the token.
        status, _ = self.request("GET", f"/api/remote/meetings/status?ids={MEETING}",
                                 headers={"Origin": "https://example.com"})
        self.assertEqual(status, 403)


if __name__ == "__main__":
    unittest.main()
