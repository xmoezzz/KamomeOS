# Upstream Go runtime integration

Docker, containerd and runc use Go. This integration compiles ordinary Linux
AArch64 executables using the unmodified official **Go 1.27.4** compiler,
runtime and standard library. `CGO_ENABLED=0` makes their Linux ABI calls direct;
there is no musl shim, host syscall server or replacement Go runtime.

The target remains `GOOS=linux GOARCH=arm64`. This is a compatibility test of the
Swift kernel's Linux ABI, not an upstream Go port named Kamome and not proof of
complete Linux or Docker support.

## Programs

| Program | Purpose |
| --- | --- |
| `/bin/go-hello` | Boot the real runtime, format output, report compiler/target |
| `/bin/go-runtime-test` | Exercise memory, threads, clocks, signals, files, processes, Unix/TCP HTTP, proc/sys and file locks |

The comprehensive program checks:

- Heap allocations, garbage collection, forced scavenging, retained contents and zeroed reuse.
- 64 goroutines, channels, atomic updates and four simultaneously locked OS threads.
- Monotonic timers and `os/signal` delivery through the actual guest signal ABI.
- File creation, data larger than one kernel I/O buffer, directory iteration,
  rename, stat, cleanup and `crypto/rand`.
- `os/exec` launching the installed shell, pipe capture and a nonzero child status.
- `net/http` over a real AF_UNIX socket, JSON exchange, a streaming body larger
  than socket buffers, and clean connection/server teardown.
- A `tcp` stage exercises the same standard-library HTTP behavior over the
  kernel's actual IPv4 loopback socket transport.
- Live `/proc` process IDs, the 52-field stat layout, executable readlink,
  relative `openat`, stable snapshot offsets shared by `dup`, current VM ranges,
  mapping/unmapping visibility, registered CPUs and devices cgroup membership.
- Read-only proc/sys namespaces reject fabricated files and directories; absent
  cgroup namespaces remain absent.
- CPU identification from MIDR_EL1 and `sysinfo` using actual memory/task/load
  accounting, with no invented BogoMIPS, swap or high-memory zones.
- `flock` exclusive/shared contention, lock ownership across `dup` and last
  close, failed shared-to-exclusive upgrades and a blocking waiter that resumes.

Individual stages can be selected with `memory`, `threads`, `time`, `files`,
`process`, `http`, `tcp`, `proc` or `flock`. A stage returning an error remains a failed gate; no stage
is silently skipped in the full test.

## Build and verify

`User/go/TOOLCHAIN.json` pins the official archive, size and SHA-256. The tested
host compiler is located outside the project, under `../toolchains/go-1.27.4/go`.
Compiler binaries and expanded source/cache trees are not release artifacts.
If the default compiler is absent on a Linux x86-64 host, the build invokes
`User/go/bootstrap.py` to download and verify that exact archive. This first
bootstrap requires network access. Other hosts should provide a native compiler
of the pinned version through `GO`; their compatibility is not implied by the
Linux host's test results.

```sh
GO=/path/to/go1.27.4/bin/go CLANG=/path/to/clang bash scripts/build_go.sh
QEMU=/path/to/qemu-system-aarch64 python3 Tests/test_go.py
python3 Tests/test_procfiles.py
SWIFTC=/path/to/swiftc bash Tests/host_vfs/run.sh
```

The build uses only the Go standard library, with external module downloads and
automatic toolchain selection disabled. It creates static ET_EXEC images at
ordinary Linux virtual addresses. `hello-high.elf` is a diagnostic image linked
at the earlier Kamome 4 GiB user address; it is not embedded by the normal build.

The kernel integration is performed by the main build and userland installer.
The QEMU harness checks success markers and exit status, then requires exact
physical-page, heap and process recovery after every complete cycle.
The guest machine uses one Cortex-A53 CPU and 1 GiB RAM. The standalone native
proc formatter checks field layout, time conversion, buffer bounds and mount
rendering. The combined native VFS suite executes the actual proc/VFS/VM/cgroup
code against explicit process/scheduler fixtures; it covers snapshot reclamation
and the target PID retained by directory descriptors and current directories.
The delivered `build/go-results.txt`, `build/go-uart.log` and aggregate release
report are authoritative. A successful build alone does not establish that the
runtime test passed, and a passing runtime test alone does not establish Docker.

## Runtime requirements identified from the pinned source

The upstream runtime reserves large PROT_NONE regions for allocator metadata
and commits selected portions with anonymous MAP_FIXED mappings. A reservation
must consume virtual address space without eagerly consuming all physical RAM.
Garbage-collector scavenging uses MADV_FREE or MADV_DONTNEED, with MAP_FIXED
replacement as its upstream fallback. The kernel must implement the observable
discard behavior rather than merely report success.

Runtime thread creation uses clone flags `0x50f00`, sharing VM, filesystem state,
descriptors and signal dispositions. It maintains goroutine state in AArch64
register x28; no CLONE_SETTLS is requested by this non-cgo path.

Go's process library probes pidfd support and falls back when it is unavailable.
The ordinary process wait path still supplies a rusage buffer to wait4. Returning
ENOSYS for that form blocks normal `os/exec`, even if shell fork/exec works.

Go's startup affinity query can fall back to one CPU, consistent with the current
single-core machine. The supplied AT_PAGESZ auxiliary value avoids its mincore
page-size fallback. No vDSO is required; clock calls have syscall fallbacks.

The HTTP echo handler calls `http.NewResponseController(w).EnableFullDuplex()`.
Go's HTTP/1 server otherwise consumes the unread request body before its first
response write, which would invalidate a simultaneous streaming echo test even
on Linux. The payload remains 180,000 bytes and both the copy and byte-for-byte
response are checked. This is probe application configuration, with no standard
library modification.

## Source references

- [Official Go downloads](https://go.dev/dl/)
- [Go Linux runtime](https://go.googlesource.com/go/+/refs/tags/go1.27.4/src/runtime/os_linux.go)
- [Go Linux memory handling](https://go.googlesource.com/go/+/refs/tags/go1.27.4/src/runtime/mem_linux.go)
- [Go AArch64 syscall entry](https://go.googlesource.com/go/+/refs/tags/go1.27.4/src/runtime/sys_linux_arm64.s)
- [Go Linux process creation](https://go.googlesource.com/go/+/refs/tags/go1.27.4/src/syscall/exec_linux.go)
- [Go HTTP full-duplex response controller](https://go.googlesource.com/go/+/refs/tags/go1.27.4/src/net/http/responsecontroller.go)

The toolchain and standard library are under the Go project's BSD license;
`User/go/Go-LICENSE.txt` contains the original notice. The probe application is
project source and deliberately does not implement Docker's API or runtime.
