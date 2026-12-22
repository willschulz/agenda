"""Use Agenda on your other devices (Settings › Other devices).

A phone on the user's own tailnet reaches this Mac through `tailscale serve`,
which proxies https://<the Mac's Tailscale name> to Agenda on 127.0.0.1. Agenda
otherwise answers only requests addressed to this Mac (main.request_refusal),
so a proxied request, whose Host is the ts.net name, is refused unless
`remote_refusal` below accepts it. It accepts one only when every one of these
holds:

- remote access is open (`enabled` below): the user has saved this Mac's
  Tailscale name *and* paired at least one device that hasn't been revoked.
  A fresh board has neither, so it accepts nothing remote; revoking the last
  device closes it again;
- the peer is loopback (the request came through tailscale serve on this Mac;
  the server never listens anywhere else);
- the Host is the ts.net name the user configured;
- it carries `Authorization: Bearer <token>` for a paired device that hasn't
  been revoked (tokens are stored as SHA-256 hashes, compared in constant time);
- the method and path are on REMOTE_ROUTES.

While remote access isn't open nothing here runs for a local request, and
every other request is refused exactly as before. Tokens never reach a log: Agenda logs
the reason for a refusal and the path, never headers.

The tables are this Mac's own (db._migrate_add_remote_devices) and are not
part of iCloud sync. Revoking keeps the row (revoked_at), so the list of
devices that ever had access stays on the board.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import plistlib
import re
import secrets
import shutil
import socket
import sqlite3
import subprocess
import threading
import time
from collections import deque
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

SYNC_SCHEMA = 2
PAIRING_VERSION = 1

# What a paired device may call, as (method, path). Nothing else is reachable
# remotely: not Settings, not the feature switches, not pairing itself.
# Meeting uploads from Android are added here when they exist (0051, Agent C).
REMOTE_ROUTES: frozenset[tuple[str, str]] = frozenset({
    ("GET", "/api/remote/hello"),
    ("GET", "/api/sync/canonical-v2"),
    ("GET", "/api/sync/board-order"),
    ("POST", "/api/sync/mutations"),
    ("GET", "/api/sync/results"),
    ("GET", "/api/sync/conflicts"),
    # A tester's note and screenshot (android_feedback.py), size-capped.
    ("POST", "/api/remote/feedback"),
    # Meetings recorded on the phone (remote_meetings.py).
    ("POST", "/api/remote/meetings/upload"),
    ("PUT", "/api/remote/meetings/audio"),
    ("POST", "/api/remote/meetings/finish"),
    ("GET", "/api/remote/meetings/status"),
    ("POST", "/api/remote/meetings/details"),
})

LOOPBACK_PEERS = {"127.0.0.1", "::1", "::ffff:127.0.0.1"}
# Headers a reverse proxy adds. A request that carries one came through a
# proxy, even if its Host was rewritten to look local, so while remote access
# is open it's treated as remote (and must pass every check above).
PROXY_HEADERS = ("x-forwarded-for", "x-forwarded-host", "tailscale-user-login",
                 "tailscale-user-name", "tailscale-headers-info")
# Tailscale's MagicDNS names end in this. Spelled in two parts because the
# public privacy gate (scripts/privacy-patterns.txt) refuses tailnet names, so
# no tracked file may contain one, not even an example.
TS_SUFFIX = ".ts" ".net"
TS_NAME = re.compile(r"^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*"
                     + re.escape(TS_SUFFIX) + "$")
DEVICE_NAME_MAX = 60
LAST_SEEN_EVERY_SECONDS = 30

# Where the Tailscale command line lives on a Mac: on PATH (the standalone or
# Homebrew install), or inside the app (the Mac App Store app keeps it there).
TAILSCALE_CANDIDATES = (
    "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    "/usr/local/bin/tailscale",
    "/opt/homebrew/bin/tailscale",
)


def enabled(conn: sqlite3.Connection) -> bool:
    """Whether remote access is open: the gate main.py checks before any
    remote request is considered at all. Open only once the user has done
    both explicit steps in Settings: saved this Mac's Tailscale name, and
    paired a device that hasn't been revoked since. (This replaced the Labs
    switch "remote_devices", whose stored value is now ignored: see
    features.RETIRED_KEYS.) remote_refusal still checks everything else."""
    if not configured_name(conn):
        return False
    return conn.execute("SELECT 1 FROM remote_devices WHERE revoked_at IS NULL LIMIT 1").fetchone() is not None


def _now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def hash_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


# ---------------------------------------------------------------------------
# Configuration: the Mac's ts.net name (remote_settings table)
# ---------------------------------------------------------------------------

def normalize_ts_name(value: str) -> str:
    """A pasted URL ("https://Name.<tailnet>.ts" ".net./", any case) -> the bare
    lower-case name.
    Raises ValueError unless it's a ts.net name."""
    name = (value or "").strip().lower()
    name = re.sub(r"^https?://", "", name).split("/", 1)[0].rstrip(".")
    if ":" in name:
        name = name.split(":", 1)[0]
    if not TS_NAME.match(name):
        raise ValueError("Enter this Mac's Tailscale name. It ends in ts.net, and the "
                         "Tailscale app shows it.")
    return name


