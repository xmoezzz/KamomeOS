# Live proc and sys files

`ProcFiles.swift`, `ProcVFS.swift`, `ProcFD.swift`, `ProcControls.swift` and
`NamespaceFiles.swift` expose actual task, VM, descriptor, namespace, mount and
controller objects through the ordinary VFS. No Docker-specific output or
canned process data is used.

## Exposed files

| Path | Source |
| --- | --- |
| `/proc` | Static proc files followed by live process-group directories, translated into the mounted proc filesystem's PID namespace |
| `/proc/self/stat`, `/proc/<pid>/stat` | Process IDs, scheduling state, hardware-counter CPU accounting, start time, signals, VM size and residency |
| `/proc/self/status`, `/proc/<pid>/status` | Current process/thread metadata, actual UID/GID/groups/capability state, VM accounting, signal masks and CPU mask |
| `/proc/self/maps`, `/proc/<pid>/maps` | Coalesced live VMA/page-table ranges, permissions, shared/private state and file inode/offset |
| `/proc/self/mountinfo` | The selected task's actual mount namespace and root, including bind mounts and separate filesystem trees |
| `/proc/mounts`, `/proc/self/mounts` | The actual mounted filesystem view in mounts format |
| `/proc/self/cgroup` | The task's actual devices-controller membership |
| `/proc/cgroups` | The implemented controller and live group count |
| `/proc/self/exe` | Process-owned executable inode/mount lease, with live linked path or anonymous memfd name |
| `/proc/<pid>/fd` | Live descriptor-table enumeration and numeric magic links |
| `/proc/<pid>/task`, `/proc/<pid>/task/<tid>` | Live thread-group membership, local TID enumeration, and the selected thread's process files |
| `/proc/<pid>/ns/net`, `ns/ipc`, `ns/mnt`, `ns/uts`, `ns/pid` | Actual refcounted network, IPC, mount, UTS and active PID namespaces exposed through nsfs |
| `/proc/<pid>/oom_score_adj` | Shared process adjustment, inherited by fork and retained by exec, with range/capability enforcement |
| `/proc/cpuinfo` | Actual MIDR_EL1 implementer, variant, part and revision, AArch64 architecture and enabled FP/ASIMD |
| `/proc/meminfo` | Managed heap/frame totals, current free bytes, conservative availability and unique shared frames |
| `/sys/devices/system/cpu/online`, `possible`, `present` | Configured single-CPU machine |

The process files are also available through `/proc/thread-self`. Numeric task
lookups use the PID namespace of the proc superblock's mounter and fail for
invisible or nonexistent tasks. User, cgroup and time namespace entries are not
exposed because those namespace backends are not implemented.

Ordinary process, mapping, mount and CPU files render an immutable snapshot at open. Short
reads and `pread` therefore cannot mix successive versions of a process or maps
record. `dup` and fork share the same open description and offset. A new open
gets fresh data. Final close releases the snapshot inode and buffer, including
error-path cleanup. Directory descriptors and a proc current directory retain
the target PID even when the caller changes after fork. Relative `openat` uses
normal VFS traversal and that captured identity.

The proc root's `getdents64` enumerates actual process groups, including an
unreaped zombie and a group with surviving threads after its original leader
exits. Nonleader TIDs remain directly addressable but are not listed as root
processes. Reaping the final task removes its numeric entry. Numeric directory
inodes agree between directory reads, `stat` and `fstat`; retained namespace or
socket references cannot invent a process after its task records are gone.
The directory cursor supports partial reads, `dup` sharing, saved cookies and
rewind. A buffer too small for the next record returns `EINVAL` without consuming
it. This live root listing is also what the desktop acceptance uses to compare
complete process inventories before and after a session.

Task directories select an actual member of the requested thread group. A
visible TID belonging to another process, an exited TID, or a noncanonical
numeric name returns `ENOENT`. `getdents64` lists current members and reports
their IDs in the proc mount's PID namespace; the internal file templates are
not accessible by name. Directory descriptors, cwd, filesystem-context copies
and proc descriptor magic links preserve both the original task-list owner and
the selected TID. Parent traversal therefore returns to the correct group view,
and `getcwd` uses the numeric process/thread path. Namespace lookup continues
to enforce the selected task's inspection permissions. An already opened or
bound namespace handle owns its backend independently of the thread's lifetime.

