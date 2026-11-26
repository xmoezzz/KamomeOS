private func refreshEventWrite(_ context: Context, _ fd: Int32) -> Int64 {
    var one: UInt64 = 1
    return withUnsafeBytes(of: &one) { POSIXVFS.write(context, fd: fd, buffer: $0.baseAddress!, count: 8) }
}

private func refreshEvent(_ context: Context, _ epoll: Int32, _ expected: Int64,
                          data: UInt64, label: String) {
    let result = POSIXVFS.epollWait(context, epfd: epoll, maxEvents: 2, buffer: buffer)
    expect(result == expected, label)
    if result > 0 {
        expect(buffer.load(as: UInt32.self) == 1
            && buffer.load(fromByteOffset: 8, as: UInt64.self) == data,
            "refreshed event has exact readable bit and user data")
    }
}

func runRefreshLifetimeChecks() {
    let startChecks = checks, beforeHeap = Heap.currentBytes, beforePages = VirtualMemory.usedPages()
    let oldTID = hostCurrentTID, oldNamespaces = hostNamespaces
    let prepared = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 8120,
        globalTGID: 8120, thread: false, flags: 0)
    expect(prepared.1 == 0 && prepared.0 != nil, "epoll refresh real task identity")
    let task = prepared.0!; Namespaces.commitTask(task)
    hostCurrentTID = 8120; hostNamespaces = task
    let context = POSIXVFS.createContext()!
    hostProcSnapshots[8120] = ProcProcessSnapshot(pid: 8120, tgid: 8120, namespaces: task, context: context)
    let epoll = Int32(POSIXVFS.epollCreate(context, flags: 0))
    let event = Int32(POSIXVFS.eventFD(context, initial: 0, flags: POSIXVFS.nonblockFlag))
    expect(epoll >= 0 && event >= 0, "epoll refresh sources exist")
    let open = POSIXVFS.openIndex(context, fd: epoll)!
    let node = Int(POSIXVFS.descriptions![open].node)
    let duplicate = Int32(POSIXVFS.fcntl(context, fd: epoll, command: 0, argument: 0))
    let clone = POSIXVFS.cloneContext(context)!
    expect(POSIXVFS.openIndex(context, fd: duplicate) == open
        && POSIXVFS.openIndex(clone, fd: epoll) == open
        && POSIXVFS.descriptions![open].references == 4,
        "dup and fork retain one actual OFD rather than adding refresh owners")
    let pathOne = Int32(vopen(context, "/proc/self/fd/\(epoll)", POSIXVFS.pathFlag))
    let pathTwo = Int32(vopen(context, "/proc/self/fd/\(epoll)", POSIXVFS.pathFlag))
    expect(pathOne >= 0 && pathTwo >= 0, "actual proc magic supports metadata-only epoll handles")
    let pathOpen = POSIXVFS.openIndex(context, fd: pathOne)!
    expect(pathOpen != open && POSIXVFS.descriptions![pathOpen].node == Int32(node),
        "O_PATH is the concrete multiple-OFD case for one epoll inode")
    let nested = Int32(POSIXVFS.epollCreate(context, flags: 0))
    expect(POSIXVFS.epollControl(context, epfd: nested, operation: 1, fd: epoll,
        events: 1, data: 0) == -95, "another epoll cannot become a hidden epoll owner")
    expect(POSIXVFS.epollControl(context, epfd: epoll, operation: 1, fd: event,
        events: 0x80000001, data: 0x401) == 0 && refreshEventWrite(context, event) == 8,
        "edge registration has a real data transition")
    for _ in 0..<8 { POSIXVFS.refreshEvents() }
    refreshEvent(context, duplicate, 1, data: 0x401, label: "multiple O_PATH refresh visits preserve one edge")
    refreshEvent(clone, epoll, 0, data: 0, label: "dup/fork reads share consumed edge state")
    expect(POSIXVFS.read(context, fd: event, buffer: buffer, count: 8) == 8
        && refreshEventWrite(context, event) == 8, "drain and refill produce the next genuine edge")
    expect(POSIXVFS.epollControl(context, epfd: epoll, operation: 3, fd: event,
        events: 0xc0000001, data: 0x402) == 0, "oneshot is explicitly rearmed")
    for _ in 0..<8 { POSIXVFS.refreshEvents() }
    refreshEvent(context, epoll, 1, data: 0x402, label: "oneshot reports one genuine event")
    for _ in 0..<8 { POSIXVFS.refreshEvents() }
    refreshEvent(context, epoll, 0, data: 0, label: "repeated OFD refresh never rearms oneshot")
    expect(POSIXVFS.close(context, fd: epoll) == 0, "original epoll fd closes while a duplicate remains")
    POSIXVFS.destroyContext(clone)
    expect(POSIXVFS.epollControl(context, epfd: duplicate, operation: 3, fd: event,
        events: 0x80000001, data: 0x403) == 0, "remaining duplicate can rearm after clone and original close")
    refreshEvent(context, duplicate, 1, data: 0x403, label: "surviving duplicate retains actual epoll state")
    expect(POSIXVFS.close(context, fd: duplicate) == 0 && POSIXVFS.close(context, fd: pathTwo) == 0,
        "one O_PATH description now holds the otherwise closed epoll inode")
    expect(POSIXVFS.epollWait(context, epfd: pathOne, maxEvents: 1, buffer: buffer) == -9
        && vopen(context, "/proc/self/fd/\(pathOne)") == -6,
        "metadata-only epoll cannot be used or reopened as an I/O description")
    expect(POSIXVFS.close(context, fd: event) == 0, "weak interest does not retain its watched source")
    POSIXVFS.refreshEvents()
    expect(POSIXVFS.close(context, fd: pathOne) == 0 && POSIXVFS.nodes![node].kind == 0
        && POSIXVFS.close(context, fd: nested) == 0,
        "last metadata owner frees epoll without a stale refresh target")

    // Keep previousReady=READABLE before transferring the sole epoll owner.
    // Drain/refill while only SCM_RIGHTS owns it. If queued OFDs are omitted
    // from refresh, receiving the epoll later loses the new edge.
    let queued = Int32(POSIXVFS.epollCreate(context, flags: 0))
    let source = Int32(POSIXVFS.eventFD(context, initial: 0, flags: POSIXVFS.nonblockFlag))
    let pair = ipcPair(context)
    expect(POSIXVFS.epollControl(context, epfd: queued, operation: 1, fd: source,
        events: 0x80000001, data: 0x404) == 0 && refreshEventWrite(context, source) == 8,
        "queued-epoll fixture starts readable")
    refreshEvent(context, queued, 1, data: 0x404, label: "consume initial edge while source remains readable")
    let queuedOpen = POSIXVFS.openIndex(context, fd: queued)!
    expect(ipcSend(context, pair.0, "Q", rights: [queued]) == 1 && POSIXVFS.close(context, fd: queued) == 0,
        "SCM_RIGHTS becomes the only epoll reference")
    expect(POSIXVFS.descriptions![queuedOpen].references == 1
        && POSIXVFS.descriptions![queuedOpen].inflight == 1,
        "queue-only epoll is an active OFD even with no installed descriptor")
    expect(POSIXVFS.read(context, fd: source, buffer: buffer, count: 8) == 8
        && refreshEventWrite(context, source) == 8, "real down/up transition occurs during queue-only ownership")
    let received = ipcReceive(context, pair.1)
    expect(received.0 == 1 && received.1 == "Q" && received.2.count == 1
        && POSIXVFS.openIndex(context, fd: received.2[0]) == queuedOpen
        && POSIXVFS.descriptions![queuedOpen].inflight == 0,
        "SCM receive transfers the same open description")
    refreshEvent(context, received.2[0], 1, data: 0x404, label: "queued OFD refresh preserves the otherwise lost edge")
    refreshEvent(context, received.2[0], 0, data: 0, label: "transferred edge is consumed only once")
    for fd in [received.2[0], source, pair.0, pair.1] {
        expect(POSIXVFS.close(context, fd: fd) == 0, "queued epoll fixture closes all owners")
    }

    let cycle = ipcPair(context)
    let cyclicEpoll = Int32(POSIXVFS.epollCreate(context, flags: 0))
    expect(POSIXVFS.epollControl(context, epfd: cyclicEpoll, operation: 1, fd: cycle.1,
        events: 1, data: 0) == 0
        && ipcSend(context, cycle.0, "C", rights: [cycle.1, cyclicEpoll]) == 1,
        "unreachable socket cycle can own an epoll with a weak back-reference")
    for fd in [cyclicEpoll, cycle.1, cycle.0] {
        expect(POSIXVFS.close(context, fd: fd) == 0, "close cyclic installed owner")
    }
    POSIXVFS.collectInflightSockets(); POSIXVFS.refreshEvents()
    hostProcSnapshots.removeValue(forKey: 8120)
    POSIXVFS.destroyContext(context)
    Namespaces.releaseTask(task)
    hostCurrentTID = oldTID; hostNamespaces = oldNamespaces
    expect(Heap.currentBytes == beforeHeap && VirtualMemory.usedPages() == beforePages,
        "dup, O_PATH, SCM-only ownership and unreachable cycles return exact resources")
    print("PASS refresh lifetime: \(checks - startChecks) assertions; dup/fork, O_PATH, ET/oneshot, SCM-only edge, GC, exact resources")
}
