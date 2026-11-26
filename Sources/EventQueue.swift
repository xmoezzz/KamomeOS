// Linux-shaped eventfd and epoll for the AArch64 ABI. Readiness is derived from
// the actual OFD state. The syscall layer supplies timeout/signal-mask waits.
// No scheduler calls or user pointers enter these routines.

struct VFSEpollState {
    var cursor = 0
}

struct VFSEpollWatch {
    var description: Int32 = -1
    var descriptor: Int32 = -1
    var generation: UInt64 = 0
    var events: UInt32 = 0
    var data: UInt64 = 0
    var previousReady: UInt32 = 0
    var pending: UInt32 = 0
    var armed = true
}

extension POSIXVFS {
    static var maximumEpollWatches: Int { maximumDescriptors }
    static let epollEventSize = 16 // AArch64 u32 events, u32 padding, u64 data

    static func eventFD(_ context: UnsafeMutablePointer<VFSContext>, initial: UInt32, flags: UInt32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~(UInt32(1) | nonblockFlag | closeExecFlag) != 0 { return -22 }
        guard let fd = freeDescriptor(context) else { return -24 }
        guard let node = allocateNode(kind: 8, mode: 0o600, parent: 0) else { return -23 }
        nodes![node].links = 0
        guard let memory = Heap.allocate(byteCount: 8) else { freeNodeIfUnreferenced(node); return -12 }
        memory.storeBytes(of: UInt64(initial), as: UInt64.self)
        nodes![node].data = memory.assumingMemoryBound(to: UInt8.self)
        nodes![node].capacity = 8
        nodes![node].pipeHead = flags & 1 != 0 ? 1 : 0 // EFD_SEMAPHORE
        guard let open = allocateDescription(node: node, flags: 2 | (flags & nonblockFlag)) else {
            freeNodeIfUnreferenced(node)
            return -23
        }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
        return Int64(fd)
    }

    static func eventRead(node: Int, buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        if count < 8 { return -22 }
        let counter = UnsafeMutableRawPointer(nodes![node].data!).assumingMemoryBound(to: UInt64.self)
        if counter.pointee == 0 { return -11 }
        let value: UInt64
        if nodes![node].pipeHead != 0 { value = 1; counter.pointee -= 1 }
        else { value = counter.pointee; counter.pointee = 0 }
        // Kernel syscall bounce buffers are aligned; native callers need not be.
        for i in 0..<8 { buffer.storeBytes(of: UInt8(truncatingIfNeeded: value >> UInt64(i * 8)), toByteOffset: i, as: UInt8.self) }
        return 8
    }

    static func eventWrite(node: Int, buffer: UnsafeRawPointer, count: Int) -> Int64 {
        if count < 8 { return -22 }
        let value = buffer.loadUnaligned(as: UInt64.self)
        if value == UInt64.max { return -22 }
        let counter = UnsafeMutableRawPointer(nodes![node].data!).assumingMemoryBound(to: UInt64.self)
        if value > UInt64.max - 1 - counter.pointee { return -11 }
        counter.pointee += value
        return 8
    }

    static func eventReady(node: Int) -> UInt32 {
        let value = UnsafeMutableRawPointer(nodes![node].data!).load(as: UInt64.self)
        return (value > 0 ? 1 : 0) | (value < UInt64.max - 1 ? 4 : 0)
    }

    private static func epollState(_ node: Int) -> UnsafeMutablePointer<VFSEpollState> {
        UnsafeMutableRawPointer(nodes![node].data!).assumingMemoryBound(to: VFSEpollState.self)
    }
    private static func epollWatches(_ node: Int) -> UnsafeMutablePointer<VFSEpollWatch> {
        UnsafeMutableRawPointer(nodes![node].data!).advanced(by: MemoryLayout<VFSEpollState>.stride).assumingMemoryBound(to: VFSEpollWatch.self)
    }

    static func epollCreate(_ context: UnsafeMutablePointer<VFSContext>, flags: UInt32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~closeExecFlag != 0 { return -22 }
        guard let fd = freeDescriptor(context) else { return -24 }
        guard let node = allocateNode(kind: 9, mode: 0o600, parent: 0) else { return -23 }
        nodes![node].links = 0
        let bytes = MemoryLayout<VFSEpollState>.stride + maximumEpollWatches * MemoryLayout<VFSEpollWatch>.stride
        guard let memory = Heap.allocate(byteCount: bytes) else { freeNodeIfUnreferenced(node); return -12 }
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        nodes![node].data = memory.assumingMemoryBound(to: UInt8.self)
        nodes![node].capacity = bytes
        epollState(node).pointee = VFSEpollState()
        for i in 0..<maximumEpollWatches { epollWatches(node)[i] = VFSEpollWatch() }
        guard let open = allocateDescription(node: node, flags: 2) else { freeNodeIfUnreferenced(node); return -23 }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
        return Int64(fd)
    }

