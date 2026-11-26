#!/usr/bin/env python3
"""Strip nonloadable metadata, verify loaded bytes, and embed selected binaries."""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess

ROOT=Path(__file__).resolve().parents[2]
COMPONENTS={'cli':'docker','daemon':'dockerd','containerd':'containerd',
            'shim':'containerd-shim-runc-v2','runc':'runc','init':'docker-init',
            'proxy':'docker-proxy','ctr':'ctr'}
ASSETS={'config':'User/docker/daemon.json',
        'rootfs':'build/docker/kamome-busybox-rootfs.tar',
        'start':'User/docker/guest-start.sh',
        'smoke':'User/docker/guest-smoke.sh'}

def elf(data: bytes):
    h=struct.unpack_from('<16sHHIQQQIHHHHHH',data)
    if h[0][:6]!=b'\x7fELF\x02\x01' or h[1] not in (2,3) or h[2]!=183:
        raise ValueError('expected AArch64 static ELF64 executable or PIE')
    p=[struct.unpack_from('<IIQQQQQQ',data,h[5]+i*h[9]) for i in range(h[10])]
    if any(x[0]==3 for x in p):raise ValueError('dynamic interpreter is unsupported by this embedding profile')
    loads=[x for x in p if x[0]==1]
    if any(x[1]&3==3 or x[5]>x[6] or x[2]+x[5]>len(data) for x in loads):
        raise ValueError('invalid or writable-executable segment')
    return h,loads

def main() -> int:
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--objcopy',required=True)
    parser.add_argument('--components',nargs='*',choices=list(COMPONENTS),default=list(COMPONENTS))
    args=parser.parse_args()
    root=ROOT/'build/docker';out=root/'images';out.mkdir(parents=True,exist_ok=True)
    pinned=json.loads((ROOT/'ThirdParty/docker/SOURCES.json').read_text())
    originals={x['name']:x for x in pinned['files']}
    selected=set(args.components)
    assembly=['.section .rodata.docker_images, "a"'];source=['#include "images.h"'];records=[]
    for name,filename in COMPONENTS.items():
        if name not in selected:
            source += [f'const uint8_t *docker_{name}_image(void){{return NULL;}}',
                       f'size_t docker_{name}_size(void){{return 0;}}']
            continue
        original=root/'upstream/docker'/filename;destination=out/(filename+'.elf')
        data=original.read_bytes()
        if hashlib.sha256(data).hexdigest()!=originals[filename]['sha256']:
            raise ValueError(f'unverified original binary: {filename}')
        subprocess.run([args.objcopy,'--strip-all',str(original),str(destination)],check=True)
        stripped=destination.read_bytes();old,old_loads=elf(data);new,new_loads=elf(stripped)
        if old[1:5]!=new[1:5] or old_loads!=new_loads:raise ValueError(f'changed execution headers: {filename}')
        a=bytearray(data);b=bytearray(stripped)
        # Section-table location/count may change inside the first mapped ELF
        # header. No code, data, relocations, load sizes, or permissions may change.
        for begin,end in ((40,48),(58,64)):a[begin:end]=b[begin:end]
        for segment in old_loads:
            offset,length=segment[2],segment[5]
            if a[offset:offset+length]!=b[offset:offset+length]:
                raise ValueError(f'changed loadable contents: {filename}')
        path=destination.relative_to(ROOT).as_posix()
        assembly += ['.balign 16',f'.global docker_{name}_start',f'docker_{name}_start:',
            f'.incbin "{path}"',f'.global docker_{name}_end',f'docker_{name}_end:']
        source += [f'extern const uint8_t docker_{name}_start[],docker_{name}_end[];',
            f'const uint8_t *docker_{name}_image(void){{return docker_{name}_start;}}',
            f'size_t docker_{name}_size(void){{return docker_{name}_end-docker_{name}_start;}}']
        records.append({'component':name,'file':path,'original_sha256':originals[filename]['sha256'],
            'bytes':len(stripped),'sha256':hashlib.sha256(stripped).hexdigest(),
            'elf_type':new[1],'entry':hex(new[4]),'load_contents_verified':True})
        print(f'Docker image {filename}: {len(stripped):,} bytes, entry={new[4]:#x}, type={new[1]}')
    assets=[]
    for name,path in ASSETS.items():
        if not selected:
            source += [f'const uint8_t *docker_{name}_image(void){{return NULL;}}',
                       f'size_t docker_{name}_size(void){{return 0;}}']
            continue
        data=(ROOT/path).read_bytes()
        assembly += ['.balign 16',f'.global docker_{name}_start',f'docker_{name}_start:',
            f'.incbin "{path}"',f'.global docker_{name}_end',f'docker_{name}_end:']
        source += [f'extern const uint8_t docker_{name}_start[],docker_{name}_end[];',
            f'const uint8_t *docker_{name}_image(void){{return docker_{name}_start;}}',
            f'size_t docker_{name}_size(void){{return docker_{name}_end-docker_{name}_start;}}']
        assets.append({'asset':name,'file':path,'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest()})
    assembly += ['.section .note.GNU-stack, "", %progbits']
    (root/'images.S').write_text('\n'.join(assembly)+'\n')
    (root/'images.c').write_text('\n'.join(source)+'\n')
    (root/'images-manifest.json').write_text(json.dumps({'docker_version':pinned['version'],'images':records,'assets':assets},indent=2)+'\n')
    return 0

if __name__=='__main__':raise SystemExit(main())
