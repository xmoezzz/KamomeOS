# Testing Kamome 0.5

The release gate requires 44 suites: 37 QEMU suites, six native Swift
suites, and one release-tool integrity suite. The QEMU suites boot the
freestanding AArch64 kernel and interact with its PL011 UART. BusyBox ash, Rust
Yash, musl pthreads, PID 1, the upstream Wayland libraries, Go programs, and the
official Docker/containerd/runc executables, dynamically linked Qt programs,
D-Bus, KWin and Plasma execute at EL0; their SVC
instructions enter the Swift kernel. Python supplies serial input and checks
observations. The gate catalog is defined in
[`scripts/verify_release.py`](../scripts/verify_release.py).

This document describes the checks. **The authoritative result for a delivered
image is a current, validated `build/release-results.json`**, together with the
result files and UART transcripts it identifies. A test described here is not
automatically a passing result. The hardened bounded Docker run identified in
[DOCKER.md](DOCKER.md) passes all eleven phases and the complete no-fault UART
check. That development result does not replace the full release record: the
packager requires every current gate to pass on the matching image and inputs,
including the separate normal PID 1/embedded-script route.
Do not reuse results from an earlier kernel or infer success from a component
build.
The Kamome rename changes executable and source identities. Historical records
retain their original contents; the renamed kernel and user programs must be
rebuilt and verified before a Kamome release can use a passing report.

## Release evidence

The verifier records the kernel SHA-256 and size, UTC start/end times, each
gate's exact command, elapsed time and exit status, and source hashes for Arch,
Sources, User, scripts, Tests, ThirdParty, docs, the Makefile and README. It also
hashes the build receipt, embedded ELF/assets, manifests and all test evidence.
The verifier reads actual symbol-delimited bytes from the kernel ELF and
compares every embedded payload with its current `.incbin` source. A changed
fixture or script cannot be treated as embedded merely because it exists in
the build directory.

`build/build-receipt.json` records the compiled Swift source hashes, compilation
inputs, link-object hashes at recording, exact kernel identity and embedded
payload identities. Before any gate runs, that receipt must agree with the
current sources and kernel. A receipt records a build; it does not report test
success. The final schema-3 release report requires every gate to pass, all
expected evidence to exist, and both `inputs_unchanged` and
`build_inputs_unchanged` to be true. Missing, blocked, interrupted or timed-out
gates fail acceptance. Exact native assertion counts and resource baselines
belong to the corresponding results and UART records.

| Evidence | Meaning |
| --- | --- |
| `build/build-receipt.json` | Recorded compilation inputs and kernel/payload identity; not a test pass |
| `build/release-results.json` | Overall outcome and identity of the tested kernel; per-suite exit status and command |
| `build/*-results.txt` | Runner output, failures, native assertion totals and final success markers |
| `build/*-uart.log` | Complete guest serial observations for each QEMU suite, including failed runs |
| `build/docker-release-report.json` | Full Engine/import/container/isolation/exit-status/lifecycle acceptance for the same kernel |
| `build/upstream/manifest.json` | Embedded upstream user ELF identities |
| `build/wayland/manifest.json` | Upstream Wayland integration ELF and source/build identity |
| `build/go/manifest.json`, `build/docker/images-manifest.json` | Exact additional runtime executables and guest assets |
| `build/desktop/runtime.kar`, `build/desktop/archive-manifest.json` | Actual immutable desktop archive and every installed record's source, kind, mode, size and hash |
| `build/compositor/manifest.json`, `build/kwayland/manifest.json` | Actual native Wayland bridge and source-rebuilt KWayland components |
| `build/dbus-release-report.json` | Real session-bus identity, authentication, method and teardown checks |
| `build/*-screen.ppm`, `build/*-input-screen.ppm` | Raw 1024×768 GPU scanout read through QMP during the specified guest run |
| `build/BUILD_INFO.json` | Packaged build inputs and release metadata, when produced for the distribution |
| `build/checksums.sha256`, `build/source-checksums.sha256` | Packaged binary/evidence and source/documentation checksums, when produced for the distribution |

The build profile uses Embedded Swift 6.2.1, static musl 1.2.5, BusyBox 1.38.0,
Yash-rs 3.7.0 with Rust 1.100.0, Wayland 1.24.0, libffi 3.4.6 and Go 1.27.4.
The Docker profile pins Docker 29.10.1, containerd 2.4.2 and runc 1.5.3. The
development host is Linux x86-64 with QEMU 10.0.13. Compiler versions, immutable source
archives and license details are documented in [THIRD_PARTY.md](THIRD_PARTY.md)
and [USERLAND.md](USERLAND.md).

## Build, then verify

From the project directory, with the required compilers, pinned Docker archive
and host build dependencies already prepared:

