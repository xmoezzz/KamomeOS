#!/usr/bin/env python3
"""Build a deterministic, offline Docker-import rootfs from upstream BusyBox.

No Docker daemon or container is run on the host. The result is an uncompressed
POSIX tar rootfs for `docker import`, not a preclaimed Docker acceptance result.
"""
from __future__ import annotations
import argparse
import hashlib
import io
import json
from pathlib import Path
import struct
import tarfile

ROOT = Path(__file__).resolve().parents[2]
SMOKE = b'''#!/bin/sh
set -eu
[ "$$" -eq 1 ] || exit 21
echo CONTAINER_PID1_OK
[ ! -e /kamome-host-sentinel ] || exit 22
echo CONTAINER_ROOT_ISOLATED
[ "$(/bin/busybox uname -n)" = kamome-container ] || exit 23
echo CONTAINER_HOSTNAME_OK
printf 'container-private\\n' >/container-wrote
echo KAMOME_DOCKER_CONTAINER_OK
'''

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--busybox', type=Path, default=ROOT/'build/upstream/busybox.elf')
    parser.add_argument('--output', type=Path, default=ROOT/'build/docker/kamome-busybox-rootfs.tar')
    args = parser.parse_args()
    binary = args.busybox.read_bytes()
    if len(binary) < 64 or binary[:6] != b'\x7fELF\x02\x01' or struct.unpack_from('<H', binary, 18)[0] != 183:
        raise ValueError('fixture requires the actual built AArch64 BusyBox ELF')
    args.output.parent.mkdir(parents=True, exist_ok=True)
    temporary = args.output.with_suffix('.partial')
    with tarfile.open(temporary, 'w', format=tarfile.USTAR_FORMAT) as archive:
        def add(name: str, data: bytes=b'', kind: bytes=tarfile.REGTYPE, mode: int=0o644, link: str='') -> None:
            info = tarfile.TarInfo(name)
            info.type=kind;info.mode=mode;info.uid=info.gid=0;info.mtime=0
            info.uname=info.gname='root';info.linkname=link;info.size=len(data)
            archive.addfile(info, io.BytesIO(data) if data else None)
        for directory in ('bin','dev','etc','proc','sys','tmp'):
            add(directory, kind=tarfile.DIRTYPE, mode=0o1777 if directory=='tmp' else 0o755)
        add('bin/busybox', binary, mode=0o755)
        add('bin/sh', kind=tarfile.LNKTYPE, mode=0o755, link='bin/busybox')
        add('etc/passwd', b'root:x:0:0:root:/:/bin/sh\n')
        add('etc/group', b'root:x:0:\n')
        add('smoke.sh', SMOKE, mode=0o755)
    temporary.replace(args.output)
    fixture = args.output.read_bytes()
    report = {
        'format':'POSIX ustar rootfs for docker import',
        'busybox_source':'https://busybox.net/downloads/busybox-1.38.0.tar.bz2',
        'busybox_build_input':str(args.busybox.resolve()),
        'busybox_sha256':hashlib.sha256(binary).hexdigest(),
        'archive_bytes':len(fixture), 'archive_sha256':hashlib.sha256(fixture).hexdigest(),
        'created_containers':False,
    }
    args.output.with_suffix('.json').write_text(json.dumps(report, indent=2)+'\n')
    print(f'Prepared offline rootfs: {args.output}, {len(fixture):,} bytes, SHA-256 {report["archive_sha256"]}')
    return 0

if __name__=='__main__': raise SystemExit(main())
