"""wallhaven-preview-cache.py: where a preview may come from, what is kept, and what is evicted."""
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_spec = importlib.util.spec_from_file_location(
    "preview_cache", Path(__file__).resolve().parents[1] / "wallpapers" / "wallhaven-preview-cache.py")
cache = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cache)

JPG = b"\xff\xd8\xff" + b"j" * 100
PNG = b"\x89PNG\r\n\x1a\n" + b"p" * 100
THUMB = "https://th.wallhaven.cc/lg/ab/abcdef.jpg"
FULL_PNG = "https://w.wallhaven.cc/full/ab/wallhaven-abcdef.png"


def curl_returning(payload):
    def run(command, check):
        Path(command[command.index("--output") + 1]).write_bytes(payload)
    return mock.patch.object(cache.subprocess, "run", side_effect=run)


class PreviewCacheTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)

    def fetch(self, url, limit=1 << 20):
        return cache.cache_preview(self.dir, limit, url)

    def test_a_thumbnail_is_downloaded_once(self):
        with curl_returning(JPG) as curl:
            first = self.fetch(THUMB)
            self.assertEqual(self.fetch(THUMB), first)
        self.assertEqual(curl.call_count, 1)
        self.assertEqual(first.suffix, ".jpg")

    def test_a_full_picture_may_be_a_png(self):
        with curl_returning(PNG):
            saved = self.fetch(FULL_PNG)
        self.assertEqual((saved.suffix, saved.read_bytes()), (".png", PNG))

    def test_other_hosts_and_plain_http_are_refused(self):
        for url in ("https://example.com/a.jpg", "http://w.wallhaven.cc/full/a.jpg",
                    "https://w.wallhaven.cc.example.com/a.jpg"):
            with curl_returning(JPG) as curl, self.assertRaises(ValueError):
                self.fetch(url)
            curl.assert_not_called()

    def test_content_that_is_not_the_picture_promised_is_dropped(self):
        for url, payload in ((THUMB, PNG), (FULL_PNG, b"<html>")):
            with curl_returning(payload), self.assertRaises(ValueError):
                self.fetch(url)
        self.assertEqual(list(self.dir.iterdir()), [])

    def test_the_oldest_goes_first_whatever_its_type(self):
        old, newer = self.dir / "old.png", self.dir / "newer.jpg"
        old.write_bytes(PNG)
        newer.write_bytes(JPG)
        os.utime(old, ns=(1, 1))
        cache.prune(self.dir, len(JPG))
        self.assertEqual((old.exists(), newer.exists()), (False, True))


if __name__ == "__main__":
    unittest.main()