```sh
DOCKER_OFFLINE=1 KAMOME_DOCKER_COMPONENTS=all make build
CLANG=/absolute/path/to/clang make kde-build
make verify-release
make package
```

Normal `scripts/build.sh` builds record their inputs before compilation and
finish the receipt only after linking and embedded-payload checks. If sources
change during compilation, the receipt is rejected. For a manual build that
actually compiled an immutable copy of `Sources`, the corresponding explicit
recording command is:

```sh
python3 scripts/record_build.py --source-snapshot build/integrated-sources
```

Use that command only with the source directory actually passed to the compiler
for the newly linked image. It requires byte-identical current Swift sources,
checks link-input freshness, and compares the actual embedded payloads. It
cannot turn uncompiled edits or an older kernel into a current build.

The verifier does **not** rebuild. It uses the existing `build/kernel.elf`,
captures every result under `build/`, and returns nonzero on a missing receipt,
failed gate or input change. `--jobs` accepts 1–4 independent host processes; it does not make
the guest multiprocessor. Set `QEMU` and `SWIFTC` in the environment, or pass
`--qemu /absolute/path/to/qemu-system-aarch64` and
`--swiftc /absolute/path/to/swiftc` to choose the tools.

The equivalent configurable invocation is
`python3 scripts/verify_release.py --jobs 3`. After a successful gate,
`make package` calls `scripts/package_release.py` to create `../Kamome-0.5.zip`.
It refuses missing/failed gates or changed kernel/source/test inputs, generates
BUILD_INFO and source/artifact checksum lists, and checks the resulting ZIP's
CRC and every packaged source, build artifact and evidence hash. To select another destination, use
`python3 scripts/package_release.py --output /path/to/Kamome-0.5.zip`.
Compiler binaries, expanded build trees and Cargo caches are not packaged.
`python3 scripts/verify_release.py --list` prints all required commands without
running a gate or modifying evidence. There is no `--allow-blocked` option in
the release command catalog and no failed-gate bypass in the packager.

For a resumable development snapshot, `make checkpoint` calls the separate
`scripts/package_checkpoint.py`. Its archive is explicitly marked as a
development checkpoint, preserves the available evidence and source identities,
and does not claim verified release. It retains each original Docker report and
its kernel identity, including positive and failed phases, without converting
checkpoint creation into a fresh container acceptance test. It does not replace
`make verify-release` and does not write a successful release report.
`make checkpoint-tools-test` separately checks checkpoint provenance and input
stability using temporary fixtures; it does not package the workspace and is
not a substitute for any required release gate.

For individual development runs:

```sh
make test
make stress
make posix-test
make posix-stress
make shell-test
make shell-stress
make signal-test
make pthread-test
make rust-shell-test
make ipc-test
make init-test
make mmap-test
make wayland-test
make linux-memory-test
make process-control-test
make netlink-test
make namespace-test
make filesystem-test
make device-test
make nsfs-test
make proc-tasks-test
make mqueue-test
make exec-test
make seqpacket-test
make devpts-test
make go-test
make docker-test
make docker-init-test
make dynamic-test
make graphics-test
make dbus-test
make desktop-test
make compositor-test
make kwin-test
make cache-test
make boot-archive-test
make vfs-test
make heap-test
make entropy-test
make cgroup-test
make namespace-core-test
make proc-core-test
make release-tools-test
```

`make test-all` includes the required suites, including both Docker execution
routes and the independently tested desktop layers. The current command
catalog from `scripts/verify_release.py --list` is authoritative.
With ordinary nonparallel make it runs them in the Makefile's listed order. Individual
targets also use the existing image and save their specified UART logs; use the
release verifier when a single aggregate result and captured runner output are
required. The Python runners accept `--qemu`, `--timeout` and `--log`, and use
only the Python standard library. The repeated resource tests additionally
accept `--cycles`.

The serial-only QEMU tests use this machine profile:

```text
-machine virt,secure=off,virtualization=off,gic-version=2
-cpu cortex-a53 -m 2048M -smp 1
-display none -monitor none -serial stdio -nic none
-global virtio-mmio.force-legacy=false -device virtio-rng-device
-kernel build/kernel.elf
```

Desktop tests use 3072 MiB RAM, the same single CPU and interrupt controller,
virtio-gpu, separate virtio keyboard and mouse devices, and the verified
archive loaded at physical `0xc0000000`. QMP uses named FIFOs to read actual
scanout and inject actual emulated input. Native Qt/KWin programs still run
inside the Swift-kernel guest. The host does not supply their windows or
service responses. Detailed device/module setup is in [DESKTOP.md](DESKTOP.md).

The kernel's configured heap is 256 MiB and its physical-page pool is 1024 MiB
(262,144 pages of 4 KiB), as defined in
[`Arch/aarch64/linker.ld`](../Arch/aarch64/linker.ld). The ELF entry is `0x40200000`; the preceding 2 MiB gap
accommodates QEMU's DTB placement. Tests for ash, Yash and init use normal PID 1
startup and the `/ # ` prompt. Kernel, POSIX, signals, pthread, IPC, mmap and
Wayland tests add `-append kamome.rescue=1`, using `kamome> ` for diagnostics
and exact resource accounting.

