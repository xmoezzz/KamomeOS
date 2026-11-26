# UNIX IPC and event notification

Kamome 0.5 implements bounded AF_UNIX stream and sequenced-packet transports,
real SCM_RIGHTS open-description transfer, eventfd, and epoll. The kernel logic is Embedded Swift in
`Sources/UnixSockets.swift` and `Sources/EventQueue.swift`. These objects are VFS
descriptors: `read`, `write`, `readv`, `writev`, `close`, `dup`, `fcntl`, `fork`,
close-on-exec, `poll`, and `select` use the same underlying objects.

This IPC foundation is used by the tested upstream Wayland protocol path and
the real bounded Docker lifecycle described in [DOCKER.md](DOCKER.md). A modern
Wayland compositor and systemd still need additional kernel interfaces and
drivers. No unsupported operation is reported as successfully implemented
merely to let startup proceed.

## Implemented interfaces

| Interface | Behavior |
|---|---|
| `socket`, `socketpair` | AF_UNIX, SOCK_STREAM or SOCK_SEQPACKET, protocol 0; atomic NONBLOCK/CLOEXEC flags |
| `bind` | Filesystem pathname, Linux abstract byte-string address, address-length-only autobind |
| `listen`, `connect`, `accept`, `accept4` | Actual connection queues, bounded backlog, EAGAIN under queue pressure, independent accepted descriptors |
| `getsockname`, `getpeername` | Snapshot addresses; length reports the actual required size even when output is truncated |
| `sendmsg`, `recvmsg` | Scatter/gather at the syscall boundary, ordered streams or preserved packet records, SCM_RIGHTS |
| `sendto`, `recvfrom` | Connected stream operation without sending to an explicit alternate destination |
| `shutdown` | Independent read/write shutdown; read shutdown preserves already queued bytes/rights, then returns EOF |
| `getsockopt` | SO_REUSEADDR, SO_KEEPALIVE, SO_TYPE, SO_ERROR, SO_SNDBUF, SO_RCVBUF, SO_SNDLOWAT, SO_RCVLOWAT, SO_ACCEPTCONN, SO_PROTOCOL, SO_DOMAIN, SO_PEERCRED |
| `eventfd2` | Shared 64-bit counter, semaphore mode, NONBLOCK/CLOEXEC, overflow backpressure |
| `epoll_create1`, `epoll_ctl`, `epoll_pwait`, `epoll_pwait2` | Level readiness, edge readiness, one-shot rearming, timeout and temporary signal-mask integration; timerfd interests use the same event machinery |
| `FIONREAD` | Current queued socket bytes |

The socket layer never blocks inside VFS. Empty reads/accepts, a full connection
queue, a full receive byte ring, or a full message record ring return `-EAGAIN`.
The syscall/process layer retains a continuation for a blocking descriptor and
retries it when scheduling. NONBLOCK and MSG_DONTWAIT return immediately. Partial
transfers are valid stream transfers; callers must loop when transferring an
entire application message.

SOCK_SEQPACKET keeps each send as one record, including empty records. A send
that cannot fit returns EAGAIN without inserting a partial record; an oversized
record returns EMSGSIZE. Receiving with a smaller buffer discards the remainder
of that record and reports MSG_TRUNC, while MSG_PEEK leaves it queued. Input
MSG_TRUNC returns the full record length, including the zero-buffer probe used
by runc. A zero-byte read still follows ordinary read semantics; recvmsg is the
record-aware interface for consuming an empty packet. These paths are exercised
by [`Tests/host_vfs/SeqpacketTests.swift`](../Tests/host_vfs/SeqpacketTests.swift)
and the actual [`User/system/seqpacket_test.c`](../User/system/seqpacket_test.c).

The implementation supports MSG_PEEK, MSG_DONTWAIT, MSG_NOSIGNAL, and
MSG_CMSG_CLOEXEC in the relevant directions. SIGPIPE is delivered by the syscall
layer when a write fails with EPIPE unless MSG_NOSIGNAL is set.

## Descriptor ownership

SCM_RIGHTS transfers references to **open descriptions**, not copied integer fd
numbers. The recipient gets free slots in its own descriptor table. File offsets
and status flags remain shared exactly as with `dup`; close-on-exec belongs to
each new fd slot. Closing or unlinking the sender's file after a successful send
does not invalidate the queued reference.

The first consumed byte of a queued send carries that send's ancillary rights.
Partial subsequent reads do not repeat the rights. MSG_PEEK duplicates receiver
descriptors without removing the queued reference. MSG_CMSG_CLOEXEC applies
FD_CLOEXEC atomically when the recipient's slots are installed. If the receiver
does not provide sufficient control space or has too few free descriptor slots,
the fitting descriptors are installed, the rest are released, and MSG_CTRUNC is
set. Ordinary `read` consumes the bytes and releases ancillary rights because it
has no control buffer.

