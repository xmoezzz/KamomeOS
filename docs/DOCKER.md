# Docker on Kamome: upstream execution and acceptance

The Docker profile embeds real, pinned **Docker 29.10.1** AArch64 executables:
`docker`, `dockerd`, containerd 2.4.2, its runc-v2 shim, runc 1.5.3, Tini, proxy,
and ctr. They are not replacement implementations of the Docker command/API.
The kernel remains the Embedded Swift kernel running in QEMU system emulation.

**Evidence for the delivered image:** read the
[Docker release report](../build/docker-release-report.json), its
[complete structured-test UART](../build/docker-uart.log), and the separate
[normal PID 1/embedded-script UART](../build/docker-init-uart.log), together with
the aggregate `build/release-results.json`. These are the canonical release
artifacts. The named development records below describe historical runs;
their kernel hashes do not identify a later delivered image.
Those records predate the Kamome name. Their original bytes and identities are
preserved; a rebuilt Kamome image requires fresh matching acceptance evidence.

**The bounded Docker lifecycle has passed all eleven phases with a clean final
UART transcript.**
The actual Engine imported the BusyBox image, ran an isolated PID 1 container,
propagated exit status 37, and completed a detached service's exec, logs, graceful
stop, start, second exec and force-removal. One historical development record is
`build/docker-container-entropy-fixed.json`, with UART transcript
`build/docker-container-entropy-fixed.log`, for the 203,958,712-byte development
kernel whose SHA-256 is
`3fa4fdf1d81995b45ea9d0329da37c4a2749f57a713f0d3e36ac50205a17f567`.

The report records `unexpected_kernel_events=[]`; an independent scan of the
entire saved UART, including daemon shutdown, also found no kernel user faults,
OOM kills or panics. This follows the `AT_RANDOM` fix described below. A verified
release additionally requires the current complete release report, including
both this structured lifecycle test and the normal PID 1/embedded-script route.
General Docker compatibility remains outside the bounded profile.
Docker remains optional: the default `/etc/init.conf` starts the normal shell
without starting dockerd.

**An upstream `--version` pass proves executable/runtime startup. A successful
`docker info` proves an Engine API connection. Neither proves that an OCI
container can start or that isolation is implemented.** The guest harness keeps
those phases separate and only marks `container_passed` after actual container
execution, explicit isolation/exit-status checks and the complete service
lifecycle below.

## Reproducible upstream inputs

See `ThirdParty/docker/SOURCES.json` for exact publisher and per-binary hashes,
ELF program headers, release revisions, and source URLs. The official archive is
70,732,729 bytes; its pinned SHA-256 is
`a38c8a9ef6d17bce07499bfd3a3688542274769dc3b4f75c06ea2705fe65053e`.

```sh
python3 scripts/fetch_docker.py
DOCKER_OFFLINE=1 KAMOME_DOCKER_COMPONENTS=all make build
```

Use the compiler/toolchain setup in [the README build instructions](../README.md)
or set `SWIFTC`, `CLANG`, and `LD_LLD` to the installed tools. The full build
embeds all eight executables by default. `KAMOME_DOCKER_COMPONENTS=none` omits
them for a smaller image; a partial component build cannot pass the full Docker
gate. `User/docker/build.sh` rebuilds embedded assets, and the kernel must then
be relinked before those changes appear in the guest.