The serial harness saves output on failures, rejects unexpected kernel panics
and exceptions, and terminates only its own emulator. Test markers are checked
as observed output lines; merely echoing the command text is insufficient.
The suites require the tested program's expected exit status and successful
PSCI poweroff. Deliberate user faults in the fault/isolation suites are checked
against their expected signal/status and do not count as successful kernel faults.

## Core QEMU gates

The table uses the release verifier's artifact names. Every UART path is
`build/<name>-uart.log`; captured runner output is `build/<name>-results.txt`.

| Gate name | Make target / runner | Run profile and main coverage |
| --- | --- | --- |
| `test` | `make test` / `test_qemu.py` | Rescue kernel selftests, input/RAMFS, preemption, join, mutexes, reboot and shutdown |
| `stress` | `make stress` / `test_qemu.py --stress` | Kernel capacity, repeated task/file reuse and resource recovery |
| `posix` | `make posix-test` / `test_posix.py` | ELF/process ABI, files, pipes, private memory, user-pointer and hardware-fault isolation |
| `posix-stress` | `make posix-stress` / `test_posix.py --stress` | Repeated POSIX/MMU workloads and fault/OOM recovery |
| `shell` | `make shell-test` / `test_shell.py` | Real musl and BusyBox ash, commands, editing, scripts and job control |
| `shell-stress` | `make shell-stress` / `test_shell.py --stress` | Four rounds of process reuse within the same full shell regression |
| `signal` | `make signal-test` / `test_signals.py` | Two cycles of signal ABI, mask/frame/stack semantics and exact recovery |
| `pthread` | `make pthread-test` / `test_pthreads.py` | Three cycles of real musl threading, shared state, signals and thread-group lifetime |
| `ipc` | `make ipc-test` / `test_ipc.py` | Two cycles of UNIX streams, SCM_RIGHTS, eventfd, epoll and cyclic reference recovery |
| `rust-shell` | `make rust-shell-test` / `test_rust_shell.py` | Unmodified upstream Rust Yash, language, I/O, signals and interactive jobs |
| `init` | `make init-test` / `test_init.py` | PID 1 supervision, reload, restart/escalation, orphan reaping, entropy, masked waits and timerfd |
| `mmap` | `make mmap-test` / `test_mmap.py` | Two cycles of memfd/shared mappings, seals, hardware faults, futex aliases and physical OOM; the release command also loads the real archive to check EL0 isolation at both archive-window endpoints |
| `wayland` | `make wayland-test` / `test_wayland.py` | Two cycles of actual upstream client/server libraries, timers and live shared pixel buffers |
| `linux-memory` | `make linux-memory-test` / `test_linux_memory.py` | Two cycles of low-address ELF, sparse anonymous reservations, page faults, fixed mappings, regular-file coherence and credentials/capabilities |
| `process-control` | `make process-control-test` / `test_process_control.py` | Two cycles of parent-death signals, creating-thread lifetime, subreaper adoption and actual proc OOM-parameter writes |
| `netlink` | `make netlink-test` / `test_netlink.py` | Two cycles of real route-netlink requests/replies, validation, bounded queues and epoll wait/edge/one-shot/OFD lifetime |
| `namespaces` | `make namespace-test` / `test_namespace_guest.py` | Two cycles of PID/UTS/mount namespaces, runc-style clone stacks/parent selection, local IDs, reaping and namespace-init death |
| `filesystem` | `make filesystem-test` / `test_filesystem.py` | Two cycles each in the normal and real-archive desktop profiles: filesystem contexts, shared descriptors, bind flags, symlinks, O_PATH, fd 63/255, four-word blocking pselect and atomic EMFILE recovery |
| `devices` | `make device-test` / `test_devices.py` | Two cycles of device nodes, real drivers/entropy, FIFO rendezvous/cancellation and capability/devices-controller enforcement |
| `nsfs` | `make nsfs-test` / `test_nsfs.py` | Two cycles of real namespace handles, type/identity checks, SCM_RIGHTS/bind lifetime and setns semantics |
| `proc-tasks` | `make proc-tasks-test` / `test_proc_tasks.py` | Two cycles of actual /proc/PID/task/TID traversal, root TGID enumeration, directory cookies/dup/rewind, zombie/reap visibility, retained namespace handles and mounted-proc PID isolation |
| `mqueue` | `make mqueue-test` / `test_mqueues.py` | Two cycles of priority queues, blocking/timeouts/signals, notification, IPC isolation and retained queue lifetime |
| `exec` | `make exec-test` / `test_exec.py` | Two cycles of executable-inode pins, dirfd/O_PATH/execveat, proc-exe, demand-zero BSS/fork and actual sealed-memfd ELF execution |
| `seqpacket` | `make seqpacket-test` / `test_seqpacket.py` | Two cycles of UNIX sequenced-packet records, runc peek/truncation, backpressure and ancillary-descriptor ownership |
| `devpts` | `make devpts-test` / `test_devpts.py` | Two cycles of independent devpts instances, real PTY I/O, terminal discipline, epoll, hangups and mount/descriptor lifetime |
| `go` | `make go-test` / `test_go.py --mode all` | Two cycles of the pinned runtime: GC, OS threads, timers/signals, files, child processes, HTTP over UNIX and IPv4 loopback, proc metadata and flock |
| `docker` | `make docker-test` / `test_docker.py --phase container` | Official binaries, live Engine, offline import, isolated PID 1, exit 37, detached service, exec/logs/stop/start/second exec/force-remove |
| `docker-init` | `make docker-init-test` / `test_docker_init.py` | Normal PID 1 and BusyBox shell execute the actual embedded Docker start/smoke assets, with complete UART fault checking |

