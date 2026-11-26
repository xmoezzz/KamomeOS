#!/usr/bin/env python3
"""Validate static upstream ELFs and emit kernel blob/accessor inputs."""
from pathlib import Path
import hashlib
import json
import re
import struct

root=Path(__file__).resolve().parents[2]
out=root/'build/upstream'
table=(out/'busybox/include/applet_tables.h').read_text()
body=re.search(r'const char applet_names\[\].*?=\s*""(.*?);',table,re.S).group(1)
names=re.findall(r'"([^"\\]*)"\s*"\\0"',body)
assert 'sh' in names and 'ash' in names and len(set(names))==len(names)
manifest={'busybox':'1.38.0','musl':'1.2.5','compiler_rt':'18.1.8',
          'yash':'3.7.0','rust':'1.100.0','applets':names,'images':{}}
assembly=['.section .rodata.upstream_images, "a"']
source=['#include "images.h"']
for name,filename in [('busybox','busybox.elf'),('libc_test','libc-test.elf'),
                      ('pthread_test','pthread-test.elf'),('yash','yash3.elf')]:
    path=out/filename;data=path.read_bytes()
    h=struct.unpack_from('<16sHHIQQQIHHHHHH',data)
    assert h[0][:6]==b'\x7fELF\x02\x01' and h[1]==2 and h[2]==183
    assert len(data)<=16*1024*1024 and h[9]==56
    loads=[];phdrs=[]
    for i in range(h[10]):
        p=struct.unpack_from('<IIQQQQQQ',data,h[5]+i*h[9]);phdrs.append(p)
        kind,flags,offset,virtual,physical,filesz,memsz,align=p
        assert kind not in (2,3),'dynamic/interpreter segment in static image'
        if kind!=1:continue
        assert offset+filesz<=len(data) and filesz<=memsz
        assert virtual>=0x100000000 and virtual+memsz<0x104000000
        assert (virtual-offset)%4096==0 and flags&3!=3
        lo=virtual&~4095;hi=(virtual+memsz+4095)&~4095
        assert all(hi<=a or lo>=b for a,b in loads),'LOAD pages overlap'
        loads.append((lo,hi))
    assert any(p[0]==1 and p[1]&1 and p[3]<=h[4]<p[3]+p[6] for p in phdrs)
    assert any(p[0]==6 and p[3]==0x100000000+h[5] for p in phdrs)
    assembly += ['.balign 16',f'.global upstream_{name}_start',f'upstream_{name}_start:',
                 f'.incbin "build/upstream/{filename}"',f'.global upstream_{name}_end',f'upstream_{name}_end:']
    source += [f'extern const unsigned char upstream_{name}_start[],upstream_{name}_end[];',
               f'const unsigned char *upstream_{name}_image(void){{return upstream_{name}_start;}}',
               f'size_t upstream_{name}_size(void){{return (size_t)(upstream_{name}_end-upstream_{name}_start);}}']
    manifest['images'][filename]={'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest(),
                                  'entry':hex(h[4]),'phnum':h[10]}
    print(f'Upstream ELF {filename}: {len(data)} bytes, entry={h[4]:#x}, LOAD pages W^X')
source += ['static const unsigned char *const applets[]={'+','.join('(const unsigned char *)'+json.dumps(n) for n in names)+'};',
           'size_t upstream_applet_count(void){return sizeof(applets)/sizeof(applets[0]);}',
           'const unsigned char *upstream_applet_name(size_t i){return i<upstream_applet_count()?applets[i]:0;}']
assembly += ['.section .note.GNU-stack, "", %progbits']
(out/'images.S').write_text('\n'.join(assembly)+'\n')
(out/'images.c').write_text('\n'.join(source)+'\n')
(out/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
(out/'applets.txt').write_text('\n'.join(names)+'\n')
