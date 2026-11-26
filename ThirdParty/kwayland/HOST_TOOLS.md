# KWayland build tools

`TOOLS.json` pins the native tools and the small target development overlay used
to rebuild KWayland 6.3.6. These are build inputs; they do not add a second host
desktop to Kamome or replace the libraries in `build/desktop/sysroot`.

From the project root, prepare the pinned inputs with:

```sh
python3 scripts/prepare_kwayland_tools.py
```

The command downloads missing pinned APKs from the official Alpine v3.22
repository, checks their full SHA-256 and byte size, checks the compressed APK
control checksum against the recorded repository index, and checks the payload
against the control record's `datahash`. It also checks the package name,
version and architecture. Initial lock creation uses the official HTTPS index;
it does not independently authenticate an Alpine signing key. No package
installation scripts are executed.

The preparation command creates these separate directories:

| Path | Purpose |
| --- | --- |
| `build/kwayland-host-tools/host` | Native x86_64 Qt 6.8.3 tools, CMake 3.31.7, Ninja 1.12.1, ECM 6.13.0 and the chosen tools' actual `DT_NEEDED` library closure |
| `build/kwayland-host-tools/target-dev` | AArch64 QtWayland 6.8.3 development files, QtBase 6.8.3 private headers and Plasma Wayland Protocols 1.16.0 |
| `build/kwayland-host-tools/bin` | Convenient native executable entry points |
| `build/kwayland-host-tools/cache` | Downloaded APKs and repository indexes; these are reproducible download caches |
| `build/kwayland-host-tools/prepared.json` | The exact lock digest, original executable hashes, wrapper hashes and observed native tool validation |

The native set resolves the dependencies of selected executable files. It does
not follow the Qt development package's full declared dependency tree, which
would install unrelated graphics and database development packages. The initial
lock contains 30 host APKs, about 52.2 MB compressed, and three target development
APKs, about 1.76 MB compressed. QtDeclarative's large developer package is not
part of this tool set.

The original host executables are preserved byte for byte under adjacent
`.kamome-elf` names. Shell wrappers at the original installed paths invoke the
isolated native musl loader and library directory. This preserves Qt's actual
CMake imported targets, including `Qt6::moc`, without editing the upstream CMake
configuration files or changing the target sysroot.

Use these CMake settings, with absolute paths rooted at the checkout:

```text
QT_HOST_PATH=build/kwayland-host-tools/host/usr
ECM_DIR=build/kwayland-host-tools/host/usr/share/ECM/cmake
CMAKE_MAKE_PROGRAM=build/kwayland-host-tools/bin/ninja
```

The CMake executable is `build/kwayland-host-tools/bin/cmake`. The native
Wayland scanner is the existing `build/wayland/wayland-scanner`, built from the
separately pinned Wayland 1.24.0 source. The QtWayland scanner is the real Qt
6.8.3 host executable. Neither is an AArch64 program executed accidentally on
the build host.

Preparation verifies the tool versions and configures a fresh CMake/Ninja
project which invokes the real imported `Qt6::moc` target. It checks the generated
Qt meta-object for the probe's class and signal. This verifies host code
generation; KWayland compilation and actual guest execution have their own
evidence and remain separate acceptance steps.

`scripts/build_kwayland.sh` merges the existing target sysroot and this overlay
into its own build directory and records the tool provenance. The prepared
directories and APK caches can be recreated; rebuilding after removing them
requires network access to the pinned downloads. The lock records upstream
license identifiers and commit-specific Alpine packaging recipes. Those binary
APK inputs and recipe links are not a claim that all corresponding upstream
source code is bundled with the host tool set.

`--resolve` is an explicit maintainer operation for creating a new lock from
the downloaded official repository indexes. Normal builds use the checked-in
lock and do not resolve new package versions.
