# DevPTS and Unix-98 PTY endpoints

`DevPTS.swift`, `PTYLine.swift`, `Mounts.swift` and the VFS device hooks implement
separate devpts filesystems with real master/slave pairs. The PTY queues and
terminal settings belong to each pair and do not use the PL011 console or its
global UART terminal state.

## Mounts and identity

Each `mount("devpts", ..., "devpts", flags, options)` creates an independent
superblock, directory tree, PTY index space and option set. The Docker default
options `newinstance,ptmxmode=0666,mode=0620,gid=5` are accepted. A destination
held through `O_PATH` and addressed as `/proc/thread-self/fd/N` resolves to its
actual retained mount location, including the path used by runc.

The supported options are `newinstance`, decimal `uid`, `gid` and `max`, and
octal `mode` and `ptmxmode`. The default slave mode is `0600`; the default ptmx
mode is `0000`. Without an explicit uid or gid, each slave takes the filesystem
UID or GID of the task that opens the master. The inode mode comes from the
mount options independently of the caller's umask. Malformed, overflowing and
unknown options return an error before a new mount becomes visible.

Every filesystem has its own device identifier. The public devpts root inode
is 1, the multiplexer and opened master report inode 2 and character device
5:2, and slave inode numbers are their local indices plus 3. Internal VFS
allocation serials remain distinct for generation checks. `statfs` reports
`DEVPTS_SUPER_MAGIC` (`0x1cd1`) and a 1024-byte block size. Proc mount reporting
shows the actual devpts type, mount flags and parsed option values.

Mount creation is transactional. Failed metadata allocation or population
releases the provisional root, names and filesystem slot. Bind mounts and
copied mount namespaces retain the existing filesystem; they do not allocate
another PTY instance. A newly mounted filesystem always has independent state.

## Pair and descriptor lifetime

Opening a devpts `ptmx` device allocates one pair. The master owns a real open
file description; `dup`, fork and SCM_RIGHTS retain that same description.
Opening the unlocked slave creates a separate description attached to the
same pair. `O_PATH` holds inode metadata without allocating a pair or joining
the endpoint set.

The implementation provides `TIOCGPTN`, `TIOCSPTLCK`, `TIOCGPTLCK` and
`TIOCGPTPEER`. A slave begins locked. Peer opens enforce slave permissions,
device-controller policy and the retained mount's `nodev` flag. Ordinary
pathname opens enforce the same checks. Creating a new pair through a read-only
mount is rejected; an already opened character endpoint remains usable.

Master writes feed the slave input discipline, and slave writes feed the master
output queue. Canonical editing, echo, supported raw settings, window-size
state, queue queries and poll/epoll readiness use that pair's data. A blocked
operation reports readiness from its real queues; it does not succeed by
discarding input or fabricating output. Unsupported termios modes and ioctls
return errors.

Closing the last master unlinks the slave name and hangs up the pair. Already
open slave descriptions retain their endpoint and observe hangup. The final
endpoint inode release frees the pair's queues and index. Endpoint pairs pin
their root inode while descriptors pin their real mount paths, so a lazy
unmount can hide the filesystem without invalidating active I/O. After the last
mount, path and endpoint reference is gone, the root and all instance metadata
are reclaimed.

## Bounds and current limits

There are at most 32 allocated PTY pairs across the kernel. An instance may
apply a lower `max` value; the current default is 32. Pair input and output
queues each hold 4096 bytes, with a 1024-byte canonical editing buffer. These
are enforced resource limits, not claims of an unlimited Linux PTY pool.

PTYs currently have no per-process controlling-terminal identity. Opens with
`O_NOCTTY` do not acquire a controlling terminal; automatic acquisition and
`TIOCSCTTY` are not implemented. Session/foreground-group ioctls therefore do
not claim to provide full PTY job control. Window-size state does not imply
foreground-process `SIGWINCH` delivery. Noncanonical `VTIME` and `VMIN` values
above 1 are unsupported. The global console terminal remains a separate
implementation.

## Verification

`Tests/host_vfs/DevPTSMountTests.swift` exercises the exact Docker mount options
and captured descriptor destination, malformed and allocation-failed mount
rollback, filesystem identities, separate PTY index spaces, slave ownership,
instance limits, bind aliases, mount namespace copies, lazy detach with live
I/O and final heap/page recovery. The driver fixture exercises endpoint,
line-discipline, ioctl and readiness behavior.

`User/system/devpts_test.c` and `Tests/test_devpts.py` exercise the actual
embedded kernel through EL0 when built into the guest. A native test or
successful compilation alone does not establish a passing QEMU gate. Docker
acceptance is separately recorded by its real daemon/runtime/container tests.
