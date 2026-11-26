# Actual upstream Wayland library port

Kamome builds the unmodified **Wayland 1.24.0 client/server libraries** and
**libffi 3.4.6** against its static AArch64 musl 1.2.5 sysroot. The kernel's
`/bin/wayland-test` is linked to those libraries. Its server/client communication
uses the actual upstream object maps, marshaling, dispatch, event loop, shared
memory pool implementation, and generated protocol bindings.

The application is a deliberately small protocol integration test. It implements
the few `wl_compositor`/`wl_surface` requests needed to receive and inspect a
buffer. It is not Weston, wlroots, a desktop environment, a complete compositor,
or a claim that arbitrary Wayland applications already work.

Kamome also has a separately verified graphics path: a real Qt 6.8.3 Widgets
process renders through LinuxFB into virtio-gpu scanout and receives actual
virtio keyboard/mouse events through evdev. Dynamic musl and a real D-Bus session
daemon have passed their own gates. These results are documented in
[DESKTOP.md](DESKTOP.md); they do not change the scope of this protocol fixture.
A native Qt Wayland Compositor bridge has also passed its actual window,
keyboard/pointer, process cleanup and PID 1 poweroff gate. It runs Qt's software
scene graph on LinuxFB and accepts real `wl_shm`/xdg-shell clients. Its pinned
Alpine runtime uses Wayland 1.23.1 independently of this statically linked
1.24.0 protocol fixture. Separate required gates cover nested KWin input and
the single-output software Plasma 6.3.6 session: actual desktop/panel objects,
visible launcher opening by mouse and closing with Escape, complete session cleanup and
PID 1 poweroff. These bounded results do not establish arbitrary applications,
system settings, graphical shutdown actions or complete desktop services.
Each delivered image still needs its own matching release evidence.

## Release verification

The release wrapper tests the **full SHM mode, two complete cycles**, in QEMU
system emulation on the same kernel image used for the other release gates.
A pass requires every cycle to return kernel heap, physical-page and process
accounting to its exact starting values and produce all of these markers:

```text
PASS WAYLAND upstream timerfd event source and absolute deadline
PASS WAYLAND upstream registry, generated bindings, sync roundtrip
PASS WAYLAND SCM_RIGHTS, wl_shm pool, live shared pixels, frame and release
PASS WAYLAND server dispatch, client lifecycle, resource teardown
WAYLANDTEST PASS
```

The authoritative evidence for the delivered image is
`build/wayland-results.txt`, `build/wayland-uart.log`, and the kernel identity and
per-gate outcomes in `build/release-results.json`. The separate EL0 IPC gate has
its own `build/ipc-results.txt` and `build/ipc-uart.log`. These records come from
executing the actual guest kernel, not host-library substitutes or assertions
inferred from a build. Core-only bring-up runs are not the delivered SHM proof.

## What the guest integration exercises

1. The server creates an actual `wl_display`, the upstream `wl_shm` global, and
   the test compositor global. It creates an upstream event-loop timer, arms it
   for 10 milliseconds, dispatches its callback through epoll/timerfd, checks
   elapsed monotonic time, and removes the event source.
2. A real `fork` creates the client in a separate EL0 address space. The two
   processes communicate through an AF_UNIX stream socketpair. The client uses
   `wl_display_connect_to_fd`, retrieves the registry, binds the advertised
   globals, receives the supported SHM format, and completes sync round trips.
3. The client creates a memfd, sizes it to 4096 bytes, adds F_SEAL_SHRINK, and
   maps it with MAP_SHARED. It writes eight XRGB8888 pixels and passes the file
   through the generated `wl_shm_create_pool` request. Libwayland carries the
   descriptor using SCM_RIGHTS; the client closes its original fd immediately
   after queuing that request.
4. The client creates a `wl_buffer`, attaches it to a surface, supplies buffer
   damage, requests a frame callback, and commits. Upstream libffi dispatches
   the protocol requests to the test server's methods. The server obtains a
   `wl_shm_buffer`, verifies width/height/stride/format and every pixel, then
   writes a test acknowledgement into the same mapping.
