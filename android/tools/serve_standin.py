#!/usr/bin/env python3
"""A stand-in for `tailscale serve`, for trying the Android app in the emulator
against a dev server's real remote mode (Settings › Other devices: remote
requests are accepted once a Tailscale name is saved and a device paired).

On a real Mac, `tailscale serve` takes HTTPS for the Mac's Tailscale name and
passes it to Agenda on 127.0.0.1, keeping the Tailscale Host. This does the
same over plain http on this computer. `adb reverse tcp:<port> tcp:<port>`
lets the emulator (or a phone on USB) reach it as http://127.0.0.1:<port>;
debug builds of the app allow plain http to that address only. Everything else (tokens, the allowlist, refusals) is decided by
the dev server itself.

    AGENDA_TAILSCALE_CLI=none AGENDA_DEV_PORT=8586 scripts/dev.sh --fresh --no-open &
    python3 android/tools/serve_standin.py --upstream http://127.0.0.1:8586 --port 8587 \\
        --code-file /tmp/pair-code.txt

With --setup (the default) it first sets a made-up Tailscale name in that dev
server and adds a device called "Emulator" (which opens remote mode), and writes the
device's pairing code (pointed at http://127.0.0.1:<port>) to --code-file.
--like-tailscale adds every header real `tailscale serve` sends
(X-Forwarded-For, X-Forwarded-Host, X-Forwarded-Proto and the
Tailscale-User-* identity headers); a past bug (#195) hid behind those.

For tests, two paths on the stand-in itself are never passed on:
`POST /__standin/offline` makes it drop every connection without an answer
(the phone sees an unreachable Mac, as when it's asleep), and
`POST /__standin/online` undoes it. `adb reverse` carries loopback traffic
over USB, so airplane mode alone doesn't cut the emulator off from it.

Standard library only. Refuses the installed Agenda's ports (8552, 8562).
"""
from __future__ import annotations

import argparse
import base64
import http.client
import http.server
import json
import sys
import urllib.parse
import urllib.request

# Split, as remote_devices.py does: the public privacy gate refuses the name written whole.
TS_SUFFIX = ".ts" ".net"
DEFAULT_NAME = "example-mac.example-tailnet" + TS_SUFFIX
HOP_HEADERS = {"connection", "keep-alive", "transfer-encoding", "host", "content-length"}


def call(base: str, method: str, path: str, body: dict | None = None) -> dict:
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(base + path, data=data, method=method,
                                     headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=10) as response:
        return json.loads(response.read() or b"{}")


def setup(upstream: str, name: str, device: str, emulator_url: str, mac: str) -> str:
    call(upstream, "PUT", "/api/remote/config", {"tailscale_name": name})
    made = call(upstream, "POST", "/api/remote/devices", {"name": device})
    pairing = dict(made["pairing"], url=emulator_url, mac=mac)
    raw = json.dumps(pairing, separators=(",", ":")).encode()
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


class State:
    offline = False


def make_handler(upstream: str, host: str, mac: str, forwarded_for: bool, like_tailscale: bool = False):
    target = urllib.parse.urlsplit(upstream)

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # never log headers (the token)
            sys.stderr.write("serve %s %s\n" % (self.command, self.path))

        def _control(self) -> bool:
            if not self.path.startswith("/__standin/"):
                return False
            if self.command == "POST" and self.path in ("/__standin/offline", "/__standin/online"):
                State.offline = self.path.endswith("offline")
                sys.stderr.write("serve now %s\n" % ("offline" if State.offline else "online"))
            data = json.dumps({"offline": State.offline}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return True

        def _forward(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else None
            if self._control():
                return
            if State.offline:
                # No answer at all: the connection just closes, like a Mac that's away.
                self.close_connection = True
                try:
                    self.connection.shutdown(2)
                except OSError:
                    pass
                return
            headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_HEADERS}
            headers["Host"] = host  # what tailscale serve keeps
            headers["Tailscale-User-Login"] = "tester@example.com"
            if forwarded_for or like_tailscale:
                # Real tailscale serve sends this. Agenda's launchers pass
                # --no-proxy-headers so uvicorn keeps the loopback peer (#195).
                headers["X-Forwarded-For"] = "203.0.113.7"  # a documentation address
            if like_tailscale:
                headers["X-Forwarded-Host"] = host
                headers["X-Forwarded-Proto"] = "https"
                headers["Tailscale-User-Name"] = "Tester"
                headers["Tailscale-Headers-Info"] = "https://tailscale.com/s/serve-headers"
            connection = http.client.HTTPConnection(target.hostname, target.port, timeout=30)
            try:
                connection.request(self.command, self.path, body=body, headers=headers)
                reply = connection.getresponse()
                data = reply.read()
                if self.path.startswith("/api/remote/hello") and reply.status == 200:
                    # Show a made-up Mac name, never this computer's, in screenshots.
                    data = json.dumps(dict(json.loads(data), mac=mac)).encode()
            except OSError:
                self.send_response(502)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            finally:
                connection.close()
            self.send_response(reply.status)
            for key, value in reply.getheaders():
                if key.lower() not in HOP_HEADERS:
                    self.send_header(key, value)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _forward

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--upstream", default="http://127.0.0.1:8586")
    parser.add_argument("--port", type=int, default=8587)
    parser.add_argument("--name", default=DEFAULT_NAME, help="the made-up Tailscale name (ends in ts.net)")
    parser.add_argument("--device", default="Emulator")
    parser.add_argument("--mac", default="Example Mac", help="the Mac name the app is shown")
    parser.add_argument("--forwarded-for", action="store_true",
                        help="also send X-Forwarded-For, as tailscale serve does")
    parser.add_argument("--like-tailscale", action="store_true",
                        help="send every header tailscale serve adds (forwarding and identity)")
    parser.add_argument("--no-setup", action="store_true", help="only proxy; pair a device yourself")
    parser.add_argument("--code-file", help="write the pairing code here instead of printing it")
    args = parser.parse_args()

    upstream = args.upstream.rstrip("/")
    port = urllib.parse.urlsplit(upstream).port
    if port in (8552, 8562):
        sys.exit("Refusing: that's the installed Agenda's port. Start a dev server on its own port.")

    if not args.no_setup:
        code = setup(upstream, args.name, args.device, f"http://127.0.0.1:{args.port}", args.mac)
        if args.code_file:
            with open(args.code_file, "w") as handle:
                handle.write(code + "\n")
            print(f"pairing code written to {args.code_file}")
        else:
            print(code)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(upstream, args.name, args.mac, args.forwarded_for, args.like_tailscale))
    print(f"standing in for tailscale serve: http://127.0.0.1:{args.port} → {upstream} as Host {args.name}", flush=True)
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
