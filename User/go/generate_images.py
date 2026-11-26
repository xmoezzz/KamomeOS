#!/usr/bin/env python3
"""Validate and embed ordinary upstream Go Linux/AArch64 static executables."""
import hashlib
import json
from pathlib import Path
import struct

root=Path(__file__).resolve().parents[2]
assembly=['.section .rodata.go_images, "a"']
source=['#include "images.h"']
images={}
for name in ('hello','runtime_test'):
    path=root/'build/go'/f'{name}.elf'
    data=path.read_bytes()
    header=struct.unpack_from('<16sHHIQQQIHHHHHH',data)
    assert header[0][:6]==b'\x7fELF\x02\x01' and header[1]==2 and header[2]==183
    ranges=[]
    for index in range(header[10]):
        p=struct.unpack_from('<IIQQQQQQ',data,header[5]+index*header[9])
        assert p[0] not in (2,3), 'dynamic executable is not supported by this probe'
        if p[0]!=1 or p[6]==0:continue
        assert p[1]&3!=3 and p[5]<=p[6] and p[2]+p[5]<=len(data)
        assert p[3]>=0x10000 and p[3]+p[6]<=0x08000000
        bottom=p[3]&~4095;top=(p[3]+p[6]+4095)&~4095
        assert all(top<=lo or bottom>=hi for lo,hi in ranges),'overlapping load pages'
        ranges.append((bottom,top))
    symbol='go_'+name
    assembly+=['.balign 16',f'.global {symbol}_start',f'{symbol}_start:',f'.incbin "build/go/{name}.elf"',f'.global {symbol}_end',f'{symbol}_end:']
    source+=[f'extern const unsigned char {symbol}_start[],{symbol}_end[];',
             f'const unsigned char *{symbol}_image(void){{return {symbol}_start;}}',
             f'size_t {symbol}_size(void){{return {symbol}_end-{symbol}_start;}}']
    images[name]={'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest(),'entry':hex(header[4]),'phnum':header[10]}
    print(f'Go {name}: {len(data)} bytes, entry={header[4]:#x}, static AArch64 W^X')
assembly+=['.section .note.GNU-stack, "", %progbits']
(root/'build/go/images.S').write_text('\n'.join(assembly)+'\n')
(root/'build/go/images.c').write_text('\n'.join(source)+'\n')
(root/'build/go/manifest.json').write_text(json.dumps({'go':'go1.27.4','target':'linux/arm64','cgo':False,'upstream_runtime_modified':False,'images':images},indent=2)+'\n')
