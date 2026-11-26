#!/usr/bin/env python3
"""Verify the actual executable, using only Python's standard library."""
import pathlib
import struct
import sys

path = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else 'build/kernel.elf')
data = path.read_bytes()
assert data[:6] == b'\x7fELF\x02\x01', 'expected little-endian ELF64'
header = struct.unpack_from('<16sHHIQQQIHHHHHH', data)
_, typ, machine, version, entry, phoff, shoff, flags, ehsize, phsize, phnum, shsize, shnum, shstr = header
assert typ == 2 and machine == 183, 'expected AArch64 ET_EXEC'
assert entry == 0x40200000, f'unexpected entry: {entry:#x}'
loads = []
for i in range(phnum):
    p = struct.unpack_from('<IIQQQQQQ', data, phoff + i * phsize)
    ptype, pflags, offset, va, pa, filesz, memsz, align = p
    assert ptype not in (2, 3), 'dynamic section/interpreter in freestanding ELF'
    if ptype == 1:
        assert va == pa, 'expected identity load addresses'
        assert 0x40200000 <= pa < 0xc0000000 and pa + memsz <= 0xc0000000, 'segment outside kernel RAM allocation'
        assert offset + filesz <= len(data) and filesz <= memsz
        loads.append(p)
assert loads and any(p[1] & 1 and p[3] <= entry < p[3] + p[6] for p in loads), 'entry is not executable'
undefined = []
for i in range(shnum):
    s = struct.unpack_from('<IIQQQQIIQQ', data, shoff + i * shsize)
    if s[1] != 2:  # SHT_SYMTAB
        continue
    strings = struct.unpack_from('<IIQQQQIIQQ', data, shoff + s[6] * shsize)
    names = data[strings[4]:strings[4] + strings[5]]
    for at in range(s[4] + s[9], s[4] + s[5], s[9]):
        name, info, other, section, value, size = struct.unpack_from('<IBBHQQ', data, at)
        if section == 0 and info >> 4 in (1, 2):
            undefined.append(names[name:].split(b'\0', 1)[0].decode())
assert not undefined, f'undefined symbols: {undefined}'
print(f'ELF verified: AArch64, entry={entry:#x}, {len(loads)} load segments, {len(data):,} bytes, no dynamic loader or undefined symbols')
