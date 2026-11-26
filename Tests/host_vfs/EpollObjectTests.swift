// Additional real readiness sources used by the Go runtime and POSIX IPC.
// Route requests go through production VFS write/read hooks so edge tests also
// cover the transition refresh between two waits, not just polling snapshots.
private func objectEpollEvent(_ c: Context, _ epoll: Int32, _ count: Int64,
                              _ events: UInt32, _ data: UInt64, _ label: String) {
    let result = POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer)
    expect(result == count && (count == 0 || (buffer.load(as: UInt32.self) == events
        && buffer.load(fromByteOffset: 8, as: UInt64.self) == data)), label)
}

private func objectRouteSend(_ c: Context, _ fd: Int32, _ sequence: UInt32) -> Int64 {
    withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 8) { request in
        request.initialize(repeating: 0)
        request[0] = 32; request[1] = 0x03010012; request[2] = sequence
        return POSIXVFS.write(c, fd: fd, buffer: UnsafeRawPointer(request.baseAddress!), count: 32)
    }
}

private func objectRouteReceive(_ c: Context, _ fd: Int32, _ sequence: UInt32) {
    let result = POSIXVFS.read(c, fd: fd, buffer: buffer, count: 2048)
    expect(result > 20 && buffer.load(fromByteOffset: 4, as: UInt16.self) == 16
        && buffer.load(fromByteOffset: 8, as: UInt32.self) == sequence,
        "epoll netlink wake corresponds to the actual queued route reply")
}

