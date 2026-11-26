# Wayland and libffi release sources

This directory contains the original upstream Wayland 1.24.0 and libffi 3.4.6
release archives. `SOURCES.json` pins their URLs, SHA-256 checksums and licenses.
Both projects use MIT-style licenses; complete convenient copies are in
`licenses/`, and the original source files and their notices remain in the
archives. The Kamome original-code license does not replace those licenses.

Wayland was downloaded from its official freedesktop.org release URL and matched
the checksum in the upstream 1.24.0 release announcement. Libffi was downloaded
from the project's official GitHub release URL; its SHA-256 is pinned in the
manifest. `User/wayland/prepare_sources.py` verifies both before extraction.
Neither project's source is patched by this port.

`scripts/build_wayland.sh` builds the real upstream XML scanner on the host using
the host Expat development package. The scanner generates client/server bindings
from upstream `protocol/wayland.xml`. The script builds libffi through its normal
cross-configuration and builds the Wayland client/server, shared protocol,
transport, shared-memory pool, and event-loop implementation into a static
archive. The configuration header selects features available in the target musl
sysroot. It does not replace any runtime syscall or emulate a missing kernel
interface inside the library.

The script links `User/wayland/wayland_test.c` against these actual libraries and
musl, produces an AArch64 static ELF, validates its segments and W^X layout, and
emits kernel embedding objects. Source archives total 1,633,448 bytes. Rebuilding
requires the existing musl/compiler-rt sysroot, Clang/LLD, LLVM archive tools, a
host C compiler, make, Python, pkg-config, and Expat development headers/library.
The build performs no network access.

```sh
CLANG=/path/to/clang bash scripts/build_wayland.sh
```

This supplies a genuine Wayland library integration test. It does not include
Weston, wlroots, a desktop shell, a GPU renderer, or a complete compositor.
