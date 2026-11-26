#!/usr/bin/env bash
# Build actual upstream Wayland and libffi, then link the EL0 integration test.
# No C library or Wayland source is patched, and this build uses no network.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
: "${CLANG:?Set CLANG to a cross-capable Clang executable}"
export CLANG
export LC_ALL=C
export TZ=UTC
export SOURCE_DATE_EPOCH=1778630400
tool_directory="$(dirname "$CLANG")"
ar="${LLVM_AR:-$tool_directory/llvm-ar}"
ranlib="${LLVM_RANLIB:-$tool_directory/llvm-ranlib}"
objcopy="${LLVM_OBJCOPY:-$tool_directory/llvm-objcopy}"
wayland_jobs="${USERLAND_JOBS:-4}"
python3 User/wayland/prepare_sources.py
out="$root/build/wayland"
src="$out/src/wayland-1.24.0"
ffi_source="$out/src/libffi-3.4.6"
mkdir -p "$out/ffi-build" "$out/ffi-install" "$out/generated/src" "$out/objects"
if [[ ! -f "$out/ffi-build/Makefile" ]]; then
    (
        cd "$out/ffi-build"
        CC="$root/User/upstream/clang-musl.sh" AR="$ar" RANLIB="$ranlib" \
        CFLAGS='-Os -ffunction-sections -fdata-sections' \
        "$ffi_source/configure" --host=aarch64-linux-musl --build=x86_64-pc-linux-gnu \
            --disable-shared --enable-static --disable-docs --disable-exec-static-tramp \
            --prefix="$out/ffi-install" > configure.log 2>&1
    )
fi
make -C "$out/ffi-build" -j"$wayland_jobs" > "$out/ffi-build/build.log" 2>&1
make -C "$out/ffi-build" install > "$out/ffi-build/install.log" 2>&1
python3 - <<'PY'
from pathlib import Path
root=Path('build/wayland')
template=(root/'src/wayland-1.24.0/src/wayland-version.h.in').read_text()
for name,value in {'WAYLAND_VERSION':'1.24.0','WAYLAND_VERSION_MAJOR':'1','WAYLAND_VERSION_MINOR':'24','WAYLAND_VERSION_MICRO':'0'}.items():
    template=template.replace('@'+name+'@',value)
(root/'generated/wayland-version.h').write_text(template)
# All enabled declarations are provided by the target musl headers/library.
# Optional runtime functions can still return the kernel's honest unsupported
# error. This matches the upstream Meson feature tests for this static sysroot.
features=['ACCEPT4','MKOSTEMP','POSIX_FALLOCATE','PRCTL','SYS_PRCTL_H','MEMFD_CREATE','MREMAP','STRNDUP']
(root/'generated/config.h').write_text(
    '#define PACKAGE "wayland"\n#define PACKAGE_VERSION "1.24.0"\n'+
    ''.join('#define HAVE_'+feature+' 1\n' for feature in features)+
    '#define HAVE_XUCRED_CR_PID 0\n#define HAVE_BROKEN_MSG_CMSG_CLOEXEC 0\n')
PY
# The XML scanner runs only on the build host. Its input and implementation are
# from this same pinned upstream release; protocol code is never hand-written.
"${HOST_CC:-cc}" -std=c11 -O2 -D_POSIX_C_SOURCE=200809L \
    -I"$out/generated" -I"$src/src" -include "$out/generated/config.h" \
    "$src/src/scanner.c" "$src/src/wayland-util.c" \
    $(pkg-config --cflags --libs expat) -o "$out/wayland-scanner"
"$out/wayland-scanner" -s server-header "$src/protocol/wayland.xml" "$out/generated/wayland-server-protocol.h"
"$out/wayland-scanner" -s server-header -c "$src/protocol/wayland.xml" "$out/generated/wayland-server-protocol-core.h"
"$out/wayland-scanner" -s client-header "$src/protocol/wayland.xml" "$out/generated/wayland-client-protocol.h"
"$out/wayland-scanner" -s client-header -c "$src/protocol/wayland.xml" "$out/generated/wayland-client-protocol-core.h"
"$out/wayland-scanner" -s public-code "$src/protocol/wayland.xml" "$out/generated/wayland-protocol.c"
common=(-std=c11 -Os -D_POSIX_C_SOURCE=200809L -ffunction-sections -fdata-sections
    -fvisibility=hidden -I"$out/generated" -I"$out/generated/src" -I"$src/src" -I"$out/ffi-install/include")
objects=()
for name in wayland-util connection wayland-os wayland-server wayland-client wayland-shm event-loop; do
    User/upstream/clang-musl.sh "${common[@]}" -c "$src/src/$name.c" -o "$out/objects/$name.o"
    objects+=("$out/objects/$name.o")
done
User/upstream/clang-musl.sh "${common[@]}" -c "$out/generated/wayland-protocol.c" -o "$out/objects/wayland-protocol.o"
objects+=("$out/objects/wayland-protocol.o")
"$ar" rcs "$out/libwayland-core.a" "${objects[@]}"
if [[ -f User/wayland/wayland_test.c ]]; then
    User/upstream/clang-musl.sh "${common[@]}" -Wall -Wextra -Werror -pthread \
        User/wayland/wayland_test.c "$out/libwayland-core.a" "$out/ffi-install/lib/libffi.a" \
        -Wl,--gc-sections -o "$out/wayland-test.unstripped"
    "$objcopy" --strip-all "$out/wayland-test.unstripped" "$out/wayland-test.elf"
    python3 User/wayland/generate_images.py
    "$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -ffreestanding -fno-stack-protector \
        -IUser/wayland -c "$out/images.c" -o build/wayland-images.o
    "$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -c "$out/images.S" -o build/wayland-blobs.o
fi
printf 'Pinned upstream Wayland 1.24.0 and libffi 3.4.6 built for AArch64 musl.\n'