private func runNetlinkEpollChecks(_ c: Context) {
    func socket() -> Int32 {
        Int32(RouteNetlink.create(c, type: Int32(3 | POSIXVFS.nonblockFlag), protocol: 0, owner: 1974))
    }
    let fd = socket(), epoll = Int32(POSIXVFS.epollCreate(c, flags: POSIXVFS.closeExecFlag))
    expect(fd >= 0 && epoll >= 0, "epoll netlink fixture descriptors")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: fd, events: 5, data: 0x101) == 0,
        "NETLINK_ROUTE registers its actual readiness source with epoll")
    objectEpollEvent(c, epoll, 1, 4, 0x101, "empty netlink queue initially writable")
    expect(objectRouteSend(c, fd, 100) == 32, "enqueue route dump for level epoll")
    objectEpollEvent(c, epoll, 1, 5, 0x101, "netlink level event reflects queued reply and spare capacity")
    objectEpollEvent(c, epoll, 1, 5, 0x101, "netlink level event repeats until actual receive")
    objectRouteReceive(c, fd, 100)
    objectEpollEvent(c, epoll, 1, 4, 0x101, "netlink receive clears readable level")

    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: fd, events: 0x80000005, data: 0x102) == 0,
        "netlink edge interest")
    objectEpollEvent(c, epoll, 1, 4, 0x102, "netlink edge initially reports writable")
    objectEpollEvent(c, epoll, 0, 0, 0, "netlink unchanged state does not repeat an edge")
    expect(objectRouteSend(c, fd, 101) == 32, "route reply creates readable edge")
    objectEpollEvent(c, epoll, 1, 1, 0x102, "netlink readable edge carries requested user data")
    objectEpollEvent(c, epoll, 0, 0, 0, "netlink edge is consumed once")
    objectRouteReceive(c, fd, 101)
    expect(objectRouteSend(c, fd, 102) == 32, "netlink drains and refills between epoll waits")
    objectEpollEvent(c, epoll, 1, 1, 0x102, "production VFS hooks preserve drain/refill edge")
    objectRouteReceive(c, fd, 102)

    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: fd, events: 0x80000004, data: 0x103) == 0,
        "netlink bounded writable interest")
    objectEpollEvent(c, epoll, 1, 4, 0x103, "netlink writable rearm")
    var queued = 0
    for i in 0..<64 {
        let sent = objectRouteSend(c, fd, UInt32(200 + i))
        if sent < 0 { expect(sent == -11, "full route reply queue returns EAGAIN"); break }
        expect(sent == 32, "bounded route request is queued atomically"); queued += 1
    }
    expect(queued > 0 && queued < 64 && POSIXVFS.poll(c, fd: fd, events: 5) == 1,
        "finite netlink queue advertises readable-only state at capacity")
    objectEpollEvent(c, epoll, 0, 0, 0, "full netlink queue is not reported writable by epoll")
    objectRouteReceive(c, fd, 200)
    objectEpollEvent(c, epoll, 1, 4, 0x103, "consuming one netlink reply restores a writable edge")
    objectEpollEvent(c, epoll, 0, 0, 0, "netlink writable edge does not busy-loop")
    expect(objectRouteSend(c, fd, UInt32(200 + queued)) == 32, "replace one consumed route reply")
    objectEpollEvent(c, epoll, 0, 0, 0, "refilling the route queue removes writable readiness")
    for i in 1...queued { objectRouteReceive(c, fd, UInt32(200 + i)) }
    objectEpollEvent(c, epoll, 1, 4, 0x103, "fully draining netlink keeps the real writable edge")

    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: fd, events: 0x40000001, data: 0x104) == 0,
        "netlink one-shot interest")
    expect(objectRouteSend(c, fd, 300) == 32 && objectRouteSend(c, fd, 301) == 32,
        "two queued replies for netlink one-shot")
    objectEpollEvent(c, epoll, 1, 1, 0x104, "netlink one-shot first delivery")
    objectEpollEvent(c, epoll, 0, 0, 0, "netlink one-shot disarmed with unread data")
    objectRouteReceive(c, fd, 300)
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: fd, events: 1, data: 0x105) == 0,
        "netlink MOD rearms against already-readable state")
    objectEpollEvent(c, epoll, 1, 1, 0x105, "netlink rearm observes the remaining reply")
    objectRouteReceive(c, fd, 301)

    let copy = Int32(POSIXVFS.dup(c, oldFD: fd))
    expect(copy >= 0 && objectRouteSend(c, fd, 400) == 32 && POSIXVFS.close(c, fd: fd) == 0,
        "close watched netlink number while a duplicate retains the OFD")
    let replacement = socket()
    expect(replacement == fd && POSIXVFS.epollControl(c, epfd: epoll, operation: 2,
        fd: replacement, events: 0, data: 0) == -2, "reused netlink number cannot delete another OFD's watch")
    objectEpollEvent(c, epoll, 1, 1, 0x105, "old netlink OFD remains observable through its surviving duplicate")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: replacement, events: 1, data: 0x106) == 0
        && POSIXVFS.close(c, fd: copy) == 0, "new netlink OFD has an independent watch; last old close releases it")
    objectEpollEvent(c, epoll, 0, 0, 0, "last netlink close removes stale queued readiness")
    expect(objectRouteSend(c, replacement, 401) == 32, "new netlink OFD supplies its own reply")
    objectEpollEvent(c, epoll, 1, 1, 0x106, "reused descriptor reports only the new registration data")
    objectRouteReceive(c, replacement, 401)
    expect(POSIXVFS.close(c, fd: replacement) == 0, "close replacement netlink socket")
    objectEpollEvent(c, epoll, 0, 0, 0, "epoll does not retain a closed netlink socket")

    let ordinary = Int32(vopen(c, "/tmp/epoll-regular-source", 0xc2))
    let pathOnly = Int32(vopen(c, "/tmp/epoll-regular-source", POSIXVFS.pathFlag))
    expect(ordinary >= 0 && pathOnly >= 0 && POSIXVFS.epollControl(c, epfd: epoll, operation: 1,
        fd: ordinary, events: 1, data: 0) == -1, "ordinary RAM files do not gain fabricated epoll support")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: pathOnly, events: 1, data: 0) == -9,
        "O_PATH remains invalid for epoll registration")
    expect(POSIXVFS.close(c, fd: ordinary) == 0 && POSIXVFS.close(c, fd: pathOnly) == 0
        && unlink(c, "/tmp/epoll-regular-source") == 0 && POSIXVFS.close(c, fd: epoll) == 0,
        "netlink epoll fixture releases files and interest set")
}

