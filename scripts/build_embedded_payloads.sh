#!/usr/bin/env bash
# Recreate link inputs from the image assemblies shipped in the checkpoint.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CLANG:?Set CLANG to the cross-capable Clang executable}"

python3 - <<'PY'
from pathlib import Path
import json
import re

for group in ('upstream', 'system', 'wayland', 'go', 'docker'):
    directory = Path('build') / group
    symbols = re.findall(r'^([a-z][a-z0-9_]+)_start:\n\.incbin ',
                         (directory / 'images.S').read_text(), re.M)
    if not symbols or len(symbols) != len(set(symbols)):
        raise SystemExit(f'Invalid image symbols in {directory}/images.S')
    source = ['#include "images.h"']
    for name in symbols:
        source.extend((f'extern const unsigned char {name}_start[], {name}_end[];',
                       f'const unsigned char *{name}_image(void) {{ return {name}_start; }}',
                       f'size_t {name}_size(void) {{ return (size_t)({name}_end - {name}_start); }}'))
    if group == 'upstream':
        applets = (directory / 'applets.txt').read_text().splitlines()
        if not applets or 'sh' not in applets or len(applets) != len(set(applets)):
            raise SystemExit('Invalid BusyBox applet list')
        entries = ', '.join(f'(const unsigned char *){json.dumps(name)}' for name in applets)
        source.extend((f'static const unsigned char *const applets[] = {{ {entries} }};',
                       'size_t upstream_applet_count(void) { return sizeof(applets) / sizeof(applets[0]); }',
                       'const unsigned char *upstream_applet_name(size_t i) {',
                       '    return i < upstream_applet_count() ? applets[i] : NULL;',
                       '}'))
    (directory / 'images.c').write_text('\n'.join(source) + '\n')
PY

target=(--target=aarch64-none-elf -mcpu=cortex-a53)
common=("${target[@]}" -ffreestanding -fno-stack-protector)
"$CLANG" "${target[@]}" -c build/user/blobs.S -o build/user-blobs.o
"$CLANG" "${common[@]}" -c User/images.c -o build/user-images.o
for group in upstream system wayland go docker; do
    "$CLANG" "${target[@]}" -c "build/$group/images.S" -o "build/$group-blobs.o"
    "$CLANG" "${common[@]}" -I"User/$group" -c "build/$group/images.c" -o "build/$group-images.o"
done
