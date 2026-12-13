#!/usr/bin/env python3
"""Does what this computer plays stay with the listener (headphones, earbuds, a headset)?

Prints "private" or "speaker". The voice orb asks before pausing the music for a spoken turn:
music in headphones never reaches the microphone, so there is nothing to pause for. Anything
unclear counts as a speaker.
"""
import json
import os
import subprocess

HARDWARE = ("alsa_output.", "bluez_output.")


def private(sink):
    form = sink.get("properties", {}).get("device.form_factor")
    if form in ("headphone", "headset"):
        return True
    if form in ("speaker", "car", "tv"):
        return False
    # A laptop's own card says "internal"; its active port says whether the jack is in use.
    active = next((port for port in sink.get("ports", []) if port.get("name") == sink.get("active_port")), {})
    return active.get("type") in ("Headphones", "Headset")


def verdict(sinks, inputs, default):
    """Judged on the devices something is playing on now, else on the default output."""
    hardware = {sink["index"]: sink for sink in sinks if sink["name"].startswith(HARDWARE)}
    heard = [hardware[stream["sink"]] for stream in inputs
             if not stream.get("corked") and stream.get("sink") in hardware]
    if not heard:
        heard = [sink for sink in sinks if sink["name"] == default]
    return "private" if heard and all(private(sink) for sink in heard) else "speaker"


def pactl(*args):
    return subprocess.run(["pactl", *args], capture_output=True, text=True, check=True, timeout=3,
                          env={**os.environ, "LC_ALL": "C"}).stdout


def main():
    try:
        print(verdict(json.loads(pactl("-f", "json", "list", "sinks")),
                      json.loads(pactl("-f", "json", "list", "sink-inputs")),
                      pactl("get-default-sink").strip()))
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        print("speaker")


if __name__ == "__main__":
    main()
