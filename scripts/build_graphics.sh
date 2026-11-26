#!/usr/bin/env bash
# Build the isolated static EL0 graphics/input acceptance fixture. No kernel or
# embedded system objects are rewritten; the boot archive consumes its manifest.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CLANG:?Set CLANG to a cross-capable Clang executable}"
graphics_objcopy="${LLVM_OBJCOPY:-$(dirname "$CLANG")/llvm-objcopy}"
mkdir -p build/graphics/rootfs/bin
CLANG="$CLANG" User/upstream/clang-musl.sh -std=c11 -Os -Wall -Wextra -Werror \
    User/system/graphics_test.c -o build/graphics/graphics-test.unstripped
"$graphics_objcopy" --strip-all build/graphics/graphics-test.unstripped build/graphics/rootfs/bin/graphics-test
python3 - <<'PY'
from pathlib import Path
import hashlib,json,struct
path=Path('build/graphics/rootfs/bin/graphics-test')
data=path.read_bytes()
assert data[:6]==b'\x7fELF\x02\x01' and struct.unpack_from('<H',data,18)[0]==183
assert struct.unpack_from('<H',data,16)[0]==2
files={'/bin/graphics-test':{'path':path.as_posix(),'mode':0o755,'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest()}}
Path('build/graphics/manifest.json').write_text(json.dumps({'schema':1,'files':files},indent=2)+'\n')
PY
printf 'Built the real EL0 framebuffer/evdev fixture in build/graphics; hardware verification remains required.\n'
