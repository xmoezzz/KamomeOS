// RTNETLINK describes the actual software-loopback inventory in one network
// domain. Link-up state gates local IPv4 stream delivery; MTU is retained and
// reported configuration. This transport does not implement IP packetization.
private struct RouteMessageWriter {
    var output: UnsafeMutableRawPointer
    var cursor = 0
    var sequence: UInt32
    var port: UInt32
    mutating func begin(type: UInt16, flags: UInt16, bytes: Int) -> Int {
        let start = cursor
        output.advanced(by: start).initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        output.storeBytes(of: UInt32(bytes), toByteOffset: start, as: UInt32.self)
        output.storeBytes(of: type, toByteOffset: start + 4, as: UInt16.self)
        output.storeBytes(of: flags, toByteOffset: start + 6, as: UInt16.self)
        output.storeBytes(of: sequence, toByteOffset: start + 8, as: UInt32.self)
        output.storeBytes(of: port, toByteOffset: start + 12, as: UInt32.self)
        cursor += bytes
        return start
    }
    mutating func attribute(_ type: UInt16, bytes: Int) -> UnsafeMutableRawPointer {
        let length = 4 + bytes, aligned = (length + 3) & ~3
        let start = cursor
        output.advanced(by: start).initializeMemory(as: UInt8.self, repeating: 0, count: aligned)
        output.storeBytes(of: UInt16(length), toByteOffset: start, as: UInt16.self)
        output.storeBytes(of: type, toByteOffset: start + 2, as: UInt16.self)
        cursor += aligned
        return output.advanced(by: start + 4)
    }
    mutating func word(_ type: UInt16, _ value: UInt32) { attribute(type, bytes: 4).storeBytes(of: value, as: UInt32.self) }
    mutating func address(_ type: UInt16, _ value: UInt32) {
        let target = attribute(type, bytes: 4).assumingMemoryBound(to: UInt8.self)
        for i in 0..<4 { target[i] = UInt8(truncatingIfNeeded: value >> UInt32(24 - i * 8)) }
    }
    mutating func text(_ type: UInt16, _ value: StaticString) {
        let target = attribute(type, bytes: value.utf8CodeUnitCount + 1).assumingMemoryBound(to: UInt8.self)
        for i in 0..<value.utf8CodeUnitCount { target[i] = value.utf8Start[i] }
    }
    mutating func finish(_ start: Int) { output.storeBytes(of: UInt32(cursor - start), toByteOffset: start, as: UInt32.self) }
    mutating func done() { _ = begin(type: 3, flags: 2, bytes: 20) }
    mutating func acknowledgement(_ request: UnsafeRawPointer, length: Int, error: Int32, capped: Bool) {
        let payload = capped ? 16 : length
        let start = begin(type: 2, flags: capped ? 0x100 : 0, bytes: (20 + payload + 3) & ~3)
        output.storeBytes(of: UInt32(20 + payload), toByteOffset: start, as: UInt32.self)
        output.storeBytes(of: error, toByteOffset: start + 16, as: Int32.self)
        output.advanced(by: start + 20).copyMemory(from: request, byteCount: payload)
    }
    mutating func link(_ value: NetworkNamespace, multipart: Bool) {
        let start = begin(type: 16, flags: multipart ? 2 : 0, bytes: 32)
        output.storeBytes(of: UInt16(772), toByteOffset: start + 18, as: UInt16.self) // ARPHRD_LOOPBACK
        output.storeBytes(of: Int32(1), toByteOffset: start + 20, as: Int32.self)
        output.storeBytes(of: UInt32(8 | (value.loopbackUp ? 0x10041 : 0)), toByteOffset: start + 24, as: UInt32.self)
        text(3, "lo"); word(4, value.mtu); word(13, 0)
        attribute(16, bytes: 1).storeBytes(of: UInt8(value.loopbackUp ? 0 : 2), as: UInt8.self)
        attribute(17, bytes: 1).storeBytes(of: UInt8(0), as: UInt8.self)
        _ = attribute(1, bytes: 6); _ = attribute(2, bytes: 6)
        text(6, "noqueue"); word(50, 68); word(51, 65536)
        let stats = attribute(23, bytes: 192)
        stats.storeBytes(of: value.receivedPackets, as: UInt64.self)
        stats.storeBytes(of: value.transmittedPackets, toByteOffset: 8, as: UInt64.self)
        stats.storeBytes(of: value.receivedBytes, toByteOffset: 16, as: UInt64.self)
        stats.storeBytes(of: value.transmittedBytes, toByteOffset: 24, as: UInt64.self)
        stats.storeBytes(of: value.droppedPackets, toByteOffset: 56, as: UInt64.self)
        finish(start)
    }
    mutating func ipv4Address(multipart: Bool) {
        let start = begin(type: 20, flags: multipart ? 2 : 0, bytes: 24)
        output.storeBytes(of: UInt8(2), toByteOffset: start + 16, as: UInt8.self)
        output.storeBytes(of: UInt8(8), toByteOffset: start + 17, as: UInt8.self)
        output.storeBytes(of: UInt8(0x80), toByteOffset: start + 18, as: UInt8.self)
        output.storeBytes(of: UInt8(254), toByteOffset: start + 19, as: UInt8.self)
        output.storeBytes(of: UInt32(1), toByteOffset: start + 20, as: UInt32.self)
        address(1, 0x7f000001); address(2, 0x7f000001); text(3, "lo"); word(8, 0x80)
        let lifetime = attribute(6, bytes: 16)
        lifetime.storeBytes(of: UInt32.max, as: UInt32.self)
        lifetime.storeBytes(of: UInt32.max, toByteOffset: 4, as: UInt32.self)
        finish(start)
    }
    mutating func ipv4Route(destination: UInt32, prefix: UInt8, multipart: Bool) {
        let start = begin(type: 24, flags: multipart ? 2 : 0, bytes: 28)
        output.storeBytes(of: UInt8(2), toByteOffset: start + 16, as: UInt8.self)
        output.storeBytes(of: prefix, toByteOffset: start + 17, as: UInt8.self)
        output.storeBytes(of: UInt8(255), toByteOffset: start + 20, as: UInt8.self)
        output.storeBytes(of: UInt8(2), toByteOffset: start + 21, as: UInt8.self)
        output.storeBytes(of: UInt8(254), toByteOffset: start + 22, as: UInt8.self)
        output.storeBytes(of: UInt8(2), toByteOffset: start + 23, as: UInt8.self)
        address(1, destination); word(4, 1); address(7, 0x7f000001); word(15, 255)
        finish(start)
    }
}