Descriptor directories and OOM controls are live views. A directory read walks
actual occupied descriptor slots. `oom_score_adj` reads obtain the current shared
process setting; writes parse a signed decimal value from -1000 to 1000. Lowering
the previous value requires `CAP_SYS_RESOURCE`. Like Linux's proc control parser,
numeric parsing stops at an embedded NUL while the write accounts for the full
supplied byte count. Invalid input and failed permissions leave the setting
unchanged.

The bootstrap proc mount is writable for that real control. Proc directories
and ordinary snapshot inodes still reject arbitrary creation, unlink, rename,
hard links and data writes. Explicitly mounting proc read-only also prevents
control writes. The devices controller has its own controlled writable submount.

Every actual proc filesystem root exposes Linux inode number 1 through `stat`,
`fstat` and its directory dot entry. Separate proc filesystems have distinct
devices, so their root identities remain distinct. Internal allocation serials
are unchanged; the public filesystem-local inode number does not weaken VFS
generation checks.

## Executable magic links

The process owns an `ExecutableFile` lease independently of user descriptors.
Following `/proc/<pid>/exe` uses that exact inode and retained mount, including
after the file is renamed, its original path is replaced, it is unlinked, or the
caller changes root. Reopening creates an independent open description. The
link also handles page-backed memfd images after the creating descriptor closes.
Successful exec transfers the new lease, fork retains it, and final process
cleanup releases it. Ordinary files held for execution reject incompatible
writes with `ETXTBSY`.

`O_PATH|O_NOFOLLOW` retains the proc executable link itself. Its empty-path
`readlinkat` observes the task's current image. Other-process traversal and
readlink enforce the same credential/dumpability policy as other sensitive
proc links. Readlink uses the linked inode's current path, or the actual memfd
name with a deleted suffix. For an unlinked ordinary executable it uses the
recorded exec display path and a deleted suffix; if a file was renamed before
being unlinked, that fallback does not retain its final renamed spelling.

## Descriptor magic links and O_PATH

Following `/proc/<pid>/fd/N` resolves the referenced inode and retained mount
directly. It does not reconstruct a pathname. A saved descriptor directory stays
usable across chroot; referenced unlinked inodes can be reopened. Reopening a
regular object creates an independent open description at offset zero, while
ordinary `dup` retains shared offsets. Non-reopenable socket and anonymous event
objects return an error. Pipe/socket/event/timer links identify actual objects,
and memfd labels preserve the original supplied name.

`O_PATH` holds an inode without opening a driver or joining a pipe endpoint set.
It permits duplication, metadata queries, directory-relative traversal and
close. Ordinary I/O, seek, flock, ioctl and mutable status operations reject it.
`O_PATH|O_NOFOLLOW` can hold a link itself; `readlinkat(fd, "", ...)` reads that
link. Other-process descriptor access follows the credential/dumpability policy.

The tested archive sequence retains `/proc/self/fd`, unshares filesystem and
mount state, changes the root, opens a target with `O_PATH`, then performs its
chmod fallback relative to the saved proc descriptor directory.

## Namespace object handles

A followed `ns/net`, `ns/ipc`, `ns/mnt`, `ns/uts` or `ns/pid` link opens an
immutable kind-18 inode in a real detached nsfs mount. Its reference keeps the
actual namespace alive independently of the creator task. Separate opens report the same namespace inode identifier
and encoded nsfs device. The descriptor is a handle, not a synthetic readable
text file; readlink supplies the corresponding type and actual identifier,
such as `net:[identifier]`, `mnt:[identifier]` or `pid:[identifier]`.
`statfs` follows the link with the same target permission checks and reports
nsfs. `fstatfs` of an `O_PATH|O_NOFOLLOW` link reports procfs instead, because that
descriptor holds the proc symlink rather than its target namespace object.

Binding a proc namespace link materializes the object before publishing the
mount. Binding a descriptor path uses the already held object. OFDs,
SCM_RIGHTS transfers and bind mounts therefore survive creator exit. Final
reference release and unmount reclaim the inode, detached mount and domain.
`setns` checks the real descriptor type and `CAP_SYS_ADMIN` before changing the
caller's selected domain. IPC namespaces isolate real POSIX message queues;
this does not imply implementation of the SysV IPC syscall families.

Mount namespace joins additionally require `CAP_SYS_CHROOT` and a filesystem
context that is not shared through `CLONE_FS`. They select the actual target
mount tree and reset both root and cwd to that namespace's root. Existing file
descriptors keep their original paths, and a separately unshared filesystem
context may continue sharing its descriptor table with other threads. Binding a
mount namespace handle into itself or a newer namespace is rejected; copying a
mount namespace excludes binds of mount namespace handles to prevent ownership
cycles.

