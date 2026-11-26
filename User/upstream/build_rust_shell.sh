#!/usr/bin/env bash
# Build upstream Yash-rs from its exact Cargo.lock and bundled crate archives.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
: "${CLANG:?Set CLANG to the cross-capable Clang executable}"
rust_prefix="${RUST_PREFIX:-$root/../toolchains/rust-1.100.0}"
export RUSTC="${RUSTC:-$rust_prefix/bin/rustc}"
cargo="${CARGO:-$rust_prefix/bin/cargo}"
if [[ ! -x "$RUSTC" || ! -x "$cargo" ]]; then
    printf 'Rust 1.100.0 with aarch64-unknown-linux-musl std is required. See docs/USERLAND.md.\n' >&2
    exit 1
fi
if [[ "$("$RUSTC" --version)" != 'rustc 1.100.0 (0ef1bc386 2026-11-09)' ]]; then
    printf 'Expected the pinned Rust 1.100.0 toolchain; found: %s\n' "$("$RUSTC" --version)" >&2
    exit 1
fi
python3 User/upstream/prepare_rust.py
export CARGO_HOME="${KAMOME_CARGO_HOME:-$root/build/upstream/cargo-home}"
export CARGO_TARGET_DIR="$root/build/upstream/rust-target"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$root/User/upstream/rust-linker.sh"
export CARGO_PROFILE_RELEASE_OPT_LEVEL=z
export CARGO_PROFILE_RELEASE_LTO=thin
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
export CARGO_PROFILE_RELEASE_PANIC=abort
export CARGO_PROFILE_RELEASE_STRIP=debuginfo
export RUSTFLAGS="-C relocation-model=static -C link-self-contained=no -C target-cpu=cortex-a53 -C target-feature=-outline-atomics --remap-path-prefix=$root=/kamome"
export LC_ALL=C TZ=UTC SOURCE_DATE_EPOCH=1778630400
# Cargo does not track linker scripts or the libc archive behind a linker
# wrapper. Invalidate just the final package when those external inputs change.
python3 - <<'PY'
from pathlib import Path
import hashlib
files = ['User/upstream/rust-linker.sh', 'User/upstream/rust-linker.ld',
         'User/upstream/clang-musl.sh', 'build/upstream/sysroot/lib/libc.a',
         'build/upstream/sysroot/lib/crt1.o', 'build/upstream/sysroot/lib/crti.o',
         'build/upstream/sysroot/lib/crtn.o',
         'build/upstream/builtins/libclang_rt.builtins-aarch64.a']
h = hashlib.sha256()
for name in files:
    h.update(name.encode()); h.update(Path(name).read_bytes())
Path('build/upstream/rust-link-inputs.next').write_text(h.hexdigest()+'\n')
PY
(
    cd build/upstream/src/yash-cli-3.7.0
    if ! cmp -s "$root/build/upstream/rust-link-inputs.next" "$root/build/upstream/rust-link-inputs.sha256"; then
        "$cargo" clean --release --target aarch64-unknown-linux-musl -p yash-cli
    fi
    "$cargo" build --release --locked --offline --target aarch64-unknown-linux-musl \
        --bin yash3 --jobs "${USERLAND_JOBS:-4}"
)
mv build/upstream/rust-link-inputs.next build/upstream/rust-link-inputs.sha256
objcopy="${LLVM_OBJCOPY:-$(dirname "$CLANG")/llvm-objcopy}"
"$objcopy" --strip-all build/upstream/rust-target/aarch64-unknown-linux-musl/release/yash3 \
    build/upstream/yash3.elf
