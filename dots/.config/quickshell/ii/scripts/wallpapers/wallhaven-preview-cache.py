#!/usr/bin/env python3
"""Store Wallhaven thumbnails and full pictures by URL and evict the least recently used."""

import fcntl
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit


MIB = 1024 * 1024
MAX_PREVIEW_BYTES = 2 * MIB
MAX_PICTURE_BYTES = 40 * MIB
# Where a file may come from: its size limit, curl's time limit and what it may be.
SOURCES = {
    "th.wallhaven.cc": (MAX_PREVIEW_BYTES, 12, (".jpg",)),
    "w.wallhaven.cc": (MAX_PICTURE_BYTES, 60, (".jpg", ".png")),
}
MAGIC = {".jpg": b"\xff\xd8\xff", ".png": b"\x89PNG\r\n\x1a\n"}


def prune(directory, limit, keep=None):
    entries = [(path.stat(), path) for suffix in MAGIC for path in directory.glob("*" + suffix)]
    total = sum(stat.st_size for stat, _ in entries)
    for stat, path in sorted(entries, key=lambda entry: entry[0].st_mtime_ns):
        if total <= limit:
            break
        if path != keep:
            path.unlink()
            total -= stat.st_size


def cache_preview(directory, limit, url):
    parts = urlsplit(url)
    if parts.scheme != "https" or parts.netloc not in SOURCES:
        raise ValueError("Expected a Wallhaven picture URL")
    max_bytes, seconds, suffixes = SOURCES[parts.netloc]
    suffix = ".png" if parts.path.lower().endswith(".png") and ".png" in suffixes else ".jpg"
    key = hashlib.sha256(url.encode()).hexdigest()
    target = directory / f"{key}{suffix}"
    if target.is_file():
        target.touch()
        return target

    with tempfile.NamedTemporaryFile(dir=directory, suffix=".part") as partial:
        subprocess.run(
            ["curl", "-fsS", "--max-time", str(seconds), "--max-filesize", str(max_bytes),
             "--output", partial.name, "--", url],
            check=True,
        )
        if Path(partial.name).stat().st_size > max_bytes or partial.read(len(MAGIC[suffix])) != MAGIC[suffix]:
            raise ValueError("Invalid Wallhaven picture")
        # Publish atomically and let the temporary file context clean up its name.
        target.hardlink_to(partial.name)
    prune(directory, limit, keep=target)
    return target


def main():
    directory_arg, limit_arg, url = sys.argv[1:]
    directory = Path(directory_arg)
    limit = max(128, min(8192, int(limit_arg))) * MIB
    if not url and not directory.exists():
        return
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        for path in directory.glob("*.part"):
            path.unlink()
        if url:
            print(cache_preview(directory, limit, url))
        else:
            prune(directory, limit)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Wallhaven preview cache: {error}", file=sys.stderr)
        sys.exit(1)
