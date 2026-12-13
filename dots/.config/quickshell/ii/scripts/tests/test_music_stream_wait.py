"""music.py: a new YouTube stream address is only opened once YouTube will serve it."""
import asyncio
import importlib.util
import unittest
from pathlib import Path
from unittest import mock

_spec = importlib.util.spec_from_file_location("music", Path(__file__).resolve().parents[1] / "music" / "music.py")
music = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(music)
music.asyncio = asyncio  # the daemon imports it when it starts


class StreamWaitTest(unittest.TestCase):
    def slept(self, ready):
        with mock.patch.object(music.time, "time", return_value=100.0), \
                mock.patch.object(asyncio, "sleep", new_callable=mock.AsyncMock) as sleep:
            asyncio.run(music.wait_until(ready))
        return [round(c.args[0], 1) for c in sleep.await_args_list]

    def test_waits_for_the_named_time(self):
        self.assertEqual(self.slept(104.0), [4.3])

    def test_no_wait_once_it_has_passed_or_was_never_given(self):
        self.assertEqual((self.slept(99.0), self.slept(0.0)), ([], []))

    def test_a_far_off_time_cannot_stall_the_player(self):
        self.assertEqual(self.slept(1000.0), [15])


if __name__ == "__main__":
    unittest.main()