## Upstream shells and real musl

The ash suite first runs `/bin/libc-test`, a statically linked musl program. It
checks PHDR/PAGESZ auxiliary values, initialized thread-local data, errno,
allocation/reallocation, floating-point formatting, FILE streams, directory
streams, fork TLS isolation and signal wrappers. Terminal probes verify that a
child's `TIOCNOTTY` does not detach the parent and that a background `TCSETS`
request stops with SIGTTOU before succeeding after foreground transfer.

The normal and stress ash runs cover:

- Cursor editing, history recall and Ctrl-C cancellation of incomplete input.
- Quotes, variables, functions, loops, case, arithmetic, subshell isolation,
  exported environment and child exit status.
- External pipelines, append/overwrite redirection, command substitution,
  globbing, quoted here-documents and filesystem applets.
- `#!/bin/sh` with spaced arguments, `#!/bin/false` interpreter selection and
  `#!/bin/sh -e` optional-argument behavior.
- The real `read` builtin, signal traps and successful background wait.
- UART Ctrl-Z, `jobs`, `bg`, `fg`, Ctrl-C and status 130 while the shell survives.
- Repeated `sh -c true` executions and direct BusyBox `poweroff -f`.

Yash has a separate suite because its Rust runtime, temporary files and event
loop exercise different kernel paths. The suite checks `/bin/yash3` and its
`/bin/yash` alias/version, language constructs, subshell/status behavior,
external pipelines, command substitution, redirection, globbing, here-documents,
USR1 traps, background waits and repeated child reuse. It enters interactive
Yash, performs real stop/resume/foreground/interrupt job control, then exits to
the still-running ash console.

The kernel now implements `getrusage` and `wait4` resource output; that does not
extend the Yash suite beyond the operations it actually checks. No complete
shell or resource-accounting conformance claim follows from this regression.
The fixed BusyBox build timestamp is a reproducibility input, not a date claim
for the current test run.

## User pthreads and process-directed signals

`/bin/pthread-test` is compiled with the unmodified musl implementation and
`-pthread`. Each cycle creates 40 simultaneous workers and performs 96 detached
thread creation/reclamation iterations, in addition to targeted lifecycle
tests. Coverage includes:

- Independent TID/TGID observations, TLS/errno, key destructors, once and barriers.
- Contended mutexes, recursive/error-checking variants, condition signal and
  broadcast with futex requeue, timed waits, rwlocks and unnamed semaphores.
- Explicit rejection of unsupported PI futex operations without word changes,
  and unmodified musl reporting `ENOTSUP` on repeated priority-inheritance
  attribute probes. The unchanged attributes must still create working ordinary
  and recursive mutexes with real thread contention; unknown futex commands
  remain `ENOSYS`.
- Shared descriptors, cwd, umask and signal dispositions; inherited and
  per-thread masks; process-pending signal delivery and `tgkill` targeting.
- Deferred cancellation at blocked `sem_wait`, with cleanup and key destructors.
- Two masked pselect waiters receiving one process-directed signal: exactly one
  handler/EINTR, the other waiter timing out, both original masks restored and
  subsequent masked waits working. This guards the signal-recipient claim path.
- Fork/exec from a worker, leader exit while workers survive, `exit_group`, fatal
  group termination and invalid clone argument rollback.

The runner requires every cycle to return to the exact pre-run physical-page
and kernel-heap baseline with no live, stopped or zombie user tasks. This is
resource-lifetime evidence, not a complete pthread conformance suite. PI locking,
robust owner-death recovery and arbitrary asynchronous cancellation remain
outside the supported/tested scope; see [THREADS.md](THREADS.md).

## Signal frames and wait masks

