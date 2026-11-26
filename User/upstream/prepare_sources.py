#!/usr/bin/env python3
"""Verify bundled archives and prepare source/sysroot headers without network."""
from pathlib import Path
import gzip
import hashlib
import io
import json
import tarfile

root=Path(__file__).resolve().parents[2]
manifest=json.loads((root/'ThirdParty/SOURCES.json').read_text())
out=root/'build/upstream';src=out/'src';src.mkdir(parents=True,exist_ok=True)
for filename,metadata in manifest.items():
    archive=root/'ThirdParty/distfiles'/filename
    if not archive.is_file():raise SystemExit(f'Missing pinned source archive: {archive}')
    data=archive.read_bytes()
    if hashlib.sha256(data).hexdigest()!=metadata['sha256']:
        raise SystemExit(f'Source checksum mismatch: {filename}')
    if filename.endswith('.apk'):
        with tarfile.open(fileobj=io.BytesIO(gzip.decompress(data)),mode='r:',ignore_zeros=True) as tar:
            for member in tar.getmembers():
                if member.name.startswith('usr/include/') and member.isfile():
                    relative=Path(member.name[len('usr/include/'):])
                    if '..' in relative.parts:raise SystemExit('unsafe header path')
                    target=out/'sysroot/include'/relative
                    target.parent.mkdir(parents=True,exist_ok=True)
                    target.write_bytes(tar.extractfile(member).read())
    else:
        if filename.startswith('busybox-'):dirname='busybox-1.38.0'
        elif filename.startswith('musl-'):dirname='musl-1.2.5'
        else:dirname='compiler-rt-18.1.8.src'
        marker=src/dirname/'.kamome-source-sha256'
        if marker.exists() and marker.read_text().strip()==metadata['sha256']:continue
        with tarfile.open(archive) as tar:tar.extractall(src,filter='data')
        marker.write_text(metadata['sha256']+'\n')
    print('Verified source:',filename)