private func runMessageQueueEpollChecks(_ c: Context) {
    let domain = IPCNamespaces.create()!
    let fd = Int32(mqOpen(c, domain, "epoll-queue", flags: 0x8c2, maximum: 2))
    let epoll = Int32(POSIXVFS.epollCreate(c, flags: 0))
    expect(fd >= 0 && epoll >= 0 && POSIXVFS.epollControl(c, epfd: epoll, operation: 1,
        fd: fd, events: 5, data: 0x201) == 0, "POSIX queue registers actual epoll readiness")
    objectEpollEvent(c, epoll, 1, 4, 0x201, "empty POSIX queue is writable")
    expect(mqSend(c, fd, "first") == 0, "epoll queue first message")
    objectEpollEvent(c, epoll, 1, 5, 0x201, "partly full POSIX queue is readable and writable")
    expect(mqSend(c, fd, "second") == 0 && mqSend(c, fd, "excess") == -11,
        "POSIX queue capacity has real backpressure")
    objectEpollEvent(c, epoll, 1, 1, 0x201, "full POSIX queue loses writable readiness")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: fd, events: 0x80000005, data: 0x202) == 0,
        "POSIX queue edge registration")
    objectEpollEvent(c, epoll, 1, 1, 0x202, "full POSIX queue reports existing readable edge")
    expect(mqReceive(c, fd).1 == "first", "dequeue actual oldest message")
    objectEpollEvent(c, epoll, 1, 4, 0x202, "POSIX queue receive restores writable edge")
    objectEpollEvent(c, epoll, 0, 0, 0, "unchanged POSIX queue does not repeat edge")
    expect(mqReceive(c, fd).1 == "second" && mqSend(c, fd, "again") == 0,
        "POSIX queue drains and refills between waits")
    objectEpollEvent(c, epoll, 1, 1, 0x202, "queue mutation hooks preserve drain/refill readable edge")
    expect(mqReceive(c, fd).1 == "again", "drain refilled POSIX queue")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: fd, events: 0x40000001, data: 0x203) == 0
        && mqSend(c, fd, "one-shot") == 0, "POSIX queue one-shot registration and send")
    objectEpollEvent(c, epoll, 1, 1, 0x203, "POSIX queue one-shot delivery")
    objectEpollEvent(c, epoll, 0, 0, 0, "POSIX queue one-shot stays disarmed with unread message")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 3, fd: fd, events: 1, data: 0x204) == 0,
        "POSIX queue one-shot rearm")
    objectEpollEvent(c, epoll, 1, 1, 0x204, "rearmed queue returns current readable state")

    let copy = Int32(POSIXVFS.dup(c, oldFD: fd))
    expect(copy >= 0 && mqUnlink(domain, "epoll-queue") == 0 && POSIXVFS.close(c, fd: fd) == 0,
        "unlink queue and close watched number while duplicate keeps old OFD alive")
    let replacement = Int32(mqOpen(c, domain, "epoll-queue", flags: 0x8c2, maximum: 2))
    expect(replacement == fd && mqReceive(c, replacement).0 == -11,
        "same queue name and descriptor number create a separate empty queue")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 2, fd: replacement, events: 0, data: 0) == -2,
        "queue name/descriptor reuse cannot delete the retained old OFD watch")
    objectEpollEvent(c, epoll, 1, 1, 0x204, "old unlinked queue remains ready through duplicate")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: replacement, events: 1, data: 0x205) == 0
        && POSIXVFS.close(c, fd: copy) == 0, "register replacement queue and release final old owner")
    objectEpollEvent(c, epoll, 0, 0, 0, "epoll weak interest does not retain an unlinked queue")
    expect(mqSend(c, replacement, "new") == 0, "replacement queue enqueues distinct payload")
    objectEpollEvent(c, epoll, 1, 1, 0x205, "replacement queue supplies only new watch data")
    expect(mqReceive(c, replacement).1 == "new" && mqUnlink(domain, "epoll-queue") == 0
        && POSIXVFS.close(c, fd: replacement) == 0, "final replacement queue cleanup")
    objectEpollEvent(c, epoll, 0, 0, 0, "last queue close removes its epoll readiness")
    expect(POSIXVFS.close(c, fd: epoll) == 0, "close POSIX queue epoll set")
    IPCNamespaces.release(domain)
    expect(!IPCNamespaces.valid(domain), "epoll watches do not pin a released IPC domain")
}