The archive is fetched from Docker's [official static AArch64 distribution](https://download.docker.com/linux/static/stable/aarch64/).
The [Docker binary installation documentation](https://docs.docker.com/engine/install/binaries/) describes that distribution.

The build removes nonloadable metadata while verifying mapped executable/data
bytes. The eight resulting executables total **190,851,464 bytes**; test assets
add about 268 KB. They are optional build inputs and remain under `build/`.

| Installed guest executable | Embedded bytes | Loader requirement |
|---|---:|---|
| `/bin/docker` | 28,307,488 | Static ET_EXEC, load base `0x10000` |
| `/sbin/dockerd` | 82,986,520 | Static ET_EXEC, load base `0x200000` |
| `/bin/containerd` | 36,506,528 | Static ET_EXEC, load base `0x10000` |
| `/bin/containerd-shim-runc-v2` | 8,016,736 | Static ET_EXEC, load base `0x10000` |
| `/sbin/runc` | 9,966,856 | Static PIE ET_DYN; no interpreter |
| `/sbin/docker-init` | 664,520 | Static ET_EXEC, load base `0x400000` |
| `/sbin/docker-proxy` | 2,497,856 | Static ET_EXEC, load base `0x10000` |
| `/bin/ctr` | 21,904,960 | Static ET_EXEC, load base `0x10000` |

These paths come from [`Sources/Userland.swift`](../Sources/Userland.swift).
The launch scripts set `PATH=/bin:/sbin`, so the Engine can find containerd and
the shim, and the shim can find runc. The configuration names
`/sbin/docker-init` explicitly. The proxy binary is installed, but the bounded
profile disables the userland proxy.

Both `make run` and `make rescue` use [`scripts/run.sh`](../scripts/run.sh), with
**2048 MiB RAM**, one Cortex-A53 CPU, and a virtio entropy device. The Docker
acceptance harness uses the same memory size. The current
[`linker layout`](../Arch/aarch64/linker.ld) reserves a 256 MiB heap and a
1024 MiB physical-page pool in addition to the embedded images and other kernel
state. Historical smaller-machine results below retain their original image
identity; current acceptance uses the current complete layout.

The Go executables identify their runtime as **Go 1.27.4** in ELF build metadata.
runc is a cgo/glibc static PIE. It contains its own CRT static-PIE relocation
routine and needs correct load bias and auxiliary-vector values, not a fabricated
dynamic interpreter. Its actual relocation tables are retained by the build.

The ELF loader materializes each segment's file bytes and the zero-filled tail
of their final partial page. Complete BSS pages use private anonymous
reservations and are zeroed on first access. Untouched BSS remains sparse across
fork; resident private pages are still copied. This reduces the real physical
cost of large unused static arrays without changing the upstream binaries or
raising the machine's RAM. The actual ordinary-file and sealed-memfd exec
fixture checks a 32 MiB BSS, first-touch residency, fork isolation and exact
resource recovery; see [MMU.md](MMU.md) and [TESTING.md](TESTING.md).

Every ELF initial stack now receives a complete 16-byte `AT_RANDOM` block from
the actual virtio entropy device. Short or empty DMA completions are accumulated
privately, and exec waits through its syscall continuation until the tuple is
complete. A missing device returns an error; there is no deterministic fallback
or successful exec with an omitted entry. The original process image remains
intact until replacement can commit. The native transport and actual guest
regression evidence are listed below.

## Bounded initial daemon profile

`User/docker/daemon.json` selects a real upstream-supported configuration:

| Setting | Purpose |
|---|---|
| Unix socket `/run/docker.sock` | Local Engine API; no TCP listener |
| `storage-driver=vfs` | Deep-copy storage, without requiring OverlayFS |
| `features.containerd-snapshotter=false` | Select classic graph drivers explicitly |
| `features.cdi=false` | Disable Container Device Interface discovery in this profile |
| `native.cgroupdriver=cgroupfs` | Use the implemented v1 devices hierarchy |
| `bridge=none` | Do not create the Docker bridge |
| iptables/ip6tables/ip-forward/ip-masq disabled | No unimplemented packet routing/NAT setup |
| userland proxy disabled | No port publication in this test |
| empty socket group | Do not require a host `docker` group |
| `/var/lib/docker`, `/run/docker` | Explicit data and runtime state paths |
| `init-path=/sbin/docker-init` | Use the actual installed Tini binary if requested |

The [dockerd reference](https://docs.docker.com/reference/cli/dockerd/) documents
the cgroupfs choice, bridge-none bootstrap configuration, Unix API socket and
daemon options. Docker 29 uses the [containerd image store](https://docs.docker.com/engine/storage/containerd/) by default on fresh installs;
this profile explicitly opts into the classic VFS driver. The [VFS driver](https://docs.docker.com/engine/storage/drivers/vfs-driver/) is an upstream
deep-copy storage backend, with higher space/copy cost than a copy-on-write
backend. It is a useful bounded first target, not general storage performance.

Docker 29 still supports cgroup v1; its [deprecation notice](https://docs.docker.com/engine/deprecated/) says that removal is not planned
before May 2029. The devices controller remains a real prerequisite: the pinned
Moby `daemon/daemon.go` rejects a privileged Linux daemon if its devices cgroup
is absent. Disabling the bridge or choosing VFS does not remove that requirement.

## Devices cgroup implementation

`Sources/Cgroups.swift` owns live policy and membership, and
`Sources/CgroupVFS.swift` exposes `/sys/fs/cgroup/devices` as a mounted controller.
Every group contains `devices.allow`, `devices.deny`, `devices.list`, `tasks`,
and `cgroup.procs`. Reads come from controller state; writing a regular file
with a cgroup-looking name cannot create a controller or bypass its rules.

The implementation follows the [Linux v1 devices controller model](https://docs.kernel.org/admin-guide/cgroup-v1/devices.html):

- Root initially permits devices; children copy parent policy.
- Rules cover block/character type, major/minor wildcards, and read/write/mknod
  access. Allow and deny lists use exact-key merges/removals and parent coverage.
- Child grants cannot exceed parent grants. Parent restrictions propagate to
  descendants; later parent relaxation does not silently restore child access.
- `devices.list` returns the current whitelist, or the Linux allow-by-default
  line. runc rereads this file and checks its target policy after updates.
- TIDs have actual membership. `tasks` moves one task, `cgroup.procs` moves its
  thread group, fork/clone inherit membership, and lifecycle hooks release it.
- Existing character-device opens are checked against the caller's group.
  Already-open file descriptions retain their prior access, as Linux does.
- Removing a populated group fails. Open directory/control handles also prevent
  removal in this bounded implementation, avoiding stale descriptor aliasing.

Limits are **32 groups**, **128 rules per group**, **256 tasks**, and **127 bytes
per group name**. Rule-slot exhaustion is preflighted across descendants, so a
failed update cannot silently skip a restriction in part of the hierarchy.
CPU, memory, pids, freezer, and v2 controllers are not advertised by this module.
The cgroup core can check the mknod permission bit, but this by itself does not
implement arbitrary device-node creation or drivers for those devices.

Controller management now checks the actual caller's `CAP_SYS_ADMIN` capability.
The kernel tracks real/effective/saved/filesystem UID and GID, supplementary
groups, and capability sets. VFS ownership, DAC, sticky-directory checks,
set-ID execution, and the `nosuid` mount flag use this state. This is not a claim
of general user-namespace support or enforcement of every Linux security module.

## Mounts, roots, and reference lifetime

`Sources/Mounts.swift` uses a path identity consisting of a mount namespace,
mount, and inode. Bind mounts therefore retain their own `..`, cwd, dirfd,
readonly, `nodev`, `noexec`, and `nosuid` behavior. An inode number alone cannot
represent those properties.

The implemented operations include real bind and recursive bind mounts,
namespace copies, separate tmpfs trees, proc mounts tied to the mounter's PID
namespace, sysfs views of the actual device inventory, chroot, and pivot_root.
The pivot operation reparents the old and new mounts and updates affected
filesystem contexts while preserving open-descriptor and mapping identities.
Native checks exercise both a distinct `put_old` directory and runc's
`pivot_root(".", ".")` sequence followed by detaching the old root.

Filesystem contexts and descriptor tables have separate ownership. A Go thread
can unshare its root/cwd/umask and mount namespace while continuing to share the
process's descriptor table. This matters to the pinned upstream archive code,
which opens `/proc/self/fd`, isolates one OS thread, changes its root, and then
extracts an image using descriptor-relative operations.

Tmpfs implements `mode`, `uid`, `gid`, `size`, `nr_blocks`, and `nr_inodes`.
The size and inode limits are enforced, including charges retained by unlinked
open or mapped files. Filesystem readonly remounts affect all bind aliases;
bind readonly remounts affect the selected mount. Unknown options are rejected.
The current VFS materializes file data through EOF, so this implementation does
not promise sparse-file allocation behavior.

Mounts remain alive through open files, directory handles, cwd/root references,
and file mappings. Ordinary unmount reports busy references; lazy detach hides
the tree immediately and reclaims it after its final real owner disappears.
Mapping ownership includes fork, partial unmap, rollback, and process teardown.
Limits are 16 mount namespaces, 32 mount records per namespace, and 64 filesystem
instances; capacity exhaustion is reported explicitly.

All supported mounts are private. Linux's conversion of a private mount without
a peer/master to slave leaves it private; that case is accepted. Shared
propagation is still rejected rather than being reported as implemented.

## Guest assets and execution

`User/docker/build.sh` also embeds these reproducible assets, which Userland
installs under `/share/docker`:

| Guest file | Source / role |
|---|---|
| `daemon.json` | Explicit daemon configuration |
| `start.sh` | Foreground launch of the actual upstream dockerd |
| `smoke.sh` | Import, isolated execution, exit status and service lifecycle against a live Engine |
| `kamome-busybox-rootfs.tar` | Deterministic rootfs built from the upstream BusyBox ELF |

`User/docker/make_fixture.py` creates an ordinary uncompressed USTAR rootfs,
containing the already built upstream BusyBox 1.38.0 binary, a hard-linked shell,
small passwd/group files, and a smoke script. It never starts host Docker. Its
manifest records the exact BusyBox and archive SHA-256. The fixture is imported
through the real Engine API; no registry or network access is needed.

From the normal BusyBox guest shell, start the Engine in the background so the
same console remains available for the CLI:

```sh
export PATH=/bin:/sbin DOCKER_HOST=unix:///run/docker.sock
/bin/sh /share/docker/start.sh >/tmp/dockerd.log 2>&1 &
docker_pid=$!
```

`start.sh` checks the installed daemon/runtime paths and then replaces itself
with foreground dockerd. To watch it in a separate console, invoke
`/bin/sh /share/docker/start.sh` without the redirection and `&`.

Once initialization completes, query the real API and run the smoke:

```sh
/bin/docker info && /bin/sh /share/docker/smoke.sh
```

If the API is not ready, inspect `cat /tmp/dockerd.log` and retry after startup.
The existence of `/run/docker.sock` alone is insufficient: dockerd creates the
socket before completing initialization. The smoke verifies Engine version
29.10.1, VFS storage, cgroupfs and cgroup v1 before importing the image.

The first container command in the smoke is:

```sh
/bin/docker import /share/docker/kamome-busybox-rootfs.tar kamome/busybox:smoke
/bin/docker run --name kamome-smoke --network none --hostname kamome-container \
    --cap-drop ALL --security-opt seccomp=unconfined \
    kamome/busybox:smoke /bin/busybox sh /smoke.sh
```

The script requires explicit PID 1, root-isolation and hostname markers from the
container, checks that its file write and hostname change did not affect the
host, and verifies exit code 0 through the actual Engine. It then runs a second
container whose command is `exit 37` and requires the Docker CLI to return 37.
The final sequence starts a detached `kamome-service` container, runs
`docker exec` inside its hostname/root isolation, reads the actual service logs,
stops it with exit status 0, starts it again, repeats exec, and force-removes the
container. The script checks the host sentinel and hostname throughout and
confirms that the removed service is absent from the container list.

Only after all those operations does it print
`KAMOME_DOCKER_BOUNDED_SMOKE_PASSED`. A failure may leave `kamome-smoke` or
`kamome-service` available for diagnosis; inspect the named container and
remove it explicitly before retrying. The script does not replace an existing
container of either name automatically. The actual sequence is in
[`User/docker/guest-smoke.sh`](../User/docker/guest-smoke.sh).

For a daemon started with the background command above, stop it with
`kill "$docker_pid"`, then `wait "$docker_pid"`. The images and Docker state
are stored in the RAM filesystem and disappear when the machine shuts down.

This target drops all container capabilities and explicitly disables seccomp
for the smoke. Its boundaries are:

- VFS storage in volatile RAM; no OverlayFS or durable block storage.
- `--network none` and an offline imported rootfs; no external NIC, bridge,
  published ports, registry pulls or tested Internet connectivity.
- The real cgroup v1 devices controller; no CPU, memory or pids controller.
- The controlled static AArch64 BusyBox rootfs; arbitrary images, a dynamic
  linker and their additional syscall needs are not certified.
- The lifecycle gate checks exec/logs/stop/start/remove for this controlled
  service. It does not certify every option or arbitrary container workloads.
- No acceptance claim for the default seccomp profile, privileged or rootless
  containers, Docker Compose, or every Docker command.

These restrictions still require actual container lifecycle and namespace/root
isolation. Successful API requests or image extraction do not satisfy that gate.

## Automated acceptance and truthful failure reporting

```sh
python3 Tests/test_docker.py build/kernel.elf --phase versions
python3 Tests/test_docker.py build/kernel.elf --phase daemon
python3 Tests/test_docker.py build/kernel.elf --phase container
python3 Tests/test_docker_init.py build/kernel.elf --timeout 180
```

The equivalent Make targets are `make docker-versions`, `make docker-daemon`,
and `make docker-test`; `make docker-init-test` checks the normal startup route.
The first two are useful development checks. `make test-all` and the release
verifier require both full Docker routes and a kernel built with all Docker
components. Each command returns failure when its requested checks fail.
Add `--allow-blocked` to `test_docker.py` only
when an exit status of 77 is wanted for an explicitly recorded blocked attempt.

Set `--qemu /path/to/qemu-system-aarch64` if needed. The structured tests use a 1 GiB
single-CPU QEMU `virt` machine, a virtio entropy source, no NIC, and the Kamome
rescue entry. All Docker code executes as AArch64 EL0 guest processes.
The separate `docker-init` gate boots normal PID 1, enters its BusyBox shell and
runs the image's embedded `/share/docker/start.sh` and `/share/docker/smoke.sh`.
It validates the documented user route in addition to the structured test; its
saved UART is `build/docker-init-uart.log`.

1. **Versions:** CLI, Engine, containerd, and runc must print their pinned version
   and exit successfully in Kamome.
2. **Daemon:** upstream dockerd must validate its configuration, start, create its
   real Unix socket, and answer a real CLI `info` request with the expected
   Engine version, VFS driver, and cgroupfs driver.
3. **Container:** the Engine imports the offline rootfs and starts it through
   containerd/runc. The process must observe PID 1, an isolated root without a
   host sentinel, the requested container hostname, a private file write, and
   successful exit. A second container must propagate exit status 37 through
   the actual Docker CLI. The detached-service lifecycle must then complete
   exec, logs, graceful stop, start, second exec and force-removal.

The JSON report is `build/docker-report.json`, and complete UART evidence is
`build/docker-uart.log`. `--allow-blocked` returns **77**, records the exact phase
and observed failure, and leaves `container_passed=false`; it does not turn an
unsupported syscall, daemon error, missing namespace, or timeout into a pass.
Release verification never supplies `--allow-blocked`. It writes
`build/docker-release-report.json` and requires all eleven phases, including
`container-lifecycle`, to report `passed`, with `container_passed=true` and
`result=bounded_container_smoke_passed`. It also requires an explicit
`unexpected_kernel_events=[]`; a missing field is not accepted as a clean run.
The verifier independently scans the final `build/docker-uart.log`, including
daemon shutdown, and rejects every kernel `USER FAULT`, `OOM:` or `PANIC` record.
The report's kernel hash must match the actual tested image.

The release verifier additionally requires a matching build receipt, unchanged
source/build inputs and exact embedded payload bytes in the kernel ELF. The
release packager checks those identities and every saved evidence hash again.
A development checkpoint preserves work and observations without passing that
gate. The authority for a delivered release is a current validated
`build/release-results.json` and the evidence it identifies, including the Docker
report for that same kernel. A historical successful run does not certify a
later image or replace the other 34 gates. See [TESTING.md](TESTING.md) for the
complete procedure.

## Historical development records

The paths in this section name development records, which may be retained in
development checkpoints but are not required contents of a release archive.
Use the canonical report and UART links above for the delivered image.

The full bounded run named above records `requested_phase=container`,
`container_passed=true` and `result=bounded_container_smoke_passed`. Every phase
is `passed`: boot, the four component versions, daemon configuration, Engine
API, image import, container isolation, exit status and container lifecycle.
The explicit event list and independently scanned final UART are also empty.
This is real guest execution evidence, separate from the native core checks and
earlier failed attempts below. It is one required gate, not an aggregate release
result or a substitute for the normal-init route.

Native validation includes **551 controller assertions** and the later
**4,834-assertion VFS/TTY/IPC snapshot** recorded in
`build/fd-capacity-native-results.txt`. That snapshot exercises actual
control-file policy, device-open enforcement, namespace/descriptor ownership,
pivot_root, tmpfs quotas, bind/remount attributes, mapped-file mount lifetime,
executable inode pins, POSIX message queues, UNIX sequenced-packet records,
netlink/MQ epoll readiness, independent devpts/PTY endpoints, real per-thread
proc namespace paths, all 64 descriptor/watch slots, and 256-OFD exhaustion and
recovery. These are native core tests; they do
not certify the guest syscall integration or complete Docker execution. Later
source changes require their own validation results. A later native run added
the production ELF loader and required `AT_RANDOM` checks, passing **4,871
assertions** in `build/elf-random-native-results.txt`. The separate production
virtio entropy driver test passed **37 checks** in
`build/entropy-native-results.txt`, covering fragmented and empty DMA completions,
EAGAIN, private tuple accumulation, interleaved ordinary reads and ring wrap.
Those native results complement the hardened kernel's actual guest run.

The first integrated Docker guest run (`build/docker-versions-first.log`) executed
the official CLI, dockerd, containerd and runc `--version` commands. All four
reported the pinned versions and exited with status 0. runc identified OCI spec
1.3.0, Go 1.27.4 and libseccomp 2.6.0; this exercised its static-PIE CRT startup.
The final VM reading returned to the initial 514 used physical pages. The first
run also exposed a missing `/proc/cpuinfo` read used by dockerd/containerd for
ARM variant detection; printing a version did not conceal that observed gap.

The integrated Engine phase subsequently passed in
`build/docker-daemon-netlink.json`: the official CLI communicated with the
official dockerd, whose managed containerd actually started. The live API
reported Docker 29.10.1, VFS storage, cgroupfs, and cgroup v1. Runtime feature
descriptions returned by runc describe the compiled upstream binary; they do not
certify that the Kamome kernel implements every listed feature.

The following run, `build/docker-container-procfd.json`, also passed a real
`docker import` of the embedded BusyBox rootfs. The Engine returned image digest
`sha256:fe6fd9fe91b034b283cec620d14526d37f36fd3104165edaa7500417d8dfb933`.
That report explicitly retains `container_passed=false`. Subsequent integrated
runs progressed into the actual containerd shim and runc bootstrap; the report
`build/docker-container-seqpacket.json` still records a failed container phase.
Later guest checks have passed netlink epoll and the exact runc sequenced-packet
peek path for two resource-recovery cycles each, recorded in
`build/netlink-epoll-guest.log` and `build/seqpacket-runc-peek-guest.log`.
DevPTS and filesystem suites have also passed two cycles in
`build/devpts-ioctl-guest.log` and `build/filesystem-bind-remount-guest.log`.
The actual per-thread proc namespace path used by pinned netns has also passed
two EL0 test cycles in `build/proc-tasks-first-guest.log`.

`build/docker-container-fd64.json` was the first report to pass both
`container-isolation` and `container-exit-status`. Its actual guest output proves
PID 1, root and hostname isolation, a private file write, successful exit, and
CLI propagation of exit status 37. The detached service also started, but the
subsequent `docker exec` triggered memory pressure and the kernel terminated
dockerd. The corresponding UART observation in `build/docker-container-fd64.log`
is `OOM: terminating pid=27 resident_pages=33477`. That report correctly retains
`container-lifecycle=failed` and `container_passed=false`; stop/start/second-exec/
force-removal had not completed in that attempt. The subsequent development
record `build/docker-container-memory-diagnostic.json` identified
the exhausted allocator as the physical-page pool: a 4 KiB request failed with
zero pages available while 57,687,376 bytes of kernel heap remained free.

After demand-zero ELF BSS was implemented, the dedicated exec fixture passed
two actual QEMU cycles on the same 1024 MiB machine. The first Docker retry,
`build/docker-container-lazy-bss.json`, failed
while creating its first container: runc exited 139 after a null-address user
fault. A subsequent development run,
`build/docker-container-bss-fault-registers.json`,
completed all eleven functional phases on kernel
`d10c0c3204fed375082db2ed72ab88cebc2af821da7ea4344e30f64c97d077cc`, but its UART
still includes a runc delete-task helper fault and cleanup warning. The tightened
validator deliberately rejects that historical report.

The fix makes `AT_RANDOM` mandatory and waits for a complete real entropy tuple.
A deterministic EL0 regression fragments the entropy available at vfork/exec:
the old implementation fails the auxiliary-vector check in the development
record `build/exec-entropy-before.log`, while the fixed implementation passes
two full cycles with exact resource recovery in `build/exec-entropy-after.log`.
The subsequent `docker-container-entropy-fixed` development
run passed all eleven phases and the complete no-fault UART check. Earlier
failure reports remain distinct from that stronger acceptance result. Final
release validity still depends on every current gate
passing for the delivered image and unchanged inputs.

Daemon/container acceptance must always be read from the generated report for
the specific kernel build. Image import, version output, an API response, or
the existence of implementation code and tests is not a container-execution
pass.
