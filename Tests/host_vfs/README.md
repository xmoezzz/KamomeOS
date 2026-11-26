# Native VFS, terminal, IPC and memory regression tests

This harness compiles the production VFS, TTY, UNIX socket, event queue, timerfd,
memory-file and virtual-memory Swift code directly with host shims. It exercises
ownership, namespace and I/O semantics, terminal behavior, descriptor passing,
event readiness, physical-page references and shared-memory mappings. It does
not require QEMU or an AArch64 toolchain.

From the project root, with a host Swift compiler on `PATH`:

```sh
Tests/host_vfs/run.sh
```

To choose a particular Swift installation:

```sh
SWIFTC=/absolute/path/to/swiftc Tests/host_vfs/run.sh
```

The harness was verified with Swift 6.2.1 on Linux. The imports also support a
Darwin host. The script builds into a temporary directory and removes the binary
when it exits; it does not modify the kernel build.

The last line starts with `PASS VFS/TTY/IPC native` and reports the number of
assertions and persistent metadata bytes. The latest recorded result for the
delivered build is in `build/vfs-host-results.txt`. To refresh that evidence:

```sh
SWIFTC=/absolute/path/to/swiftc bash Tests/host_vfs/run.sh > build/vfs-host-results.txt
```

The persistent metadata byte count reflects the host's Swift layout for the
fixed tables. The assertion count is more useful than that layout-dependent
number when comparing platforms.

## Coverage

- Hierarchical paths, relative `openat`, `.`, `..`, trailing slashes, cwd, and
  invalid intermediate components.
- Regular file reads/writes, positional I/O, append, holes, growth, truncation,
  zeroing, file-size limits, and integer-overflow rejection.
- Shared offsets and status flags for dup/fork; independent descriptor flags;
  exact descriptor replacement and close-on-exec.
- Unlinked open files, hard-link counts, rename over an open destination, and
  rejection of directory cycles and nonempty directory removal.
- A cwd and its parent remaining valid after their directory names are removed.
- AArch64 `stat` fields and Linux `dirent64` record sizes, names and alignment.
- AArch64 open flag values, including musl's `opendir` flags and `F_SETFL`
  preservation. `O_DIRECTORY=0x4000`, `O_NOFOLLOW=0x8000` and
  `O_LARGEFILE=0x20000` are accepted; `O_DIRECT=0x10000` is explicitly unsupported.
- Pipe atomicity for writes up to 4096 bytes, partial larger writes, readiness,
  `EAGAIN`, EOF only after the last writer closes, `EPIPE`, and endpoint lifetime
  across duplicated descriptors.
- Allocation failures, descriptor and inode exhaustion, reclamation after two
  full inode-table cycles, and heap-allocation leak checks.
- ELF-byte installation with a non-power-of-two size and bounded subsequent
  growth; standard descriptors surviving unlink of `/dev/tty`.
- `utimensat`/`futimens` metadata changes, millisecond precision in stat output,
  ctime updates, single/both `UTIME_OMIT`, invalid arguments and open-unlinked
  inode lifetime; `O_NOCTTY` is accepted without becoming an OFD status flag.
- `/dev/null`, `/dev/zero`, and the `/dev/console` terminal alias.
- Canonical line input, short reads, erase, kill, word erase, literal-next,
  empty and nonempty EOF, control-character echo, and CR/NL conversion.
- Foreground Ctrl-C/Ctrl-Z/quit signals and `NOFLSH`; signal callbacks are deferred
  until scheduler service so a VFS operation cannot destroy its active context.
- The noncanonical profile used by BusyBox's line editor, `VMIN=0/1`, rejection
  of unsupported timed reads, and input preservation during mode changes.
- Terminal size queries/changes, `SIGWINCH`, foreground-group queries/changes,
  output processing, software flow control, output backpressure and queue bounds.
- Disabling terminal input leaves UART bytes available to the kernel rescue
  shell; this does not disable output from a launched user program.
- AF_UNIX stream creation, socketpair, descriptor flags, partial reads, MSG_PEEK,
  byte/record-ring backpressure, half-close, preserved queued bytes/rights after
  SHUT_RD, EOF, EPIPE, and readiness.
- Pathname and binary abstract addresses, namespace collisions, backlog pressure,
  accept4 flags, address-length truncation, listen-time SO_PEERCRED and pending
  accepted-endpoint cleanup.
- SCM_RIGHTS retaining sender-closed files, shared OFD offsets, atomic invalid-fd
  rejection, MSG_CMSG_CLOEXEC, MSG_CTRUNC, ordinary-read ancillary discard, and
  reference-cycle collection for self/mutual/listener-queue socket graphs.
- Eventfd semaphore and normal counters, saturation and invalid writes; epoll
  level/edge/one-shot delivery, target AArch64 event layout, rearming, weak OFD
  lifetime, duplicated descriptors and descriptor-number/generation reuse.
- Memfd creation and seals, shared-mapping coherence with read/pwrite, fork
  sharing, private snapshots, retained backing after last fd close, partial
  unmap, allocation rollback, shrink invalidation, zeroed regrowth and limits
  on writable aliases after sealing.
- Valid AArch64 O_TMPFILE requests reporting EOPNOTSUPP so libc/Rust may choose
  their fallback, while malformed flag combinations remain EINVAL.

Regular file limits are checked against `POSIXVFS.maximumFileBytes` (128 MiB in
the current profile); memfd has its separate 16 MiB bound. The console has a 4096-byte input queue, a 1024-byte canonical edit
line including its delimiter, and a 4096-byte output queue. Hardware baud/framing
changes and noncanonical `VTIME != 0` or `VMIN > 1` explicitly return
`EOPNOTSUPP`; a drain request cannot report success while software-stopped output
remains queued.

## What the shim replaces

`Shim.swift` supplies a tracked host allocator with deterministic allocation
failure injection, a synthetic realtime clock, a simulated UART input/output
queue, a foreground-signal recorder, and no-op IRQ guards. The test is deliberately
single-threaded. `TTYTests.swift` feeds byte sequences through the production
terminal code rather than replacing its line-processing logic.

`VMShim.swift` supplies a page-aligned host allocation for physical memory and
no-op architectural translation/cache instructions. The actual
`VirtualMemory.swift` page-table and reference algorithms run against that
storage. These are algorithm and lifetime tests; a host pointer is not evidence
of a hardware-enforced EL0 access permission.

Hardware protection and faults, interrupt exclusion, checked user-pointer
copying, scheduler continuations and syscall entry are covered separately by
`Tests/test_posix.py`, `Tests/test_ipc.py`, `Tests/test_mmap.py`, and the other
QEMU suites. `Tests/test_wayland.py` adds the actual upstream client/server,
timer, SCM_RIGHTS and SHM integration. TimerFD.swift is compiled here so its VFS
hooks link against production code; timer expiration behavior is primarily
verified by the real guest timer suite and upstream Wayland event-loop test.
