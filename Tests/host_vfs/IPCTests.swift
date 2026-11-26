// Native tests execute the production IPC code with the same 64-bit ABI values
// as the guest. Real EL0 syscall marshalling/blocking is tested by test_ipc.py.

func ipcAddress(_ name: String, abstract: Bool = false) -> [UInt8] {
    [1, 0] + (abstract ? [0] + Array(name.utf8) : Array(name.utf8) + [0])
}
func ipcBind(_ context: Context, _ fd: Int32, _ address: [UInt8]) -> Int64 {
    address.withUnsafeBufferPointer { POSIXVFS.bindSocket(context, fd: fd, address: $0.baseAddress!, count: $0.count) }
}
func ipcConnect(_ context: Context, _ fd: Int32, _ address: [UInt8], owner: Int32 = 42) -> Int64 {
    address.withUnsafeBufferPointer { POSIXVFS.connectSocket(context, fd: fd, address: $0.baseAddress!, count: $0.count, owner: owner) }
}
func ipcSocket(_ context: Context, owner: Int32 = 41) -> Int32 {
    Int32(POSIXVFS.socket(context, domain: 1, type: 1 | 0x800, protocol: 0, owner: owner))
}
func ipcPair(_ context: Context) -> (Int32, Int32) {
    expect(POSIXVFS.socketPair(context, domain: 1, type: 1 | 0x80800, protocol: 0, owner: 40, output: pipeBuffer) == 0, "socketpair")
    return (pipeBuffer[0], pipeBuffer[1])
}
func ipcSend(_ context: Context, _ fd: Int32, _ value: String, rights: [Int32] = [], flags: UInt32 = 0) -> Int64 {
    let bytes = Array(value.utf8)
    return bytes.withUnsafeBytes { payload in
        rights.withUnsafeBufferPointer {
            POSIXVFS.sendMessage(context, fd: fd, buffer: payload.baseAddress!, count: payload.count,
                                flags: flags, rights: $0.baseAddress, rightsCount: $0.count)
        }
    }
}
func ipcReceive(_ context: Context, _ fd: Int32, count: Int = 16384, capacity: Int = 16,
                flags: UInt32 = 0) -> (Int64, String, [Int32], UInt32) {
    let rights = UnsafeMutablePointer<Int32>.allocate(capacity: 16)
    defer { rights.deallocate() }
    var received = 0, resultFlags: UInt32 = 0
    let result = POSIXVFS.receiveMessage(context, fd: fd, buffer: buffer, count: count, flags: flags,
                                         rights: rights, rightsCapacity: capacity, rightsCount: &received, messageFlags: &resultFlags)
    let text = result > 0 ? String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(result)), as: UTF8.self) : ""
    return (result, text, Array(UnsafeBufferPointer(start: rights, count: received)), resultFlags)
}