5. The server sends the real buffer-release event and a frame callback. The
   client completes another sync round trip, verifies both events and the
   server-written pixel, then destroys the protocol objects and unmaps the
   shared storage. This proves live cross-process sharing, not a one-time copy
   of a file's contents.
6. The server observes client teardown, reaps the process, and destroys its
   display. The QEMU harness requires exact physical-page, kernel-heap, and
   process-accounting recovery after each complete run.

The pixel acknowledgement deliberately writes shared storage as a test. It is
not a suggested compositor rendering policy. There is no image display, output
device, GPU submission, or window manager in this test.

The server side's upstream SHM implementation closes its received fd immediately
after mmap. Consequently the shared mapping must keep the backing object alive
independently of every fd and ancillary queue reference. The test also exercises
that lifetime path. Sealing against shrink lets upstream Wayland know that a
mapped pixel access cannot be invalidated by a concurrent shrinking truncate.

## Build and run

The normal build embeds the test after building the upstream musl sysroot:

```sh
SWIFTC=/path/to/swiftc bash scripts/build.sh
```

To rebuild just Wayland after the userland prerequisites exist:

```sh
CLANG=/path/to/clang bash scripts/build_wayland.sh
```

The result is `build/wayland/wayland-test.elf`. Its manifest records the exact
ELF size, SHA-256, entry point, and program-header count. The embedding generator
checks the AArch64 ABI, static linkage, user-address range, nonoverlapping load
pages, and W^X segments before emitting the kernel input objects.

In the guest's normal shell:

```sh
/bin/wayland-test
```

In the rescue monitor:

```text
run /bin/wayland-test
```

The regression harness boots the actual kernel in QEMU system mode and runs the
full test twice by default:

```sh
QEMU=/path/to/qemu-system-aarch64 python3 Tests/test_wayland.py
```

`--core-only` selects registry/sync/dispatch/timer testing without creating a
shared-memory buffer. This is useful when bringing up a new memory subsystem;
it is not sufficient to claim the full SHM test passed. The full UART record is
written to `build/wayland-uart.log`. The success markers distinguish the protocol,
timer, SHM, and teardown portions of the test.

## Source and tool provenance

| Component | Version | Source/use |
|---|---|---|
| Wayland | 1.24.0 | Official freedesktop.org release archive; checksum matched the release announcement |
| libffi | 3.4.6 | Official GitHub release archive; AArch64 ABI call implementation |
| musl | 1.2.5 | Existing pinned project userland runtime |
| wayland-scanner | 1.24.0 | Built from the same upstream archive on the host with Expat |
| Protocol definitions | Wayland 1.24.0 `protocol/wayland.xml` | All client/server marshaling bindings generated by that scanner |
| Test endpoint | Kamome original code | `User/wayland/wayland_test.c`; small application server/client |

Archives, manifests, original notices, and license copies are under
`ThirdParty/wayland/`. The two additional source archives total 1,633,448 bytes.
The build does not download dependencies and does not modify upstream C or XML.
The hand-written configuration header selects declarations available in the
target musl sysroot, as upstream's compile-time feature checks would; it does
not make missing kernel operations succeed.

The build host needs a C compiler, make, Python, pkg-config, and Expat development
headers/library. The target build uses the existing Clang/LLD and LLVM archive
tools. Expat is used only by the host scanner and is not linked into the guest.
Host Expat versions newer than the pinned Wayland scanner may produce harmless
deprecation diagnostics about line/column-number helper names.

## Relation to the Wayland wire protocol

The upstream protocol specifies UNIX domain stream transport and out-of-band
file descriptor arguments in `msg_control`. It requires descriptor order to
match the messages and their fd arguments; descriptors may accompany any stream
byte and need not arrive at an application message boundary. Kamome's socket
implementation supplies this stream and open-description ownership behavior;
upstream libwayland handles message framing and dispatch.

