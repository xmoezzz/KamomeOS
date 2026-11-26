# KamomeOS

KamomeOS is an experimental AArch64 operating system with an Embedded Swift
kernel. It runs on QEMU's `virt` machine with SMP support, a musl userland,
and an optional KDE Plasma desktop.

![KamomeOS running KDE Plasma in QEMU with Kamome Player playing the sample video](docs/images/kamomeos-plasma.png)

## Quick start

Install QEMU with `qemu-system-aarch64` and a graphical display backend.
Extract the `Kamome-aarch64-kde.zip` image and run this from the extracted directory.

```sh
bash scripts/run_desktop.sh
```

Plasma starts automatically. The application menu includes Kamome Files, Kamome
Editor, Kamome Player, and **Shut Down**. Use `bash scripts/run.sh` for a serial
console and `initctl poweroff` to shut down from that console. To prepare a fast
startup checkpoint on your machine, run `bash scripts/run_desktop.sh --prepare-resume`.
See the [image guide](docs/IMAGE.md) and [desktop guide](docs/DESKTOP.md) for details.

## What works

- **Kernel.** Embedded Swift implements memory management, preemptive scheduling,
  processes, signals, the virtual filesystem, and system calls. The current SMP
  profile supports up to four vCPUs.
- **Userland.** Kamome's PID 1 supervises services and launches BusyBox ash.
  Verified programs include musl pthread applications, static and dynamically
  linked AArch64 ELF binaries, and Yash-rs.
- **Desktop.** The QEMU desktop runs KDE Plasma with software rendering and
  virtio graphics and input. Kamome Player can play local video and includes
  an H.264 sample. Audio output is pending.

Kamome implements a subset of POSIX and the Linux AArch64 ABI. SMP currently
runs separate processes in parallel. Threads sharing an address space can
migrate between CPUs and execute on one CPU at a time. Writable guest files
reside in RAM and are lost on shutdown.
See the [compatibility notes](docs/SYSTEM_COMPATIBILITY.md) for scope.

## Build and package

The full KDE image build uses an x86-64 Linux host with Swift 6.2.1 and LLVM.
Set the toolchain paths as shown in the [build and packaging guide](docs/BUILD_AND_PACKAGE.md).

```sh
make image
make source-package image-package
```

The image build produces `build/kernel.elf` and `build/desktop/runtime.kar`.
The packaging targets write the source and QEMU image ZIPs with SHA-256
checksums to `dist/`.

## Tests

Run these checks against a built image.

```sh
make smp-test posix-test
make desktop-tools-test desktop-power-test
```

See the [testing guide](docs/TESTING.md) for the full test and release workflow.

## Source and documentation

| Path | Contents |
| --- | --- |
| [Sources/](Sources/) | Swift kernel |
| [Arch/aarch64/](Arch/aarch64/) | AArch64 boot, exceptions, and linker layout |
| [User/](User/) | Init, guest applications, and userland integration |
| [Tests/](Tests/) | Host and QEMU regression tests |
| [scripts/](scripts/) | Build, run, verify, and package commands |
| [ThirdParty/](ThirdParty/) | Pinned dependencies, patches, and upstream licenses |

Further reading includes [memory management](docs/MMU.md), [POSIX coverage](docs/POSIX.md),
[init](docs/INIT.md), [Wayland](docs/WAYLAND.md), and
[third-party sources and licenses](docs/THIRD_PARTY.md).