func runUnixNetworkChecks() {
    expect(NetworkNamespaces.initialize(), "UNIX network namespace fixture initialized")
    let heap = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    let oldTID = hostCurrentTID, oldNamespaces = hostNamespaces
    hostCurrentTID = 1901; hostNamespaces = TaskNamespaces()
    let address = ipcAddress("netns-shared-name", abstract: true)
    let rootListener = ipcSocket(c), inherited = ipcSocket(c)
    expect(ipcBind(c, rootListener, address) == 0 && POSIXVFS.listenSocket(c, fd: rootListener, backlog: 3) == 0,
        "root network namespace abstract listener")
    let pathname = ipcAddress("/tmp/netns-pathname")
    let pathListener = ipcSocket(c)
    expect(ipcBind(c, pathListener, pathname) == 0 && POSIXVFS.listenSocket(c, fd: pathListener, backlog: 3) == 0,
        "root network namespace pathname listener")
    let network = NetworkNamespaces.create()!
    hostNamespaces.network = network
    let isolated = ipcSocket(c), secondListener = ipcSocket(c), collision = ipcSocket(c)
    expect(ipcConnect(c, isolated, address) == -111,
        "new network namespace cannot reach another namespace's abstract name")
    expect(ipcBind(c, secondListener, address) == 0 && ipcBind(c, collision, address) == -98
        && POSIXVFS.listenSocket(c, fd: secondListener, backlog: 3) == 0,
        "identical abstract names coexist across namespaces and collide within one")
    expect(ipcConnect(c, inherited, address) == 0 && ipcConnect(c, isolated, address) == 0,
        "socket creation namespace continues selecting the listener after caller changes namespace")
    var length = 0
    let firstAccepted = Int32(POSIXVFS.acceptSocket(c, fd: rootListener, flags: 0,
        address: nil, capacity: 0, addressLength: &length))
    let secondAccepted = Int32(POSIXVFS.acceptSocket(c, fd: secondListener, flags: 0,
        address: nil, capacity: 0, addressLength: &length))
    expect(firstAccepted >= 0 && secondAccepted >= 0
        && write(c, inherited, "root") == 4 && read(c, firstAccepted, 4).1 == "root"
        && write(c, isolated, "private") == 7 && read(c, secondAccepted, 7).1 == "private",
        "isolated abstract connections transport bytes only to their own listener")
    let pathClient = ipcSocket(c)
    expect(ipcConnect(c, pathClient, pathname) == 0, "pathname UNIX sockets remain reachable through a shared filesystem")
    let pathAccepted = Int32(POSIXVFS.acceptSocket(c, fd: pathListener, flags: 0,
        address: nil, capacity: 0, addressLength: &length))
    let acceptedNode = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(c, fd: pathAccepted)!].node)
    expect(POSIXVFS.socketState(acceptedNode).pointee.network == 0
        && write(c, pathClient, "cross") == 5 && read(c, pathAccepted, 5).1 == "cross",
        "accepted pathname endpoint retains the listener's namespace")
    NetworkNamespaces.release(network)
    expect(NetworkNamespaces.valid(network), "live sockets retain a network namespace after its task leaves")
    hostCurrentTID = oldTID; hostNamespaces = oldNamespaces
    for fd in [rootListener, inherited, pathListener, isolated, secondListener, collision,
               firstAccepted, secondAccepted, pathClient, pathAccepted] {
        expect(POSIXVFS.close(c, fd: fd) == 0, "close network namespace UNIX socket")
    }
    expect(!NetworkNamespaces.valid(network), "final socket closes reclaim the network namespace")
    expect(unlink(c, "/tmp/netns-pathname") == 0, "remove cross-namespace pathname socket")
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap, "network-isolated UNIX socket fixture reclaims exact heap baseline")
}

