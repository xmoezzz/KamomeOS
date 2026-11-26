# Third-party components and source distribution

The Swift kernel, architecture support, VFS, signal and IPC implementation,
PID 1 supervisor, kernel ABI tests and build integration are project code.
Kamome 0.5 also builds the following upstream user programs and libraries.
They retain their own copyright notices and licenses.

| Component | Pinned version | Role | License material |
| --- | --- | --- | --- |
| BusyBox | 1.38.0 | ash and 40 configured applet entry points, including sh/ash aliases | `ThirdParty/licenses/BusyBox-GPL-2.0.txt`; complete source archive and per-file notices |
| musl | 1.2.5 | Static C/POSIX runtime, including the actual pthread implementation | `ThirdParty/licenses/musl-COPYRIGHT.txt` |
| Yash-rs | `yash-cli` 3.7.0 | Upstream Rust shell at `/bin/yash3`, with `/bin/yash` hard link | GPL-3.0-or-later; `ThirdParty/licenses/Yash-GPL-3.0.txt` |
| Yash Cargo dependencies | 67 exact lockfile versions | Shell libraries, Rust dependencies, host build and development dependencies | Per-crate license expressions in `ThirdParty/RUST_SOURCES.json`; full original archives |
| Rust target standard library | Rust 1.100.0 | The AArch64 Linux musl target runtime statically linked into Yash | `ThirdParty/licenses/Rust-LICENSE-MIT.txt`, `Rust-LICENSE-APACHE.txt`, `Rust-COPYRIGHT.txt`; bundled matching `rust-src` archive |
| LLVM libunwind from the Rust distribution | Rust 1.100.0 component | Unwind/backtrace support referenced by Rust std; Yash uses panic=abort | `ThirdParty/licenses/Rust-libunwind-LICENSE.txt`; matching source included in `rust-src` |
| LLVM compiler-rt | 18.1.8 | Integer/floating-point compiler builtins required by the C userland | `ThirdParty/licenses/LLVM-LICENSE.txt` |
| Wayland | 1.24.0 | Upstream client/server connection, protocol, shm and event-loop code linked into the integration test | MIT; `ThirdParty/wayland/licenses/wayland-LICENSE.txt` |
| libffi | 3.4.6 | Upstream Wayland's protocol dispatch dependency | MIT; `ThirdParty/wayland/licenses/libffi-LICENSE.txt` |
| Linux UAPI headers from Alpine | 6.6-r1, aarch64 | Architecture-correct public compile-time ABI definitions | Per-header SPDX notices, `Linux-GPL-2.0.txt`, `Linux-syscall-note.txt` |
| Embedded Swift compiler/runtime output | Swift 6.2.1 | Freestanding kernel compilation and compiler-emitted runtime code | `docs/licenses/Swift-LICENSE.txt` |

The source archives are preserved without modifications. Build configuration,
linker layouts, code generation commands and integration tests live in the project;
these do not substitute a project-written parser for ash or Yash, nor a simulated
host protocol implementation for Wayland. The actual scope and guest test status
of the Wayland port are recorded separately in [WAYLAND.md](WAYLAND.md).
Including libwayland is not a claim that a desktop compositor or graphics driver
has been ported.

## Verified source inputs

Three manifests record exact provenance and checksums:

- `ThirdParty/SOURCES.json`: BusyBox, musl, compiler-rt and AArch64 UAPI headers.
- `ThirdParty/RUST_SOURCES.json`: Yash plus all 67 dependencies from its original
  Cargo.lock, including package versions, archive URLs, SHA-256 and licenses.
- `ThirdParty/wayland/SOURCES.json`: Wayland 1.24.0 and libffi 3.4.6 release archives.

`ThirdParty/RUST_TOOLCHAIN.json` separately pins the Rust host compiler/Cargo,
host and target standard libraries, and the matching Rust source component.
`rust-src-1.100.0.tar.xz` is included in the project and contains the standard
library and LLVM libunwind source. Host compiler binary archives are downloaded
only by the explicit `User/upstream/bootstrap_rust.py` step and are not embedded
in the kernel or required in the delivery ZIP.

The normal build checks bundled archive hashes. The Rust preparation helper also
compares extracted source contents with the verified archives; Cargo then builds
with `--locked --offline` against those vendor directories. The build uses the
prebuilt target Rust standard library and libunwind from the pinned distribution;
it does not rebuild the Rust compiler or standard library itself. musl, BusyBox,
Yash, Wayland and libffi are compiled from their corresponding bundled sources.