This is why working `write`/`read` calls alone were insufficient. The port also
needs ancillary fd transfer, close-on-exec behavior, shared file mappings,
monotonic timers, poll/epoll, credentials, and compatible libc/thread primitives.
The regression uses the actual libraries together rather than infer compatibility
from a syscall-name checklist.

Growing a live `wl_shm_pool` also needs the server's real `mremap` path when
upstream libwayland was built with `MREMAP_MAYMOVE`. Kamome implements this for
a complete contiguous shared memfd or ordinary-file mapping, preserving its
backing object after the received fd closes. Growth can stay in place or move
around an occupied adjacent range; shrinking unmaps the removed tail.
Private, anonymous and device remapping, fixed destinations, retained-source
remapping and zero-old-length duplication remain unsupported. The actual mmap
gate covers forced movement and alias/fork/lifetime behavior; this bounded
support does not establish general Linux mremap compatibility. See
[MMU.md](MMU.md) for the exact scope.

Primary references:

- [Wayland protocol wire format](https://wayland.pages.freedesktop.org/wayland.freedesktop.org/docs/book/Protocol.html)
- [Wayland official release list](https://wayland.freedesktop.org/releases.html)
- [Wayland 1.24.0 source](https://gitlab.freedesktop.org/wayland/wayland/-/tree/1.24.0)
- [libffi 3.4.6 release](https://github.com/libffi/libffi/releases/tag/v3.4.6)

## Remaining compositor and desktop gates

A successful core/SHM integration test is a narrower result than running an
upstream compositor. Source inspection of **Weston 14.0.2** identifies concrete
additional integration requirements. This version is an inspected compatibility target, not a claim
to be the newest Weston release.

| Gate | Evidence and implication |
|---|---|
| Shared-library/module loading | Dynamic musl, `dlopen`/`dlsym`, constructors, dynamic TLS and file MAP_FIXED now pass the actual dynamic gate. Weston loads its backend through these mechanisms, but its particular modules and dependency closure still need execution coverage. |
| Signal event sources | `frontend/main.c` requires `wl_event_loop_add_signal` for SIGTERM, SIGUSR2, and SIGCHLD. Upstream Wayland implements those with signalfd. Ordinary sigaction support alone does not satisfy that path. |
| Socket lock lifetime | Upstream `wl_display_add_socket` takes a nonblocking exclusive flock on a lock file. The inherited socketpair test does not exercise pathname-display locking. |
| Target libraries and protocols | The stock build requests Pixman, xkbcommon, libinput, libevdev, libdrm, Cairo, libpng, and generated extension protocols in addition to Wayland. Selecting the headless backend does not remove every build dependency. |
| Rendering and output | This protocol fixture checks SHM pixels without rendering. Separate Qt LinuxFB and Qt Wayland Compositor gates prove actual virtio-gpu scanout, client pixels and evdev input. Weston still needs its own renderer/backend acceptance; no DRM/KMS or GPU acceleration is implemented. |
| Application compatibility | xdg-shell, input seats, clipboard, window management, and the broader runtime behaviors used by real clients still need integration coverage. |

Upstream Weston documents the headless backend as running without physical input
or output and Pixman as a CPU renderer. This makes headless Pixman a useful next
integration target before DRM/KMS hardware support. The implemented display/input
foundation and tested dynamic runtime reduce the prerequisites, while compositor
signaling, locking, protocol, dependency and session behavior still need direct tests.

References for those gates:

- [Weston backend and renderer documentation](https://wayland.pages.freedesktop.org/weston/toc/running-weston.html)
- [Weston 14.0.2 source](https://gitlab.freedesktop.org/wayland/weston/-/tree/14.0.2)
- [Weston 14.0.2 build dependencies, upstream source mirror](https://chromium.googlesource.com/external/anongit.freedesktop.org/git/wayland/weston/+/refs/tags/upstream/14.0.2/meson.build)

Systemd and Docker are separate compatibility targets. A working Wayland protocol
transport supplies no cgroup, namespace, network, mount, or container isolation
implementation by itself.
