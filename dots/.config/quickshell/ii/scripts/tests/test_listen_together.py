"""together.py: the wire format, what is accepted from other people, and what a guest may do."""
import asyncio
import importlib.util
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location("together", Path(__file__).resolve().parents[1] / "music" / "together.py")
together = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(together)


def song(vid="abcdefghijk", **extra):
    return dict({"id": vid, "title": "Song", "artist": "Someone", "album": "", "duration": 200_000,
                 "thumbnail": "https://lh3.googleusercontent.com/x=w800"}, **extra)


class WireTest(unittest.TestCase):
    def test_bytes_match_protobuf(self):
        # field 1 varint, field 2 length-delimited, as protoc lays them out
        self.assertEqual(together.encode("ping", {"client_time": 300, "sequence": 1}), b"\x08\xac\x02\x10\x01")
        self.assertEqual(together.encode("create_room", {"username": "ab"}), b"\x0a\x02ab")

    def test_a_nested_repeated_message_survives_gzip(self):
        sent = {"action": "change_track", "position": 65_000, "track_info": song(), "queue": [song()] * 4,
                "replace_queue": True, "volume": 0.5, "server_time": -1}
        kind, got = together.unpack(together.pack("sync_playback", sent, True))
        self.assertEqual(kind, "sync_playback")
        self.assertEqual((got["position"], got["replace_queue"], got["volume"], got["server_time"]),
                         (65_000, True, 0.5, -1))
        self.assertEqual([t["id"] for t in got["queue"]], ["abcdefghijk"] * 4)

    def test_unknown_fields_are_skipped_and_broken_ones_refused(self):
        self.assertEqual(together.decode("create_room", b"\x0a\x02ab\x98\x06\x01")["username"], "ab")
        for broken in (b"\x0a\x09ab", b"\x08\x01", b"\x0a"):
            with self.assertRaises(ValueError):
                together.decode("create_room", broken)


class FromOthersTest(unittest.TestCase):
    def test_only_real_youtube_ids_are_accepted(self):
        for bad in ("../../etc/pw", "abc", "abcdefghij*", "abcdefghijk/x", ""):
            self.assertIsNone(together.from_wire(song(bad)), bad)
        self.assertEqual(together.from_wire(song())["duration"], 200)

    def test_cover_art_only_from_youtube(self):
        for url in ("https://example.com/a.jpg", "http://lh3.googleusercontent.com/a", "file:///etc/passwd",
                    "https://ytimg.com.example.com/a"):
            self.assertEqual(together.safe_art(url), "", url)
        self.assertTrue(together.safe_art("https://i.ytimg.com/vi/x/hq.jpg"))

    def test_names_cannot_carry_markup(self):
        self.assertEqual(together.clean_name("  <a href=x>Bo</a>\n& co "), "a href=xBo/a co")

    def test_only_encrypted_or_local_servers(self):
        for ok in (together.DEFAULT_SERVER, "ws://127.0.0.1:8080/ws", "ws://192.168.1.5/ws"):
            self.assertTrue(together.server_allowed(ok), ok)
        for bad in ("ws://example.com/ws", "ws://127.0.0.1.example.com/ws", "http://localhost", "wss://"):
            self.assertFalse(together.server_allowed(bad), bad)


class InviteTest(unittest.TestCase):
    def test_a_code_or_any_metrolist_invitation(self):
        for pasted in ("k7q2wm4x", " K7Q2 WM4X ", "https://metrolist.cc/listen?code=K7Q2WM4X",
                       "https://metrolist.cc/party?r=K7Q2WM4X", "metrolist://listen-together/K7Q2WM4X",
                       "metrolist://listen?code=K7Q2WM4X", "Join me: https://metrolist.cc/listen?code=k7q2wm4x&x=1"):
            self.assertEqual(together.room_code(pasted), "K7Q2WM4X", pasted)

    def test_an_unrelated_link_is_not_a_code(self):
        self.assertEqual(together.room_code("https://example.com/page"), "")


class QueueTest(unittest.TestCase):
    def test_our_queue_comes_back_around_the_rooms_song(self):
        player = FakePlayer()
        room = together.Room(player, Path("/nonexistent/together.json"), lambda *_: None)
        mine = [{"id": "a"}, {"id": "b"}, {"id": "c"}]
        player.queue, player.index, player.repeat, player.shuffle = list(mine), 1, "all", True
        room.keep_queue()
        player.queue, player.index, player.repeat, player.shuffle = [{"id": "room"}], 0, "off", False
        room.keep_queue()  # a later change of host must not overwrite what was put aside
        asyncio.run(room.drop())
        self.assertEqual([t["id"] for t in player.queue], ["a", "room", "b", "c"])
        self.assertEqual((player.index, player.repeat, player.shuffle), (1, "all", True))


class FakePlayer:
    def __init__(self):
        self.sent = []

    def send(self, command):
        self.sent.append(command)

    def current(self):
        return self.queue[self.index]

    def save(self):
        pass

    async def broadcast(self, *_):
        pass


class GuestTest(unittest.TestCase):
    def setUp(self):
        self.player, self.notes = FakePlayer(), []
        self.room = together.Room(self.player, Path("/nonexistent/together.json"),
                                  lambda title, body="": self.notes.append(body))
        self.room.status, self.room.role = "in", "guest"

    def ask(self, **msg):
        return asyncio.run(self.room.intercept(msg))

    def test_pausing_is_local(self):
        self.ask(cmd="toggle")
        self.assertTrue(self.room.held)
        self.assertEqual(self.player.sent, [["set_property", "pause", True]])
        self.ask(cmd="toggle")
        self.assertFalse(self.room.held)

    def test_the_host_keeps_the_controls(self):
        for cmd in ("next", "prev", "seek", "jump", "clear"):
            self.assertEqual(self.ask(cmd=cmd), {"ok": True})
        self.assertEqual((self.player.sent, self.notes), ([], ["The host controls playback"]))  # said once

    def test_volume_and_likes_are_the_guests_own(self):
        for cmd in ("volume", "like", "save", "quit"):
            self.assertIsNone(self.ask(cmd=cmd))


if __name__ == "__main__":
    unittest.main()