The independent `User/signal_test.c` ELF and assembly probe test SA_SIGINFO,
libc-provided/fallback restorers, masks/pending delivery, atomic sigsuspend,
SA_NODEFER nesting, alternate stacks, SA_RESETHAND and real-time FIFO values.
All GPRs x0–x30, all 128 bits of q0–q31, FPCR and FPSR must survive a deliberately
clobbering handler. Fault tests inspect siginfo addresses and editable ucontext
PCs; forged privilege state and corrupt FP records must kill only the child.

Blocking read covers EINTR/SA_RESTART; sleep checks remaining time. Tests also
exercise ppoll readiness, timeout, errors, temporary masks and saved-mask
restoration; SIGCHLD/stop/continue wait events; automatic reaping; and fork/exec
inheritance. The init program adds zero-time pselect, ppoll and epoll_pwait
regressions with an already-pending signal, requiring EINTR, handler delivery and
the original mask after return. The pthread gate adds the shared-signal race
above. Full signal-suite cycles require exact heap/page/process recovery.

## UNIX IPC, ancillary descriptors and readiness

The real `/bin/ipc-test` exercises UNIX stream pressure and shutdown; pathname
and abstract addresses; listen/connect/accept4; SO_PEERCRED; descriptor flags;
and blocking communication between independent processes. SCM_RIGHTS checks
track actual open-file descriptions, shared offsets and ordering, sender close,
peek, truncation, CLOEXEC and invalid ancillary/user-buffer arguments.

Eventfd tests cover 64-bit counters and semaphore behavior. Epoll checks level
and edge readiness, ONESHOT/rearming, timeout and fd/OFD reuse. Cyclic queued
descriptor graphs must be collected without releasing reachable objects.
Each full cycle checks exact physical-page, kernel-heap and process recovery.
These are AF_UNIX tests; no Internet socket or network device is involved.
The supported limits and deliberate exclusions are in [IPC.md](IPC.md).

## PID 1, service lifecycle, entropy and timers

The init gate uses ordinary boot. It verifies the actual PID 1 control socket,
successful oneshot dependency ordering, service startup and child adoption.
An orphan process must observe parent PID 1 and subsequently disappear after
being reaped. A supervised service is killed, then must return with a different
PID and incremented start count. Explicit stop/start and invalid dependency
cycles are checked without losing the live service table.

Three lifecycle regressions specifically cover management requests:

1. Restarting a running `once` service preserves restart intent across reaping
   and launches a new PID.
2. Stopping a service whose child survives SIGTERM escalates to SIGKILL for the
   service group, including that child, before reporting the service stopped.
3. Restarting the interactive console succeeds despite ash ignoring SIGTERM;
   its PID/start count change after escalation. Normal shell logout also
   releases the controlling terminal and produces a new working console.

The suite finishes with PID 1 controlled shutdown. It also invokes real musl
programs to check getrandom through virtio-rng (distinct data, zero-length and
invalid flags), masked readiness waits, and timerfd. Timer tests cover relative
and absolute deadlines, periodic accumulated expiration counts, epoll readiness,
gettime, disarm/rearm, validation without corrupting the active timer, shared
dup/fork lifetime and blocking reads. Clocks expose millisecond resolution.
The entropy test checks device integration; it is not a statistical or
cryptographic certification of the host's entropy source.

## Shared memory, sealing and physical faults

`/bin/mmap-test` exercises memfd-backed and anonymous shared mappings. The
checks distinguish shared bytes from eager private copies and include
cross-process mappings after SCM_RIGHTS transfer, partial unmap and backing
object lifetime after all descriptors close.

Shrinking a memfd invalidates mappings in every affected address space. Access
to a full page beyond EOF must deliver SIGBUS with the expected siginfo/fault
address. Regrowth must expose zeroed storage and coherent aliases. Protection
checks distinguish read-only/PROT_NONE faults from file EOF faults. All five
implemented seal bits are checked, including future-write behavior for
existing versus new mappings and private-copy behavior.

Shared futex aliases must rendezvous on the backing location; FUTEX_PRIVATE
waiters remain separated by virtual address and address space. Deliberate
physical-page exhaustion covers mmap, memfd growth and fork rollback, followed
by successful allocation reuse. Unsupported flags, offsets and sizes must fail
explicitly. Each cycle restores exact page, heap and process baselines.

