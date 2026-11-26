#!/usr/bin/env bash
# Rebuild upstream BusyBox ash, Yash-rs and musl from bundled pinned source.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
: "${CLANG:?Set CLANG to the Clang executable}"
: "${LD_LLD:?Set LD_LLD to the LLD executable}"
tool_directory="$(dirname "$CLANG")"
ar="${LLVM_AR:-$tool_directory/llvm-ar}"
ranlib="${LLVM_RANLIB:-$tool_directory/llvm-ranlib}"
objcopy="${LLVM_OBJCOPY:-$tool_directory/llvm-objcopy}"
userland_jobs="${USERLAND_JOBS:-4}"
export CLANG
export LC_ALL=C
export TZ=UTC
export SOURCE_DATE_EPOCH=1778630400
export KCONFIG_NOTIMESTAMP=
mkdir -p build/upstream/musl build/upstream/sysroot build/upstream/busybox
python3 User/upstream/prepare_sources.py

if [[ ! -f build/upstream/musl/config.mak ]]; then
    (
        cd build/upstream/musl
        CC="$CLANG --target=aarch64-linux-musl -fuse-ld=lld" AR="$ar" RANLIB="$ranlib" \
        CFLAGS='-Os -fno-stack-protector -mno-outline-atomics -fno-pie' \
            ../src/musl-1.2.5/configure --target=aarch64-linux-musl \
            --disable-shared --disable-wrapper --prefix="$root/build/upstream/sysroot" \
            > configure.log 2>&1
    )
fi
make -C build/upstream/musl -j"$userland_jobs" > build/upstream/musl/build.log 2>&1
make -C build/upstream/musl install > build/upstream/musl/install.log 2>&1
python3 User/upstream/build_builtins.py --clang "$CLANG" --ar "$ar" \
    --source build/upstream/src/compiler-rt-18.1.8.src --sysroot build/upstream/sysroot \
    --output build/upstream/builtins --jobs "$userland_jobs" > build/upstream/builtins-build.log 2>&1

bb_source="$root/build/upstream/src/busybox-1.38.0"
bb_output="$root/build/upstream/busybox"
make -C "$bb_source" O="$bb_output" allnoconfig > build/upstream/busybox-config.log 2>&1
python3 User/upstream/configure_busybox.py "$bb_output/.config" User/upstream/busybox.options
python3 - <<'PY'
from pathlib import Path
import subprocess
root=Path.cwd()
with (root/'build/upstream/busybox-oldconfig.log').open('w') as log:
    subprocess.run(['make','-C',str(root/'build/upstream/src/busybox-1.38.0'),
                    'O='+str(root/'build/upstream/busybox'),'oldconfig'],
                   input='\n'*2048,text=True,stdout=log,stderr=subprocess.STDOUT,check=True)
PY
# Upstream's incremental dependency filter tracks CONFIG_* symbols but does not
# track AUTOCONF_TIMESTAMP. Rebuild this one generated object so a cached first
# build cannot retain its wall-clock banner after SOURCE_DATE_EPOCH is fixed.
rm -f "$bb_output/libbb/messages.o"
make -C "$bb_source" O="$bb_output" ARCH=arm64 \
    CC="$root/User/upstream/clang-musl.sh" LD="$LD_LLD" AR="$ar" \
    -j"$userland_jobs" busybox_unstripped > build/upstream/busybox-build.log 2>&1
User/upstream/clang-musl.sh -std=c11 -Os -Wall -Wextra -Werror \
    User/upstream/libc_test.c -o build/upstream/libc-test.unstripped
User/upstream/clang-musl.sh -std=c11 -Os -Wall -Wextra -Werror -pthread \
    User/upstream/pthread_test.c -o build/upstream/pthread-test.unstripped
"$objcopy" --strip-all "$bb_output/busybox_unstripped" build/upstream/busybox.elf
"$objcopy" --strip-all build/upstream/libc-test.unstripped build/upstream/libc-test.elf
"$objcopy" --strip-all build/upstream/pthread-test.unstripped build/upstream/pthread-test.elf
User/upstream/build_rust_shell.sh > build/upstream/rust-build.log 2>&1
python3 User/upstream/generate_images.py
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -ffreestanding -fno-stack-protector \
    -IUser/upstream -c build/upstream/images.c -o build/upstream-images.o
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 \
    -c build/upstream/images.S -o build/upstream-blobs.o
printf 'Upstream userland built from verified bundled source.\n'
