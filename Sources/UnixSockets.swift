// Bounded stream and sequenced-packet queues for AF_UNIX, and software IPv4
// loopback streams. UNIX sockets support real open-description passing. This is
// intentionally bounded: pressure returns EAGAIN; the syscall layer waits and
// retries without blocking in VFS. All arguments are already-copied kernel data.
// Addresses and ancillary descriptors survive peer close and sender fd close.

struct UnixSocketState {
    var network: Int32 = 0
    var domain: Int32 = 1
    var type: Int32 = 1 // SOCK_STREAM or AF_UNIX SOCK_SEQPACKET
    var internetAddress: UInt32 = 0
    var internetPort: UInt16 = 0
    var internetReserved = false
    var noDelay = false
    var peer: Int32 = -1
    var owner: Int32 = 0
    var peerOwner: Int32 = 0
    var ownerUID: UInt32 = 0
    var ownerGID: UInt32 = 0
    var peerUID: UInt32 = UInt32.max
    var peerGID: UInt32 = UInt32.max
    var connected = false
    var listening = false
    var closed = false
    var readShutdown = false
    var writeShutdown = false
    var remoteWriteShutdown = false
    var reuseAddress = false
    var keepAlive = false
    var boundKind: UInt32 = 0 // 0 unnamed, 1 pathname, 2 abstract, 3 IPv4
    var addressLength = 2
    var peerAddressLength = 2
    var dataHead = 0
    var dataCount = 0
    var messageHead = 0
    var messageCount = 0
    var acceptHead = 0
    var acceptCount = 0
    var backlog = 1
}

struct UnixSocketRecord {
    var bytes = 0
    var rightsCount = 0
}

extension POSIXVFS {
    static let socketCapacity = 16 * 1024
    static let socketQueueCapacity = 32
    static let maximumSCMRights = 253 // Linux SCM_MAX_FD, including repeated OFDs.
    static let maximumSocketAddress = 110

    static func socketOpenIndex(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32) -> Int? {
        guard let open = openIndex(context, fd: fd), descriptions![open].flags & pathFlag == 0 else { return nil }
        return open
    }

