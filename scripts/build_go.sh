#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CLANG:?Set CLANG to the cross-capable Clang executable}"
GO="${GO:-../toolchains/go-1.27.4/go/bin/go}"
if [[ ! -x "$GO" ]]; then
    if [[ "$GO" == ../toolchains/go-1.27.4/go/bin/go ]]; then
        python3 User/go/bootstrap.py
    else
        echo 'Set GO=/absolute/path/to/go1.27.4/bin/go; see User/go/TOOLCHAIN.json.' >&2
        exit 1
    fi
fi
GO="$(cd "$(dirname "$GO")" && pwd)/$(basename "$GO")"
if [[ "$("$GO" version)" != 'go version go1.27.4 '* ]]; then
    echo 'The Go runtime probes are pinned to go1.27.4.' >&2
    exit 1
fi
root="$PWD"
mkdir -p build/go/cache
export GOENV=off GOTOOLCHAIN=local GOPROXY=off CGO_ENABLED=0 GOOS=linux GOARCH=arm64 GOARM64=v8.0
export GOCACHE="$root/build/go/cache"
for program in hello runtime_test; do
    (cd User/go && "$GO" build -trimpath -buildvcs=false -ldflags='-s -w -buildid=' -o "$root/build/go/$program.elf" "./$program")
done
# The high-address hello is only a diagnostic fallback for the old 0.5 loader.
(cd User/go && "$GO" build -trimpath -buildvcs=false -ldflags='-s -w -buildid= -T 0x100001000' -o "$root/build/go/hello-high.elf" ./hello)
python3 User/go/generate_images.py
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -ffreestanding -fno-stack-protector \
    -IUser/go -c build/go/images.c -o build/go-images.o
"$CLANG" --target=aarch64-none-elf -mcpu=cortex-a53 -c build/go/images.S -o build/go-blobs.o
