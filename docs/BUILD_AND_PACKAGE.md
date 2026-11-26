# Build and package Kamome

The QEMU desktop image consists of the AArch64 kernel ELF and the KDE runtime
archive. The launcher loads both into the QEMU `virt` machine.

## Build the KDE image

Use an x86-64 Linux build host. The pinned KWayland and MIME build tools are
Linux x86-64 executables. Install Swift 6.2.1 with Embedded Swift support,
LLVM Clang and ELF LLD, Python 3.12 or newer, GNU make, a host C/C++ compiler,
pkg-config, Expat development headers, patch, and FFmpeg with the `libx264`
encoder. LLVM `ar`, `ranlib`, and `objcopy` should be available alongside
Clang or supplied through the corresponding `LLVM_*` variables.

```sh
SWIFTC=/absolute/path/to/swiftc CLANG=/absolute/path/to/clang \
  LD_LLD=/absolute/path/to/ld.lld make image
```

The build uses the checked-in dependency locks and verifies downloaded inputs.
It prepares the pinned Rust and Go build tools under `build/toolchains/` when
needed. Use `RUST_PREFIX` and `GO` to select existing pinned toolchains. The
loader inputs are `build/kernel.elf` and `build/desktop/runtime.kar`. Plasma, the
desktop tools, and graphical shutdown are included.

With `qemu-system-aarch64` available, run:

```sh
make desktop-power-test
make desktop-tools-test
bash scripts/run_desktop.sh
```

See [Desktop operation](DESKTOP.md) for QEMU display and acceleration settings.

## Prepare the GitHub files

```sh
make source-package image-package
```

| Output | Use |
| --- | --- |
| `dist/Kamome-source.zip` | Extract and commit the contents of `Kamome-source/` to the repository. |
| `dist/Kamome-aarch64-kde.zip` | Attach to a GitHub Release to distribute the QEMU image. |
| `dist/*.zip.sha256` | Publish beside the corresponding downloads for integrity checking. |

Both ZIPs include `SHA256SUMS` for their contents. The source includes the
vendored build inputs, third-party licenses, patches, and dependency locks.
Git ignores generated images, VM checkpoints, and the desktop APK download
cache. Attach the corresponding tagged source or source ZIP alongside the
image and use the dependency and license records in
[THIRD_PARTY.md](THIRD_PARTY.md). Select the license for Kamome's own source
before announcing it as an open-source release.

`make image-package` packages the current image. For the full release gate,
run `make verify-release` and then `make package`. Release verification checks
the recorded source, build, and test identities.
