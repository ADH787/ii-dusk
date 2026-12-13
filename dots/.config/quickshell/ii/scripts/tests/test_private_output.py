"""private-output.py: whether the orb needs to pause the music for a spoken turn."""
import importlib.util
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "private_output", Path(__file__).resolve().parents[1] / "audio" / "private-output.py")
po = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(po)


def sink(index, name, form=None, port=None):
    ports = [{"name": "out", "type": port}] if port else []
    return {"index": index, "name": name, "properties": {"device.form_factor": form} if form else {},
            "active_port": "out" if port else None, "ports": ports}


def stream(index, corked=False):
    return {"sink": index, "corked": corked}


SPEAKER = sink(1, "alsa_output.laptop.speaker", "internal", "Speaker")
JACK = sink(2, "alsa_output.laptop.headphones", "internal", "Headphones")
BUDS = sink(3, "bluez_output.buds", "headset", "Headset")
BOX = sink(4, "bluez_output.box", "speaker", "Speaker")
EFFECTS = sink(5, "easyeffects_sink")
ALL = [SPEAKER, JACK, BUDS, BOX, EFFECTS]


class PrivateOutputTest(unittest.TestCase):
    def test_headset_and_wired_headphones_are_private(self):
        for device in (BUDS, JACK):
            self.assertEqual(po.verdict(ALL, [stream(device["index"])], device["name"]), "private")

    def test_laptop_and_bluetooth_speakers_are_not(self):
        for device in (SPEAKER, BOX):
            self.assertEqual(po.verdict(ALL, [stream(device["index"])], device["name"]), "speaker")

    def test_where_it_plays_beats_the_default_output(self):
        self.assertEqual(po.verdict(ALL, [stream(1)], BUDS["name"]), "speaker")
        self.assertEqual(po.verdict(ALL, [stream(3)], SPEAKER["name"]), "private")

    def test_a_paused_stream_does_not_count(self):
        self.assertEqual(po.verdict(ALL, [stream(1, corked=True), stream(3)], BUDS["name"]), "private")

    def test_effects_in_between_fall_back_to_the_default_device(self):
        self.assertEqual(po.verdict(ALL, [stream(5)], BUDS["name"]), "private")
        self.assertEqual(po.verdict(ALL, [stream(5)], SPEAKER["name"]), "speaker")

    def test_unknown_counts_as_a_speaker(self):
        self.assertEqual(po.verdict(ALL, [stream(5)], EFFECTS["name"]), "speaker")
        self.assertEqual(po.verdict([], [], ""), "speaker")


if __name__ == "__main__":
    unittest.main()
