#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CLANG:?Set CLANG to a Clang executable}"
: "${LD_LLD:?Set LD_LLD to the ELF LLD executable}"
mkdir -p build/user
common=(--target=aarch64-none-elf -mcpu=cortex-a53 -ffreestanding -fno-builtin
  -fno-stack-protector -fno-unwind-tables -fno-asynchronous-unwind-tables
  -ffunction-sections -fdata-sections -O2 -Wall -Wextra -Werror -I User/include)
"$CLANG" "${common[@]}" -c User/start.S -o build/user/start.o
"$CLANG" "${common[@]}" -std=c11 -c User/libposix.c -o build/user/libposix.o
"$CLANG" "${common[@]}" -c User/signal_probe.S -o build/user/signal_probe.o
for program in posix_test exec_child fault_test signal_test ipc_test; do
  "$CLANG" "${common[@]}" -std=c11 -c "User/$program.c" -o "build/user/$program.o"
  filename="${program//_/-}"
  "$LD_LLD" -T User/linker.ld -z max-page-size=4096 --gc-sections --no-undefined \
    build/user/start.o build/user/libposix.o "build/user/$program.o" build/user/signal_probe.o \
    -o "build/user/$filename.elf"
done
python3 - <<'PY'
from pathlib import Path
import struct
out=['.section .rodata.user_images, "a"', '.balign 16']
for name in ['posix_test','exec_child','fault_test','signal_test','ipc_test']:
    path=Path('build/user')/(name.replace('_','-')+'.elf')
    data=path.read_bytes()
    assert data[:6]==b'\x7fELF\x02\x01'
    header=struct.unpack_from('<16sHHIQQQIHHHHHH',data)
    assert header[1]==2 and header[2]==183 and header[4]==0x100000000
    assert path.stat().st_size <= 128*1024
    loads=[]
    for index in range(header[10]):
        segment=struct.unpack_from('<IIQQQQQQ',data,header[5]+index*header[9])
        if segment[0] != 1:
            continue
        kind,flags,offset,virtual,physical,filesz,memsz,alignment=segment
        assert offset+filesz<=len(data) and filesz<=memsz
        assert virtual>=0x100000000 and virtual+memsz<0x104000000
        assert (virtual-offset)%4096==0 and flags&3!=3
        page_start=virtual&~4095
        page_end=(virtual+memsz+4095)&~4095
        assert all(page_end<=(old[3]&~4095) or page_start>=((old[3]+old[6]+4095)&~4095) for old in loads), 'overlapping LOAD pages'
        loads.append(segment)
    assert any(segment[1]&1 and segment[3]<=header[4]<segment[3]+segment[6] for segment in loads)
    out += ['.balign 16', f'.global user_{name}_start', f'user_{name}_start:',
            f'.incbin "{path.as_posix()}"', f'.global user_{name}_end', f'user_{name}_end:']
    print(f'User ELF: {path}, {len(data)} bytes')
out += ['.section .note.GNU-stack, "", %progbits']
Path('build/user/blobs.S').write_text('\n'.join(out)+'\n')
PY
"$CLANG" "${common[@]}" -c build/user/blobs.S -o build/user-blobs.o
"$CLANG" "${common[@]}" -std=c11 -c User/images.c -o build/user-images.o