func runIPCChecks(_ c: Context) {
    let baseline = Heap.currentBytes
    expect(POSIXVFS.socket(c, domain: 10, type: 1, protocol: 0, owner: 1) == -97, "AF_INET6 explicitly unsupported")
    expect(POSIXVFS.socket(c, domain: 1, type: 2, protocol: 0, owner: 1) == -94, "SOCK_DGRAM explicitly unsupported")
    expect(POSIXVFS.socket(c, domain: 1, type: 1, protocol: 99, owner: 1) == -93, "socket protocol validation")
    Heap.failAfter = 0
    expect(ipcSocket(c) == -12, "socket ENOMEM rollback")
    Heap.failAfter = 1
    expect(POSIXVFS.socketPair(c, domain: 1, type: 1, protocol: 0, owner: 1, output: pipeBuffer) == -12, "second socket allocation rollback")
    Heap.failAfter = -1
    expect(Heap.currentBytes == baseline, "socketpair allocation failure leak check")
    do {
        let (a, b) = ipcPair(c)
        expect(POSIXVFS.fcntl(c, fd: a, command: 1, argument: 0) == 1 && POSIXVFS.isNonBlocking(c, fd: b), "socketpair CLOEXEC/NONBLOCK")
        expect(read(c, a, 1).0 == -11 && POSIXVFS.poll(c, fd: a, events: 5) == 4, "empty socket readiness")
        expect(write(c, a, "abcdef") == 6 && POSIXVFS.poll(c, fd: b, events: 5) == 5, "bidirectional stream readiness")
        expect(ipcReceive(c, b, count: 3, flags: 2).1 == "abc", "MSG_PEEK bytes")
        expect(read(c, b, 2).1 == "ab" && read(c, b, 4).1 == "cdef", "stream partial receive")
        expect(POSIXVFS.pread(c, fd: a, buffer: buffer, count: 1, offset: 0) == -29 && POSIXVFS.seek(c, fd: a, offset: 0, whence: 0) == -29, "socket positional IO rejected")
        for i in 0..<POSIXVFS.socketCapacity { buffer.storeBytes(of: UInt8(i % 251), toByteOffset: i, as: UInt8.self) }
        expect(POSIXVFS.write(c, fd: a, buffer: UnsafeRawPointer(buffer), count: POSIXVFS.socketCapacity) == Int64(POSIXVFS.socketCapacity), "fill socket byte ring")
        expect(write(c, a, "x") == -11 && POSIXVFS.poll(c, fd: a, events: 4) == 0, "full socket backpressure")
        expect(read(c, b, 20).0 == 20 && write(c, a, "z") == 1, "socket ring frees space")
        expect(read(c, b, POSIXVFS.socketCapacity).0 == Int64(POSIXVFS.socketCapacity - 20) && read(c, b, 1).1 == "z", "socket ring wrap drain")
        for _ in 0..<POSIXVFS.socketQueueCapacity { expect(write(c, a, "x") == 1, "fill stream record ring") }
        expect(write(c, a, "x") == -11, "record pressure EAGAIN")
        for _ in 0..<POSIXVFS.socketQueueCapacity { expect(read(c, b, 1).1 == "x", "drain stream record ring") }
        expect(POSIXVFS.shutdownSocket(c, fd: a, how: 1) == 0 && read(c, b, 1).0 == 0, "SHUT_WR EOF")
        expect(write(c, a, "x") == -32 && write(c, b, "y") == 1 && read(c, a, 1).1 == "y", "half-close preserves opposite direction")
        expect(POSIXVFS.poll(c, fd: b, events: 0x2001) & 0x2001 == 0x2001, "RDHUP readiness")
        expect(POSIXVFS.close(c, fd: a) == 0 && write(c, b, "x") == -32, "peer close EPIPE")
        expect(POSIXVFS.poll(c, fd: b, events: 0) & 0x10 != 0 && POSIXVFS.close(c, fd: b) == 0, "peer close HUP cleanup")
    }
    do {
        let address = ipcAddress("/tmp/ipc-native")
        let listener = ipcSocket(c, owner: 71), client = ipcSocket(c, owner: 72), blocked = ipcSocket(c)
        expect(ipcBind(c, listener, address) == 0 && ipcBind(c, blocked, address) == -98, "pathname bind collision")
        expect(stat(c, "/tmp/ipc-native") == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o140000, "socket inode stat")
        expect(vopen(c, "/tmp/ipc-native") == -6, "socket pathname not openable")
        expect(POSIXVFS.listenSocket(c, fd: listener, backlog: 1, owner: 73) == 0, "listen bounded backlog")
        expect(ipcConnect(c, client, address, owner: 72) == 0 && ipcConnect(c, blocked, address) == -11, "backlog causes retry")
        expect(POSIXVFS.poll(c, fd: listener, events: 1) == 1, "listener readiness")
        var length = 0
        let accepted = Int32(POSIXVFS.acceptSocket(c, fd: listener, flags: 0x80800, address: buffer.assumingMemoryBound(to: UInt8.self), capacity: 110, addressLength: &length))
        expect(accepted >= 3 && length == 2, "accept unnamed client address")
        expect(POSIXVFS.isNonBlocking(c, fd: accepted) && POSIXVFS.fcntl(c, fd: accepted, command: 1, argument: 0) == 1, "accept4 flags")
        expect(POSIXVFS.acceptSocket(c, fd: listener, flags: 0, address: nil, capacity: 0, addressLength: &length) == -11, "empty accept EAGAIN")
        expect(POSIXVFS.nameSocket(c, fd: client, peer: true, address: buffer.assumingMemoryBound(to: UInt8.self), capacity: 2, addressLength: &length) == 0 && length == address.count, "getpeername truncation returns actual length")
        expect(POSIXVFS.socketOption(c, fd: client, level: 1, option: 17, value: buffer, capacity: 12, length: &length) == 0 && length == 12 && buffer.load(as: Int32.self) == 73, "SO_PEERCRED listen-time server snapshot")
        expect(POSIXVFS.socketOption(c, fd: accepted, level: 1, option: 17, value: buffer, capacity: 12, length: &length) == 0 && buffer.load(as: Int32.self) == 72, "SO_PEERCRED client snapshot")
        expect(write(c, client, "request") == 7 && read(c, accepted, 7).1 == "request", "accepted endpoint IO")
        expect(POSIXVFS.close(c, fd: listener) == 0 && ipcConnect(c, blocked, address) == -111, "closed pathname refuses connect")
        expect(ipcBind(c, blocked, address) == -98 && unlink(c, "/tmp/ipc-native") == 0, "pathname survives listener close until unlink")
        expect(POSIXVFS.close(c, fd: client) == 0 && POSIXVFS.close(c, fd: accepted) == 0 && POSIXVFS.close(c, fd: blocked) == 0, "listener cleanup")
    }
    do {
        let address: [UInt8] = [1, 0, 0, 97, 0, 98]
        let listener = ipcSocket(c), second = ipcSocket(c), client = ipcSocket(c)
        expect(ipcBind(c, listener, address) == 0 && ipcBind(c, second, address) == -98, "binary abstract name collision")
        expect(POSIXVFS.listenSocket(c, fd: listener, backlog: 4) == 0 && ipcConnect(c, client, address) == 0, "abstract connect")
        expect(POSIXVFS.close(c, fd: listener) == 0 && read(c, client, 1).0 == 0, "listener close discards queued accepts")
        expect(ipcBind(c, second, address) == 0, "abstract name released at final close")
        expect(POSIXVFS.close(c, fd: second) == 0 && POSIXVFS.close(c, fd: client) == 0, "abstract cleanup")
    }
    do {
        let (a, b) = ipcPair(c)
        let event = Int32(POSIXVFS.eventFD(c, initial: 5, flags: 0))
        expect(ipcSend(c, a, "queued", rights: [event]) == 6 && POSIXVFS.close(c, fd: event) == 0, "SHUT_RD queued rights setup")
        expect(POSIXVFS.shutdownSocket(c, fd: b, how: 0) == 0 && ipcSend(c, a, "later") == -32, "SHUT_RD prevents new peer writes")
        let queued = ipcReceive(c, b, flags: 0x40000000)
        expect(queued.1 == "queued" && queued.2.count == 1 && queued.3 & 0x40000000 != 0, "SHUT_RD preserves queued bytes and rights")
        expect(read(c, queued.2[0], 8).0 == 8 && buffer.load(as: UInt64.self) == 5, "queued right remains live after read shutdown")
        expect(read(c, b, 1).0 == 0 && POSIXVFS.close(c, fd: queued.2[0]) == 0, "SHUT_RD reaches EOF after draining")
        expect(POSIXVFS.close(c, fd: a) == 0 && POSIXVFS.close(c, fd: b) == 0, "SHUT_RD cleanup")
    }
    do {
        let automatic = ipcSocket(c), blocker = ipcSocket(c), client = ipcSocket(c)
        expect(automatic >= 3 && blocker >= 3 && client >= 3, "autobind collision socket setup")
        expect(POSIXVFS.fstat(c, fd: automatic, buffer: statBuffer) == 0, "autobind serial lookup")
        let serial = String(statBuffer.load(fromByteOffset: 8, as: UInt64.self), radix: 16)
        let occupied: [UInt8] = [1, 0, 0] + Array((String(repeating: "0", count: 16 - serial.count) + serial).utf8)
        expect(ipcBind(c, blocker, occupied) == 0 && POSIXVFS.listenSocket(c, fd: blocker, backlog: 1) == 0, "explicit bind reserves autobind candidate")
        expect(ipcBind(c, automatic, [1, 0]) == 0, "autobind probes past existing abstract name")
        var length = 0
        expect(POSIXVFS.nameSocket(c, fd: automatic, peer: false, address: buffer.assumingMemoryBound(to: UInt8.self), capacity: 110, addressLength: &length) == 0 && length == 19, "autobind returns selected address")
        let selected = Array(UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: length))
        expect(selected != occupied, "autobind never aliases explicit live binding")
        expect(POSIXVFS.listenSocket(c, fd: automatic, backlog: 1) == 0 && ipcConnect(c, client, selected) == 0, "connect resolves autobind's distinct listener")
        expect(POSIXVFS.poll(c, fd: blocker, events: 1) == 0 && POSIXVFS.poll(c, fd: automatic, events: 1) == 1, "autobind collision does not misroute connection")
        expect(POSIXVFS.close(c, fd: client) == 0 && POSIXVFS.close(c, fd: automatic) == 0 && POSIXVFS.close(c, fd: blocker) == 0, "autobind collision cleanup")
    }
    do {
        let (a, b) = ipcPair(c)
        let file = Int32(vopen(c, "/tmp/ipc-rights", 0x42))
        expect(write(c, file, "shared-data") == 11 && POSIXVFS.seek(c, fd: file, offset: 0, whence: 0) == 0 && unlink(c, "/tmp/ipc-rights") == 0, "SCM unlinked file setup")
        expect(ipcSend(c, a, "payload", rights: [file, -1]) == -9 && read(c, b, 1).0 == -11, "bad SCM fd leaves stream untouched")
        expect(ipcSend(c, a, "payload", rights: [file]) == 7 && POSIXVFS.close(c, fd: file) == 0, "SCM retains sender-closed OFD")
        let peek = ipcReceive(c, b, count: 3, flags: 2 | 0x40000000)
        expect(peek.1 == "pay" && peek.2.count == 1, "SCM peek duplicates fd without consuming")
        let message = ipcReceive(c, b, count: 2, flags: 0x40000000)
        expect(message.1 == "pa" && message.2.count == 1, "SCM first partial receive gets fd")
        let transferred = message.2[0], peekFD = peek.2[0]
        expect(POSIXVFS.fcntl(c, fd: transferred, command: 1, argument: 0) == 1, "MSG_CMSG_CLOEXEC per fd")
        expect(read(c, peekFD, 6).1 == "shared" && read(c, transferred, 5).1 == "-data", "SCM passes shared open description offset")
        let rest = ipcReceive(c, b)
        expect(rest.1 == "yload" && rest.2.isEmpty, "SCM not repeated after first consumed byte")
        expect(POSIXVFS.close(c, fd: peekFD) == 0 && POSIXVFS.close(c, fd: transferred) == 0, "SCM transferred file cleanup")
        let event = Int32(POSIXVFS.eventFD(c, initial: 3, flags: 0))
        expect(ipcSend(c, a, "trunc", rights: [event, event]) == 5 && POSIXVFS.close(c, fd: event) == 0, "SCM duplicate rights setup")
        let truncated = ipcReceive(c, b, capacity: 1)
        expect(truncated.2.count == 1 && truncated.3 & 8 != 0, "MSG_CTRUNC closes excess rights")
        expect(read(c, truncated.2[0], 8).0 == 8 && buffer.load(as: UInt64.self) == 3 && POSIXVFS.close(c, fd: truncated.2[0]) == 0, "passed eventfd identity")
        let dropped = Int32(POSIXVFS.eventFD(c, initial: 0, flags: 0))
        expect(ipcSend(c, a, "discard", rights: [dropped]) == 7 && POSIXVFS.close(c, fd: dropped) == 0 && read(c, b, 7).1 == "discard", "ordinary read discards ancillary references")
        expect(POSIXVFS.close(c, fd: a) == 0 && POSIXVFS.close(c, fd: b) == 0, "SCM pair cleanup")
    }
    // A descriptor sent to its own socket, mutually sent descriptors, and an
    // unaccepted server/listener cycle must all be reclaimed on ordinary close.
    for cycle in 0..<3 {
        let before = Heap.currentBytes
        let (a, b) = ipcPair(c)
        expect(ipcSend(c, a, "cycle", rights: [b]) == 5, "self-queued socket right")
        if cycle == 1 { expect(ipcSend(c, b, "cycle", rights: [a]) == 5, "mutual socket right") }
        if cycle == 2 {
            let event = Int32(POSIXVFS.eventFD(c, initial: 0, flags: 0))
            expect(ipcSend(c, a, "child", rights: [event]) == 5 && POSIXVFS.close(c, fd: event) == 0, "cycle owns ordinary fd")
        }
        expect(POSIXVFS.close(c, fd: a) == 0 && POSIXVFS.close(c, fd: b) == 0, "cycle external roots removed")
        expect(Heap.currentBytes == before, "SCM cycle garbage collection")
    }
    do {
        let before = Heap.currentBytes
        let listener = ipcSocket(c), client = ipcSocket(c), address = ipcAddress("listener-cycle", abstract: true)
        expect(ipcBind(c, listener, address) == 0 && POSIXVFS.listenSocket(c, fd: listener, backlog: 1) == 0 && ipcConnect(c, client, address) == 0, "unaccepted cycle setup")
        expect(ipcSend(c, client, "cycle", rights: [listener]) == 5, "listener retained by pending child")
        expect(POSIXVFS.close(c, fd: client) == 0 && POSIXVFS.close(c, fd: listener) == 0 && Heap.currentBytes == before, "listener/SCM mixed cycle collection")
    }
    do {
        let event = Int32(POSIXVFS.eventFD(c, initial: 2, flags: 0x80801))
        expect(event >= 3 && POSIXVFS.isNonBlocking(c, fd: event), "eventfd semaphore creation")
        expect(read(c, event, 7).0 == -22 && read(c, event, 8).0 == 8 && buffer.load(as: UInt64.self) == 1, "eventfd read size and semaphore")
        expect(read(c, event, 8).0 == 8 && buffer.load(as: UInt64.self) == 1 && read(c, event, 8).0 == -11, "eventfd semaphore drains")
        buffer.storeBytes(of: UInt64.max, as: UInt64.self)
        expect(POSIXVFS.write(c, fd: event, buffer: UnsafeRawPointer(buffer), count: 8) == -22, "eventfd rejects UINT64_MAX")
        buffer.storeBytes(of: UInt64.max - 1, as: UInt64.self)
        expect(POSIXVFS.write(c, fd: event, buffer: UnsafeRawPointer(buffer), count: 8) == 8 && POSIXVFS.poll(c, fd: event, events: 5) == 1, "eventfd saturation readiness")
        buffer.storeBytes(of: UInt64(1), as: UInt64.self)
        expect(POSIXVFS.write(c, fd: event, buffer: UnsafeRawPointer(buffer), count: 8) == -11 && POSIXVFS.close(c, fd: event) == 0, "eventfd overflow EAGAIN")
    }
    runEpollChecks(c)
    expect(Heap.currentBytes == baseline, "IPC buffers, inflight references and watches all reclaimed")
}