private func runDescriptorCapacityChecks(_ c: Context) {
    let baseline = Heap.currentBytes
    let epoll = Int32(POSIXVFS.epollCreate(c, flags: 0))
    expect(epoll >= 3, "epoll capacity fixture")
    var first: [Int32] = []
    for i in 0..<(POSIXVFS.maximumDescriptors - 4) {
        let fd = Int32(POSIXVFS.eventFD(c, initial: 1, flags: 0))
        expect(fd >= 0 && POSIXVFS.epollControl(c, epfd: epoll, operation: 1,
            fd: fd, events: 1, data: UInt64(i)) == 0, "register each available descriptor")
        first.append(fd)
    }
    expect(first.last == Int32(POSIXVFS.maximumDescriptors - 1)
        && POSIXVFS.poll(c, fd: first.last!, events: 1) == 1,
        "highest descriptor reports its real readable event")
    expect(POSIXVFS.eventFD(c, initial: 0, flags: 0) == -24,
        "full descriptor table rejects eventfd without consuming a global slot")

    // A fork-style table retains the original OFDs while this table reuses
    // their integer descriptors. This reaches the epoll watch limit without
    // confusing it with the smaller number of simultaneously free fd slots.
    let keeper = POSIXVFS.cloneContext(c)!
    for fd in first { expect(POSIXVFS.close(c, fd: fd) == 0, "retain watched OFD in cloned table") }
    var second: [Int32] = []
    for i in first.count..<POSIXVFS.maximumEpollWatches {
        let fd = Int32(POSIXVFS.eventFD(c, initial: 1, flags: 0))
        expect(fd >= 0 && POSIXVFS.epollControl(c, epfd: epoll, operation: 1,
            fd: fd, events: 1, data: UInt64(i)) == 0, "fill remaining epoll watch slots with reused fd numbers")
        second.append(fd)
    }
    let overflow = Int32(POSIXVFS.eventFD(c, initial: 1, flags: 0))
    expect(overflow >= 0 && POSIXVFS.epollControl(c, epfd: epoll, operation: 1,
        fd: overflow, events: 1, data: UInt64(POSIXVFS.maximumEpollWatches)) == -28,
        "epoll watch exhaustion reports ENOSPC independently of free descriptors")
    expect(POSIXVFS.epollWait(c, epfd: epoll, maxEvents: POSIXVFS.maximumEpollWatches,
        buffer: buffer) == Int64(POSIXVFS.maximumEpollWatches), "all capacity-bound epoll events are returned")
    var observed = Set<UInt64>()
    for i in 0..<POSIXVFS.maximumEpollWatches {
        expect(buffer.load(fromByteOffset: i * POSIXVFS.epollEventSize, as: UInt32.self) == 1,
            "full epoll output preserves AArch64 event stride")
        observed.insert(buffer.load(fromByteOffset: i * POSIXVFS.epollEventSize + 8, as: UInt64.self))
    }
    expect(observed == Set((0..<POSIXVFS.maximumEpollWatches).map { UInt64($0) }),
        "every retained and reused descriptor returns its distinct epoll payload")
    POSIXVFS.destroyContext(keeper)
    expect(POSIXVFS.epollWait(c, epfd: epoll, maxEvents: POSIXVFS.maximumEpollWatches,
        buffer: buffer) == Int64(second.count), "last cloned references remove only their old watches")
    expect(POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: overflow, events: 1,
        data: UInt64(POSIXVFS.maximumEpollWatches)) == 0,
        "final OFD release recovers a previously exhausted epoll watch slot")
    for fd in second + [overflow, epoll] { expect(POSIXVFS.close(c, fd: fd) == 0, "capacity fixture descriptor cleanup") }
    expect(Heap.currentBytes == baseline, "full epoll capacity and cloned descriptor lifetime restore exact heap")

    // Several real tables are needed to reach the global OFD limit. Each
    // successful eventfd has its own object, so this tests ENFILE rather than
    // merely exhausting aliases to one description.
    let tables = (0..<(POSIXVFS.maximumOpenDescriptions / (POSIXVFS.maximumDescriptors - 3) + 1))
        .map { _ in POSIXVFS.createContext()! }
    let initiallyOpen = (0..<POSIXVFS.maximumOpenDescriptions)
        .filter { POSIXVFS.descriptions![$0].references > 0 }.count
    var held: [(Context, Int32)] = []
    var exhausted: Context? = nil
    for table in tables {
        while true {
            let fd = POSIXVFS.eventFD(table, initial: 7, flags: 0)
            if fd == -23 { exhausted = table; break }
            if fd == -24 { break }
            expect(fd >= 0, "global OFD exhaustion allocates real event objects until its documented bound")
            held.append((table, Int32(fd)))
        }
        if exhausted != nil { break }
    }
    expect(exhausted != nil && held.count == POSIXVFS.maximumOpenDescriptions - initiallyOpen,
        "global OFD limit returns ENFILE with a free descriptor slot")
    let fullHeap = Heap.currentBytes
    expect(POSIXVFS.eventFD(exhausted!, initial: 9, flags: 0) == -23 && Heap.currentBytes == fullHeap,
        "repeated ENFILE rolls back provisional node and event storage")
    let released = held.removeLast()
    expect(POSIXVFS.close(released.0, fd: released.1) == 0, "release one global description")
    let recovered = Int32(POSIXVFS.eventFD(exhausted!, initial: 9, flags: 0))
    expect(recovered >= 0 && read(exhausted!, recovered, 8).0 == 8 && buffer.load(as: UInt64.self) == 9,
        "a recovered global OFD carries fresh object state")
    expect(POSIXVFS.close(exhausted!, fd: recovered) == 0, "recovered OFD cleanup")
    for (table, fd) in held { expect(POSIXVFS.close(table, fd: fd) == 0, "global capacity fixture cleanup") }
    for table in tables { POSIXVFS.destroyContext(table) }
    expect(Heap.currentBytes == baseline, "all descriptor tables and exhausted OFDs reclaim exact heap")
}

func runSupportedEpollChecks() {
    expect(NetworkNamespaces.initialize() && IPCNamespaces.initialize(), "epoll object namespace setup")
    let baseline = Heap.currentBytes
    let oldTID = hostCurrentTID, oldNamespaces = hostNamespaces, oldCredentials = hostCredentials
    hostCurrentTID = 1974; hostNamespaces = TaskNamespaces(); hostCredentials = ProcessCredentials()
    let c = POSIXVFS.createContext()!
    runNetlinkEpollChecks(c)
    runMessageQueueEpollChecks(c)
    runDescriptorCapacityChecks(c)
    POSIXVFS.destroyContext(c)
    hostCurrentTID = oldTID; hostNamespaces = oldNamespaces; hostCredentials = oldCredentials
    expect(Heap.currentBytes == baseline, "epoll netlink/MQ queues, OFDs, namespaces and watches restore exact heap")
}
