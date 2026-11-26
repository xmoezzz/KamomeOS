// Linux AArch64 socket ABI. Every user output range is checked before receiving
// a message or installing descriptors, so EFAULT cannot consume queued rights.
extension Syscalls {
    private static func userUInt32(_ p: UnsafeMutablePointer<UserProcess>, _ address: UInt64) -> UInt32? {
        let target = buffer().advanced(by: 25000)
        guard VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: target, count: 4) else { return nil }
        return target.load(as: UInt32.self)
    }
    private static func outputUInt32(_ p: UnsafeMutablePointer<UserProcess>, _ address: UInt64, _ value: UInt32) -> Bool {
        let target = buffer().advanced(by: 25000); target.storeBytes(of: value, as: UInt32.self)
        return VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(target), user: address, count: 4)
    }
    static func socketShouldBlock(_ p: UnsafeMutablePointer<UserProcess>, number: UInt64, a: UInt64, c: UInt64, d: UInt64) -> Bool {
        if number == 278 { return c & 1 == 0 }
        guard let files = p.pointee.context else { return false }
        if POSIXVFS.isNonBlocking(files, fd: Int32(truncatingIfNeeded: a)) { return false }
        if number == 211 || number == 212 { return c & 0x40 == 0 }
        if number == 206 || number == 207 { return d & 0x40 == 0 }
        return number == 202 || number == 203 || number == 242
    }
    static func resumeSocket(_ p: UnsafeMutablePointer<UserProcess>) -> Int64 {
        socketOperation(p, number: p.pointee.argument0, a: p.pointee.argument1, b: p.pointee.argument2,
            c: p.pointee.argument3, d: p.pointee.argument4, e: p.pointee.argument5, f: p.pointee.argument6)
    }
    static func socketOperation(_ p: UnsafeMutablePointer<UserProcess>, number: UInt64,
                                 a: UInt64, b: UInt64, c: UInt64, d: UInt64, e: UInt64, f: UInt64) -> Int64 {
        guard let files = p.pointee.context else { return -9 }
        let fd = Int32(truncatingIfNeeded: a)
        if number == 198 && a == 16 {
            return RouteNetlink.create(files, type: Int32(truncatingIfNeeded: b), protocol: Int32(truncatingIfNeeded: c),
                owner: ProcessManager.visibleID(p, global: p.pointee.tgid))
        }
        if number != 198 && number != 199 && number != 278, let node = RouteNetlink.node(files, fd: fd) {
            return netlinkOperation(p, node: node, number: number, a: a, b: b, c: c, d: d, e: e, f: f)
        }
        let address = buffer().advanced(by: 23552).assumingMemoryBound(to: UInt8.self)
        switch number {
        case 198: return POSIXVFS.socket(files, domain: fd, type: Int32(truncatingIfNeeded: b), protocol: Int32(truncatingIfNeeded: c), owner: p.pointee.tgid)
        case 199:
            guard valid(p, d, 8, write: true) else { return -14 }
            let result = POSIXVFS.socketPair(files, domain: fd, type: Int32(truncatingIfNeeded: b), protocol: Int32(truncatingIfNeeded: c), owner: p.pointee.tgid, output: buffer().assumingMemoryBound(to: Int32.self))
            if result < 0 { return result }
            return copyOut(p, d, 8) ? 0 : -14
        case 200, 203:
            guard c >= 2, c <= 110 else { return -22 }
            guard VirtualMemory.copyIn(root: p.pointee.root, user: b, kernel: UnsafeMutableRawPointer(address), count: Int(c)) else { return -14 }
            if number == 200 { return POSIXVFS.bindSocket(files, fd: fd, address: UnsafePointer(address), count: Int(c)) }
            return POSIXVFS.connectSocket(files, fd: fd, address: UnsafePointer(address), count: Int(c), owner: p.pointee.tgid)
        case 201: return POSIXVFS.listenSocket(files, fd: fd, backlog: Int32(truncatingIfNeeded: b), owner: p.pointee.tgid)
        case 202, 204, 205, 242:
            var capacity = 0
            if b != 0 || number == 204 || number == 205 {
                guard let length = userUInt32(p, c), length <= UInt32(Int32.max), valid(p, c, 4, write: true) else { return -14 }
                capacity = Int(length < 110 ? length : 110)
                if !valid(p, b, capacity, write: true) { return -14 }
            }
            var length = 0
            let result: Int64
            if number == 202 || number == 242 {
                result = POSIXVFS.acceptSocket(files, fd: fd, flags: number == 242 ? UInt32(truncatingIfNeeded: d) : 0,
                    address: b == 0 ? nil : address, capacity: capacity, addressLength: &length)
            } else {
                result = POSIXVFS.nameSocket(files, fd: fd, peer: number == 205, address: address, capacity: capacity, addressLength: &length)
            }
            if result < 0 { return result }
            if b != 0 || number == 204 || number == 205 {
                let used = length < capacity ? length : capacity
                if !VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(address), user: b, count: used) || !outputUInt32(p, c, UInt32(length)) { return -14 }
            }
            return result
        case 206, 207:
            let sending = number == 206
            if c > UInt64(Int.max) { return -22 }
            if sending && c > UInt64(POSIXVFS.socketCapacity) && POSIXVFS.isSequencedPacket(files, fd: fd) { return -90 }
            let amount = Int(c < UInt64(ioBytes) ? c : UInt64(ioBytes))
            guard valid(p, b, amount, write: !sending) else { return -14 }
            if sending {
                if e != 0 { return -106 }
                guard VirtualMemory.copyIn(root: p.pointee.root, user: b, kernel: buffer(), count: amount) else { return -14 }
                let result = POSIXVFS.sendMessage(files, fd: fd, buffer: UnsafeRawPointer(buffer()), count: amount,
                    flags: UInt32(truncatingIfNeeded: d), rights: nil, rightsCount: 0)
                if result == -32 && d & 0x4000 == 0 { _ = Signals.queue(p, signal: 13) }
                return result
            }
            var nameCapacity = 0
            if e != 0 {
                guard let length = userUInt32(p, f), length <= UInt32(Int32.max), valid(p, f, 4, write: true) else { return -14 }
                nameCapacity = Int(length < 110 ? length : 110)
                if !valid(p, e, nameCapacity, write: true) { return -14 }
            }
            var rightsCount = 0, messageFlags: UInt32 = 0
            let result = POSIXVFS.receiveMessage(files, fd: fd, buffer: buffer(), count: amount,
                flags: UInt32(truncatingIfNeeded: d), rights: nil, rightsCapacity: 0, rightsCount: &rightsCount, messageFlags: &messageFlags)
            if result < 0 { return result }
            if result > 0 && !copyOut(p, b, min(Int(result), amount)) { return -14 }
            if e != 0 {
                var length = 0
                let named = POSIXVFS.nameSocket(files, fd: fd, peer: true, address: address, capacity: nameCapacity, addressLength: &length)
                if named < 0 { return named }
                if !VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(address), user: e, count: length < nameCapacity ? length : nameCapacity) || !outputUInt32(p, f, UInt32(length)) { return -14 }
            }
            return result
        case 208:
            if e > 1024 { return -22 }
            let value = buffer().advanced(by: 23040)
            guard VirtualMemory.copyIn(root: p.pointee.root, user: d, kernel: value, count: Int(e)) else { return -14 }
            return POSIXVFS.setSocketOption(files, fd: fd, level: Int32(truncatingIfNeeded: b), option: Int32(truncatingIfNeeded: c), value: UnsafeRawPointer(value), count: Int(e))
        case 209:
            guard let size = userUInt32(p, e), size <= UInt32(Int32.max), valid(p, e, 4, write: true) else { return -14 }
            let capacity = Int(size < 1024 ? size : 1024)
            guard valid(p, d, capacity, write: true) else { return -14 }
            let value = buffer().advanced(by: 23040); var length = 0
            let result = POSIXVFS.socketOption(files, fd: fd, level: Int32(truncatingIfNeeded: b), option: Int32(truncatingIfNeeded: c), value: value, capacity: capacity, length: &length)
            if result < 0 { return result }
            return VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(value), user: d, count: length) && outputUInt32(p, e, UInt32(length)) ? 0 : -14
        case 210: return POSIXVFS.shutdownSocket(files, fd: fd, how: Int32(truncatingIfNeeded: b))
        case 211, 212: return message(p, sending: number == 211, fd: fd, headerAddress: b, flags: UInt32(truncatingIfNeeded: c))
        case 278:
            if c & ~UInt64(7) != 0 || c & 6 == 6 { return -22 }
            if b > UInt64(Int.max) { return -22 }
            let amount = Int(b < UInt64(ioBytes) ? b : UInt64(ioBytes))
            guard valid(p, a, amount, write: true) else { return -14 }
            let result = Entropy.read(into: buffer(), count: amount)
            return result > 0 && !copyOut(p, a, Int(result)) ? -14 : result
        default: return -38
        }
    }
    private static func message(_ p: UnsafeMutablePointer<UserProcess>, sending: Bool, fd: Int32,
                                headerAddress: UInt64, flags: UInt32) -> Int64 {
        guard let files = p.pointee.context else { return -9 }
        let header = buffer().advanced(by: 19000), vectors = buffer().advanced(by: 18432)
        // The shared 32 KiB scratch keeps control [20000, 22048), up to 253
        // Int32 rights [22272, 23284), and the name [23552, 23662) disjoint.
        let control = buffer().advanced(by: 20000), rights = buffer().advanced(by: 22272).assumingMemoryBound(to: Int32.self)
        let nameBuffer = buffer().advanced(by: 23552).assumingMemoryBound(to: UInt8.self)
        guard sending || valid(p, headerAddress, 56, write: true),
              VirtualMemory.copyIn(root: p.pointee.root, user: headerAddress, kernel: header, count: 56) else { return -14 }
        let name = header.load(as: UInt64.self), nameCount = header.load(fromByteOffset: 8, as: UInt32.self)
        let vectorAddress = header.load(fromByteOffset: 16, as: UInt64.self), vectorCount = header.load(fromByteOffset: 24, as: UInt64.self)
        let controlAddress = header.load(fromByteOffset: 32, as: UInt64.self), controlCount = header.load(fromByteOffset: 40, as: UInt64.self)
        if vectorCount > 16 || controlCount > UInt64(Int.max) { return -90 }
        guard VirtualMemory.copyIn(root: p.pointee.root, user: vectorAddress, kernel: vectors, count: Int(vectorCount) * 16) else { return -14 }
        var total: UInt64 = 0
        for i in 0..<Int(vectorCount) {
            let length = vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self)
            if length > UInt64(Int64.max) - total { return -22 }
            total += length
        }
        if sending && total > UInt64(POSIXVFS.socketCapacity) && POSIXVFS.isSequencedPacket(files, fd: fd) { return -90 }
        let amount = Int(total < UInt64(ioBytes) ? total : UInt64(ioBytes))
        var cursor = 0
        for i in 0..<Int(vectorCount) {
            let address = vectors.load(fromByteOffset: i * 16, as: UInt64.self)
            let length = vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self)
            let used = Int(length < UInt64(amount - cursor) ? length : UInt64(amount - cursor))
            guard valid(p, address, used, write: !sending) else { return -14 }
            if sending && !VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: buffer().advanced(by: cursor), count: used) { return -14 }
            cursor += used
            if cursor == amount { break }
        }
        var rightsCount = 0
        if sending {
            if name != 0 && nameCount != 0 { return -106 }
            if controlCount > 2048 { return -105 }
            if controlCount > 0 {
                guard VirtualMemory.copyIn(root: p.pointee.root, user: controlAddress, kernel: control, count: Int(controlCount)) else { return -14 }
                var offset = 0
                while offset + 16 <= Int(controlCount) {
                    let size = control.load(fromByteOffset: offset, as: UInt64.self)
                    if size < 16 || size > controlCount - UInt64(offset) { return -22 }
                    let level = control.load(fromByteOffset: offset + 8, as: Int32.self)
                    let type = control.load(fromByteOffset: offset + 12, as: Int32.self)
                    if level != 1 || type != 1 { return -22 }
                    if (size - 16) % 4 != 0 { return -22 }
                    let descriptors = Int((size - 16) / 4)
                    if rightsCount + descriptors > POSIXVFS.maximumSCMRights { return -22 }
                    for i in 0..<descriptors { rights[rightsCount + i] = control.load(fromByteOffset: offset + 16 + i * 4, as: Int32.self) }
                    rightsCount += descriptors; offset += (Int(size) + 7) & ~7
                }
            }
            let result = POSIXVFS.sendMessage(files, fd: fd, buffer: UnsafeRawPointer(buffer()), count: amount,
                flags: flags, rights: UnsafePointer(rights), rightsCount: rightsCount)
            if result == -32 && flags & 0x4000 == 0 { _ = Signals.queue(p, signal: 13) }
            return result
        }
        let maximumControlBytes = (16 + POSIXVFS.maximumSCMRights * 4 + 7) & ~7
        let controlCapacity = min(Int(controlCount), maximumControlBytes)
        let nameCapacity = Int(nameCount < 110 ? nameCount : 110)
        guard controlCapacity == 0 || valid(p, controlAddress, controlCapacity, write: true),
              name == 0 || valid(p, name, nameCapacity, write: true) else { return -14 }
        // CMSG_SPACE for an odd FD count includes four trailing padding bytes;
        // they must not advertise an additional slot in the rights vector.
        let rightsCapacity = controlCapacity < 20 ? 0 : min(POSIXVFS.maximumSCMRights, (controlCapacity - 16) / 4)
        var messageFlags: UInt32 = 0
        let result = POSIXVFS.receiveMessage(files, fd: fd, buffer: buffer(), count: amount,
            flags: flags, rights: rights, rightsCapacity: rightsCapacity, rightsCount: &rightsCount, messageFlags: &messageFlags)
        if result < 0 { return result }
        let copied = min(Int(result), amount)
        cursor = 0
        for i in 0..<Int(vectorCount) {
            let address = vectors.load(fromByteOffset: i * 16, as: UInt64.self)
            let length = vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self)
            let remaining = UInt64(copied - cursor)
            let used = Int(length < remaining ? length : remaining)
            if !VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(buffer().advanced(by: cursor)), user: address, count: used) { return -14 }
            cursor += used
            if cursor == copied { break }
        }
        var controlUsed = 0
        if rightsCount > 0 {
            let size = 16 + rightsCount * 4
            controlUsed = (size + 7) & ~7
            if controlUsed > controlCapacity { controlUsed = controlCapacity }
            control.initializeMemory(as: UInt8.self, repeating: 0, count: controlUsed)
            control.storeBytes(of: UInt64(size), as: UInt64.self)
            control.storeBytes(of: Int32(1), toByteOffset: 8, as: Int32.self)
            control.storeBytes(of: Int32(1), toByteOffset: 12, as: Int32.self)
            for i in 0..<rightsCount { control.storeBytes(of: rights[i], toByteOffset: 16 + i * 4, as: Int32.self) }
            if !VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(control), user: controlAddress, count: controlUsed) { return -14 }
        }
        var nameLength = 0
        if name != 0 {
            let named = POSIXVFS.nameSocket(files, fd: fd, peer: true, address: nameBuffer, capacity: nameCapacity, addressLength: &nameLength)
            if named >= 0 && !VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(nameBuffer), user: name, count: nameLength < nameCapacity ? nameLength : nameCapacity) { return -14 }
        }
        header.storeBytes(of: UInt32(nameLength), toByteOffset: 8, as: UInt32.self)
        header.storeBytes(of: UInt64(controlUsed), toByteOffset: 40, as: UInt64.self)
        header.storeBytes(of: messageFlags, toByteOffset: 48, as: UInt32.self)
        return VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(header), user: headerAddress, count: 56) ? result : -14
    }
}
