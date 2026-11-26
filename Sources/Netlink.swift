// NETLINK_ROUTE transport scoped to the socket's creation network namespace.
// Replies describe its actual software loopback and local IPv4 route.
struct RouteSocketState {
    var network: Int32 = 0
    var owner: UInt32 = 0
    var socketType: Int32 = 3
    var port: UInt32 = 0
    var groups: UInt32 = 0
    var connected = false
    var extendedACK = false
    var cappedACK = false
    var strictCheck = false
    var receiveLimit = 131072
    var sendLimit = 131072
    var receiveTimeout: UInt64 = 0
    var sendTimeout: UInt64 = 0
    var head = 0
    var count = 0
    var bytes = 0
    var overrun = false
}

enum RouteNetlink {
    static let kind: UInt32 = 14
    static let packetBytes = 32768
    static let slots = 4
    private static let header = (MemoryLayout<RouteSocketState>.stride + slots * 8 + 15) & ~15
    private static var nextPort: UInt32 = 0x80000000

    static func node(_ files: UnsafeMutablePointer<VFSContext>, fd: Int32) -> Int? {
        guard let open = POSIXVFS.openIndex(files, fd: fd) else { return nil }
        let index = Int(POSIXVFS.descriptions![open].node)
        return POSIXVFS.nodes![index].kind == kind ? index : nil
    }
    static func state(_ node: Int) -> UnsafeMutablePointer<RouteSocketState> {
        UnsafeMutableRawPointer(POSIXVFS.nodes![node].data!).assumingMemoryBound(to: RouteSocketState.self)
    }
    private static func lengths(_ node: Int) -> UnsafeMutablePointer<Int> {
        UnsafeMutableRawPointer(POSIXVFS.nodes![node].data!).advanced(by: MemoryLayout<RouteSocketState>.stride).assumingMemoryBound(to: Int.self)
    }
    private static func packet(_ node: Int, _ index: Int) -> UnsafeMutableRawPointer {
        UnsafeMutableRawPointer(POSIXVFS.nodes![node].data!).advanced(by: header + index * packetBytes)
    }
    static func create(_ files: UnsafeMutablePointer<VFSContext>, type: Int32, protocol number: Int32, owner: Int32) -> Int64 {
        if number != 0 { return -93 }
        if !NetworkNamespaces.initialize() { return -12 }
        let flags = UInt32(bitPattern: type)
        if flags & ~(UInt32(15) | POSIXVFS.nonblockFlag | POSIXVFS.closeExecFlag) != 0 { return -22 }
        if flags & 15 != 2 && flags & 15 != 3 { return -94 }
        guard let fd = POSIXVFS.freeDescriptor(files) else { return -24 }
        guard let index = POSIXVFS.allocateNode(kind: kind, mode: 0o140777, parent: 0) else { return -23 }
        POSIXVFS.nodes![index].links = 0
        guard let storage = Heap.allocate(byteCount: header + packetBytes * slots) else {
            POSIXVFS.freeNodeIfUnreferenced(index); return -12
        }
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: header + packetBytes * slots)
        POSIXVFS.nodes![index].data = storage.assumingMemoryBound(to: UInt8.self)
        POSIXVFS.nodes![index].capacity = header + packetBytes * slots
        let network = ProcessManager.currentProcess()?.pointee.namespaces.network ?? 0
        state(index).initialize(to: RouteSocketState(network: network, owner: UInt32(bitPattern: owner), socketType: Int32(flags & 15)))
        guard let open = POSIXVFS.allocateDescription(node: index, flags: 2 | (flags & POSIXVFS.nonblockFlag)) else {
            POSIXVFS.freeNodeIfUnreferenced(index); return -23
        }
        files.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & POSIXVFS.closeExecFlag != 0 ? 1 : 0)
        NetworkNamespaces.retain(network)
        return Int64(fd)
    }
    static func lastClose(_ node: Int) { NetworkNamespaces.release(state(node).pointee.network) }
    private static func portUsed(_ port: UInt32, except: Int) -> Bool {
        for i in 0..<POSIXVFS.maximumNodes where i != except && POSIXVFS.nodes![i].kind == kind {
            if state(i).pointee.network == state(except).pointee.network && state(i).pointee.port == port { return true }
        }
        return false
    }
    private static func autoBind(_ node: Int) -> Bool {
        let socket = state(node)
        if socket.pointee.port != 0 { return true }
        var port = socket.pointee.owner
        if port == 0 || portUsed(port, except: node) {
            var attempts = 0
            while attempts < POSIXVFS.maximumNodes + 1 {
                port = nextPort; nextPort &+= 1
                if nextPort < 0x80000000 { nextPort = 0x80000000 }
                if !portUsed(port, except: node) { break }
                attempts += 1
            }
            if attempts > POSIXVFS.maximumNodes { return false }
        }
        socket.pointee.port = port; return true
    }
    static func addressValid(_ address: UnsafeRawPointer, count: Int) -> Bool {
        count >= 12 && address.loadUnaligned(as: UInt16.self) == 16
    }
    static func bind(_ node: Int, address: UnsafeRawPointer, count: Int) -> Int64 {
        if !addressValid(address, count: count) { return -22 }
        let port = address.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
        let groups = address.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        if groups & ~UInt32(1) != 0 { return -95 }
        let socket = state(node)
        if socket.pointee.port != 0 && port != socket.pointee.port { return -22 }
        if port == 0 { if !autoBind(node) { return -98 } }
        else {
            if portUsed(port, except: node) { return -98 }
            socket.pointee.port = port
        }
        socket.pointee.groups = groups
        return 0
    }
    static func connect(_ node: Int, address: UnsafeRawPointer, count: Int) -> Int64 {
        let checked = destination(address, count: count)
        if checked < 0 { return checked }
        if !autoBind(node) { return -98 }
        state(node).pointee.connected = true; return 0
    }
    static func destination(_ address: UnsafeRawPointer, count: Int) -> Int64 {
        if !addressValid(address, count: count) { return -22 }
        if address.loadUnaligned(fromByteOffset: 4, as: UInt32.self) != 0 { return -111 }
        if address.loadUnaligned(fromByteOffset: 8, as: UInt32.self) != 0 { return -1 }
        return 0
    }
    static func name(_ node: Int, peer: Bool, buffer: UnsafeMutableRawPointer, capacity: Int) -> Int {
        var address: (UInt32, UInt32, UInt32) = (16, peer ? 0 : state(node).pointee.port, peer ? 0 : state(node).pointee.groups)
        withUnsafeBytes(of: &address) { bytes in buffer.copyMemory(from: bytes.baseAddress!, byteCount: min(capacity, 12)) }
        return 12
    }
    static func ready(_ node: Int) -> UInt32 {
        let socket = state(node).pointee
        return (socket.count > 0 ? 1 : 0) | (socket.count < slots && socket.bytes < socket.receiveLimit ? 4 : 0) | (socket.overrun ? 8 : 0)
    }
    static func receive(_ node: Int, buffer: UnsafeMutableRawPointer, count: Int, flags: UInt32, returnedFlags: inout UInt32) -> Int64 {
        if flags & ~UInt32(2 | 0x20 | 0x40) != 0 { return -95 }
        if count < 0 { return -22 }
        let socket = state(node)
        if socket.pointee.overrun { socket.pointee.overrun = false; return -105 }
        if socket.pointee.count == 0 { return -11 }
        let size = lengths(node)[socket.pointee.head]
        let copied = min(count, size)
        if copied > 0 { buffer.copyMemory(from: UnsafeRawPointer(packet(node, socket.pointee.head)), byteCount: copied) }
        returnedFlags = count < size ? 0x20 : 0
        if flags & 2 == 0 {
            socket.pointee.head = (socket.pointee.head + 1) % slots
            socket.pointee.count -= 1; socket.pointee.bytes -= size
        }
        return Int64(flags & 0x20 != 0 ? size : copied)
    }
    private static func notifyLink(network: Int32, value: NetworkNamespace) {
        for i in 0..<POSIXVFS.maximumNodes where POSIXVFS.nodes![i].kind == kind {
            let socket = state(i)
            if socket.pointee.network != network || socket.pointee.groups & 1 == 0 { continue }
            if socket.pointee.count == slots { socket.pointee.overrun = true; continue }
            let index = (socket.pointee.head + socket.pointee.count) % slots
            let size = LoopbackNetlink.notification(network: value, output: packet(i, index))
            if size > socket.pointee.receiveLimit - socket.pointee.bytes { socket.pointee.overrun = true; continue }
            lengths(i)[index] = size; socket.pointee.count += 1; socket.pointee.bytes += size
        }
    }
    static func send(_ node: Int, buffer: UnsafeRawPointer, count: Int, flags: UInt32) -> Int64 {
        if flags & ~UInt32(0x40 | 0x4000) != 0 { return -95 }
        if count < 16 || count > packetBytes - 20 { return count > packetBytes - 20 ? -90 : -22 }
        let socket = state(node)
        if count > socket.pointee.sendLimit { return -90 }
        if !autoBind(node) { return -98 }
        var cursor = 0, messages = 0
        while cursor < count {
            if count - cursor < 16 { return -22 }
            let length = Int(buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self))
            if length < 16 || length > count - cursor { return -22 }
            if buffer.loadUnaligned(fromByteOffset: cursor + 6, as: UInt16.self) & 1 == 0 { return -22 }
            cursor += (length + 3) & ~3; messages += 1
        }
        if messages > slots - socket.pointee.count { return -11 }
        guard var network = NetworkNamespaces.snapshot(socket.pointee.network) else { return -22 }
        let original = network
        cursor = 0
        var required = 0, queued = 0
        // Build only in unused receive slots and mutate a private network-state
        // copy. Queue pressure or malformed framing cannot partially apply a
        // device change or consume an earlier reply.
        for _ in 0..<messages {
            let request = buffer.advanced(by: cursor)
            let length = Int(request.loadUnaligned(as: UInt32.self))
            let index = (socket.pointee.head + socket.pointee.count + queued) % slots
            let size = LoopbackNetlink.reply(request: request, length: length, port: socket.pointee.port,
                capped: socket.pointee.cappedACK, network: &network, output: packet(node, index))
            if size > 0 { lengths(node)[index] = size; required += size; queued += 1 }
            cursor += (length + 3) & ~3
        }
        if required > socket.pointee.receiveLimit - socket.pointee.bytes { return -11 }
        NetworkNamespaces.configure(socket.pointee.network, from: network)
        socket.pointee.count += queued; socket.pointee.bytes += required
        if network.loopbackUp != original.loopbackUp || network.mtu != original.mtu {
            notifyLink(network: socket.pointee.network, value: network)
        }
        return Int64(count)
    }
    static func option(_ node: Int, level: Int32, option: Int32, buffer: UnsafeMutableRawPointer, capacity: Int, length: inout Int) -> Int64 {
        let socket = state(node).pointee
        if level == 1 && (option == 20 || option == 21) {
            let milliseconds = option == 20 ? socket.receiveTimeout : socket.sendTimeout
            var value = (Int64(milliseconds / 1000), Int64(milliseconds % 1000 * 1000))
            length = min(capacity, 16)
            withUnsafeBytes(of: &value) { buffer.copyMemory(from: $0.baseAddress!, byteCount: length) }
            return 0
        }
        let value: Int32
        if level == 1 {
            switch option {
            case 3: value = socket.socketType
            case 4: value = socket.overrun ? 105 : 0; state(node).pointee.overrun = false
            case 38: value = 0
            case 7: value = Int32(socket.sendLimit)
            case 8: value = Int32(socket.receiveLimit)
            case 39: value = 16
            default: return -92
            }
        } else if level == 270 {
            if option == 10 { value = socket.cappedACK ? 1 : 0 }
            else if option == 11 { value = socket.extendedACK ? 1 : 0 }
            else if option == 12 { value = socket.strictCheck ? 1 : 0 }
            else { return -92 }
        } else { return -92 }
        var stored = value; length = min(capacity, 4)
        withUnsafeBytes(of: &stored) { buffer.copyMemory(from: $0.baseAddress!, byteCount: length) }
        return 0
    }
    static func setOption(_ node: Int, level: Int32, option: Int32, buffer: UnsafeRawPointer, count: Int) -> Int64 {
        let socket = state(node)
        if level == 1 && (option == 20 || option == 21) {
            if count < 16 { return -22 }
            let seconds = buffer.loadUnaligned(as: Int64.self), micros = buffer.loadUnaligned(fromByteOffset: 8, as: Int64.self)
            if seconds < 0 || micros < 0 || micros >= 1000000 || UInt64(seconds) > (UInt64.max - 999) / 1000 { return -33 }
            let value = UInt64(seconds) * 1000 + UInt64((micros + 999) / 1000)
            if option == 20 { socket.pointee.receiveTimeout = value } else { socket.pointee.sendTimeout = value }
            return 0
        }
        if count < 4 { return -22 }
        let value = buffer.loadUnaligned(as: Int32.self)
        if level == 1 && (option == 7 || option == 8 || option == 32 || option == 33) {
            if (option == 32 || option == 33) && !POSIXVFS.callerCredentials().has(12) { return -1 }
            if value < 0 { return -22 }
            let effective = min(max(Int(value) * 2, 256), packetBytes * slots)
            if option == 7 || option == 32 { socket.pointee.sendLimit = effective } else { socket.pointee.receiveLimit = effective }
            return 0
        }
        if level == 270 {
            if option == 10 { socket.pointee.cappedACK = value != 0; return 0 }
            if option == 11 { socket.pointee.extendedACK = value != 0; return 0 }
            if option == 12 { socket.pointee.strictCheck = value != 0; return 0 }
            if option == 1 || option == 2 {
                if value < 1 || value > 32 { return -22 }
                let bit = UInt32(1) << UInt32(value - 1)
                if option == 1 { socket.pointee.groups |= bit } else { socket.pointee.groups &= ~bit }
                return 0
            }
        }
        return -92
    }
}
