# Upstream userland sources

This directory contains the original, pinned source archives used to build the
upstream userland. `SOURCES.json`, `RUST_SOURCES.json` and
`wayland/SOURCES.json` record the respective URLs, versions, SHA-256 and licenses.
The normal build verifies every archive before use and requires no network download.

| Component | Pinned input | Role |
| --- | --- | --- |
| BusyBox | 1.38.0 | Upstream ash and 40 configured utility applets |
| musl | 1.2.5 | Actual C/POSIX runtime used by the shell and libc test |
| LLVM compiler-rt | 18.1.8 | Compiler integer and floating-point builtin functions |
| Linux UAPI headers | Alpine aarch64 `linux-headers` 6.6-r1 | Correct AArch64 compile-time Linux interface declarations |
| Yash-rs | `yash-cli` 3.7.0 and exact Cargo.lock dependency versions | An upstream Rust shell installed as `/bin/yash3` |
| Rust standard library / LLVM libunwind | Rust 1.100.0 | Prebuilt target runtime from the pinned Rust distribution; matching source is bundled |
| Wayland | 1.24.0 | Unmodified client/server libraries and generated protocol bindings for the guest integration test |
| libffi | 3.4.6 | Upstream Wayland protocol dispatch support |

BusyBox's archive was downloaded from its official release site and checked
against the official `.sha256` file. The musl primary release and git hosts
returned HTTP 503 during retrieval; the identical release archive was obtained
from Alpine's official distfile mirror and pinned by SHA-256. Compiler-rt came
from the official LLVM GitHub release. Linux headers came from Alpine's official
architecture-specific package repository. APK package scripts are not run:
only its text headers under `usr/include` are extracted.

The original source archives, including their per-file notices and complete
upstream license files, remain under `distfiles/`. Convenient license copies are
under `licenses/`. BusyBox is distributed under its GPL terms; musl and LLVM
retain their own licenses. The project's original-code license does not replace
these third-party licenses.

`RUST_SOURCES.json` records all 68 Rust crate source archives, checksums and
license expressions. They include the shell and its 67 lockfile dependencies,
including host build and development dependencies. The original per-file
copyright/license notices remain in each crate archive. Yash itself is
GPL-3.0-or-later. `RUST_TOOLCHAIN.json` pins official Rust 1.100.0 component
archives and includes the matching `rust-src` SHA-256; that source archive
contains the standard library and LLVM libunwind source. Convenient Rust,
libunwind and Yash license copies are included alongside the existing licenses.

The main `distfiles/` directory contains 25,773,910 bytes, of which the Rust crate
archives use 12,020,923 bytes and Rust runtime source uses 5,943,864 bytes.
`wayland/distfiles/` adds 1,633,448 bytes for Wayland and libffi, making
27,407,358 bytes of bundled archives in total. Host compiler binary archives are deliberately not embedded
in the guest kernel or repository; the pinned bootstrap script downloads and
verifies them when explicitly requested.

No BusyBox parser, ash evaluator, Yash Rust source, or musl C source was rewritten for Kamome.
The port consists of the Kconfig profile, Clang build wrapper, a linker script
for the fixed user address range, source verification and packaging helpers.
Those files are in `User/upstream/` and `scripts/build_userland.sh`.

The linker provides an empty `DT_NULL` anchor for musl's weak `_DYNAMIC`
reference: address zero is outside AArch64 ADRP's negative range when code is
above 4 GiB. This is a static-link accommodation; the executable has neither
`PT_INTERP` nor `PT_DYNAMIC` and does not use a dynamic linker.

The compiler-rt helper builds the upstream generic integer/FP and quad-precision
source groups, replacing generic FP-mode support with the AArch64 implementation.
It does not build sanitizers, emulated TLS, runtime CPU dispatch or SME support.
Compilation disables outline atomics and targets Cortex-A53. The exact compiled
source list is generated as `build/upstream/builtins/sources.txt`.

Rebuild with:

```sh
python3 User/upstream/bootstrap_rust.py
CLANG=/path/to/clang LD_LLD=/path/to/ld.lld bash scripts/build_userland.sh
```

The compiler's directory must also contain `llvm-ar`, `llvm-ranlib` and
`llvm-objcopy`, or their paths can be specified through `LLVM_AR`,
`LLVM_RANLIB` and `LLVM_OBJCOPY`. A host C compiler, make, tar support in Python
3.12 or newer, and standard host build tools are required. The upstream shell is
cross-compiled and is never executed on the host during its build. Rust 1.100.0
is installed by default into the adjacent `toolchains/rust-1.100.0` directory;
set `RUST_PREFIX` to override it. Cargo builds with `--locked --offline` against
verified bundled directory sources. The Rust target standard library and
libunwind are used from the compiler distribution, rather than rebuilt by this
script; musl and the shell itself are rebuilt from the bundled source.

The complete kernel build also runs `scripts/build_wayland.sh`. Its host scanner
requires `pkg-config` and Expat development headers/library; Expat is not linked
into the guest. Wayland/libffi provenance and licenses are under `wayland/`,
with runtime scope and remaining compositor requirements in `docs/WAYLAND.md`.
