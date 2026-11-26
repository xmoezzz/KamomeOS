#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" || ! -x "$SWIFTC" ]]; then
  echo 'Swift compiler missing. Install Swift 6.2.1, or set SWIFTC=/path/to/swiftc.' >&2
  exit 1
fi
swift_bin="$(cd "$(dirname "$SWIFTC")" && pwd)"
CLANG="${CLANG:-$swift_bin/clang}"
if [[ ! -x "$CLANG" ]]; then CLANG="$(command -v clang || true)"; fi
LD_LLD="${LD_LLD:-$swift_bin/ld.lld}"
if [[ ! -x "$LD_LLD" ]]; then
  LD_LLD="$(command -v ld.lld || true)"
  if [[ -z "$LD_LLD" ]]; then
    for candidate in /opt/homebrew/opt/lld/bin/ld.lld /usr/local/opt/lld/bin/ld.lld /opt/homebrew/opt/llvm/bin/ld.lld /usr/local/opt/llvm/bin/ld.lld; do
      if [[ -x "$candidate" ]]; then LD_LLD="$candidate"; break; fi
    done
  fi
fi
if [[ ! -x "$CLANG" || ! -x "$LD_LLD" ]]; then
  echo 'Need clang and ELF ld.lld. On macOS: brew install llvm lld; set CLANG/LD_LLD if necessary.' >&2
  exit 1
fi
mkdir -p build
python3 scripts/record_build.py --begin
"$SWIFTC" --version | tee build/toolchain.txt
if ! "$SWIFTC" --version | head -1 | grep -q 'Swift version 6\.2\.1'; then
  echo 'Warning: this project was verified with Swift 6.2.1; other Embedded runtime ABIs may differ.' >&2
fi

"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -ffreestanding \
  -c Arch/aarch64/boot.S -o build/boot.o
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -std=c11 -O2 \
  -ffreestanding -fno-builtin -fno-stack-protector \
  -fno-unwind-tables -fno-asynchronous-unwind-tables \
  -ffunction-sections -fdata-sections -Wall -Wextra -Werror \
  -I Arch/aarch64 -c Arch/aarch64/runtime.c -o build/runtime.o
if [[ "${KAMOME_REUSE_USERLAND:-0}" == 1 ]]; then
    CLANG="$CLANG" bash scripts/build_embedded_payloads.sh
elif [[ "${KAMOME_KERNEL_ONLY:-0}" != 1 ]]; then
CLANG="$CLANG" LD_LLD="$LD_LLD" bash User/build.sh
CLANG="$CLANG" LD_LLD="$LD_LLD" bash scripts/build_userland.sh
CLANG="$CLANG" bash scripts/build_system.sh
CLANG="$CLANG" bash scripts/build_wayland.sh
CLANG="$CLANG" bash scripts/build_go.sh
if [[ "${KAMOME_DOCKER_COMPONENTS:-all}" == none ]]; then
    CLANG="$CLANG" bash User/docker/build.sh --components
elif [[ "${KAMOME_DOCKER_COMPONENTS:-all}" == all ]]; then
    CLANG="$CLANG" bash User/docker/build.sh
else
    read -r -a docker_components <<< "$KAMOME_DOCKER_COMPONENTS"
    CLANG="$CLANG" bash User/docker/build.sh --components "${docker_components[@]}"
fi
fi
"$SWIFTC" -target aarch64-none-none-elf \
  -enable-experimental-feature Embedded -wmo -Osize -parse-as-library \
  -module-name Kamome -enforce-exclusivity=unchecked \
  -Xfrontend -disable-stack-protector -Xfrontend -function-sections \
  -import-objc-header Arch/aarch64/platform.h \
  -c Sources/*.swift -o build/swift.o
"$LD_LLD" -T Arch/aarch64/linker.ld --gc-sections --no-undefined \
  -Map=build/kernel.map build/boot.o build/runtime.o build/swift.o build/user-images.o build/user-blobs.o \
  build/upstream-images.o build/upstream-blobs.o build/system-images.o build/system-blobs.o \
  build/wayland-images.o build/wayland-blobs.o \
  build/go-images.o build/go-blobs.o build/docker-images.o build/docker-blobs.o \
  -o build/kernel.elf
python3 scripts/check_elf.py build/kernel.elf
python3 scripts/record_build.py --finish
echo 'Built build/kernel.elf'