Complete corresponding BusyBox and Yash source archives, selected configuration,
linker scripts, dependencies, license notices and build scripts are supplied.
Rebuilding this bundled-source userland requires no separately downloaded
application source once the required build tools are installed. The optional
desktop binary-input path described below has a different source boundary.
Per-file notices in the archives remain authoritative for the terms applicable
to each file.

Build details and runtime scope are in [USERLAND.md](USERLAND.md) and
[WAYLAND.md](WAYLAND.md). The Wayland build additionally uses a host C compiler,
`pkg-config` and the host Expat development package to build and run the upstream
`wayland-scanner`; Expat is a host tool dependency, not a library linked into the
guest protocol test.

## Desktop binary inputs and selected notices

The optional desktop runtime also consumes pinned **binary** packages from
Alpine's AArch64 repositories. These packages include Qt 6.8.3, D-Bus, KWin and
Plasma 6.3.6, shared libraries, fonts and the development inputs used to build
Kamome's small integration applications. Their presence is separate from
actual guest acceptance; [DESKTOP.md](DESKTOP.md) records the tested scope.

[ThirdParty/desktop/PACKAGES.json](../ThirdParty/desktop/PACKAGES.json) records
the exact package revisions, URLs, sizes, SHA-256 values, Alpine license
expressions and dependency graph. `source_package` identifies the originating
Alpine source package. When the package index provides its aports commit,
`source_build_commit` and `source_recipe` point to the corresponding `APKBUILD`
at that commit. These are source-location records; the referenced upstream
archives, patches and complete source build environment are not thereby
bundled with Kamome.

The delivered desktop artifact is the actual tested
`build/desktop/runtime.kar`, with its per-record archive manifest and named
application/fixture outputs. The release excludes
`ThirdParty/desktop/distfiles/*.apk` download caches and expanded sysroots.
Desktop rebuilding therefore fetches the exact pinned packages unless their
verified cache is already present; `scripts/fetch_desktop.py` checks size and
SHA-256 before extraction and does not run package scripts. This does not
change the bundled-source archives listed earlier in this document.

[ThirdParty/desktop/licenses/MANIFEST.json](../ThirdParty/desktop/licenses/MANIFEST.json)
records selected unchanged license texts from the official Qt Base,
Qt Declarative and Qt Wayland `v6.8.3` repositories and KDE KWin, Plasma
Workspace, Plasma Desktop and Breeze `v6.3.6` repositories. Each copy has its exact
upstream URL, release tag, Git blob identity, byte count and SHA-256. Identical
texts are shared locally while preserving every recorded upstream origin.

The [Qt 6.8 licensing page](https://doc.qt.io/qt-6.8/licensing.html) documents
different terms for different modules and identifies Qt Wayland Compositor as
a GPLv3 module in the open-source distribution. Per-file notices and applicable
exceptions determine the terms of individual files; neither an aggregate
Alpine license expression nor a copied license reference grants an additional
license.

**Complete corresponding source for the Alpine desktop binaries and all their
dependencies is not included.** This selected notice collection is also not
an exhaustive inventory of every dependency's copyright attributions. Binary
packages, source recipe links and passing tests do not constitute a claim
that GPL/LGPL or other redistribution obligations are fully satisfied. See
[ThirdParty/desktop/README.md](../ThirdParty/desktop/README.md) for the precise
provenance, download and notice boundaries.

## Runtime boundaries

The Linux headers are compilation input. Kamome does not contain or boot a Linux
kernel, and its syscalls are not forwarded to Linux. The Swift kernel implements
the supported user-memory, scheduling, filesystem, signal and device operations.
The Python QEMU tests exchange UART bytes with the guest; they do not execute the
guest's shell commands or emulate its syscalls on the host.

The Swift license is Apache License 2.0 with the Swift Runtime Library Exception.
QEMU, Swift/Rust compilers, Cargo, Clang, LLD, Python and other build tools are
external programs whose executables are not part of the guest kernel. The kernel
is freestanding and has no Foundation or hosted Swift dynamic-library dependency.

Source presence, successful linking and passed runtime checks are separate facts.
The final executable hashes, guest results and retained evidence are listed in
[TESTING.md](TESTING.md), with the current limitations in
[POSIX.md](POSIX.md) and [SYSTEM_COMPATIBILITY.md](SYSTEM_COMPATIBILITY.md).
