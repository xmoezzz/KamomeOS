// Virtio 1.2 input queues. Capabilities and identity come from the device's
// configuration space. Each evdev open description has its own sequence cursor;
// dup/fork share that cursor, while separate opens receive independent events.
private struct VirtioInputEvent {
    var monotonic: UInt64 = 0
    var realtime: UInt64 = 0
    var type: UInt16 = 0
    var code: UInt16 = 0
    var value: Int32 = 0
    var exclusive: Int32 = -1
    var generation: UInt64 = 0
}

private struct VirtioInputDevice {
    var base: UInt64 = 0
    var area: UnsafeMutableRawPointer? = nil
    var metadata: UnsafeMutableRawPointer? = nil
    var events: UnsafeMutablePointer<VirtioInputEvent>? = nil
    var available: UInt16 = 0
    var consumed: UInt16 = 0
    var statusAvailable: UInt16 = 0
    var statusConsumed: UInt16 = 0
    var statusFree: UInt8 = 255
    var sequence: UInt64 = 0
    var nameLength = 0
    var serialLength = 0
    var grab: Int32 = -1
    var grabGeneration: UInt64 = 0
    var failed = false
}

enum VirtioInput {
    static let maximumDevices = 4
    static let ringSize = 256
    private static let queueSize = 64
    private static let statusSize = 8
    private static var devices: UnsafeMutablePointer<VirtioInputDevice>? = nil
    private(set) static var count = 0
    private static let capabilities = 512
    private static let absolute = 4608 // 64 Linux input_absinfo records, 24 bytes each.
    private static let keys = 6144
    private static let leds = 6272
    private static let switches = 6288

