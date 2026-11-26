#!/usr/bin/env python3
"""Validate the real static AArch64 Wayland test and produce kernel inputs."""
from pathlib import Path
import hashlib
import json
import struct

root = Path(__file__).resolve().parents[2]
image = root / "build/wayland/wayland-test.elf"
data = image.read_bytes()
header = struct.unpack_from("<16sHHIQQQIHHHHHH", data)
assert header[0][:6] == b"\x7fELF\x02\x01" and header[1] == 2 and header[2] == 183
assert header[9] == 56 and len(data) < 16 * 1024 * 1024
loads = []
executable_entry = False
for index in range(header[10]):
    kind, flags, offset, virtual, physical, filesz, memsz, alignment = struct.unpack_from(
        "<IIQQQQQQ", data, header[5] + index * header[9])
    assert kind not in (2, 3), "static executable must not have DYNAMIC/INTERP segments"
    if kind != 1:
        continue
    assert offset + filesz <= len(data) and filesz <= memsz
    assert 0x100000000 <= virtual and virtual + memsz < 0x104000000
    assert (virtual - offset) % 4096 == 0 and flags & 3 != 3
    low, high = virtual & ~4095, (virtual + memsz + 4095) & ~4095
    assert all(high <= old_low or low >= old_high for old_low, old_high in loads)
    loads.append((low, high))
    executable_entry |= bool(flags & 1 and virtual <= header[4] < virtual + memsz)
assert executable_entry
out = root / "build/wayland"
(out / "images.S").write_text('''\
.section .rodata.wayland_images, "a"
.balign 16
.global wayland_test_start
wayland_test_start:
.incbin "build/wayland/wayland-test.elf"
.global wayland_test_end
wayland_test_end:
.section .note.GNU-stack, "", %progbits
''')
(out / "images.c").write_text('''\
#include "images.h"
extern const unsigned char wayland_test_start[],wayland_test_end[];
const unsigned char *wayland_test_image(void){return wayland_test_start;}
size_t wayland_test_size(void){return (size_t)(wayland_test_end-wayland_test_start);}
''')
(out / "manifest.json").write_text(json.dumps({
    "wayland": "1.24.0", "libffi": "3.4.6", "musl": "1.2.5",
    "image": image.name, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest(),
    "entry": hex(header[4]), "phnum": header[10],
}, indent=2) + "\n")
print(f"Wayland ELF: {len(data)} bytes, entry={header[4]:#x}, static AArch64 W^X")
