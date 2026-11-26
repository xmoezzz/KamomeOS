// Genuine bounded devpts instances and Unix-98 PTY endpoints. Every ptmx open
// allocates an independent pair; dup/fork share its OFD, and open slaves pin the
// actual mount. Anonymous master nodes own the same public ptmx inode identity.
// No process can acquire a controlling PTY yet: that needs a process terminal
// identity distinct from the global UART, and the relevant ioctl rejects it.
private struct DevPTSOptions {
    var uid: UInt32 = 0
    var gid: UInt32 = 0
    var explicitUID = false
    var explicitGID = false
    var mode: UInt32 = 0o600
    var ptmxMode: UInt32 = 0
    var maximum: Int = 32
}

private struct DevPTSInstance {
    var magic: UInt64 = 0x7377707473667331
    var active = true
    var options = DevPTSOptions()
}

private struct DevPTSPair {
    var root: Int
    var rootSerial: UInt64
    var index: Int
    var masterNode: Int
    var slaveNode: Int
    var endpointNodes = 2
    var masters = 0
    var slaves = 0
    var slaveSeen = false
    var locked = true
    var hungUp = false
    var line: PTYLine
}

private struct DevPTSOptionText {
    var buffer: UnsafeMutablePointer<UInt8>
    var capacity: Int
    var count = 0
    var overflow = false
    mutating func byte(_ value: UInt8) {
        if count < capacity { buffer[count] = value; count += 1 }
        else { overflow = true }
    }
    mutating func text(_ value: StaticString) {
        for i in 0..<value.utf8CodeUnitCount { byte(value.utf8Start[i]) }
    }
    mutating func number(_ value: UInt32, base: UInt32 = 10, digits: Int = 1) {
        if value >= base || digits > 1 { number(value / base, base: base, digits: digits - 1) }
        byte(48 + UInt8(value % base))
    }
}

enum DevPTS {
    static let filesystemMagic: UInt64 = 0x1cd1
    static let masterKind: UInt32 = 20
    static let slaveKind: UInt32 = 21
    static let multiplexerKind: UInt32 = 22
    static let maximumPairs = 32
    private static var allocatedPairs = 0
    private static let instanceBytes = MemoryLayout<DevPTSInstance>.stride
        + maximumPairs * MemoryLayout<UnsafeMutablePointer<DevPTSPair>?>.stride

    private static func instance(_ root: Int) -> UnsafeMutablePointer<DevPTSInstance>? {
        guard root >= 0, let nodes = POSIXVFS.nodes, nodes[root].kind == 2,
              nodes[root].capacity == instanceBytes, let data = nodes[root].data else { return nil }
        let value = UnsafeMutableRawPointer(data).assumingMemoryBound(to: DevPTSInstance.self)
        return value.pointee.magic == 0x7377707473667331 ? value : nil
    }
    static func isDirectory(_ node: Int) -> Bool { instance(node) != nil }
    private static func slots(_ instance: UnsafeMutablePointer<DevPTSInstance>) -> UnsafeMutablePointer<UnsafeMutablePointer<DevPTSPair>?> {
        UnsafeMutableRawPointer(instance).advanced(by: MemoryLayout<DevPTSInstance>.stride)
            .assumingMemoryBound(to: UnsafeMutablePointer<DevPTSPair>?.self)
    }
    private static func root(filesystem: Int32) -> Int? {
        for node in 1..<POSIXVFS.maximumNodes where POSIXVFS.nodes![node].filesystem == filesystem {
            if instance(node) != nil { return node }
        }
        return nil
    }
    private static func pair(_ node: Int) -> UnsafeMutablePointer<DevPTSPair>? {
        let value = POSIXVFS.nodes![node]
        guard value.kind == masterKind || value.kind == slaveKind, let data = value.data else { return nil }
        return UnsafeMutableRawPointer(data).load(as: UnsafeMutablePointer<DevPTSPair>.self)
    }
    static func isEndpoint(_ node: Int) -> Bool {
        let kind = POSIXVFS.nodes![node].kind
        return kind == masterKind || kind == slaveKind
    }
    static func inodeNumber(node: Int) -> UInt64? {
        let kind = POSIXVFS.nodes![node].kind
        if kind == multiplexerKind || kind == masterKind { return 2 }
        if kind == slaveKind, let value = pair(node) { return UInt64(value.pointee.index + 3) }
        return isDirectory(node) ? 1 : nil
    }

