#!/usr/bin/env python3
"""A stand-in for a Mac in remote mode, for trying the Android app in the emulator.

It sits in front of a dev server started from this checkout and does what
remote mode (the `remote_devices` Labs switch) and `tailscale serve` do
together: it answers `GET /api/remote/hello`, demands
`Authorization: Bearer <token>`, and passes only the remote allowlist on to
the dev server. Use it until your checkout has remote mode; after that, the
real thing is better (see android/README.md).

    AGENDA_DEV_PORT=8586 scripts/dev.sh --fresh --no-open &
    python3 android/tools/fake_remote_mac.py --upstream http://127.0.0.1:8586 --port 8587

It prints a pairing code for http://10.0.2.2:8587 (the emulator's name for this
computer). Debug builds of the app accept plain http to that address only.
Standard library only. Never point --upstream at the installed Agenda (8552).
"""
from __future__ import annotations

import argparse
import base64
import http.server
import json
import secrets
import sys
import urllib.error
import urllib.request

ALLOWED = {
    ("GET", "/api/sync/canonical-v2"),
    ("GET", "/api/sync/board-order"),
    ("POST", "/api/sync/mutations"),
    ("GET", "/api/sync/results"),
    ("GET", "/api/sync/conflicts"),
}


def make_handler(upstream: str, token: str, mac: str):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):  # never log headers (the token)
            sys.stderr.write("fake-mac %s %s\n" % (self.command, self.path))

        def _send(self, status: int, body: bytes, content_type="application/json"):
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _authorized(self) -> bool:
            given = self.headers.get("Authorization", "")
            return secrets.compare_digest(given, f"Bearer {token}")

        def _handle(self):
            path = self.path.split("?", 1)[0]
            if not self._authorized():
                return self._send(403, b'{"detail":"not a paired device"}')
            if (self.command, path) == ("GET", "/api/remote/hello"):
                body = {"ok": True, "mac": mac, "agenda_version": "dev", "sync_schema": 2, "device": "Emulator"}
                return self._send(200, json.dumps(body).encode())
            if (self.command, path) not in ALLOWED:
                return self._send(403, b'{"detail":"route not allowed remotely"}')
            length = int(self.headers.get("Content-Length") or 0)
            data = self.rfile.read(length) if length else None
            req = urllib.request.Request(upstream + self.path, data=data, method=self.command,
                                         headers={"Content-Type": "application/json"})
            try:
                with urllib.request.urlopen(req, timeout=20) as resp:
                    return self._send(resp.status, resp.read())
            except urllib.error.HTTPError as error:
                return self._send(error.code, error.read())
            except OSError:
                return self._send(502, b'{"detail":"dev server not reachable"}')

        do_GET = _handle
        do_POST = _handle

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--upstream", required=True, help="the dev server, e.g. http://127.0.0.1:8586")
    parser.add_argument("--port", type=int, default=8587)
    parser.add_argument("--token", default=None, help="fixed token (default: a new random one)")
    parser.add_argument("--mac", default="Test Mac")
    parser.add_argument("--code-file", default=None, help="also write the copyable code here")
    args = parser.parse_args()
    upstream = args.upstream.rstrip("/")
    if upstream.endswith(":8552") or upstream.endswith(":8562"):
        print("Refusing: that's an installed Agenda, not a dev server.", file=sys.stderr)
        return 2
    token = args.token or base64.urlsafe_b64encode(secrets.token_bytes(32)).decode().rstrip("=")
    payload = {"v": 1, "url": f"http://10.0.2.2:{args.port}", "token": token, "mac": args.mac}
    qr_text = json.dumps(payload, separators=(",", ":"))
    code = base64.urlsafe_b64encode(qr_text.encode()).decode().rstrip("=")
    if args.code_file:
        with open(args.code_file, "w") as handle:
            handle.write(code + "\n")
    print(f"Pairing code (paste into the app):\n{code}\n", flush=True)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(upstream, token, args.mac))
    print(f"fake Mac on http://127.0.0.1:{args.port} → {upstream}", flush=True)
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