    private static func address(_ d: UnsafeMutablePointer<VirtioInputDevice>, _ offset: Int) -> UInt64 {
        UInt64(UInt(bitPattern: d.pointee.area!)) + UInt64(offset)
    }
    private static func reg(_ d: UnsafeMutablePointer<VirtioInputDevice>, _ offset: UInt64, _ value: UInt32) {
        mmio_write32(d.pointee.base + offset, value)
    }
    private static func pointer(_ d: UnsafeMutablePointer<VirtioInputDevice>, _ offset: UInt64, _ value: UInt64) {
        reg(d, offset, UInt32(truncatingIfNeeded: value)); reg(d, offset + 4, UInt32(truncatingIfNeeded: value >> 32))
    }
    private static func configuration(_ d: UnsafeMutablePointer<VirtioInputDevice>, select: UInt8,
                                      subselect: UInt8, into buffer: UnsafeMutableRawPointer, capacity: Int = 128) -> Int {
        reg(d, 0x100, UInt32(select) | (UInt32(subselect) << 8))
        arch_dma_barrier()
        let length = min(capacity, min(128, Int((mmio_read32(d.pointee.base + 0x100) >> 16) & 255)))
        for i in stride(from: 0, to: length, by: 4) {
            let word = mmio_read32(d.pointee.base + 0x108 + UInt64(i))
            for b in 0..<min(4, length - i) { buffer.storeBytes(of: UInt8(truncatingIfNeeded: word >> UInt32(b * 8)), toByteOffset: i + b, as: UInt8.self) }
        }
        return length
    }
    private static func has(_ d: UnsafeMutablePointer<VirtioInputDevice>, type: Int, code: Int) -> Bool {
        if type < 0 || type >= 32 || code < 0 || code >= 1024 { return false }
        let byte = d.pointee.metadata!.load(fromByteOffset: capabilities + type * 128 + code / 8, as: UInt8.self)
        return byte & (UInt8(1) << UInt8(code & 7)) != 0
    }
    private static func bit(_ d: UnsafeMutablePointer<VirtioInputDevice>, offset: Int, code: Int, value: Bool) {
        let pointer = d.pointee.metadata!.advanced(by: offset + code / 8).assumingMemoryBound(to: UInt8.self)
        let mask = UInt8(1) << UInt8(code & 7)
        if value { pointer.pointee |= mask } else { pointer.pointee &= ~mask }
    }
    private static func order(_ d: UnsafeMutablePointer<VirtioInputDevice>) -> Int {
        if d.pointee.failed || d.pointee.metadata == nil { return 3 }
        if has(d, type: 1, code: 30) && has(d, type: 1, code: 44) { return 0 } // KEY_A, KEY_Z
        if has(d, type: 2, code: 0) && has(d, type: 2, code: 1) && has(d, type: 1, code: 272) { return 1 }
        return 2
    }
    private static func setup(_ d: UnsafeMutablePointer<VirtioInputDevice>) -> Bool {
        reg(d, 0x70, 0); reg(d, 0x70, 1); reg(d, 0x70, 3); reg(d, 0x14, 1)
        if mmio_read32(d.pointee.base + 0x10) & 1 == 0 { return false }
        reg(d, 0x24, 0); reg(d, 0x20, 0); reg(d, 0x24, 1); reg(d, 0x20, 1); reg(d, 0x70, 11)
        if mmio_read32(d.pointee.base + 0x70) & 8 == 0 { return false }
        guard let area = Heap.allocate(byteCount: 32768, alignment: 4096) else { return false }
        d.pointee.area = area; area.initializeMemory(as: UInt8.self, repeating: 0, count: 32768)
        guard let metadata = Heap.allocate(byteCount: 8192) else { return false }
        d.pointee.metadata = metadata; metadata.initializeMemory(as: UInt8.self, repeating: 0, count: 8192)
        guard let events = Heap.allocate(byteCount: ringSize * MemoryLayout<VirtioInputEvent>.stride) else { return false }
        d.pointee.events = events.bindMemory(to: VirtioInputEvent.self, capacity: ringSize)
        d.pointee.events!.initialize(repeating: VirtioInputEvent(), count: ringSize)
        d.pointee.nameLength = configuration(d, select: 1, subselect: 0, into: metadata)
        d.pointee.serialLength = configuration(d, select: 2, subselect: 0, into: metadata.advanced(by: 128))
        _ = configuration(d, select: 3, subselect: 0, into: metadata.advanced(by: 256), capacity: 8)
        _ = configuration(d, select: 0x10, subselect: 0, into: metadata.advanced(by: 264))
        // Virtio EV_BITS(subsel) describes codes of that event type; evdev's
        // EVIOCGBIT(0) instead asks for the set of event types themselves.
        bit(d, offset: capabilities, code: 0, value: true)
        for type in 1..<32 {
            let length = configuration(d, select: 0x11, subselect: UInt8(type), into: metadata.advanced(by: capabilities + type * 128))
            if length > 0 { bit(d, offset: capabilities, code: type, value: true) }
        }
        for code in 0..<64 where has(d, type: 3, code: code) {
            _ = configuration(d, select: 0x12, subselect: UInt8(code), into: metadata.advanced(by: absolute + code * 24 + 4), capacity: 20)
        }
        for queue in 0..<2 {
            let offset = queue * 16384, size = queue == 0 ? queueSize : statusSize
            reg(d, 0x30, UInt32(queue))
            if mmio_read32(d.pointee.base + 0x34) < UInt32(size) { return false }
            reg(d, 0x38, UInt32(size))
            pointer(d, 0x80, address(d, offset)); pointer(d, 0x90, address(d, offset + 4096)); pointer(d, 0xa0, address(d, offset + 8192))
            area.storeBytes(of: UInt16(1), toByteOffset: offset + 4096, as: UInt16.self)
            reg(d, 0x44, 1)
        }
        for i in 0..<queueSize {
            area.storeBytes(of: address(d, 12288 + i * 8), toByteOffset: i * 16, as: UInt64.self)
            area.storeBytes(of: UInt32(8), toByteOffset: i * 16 + 8, as: UInt32.self)
            area.storeBytes(of: UInt16(2), toByteOffset: i * 16 + 12, as: UInt16.self)
            area.storeBytes(of: UInt16(i), toByteOffset: 4100 + i * 2, as: UInt16.self)
        }
        d.pointee.available = UInt16(queueSize)
        arch_dma_barrier(); area.storeBytes(of: UInt16(queueSize), toByteOffset: 4098, as: UInt16.self)
        reg(d, 0x70, 15); arch_dma_barrier(); reg(d, 0x50, 0)
        return true
    }
    static func initialize() {
        if devices != nil { return }
        for index in 0..<32 where count < maximumDevices {
            let base = UInt64(0x0a000000) + UInt64(index) * 0x200
            if mmio_read32(base) != 0x74726976 || mmio_read32(base + 4) != 2 || mmio_read32(base + 8) != 18 { continue }
            if devices == nil {
                guard let storage = Heap.allocate(byteCount: maximumDevices * MemoryLayout<VirtioInputDevice>.stride) else { return }
                devices = storage.bindMemory(to: VirtioInputDevice.self, capacity: maximumDevices)
                devices!.initialize(repeating: VirtioInputDevice(), count: maximumDevices)
            }
            let d = devices!.advanced(by: count)
            d.pointee.base = base
            if setup(d) { count += 1; continue }
            reg(d, 0x70, 0); arch_dma_barrier()
            if mmio_read32(base + 0x70) != 0 { d.pointee.failed = true; count += 1; continue }
            if let events = d.pointee.events { Heap.deallocate(UnsafeMutableRawPointer(events)) }
            if let metadata = d.pointee.metadata { Heap.deallocate(metadata) }
            if let area = d.pointee.area { Heap.deallocate(area) }
            d.pointee = VirtioInputDevice()
        }
        // QEMU assigns MMIO slots in reverse command-line order. Publish a
        // keyboard followed by a relative mouse by their real capabilities,
        // so the explicit Qt evdev paths do not depend on bus enumeration.
        if let devices, count > 1 {
            for i in 1..<count {
                var j = i
                while j > 0 && order(devices.advanced(by: j)) < order(devices.advanced(by: j - 1)) {
                    let previous = devices[j - 1]
                    devices[j - 1] = devices[j]; devices[j] = previous
                    j -= 1
                }
            }
        }
    }
    static func available(_ index: Int) -> Bool {
        index >= 0 && index < count && devices![index].area != nil && !devices![index].failed
    }
    private static func append(_ d: UnsafeMutablePointer<VirtioInputDevice>, type: UInt16, code: UInt16, value: Int32) {
        if type == 1 && code < 768 { bit(d, offset: keys, code: Int(code), value: value != 0) }
        if type == 5 && code < 128 { bit(d, offset: switches, code: Int(code), value: value != 0) }
        if type == 3 && code < 64 { d.pointee.metadata!.storeBytes(of: value, toByteOffset: absolute + Int(code) * 24, as: Int32.self) }
        let event = VirtioInputEvent(monotonic: Clock.milliseconds() * 1000,
            realtime: Clock.realtimeMilliseconds() * 1000, type: type, code: code, value: value,
            exclusive: d.pointee.grab, generation: d.pointee.grabGeneration)
        d.pointee.events![Int(d.pointee.sequence % UInt64(ringSize))] = event
        d.pointee.sequence &+= 1
    }
    static func service() {
        guard let devices else { return }
        for index in 0..<count {
            let d = devices.advanced(by: index)
            if d.pointee.failed { continue }
            let area = d.pointee.area!
            let used = UInt16(truncatingIfNeeded: mmio_read32(address(d, 8192)) >> 16)
            if used &- d.pointee.consumed > UInt16(queueSize) { d.pointee.failed = true; continue }
            arch_dma_barrier()
            var recycled = false
            while d.pointee.consumed != used {
                let slot = 8196 + Int(d.pointee.consumed % UInt16(queueSize)) * 8
                let id = area.load(fromByteOffset: slot, as: UInt32.self)
                let length = area.load(fromByteOffset: slot + 4, as: UInt32.self)
                if id >= UInt32(queueSize) || length != 8 { d.pointee.failed = true; break }
                let event = area.advanced(by: 12288 + Int(id) * 8)
                append(d, type: event.load(as: UInt16.self), code: event.load(fromByteOffset: 2, as: UInt16.self),
                    value: event.load(fromByteOffset: 4, as: Int32.self))
                area.storeBytes(of: UInt16(id), toByteOffset: 4100 + Int(d.pointee.available % UInt16(queueSize)) * 2, as: UInt16.self)
                d.pointee.available &+= 1; d.pointee.consumed &+= 1; recycled = true
            }
            if recycled && !d.pointee.failed {
                arch_dma_barrier(); area.storeBytes(of: d.pointee.available, toByteOffset: 4098, as: UInt16.self)
                arch_dma_barrier(); reg(d, 0x50, 0)
            }
            let statusUsed = UInt16(truncatingIfNeeded: mmio_read32(address(d, 24576)) >> 16)
            if statusUsed &- d.pointee.statusConsumed > d.pointee.statusAvailable &- d.pointee.statusConsumed {
                d.pointee.failed = true; continue
            }
            arch_dma_barrier()
            while d.pointee.statusConsumed != statusUsed {
                let slot = 24580 + Int(d.pointee.statusConsumed % UInt16(statusSize)) * 8
                let id = area.load(fromByteOffset: slot, as: UInt32.self)
                if id >= UInt32(statusSize) || d.pointee.statusFree & (UInt8(1) << UInt8(id)) != 0 { d.pointee.failed = true; break }
                d.pointee.statusFree |= UInt8(1) << UInt8(id)
                d.pointee.statusConsumed &+= 1
            }
            let interrupts = mmio_read32(d.pointee.base + 0x60) & 3
            if interrupts != 0 { reg(d, 0x64, interrupts) }
        }
    }
    static func opened(_ index: Int, open: Int) {
        if available(index) { POSIXVFS.descriptions![open].offset = Int64(devices![index].sequence) }
    }
    static func closed(_ index: Int, open: Int) {
        guard index >= 0, index < count else { return }
        let d = devices!.advanced(by: index)
        if d.pointee.grab == Int32(open) && d.pointee.grabGeneration == POSIXVFS.descriptions![open].generation {
            d.pointee.grab = -1; d.pointee.grabGeneration = 0
        }
    }
    private static func owns(_ event: VirtioInputEvent, open: Int) -> Bool {
        event.exclusive < 0 || (event.exclusive == Int32(open) && event.generation == POSIXVFS.descriptions![open].generation)
    }
    private static func emit(_ event: VirtioInputEvent, open: Int, into buffer: UnsafeMutableRawPointer) {
        let clock = POSIXVFS.descriptions![open].deviceClock
        let time = clock == 0 ? event.realtime : event.monotonic
        buffer.storeBytes(of: Int64(time / 1_000_000), as: Int64.self)
        buffer.storeBytes(of: Int64(time % 1_000_000), toByteOffset: 8, as: Int64.self)
        buffer.storeBytes(of: event.type, toByteOffset: 16, as: UInt16.self)
        buffer.storeBytes(of: event.code, toByteOffset: 18, as: UInt16.self)
        buffer.storeBytes(of: event.value, toByteOffset: 20, as: Int32.self)
    }
    static func read(_ index: Int, open: Int, buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        if !available(index) { return -19 }
        if count < 24 { return -22 }
        service()
        let d = devices!.advanced(by: index), last = d.pointee.sequence
        let oldest = last > UInt64(ringSize) ? last - UInt64(ringSize) : 0
        var cursor = POSIXVFS.descriptions![open].offset
        var copied = 0
        if cursor >= 0 && UInt64(cursor) < oldest {
            emit(VirtioInputEvent(monotonic: Clock.milliseconds() * 1000, realtime: Clock.realtimeMilliseconds() * 1000,
                type: 0, code: 3), open: open, into: buffer) // SYN_DROPPED
            copied = 24; cursor = -Int64(last) - 1
        }
        if cursor < 0 && count - copied >= 24 {
            emit(VirtioInputEvent(monotonic: Clock.milliseconds() * 1000, realtime: Clock.realtimeMilliseconds() * 1000),
                open: open, into: buffer.advanced(by: copied)) // SYN_REPORT; caller re-queries current state.
            copied += 24; cursor = -cursor - 1
        }
        while cursor >= 0 && UInt64(cursor) < last && count - copied >= 24 {
            let event = d.pointee.events![Int(UInt64(cursor) % UInt64(ringSize))]
            cursor += 1
            if !owns(event, open: open) { continue }
            emit(event, open: open, into: buffer.advanced(by: copied)); copied += 24
        }
        POSIXVFS.descriptions![open].offset = cursor
        return copied == 0 ? -11 : Int64(copied)
    }
    static func poll(_ index: Int, open: Int) -> UInt32 {
        if !available(index) { return 0x18 }
        let d = devices!.advanced(by: index), cursor = POSIXVFS.descriptions![open].offset
        let last = d.pointee.sequence, oldest = last > UInt64(ringSize) ? last - UInt64(ringSize) : 0
        var result: UInt32 = 0
        if cursor < 0 || UInt64(cursor) < oldest { result |= 1 }
        else {
            var at = UInt64(cursor)
            while at < last {
                if owns(d.pointee.events![Int(at % UInt64(ringSize))], open: open) { result |= 1; break }
                at += 1
            }
        }
        if d.pointee.statusFree != 0 { result |= 4 }
        return result
    }
    static func write(_ index: Int, buffer: UnsafeRawPointer, count: Int) -> Int64 {
        if !available(index) { return -19 }
        if count % 24 != 0 { return -22 }
        service()
        let d = devices!.advanced(by: index), area = d.pointee.area!
        for i in 0..<(count / 24) {
            let event = buffer.advanced(by: i * 24), type = event.loadUnaligned(fromByteOffset: 16, as: UInt16.self)
            let code = event.loadUnaligned(fromByteOffset: 18, as: UInt16.self), value = event.loadUnaligned(fromByteOffset: 20, as: Int32.self)
            if type == 0 && code == 0 { continue }
            if type != 17 || code >= 128 || !has(d, type: 17, code: Int(code)) || (value != 0 && value != 1) { return -22 }
        }
        var copied = 0
        while count - copied >= 24 && d.pointee.statusFree != 0 {
            var id = 0
            while d.pointee.statusFree & (UInt8(1) << UInt8(id)) == 0 { id += 1 }
            d.pointee.statusFree &= ~(UInt8(1) << UInt8(id))
            let source = buffer.advanced(by: copied)
            let type = source.loadUnaligned(fromByteOffset: 16, as: UInt16.self), code = source.loadUnaligned(fromByteOffset: 18, as: UInt16.self)
            let value = source.loadUnaligned(fromByteOffset: 20, as: Int32.self)
            area.storeBytes(of: type, toByteOffset: 28672 + id * 8, as: UInt16.self)
            area.storeBytes(of: code, toByteOffset: 28674 + id * 8, as: UInt16.self)
            area.storeBytes(of: value, toByteOffset: 28676 + id * 8, as: Int32.self)
            area.storeBytes(of: address(d, 28672 + id * 8), toByteOffset: 16384 + id * 16, as: UInt64.self)
            area.storeBytes(of: UInt32(8), toByteOffset: 16392 + id * 16, as: UInt32.self)
            area.storeBytes(of: UInt16(id), toByteOffset: 20484 + Int(d.pointee.statusAvailable % UInt16(statusSize)) * 2, as: UInt16.self)
            if type == 17 { bit(d, offset: leds, code: Int(code), value: value != 0) }
            d.pointee.statusAvailable &+= 1; copied += 24
        }
        if copied > 0 {
            arch_dma_barrier(); area.storeBytes(of: d.pointee.statusAvailable, toByteOffset: 20482, as: UInt16.self)
            arch_dma_barrier(); reg(d, 0x50, 1)
        }
        return copied == 0 ? -11 : Int64(copied)
    }
    static func ioctl(_ index: Int, open: Int, request: UInt64, argument: UInt64, buffer: UnsafeMutableRawPointer) -> Int64 {
        if !available(index) { return -19 }
        service()
        let d = devices!.advanced(by: index), metadata = d.pointee.metadata!
        let nr = Int(request & 255), size = Int((request >> 16) & 0x3fff)
        if request == 0x40044590 { // EVIOCGRAB takes an immediate integer.
            let own = d.pointee.grab == Int32(open) && d.pointee.grabGeneration == POSIXVFS.descriptions![open].generation
            if argument != 0 {
                if d.pointee.grab >= 0 { return -16 }
                d.pointee.grab = Int32(open); d.pointee.grabGeneration = POSIXVFS.descriptions![open].generation
            } else {
                if !own { return -22 }
                d.pointee.grab = -1; d.pointee.grabGeneration = 0
            }
            return 0
        }
        if request == 0x400445a0 {
            let clock = buffer.loadUnaligned(as: Int32.self)
            if clock != 0 && clock != 1 && clock != 7 { return -22 }
            POSIXVFS.descriptions![open].deviceClock = clock; return 0
        }
        if request >> 30 != 2 || (request >> 8) & 255 != 0x45 || size > 4096 { return -25 }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        if nr == 1 && size == 4 { buffer.storeBytes(of: UInt32(0x010001), as: UInt32.self); return 0 }
        if nr == 2 && size == 8 { buffer.copyMemory(from: UnsafeRawPointer(metadata.advanced(by: 256)), byteCount: 8); return 0 }
        if nr == 6 || nr == 8 {
            let length = nr == 6 ? d.pointee.nameLength : d.pointee.serialLength
            if length == 0 { return -2 }
            let from = metadata.advanced(by: nr == 6 ? 0 : 128).assumingMemoryBound(to: UInt8.self)
            var textLength = 0
            while textLength < length && from[textLength] != 0 { textLength += 1 }
            let copied = min(size, textLength + 1)
            for i in 0..<min(copied, textLength) { buffer.storeBytes(of: from[i], toByteOffset: i, as: UInt8.self) }
            return Int64(copied)
        }
        if nr == 7 {
            let name: StaticString = "virtio-mmio/input"
            let copied = min(size, name.utf8CodeUnitCount + 1)
            for i in 0..<min(copied, name.utf8CodeUnitCount) { buffer.storeBytes(of: name.utf8Start[i], toByteOffset: i, as: UInt8.self) }
            return Int64(copied)
        }
        let offset: Int, maximum: Int
        if nr == 9 { offset = 264; maximum = 4 }
        else if nr == 0x18 { offset = keys; maximum = 96 }
        else if nr == 0x19 { offset = leds; maximum = 2 }
        else if nr == 0x1b { offset = switches; maximum = 2 }
        else if nr >= 0x20 && nr < 0x40 {
            let type = nr - 0x20
            offset = capabilities + type * 128
            maximum = type == 0 ? 4 : (type == 1 ? 96 : (type == 3 ? 8 : (type == 2 || type == 17 || type == 5 ? 2 : 128)))
        } else if nr >= 0x40 && nr < 0x80 && size == 24 {
            if !has(d, type: 3, code: nr - 0x40) { return -22 }
            buffer.copyMemory(from: UnsafeRawPointer(metadata.advanced(by: absolute + (nr - 0x40) * 24)), byteCount: 24)
            return 0
        } else { return -25 }
        let copied = min(size, maximum)
        buffer.copyMemory(from: UnsafeRawPointer(metadata.advanced(by: offset)), byteCount: copied)
        return Int64(copied)
    }
}