The separate `linux-memory` gate covers sparse anonymous reservations and real
demand faults, a two-GiB virtual reservation without allocating every page,
MAP_FIXED replacement, protections, discard and sparse fork. Its ordinary-file
tests check shared/private mappings against read/pwrite/msync, truncate-induced
SIGBUS, coherent aliases and inode lifetime. The `exec` gate additionally
executes a real ELF from a sealed page-backed memfd. Its 32 MiB BSS array must
initially have zero resident pages; three separated first accesses materialize
exactly three pages. A child inherits those pages and untouched reservations,
touches one additional page, and changes private data without affecting its
parent. The same exec gate fragments entropy before actual vfork/exec and
requires a readable complete `AT_RANDOM` block. Each cycle checks exact
page/heap/task recovery. Private fork data is copied;
these tests do not establish copy-on-write, swap or every
Linux mapping flag. Current behavior is implemented in
[`VirtualMemory.swift`](../Sources/VirtualMemory.swift),
[`MemoryFiles.swift`](../Sources/MemoryFiles.swift) and
[`ExecutableFiles.swift`](../Sources/ExecutableFiles.swift).

## Actual upstream Wayland libraries

The full Wayland gate links the unmodified 1.24.0 client/server libraries and
libffi 3.4.6 into a real static musl AArch64 program. A server and forked client
run in separate EL0 address spaces, using generated upstream protocol bindings,
object maps, marshaling and dispatch. The upstream event-loop timer must fire
through timerfd/epoll after its monotonic deadline.

The client creates and maps a memfd, adds F_SEAL_SHRINK and passes it using the
actual `wl_shm_create_pool`/SCM_RIGHTS path. It creates a buffer, attaches and
commits it to the test surface. The server verifies the pixel format, geometry
and bytes, writes an acknowledgement into the same mapping and sends the real
frame and buffer-release events. The client must observe the server's write.
Closing the original and received descriptors must not invalidate the mappings.
Teardown must reclaim every process, physical page and kernel allocation.

The release gate runs this **full SHM path** twice. The optional `--core-only`
mode skips shared pixels and is a bring-up diagnostic, not an equivalent gate.
The server is a small integration endpoint; this test does not display a window
or run Weston, wlroots, a desktop compositor or arbitrary Wayland clients.
Port/build details and remaining desktop requirements are in
[WAYLAND.md](WAYLAND.md).

## Dynamic runtime and real desktop gates

The dynamic gate executes the real musl interpreter, dependent shared
libraries, constructors, dynamic TLS, `dlopen`/`dlsym`, threads and fork/exec.
It also checks immutable private library aliases, real write-permission
detachment and fork hardware isolation. Repeated runs must recover the exact
page, heap and process baseline.

The graphics gate checks every pixel of the 1024×768 scanout against guest
framebuffer writes, actual virtio/evdev keyboard and pointer events, poll/epoll,
independent opens, shared dup cursors, exclusive grabs and final-close release.
The Qt gate then requires a real Widgets window, keyboard text `kamome`, a
mouse button click, application status 0 and normal PID 1 shutdown.

The compositor gate runs that application through the real Qt Wayland
Compositor software bridge. The separate KWin gate adds upstream KWin 6.3.6,
a private D-Bus daemon, Breeze decoration and the rebuilt KWayland library.
It locates controls from their actual GPU image, so server-side decoration
offsets cannot be mistaken for client-global coordinates. Normal press and
release must produce the click; no additional pointer motion is inserted to
flush a missing protocol frame.

Both Wayland sessions retain real PID files and wait statuses. The harness
checks that the recorded client and server PIDs really disappear, that each
required wait status and the wrapper status are 0, and that PID 1 subsequently
powers off. Their complete raw UART is scanned after teardown. Structured
kernel faults interleaved with shell echo must also be detected. Actual GPU
screenshots and their hashes are mandatory evidence.

The D-Bus gate separately exercises upstream 1.16.2, real Unix credentials,
EXTERNAL authentication, rejected forged/anonymous identities, successful
methods and errors, restart with a new bus identity, and cleanup. Negative
boot-archive tests reject invalid boundaries, paths and records before an
invalid archive can be installed. The release verifier checks every actual
archive record against the current component outputs and selected upstream
file provenance.

The cache gate runs the actual KF6 CoreAddons `KSharedDataCache` implementation
twice in each of its file-backed and anonymous-fallback modes. Its 16,875,624-byte
cache exceeds the former 16 MiB shared-anonymous limit. Real insert/find and
cross-mapping visibility are required; the file case also reopens the cache
after its last mapping closes, and the anonymous case confirms independent
contents in two fallback caches. A third mode requires the real Qt 6.8.3
`systemTimeZoneId()` and `systemTimeZone()` to identify the default `Etc/UTC`
configuration with `TZ` unset. The KDE archive supplies the exact symlink
`/etc/localtime -> /usr/share/zoneinfo/Etc/UTC` to its original pinned tzdata.
Current local time, conversion to the system zone, and epoch conversions using
both the system-zone object and local-time API must be valid, preserve their
timestamps and have zero UTC offsets. The probe never sets `TZ` to manufacture
this result; the runtime continues to allow user environment overrides.
The same mode loads the actual ICU 76.1 timezone resources and requires the
English names `Tokyo` and `Japan Standard Time` for `Asia/Tokyo`. It checks the
ICU factory status before using the returned object, so a missing data archive
produces a test failure rather than an unchecked dereference. A fourth mode
uses upstream libpulse 17.0 to create and release a
real mainloop and client context, inspect its memory-pool tile and dispatch one
deferred event while remaining unconnected. The library's own diagnostics must
show its 64 MiB shared-pool allocation rejected by the memfd bound and its
successful private-pool fallback. Creating that pool also exercises the real
ordinary-mutex fallback after the unsupported PI capability probe. Each of the
eight runs must return status 0, restore the exact page/heap/process baseline and
leave the complete UART free of unexpected faults or OOM. This mode does not
connect to or start an audio server. These checks exercise upstream runtime
paths used by Plasma; the live desktop session has a separate gate.
The release validator requires the Qt system-zone result and original ICU
answer inside each timezone invocation's own begin/exit records. Missing or
duplicated results, nonzero offsets, invalid dates, an environment override,
and evidence borrowed from the other cycle are rejected. These additions keep
the cache gate at four modes and eight actual process runs.