The syscall wrapper validates every output range it will write before receiving
bytes or installing descriptors. Invalid receive buffers therefore cannot consume
queued data or leak newly installed rights. All passing descriptors are validated
before sending any bytes or retaining any references.

One `sendmsg` accepts up to 253 SCM_RIGHTS entries, matching Linux's
`SCM_MAX_FD`, including repeated references to the same open description. The
limit applies to the sum across all ancillary headers in that message. This is
independent of the receiver's descriptor table (64 slots normally, 256 in the
desktop profile): a larger valid transfer
can be received with `MSG_CTRUNC`, and every reference that does not fit is
released. The AArch64 wrapper accepts both `CMSG_LEN` and padded `CMSG_SPACE`;
253 descriptors require 1028 data/header bytes or 1032 padded bytes.

The actual EL0 fixture in [`User/ipc_test.c`](../User/ipc_test.c) covers 17-entry
unpadded and padded headers, 28 entries split across two headers and two iovecs,
simultaneous peek/receive aliases with shared offsets, the 253/254 boundary,
receiver-table exhaustion, short control buffers, invalid final descriptors,
queue pressure and 253-edge socket cycles. [`Tests/test_ipc.py`](../Tests/test_ipc.py)
requires its markers and exact page, heap and process recovery on both cycles;
[`SCMRightsBatchTests.swift`](../Tests/host_vfs/SCMRightsBatchTests.swift) checks
the corresponding VFS reference ownership directly.

Reference counting alone cannot reclaim a socket descriptor queued through its
own socket, or a cycle of sockets queued through each other. Kamome tracks the
number of in-flight references on each open description. Ordinary fd references
are roots; queued rights and pending listener accept entries are edges. A bounded
mark traversal identifies otherwise unreachable cycles and releases their queued
edges. The collector runs with interrupts masked on this single-core kernel and
removes graph edges before decrementing references, including recursive closes.
Tests cover self cycles, mutual cycles, a cycle containing an eventfd, and a
listener retained through an unaccepted connection's queued rights.

## Socket and address lifetime

An unbound socket and a socketpair endpoint have a two-byte AF_UNIX address.
Abstract addresses retain all supplied bytes, including interior NULs; the name
is removed on final open-description close. Autobind derives a unique abstract
name from the inode serial. Its generated name format is specific to Kamome;
applications must use the returned address and length rather than assume Linux's
five-hex-digit generation format.

A pathname creates a socket inode in the ordinary hierarchical filesystem. Its
mode reflects the caller's umask. Closing the listener leaves this inode until
unlink, and connecting to the closed endpoint returns ECONNREFUSED. An already
accepted connection remains usable after listener close. Closing a listener
releases all still-unaccepted endpoints. `open` cannot turn a socket pathname into
an ordinary file descriptor.

SO_PEERCRED snapshots process identity and actual effective UID/GID when a
pair/connection is established. PID reporting uses the caller's namespace
visibility; credentials are retained with the connection. Address
snapshots survive peer close. Socket endpoint peers are weak references so a
closed peer cannot create an otherwise uncollectable ownership cycle.

## Event behavior

An eventfd read returns one 64-bit value. Normal mode atomically resets the
counter; semaphore mode returns one and decrements it. An empty counter returns
EAGAIN. Writing UINT64_MAX returns EINVAL, and a write that would exceed
UINT64_MAX-1 returns EAGAIN. Poll readability/writability reflects this actual
counter state.

An epoll interest is keyed by the fd supplied at registration, the open
description, and that description's allocation generation. Closing the original
fd while a duplicate remains open leaves the old interest alive. Reusing the fd
number for a different object cannot redirect or delete that interest. Final
description close removes it. Epoll interests are weak references and do not keep
sockets or eventfds alive.

Level-triggered interests remain ready until the underlying condition clears.
Edge-triggered interests latch changes in readiness, and one-shot interests stay
disarmed until EPOLL_CTL_MOD. VFS mutations refresh the readiness state; the
scheduler refreshes it after servicing the UART. Returned events are selected
round-robin when the caller's output array is smaller than the ready set. An
epoll descriptor is itself readable by poll when it has an event to return.

Netlink, POSIX message queues and PTY master/slave endpoints also register their
real readiness sources with epoll. Queue transitions and endpoint lifetime
refresh those interests, so Go's ordinary poller can implement actual waits and
deadlines. Regular files and O_PATH descriptors do not acquire fabricated
readiness support. [`Tests/host_vfs/EpollObjectTests.swift`](../Tests/host_vfs/EpollObjectTests.swift)
checks netlink/MQ edges, saturation, one-shot rearming, descriptor reuse and
exhausted-watch recovery; the DevPTS fixture checks actual endpoint queues.

