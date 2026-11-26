// Kamome: a bounded, reusable heap. No hosted allocator or Swift collections.
// Single-core IRQ guards serialize heap access, including timer-preempted callers.
// Nested guards restore the previous mask. No operation may yield while guarded.
private struct HeapBlock {
    var span: UInt64
    var state: UInt64
    var requested: UInt64
    var alignment: UInt64
}

enum Heap {
    private static var lower: UInt64 = 0
    private static var upper: UInt64 = 0
    private static let freeTag: UInt64 = 0x46524545424C4F43
    private static let usedTag: UInt64 = 0x55534544424C4F43
    private static let headerSize: UInt64 = 32

    static func initialize() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if lower != 0 { return }
        lower = arch_heap_start()
        upper = arch_heap_end()
        block(lower).initialize(to: HeapBlock(span: upper - lower,
            state: freeTag, requested: 0, alignment: 16))
    }

    private static func block(_ address: UInt64) -> UnsafeMutablePointer<HeapBlock> {
        UnsafeMutablePointer<HeapBlock>(bitPattern: UInt(address))!
    }

    private static func alignUp(_ value: UInt64, _ alignment: UInt64) -> UInt64 {
        (value + alignment - 1) & ~(alignment - 1)
    }

    static func allocate(byteCount: Int, alignment: Int = 16) -> UnsafeMutableRawPointer? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        initialize()
        guard byteCount >= 0, alignment > 0,
              alignment & (alignment - 1) == 0, alignment <= 65536 else { return nil }
        let count = UInt64(byteCount == 0 ? 1 : byteCount)
        let align = UInt64(alignment < 16 ? 16 : alignment)
        // This bound also makes every address/size addition below non-overflowing.
        guard count <= upper - lower else { return nil }
        var address = lower
        while address < upper {
            let h = block(address)
            validate(h, at: address)
            if h.pointee.state == freeTag {
                let payload = alignUp(address + headerSize + 8, align)
                let needed = alignUp(payload + count - address, 16)
                if needed <= h.pointee.span {
                    let remainder = h.pointee.span - needed
                    if remainder >= 64 {
                        block(address + needed).initialize(to: HeapBlock(
                            span: remainder, state: freeTag, requested: 0, alignment: 16))
                        h.pointee.span = needed
                    }
                    h.pointee.state = usedTag
                    h.pointee.requested = count
                    h.pointee.alignment = align
                    // Recover the owning block even for alignments larger than 16.
                    UnsafeMutablePointer<UInt64>(bitPattern: UInt(payload - 8))!.pointee = address
                    return UnsafeMutableRawPointer(bitPattern: UInt(payload))!
                }
            }
            address += h.pointee.span
        }
        MemoryPressure.allocationFailed(allocator: 1, requested: count, available: freeBytes())
        return nil
    }

    static func deallocate(_ pointer: UnsafeMutableRawPointer) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let payload = UInt64(UInt(bitPattern: pointer))
        guard lower != 0, payload >= lower + headerSize + 8,
              payload < upper, payload & 15 == 0 else { panic("invalid heap pointer") }
        let address = UnsafePointer<UInt64>(bitPattern: UInt(payload - 8))!.pointee
        guard address >= lower, address <= upper - headerSize,
              address & 15 == 0 else { panic("invalid heap owner") }
        let h = block(address)
        validate(h, at: address)
        guard h.pointee.state == usedTag,
              payload == alignUp(address + headerSize + 8, h.pointee.alignment)
              else { panic("double free or corrupt heap pointer") }
        h.pointee.state = freeTag
        h.pointee.requested = 0
        // Merge right, then merge left. Headers describe physically adjacent blocks.
        let next = address + h.pointee.span
        if next < upper {
            let n = block(next)
            validate(n, at: next)
            if n.pointee.state == freeTag { h.pointee.span += n.pointee.span }
        }
        var previous = lower
        while previous < address {
            let p = block(previous)
            validate(p, at: previous)
            let end = previous + p.pointee.span
            if end == address {
                if p.pointee.state == freeTag { p.pointee.span += h.pointee.span }
                return
            }
            guard end < address else { panic("heap block chain corrupted") }
            previous = end
        }
    }

    private static func validate(_ h: UnsafeMutablePointer<HeapBlock>, at address: UInt64) {
        let span = h.pointee.span
        guard span >= 32, span & 15 == 0, span <= upper - address,
              h.pointee.state == freeTag || h.pointee.state == usedTag
              else { panic("heap metadata corrupted") }
    }

    static func freeBytes() -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        var result: UInt64 = 0
        var address = lower
        while address < upper {
            let h = block(address)
            validate(h, at: address)
            if h.pointee.state == freeTag { result += h.pointee.span }
            address += h.pointee.span
        }
        return result
    }

    static func report() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let free = freeBytes()
        var count: UInt64 = 0
        var requested: UInt64 = 0
        var address = lower
        while address < upper {
            let h = block(address)
            validate(h, at: address)
            count += 1
            requested += h.pointee.requested
            address += h.pointee.span
        }
        Console.write("heap: used="); Console.decimal(upper - lower - free)
        Console.write(" free="); Console.decimal(free)
        Console.write(" total="); Console.decimal(upper - lower)
        Console.write(" blocks="); Console.decimal(count)
        Console.write(" requested="); Console.decimal(requested); Console.put(10)
        Console.decimal((upper - lower) / (1024 * 1024)); Console.line(" MiB reserved heap; used includes allocation headers/padding.")
    }

    private static func blockCount() -> UInt64 {
        var count: UInt64 = 0
        var address = lower
        while address < upper {
            let h = block(address)
            validate(h, at: address)
            count += 1
            address += h.pointee.span
        }
        return count
    }

    static func selfTest() -> Bool {
        // Keep unrelated thread allocations and reaping out of the baseline.
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let before = freeBytes()
        let blocksBefore = blockCount()
        guard let a = allocate(byteCount: 97),
              let b = allocate(byteCount: 129, alignment: 64),
              let c = allocate(byteCount: 513, alignment: 4096) else {
            panic("not enough heap for selftest")
        }
        var okay = UInt(bitPattern: b) % 64 == 0 && UInt(bitPattern: c) % 4096 == 0
        for i in 0..<97 { a.storeBytes(of: UInt8(i), toByteOffset: i, as: UInt8.self) }
        for i in 0..<513 { c.storeBytes(of: UInt8(truncatingIfNeeded: i ^ 0xA5), toByteOffset: i, as: UInt8.self) }
        deallocate(b)
        // Use the identical request for an exact-reuse assertion. A smaller
        // request can correctly choose an earlier free hole which was too small
        // for b, particularly after userland's temporary boot allocations.
        if let reused = allocate(byteCount: 129, alignment: 64) {
            okay = okay && reused == b
            for i in 0..<129 { reused.storeBytes(of: UInt8(truncatingIfNeeded: i ^ 0x5A), toByteOffset: i, as: UInt8.self) }
            deallocate(reused)
        } else { okay = false }
        for i in 0..<97 { okay = okay && a.load(fromByteOffset: i, as: UInt8.self) == UInt8(i) }
        for i in 0..<513 {
            okay = okay && c.load(fromByteOffset: i, as: UInt8.self) == UInt8(truncatingIfNeeded: i ^ 0xA5)
        }
        deallocate(a)
        deallocate(c)
        okay = okay && allocate(byteCount: Int.max) == nil
        okay = okay && allocate(byteCount: 32, alignment: 3) == nil
        for i in 1...64 {
            if let p = allocate(byteCount: i * 19, alignment: 32) { deallocate(p) }
            else { okay = false }
        }
        // Restoring bytes alone would not detect unnecessary adjacent free
        // fragments. With unrelated allocation excluded, the chain must also
        // return to its original block count after all probes are reclaimed.
        let after = freeBytes()
        let blocksAfter = blockCount()
        return okay && after == before && blocksAfter == blocksBefore
    }
}

@_cdecl("kernel_allocate")
public func kernelAllocate(_ size: UInt64, _ alignment: UInt64) -> UnsafeMutableRawPointer? {
    guard size <= UInt64(Int.max), alignment <= UInt64(Int.max) else { return nil }
    return Heap.allocate(byteCount: Int(size), alignment: Int(alignment))
}

@_cdecl("kernel_deallocate")
public func kernelDeallocate(_ pointer: UnsafeMutableRawPointer?) {
    if let pointer { Heap.deallocate(pointer) }
}
