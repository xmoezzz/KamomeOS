#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
: "${CLANG:?Set CLANG to the target-capable Clang executable}"
objcopy="${LLVM_OBJCOPY:-$(dirname "$CLANG")/llvm-objcopy}"
python3 scripts/fetch_docker.py ${DOCKER_OFFLINE:+--offline}
python3 User/docker/make_fixture.py
python3 User/docker/generate_images.py --objcopy "$objcopy" "$@"
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -ffreestanding -fno-stack-protector \
    -IUser/docker -c build/docker/images.c -o build/docker-images.o
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 \
    -c build/docker/images.S -o build/docker-blobs.o
