#!/usr/bin/env bash
# Build genuine upstream musl ld.so and a small dynamic-linking runtime gate.
# All outputs are isolated from the existing static sysroot and system images.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
: "${CLANG:?Set CLANG to a Clang executable}"
tool_directory="$(dirname "$CLANG")"
ar="${LLVM_AR:-$tool_directory/llvm-ar}"
ranlib="${LLVM_RANLIB:-$tool_directory/llvm-ranlib}"
objcopy="${LLVM_OBJCOPY:-$tool_directory/llvm-objcopy}"
jobs="${USERLAND_JOBS:-4}"
source_dir="$root/build/upstream/src/musl-1.2.5"
builtins="$root/build/upstream/builtins/libclang_rt.builtins-aarch64.a"
out="$root/build/dynamic"
sysroot="$out/sysroot"
test -f "$source_dir/configure"
test -f "$builtins"
mkdir -p "$out/musl" "$out/rootfs/lib/dynamic" "$out/rootfs/bin"
# Remove only obsolete fixture-owned names; desktop's libc is independent.
rm -f "$out/rootfs/lib/libc.so" "$out/rootfs/lib/ld-musl-aarch64.so.1"
export LC_ALL=C TZ=UTC SOURCE_DATE_EPOCH=1778630400
(
    cd "$out/musl"
    CC="$CLANG --target=aarch64-linux-musl -fuse-ld=lld" AR="$ar" RANLIB="$ranlib" \
    CFLAGS='-Os -fno-stack-protector -mno-outline-atomics -mcpu=cortex-a53' \
    LDFLAGS='-Wl,-z,max-page-size=4096' LIBCC="$builtins" \
        "$source_dir/configure" --target=aarch64-linux-musl --enable-shared --disable-wrapper \
        --prefix="$sysroot" --syslibdir="$sysroot/lib" > configure.log 2>&1
)
make -C "$out/musl" -j"$jobs" > "$out/musl/build.log" 2>&1
make -C "$out/musl" install > "$out/musl/install.log" 2>&1
common=(--target=aarch64-linux-musl --sysroot="$sysroot" -mcpu=cortex-a53 -mno-outline-atomics
    -fno-stack-protector -fuse-ld=lld -nostdlib -std=c11 -Os -Wall -Wextra -Werror
    -Wl,-z,max-page-size=4096 -Wl,--build-id=none -Wl,-z,relro -Wl,-z,now)
"$CLANG" "${common[@]}" -shared -fPIC User/dynamic/base.c -L"$sysroot/lib" -lc "$builtins" \
    -Wl,-soname,libdynamic-base.so -o "$out/libdynamic-base.unstripped"
"$CLANG" "${common[@]}" -shared -fPIC User/dynamic/plugin.c -L"$out/rootfs/lib/dynamic" \
    "$out/libdynamic-base.unstripped" -L"$sysroot/lib" -lc "$builtins" \
    -Wl,-soname,libdynamic-plugin.so -Wl,-rpath,/lib/dynamic -o "$out/libdynamic-plugin.unstripped"
for kind in test missing; do
    interpreter=/lib/ld-kamome-test.so.1
    if [[ "$kind" == missing ]]; then interpreter=/lib/missing-dynamic-interpreter.so; fi
    "$CLANG" "${common[@]}" -fPIE -pie -pthread "$sysroot/lib/Scrt1.o" "$sysroot/lib/crti.o" \
        User/dynamic/main.c "$out/libdynamic-base.unstripped" -L"$sysroot/lib" -lc "$builtins" \
        "$sysroot/lib/crtn.o" -Wl,--dynamic-linker,"$interpreter" -Wl,-rpath,/lib/dynamic \
        -o "$out/dynamic-$kind.unstripped"
    "$objcopy" --strip-all "$out/dynamic-$kind.unstripped" "$out/rootfs/bin/dynamic-$kind"
done
"$objcopy" --strip-all "$sysroot/lib/libc.so" "$out/rootfs/lib/ld-kamome-test.so.1"
"$objcopy" --strip-all "$out/libdynamic-base.unstripped" "$out/rootfs/lib/dynamic/libdynamic-base.so"
"$objcopy" --strip-all "$out/libdynamic-plugin.unstripped" "$out/rootfs/lib/dynamic/libdynamic-plugin.so"
python3 - <<'PY'
import hashlib,json,struct
from pathlib import Path
root=Path.cwd(); out=root/'build/dynamic'; files={}
for path in sorted((out/'rootfs').rglob('*')):
    if path.is_dir(): continue
    name='/'+path.relative_to(out/'rootfs').as_posix()
    if path.is_symlink(): files[name]={'symlink':path.readlink().as_posix()}; continue
    data=path.read_bytes()
    assert data[:6]==b'\x7fELF\x02\x01' and struct.unpack_from('<H',data,18)[0]==183
    files[name]={'path':path.relative_to(root).as_posix(),'mode':path.stat().st_mode & 0o777,'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest()}
(out/'manifest.json').write_text(json.dumps({'schema':1,'runtime':'upstream musl 1.2.5 dynamic','files':files},indent=2)+'\n')
PY
printf 'Built real musl dynamic loader and DSO/TLS fixtures in build/dynamic/rootfs.\n'