    private static func matches(_ data: UnsafePointer<UInt8>, start: Int, count: Int, _ text: StaticString) -> Bool {
        if count != text.utf8CodeUnitCount { return false }
        for i in 0..<count where data[start + i] != text.utf8Start[i] { return false }
        return true
    }
    private static func options(_ data: UnsafePointer<UInt8>?, length: Int) -> DevPTSOptions? {
        var result = DevPTSOptions()
        if length == 0 { return result }
        guard let data, length > 0 else { return nil }
        var start = 0
        while start < length {
            var end = start
            while end < length && data[end] != 44 { end += 1 }
            if end == start { return nil }
            if !matches(data, start: start, count: end - start, "newinstance") {
                var equal = start
                while equal < end && data[equal] != 61 { equal += 1 }
                if equal == end || equal + 1 == end { return nil }
                let uid = matches(data, start: start, count: equal - start, "uid")
                let gid = matches(data, start: start, count: equal - start, "gid")
                let mode = matches(data, start: start, count: equal - start, "mode")
                let ptmx = matches(data, start: start, count: equal - start, "ptmxmode")
                let maximum = matches(data, start: start, count: equal - start, "max")
                if !uid && !gid && !mode && !ptmx && !maximum { return nil }
                let base: UInt32 = mode || ptmx ? 8 : 10
                var value: UInt32 = 0
                for i in equal + 1..<end {
                    let byte = data[i]
                    if byte < 48 || UInt32(byte - 48) >= base { return nil }
                    let digit = UInt32(byte - 48)
                    if value > (UInt32.max - digit) / base { return nil }
                    value = value * base + digit
                }
                if uid || gid {
                    if value == UInt32.max { return nil }
                    if uid { result.uid = value; result.explicitUID = true }
                    else { result.gid = value; result.explicitGID = true }
                } else if mode || ptmx {
                    if value > 0o777 { return nil }
                    if mode { result.mode = value } else { result.ptmxMode = value }
                } else {
                    if value > UInt32(maximumPairs) { return nil }
                    result.maximum = Int(value)
                }
            }
            if end + 1 == length { return nil }
            start = end + 1
        }
        return result
    }

