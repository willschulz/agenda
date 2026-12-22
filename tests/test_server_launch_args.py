"""Both ways Agenda starts its server keep the real peer address.

tailscale serve adds X-Forwarded-For. With uvicorn's default proxy headers
on, a request from 127.0.0.1 carrying that header gets the forwarded address
as its peer, so remote mode (remote_devices.py), which accepts only a
loopback peer, would refuse every paired device. The server listens only on
127.0.0.1, so nothing needs the forwarded address."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ServerLaunchArgsTests(unittest.TestCase):
    def test_mac_app_turns_off_proxy_headers(self):
        text = (ROOT / "mac/Agenda/Sources/Agenda/PythonSupervisor.swift").read_text()
        self.assertIn('"--no-proxy-headers"', text)

    def test_dev_server_turns_off_proxy_headers(self):
        text = (ROOT / "scripts/dev.sh").read_text()
        self.assertIn("--no-proxy-headers", text)

    def test_proxy_headers_would_replace_the_loopback_peer(self):
        import asyncio
        from uvicorn.middleware.proxy_headers import ProxyHeadersMiddleware
        seen = {}

        async def app(scope, receive, send):
            seen["client"] = scope["client"]

        scope = {"type": "http", "client": ("127.0.0.1", 50000), "scheme": "http",
                 "headers": [(b"x-forwarded-for", b"203.0.113.9")]}
        # What uvicorn does by default (proxy headers on, trusting 127.0.0.1),
        # which is why both launchers turn it off:
        asyncio.run(ProxyHeadersMiddleware(app, trusted_hosts="127.0.0.1")(scope, None, None))
        self.assertEqual(seen["client"][0], "203.0.113.9")

if __name__ == "__main__":
    unittest.main()