PID namespaces provide hierarchical IDs, a namespace PID 1, local waits/signals,
adoption, descendant teardown on init exit and failed future forks into a dead
namespace. PID `setns` may select the caller's active namespace or one of its
descendants for future children. It preserves the caller's current PID, TID and
active namespace; `/proc/self/ns/pid` continues to expose that active namespace.
A held namespace remains selectable after its init exits, but subsequent forks
into it return `ENOMEM`. UTS joins select the actual hostname/domain state for
the calling task, retaining it after the creating tasks exit. Neither join
rewrites the namespaces of sibling threads.

## Deliberate limits

This is the subset consumed by the tested programs, not a complete Linux procfs.
Root directory enumeration does not yet synthesize all live numeric PID
directories; direct numeric lookup works, and task directories do enumerate
actual member TIDs. Task views provide the process files listed above; auxv,
environ, fdinfo and arbitrary sysctl interfaces are not advertised. Deleted
ordinary-file historical pathnames are not retained as Linux dentries are;
their referenced inodes can still be reopened through descriptor magic links.
The stat format has the standard 52 fields, while optional argument/environment
address fields and kernel stack/IP fields remain unexported as zero. There is no
swap or block-I/O scheduler, so swap and block-I/O-delay counters are zero.
The status file reports the implemented per-task capability model and omits
seccomp claims. An open snapshot deliberately remains readable after its
task exits; reopening a nonexistent task fails.

Mount reporting uses the actual `Mounts.swift` namespace and filesystem objects,
including mount/unmount, private mount namespaces, bind mounts, chroot and
separate tmpfs views. It does not imply overlay or persistent block storage.

`Sources/SystemInfo.swift` writes the 112-byte Linux AArch64 `sysinfo` ABI. Usable
memory is the actual frame-pool plus heap span, excluding the permanently
reserved kernel image. Free memory comes from both live allocators. Shared
memory counts unique memfd/shared-anonymous backing frames, avoiding duplicate
counting across fork aliases. `/proc/meminfo` uses those same sources;
`MemAvailable` conservatively reports immediately free memory. Task count and 1/5/15-minute fixed-point load
averages come from scheduler state and its five-second sampling. Buffer-cache,
swap and high-memory values remain zero because those mechanisms are absent.

## Checks

`Tests/test_procfiles.py` compiles the actual formatter with mutable callback
fixtures and verifies field positions, time units, bounds, mount escaping and
live membership updates. `Tests/host_vfs/run.sh` additionally compiles the actual
ProcVFS, POSIX VFS, VM and cgroup implementations, exercising snapshot lifetime,
shared offsets, process-relative lookup, actual mapping changes, live OOM control,
archive-style saved-fd traversal after chroot, O_PATH behavior, nsfs bind identity
and final reclamation. The proc executable regressions cover inode leases,
rename/replacement, unlink, saved proc directories after chroot, memfd images,
inspection permissions and exact heap recovery. Proc root identity checks cover
fresh mounts, stable held handles, separate devices and directory entries.
Namespace handle regressions cover mount root/cwd reset, shared filesystem
rejection, shared descriptor tables, mount ownership cycles, UTS name state,
PID ancestry and future-child selection, dead-init fork failure, and exact
heap recovery after the final descriptor or bind mount closes.
The task-directory regressions exercise the exact
`/proc/<pid>/task/<tid>/ns/net` path used by the pinned netns library, distinct
thread network domains, partial directory reads, wrong-group and stale TIDs,
relative and cwd traversal, inspection policy, and local PID namespace IDs.
`Tests/test_proc_tasks.py` drives the matching real pthread/namespace fixture
in EL0 and verifies exact resource recovery over repeated runs.
It also checks actual root TGID enumeration while a nonleader thread is alive,
short buffers, shared directory cursors, rewind, matching directory/stat inodes,
`waitid(WNOWAIT)` zombie visibility and removal after `waitpid`. Both the ordinary
proc mount and a private PID namespace mount are exercised. The native
`ProcRootTests.swift` additionally checks group identity retention after leader
exit using the real namespace reference-counting implementation.
`Tests/test_namespaces.py` runs the actual namespace cores.
`/bin/go-runtime-test proc` exercises the interfaces from unmodified Go in QEMU.
The guest namespace and nsfs C fixtures test PID/UTS behavior and namespace
handles, creator exit, SCM_RIGHTS, bind mounts and `setns`; compiling a fixture
alone does not establish a passing guest gate. QEMU logs and exact resource
recovery checks are the execution evidence.