    static func populate(root: Int, filesystem: Int32, data: UnsafePointer<UInt8>?, length: Int) -> Int64 {
        guard let settings = options(data, length: length) else { return -22 }
        guard let memory = Heap.allocate(byteCount: instanceBytes) else { return -12 }
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: instanceBytes)
        let state = memory.bindMemory(to: DevPTSInstance.self, capacity: 1)
        state.initialize(to: DevPTSInstance(options: settings))
        slots(state).initialize(repeating: nil, count: maximumPairs)
        POSIXVFS.nodes![root].data = memory.assumingMemoryBound(to: UInt8.self)
        POSIXVFS.nodes![root].capacity = instanceBytes
        POSIXVFS.nodes![root].mode = 0o40755
        POSIXVFS.nodes![root].uid = 0; POSIXVFS.nodes![root].gid = 0
        guard let node = POSIXVFS.allocateNode(kind: multiplexerKind, mode: 0o20000 | settings.ptmxMode, parent: root) else { return -28 }
        POSIXVFS.nodes![node].filesystem = filesystem
        POSIXVFS.nodes![node].rdev = DeviceNumbers.encode(major: 5, minor: 2)
        POSIXVFS.nodes![node].uid = 0; POSIXVFS.nodes![node].gid = 0
        let name: StaticString = "ptmx"
        guard POSIXVFS.allocateName(parent: root, node: node, path: name.utf8Start, start: 0, count: name.utf8CodeUnitCount) != nil else {
            POSIXVFS.nodes![node].links = 0; POSIXVFS.freeNodeIfUnreferenced(node); return -28
        }
        return 0
    }

    static func destroyFilesystem(_ filesystem: Int32) {
        // A final anonymous endpoint may be freed just after the last path
        // lease. Its pair retains a root inode reference until then; generic
        // freeNode owns root.data and releases it at that final reference.
        if let node = root(filesystem: filesystem), let state = instance(node) { state.pointee.active = false }
    }

    static func renderOptions(filesystem: Int32, buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        guard let node = root(filesystem: filesystem), let state = instance(node) else { return 0 }
        let value = state.pointee.options
        var output = DevPTSOptionText(buffer: buffer, capacity: count)
        if value.explicitUID { output.text(",uid="); output.number(value.uid) }
        if value.explicitGID { output.text(",gid="); output.number(value.gid) }
        output.text(",mode="); output.number(value.mode, base: 8, digits: 3)
        output.text(",ptmxmode="); output.number(value.ptmxMode, base: 8, digits: 3)
        output.text(",max="); output.number(UInt32(value.maximum))
        return output.overflow ? -28 : output.count
    }

    private static func unlinkSlave(_ value: UnsafeMutablePointer<DevPTSPair>) {
        let slave = value.pointee.slaveNode
        for i in 0..<POSIXVFS.maximumNodes where POSIXVFS.entries![i].node == Int32(slave) {
            POSIXVFS.removeName(i); break
        }
    }

    private static func allocate(_ context: UnsafeMutablePointer<VFSContext>, root: Int,
                                 flags: UInt32, location: VFSLocation) -> Int64 {
        guard let state = instance(root), state.pointee.active else { return -19 }
        if !Mounts.writable(location) { return -30 }
        if allocatedPairs >= maximumPairs { return -28 }
        var index = -1
        for i in 0..<state.pointee.options.maximum where slots(state)[i] == nil { index = i; break }
        if index < 0 { return -28 }
        guard let fd = POSIXVFS.freeDescriptor(context) else { return -24 }
        let size = MemoryLayout<DevPTSPair>.stride + PTYLine.storageBytes
        guard let storage = Heap.allocate(byteCount: size) else { return -12 }
        guard let masterData = Heap.allocate(byteCount: MemoryLayout<UnsafeMutablePointer<DevPTSPair>>.stride) else { Heap.deallocate(storage); return -12 }
        guard let slaveData = Heap.allocate(byteCount: MemoryLayout<UnsafeMutablePointer<DevPTSPair>>.stride) else {
            Heap.deallocate(masterData); Heap.deallocate(storage); return -12
        }
        guard let master = POSIXVFS.allocateNode(kind: masterKind, mode: 0o20666, parent: root) else {
            Heap.deallocate(slaveData); Heap.deallocate(masterData); Heap.deallocate(storage); return -28
        }
        POSIXVFS.nodes![master].links = 0
        guard let slave = POSIXVFS.allocateNode(kind: slaveKind, mode: 0o20000 | state.pointee.options.mode, parent: root) else {
            POSIXVFS.freeNodeIfUnreferenced(master)
            Heap.deallocate(slaveData); Heap.deallocate(masterData); Heap.deallocate(storage); return -28
        }
        let value = storage.bindMemory(to: DevPTSPair.self, capacity: 1)
        let line = PTYLine(storage: storage.advanced(by: MemoryLayout<DevPTSPair>.stride).assumingMemoryBound(to: UInt8.self))
        value.initialize(to: DevPTSPair(root: root, rootSerial: POSIXVFS.nodes![root].serial, index: index,
            masterNode: master, slaveNode: slave, line: line))
        masterData.storeBytes(of: value, as: UnsafeMutablePointer<DevPTSPair>.self)
        slaveData.storeBytes(of: value, as: UnsafeMutablePointer<DevPTSPair>.self)
        POSIXVFS.nodes![master].data = masterData.assumingMemoryBound(to: UInt8.self)
        POSIXVFS.nodes![slave].data = slaveData.assumingMemoryBound(to: UInt8.self)
        POSIXVFS.nodes![master].rdev = DeviceNumbers.encode(major: 5, minor: 2)
        POSIXVFS.nodes![slave].rdev = DeviceNumbers.encode(major: 136, minor: UInt32(index))
        let credentials = POSIXVFS.callerCredentials(), settings = state.pointee.options
        POSIXVFS.nodes![slave].uid = settings.explicitUID ? settings.uid : credentials.filesystemUID
        POSIXVFS.nodes![slave].gid = settings.explicitGID ? settings.gid : credentials.filesystemGID
        POSIXVFS.nodes![root].references += 1; allocatedPairs += 1; slots(state)[index] = value
        let entry = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 12) { name -> Int? in
            var output = DevPTSOptionText(buffer: name.baseAddress!, capacity: 12)
            output.number(UInt32(index))
            return POSIXVFS.allocateName(parent: root, node: slave, path: UnsafePointer(name.baseAddress!), start: 0, count: output.count)
        }
        guard entry != nil else {
            POSIXVFS.nodes![slave].links = 0; POSIXVFS.freeNodeIfUnreferenced(slave)
            POSIXVFS.freeNodeIfUnreferenced(master); return -28
        }
        let path = VFSLocation(namespace: location.namespace, mount: location.mount, node: Int32(master))
        let status = flags & ~UInt32(0x40 | 0x80 | 0x100 | 0x200 | 0x80000)
        guard let open = POSIXVFS.allocateDescription(node: master, flags: status, location: path) else {
            unlinkSlave(value); POSIXVFS.freeNodeIfUnreferenced(master); return -23
        }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & POSIXVFS.closeExecFlag != 0 ? 1 : 0)
        return Int64(fd)
    }

    static func specialOpen(_ context: UnsafeMutablePointer<VFSContext>, node: Int,
                            flags: UInt32, location: VFSLocation) -> Int64? {
        let kind = POSIXVFS.nodes![node].kind
        if kind == multiplexerKind { return allocate(context, root: Int(POSIXVFS.nodes![node].parent), flags: flags, location: location) }
        if kind == masterKind { return -6 } // Reopening the multiplexer allocates; an existing master is dup'ed.
        if kind == slaveKind {
            guard let value = pair(node), !value.pointee.hungUp, value.pointee.masters > 0 else { return -5 }
            if value.pointee.locked { return -5 }
        }
        return nil
    }

    static func descriptionOpened(_ open: Int) {
        let description = POSIXVFS.descriptions![open]
        guard description.flags & POSIXVFS.pathFlag == 0, let value = pair(Int(description.node)) else { return }
        if POSIXVFS.nodes![Int(description.node)].kind == masterKind { value.pointee.masters += 1 }
        else { value.pointee.slaves += 1; value.pointee.slaveSeen = true }
    }
    static func descriptionClosed(_ open: Int) {
        let description = POSIXVFS.descriptions![open]
        guard description.flags & POSIXVFS.pathFlag == 0, let value = pair(Int(description.node)) else { return }
        if POSIXVFS.nodes![Int(description.node)].kind == masterKind {
            value.pointee.masters -= 1
            if value.pointee.masters == 0 {
                value.pointee.hungUp = true
                value.pointee.line.flushInput(); value.pointee.line.flushOutput()
                unlinkSlave(value)
            }
        } else { value.pointee.slaves -= 1 }
    }
    static func destroyNode(_ node: Int) {
        guard let value = pair(node) else { return }
        value.pointee.endpointNodes -= 1
        if value.pointee.endpointNodes != 0 { return }
        let root = value.pointee.root
        if POSIXVFS.nodes![root].serial == value.pointee.rootSerial, let state = instance(root) {
            slots(state)[value.pointee.index] = nil
        }
        allocatedPairs -= 1
        Heap.deallocate(UnsafeMutableRawPointer(value))
        POSIXVFS.nodes![root].references -= 1
        POSIXVFS.freeNodeIfUnreferenced(root)
    }

    static func read(node: Int, buffer: UnsafeMutableRawPointer, count: Int, flags: UInt32) -> Int64 {
        guard let value = pair(node) else { return -5 }
        if count == 0 { return 0 }
        if POSIXVFS.nodes![node].kind == masterKind {
            let result = value.pointee.line.masterRead(buffer, count: count)
            if result == -11 && value.pointee.slaveSeen && value.pointee.slaves == 0 { return -5 }
            return result
        }
        if value.pointee.hungUp { return 0 }
        return value.pointee.line.slaveRead(buffer, count: count, nonblocking: flags & POSIXVFS.nonblockFlag != 0)
    }
    static func write(node: Int, buffer: UnsafeRawPointer, count: Int) -> Int64 {
        guard let value = pair(node) else { return -5 }
        if count == 0 { return 0 }
        if value.pointee.hungUp { return -5 }
        return POSIXVFS.nodes![node].kind == masterKind
            ? value.pointee.line.masterWrite(buffer, count: count) : value.pointee.line.slaveWrite(buffer, count: count)
    }
    static func ready(node: Int) -> UInt32 {
        guard let value = pair(node) else { return 8 }
        if POSIXVFS.nodes![node].kind == masterKind {
            var ready: UInt32 = value.pointee.line.outputCount > 0 ? 1 : 0
            if value.pointee.line.acceptsInput { ready |= 4 }
            if value.pointee.slaveSeen && value.pointee.slaves == 0 { ready |= 0x10 }
            return ready
        }
        if value.pointee.hungUp { return 0x1d }
        return (value.pointee.line.readable ? 1 : 0) | (value.pointee.line.acceptsOutput ? 4 : 0)
    }

    private static func peer(_ context: UnsafeMutablePointer<VFSContext>, open: Int,
                             value: UnsafeMutablePointer<DevPTSPair>, argument: UInt64) -> Int64 {
        let allowed: UInt64 = 3 | 0x100 | 0x800 | 0x80000
        if argument & ~allowed != 0 || argument & 3 == 3 { return -22 }
        if value.pointee.locked || value.pointee.hungUp { return -5 }
        let flags = UInt32(argument), node = value.pointee.slaveNode
        let requested: UInt32 = flags & 3 == 0 ? 4 : (flags & 3 == 1 ? 2 : 6)
        let permission = POSIXVFS.permissionCheck(node: node, requested: requested)
        if permission < 0 { return permission }
        if let result = POSIXVFS.cgroupOpen(node: node, flags: flags, tid: POSIXVFS.procCallerTID()), result < 0 { return result }
        let path = Mounts.description(open)
        if Mounts.flags(path) & Mounts.noDevice != 0 { return -13 }
        guard let fd = POSIXVFS.freeDescriptor(context) else { return -24 }
        let location = VFSLocation(namespace: path.namespace, mount: path.mount, node: Int32(node))
        guard let description = POSIXVFS.allocateDescription(node: node, flags: flags & ~UInt32(0x100 | 0x80000), location: location) else { return -23 }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(description), flags: flags & POSIXVFS.closeExecFlag != 0 ? 1 : 0)
        return Int64(fd)
    }

    static func ioctl(_ context: UnsafeMutablePointer<VFSContext>, open: Int, request: UInt64,
                      argument: UInt64, buffer: UnsafeMutableRawPointer) -> Int64 {
        let node = Int(POSIXVFS.descriptions![open].node)
        guard let value = pair(node) else { return -25 }
        let master = POSIXVFS.nodes![node].kind == masterKind
        if request == 0x80045430 || request == 0x40045431 || request == 0x80045439 || request == 0x5441 {
            if !master { return -25 }
            if request == 0x80045430 { buffer.storeBytes(of: UInt32(value.pointee.index), as: UInt32.self); return 0 }
            if request == 0x40045431 { value.pointee.locked = buffer.loadUnaligned(as: Int32.self) != 0; return 0 }
            if request == 0x80045439 { buffer.storeBytes(of: Int32(value.pointee.locked ? 1 : 0), as: Int32.self); return 0 }
            return peer(context, open: open, value: value, argument: argument)
        }
        if value.pointee.hungUp { return -5 }
        return value.pointee.line.ioctl(master: master, request: request, argument: argument, buffer: buffer)
    }
}