def configured_name(conn: sqlite3.Connection) -> Optional[str]:
    row = conn.execute("SELECT value FROM remote_settings WHERE key = 'tailscale_name'").fetchone()
    return row[0] if row and row[0] else None


def set_configured_name(conn: sqlite3.Connection, value: str) -> str:
    name = normalize_ts_name(value)
    with conn:
        conn.execute(
            "INSERT INTO remote_settings (key, value) VALUES ('tailscale_name', ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value", (name,))
    return name


def tailscale_cli() -> Optional[str]:
    """The Tailscale command line, or None. AGENDA_TAILSCALE_CLI names it
    when it's somewhere else, or "none" to never ask (tests, walkthroughs)."""
    override = os.environ.get("AGENDA_TAILSCALE_CLI", "").strip()
    if override:
        return None if override.lower() == "none" else (override if Path(override).is_file() else None)
    found = shutil.which("tailscale")
    if found:
        return found
    return next((p for p in TAILSCALE_CANDIDATES if Path(p).is_file()), None)


def detect_tailscale(timeout: float = 4.0) -> dict[str, Any]:
    """What `tailscale status --json` says about this Mac. Reads only; never
    changes Tailscale settings. Never raises."""
    cli = tailscale_cli()
    if not cli:
        return {"cli": None, "name": None, "error": "Tailscale isn't installed on this Mac."}
    try:
        out = subprocess.run([cli, "status", "--json"], capture_output=True, text=True,
                             timeout=timeout, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return {"cli": cli, "name": None, "error": "Tailscale didn't answer. Is it running?"}
    try:
        data = json.loads(out.stdout or "{}")
    except ValueError:
        data = {}
    dns = ((data.get("Self") or {}).get("DNSName") or "").rstrip(".").lower()
    try:
        return {"cli": cli, "name": normalize_ts_name(dns), "error": None}
    except ValueError:
        state = data.get("BackendState")
        msg = "Tailscale is installed but not signed in." if state and state != "Running" \
            else "Tailscale didn't report a name for this Mac. Is MagicDNS on?"
        return {"cli": cli, "name": None, "error": msg}


def serve_command(cli: Optional[str], port: int) -> str:
    """The one command that publishes Agenda to the user's own tailnet (never
    Funnel, which would publish it to the internet)."""
    exe = "tailscale"
    if cli and shutil.which("tailscale") != cli:
        exe = cli.replace(" ", "\\ ")
    return f"{exe} serve --bg http://127.0.0.1:{int(port)}"


def mac_name() -> str:
    try:
        out = subprocess.run(["scutil", "--get", "ComputerName"], capture_output=True,
                             text=True, timeout=2, check=False)
        if out.returncode == 0 and out.stdout.strip():
            return out.stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        pass
    return socket.gethostname().split(".", 1)[0] or "Mac"


def agenda_version() -> str:
    """The app's version, from the bundle this server runs in
    (Agenda.app/Contents/Resources/server/remote_devices.py); "dev" otherwise."""
    plist = Path(__file__).resolve().parents[2] / "Info.plist"
    try:
        with plist.open("rb") as fh:
            info = plistlib.load(fh)
        return str(info.get("CFBundleShortVersionString") or "dev")
    except (OSError, ValueError, plistlib.InvalidFileException):
        return "dev"


# ---------------------------------------------------------------------------
# Devices (remote_devices table)
# ---------------------------------------------------------------------------

def _device(row: sqlite3.Row) -> dict[str, Any]:
    return {"id": row["id"], "name": row["name"], "created_at": row["created_at"],
            "last_seen_at": row["last_seen_at"]}


def list_devices(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    rows = conn.execute("SELECT * FROM remote_devices WHERE revoked_at IS NULL "
                        "ORDER BY created_at DESC, id DESC").fetchall()
    return [_device(r) for r in rows]


def pairing_code(payload: dict[str, Any]) -> str:
    """The copyable form of the pairing payload: its JSON, base64url without
    padding, so a chat app can't curl its quotes."""
    raw = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def add_device(conn: sqlite3.Connection, name: str, mac: Optional[str] = None) -> dict[str, Any]:
    """Pair a device: store only its token's hash; return the token once,
    inside the pairing payload, its QR text and its copyable code."""
    name = " ".join((name or "").split())[:DEVICE_NAME_MAX]
    if not name:
        raise ValueError("Give the device a name, like “Pixel”.")
    host = configured_name(conn)
    if not host:
        raise ValueError("Set this Mac's Tailscale name first.")
    token = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode("ascii").rstrip("=")
    now = _now()
    with conn:
        cur = conn.execute(
            "INSERT INTO remote_devices (name, token_hash, created_at) VALUES (?, ?, ?)",
            (name, hash_token(token), now))
    row = conn.execute("SELECT * FROM remote_devices WHERE id = ?", (cur.lastrowid,)).fetchone()
    payload = {"v": PAIRING_VERSION, "url": f"https://{host}", "token": token, "mac": mac or mac_name()}
    return {"device": _device(row), "pairing": payload,
            "qr_text": json.dumps(payload, separators=(",", ":"), ensure_ascii=False),
            "code": pairing_code(payload)}


def revoke_device(conn: sqlite3.Connection, device_id: int) -> bool:
    with conn:
        cur = conn.execute("UPDATE remote_devices SET revoked_at = ? "
                           "WHERE id = ? AND revoked_at IS NULL", (_now(), device_id))
    return cur.rowcount > 0


def device_for_token(conn: sqlite3.Connection, token: str) -> Optional[sqlite3.Row]:
    """The unrevoked device this token belongs to. Compares every stored hash
    in constant time, so timing says nothing about how close a guess was."""
    if not token:
        return None
    wanted = hash_token(token)
    match = None
    for row in conn.execute("SELECT * FROM remote_devices WHERE revoked_at IS NULL"):
        if hmac.compare_digest(row["token_hash"], wanted):
            match = row
    return match


def touch(conn: sqlite3.Connection, device: sqlite3.Row) -> None:
    """Record when a device was last seen, at most every LAST_SEEN_EVERY_SECONDS."""
    last = device["last_seen_at"]
    if last:
        try:
            age = (datetime.now(timezone.utc) - datetime.fromisoformat(last)).total_seconds()
            if age < LAST_SEEN_EVERY_SECONDS:
                return
        except ValueError:
            pass
    with conn:
        conn.execute("UPDATE remote_devices SET last_seen_at = ? WHERE id = ?", (_now(), device["id"]))


# ---------------------------------------------------------------------------
# Guessing tokens: after too many wrong ones, wrong ones are answered slowly
# with 429. Valid tokens are never held up. (Tokens are 256 random bits, so
# this only blunts a misbehaving client; it isn't what makes them safe.)
# ---------------------------------------------------------------------------

FAILURE_WINDOW_SECONDS = 60.0
FAILURE_LIMIT = 20


class _Failures:
    def __init__(self) -> None:
        self.times: deque[float] = deque()
        self.lock = threading.Lock()

    def add(self) -> bool:
        """Record a failure; True if the limit is now exceeded."""
        now = time.monotonic()
        with self.lock:
            while self.times and now - self.times[0] > FAILURE_WINDOW_SECONDS:
                self.times.popleft()
            self.times.append(now)
            return len(self.times) > FAILURE_LIMIT

    def clear(self) -> None:
        with self.lock:
            self.times.clear()


failures = _Failures()


# ---------------------------------------------------------------------------
# The decision
# ---------------------------------------------------------------------------

class Decision:
    """Outcome of remote_refusal: status 0 means accepted (device is set)."""
    __slots__ = ("status", "reason", "device")

    def __init__(self, status: int, reason: str = "", device: Optional[sqlite3.Row] = None):
        self.status, self.reason, self.device = status, reason, device


def looks_proxied(headers) -> bool:
    return any(headers.get(h) is not None for h in PROXY_HEADERS)


def bearer(authorization: Optional[str]) -> str:
    if not authorization:
        return ""
    scheme, _, value = authorization.strip().partition(" ")
    return value.strip() if scheme.lower() == "bearer" else ""


def remote_refusal(conn: sqlite3.Connection, *, method: str, path: str, host_name: str,
                   peer: Optional[str], headers) -> Decision:
    """Decide a remote request (remote access is known to be open)."""
    if peer not in LOOPBACK_PEERS:
        return Decision(403, "Agenda answers other devices only through Tailscale on this Mac.")
    expected = configured_name(conn)
    if not expected or host_name.rstrip(".") != expected:
        return Decision(403, "Agenda answers only requests addressed to this Mac.")
    if headers.get("origin") is not None:
        return Decision(403, "Agenda answers other devices only from the Agenda app, not a web page.")
    token = bearer(headers.get("authorization"))
    device = device_for_token(conn, token) if token else None
    if device is None:
        slow = failures.add()
        if slow:
            return Decision(429, "Too many wrong pairing codes. Wait a minute and try again.")
        return Decision(403, "This device isn't paired with this Mac, or it was removed. Pair it again in Agenda's Settings.")
    if (method.upper(), path) not in REMOTE_ROUTES:
        return Decision(403, "Paired devices can't use this part of Agenda.")
    touch(conn, device)
    return Decision(0, device=device)