enum LoopbackNetlink {
    // Returns one complete packet, possibly containing multiple netlink
    // messages. `network` is a transaction-local copy during send preflight.
    static func reply(request: UnsafeRawPointer, length: Int, port: UInt32, capped: Bool,
                      network: inout NetworkNamespace, output: UnsafeMutableRawPointer) -> Int {
        let type = request.loadUnaligned(fromByteOffset: 4, as: UInt16.self)
        let flags = request.loadUnaligned(fromByteOffset: 6, as: UInt16.self)
        let sequence = request.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        let dump = flags & 0x300 == 0x300
        var writer = RouteMessageWriter(output: output, sequence: sequence, port: port)
        var error: Int32 = 0
        let minimum = (type == 16 || type == 18) ? 32 : (type == 22 ? 24 : 28)
        if type == 1 {
            if flags & 4 != 0 { writer.acknowledgement(request, length: length, error: 0, capped: capped) }
            return writer.cursor
        }
        if (type == 16 || type == 18 || type == 22 || type == 26 || type == 30 || type == 34) && length < minimum { error = -22 }
        if error == 0 && (type == 16 || type == 18) {
            let index = request.loadUnaligned(fromByteOffset: 20, as: Int32.self)
            var matches = index == 0 || index == 1
            var named = false, mtu: UInt32? = nil
            var cursor = 32
            while cursor < length && error == 0 {
                if length - cursor < 4 { error = -22; break }
                let size = Int(request.loadUnaligned(fromByteOffset: cursor, as: UInt16.self))
                let attribute = request.loadUnaligned(fromByteOffset: cursor + 2, as: UInt16.self) & 0x3fff
                if size < 4 || size > length - cursor { error = -22; break }
                let payload = request.advanced(by: cursor + 4)
                if attribute == 3 {
                    named = true
                    let bytes = payload.assumingMemoryBound(to: UInt8.self)
                    matches = matches && size == 7 && bytes[0] == 108 && bytes[1] == 111 && bytes[2] == 0
                } else if attribute == 4 {
                    if size != 8 { error = -22 } else { mtu = payload.loadUnaligned(as: UInt32.self) }
                } else if type == 16 { error = -95 }
                cursor += (size + 3) & ~3
            }
            if error == 0 && !dump && (!matches || (index == 0 && !named)) { error = -19 }
            if error == 0 && type == 16 {
                if !POSIXVFS.callerCredentials().has(12) { error = -1 }
                let change = request.loadUnaligned(fromByteOffset: 28, as: UInt32.self)
                let desired = request.loadUnaligned(fromByteOffset: 24, as: UInt32.self)
                if change & ~UInt32(1) != 0 { error = -95 }
                if let mtu, mtu < 68 || mtu > 65536 { error = -22 }
                if error == 0 {
                    if change & 1 != 0 { network.loopbackUp = desired & 1 != 0; if network.loopbackUp { network.loopbackConfigured = true } }
                    if let mtu { network.mtu = mtu }
                }
            } else if error == 0 {
                if matches { writer.link(network, multipart: dump) }
                if dump { writer.done() }
            }
        } else if error == 0 && type == 22 {
            let family = request.loadUnaligned(fromByteOffset: 16, as: UInt8.self)
            let index = request.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
            if !dump { error = -95 }
            else {
                if network.loopbackConfigured && (family == 0 || family == 2) && (index == 0 || index == 1) { writer.ipv4Address(multipart: true) }
                writer.done()
            }
        } else if error == 0 && type == 26 {
            let family = request.loadUnaligned(fromByteOffset: 16, as: UInt8.self)
            var table = UInt32(request.loadUnaligned(fromByteOffset: 20, as: UInt8.self))
            var destination: UInt32 = 0
            var cursor = 28
            while cursor < length && error == 0 {
                if length - cursor < 4 { error = -22; break }
                let size = Int(request.loadUnaligned(fromByteOffset: cursor, as: UInt16.self))
                let attribute = request.loadUnaligned(fromByteOffset: cursor + 2, as: UInt16.self) & 0x3fff
                if size < 4 || size > length - cursor { error = -22; break }
                if attribute == 1 && family == 2 {
                    if size != 8 { error = -22 }
                    else {
                        let bytes = request.advanced(by: cursor + 4).assumingMemoryBound(to: UInt8.self)
                        for i in 0..<4 { destination = (destination << 8) | UInt32(bytes[i]) }
                    }
                }
                if attribute == 15 {
                    if size != 8 { error = -22 } else { table = request.loadUnaligned(fromByteOffset: cursor + 4, as: UInt32.self) }
                }
                cursor += (size + 3) & ~3
            }
            if error == 0 {
                if dump {
                    if network.loopbackConfigured && (family == 0 || family == 2) && (table == 0 || table == 255) {
                        writer.ipv4Route(destination: 0x7f000000, prefix: 8, multipart: true)
                    }
                    writer.done()
                } else if family == 2 && network.loopbackUp && destination >> 24 == 127 {
                    writer.ipv4Route(destination: destination, prefix: 32, multipart: false)
                } else { error = -101 }
            }
        } else if error == 0 && (type == 30 || type == 34) {
            if dump { writer.done() } else { error = -3 }
        } else if error == 0 { error = type >= 16 && !POSIXVFS.callerCredentials().has(12) ? -1 : -95 }
        if error != 0 || (!dump && flags & 4 != 0) {
            writer.acknowledgement(request, length: length, error: error, capped: capped)
        }
        return writer.cursor
    }
    static func notification(network: NetworkNamespace, output: UnsafeMutableRawPointer) -> Int {
        var writer = RouteMessageWriter(output: output, sequence: 0, port: 0)
        writer.link(network, multipart: false)
        return writer.cursor
    }
}
