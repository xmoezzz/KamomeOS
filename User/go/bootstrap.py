#!/usr/bin/env python3
"""Fetch and verify the pinned official Go compiler for a Linux x86-64 host."""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import platform
import tarfile
import urllib.request

def main()->int:
    project=Path(__file__).resolve().parents[2]
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--destination',type=Path,default=project.parent/'toolchains/go-1.27.4')
    args=parser.parse_args()
    if platform.system()!='Linux' or platform.machine() not in ('x86_64','AMD64'):
        parser.error('this pinned archive is for Linux x86-64; provide GO with a native Go 1.27.4 compiler on another host')
    manifest=json.loads((Path(__file__).parent/'TOOLCHAIN.json').read_text())
    expected=manifest['host_archive'];destination=args.destination.resolve()
    archive=destination.parent/expected['filename']
    destination.parent.mkdir(parents=True,exist_ok=True)
    if not archive.is_file():
        partial=archive.with_suffix(archive.suffix+'.part')
        with urllib.request.urlopen(expected['url'],timeout=60) as response,partial.open('wb') as output:
            while data:=response.read(1024*1024):output.write(data)
        partial.replace(archive)
    actual=hashlib.sha256(archive.read_bytes()).hexdigest()
    if archive.stat().st_size!=expected['bytes'] or actual!=expected['sha256']:
        parser.error('toolchain archive size or SHA-256 does not match the pinned official metadata')
    destination.mkdir(parents=True,exist_ok=True)
    with tarfile.open(archive) as source:source.extractall(destination,filter='data')
    print(destination/'go/bin/go')
    return 0

if __name__=='__main__':raise SystemExit(main())
