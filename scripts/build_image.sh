#!/usr/bin/env bash
# Build the complete Kamome KDE image from the pinned project inputs.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
make_command="${1:-make}"

if [[ "$(uname -s)" != Linux || "$(uname -m)" != x86_64 ]]; then
    echo 'The pinned KDE build tools require an x86-64 Linux host. See docs/BUILD_AND_PACKAGE.md.' >&2
    exit 1
fi

CLANG="${CLANG:-$(command -v clang || true)}"
if [[ ! -x "$CLANG" ]]; then
    echo 'Set CLANG to an LLVM Clang executable with AArch64 support.' >&2
    exit 1
fi
export CLANG
if [[ -n "${LD_LLD:-}" && -x "$LD_LLD" ]]; then
    # Clang also looks up ld.lld by name when cross-linking user programs.
    export PATH="$(dirname "$LD_LLD"):$PATH"
fi

if [[ "${KAMOME_REUSE_USERLAND:-0}" != 1 && "${KAMOME_KERNEL_ONLY:-0}" != 1 ]]; then
    export RUST_PREFIX="${RUST_PREFIX:-$root/build/toolchains/rust-1.100.0}"
    if [[ ! -x "${RUSTC:-$RUST_PREFIX/bin/rustc}" || ! -x "${CARGO:-$RUST_PREFIX/bin/cargo}" ]]; then
        python3 User/upstream/bootstrap_rust.py --prefix "$RUST_PREFIX" \
            --cache "$root/build/toolchains/rust-download"
    fi
    if [[ -z "${GO:-}" ]]; then
        go_prefix="$root/build/toolchains/go-1.27.4"
        GO="$go_prefix/go/bin/go"
        if [[ ! -x "$GO" ]]; then
            python3 User/go/bootstrap.py --destination "$go_prefix"
        fi
        export GO
    fi
fi

"$make_command" build
python3 scripts/build_desktop_tools.py
"$make_command" kde-build