The memory-isolation gate additionally rejects user mappings and direct EL0
reads at both ends of the new privileged RAM slot. Its release invocation loads
the real desktop archive and repeats these checks at `0xc0000000` and
`0xfffff000`. Expected hardware-fault PIDs and addresses must match the probes;
other faults remain failures. Native page-table tests independently cover both
boot profiles, privileged read/write/execute permissions, root ownership,
fork/destruction accounting and FDT memory-range validation.

The same real EL0 fixture reads `CTR_EL0`, executes `DC CVAU` and `IC IVAU`
with their required barriers, and executes generated code after RW-to-RX
transitions. Rewriting the code must change its actual return value from 37 to
73. A child attempting to read `SCTLR_EL1` must still receive SIGILL. This
checks the user cache-maintenance interface required by Qt without granting
access to privileged control registers or accepting writable executable pages.

Plasma is a separate mandatory `Tests/test_plasma.py` gate. It requires real
D-Bus owner PIDs and executable links, upstream versions, actual desktop and
panel objects, KWin window geometry, nonblank GPU output, and a launcher
visibly opened by mouse and closed with Escape. The readiness deadline remains
180 seconds. Normal wrapper teardown must restore the complete pre-session
PID set; activated ActivityManager and KDED services must complete their
real D-Bus quit and disappear, without inventing non-child wait statuses.
Desktop-region readiness and bounded popup changes exclude late wallpaper
loading; actual desktop KIO worker errors also reject the run. PID 1 must then
power off and the complete final UART must be free of unexpected faults.
A KWin or Qt pass cannot satisfy this gate. The verifier pins
`plasma-results.txt`, `plasma-uart.log`, `plasma-release-report.json` and
the desktop/menu/closed screenshots under `build/`. Each file and both the
kernel and runtime archive must match the release record. The bounded
scope is described in [DESKTOP.md](DESKTOP.md).

## Earlier POSIX/MMU and kernel regressions

The POSIX suites retain ELF argv/envp/auxv setup, same-PID exec, failed-exec
rollback, CLOEXEC, fork private-memory isolation, cwd inheritance and shared
descriptor offsets. Filesystem, stat ABI, chmod/umask, positional I/O,
pipe blocking/EOF/nonblocking behavior, PIPE_BUF vector atomicity and poll
checks continue to run alongside the newer subsystem tests.

Hardware probes attempt EL0 privileged/unmapped reads, RX writes and NX
execution. Syscall-buffer checks cover kernel addresses, unmapped memory and
inaccessible cross-page buffers. Private allocation OOM must preserve earlier
contents, unwind partial allocations and zero newly reused pages. The runners
measure their baseline on the current boot rather than embedding an old
version's page totals.

Kernel tests use real EL1 Swift threads. Two no-yield CPU-bound workers must
accumulate work and timer preemptions while the console remains responsive;
there is no host-speed threshold substituting for observed preemption. Register
probes cover saved GPR/SIMD/FP state across IRQs. Join tests cover live and
already-finished targets, one-time status consumption, cancellation and exact
heap recovery. Contended mutex workers must produce the expected counter.

The rescue RAMFS/input regression retains empty/maximum/oversized files, atomic
replacement rejection, full directories, create/delete reuse, backspace, CRLF,
Ctrl-C cancellation, overlong-input rejection, reboot and poweroff. This small
diagnostic RAMFS is separate from the normal POSIX root filesystem.

## Native Swift gates

`Tests/host_vfs/run.sh` compiles the production VFS, TTY, UNIX sockets, event
queue, timerfd, memory-file, virtual-memory, credentials, namespaces, proc/nsfs,
mounts, device/FIFO, message-queue, executable-pin and devpts code with host
architecture shims. It checks wire layouts, names/inodes/OFD ownership,
allocation rollback, resource limits, real queue/readiness semantics,
socket/ancillary cycles, epoll lifetime, filesystem and namespace isolation,
lazy detach, retained executable/queue/PTY objects and exact resource recovery.
Deterministic allocation failure injection helps reach cleanup paths that are
awkward to arrange through UART.
The native result is `build/vfs-host-results.txt`; its emitted assertion count
and persistent host metadata size describe that exact run.

