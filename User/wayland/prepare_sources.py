#!/usr/bin/env python3
"""Verify and unpack the pinned, unmodified Wayland/libffi release sources."""
from pathlib import Path
import hashlib
import json
import tarfile

root = Path(__file__).resolve().parents[2]
third_party = root / "ThirdParty/wayland"
destination = root / "build/wayland/src"
destination.mkdir(parents=True, exist_ok=True)
for item in json.loads((third_party / "SOURCES.json").read_text()):
    archive = third_party / "distfiles" / item["archive"]
    actual = hashlib.sha256(archive.read_bytes()).hexdigest()
    if actual != item["sha256"]:
        raise SystemExit(f"checksum mismatch for {archive.name}: {actual}")
    source = destination / f'{item["name"]}-{item["version"]}'
    if not source.is_dir():
        with tarfile.open(archive) as package:
            package.extractall(destination, filter="data")
    print(f'verified {item["name"]} {item["version"]} {actual}')