    static func isSequencedPacket(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32) -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let open = socketOpenIndex(context, fd: fd) else { return false }
        let node = Int(descriptions![open].node)
        return nodes![node].kind == 7 && socketState(node).pointee.type == 5
    }

    private static var socketRecordsOffset: Int { MemoryLayout<UnixSocketState>.stride }
    private static var socketRightsOffset: Int {
        socketRecordsOffset + socketQueueCapacity * MemoryLayout<UnixSocketRecord>.stride
    }
    private static var socketAcceptOffset: Int {
        socketRightsOffset + socketQueueCapacity * maximumSCMRights * MemoryLayout<Int32>.stride
    }
    private static var socketAddressesOffset: Int {
        socketAcceptOffset + socketQueueCapacity * MemoryLayout<Int32>.stride
    }
    private static var socketBytesOffset: Int { socketAddressesOffset + maximumSocketAddress * 2 }
    private static var socketAllocationSize: Int { socketBytesOffset + socketCapacity }

    static func socketState(_ node: Int) -> UnsafeMutablePointer<UnixSocketState> {
        UnsafeMutableRawPointer(nodes![node].data!).assumingMemoryBound(to: UnixSocketState.self)
    }
    private static func socketRecords(_ node: Int) -> UnsafeMutablePointer<UnixSocketRecord> {
        UnsafeMutableRawPointer(nodes![node].data!).advanced(by: socketRecordsOffset).assumingMemoryBound(to: UnixSocketRecord.self)
    }
    private static func socketRights(_ node: Int, record: Int) -> UnsafeMutablePointer<Int32> {
        UnsafeMutableRawPointer(nodes![node].data!).advanced(by: socketRightsOffset + record * maximumSCMRights * 4).assumingMemoryBound(to: Int32.self)
    }
    static func socketAccepts(_ node: Int) -> UnsafeMutablePointer<Int32> {
        UnsafeMutableRawPointer(nodes![node].data!).advanced(by: socketAcceptOffset).assumingMemoryBound(to: Int32.self)
    }
    static func socketAddress(_ node: Int, peer: Bool = false) -> UnsafeMutablePointer<UInt8> {
        nodes![node].data!.advanced(by: socketAddressesOffset + (peer ? maximumSocketAddress : 0))
    }
    private static func socketBytes(_ node: Int) -> UnsafeMutablePointer<UInt8> {
        nodes![node].data!.advanced(by: socketBytesOffset)
    }

    static func allocateSocket(owner: Int32, flags: UInt32, network: Int32? = nil, domain: Int32 = 1,
                               type: Int32 = 1) -> Int64 {
        if !NetworkNamespaces.initialize() { return -12 }
        let network = network ?? (ProcessManager.currentProcess()?.pointee.namespaces.network ?? 0)
        if !NetworkNamespaces.valid(network) { return -22 }
        guard let node = allocateNode(kind: 7, mode: 0o140777, parent: 0) else { return -23 }
        nodes![node].links = 0
        guard let memory = Heap.allocate(byteCount: socketAllocationSize) else {
            freeNodeIfUnreferenced(node)
            return -12
        }
        // The entire backing block is initialized, including padding; no stale
        // heap bytes can escape in get{peer,sock}name or an unfilled ring slot.
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: socketAllocationSize)
        nodes![node].data = memory.assumingMemoryBound(to: UInt8.self)
        nodes![node].capacity = socketAllocationSize
        let credentials = callerCredentials()
        socketState(node).pointee = UnixSocketState(network: network, domain: domain, type: type, owner: owner,
            ownerUID: credentials.effectiveUID, ownerGID: credentials.effectiveGID)
        for i in 0..<socketQueueCapacity { socketRecords(node)[i] = UnixSocketRecord(); socketAccepts(node)[i] = -1 }
        socketAddress(node)[0] = UInt8(domain)
        socketAddress(node, peer: true)[0] = UInt8(domain)
        if domain == 2 { socketState(node).pointee.addressLength = 16; socketState(node).pointee.peerAddressLength = 16 }
        guard let open = allocateDescription(node: node, flags: 2 | (flags & nonblockFlag)) else {
            freeNodeIfUnreferenced(node)
            return -23
        }
        Namespaces.retainIdentity(global: owner)
        NetworkNamespaces.retain(network)
        return Int64(open)
    }

    static func socketOwner(_ state: UnsafeMutablePointer<UnixSocketState>, _ owner: Int32) {
        if state.pointee.owner == owner { return }
        Namespaces.retainIdentity(global: owner)
        Namespaces.releaseIdentity(global: state.pointee.owner)
        state.pointee.owner = owner
    }

    private static func validateSocketType(domain: Int32, type: Int32, protocol protocolNumber: Int32) -> Int64 {
        if domain != 1 && domain != 2 { return -97 }
        if UInt32(bitPattern: type) & ~(UInt32(0xf) | nonblockFlag | closeExecFlag) != 0 { return -22 }
        if type & 0xf != 1 && !(domain == 1 && type & 0xf == 5) { return -94 }
        if protocolNumber != 0 && !(domain == 2 && protocolNumber == 6) { return -93 }
        return 0
    }

    static func socket(_ context: UnsafeMutablePointer<VFSContext>, domain: Int32, type: Int32,
                       protocol protocolNumber: Int32, owner: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let result = validateSocketType(domain: domain, type: type, protocol: protocolNumber)
        if result != 0 { return result }
        guard let fd = freeDescriptor(context) else { return -24 }
        let open = allocateSocket(owner: owner, flags: UInt32(bitPattern: type), domain: domain, type: type & 0xf)
        if open < 0 { return open }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: UInt32(bitPattern: type) & closeExecFlag != 0 ? 1 : 0)
        return Int64(fd)
    }

    static func socketPair(_ context: UnsafeMutablePointer<VFSContext>, domain: Int32, type: Int32,
                           protocol protocolNumber: Int32, owner: Int32, output: UnsafeMutablePointer<Int32>) -> Int64 {
        let irq = arch_irq_save()
        defer { refreshEventsLocked(); arch_irq_restore(irq) }
        if domain == 2 { return -95 }
        let result = validateSocketType(domain: domain, type: type, protocol: protocolNumber)
        if result != 0 { return result }
        guard let firstFD = freeDescriptor(context), let secondFD = freeDescriptor(context, minimum: firstFD + 1) else { return -24 }
        let first = allocateSocket(owner: owner, flags: UInt32(bitPattern: type), type: type & 0xf)
        if first < 0 { return first }
        let second = allocateSocket(owner: owner, flags: UInt32(bitPattern: type), type: type & 0xf)
        if second < 0 { releaseDescription(Int(first)); return second }
        let a = Int(descriptions![Int(first)].node), b = Int(descriptions![Int(second)].node)
        pairSockets(a, b)
        let fdFlags: UInt32 = UInt32(bitPattern: type) & closeExecFlag != 0 ? 1 : 0
        context.pointee.descriptors[firstFD] = VFSDescriptor(description: Int32(first), flags: fdFlags)
        context.pointee.descriptors[secondFD] = VFSDescriptor(description: Int32(second), flags: fdFlags)
        output[0] = Int32(firstFD); output[1] = Int32(secondFD)
        return 0
    }

    static func pairSockets(_ first: Int, _ second: Int) {
        let a = socketState(first), b = socketState(second)
        a.pointee.connected = true; b.pointee.connected = true
        a.pointee.peer = Int32(second); b.pointee.peer = Int32(first)
        a.pointee.peerOwner = b.pointee.owner; b.pointee.peerOwner = a.pointee.owner
        Namespaces.retainIdentity(global: a.pointee.peerOwner)
        Namespaces.retainIdentity(global: b.pointee.peerOwner)
        a.pointee.peerUID = b.pointee.ownerUID; a.pointee.peerGID = b.pointee.ownerGID
        b.pointee.peerUID = a.pointee.ownerUID; b.pointee.peerGID = a.pointee.ownerGID
        a.pointee.peerAddressLength = b.pointee.addressLength
        b.pointee.peerAddressLength = a.pointee.addressLength
        for i in 0..<b.pointee.addressLength { socketAddress(first, peer: true)[i] = socketAddress(second)[i] }
        for i in 0..<a.pointee.addressLength { socketAddress(second, peer: true)[i] = socketAddress(first)[i] }
    }

    // Returns the pathname byte length; zero denotes an abstract address.
    private static func validateSocketAddress(_ address: UnsafePointer<UInt8>, count: Int) -> Int64 {
        if count < 2 || count > maximumSocketAddress { return -22 }
        if address[0] != 1 || address[1] != 0 { return -22 }
        if count == 2 || address[2] == 0 { return 0 }
        var length = 0
        while length < count - 2 && address[length + 2] != 0 { length += 1 }
        if length == 108 { return -36 } // room for the returned pathname terminator
        return Int64(length)
    }

    static func bindSocket(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                           address: UnsafePointer<UInt8>, count: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        if state.pointee.domain == 2 { return bindInternetSocket(node: node, address: address, count: count) }
        if state.pointee.boundKind != 0 { return -22 }
        let length = validateSocketAddress(address, count: count)
        if length < 0 { return length }
        let destination = socketAddress(node)
        if count == 2 {
            // Linux's address-length-only autobind creates a unique abstract
            // name. Explicit bind can reserve even a future serial-derived
            // name, so probe the namespace before committing this binding.
            destination[2] = 0
            let hex: StaticString = "0123456789abcdef"
            var candidate = nodes![node].serial
            for _ in 0..<maximumNodes {
                for i in 0..<16 { destination[3 + i] = hex.utf8Start[Int((candidate >> UInt64((15 - i) * 4)) & 15)] }
                var occupied = false
                for i in 1..<maximumNodes where nodes![i].kind == 7 {
                    let other = socketState(i)
                    if other.pointee.network != state.pointee.network || other.pointee.type != state.pointee.type
                        || other.pointee.closed || other.pointee.boundKind != 2 || other.pointee.addressLength != 19 { continue }
                    var equal = true
                    for j in 2..<19 where socketAddress(i)[j] != destination[j] { equal = false; break }
                    if equal { occupied = true; break }
                }
                if !occupied {
                    state.pointee.addressLength = 19
                    state.pointee.boundKind = 2
                    return 0
                }
                candidate &+= 1
            }
            return -98
        }
        if length == 0 {
            for i in 1..<maximumNodes where nodes![i].kind == 7 {
                let other = socketState(i)
                if other.pointee.network != state.pointee.network || other.pointee.type != state.pointee.type
                    || other.pointee.closed || other.pointee.boundKind != 2 || other.pointee.addressLength != count { continue }
                var equal = true
                for j in 2..<count where socketAddress(i)[j] != address[j] { equal = false; break }
                if equal { return -98 }
            }
            for i in 0..<count { destination[i] = address[i] }
            state.pointee.addressLength = count
            state.pointee.boundKind = 2
            return 0
        }
        let path = address.advanced(by: 2)
        let lookup = resolve(context, dirfd: atCurrentDirectory, path: path, length: Int(length), followFinalLink: false)
        if lookup.error != 0 { return lookup.error }
        if lookup.node >= 0 { return -98 }
        if lookup.trailingSlash { return -21 }
        guard lookup.parent >= 0, nodes![lookup.parent].links > 0 else { return -2 }
        if !Mounts.writable(lookup.parentLocation) || nodes![lookup.parent].readOnly { return -30 }
        let access = permissionCheck(node: lookup.parent, requested: 3)
        if access < 0 { return access }
        let named = lookup.withFinalName { name in
            allocateName(parent: lookup.parent, node: node, path: name, start: 0, count: lookup.lastLength)
        }
        guard named != nil else { return -28 }
        nodes![node].links = 1
        nodes![node].mode = 0o140000 | (0o777 & ~context.pointee.creationMask)
        nodes![node].filesystem = nodes![lookup.parent].filesystem
        nodes![node].parent = Int32(lookup.parent)
        if nodes![lookup.parent].mode & 0o2000 != 0 { nodes![node].gid = nodes![lookup.parent].gid }
        let binding = VFSLocation(namespace: lookup.parentLocation.namespace,
            mount: lookup.parentLocation.mount, node: Int32(node))
        descriptions![open].mountNamespace = binding.namespace
        descriptions![open].mount = binding.mount
        Mounts.retainPath(binding)
        for i in 0..<(Int(length) + 2) { destination[i] = address[i] }
        destination[Int(length) + 2] = 0
        state.pointee.addressLength = Int(length) + 3
        state.pointee.boundKind = 1
        nodes![lookup.parent].modified = Clock.realtimeMilliseconds()
        nodes![lookup.parent].changed = nodes![lookup.parent].modified
        return 0
    }

    static func listenSocket(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, backlog: Int32, owner: Int32? = nil) -> Int64 {
        let irq = arch_irq_save()
        defer { refreshEventsLocked(); arch_irq_restore(irq) }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        if state.pointee.connected { return -22 }
        if state.pointee.domain == 2 {
            let result = listenInternetSocket(node: node)
            if result != 0 { return result }
        }
        if state.pointee.boundKind == 0 { return -22 }
        if !state.pointee.listening {
            if let owner { socketOwner(state, owner) }
            let credentials = callerCredentials()
            state.pointee.ownerUID = credentials.effectiveUID
            state.pointee.ownerGID = credentials.effectiveGID
        }
        state.pointee.listening = true
        let requested = backlog < 0 ? socketQueueCapacity : Int(backlog)
        state.pointee.backlog = requested < 1 ? 1 : (requested > socketQueueCapacity ? socketQueueCapacity : requested)
        return 0
    }

    static func connectSocket(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                              address: UnsafePointer<UInt8>, count: Int, owner: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { refreshEventsLocked(); arch_irq_restore(irq) }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        if state.pointee.domain == 2 { return connectInternetSocket(node: node, address: address, count: count, owner: owner) }
        if state.pointee.connected { return -106 }
        if state.pointee.listening { return -22 }
        let length = validateSocketAddress(address, count: count)
        if length < 0 { return length }
        var listener = -1
        if length == 0 {
            if count == 2 { return -22 }
            for i in 1..<maximumNodes where nodes![i].kind == 7 {
                let other = socketState(i)
                if other.pointee.network != state.pointee.network || other.pointee.type != state.pointee.type
                    || other.pointee.closed || other.pointee.boundKind != 2 || other.pointee.addressLength != count { continue }
                var equal = true
                for j in 2..<count where socketAddress(i)[j] != address[j] { equal = false; break }
                if equal { listener = i; break }
            }
            if listener < 0 { return -111 }
        } else {
            let lookup = resolve(context, dirfd: atCurrentDirectory, path: address.advanced(by: 2), length: Int(length))
            if lookup.error != 0 { return lookup.error }
            if lookup.node < 0 { return -2 }
            listener = lookup.node
            if nodes![listener].kind != 7 { return -111 }
            let access = permissionCheck(node: listener, requested: 2)
            if access < 0 { return access }
        }
        let server = socketState(listener)
        if server.pointee.type != state.pointee.type { return -91 }
        if server.pointee.closed || !server.pointee.listening { return -111 }
        if server.pointee.acceptCount >= server.pointee.backlog { return -11 }
        let acceptedOpen = allocateSocket(owner: server.pointee.owner, flags: 0, network: server.pointee.network,
                                         type: server.pointee.type)
        if acceptedOpen < 0 { return acceptedOpen }
        let accepted = Int(descriptions![Int(acceptedOpen)].node)
        let acceptedState = socketState(accepted)
        acceptedState.pointee.ownerUID = server.pointee.ownerUID
        acceptedState.pointee.ownerGID = server.pointee.ownerGID
        acceptedState.pointee.addressLength = server.pointee.addressLength
        for i in 0..<server.pointee.addressLength { socketAddress(accepted)[i] = socketAddress(listener)[i] }
        // SO_PEERCRED is snapshotted when the connection is established.
        socketOwner(state, owner)
        let credentials = callerCredentials()
        state.pointee.ownerUID = credentials.effectiveUID
        state.pointee.ownerGID = credentials.effectiveGID
        pairSockets(node, accepted)
        let tail = (server.pointee.acceptHead + server.pointee.acceptCount) % socketQueueCapacity
        socketAccepts(listener)[tail] = Int32(acceptedOpen)
        server.pointee.acceptCount += 1
        descriptions![Int(acceptedOpen)].inflight = 1
        return 0
    }

    static func acceptSocket(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, flags: UInt32,
                             address: UnsafeMutablePointer<UInt8>?, capacity: Int, addressLength: inout Int) -> Int64 {
        let irq = arch_irq_save()
        defer { refreshEventsLocked(); arch_irq_restore(irq) }
        if flags & ~(nonblockFlag | closeExecFlag) != 0 || capacity < 0 { return -22 }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        if !state.pointee.listening { return -22 }
        if state.pointee.acceptCount == 0 { return -11 }
        guard let newFD = freeDescriptor(context) else { return -24 }
        let index = state.pointee.acceptHead
        let accepted = Int(socketAccepts(node)[index])
        socketAccepts(node)[index] = -1
        state.pointee.acceptHead = (index + 1) % socketQueueCapacity
        state.pointee.acceptCount -= 1
        descriptions![accepted].inflight -= 1
        descriptions![accepted].flags = 2 | (flags & nonblockFlag)
        context.pointee.descriptors[newFD] = VFSDescriptor(description: Int32(accepted), flags: flags & closeExecFlag != 0 ? 1 : 0)
        let acceptedNode = Int(descriptions![accepted].node)
        addressLength = socketState(acceptedNode).pointee.peerAddressLength
        if let address {
            let amount = capacity < addressLength ? capacity : addressLength
            for i in 0..<amount { address[i] = socketAddress(acceptedNode, peer: true)[i] }
        }
        return Int64(newFD)
    }

    static func nameSocket(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, peer: Bool,
                           address: UnsafeMutablePointer<UInt8>, capacity: Int, addressLength: inout Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if capacity < 0 { return -22 }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        if peer && !state.pointee.connected { return -107 }
        addressLength = peer ? state.pointee.peerAddressLength : state.pointee.addressLength
        let amount = capacity < addressLength ? capacity : addressLength
        for i in 0..<amount { address[i] = socketAddress(node, peer: peer)[i] }
        return 0
    }

    static func shutdownSocket(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, how: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { collectInflightSockets(); refreshEventsLocked(); arch_irq_restore(irq) }
        if how < 0 || how > 2 { return -22 }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        if !state.pointee.connected { return -107 }
        if how == 0 || how == 2 {
            state.pointee.readShutdown = true
            // Linux AF_UNIX still delivers bytes/rights that were already
            // queued. Read shutdown prevents new peer writes, then yields EOF
            // after the queued data has been consumed.
        }
        if how == 1 || how == 2 {
            state.pointee.writeShutdown = true
            if state.pointee.peer >= 0 { socketState(Int(state.pointee.peer)).pointee.remoteWriteShutdown = true }
        }
        return 0
    }

    static func socketOption(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, level: Int32, option: Int32,
                             value: UnsafeMutableRawPointer, capacity: Int, length: inout Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if capacity < 0 { return -22 }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        if level == 6 && state.pointee.domain == 2 {
            if option != 1 { return -92 }
            let amount = min(capacity, 4)
            let enabled: UInt32 = state.pointee.noDelay ? 1 : 0
            for i in 0..<amount { value.storeBytes(of: UInt8(truncatingIfNeeded: enabled >> UInt32(i * 8)), toByteOffset: i, as: UInt8.self) }
            length = amount; return 0
        }
        if level != 1 { return -92 }
        var result: Int32 = 0
        switch option {
        case 2: result = state.pointee.reuseAddress ? 1 : 0
        case 3: result = state.pointee.type // SO_TYPE
        case 4: result = 0 // SO_ERROR, no asynchronous connect in AF_UNIX
        case 7, 8: result = Int32(socketCapacity)
        case 9: result = state.pointee.keepAlive ? 1 : 0
        case 18, 19: result = 1 // SND/RCVLOWAT
        case 30: result = state.pointee.listening ? 1 : 0 // ACCEPTCONN
        case 38: result = state.pointee.domain == 2 ? 6 : 0 // PROTOCOL
        case 39: result = state.pointee.domain // DOMAIN
        case 17: // SO_PEERCRED: signed pid and 32-bit uid/gid
            if state.pointee.domain != 1 { return -92 }
            let amount = capacity < 12 ? capacity : 12
            let pid = state.pointee.connected ? Namespaces.visibleID(global: state.pointee.peerOwner,
                in: ProcessManager.currentPIDNamespace()) : 0
            for i in 0..<amount {
                let word = i < 4 ? UInt32(bitPattern: pid) : (i < 8 ? state.pointee.peerUID : state.pointee.peerGID)
                let byte = UInt8(truncatingIfNeeded: word >> UInt32((i & 3) * 8))
                value.storeBytes(of: byte, toByteOffset: i, as: UInt8.self)
            }
            length = amount
            return 0
        default: return -92
        }
        let amount = capacity < 4 ? capacity : 4
        for i in 0..<amount { value.storeBytes(of: UInt8(truncatingIfNeeded: UInt32(bitPattern: result) >> UInt32(i * 8)), toByteOffset: i, as: UInt8.self) }
        length = amount
        return 0
    }

    static func setSocketOption(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, level: Int32, option: Int32,
                                value: UnsafeRawPointer, count: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        if level == 6 && socketState(node).pointee.domain == 2 {
            if option != 1 { return -92 }
            if count < 4 { return -22 }
            // Loopback hands bytes directly to a live peer and acknowledges
            // that handoff synchronously, so no unacknowledged Nagle queue exists.
            socketState(node).pointee.noDelay = value.loadUnaligned(as: Int32.self) != 0
            return 0
        }
        if level != 1 { return -92 }
        // No silently successful timeout, credential, or buffer-size settings.
        // Linux ignores SO_REUSEADDR/KEEPALIVE for this local stream transport.
        if option == 2 || option == 9 {
            if count < 4 { return -22 }
            let enabled = value.loadUnaligned(as: Int32.self) != 0
            if option == 2 { socketState(node).pointee.reuseAddress = enabled }
            else { socketState(node).pointee.keepAlive = enabled }
            return 0
        }
        return -92
    }

    static func sendMessage(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, buffer: UnsafeRawPointer,
                            count: Int, flags: UInt32, rights: UnsafePointer<Int32>?, rightsCount: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { refreshEventsLocked(); arch_irq_restore(irq) }
        // DONTWAIT is enforced by the syscall retry policy, NOSIGNAL by signal
        // delivery there. MSG_MORE has no observable corking requirement here.
        if flags & ~UInt32(0x40 | 0x80 | 0x4000 | 0x8000) != 0 { return -95 }
        if count < 0 || rightsCount < 0 || rightsCount > maximumSCMRights || (rightsCount > 0 && rights == nil) { return -22 }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        let packet = state.pointee.type == 5
        if packet && count > socketCapacity { return -90 }
        if state.pointee.domain == 2 {
            if rightsCount != 0 { return -95 }
            if !(NetworkNamespaces.snapshot(state.pointee.network)?.loopbackUp ?? false) { return -101 }
        }
        if !state.pointee.connected { return -107 }
        if state.pointee.writeShutdown || state.pointee.peer < 0 { return -32 }
        let peer = Int(state.pointee.peer)
        let target = socketState(peer)
        if target.pointee.readShutdown || target.pointee.closed { return -32 }
        // Validate every descriptor before touching the stream or retaining any.
        for i in 0..<rightsCount { if openIndex(context, fd: rights![i]) == nil { return -9 } }
        if count == 0 && !packet { return 0 }
        let space = socketCapacity - target.pointee.dataCount
        if target.pointee.messageCount == socketQueueCapacity { return -11 }
        if packet ? count > space : space == 0 { return -11 }
        let amount = packet ? count : min(count, space)
        let recordIndex = (target.pointee.messageHead + target.pointee.messageCount) % socketQueueCapacity
        let descriptors = socketRights(peer, record: recordIndex)
        for i in 0..<rightsCount {
            let transferred = openIndex(context, fd: rights![i])!
            descriptions![transferred].references += 1
            descriptions![transferred].inflight += 1
            descriptors[i] = Int32(transferred)
        }
        socketRecords(peer)[recordIndex] = UnixSocketRecord(bytes: amount, rightsCount: rightsCount)
        target.pointee.messageCount += 1
        let tail = (target.pointee.dataHead + target.pointee.dataCount) % socketCapacity
        let source = buffer.assumingMemoryBound(to: UInt8.self)
        let bytes = socketBytes(peer)
        for i in 0..<amount { bytes[(tail + i) % socketCapacity] = source[i] }
        target.pointee.dataCount += amount
        if state.pointee.domain == 2 { NetworkNamespaces.account(state.pointee.network, bytes: amount, delivered: true) }
        return Int64(amount)
    }

    static func receiveMessage(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, buffer: UnsafeMutableRawPointer,
                               count: Int, flags: UInt32, rights: UnsafeMutablePointer<Int32>?, rightsCapacity: Int,
                               rightsCount: inout Int, messageFlags: inout UInt32) -> Int64 {
        let irq = arch_irq_save()
        defer { collectInflightSockets(); refreshEventsLocked(); arch_irq_restore(irq) }
        rightsCount = 0; messageFlags = flags & 0x40000000
        if flags & ~UInt32(2 | 0x20 | 0x40 | 0x100 | 0x40000000) != 0 { return -95 }
        if count < 0 || rightsCapacity < 0 { return -22 }
        guard let open = socketOpenIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 7 { return -88 }
        let state = socketState(node)
        let packet = state.pointee.type == 5
        if !packet && flags & (0x20 | 0x100) != 0 { return -95 }
        if !state.pointee.connected { return -107 }
        if count == 0 && !packet { return 0 }
        if state.pointee.messageCount == 0 { return state.pointee.readShutdown || state.pointee.remoteWriteShutdown || state.pointee.peer < 0 ? 0 : -11 }
        let recordIndex = state.pointee.messageHead
        let record = socketRecords(node).advanced(by: recordIndex)
        let recordBytes = record.pointee.bytes
        let amount = count < record.pointee.bytes ? count : record.pointee.bytes
        if packet && amount < recordBytes { messageFlags |= 0x20 }
        let destination = buffer.assumingMemoryBound(to: UInt8.self)
        let bytes = socketBytes(node)
        for i in 0..<amount { destination[i] = bytes[(state.pointee.dataHead + i) % socketCapacity] }
        let peek = flags & 2 != 0
        let ancillary = socketRights(node, record: recordIndex)
        let ancillaryCount = record.pointee.rightsCount
        if !peek { record.pointee.rightsCount = 0 }
        for i in 0..<ancillaryCount {
            let transferred = Int(ancillary[i])
            if !peek { ancillary[i] = -1 }
            if rights != nil && rightsCount < rightsCapacity, let newFD = freeDescriptor(context) {
                if peek { descriptions![transferred].references += 1 }
                else { descriptions![transferred].inflight -= 1 }
                context.pointee.descriptors[newFD] = VFSDescriptor(description: Int32(transferred), flags: flags & 0x40000000 != 0 ? 1 : 0)
                rights![rightsCount] = Int32(newFD)
                rightsCount += 1
            } else {
                messageFlags |= 8 // MSG_CTRUNC
                if !peek { descriptions![transferred].inflight -= 1; releaseDescription(transferred) }
            }
        }
        if !peek {
            let consumed = packet ? recordBytes : amount
            state.pointee.dataHead = (state.pointee.dataHead + consumed) % socketCapacity
            state.pointee.dataCount -= consumed
            record.pointee.bytes -= consumed
            if record.pointee.bytes == 0 {
                record.pointee = UnixSocketRecord()
                state.pointee.messageHead = (recordIndex + 1) % socketQueueCapacity
                state.pointee.messageCount -= 1
            }
        }
        return Int64(packet && flags & 0x20 != 0 ? recordBytes : amount)
    }

    static func socketReady(node: Int) -> UInt32 {
        let state = socketState(node)
        if state.pointee.listening { return state.pointee.acceptCount > 0 ? 1 : 0 }
        if !state.pointee.connected { return 0x10 }
        var ready: UInt32 = 0
        if state.pointee.messageCount > 0 || state.pointee.readShutdown || state.pointee.remoteWriteShutdown || state.pointee.peer < 0 { ready |= 1 }
        if state.pointee.readShutdown || state.pointee.remoteWriteShutdown || state.pointee.peer < 0 { ready |= 0x2000 }
        if state.pointee.peer < 0 || (state.pointee.writeShutdown && state.pointee.remoteWriteShutdown) { ready |= 0x10 }
        if state.pointee.writeShutdown || state.pointee.peer < 0 { ready |= 4 }
        else {
            let peer = socketState(Int(state.pointee.peer))
            if peer.pointee.readShutdown { ready |= 4 | 8 }
            else if peer.pointee.dataCount < socketCapacity && peer.pointee.messageCount < socketQueueCapacity { ready |= 4 }
        }
        return ready
    }

    private static func discardSocketMessages(node: Int) {
        let state = socketState(node)
        while state.pointee.messageCount > 0 {
            let index = state.pointee.messageHead
            let count = socketRecords(node)[index].rightsCount
            let rights = socketRights(node, record: index)
            // Remove the graph edges before decref: recursive close may visit
            // another socket participating in the same ancillary-fd cycle.
            socketRecords(node)[index] = UnixSocketRecord()
            state.pointee.messageHead = (index + 1) % socketQueueCapacity
            state.pointee.messageCount -= 1
            for i in 0..<count {
                let open = Int(rights[i]); rights[i] = -1
                descriptions![open].inflight -= 1
                releaseDescription(open)
            }
        }
        state.pointee.dataCount = 0
        state.pointee.dataHead = 0
    }

    private static func discardSocketAccepts(node: Int) {
        let state = socketState(node)
        while state.pointee.acceptCount > 0 {
            let index = state.pointee.acceptHead
            let open = Int(socketAccepts(node)[index])
            socketAccepts(node)[index] = -1
            state.pointee.acceptHead = (index + 1) % socketQueueCapacity
            state.pointee.acceptCount -= 1
            descriptions![open].inflight -= 1
            releaseDescription(open)
        }
    }

    // Called exactly once when the last fd/SCM reference to this OFD goes away.
    // Pathname inodes remain until unlink; abstract names disappear immediately.
    static func socketLastClose(node: Int) {
        let state = socketState(node)
        state.pointee.closed = true
        if state.pointee.peer >= 0 {
            let peer = socketState(Int(state.pointee.peer))
            peer.pointee.peer = -1
            peer.pointee.remoteWriteShutdown = true
            state.pointee.peer = -1
        }
        discardSocketMessages(node: node)
        discardSocketAccepts(node: node)
        Namespaces.releaseIdentity(global: state.pointee.owner)
        Namespaces.releaseIdentity(global: state.pointee.peerOwner)
        NetworkNamespaces.release(state.pointee.network)
        state.pointee.owner = 0; state.pointee.peerOwner = 0
    }

    // A socket may be sent through itself or through another socket. Reference
    // counting alone leaks those cycles. Ordinary fd refs are graph roots;
    // queued rights and listener queues are graph edges. Epoll interests are
    // weak and do not make an otherwise unreachable socket reachable.
    static func collectInflightSockets() {
        guard let descriptions, let nodes else { return }
        for i in 0..<maximumOpenDescriptions {
            descriptions[i].marked = descriptions[i].references > descriptions[i].inflight
        }
        var changed = true
        while changed {
            changed = false
            for i in 0..<maximumOpenDescriptions where descriptions[i].references > 0 && descriptions[i].marked {
                let node = Int(descriptions[i].node)
                if nodes[node].kind != 7 { continue }
                let state = socketState(node)
                for offset in 0..<state.pointee.messageCount {
                    let index = (state.pointee.messageHead + offset) % socketQueueCapacity
                    let record = socketRecords(node)[index]
                    for j in 0..<record.rightsCount {
                        let target = Int(socketRights(node, record: index)[j])
                        if !descriptions[target].marked { descriptions[target].marked = true; changed = true }
                    }
                }
                for offset in 0..<state.pointee.acceptCount {
                    let target = Int(socketAccepts(node)[(state.pointee.acceptHead + offset) % socketQueueCapacity])
                    if !descriptions[target].marked { descriptions[target].marked = true; changed = true }
                }
            }
        }
        for i in 0..<maximumOpenDescriptions where descriptions[i].references > 0 && !descriptions[i].marked {
            let node = Int(descriptions[i].node)
            if nodes[node].kind != 7 { continue }
            // Keep this state alive until both edge lists have been detached.
            descriptions[i].references += 1
            discardSocketMessages(node: node)
            discardSocketAccepts(node: node)
            releaseDescription(i)
        }
    }
}
