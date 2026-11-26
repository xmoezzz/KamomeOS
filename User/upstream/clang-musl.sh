#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
: "${CLANG:?Set CLANG to the cross-capable Clang executable}"
sysroot="$root/build/upstream/sysroot"
compile_only=false
for argument in "$@"; do
    case "$argument" in
        -c|-E|-S|-M|-MM|-fsyntax-only|-dump*|-print-*|--version) compile_only=true ;;
    esac
done
base=(--target=aarch64-linux-musl --sysroot="$sysroot" -mcpu=cortex-a53
      -mno-outline-atomics -fno-stack-protector -fno-pie)
if "$compile_only"; then
    exec "$CLANG" "${base[@]}" "$@"
fi
exec "$CLANG" "${base[@]}" -fuse-ld=lld -nostdlib -static \
    "$sysroot/lib/crt1.o" "$sysroot/lib/crti.o" "$@" \
    -Wl,--start-group "$sysroot/lib/libc.a" \
    "$root/build/upstream/builtins/libclang_rt.builtins-aarch64.a" -Wl,--end-group \
    "$sysroot/lib/crtn.o" -Wl,-T,"${KAMOME_USER_LINKER:-$root/User/upstream/linker.ld}" \
    -Wl,-z,max-page-size=4096 -Wl,--build-id=none