`Tests/host_heap/run.sh` compiles the production allocator against a separate
16 MiB test arena. That arena size is a test fixture, not the kernel's 256 MiB
heap configuration. The regression covers fragmented first-fit selection,
neighboring live data, selftest correctness and complete coalescing. Its result
is `build/heap-host-results.txt`.

Three additional suites exercise the production devices-controller core,
namespace core and proc formatter: `Tests/host_cgroups/run.sh`,
`Tests/test_namespaces.py` and `Tests/test_procfiles.py`. Their results are
`build/cgroups-host-results.txt`, `build/namespaces-host-results.txt` and
`build/procfiles-host-results.txt`.

`Tests/host_entropy/run.sh` compiles the production `Entropy.swift` driver against
a controlled virtio MMIO/DMA transport. It completes requests in short 3+5+0+8
byte pieces, checks EAGAIN and an unchanged caller buffer until all 16 exec
bytes exist, verifies scratch wiping, interleaves normal entropy reads, and
wraps the actual used ring. Its result is `build/entropy-host-results.txt`.
All six suites compile native Swift test programs; their exact counts are
captured from the actual output.

The native harnesses isolate their build/test outputs. They do not emulate AArch64 translation hardware,
exception entry, scheduler preemption or IRQ-mask restoration. A native pass
therefore complements the QEMU gate and cannot replace it.

The separate integrity gate, `Tests/test_release_tools.py`, tests the release tools
themselves. It checks rejection of partial Docker results, missing lifecycle
phases, missing/malformed kernel-event scans, runtime-helper faults even after a
clean preliminary report, blocked exit codes, weaker command profiles, stale
compilation receipts, changed embedded bytes and escaping evidence paths. Its small ELF and report
fixtures exist only in temporary test data; they are never written as actual
guest or release evidence.

## Complete Docker acceptance

The required command uses `--phase container` without `--allow-blocked`. The
release report pins `build/docker-release-report.json`, whose kernel hash must
match the tested image. All eleven phases must pass: `boot`, `version:docker`,
`version:dockerd`, `version:containerd`, `version:runc`, `daemon-config`,
`engine-api`, `image-import`, `container-isolation`, `container-exit-status` and
`container-lifecycle`. The final fields must be `container_passed=true` and
`result=bounded_container_smoke_passed`, with an explicit empty
`unexpected_kernel_events` array. The verifier also scans the complete pinned
`build/docker-uart.log` after the harness exits, including daemon cleanup. Any
kernel `USER FAULT`, `OOM:` or `PANIC` record rejects acceptance even if all CLI
operations succeeded and the earlier structured event list was empty.

The lifecycle phase starts a detached BusyBox service, executes another command
inside its root and namespaces, reads its logs, stops it with exit status 0,
starts it again, repeats exec and force-removes it. Earlier successful version,
API or import checks cannot substitute for those operations. The profile is
limited to VFS storage, network none, cgroup v1 devices, all container
capabilities dropped and explicit seccomp=unconfined; details and manual commands
are in [DOCKER.md](DOCKER.md).

The separate mandatory `docker-init` gate boots without the rescue option and
uses the normal PID 1/BusyBox shell. It launches the embedded Docker start script
and invokes the embedded smoke script described in the user instructions. Both
this route and the structured eleven-phase fixture must pass; neither replaces
the other. Their UART transcripts are separately pinned by the release report.

## What a passing release means

A passing report establishes the listed behaviors on the specified single-core
QEMU machine with the exact kernel and user programs identified by that report.
It includes real user pthreads, both upstream shells, local IPC, shared mappings,
basic PID 1 supervision, the tested upstream Wayland protocol/SHM/timer path,
the real dynamic runtime, framebuffer/evdev, Qt Wayland bridge, nested KWin,
the single-output software Plasma session and launcher interaction, the
complete Go fixture and the explicitly bounded Docker container/lifecycle
profile. Whether a particular delivered image meets that description is decided
by its validated release report and matching evidence, not by this document or
an earlier development run.

It does not establish full POSIX conformance, arbitrary Linux binary
compatibility, unrestricted complete desktop support, systemd compatibility, Docker's
default security/network/storage profile, arbitrary images, Internet
networking, persistent storage, SMP, physical-board support or a complete
security/reliability audit. The explicit interface boundary remains in
[POSIX.md](POSIX.md), [MMU.md](MMU.md) and
[SYSTEM_COMPATIBILITY.md](SYSTEM_COMPATIBILITY.md).
