# KWayland 6.3.6 compatibility build

This directory retains the official KDE Plasma 6.3.6 KWayland source archive,
its recorded identities, and one source patch. The patched library remains the
real upstream `libKWaylandClient.so.6`; it uses the pinned AArch64 Qt 6.8.3,
musl, libstdc++, and Wayland libraries from the desktop dependency set.

The patch supplies an internal `Pointer::frame` after each enter, leave,
motion, button, or axis event when the negotiated `wl_pointer` version is less
than 5. Such protocol versions have no wire `frame` event. KWin's nested
Wayland backend forwards KWayland's frame signal to its own clients, so the
missing signal leaves an inner Qt client buffering a real button release.
Version 5 and newer keep the server's existing grouping. Each added emission
uses a `QPointer` captured before delivery of the original event, allowing a
direct signal handler to destroy the object safely.

## Source and build

`SOURCES.json` records the official archive URL, byte size, SHA-256 and
SHA-512, the patch hash, and the original and patched source-file hashes.
The SHA-256 was checked against KDE's published checksum; the SHA-512 also
matches Alpine's KWayland 6.3.6 package recipe. Upstream license texts are
retained in the archive's `LICENSES/` directory and copied into each isolated
build output. This is a locally modified build of the identified source.

Build prerequisites are acquired separately by
`python3 scripts/prepare_kwayland_tools.py`, using the pinned `TOOLS.json`.
The prepared native Qt tools execute through their real isolated musl loader.
No package installation scripts are executed. The target development overlay
and native tools live under `build/kwayland-host-tools`; the desktop sysroot is
read only to this build.

```sh
CLANG=/path/to/cross-capable/clang scripts/build_kwayland.sh
```

The script verifies and extracts the source, applies only the recorded patch,
and builds upstream's `KWaylandClient` target with CMake, Ninja, Qt's native
`moc`, and the real native `wayland-scanner`. All generated files and the
merged target view stay under `build/kwayland`. It checks the AArch64 ELF,
SONAME, absence of runtime search paths, target dependency closure, and
compatibility with the original exported library symbols before producing
`build/kwayland/manifest.json`.

The component replaces `/usr/lib/libKWaylandClient.so.6.3.6` in the desktop
archive. The upstream SONAME symlink remains valid. A successful build is not
a guest acceptance result: actual KWin rendering, keyboard input, button
press/release, and orderly shutdown are tested independently by the desktop
guest harness. The manifest deliberately records `guest_execution_passed`
as false; release evidence belongs to the actual guest reports.
