extension Syscalls {
    private static func netlinkWord(_ p: UnsafeMutablePointer<UserProcess>, _ address: UInt64) -> UInt32? {
        var value: UInt32 = 0
        let okay = withUnsafeMutableBytes(of: &value) {
            VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: $0.baseAddress!, count: 4)
        }
        return okay ? value : nil
    }
    private static func netlinkOutput(_ p: UnsafeMutablePointer<UserProcess>, _ address: UInt64, _ word: UInt32) -> Bool {
        var value = word
        return withUnsafeBytes(of: &value) {
            VirtualMemory.copyOut(root: p.pointee.root, kernel: $0.baseAddress!, user: address, count: 4)
        }
    }
    static func netlinkOperation(_ p: UnsafeMutablePointer<UserProcess>, node: Int, number: UInt64,
                                a: UInt64, b: UInt64, c: UInt64, d: UInt64, e: UInt64, f: UInt64) -> Int64 {
        defer { POSIXVFS.refreshEvents() }
        let address = buffer().advanced(by: 22528)
        switch number {
        case 200, 203:
            if c < 12 || c > 110 { return -22 }
            guard VirtualMemory.copyIn(root: p.pointee.root, user: b, kernel: address, count: Int(c)) else { return -14 }
            return number == 200 ? RouteNetlink.bind(node, address: UnsafeRawPointer(address), count: Int(c)) :
                RouteNetlink.connect(node, address: UnsafeRawPointer(address), count: Int(c))
        case 204, 205:
            guard let capacity = netlinkWord(p, c), valid(p, c, 4, write: true),
                  valid(p, b, Int(min(capacity, 12)), write: true) else { return -14 }
            let length = RouteNetlink.name(node, peer: number == 205, buffer: address, capacity: Int(min(capacity, 12)))
            guard VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(address), user: b, count: Int(min(capacity, 12))),
                  netlinkOutput(p, c, UInt32(length)) else { return -14 }
            return 0
        case 206:
            if c > UInt64(ioBytes) { return -90 }
            if e != 0 {
                if f < 12 || f > 110 { return -22 }
                guard VirtualMemory.copyIn(root: p.pointee.root, user: e, kernel: address, count: Int(f)) else { return -14 }
                let checked = RouteNetlink.destination(UnsafeRawPointer(address), count: Int(f))
                if checked < 0 { return checked }
            }
            guard VirtualMemory.copyIn(root: p.pointee.root, user: b, kernel: buffer(), count: Int(c)) else { return -14 }
            return RouteNetlink.send(node, buffer: UnsafeRawPointer(buffer()), count: Int(c), flags: UInt32(truncatingIfNeeded: d))
        case 207:
            let capacity = Int(min(c, UInt64(ioBytes)))
            guard valid(p, b, capacity, write: true) else { return -14 }
            var nameCapacity = 0
            if e != 0 {
                guard let size = netlinkWord(p, f), valid(p, f, 4, write: true) else { return -14 }
                nameCapacity = Int(min(size, 12))
                if !valid(p, e, nameCapacity, write: true) { return -14 }
            }
            var flags: UInt32 = 0
            let result = RouteNetlink.receive(node, buffer: buffer(), count: capacity,
                flags: UInt32(truncatingIfNeeded: d), returnedFlags: &flags)
            if result < 0 { return result }
            if !copyOut(p, b, min(capacity, Int(result))) { return -14 }
            if e != 0 {
                _ = RouteNetlink.name(node, peer: true, buffer: address, capacity: nameCapacity)
                if !VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(address), user: e, count: nameCapacity) || !netlinkOutput(p, f, 12) { return -14 }
            }
            return result
        case 208:
            if e > 1024 { return -22 }
            guard VirtualMemory.copyIn(root: p.pointee.root, user: d, kernel: address, count: Int(e)) else { return -14 }
            return RouteNetlink.setOption(node, level: Int32(truncatingIfNeeded: b), option: Int32(truncatingIfNeeded: c), buffer: UnsafeRawPointer(address), count: Int(e))
        case 209:
            guard let size = netlinkWord(p, e), valid(p, e, 4, write: true) else { return -14 }
            let capacity = Int(min(size, 1024))
            guard valid(p, d, capacity, write: true) else { return -14 }
            var length = 0
            let result = RouteNetlink.option(node, level: Int32(truncatingIfNeeded: b), option: Int32(truncatingIfNeeded: c), buffer: address, capacity: capacity, length: &length)
            if result < 0 { return result }
            return VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(address), user: d, count: length) && netlinkOutput(p, e, UInt32(length)) ? 0 : -14
        case 211, 212:
            return netlinkMessage(p, node: node, headerAddress: b, sending: number == 211, flags: UInt32(truncatingIfNeeded: c))
        default: return -95
        }
    }

    private static func netlinkMessage(_ p: UnsafeMutablePointer<UserProcess>, node: Int, headerAddress: UInt64, sending: Bool, flags: UInt32) -> Int64 {
        let header = buffer().advanced(by: 18000), vectors = buffer().advanced(by: 18432), address = buffer().advanced(by: 22528)
        guard VirtualMemory.copyIn(root: p.pointee.root, user: headerAddress, kernel: header, count: 56),
              sending || valid(p, headerAddress, 56, write: true) else { return -14 }
        let name = header.load(as: UInt64.self), nameLength = header.load(fromByteOffset: 8, as: UInt32.self)
        let iov = header.load(fromByteOffset: 16, as: UInt64.self), iovCount = header.load(fromByteOffset: 24, as: UInt64.self)
        let controlLength = header.load(fromByteOffset: 40, as: UInt64.self)
        if iovCount > 128 { return -90 }
        if sending && controlLength != 0 { return -95 }
        guard VirtualMemory.copyIn(root: p.pointee.root, user: iov, kernel: vectors, count: Int(iovCount) * 16) else { return -14 }
        var capacity = 0
        for i in 0..<Int(iovCount) {
            let count = vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self)
            if sending && count > UInt64(ioBytes - capacity) { return -90 }
            capacity += Int(min(count, UInt64(ioBytes - capacity)))
        }
        var cursor = 0
        for i in 0..<Int(iovCount) {
            let target = vectors.load(fromByteOffset: i * 16, as: UInt64.self)
            let amount = Int(min(vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self), UInt64(capacity - cursor)))
            if !valid(p, target, amount, write: !sending) { return -14 }
            if sending && !VirtualMemory.copyIn(root: p.pointee.root, user: target, kernel: buffer().advanced(by: cursor), count: amount) { return -14 }
            cursor += amount
        }
        if name != 0 {
            if sending {
                if nameLength < 12 || nameLength > 110 { return -22 }
                guard VirtualMemory.copyIn(root: p.pointee.root, user: name, kernel: address, count: Int(nameLength)) else { return -14 }
                let result = RouteNetlink.destination(UnsafeRawPointer(address), count: Int(nameLength))
                if result < 0 { return result }
            } else if !valid(p, name, Int(min(nameLength, 12)), write: true) { return -14 }
        }
        if sending { return RouteNetlink.send(node, buffer: UnsafeRawPointer(buffer()), count: capacity, flags: flags) }
        var outputFlags: UInt32 = 0
        let result = RouteNetlink.receive(node, buffer: buffer(), count: capacity, flags: flags, returnedFlags: &outputFlags)
        if result < 0 { return result }
        let copied = min(capacity, Int(result)); cursor = 0
        for i in 0..<Int(iovCount) {
            let target = vectors.load(fromByteOffset: i * 16, as: UInt64.self)
            let amount = Int(min(vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self), UInt64(copied - cursor)))
            if !VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(buffer().advanced(by: cursor)), user: target, count: amount) { return -14 }
            cursor += amount
        }
        if name != 0 {
            _ = RouteNetlink.name(node, peer: true, buffer: address, capacity: Int(min(nameLength, 12)))
            if !VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(address), user: name, count: Int(min(nameLength, 12))) { return -14 }
            header.storeBytes(of: UInt32(12), toByteOffset: 8, as: UInt32.self)
        }
        header.storeBytes(of: UInt64(0), toByteOffset: 40, as: UInt64.self)
        header.storeBytes(of: outputFlags, toByteOffset: 48, as: UInt32.self)
        return VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(header), user: headerAddress, count: 56) ? result : -14
    }
}