func runEpollChecks(_ c: Context) {
    let epoll = Int32(POSIXVFS.epollCreate(c, flags: 0x80000))
    let event = Int32(POSIXVFS.eventFD(c, initial: 0, flags: 0x800))
    expect(epoll >= 3 && event >= 3, "epoll create")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: event, events: 1, data: 0x1122334455667788) == 0, "epoll ADD eventfd")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: event, events: 1, data: 0) == -17, "epoll duplicate EEXIST")
    expect(POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 4, buffer: buffer) == 0, "epoll empty ready set")
    buffer.storeBytes(of: UInt64(4), as: UInt64.self)
    expect(POSIXVFS.write(c, fd: event, buffer: UnsafeRawPointer(buffer), count: 8) == 8, "eventfd wakes epoll")
    expect(POSIXVFS.poll(c, fd: epoll, events: 1) == 1, "epoll fd itself pollable")
    expect(POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 4, buffer: buffer) == 1 && buffer.load(as: UInt32.self) == 1 && buffer.load(fromByteOffset: 4, as: UInt32.self) == 0 && buffer.load(fromByteOffset: 8, as: UInt64.self) == 0x1122334455667788, "AArch64 epoll event layout")
    expect(POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 1, "level readiness repeats")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: event, events: 0x80000001, data: 123) == 0, "epoll MOD ET")
    expect(POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 1 && POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 0, "ET delivers once while ready")
    expect(read(c, event, 8).0 == 8, "drain ET event")
    buffer.storeBytes(of: UInt64(1), as: UInt64.self)
    expect(POSIXVFS.write(c, fd: event, buffer: UnsafeRawPointer(buffer), count: 8) == 8 && POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 1, "ET relatches readiness transition")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: event, events: 0x40000001, data: 456) == 0, "epoll MOD ONESHOT")
    expect(POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 1 && POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 0, "ONESHOT disarms")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: event, events: 1, data: 789) == 0, "ONESHOT MOD rearms")
    let copy = Int32(POSIXVFS.dup(c, oldFD: event))
    expect(POSIXVFS.close(c, fd: event) == 0, "close watched fd retains dup")
    let replacement = Int32(POSIXVFS.eventFD(c, initial: 0, flags: 0))
    expect(replacement == event && POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 1, "epoll key is OFD plus original fd")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 2, fd: replacement, events: 0, data: 0) == -2, "reused number does not delete old OFD watch")
    expect(POSIXVFS.close(c, fd: copy) == 0 && POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 0, "last OFD close removes watch")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: replacement, events: 1, data: 999) == 0, "reused OFD generation can be watched")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: epoll, events: 1, data: 0) == -22, "epoll self cycle rejected")
    let nested = Int32(POSIXVFS.epollCreate(c, flags: 0))
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: nested, events: 1, data: 0) == -95, "nested epoll explicit limit")
    expect(POSIXVFS.close(c, fd: nested) == 0 && POSIXVFS.close(c, fd: replacement) == 0 && POSIXVFS.close(c, fd: epoll) == 0, "epoll cleanup")
}
