#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CLANG:?Set CLANG to a Clang executable}"
objcopy="${LLVM_OBJCOPY:-$(dirname "$CLANG")/llvm-objcopy}"
mkdir -p build/system
for program in init initctl init_test timer_test mmap_test linux_memory_test process_control_test netlink_test namespace_test filesystem_test device_test nsfs_test mqueue_test exec_test seqpacket_test devpts_test proc_task_test; do
    source_file="User/system/$program.c"
    if [[ "$program" == mmap_test || "$program" == linux_memory_test ]]; then source_file="User/$program.c"; fi
    CLANG="$CLANG" User/upstream/clang-musl.sh -std=c11 -Os -Wall -Wextra -Werror -pthread \
        "$source_file" -o "build/system/$program.unstripped"
    "$objcopy" --strip-all "build/system/$program.unstripped" "build/system/$program.elf"
done
python3 - <<'PY'
from pathlib import Path
import struct
entries=[(n,Path('build/system')/(n+'.elf')) for n in ('init','initctl','init_test','timer_test','mmap_test','linux_memory_test','process_control_test','netlink_test','namespace_test','filesystem_test','device_test','nsfs_test','mqueue_test','exec_test','seqpacket_test','devpts_test','proc_task_test')]
entries += [('init_config',Path('User/system/init.conf')),('rc',Path('User/system/rc'))]
assembly=['.section .rodata.system_images, "a"'];source=['#include "images.h"']
for name,path in entries:
    data=path.read_bytes()
    if path.suffix=='.elf':
        h=struct.unpack_from('<16sHHIQQQIHHHHHH',data)
        assert h[0][:6]==b'\x7fELF\x02\x01' and h[1]==2 and h[2]==183
        for i in range(h[10]):
            p=struct.unpack_from('<IIQQQQQQ',data,h[5]+i*h[9]);assert p[0] not in (2,3)
            if p[0]==1:assert p[1]&3!=3 and 0x100000000<=p[3] and p[3]+p[6]<0x104000000
    assembly += ['.balign 16',f'.global system_{name}_start',f'system_{name}_start:',f'.incbin "{path.as_posix()}"',f'.global system_{name}_end',f'system_{name}_end:']
    source += [f'extern const unsigned char system_{name}_start[],system_{name}_end[];',f'const unsigned char *system_{name}_image(void){{return system_{name}_start;}}',f'size_t system_{name}_size(void){{return system_{name}_end-system_{name}_start;}}']
    print(f'System image {name}: {len(data)} bytes')
assembly += ['.section .note.GNU-stack, "", %progbits']
Path('build/system/images.S').write_text('\n'.join(assembly)+'\n');Path('build/system/images.c').write_text('\n'.join(source)+'\n')
PY
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -ffreestanding -fno-stack-protector \
    -IUser/system -c build/system/images.c -o build/system-images.o
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -c build/system/images.S -o build/system-blobs.o
