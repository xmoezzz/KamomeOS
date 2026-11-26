#!/usr/bin/env bash
# rustc's target is Linux/musl; the real executable uses Kamome's static
# musl CRT and >4 GiB ELF layout, just like the unmodified BusyBox port.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
rust_sysroot="$("${RUSTC:?Set RUSTC to the pinned Rust compiler}" --print sysroot)"
args=()
for arg in "$@"; do
    case "$arg" in
        -lgcc|-lgcc_eh) ;;
        -lunwind) args+=("$rust_sysroot/lib/rustlib/aarch64-unknown-linux-musl/lib/self-contained/libunwind.a") ;;
        *) args+=("$arg") ;;
    esac
done
export KAMOME_USER_LINKER="$root/User/upstream/rust-linker.ld"
exec "$root/User/upstream/clang-musl.sh" "${args[@]}" \
    -L"$root/build/upstream/sysroot/lib" -Wl,--gc-sections
