#!/usr/bin/env python3
"""Fetch and verify the pinned official Docker AArch64 static bundle.

This only prepares real upstream binaries. It does not establish that Kamome
can execute the daemon or containers. Nothing is installed on the host.
"""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tarfile
import urllib.request

ROOT=Path(__file__).resolve().parent.parent

def sha256(path: Path) -> str:
    digest=hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda:stream.read(1024*1024),b''):digest.update(block)
    return digest.hexdigest()

def prepare(directory: Path, offline: bool=False) -> dict:
    manifest=json.loads((ROOT/'ThirdParty/docker/SOURCES.json').read_text())
    directory.mkdir(parents=True,exist_ok=True)
    archive=directory/manifest['archive']
    if not archive.exists():
        if offline:raise RuntimeError(f'archive missing in offline mode: {archive}')
        partial=archive.with_suffix(archive.suffix+'.partial')
        try:
            with urllib.request.urlopen(manifest['url'],timeout=60) as response,partial.open('wb') as output:
                shutil.copyfileobj(response,output,1024*1024)
            if partial.stat().st_size!=manifest['bytes'] or sha256(partial)!=manifest['sha256']:
                raise RuntimeError('Docker archive does not match the pinned publisher checksum')
            partial.replace(archive)
        finally:
            partial.unlink(missing_ok=True)
    if archive.stat().st_size!=manifest['bytes'] or sha256(archive)!=manifest['sha256']:
        raise RuntimeError(f'invalid cached Docker archive: {archive}')
    expected={'docker/'+record['name']:record for record in manifest['files']}
    seen=set()
    with tarfile.open(archive,'r:gz') as bundle:
        for member in bundle:
            if member.isdir():continue
            if not member.isfile() or member.name not in expected or member.name in seen:
                raise RuntimeError(f'unexpected archive member: {member.name}')
            seen.add(member.name);record=expected[member.name]
            if member.size!=record['bytes']:raise RuntimeError(f'incorrect member size: {member.name}')
            destination=directory/'upstream'/member.name
            destination.parent.mkdir(parents=True,exist_ok=True)
            if destination.exists() and destination.stat().st_size==record['bytes'] and sha256(destination)==record['sha256']:
                continue
            data=bundle.extractfile(member)
            if data is None:raise RuntimeError(f'cannot read {member.name}')
            temporary=destination.with_suffix('.partial')
            try:
                with temporary.open('wb') as output:shutil.copyfileobj(data,output,1024*1024)
                if sha256(temporary)!=record['sha256']:raise RuntimeError(f'incorrect member checksum: {member.name}')
                temporary.chmod(0o755);temporary.replace(destination)
            finally:temporary.unlink(missing_ok=True)
    if seen!=set(expected):raise RuntimeError('archive omitted a pinned component')
    (directory/'upstream-manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
    return manifest

def main() -> int:
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--directory',type=Path,default=ROOT/'build/docker')
    parser.add_argument('--offline',action='store_true')
    args=parser.parse_args()
    result=prepare(args.directory.resolve(),args.offline)
    print(f"Verified Docker {result['version']}: {len(result['files'])} AArch64 binaries; archive SHA-256 {result['sha256']}")
    return 0

if __name__=='__main__':raise SystemExit(main())