    static func epollControl(_ context: UnsafeMutablePointer<VFSContext>, epfd: Int32, operation: Int32,
                             fd: Int32, events: UInt32, data: UInt64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if operation < 1 || operation > 3 { return -22 }
        guard let epoll = openIndex(context, fd: epfd), let watched = openIndex(context, fd: fd) else { return -9 }
        if descriptions![epoll].flags & pathFlag != 0 || descriptions![watched].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![epoll].node)
        if nodes![node].kind != 9 || epoll == watched { return -22 }
        let kind = nodes![Int(descriptions![watched].node)].kind
        if kind == 9 { return -95 } // nested epoll is explicitly outside this bounded profile
        // Only objects with an actual readiness source can be registered.
        // NETLINK_ROUTE and POSIX queues already publish state transitions
        // through pollDescription/refreshEvents; they need the same epoll path
        // used by Go's normal network poller and deadline machinery.
        switch kind {
        case 3, 4, 7, 8, 11, RouteNetlink.kind, MessageQueues.nodeKind,
             DevPTS.masterKind, DevPTS.slaveKind: break
        case deviceKind:
            if GraphicsDevices.inputIndex(node: Int(descriptions![watched].node)) == nil { return -1 }
        default: return -1
        }
        if operation != 2 && events & ~UInt32(0xc0000000 | 0x2000 | 0x1f) != 0 { return -95 }
        refreshEpoll(node: node)
        let watches = epollWatches(node)
        var free = -1, existing = -1
        for i in 0..<maximumEpollWatches {
            if watches[i].description < 0 { if free < 0 { free = i }; continue }
            if watches[i].descriptor == fd && watches[i].description == Int32(watched) && watches[i].generation == descriptions![watched].generation {
                existing = i
            }
        }
        if operation == 1 {
            if existing >= 0 { return -17 }
            if free < 0 { return -28 }
            watches[free] = VFSEpollWatch(description: Int32(watched), descriptor: fd, generation: descriptions![watched].generation,
                                          events: events, data: data)
        } else {
            if existing < 0 { return -2 }
            if operation == 2 { watches[existing] = VFSEpollWatch(); return 0 }
            watches[existing].events = events
            watches[existing].data = data
            watches[existing].previousReady = 0
            watches[existing].pending = 0
            watches[existing].armed = true
        }
        refreshEpoll(node: node)
        return 0
    }

    private static func refreshEpoll(node: Int) {
        let watches = epollWatches(node)
        for i in 0..<maximumEpollWatches where watches[i].description >= 0 {
            let open = Int(watches[i].description)
            if descriptions![open].references == 0 || descriptions![open].generation != watches[i].generation {
                watches[i] = VFSEpollWatch()
                continue
            }
            let ready = pollDescription(open) & (watches[i].events | 0x18) & 0x3fff
            if watches[i].events & 0x80000000 != 0 {
                watches[i].pending |= ready & ~watches[i].previousReady
                watches[i].pending &= ready
            } else { watches[i].pending = ready }
            watches[i].previousReady = ready
        }
    }

    static func refreshEvents() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        refreshEventsLocked()
    }

    static func refreshEventsLocked() {
        guard let nodes, let descriptions else { return }
        // Dup/fork and queued SCM_RIGHTS retain the same live description.
        // O_PATH may add another description for an epoll inode; refreshing
        // its unchanged readiness twice is idempotent and acquires no owner.
        for open in 0..<maximumOpenDescriptions where descriptions[open].references != 0 {
            let node = Int(descriptions[open].node)
            if nodes[node].kind == 9 { refreshEpoll(node: node) }
        }
    }

    static func epollReady(node: Int) -> Bool {
        refreshEpoll(node: node)
        let watches = epollWatches(node)
        for i in 0..<maximumEpollWatches where watches[i].description >= 0 && watches[i].armed && watches[i].pending != 0 { return true }
        return false
    }

    static func epollWait(_ context: UnsafeMutablePointer<VFSContext>, epfd: Int32,
                          maxEvents: Int, buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if maxEvents <= 0 { return -22 }
        guard let open = openIndex(context, fd: epfd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 9 { return -22 }
        refreshEpoll(node: node)
        let state = epollState(node), watches = epollWatches(node)
        let start = state.pointee.cursor
        var written = 0
        for offset in 0..<maximumEpollWatches {
            if written == maxEvents { break }
            let index = (start + offset) % maximumEpollWatches
            if watches[index].description < 0 || !watches[index].armed || watches[index].pending == 0 { continue }
            let event = buffer.advanced(by: written * epollEventSize)
            event.storeBytes(of: watches[index].pending, as: UInt32.self)
            event.storeBytes(of: UInt32(0), toByteOffset: 4, as: UInt32.self)
            event.storeBytes(of: watches[index].data, toByteOffset: 8, as: UInt64.self)
            if watches[index].events & 0x80000000 != 0 { watches[index].pending = 0 }
            if watches[index].events & 0x40000000 != 0 { watches[index].armed = false }
            state.pointee.cursor = (index + 1) % maximumEpollWatches
            written += 1
        }
        return Int64(written)
    }
}
