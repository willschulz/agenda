"""The board's SSE stream must end when the server shuts down.

Uvicorn's graceful shutdown (Ctrl-C, SIGTERM, or a --reload restart) waits
for every open response to finish. A stream that never ends kept the server
in "Waiting for connections to close" forever whenever a board tab was open.
"""

import asyncio
import signal
import unittest

import main


class _FakeRequest:
    async def is_disconnected(self) -> bool:
        return False


class SseShutdownTests(unittest.TestCase):
    def setUp(self):
        # Each test runs its own event loop; the module-level event binds to
        # the first loop that waits on it, so start every test with a new one.
        main._shutting_down = False
        main._board_event = asyncio.Event()

    def tearDown(self):
        main._shutting_down = False

    def test_stream_ends_when_shutdown_begins(self):
        async def scenario():
            response = await main.board_events(_FakeRequest())
            stream = response.body_iterator
            first = await anext(stream)
            self.assertTrue(first.startswith("data: "))

            pending = asyncio.ensure_future(anext(stream))
            await asyncio.sleep(0.05)
            self.assertFalse(pending.done(), "stream should be waiting for a change")

            main._begin_shutdown()
            with self.assertRaises(StopAsyncIteration):
                await asyncio.wait_for(pending, timeout=2)

        asyncio.run(scenario())

    def test_stream_still_delivers_changes(self):
        async def scenario():
            response = await main.board_events(_FakeRequest())
            stream = response.body_iterator
            await anext(stream)
            pending = asyncio.ensure_future(anext(stream))
            await asyncio.sleep(0.05)
            main._notify_change()
            chunk = await asyncio.wait_for(pending, timeout=2)
            self.assertEqual(chunk, f"data: {main._board_version}\n\n")
            await stream.aclose()

        asyncio.run(scenario())

    def test_signal_hook_wakes_streams_and_chains_previous_handler(self):
        seen = []

        def server_handler(signum, frame):
            seen.append(signum)

        original = signal.signal(signal.SIGTERM, server_handler)
        try:
            async def scenario():
                restore = main._install_shutdown_signal_hook(asyncio.get_running_loop())
                try:
                    signal.raise_signal(signal.SIGTERM)
                    await asyncio.sleep(0.05)
                finally:
                    restore()
                self.assertIs(signal.getsignal(signal.SIGTERM), server_handler)

            asyncio.run(scenario())
        finally:
            signal.signal(signal.SIGTERM, original)

        self.assertEqual(seen, [signal.SIGTERM])
        self.assertTrue(main._shutting_down)


if __name__ == "__main__":
    unittest.main()
