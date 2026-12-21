"""Requests another website makes through the visitor's browser are refused
(main.request_refusal and the _refuse_other_sites middleware)."""
from __future__ import annotations

import asyncio
import unittest

import main


def call(method, path, headers):
    async def go():
        sent = []
        scope = {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": method,
                 "path": path, "raw_path": b"", "query_string": b"", "root_path": "", "scheme": "http",
                 "server": ("127.0.0.1", 8552), "client": ("127.0.0.1", 1),
                 "headers": [(k.encode(), v.encode()) for k, v in headers.items()]}

        async def receive():
            return {"type": "http.request", "body": b"{}", "more_body": False}

        async def send(message):
            sent.append(message)
        await main.app(scope, receive, send)
        return sent[0]["status"]
    return asyncio.run(go())


class RequestRefusalTests(unittest.TestCase):
    def test_this_mac_is_allowed(self):
        for host in ("127.0.0.1:8552", "localhost:8551", "LOCALHOST", "[::1]:8552", "127.0.0.1"):
            self.assertIsNone(main.request_refusal("GET", host, None), host)
            self.assertIsNone(main.request_refusal("POST", host, f"http://{host.lower()}"), host)

    def test_programs_without_browser_headers_are_allowed(self):
        self.assertIsNone(main.request_refusal("POST", None, None))
        self.assertIsNone(main.request_refusal("DELETE", "127.0.0.1:8552", None))

    def test_other_names_for_this_mac_are_refused(self):
        """DNS rebinding: another site's domain pointed at 127.0.0.1."""
        for host in ("rebound.example:8552", "127.0.0.1.rebound.example", "203.0.113.5:8552", "[::2]:8552", ""):
            self.assertIsNotNone(main.request_refusal("GET", host, None), host)

    def test_changes_from_other_pages_are_refused(self):
        for origin in ("https://example.com", "http://127.0.0.1:3000", "http://localhost:8552", "null", ""):
            self.assertIsNotNone(main.request_refusal("POST", "127.0.0.1:8552", origin), origin)
        self.assertIsNone(main.request_refusal("GET", "127.0.0.1:8552", "https://example.com"))  # reads aren't changes


class MiddlewareTests(unittest.TestCase):
    def test_refused_before_any_route_runs(self):
        self.assertEqual(call("GET", "/api/projects", {"host": "rebound.example:8552"}), 403)
        self.assertEqual(call("DELETE", "/api/todos/1", {"host": "127.0.0.1:8552", "origin": "https://example.com"}), 403)
        self.assertEqual(call("POST", "/api/projects", {"host": "127.0.0.1:8552", "origin": "https://example.com",
                                                        "content-type": "text/plain"}), 403)

    def test_own_requests_reach_the_routes(self):
        # 404 and 422 come from the routes themselves, past the guard.
        self.assertEqual(call("GET", "/api/no-such-route", {"host": "127.0.0.1:8552"}), 404)
        self.assertEqual(call("POST", "/api/projects", {"host": "127.0.0.1:8552", "origin": "http://127.0.0.1:8552",
                                                        "content-type": "application/json"}), 422)


if __name__ == "__main__":
    unittest.main()