The AArch64 event structure is **16 bytes**, with the 64-bit user data at byte
offset 8. Using x86-64's packed 12-byte structure here would corrupt event arrays.
The native tests and guest test both assert the target layout.

## Explicit bounds and remaining work

| Resource | Current bound |
|---|---:|
| Descriptor slots per fd table; CLONE_FILES shares a table | 64 normally; 256 in the desktop profile |
| Global open descriptions | 256 normally; 1024 in the desktop profile |
| Global VFS nodes | 512 normally; 8192 in the desktop profile |
| Receive bytes per socket endpoint | 16 KiB |
| Queued send records per endpoint | 32 |
| Queued accepted connections per listener | At most 32; additionally limited by global OFDs/nodes |
| SCM_RIGHTS entries per send, including repeated open descriptions | 253 (Linux SCM_MAX_FD) |
| Iovec entries per message syscall | 16 |
| Payload copied by a single syscall attempt | At most 16 KiB; a larger stream transfer can return short |
| Epoll interests per instance | 64 normally; 256 in the desktop profile |
| Poll entries per call / select descriptor range | Normal: 64 / 0–63; desktop: 256 / 0–255 |
| sockaddr_un storage | 110 bytes |
| Pathname socket name | At most 107 bytes plus NUL; general VFS components allow at most 127 bytes |
| Regular file size / memfd size | 128 MiB / 16 MiB |

The separate [`InternetSockets.swift`](../Sources/InternetSockets.swift) module
implements IPv4 loopback streams. External networking, AF_INET6 and general
datagram transport remain unavailable. This IPC transport does not implement
SCM_CREDENTIALS/SO_PASSCRED, MSG_WAITALL, out-of-band data, adjustable
socket timeouts or buffer sizes, nested epoll, EPOLLEXCLUSIVE, or EPOLLWAKEUP.
Unsupported families/types/options are reported with the relevant error, not an
inert success. Timerfd is implemented separately in `Sources/TimerFD.swift`, and
memfd/sealing/shared mappings in `Sources/MemoryFiles.swift` and
`Sources/VirtualMemory.swift`. Those memory files can pass through SCM_RIGHTS
without any transport-specific special case. POSIX message queues, bounded
namespaces/mounts and the devices controller are implemented separately; their
existence does not certify complete Docker execution. Remaining work includes
signalfd, external network interfaces, DNS, full Linux controller/namespace
coverage, and DRM/KMS/input drivers. Current container acceptance is in
[DOCKER.md](DOCKER.md), and PTY limits are in [DEVPTS.md](DEVPTS.md).

## Why Wayland needs this

The official Wayland wire protocol specifies a UNIX domain stream socket. Its
`fd` arguments are delivered through `msg_control`, in the same descriptor order
as the protocol messages. Ancillary descriptors can accompany any stream byte,
including a header, and clients/compositors must buffer until complete messages
are available. This implementation supplies ordered streams and descriptor
ownership; it does not impose application message boundaries on the protocol.

Useful primary references:

- [Wayland protocol and wire format](https://wayland.pages.freedesktop.org/wayland.freedesktop.org/docs/book/Protocol.html)
- [Linux man-pages: unix(7), address and SCM_RIGHTS semantics](https://www.man7.org/linux/man-pages/man7/unix.7.html)
- [Linux man-pages: eventfd(2)](https://man7.org/linux/man-pages/man2/eventfd.2.html)
- [Linux man-pages: epoll(7)](https://man7.org/linux/man-pages/man7/epoll.7.html)
- [Linux UAPI eventpoll.h](https://github.com/torvalds/linux/blob/master/include/uapi/linux/eventpoll.h)

## Verification

`Tests/host_vfs/run.sh` compiles the production Swift IPC implementation with the
existing host heap/UART shims. It checks reference lifetime, allocation rollback,
ring pressure, endpoint/descriptor cycles, event state transitions, and the
target AArch64 wire layout along with the existing VFS/TTY suite.

`User/ipc_test.c` is an actual static AArch64 EL0 program embedded at
`/bin/ipc-test`. `Tests/test_ipc.py` boots the actual kernel in QEMU system mode,
runs that program twice by default, and requires exact recovery of kernel heap,
physical page, and process accounting after each run. It exercises syscall
marshalling, scatter/gather I/O, blocking operations across fork, fd passing,
argument faults, and event notification. Passing results must be recorded from
an actual execution; source presence alone is not a passed integration test.
