// Virtio 1.x MMIO entropy device. DMA is coherent on QEMU's ARM virt machine.
// One writable descriptor is recycled only after its completed bytes are used.
// No clock-based or deterministic pseudo-random fallback is provided.
enum Entropy {
    private static var device: UInt64 = 0
    private static var area: UnsafeMutableRawPointer? = nil
    private static var available: UInt16 = 0
    private static var consumed: UInt16 = 0
    private static var cursor = 0
    private static var remaining = 0
    private static var outstanding = false
    private static var execBytes = 0
    // Eight descriptors use bytes 0..<128; this private scratch is outside the
    // descriptor/available/used rings and the device's writable entropy buffer.
    private static let execScratch = 256
    private static let queueSize = 8
    static var present: Bool { device != 0 }
    private static func address(_ offset: Int) -> UInt64 { UInt64(UInt(bitPattern: area!)) + UInt64(offset) }
    private static func register(_ offset: UInt64, _ value: UInt32) { mmio_write32(device + offset, value) }
    private static func pointerRegister(_ offset: UInt64, _ value: UInt64) {
        register(offset, UInt32(truncatingIfNeeded: value)); register(offset + 4, UInt32(truncatingIfNeeded: value >> 32))
    }
    static func initialize() -> Bool {
        for index in 0..<32 {
            let base: UInt64 = 0x0A000000 + UInt64(index) * 0x200
            if mmio_read32(base) == 0x74726976 && mmio_read32(base + 4) == 2 && mmio_read32(base + 8) == 4 { device = base; break }
        }
        if device == 0 { return false }
        register(0x70, 0); register(0x70, 1); register(0x70, 3)
        register(0x14, 1)
        if mmio_read32(device + 0x10) & 1 == 0 { register(0x70, 0x83); device = 0; return false }
        register(0x24, 0); register(0x20, 0)
        register(0x24, 1); register(0x20, 1) // VIRTIO_F_VERSION_1 only.
        register(0x70, 11)
        if mmio_read32(device + 0x70) & 8 == 0 { register(0x70, 0x83); device = 0; return false }
        register(0x30, 0)
        guard mmio_read32(device + 0x34) >= UInt32(queueSize),
              let memory = Heap.allocate(byteCount: 16384, alignment: 4096) else { register(0x70, 0x8B); device = 0; return false }
        area = memory
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: 16384)
        register(0x38, UInt32(queueSize))
        pointerRegister(0x80, address(0)); pointerRegister(0x90, address(4096)); pointerRegister(0xA0, address(8192))
        register(0x44, 1); register(0x70, 15)
        submit()
        return true
    }
    private static func submit() {
        guard let area, !outstanding else { return }
        area.storeBytes(of: address(12288), as: UInt64.self)
        area.storeBytes(of: UInt32(4096), toByteOffset: 8, as: UInt32.self)
        area.storeBytes(of: UInt16(2), toByteOffset: 12, as: UInt16.self) // Device writable.
        area.storeBytes(of: UInt16(0), toByteOffset: 14, as: UInt16.self)
        area.storeBytes(of: UInt16(1), toByteOffset: 4096, as: UInt16.self) // Poll instead of IRQ.
        area.storeBytes(of: UInt16(0), toByteOffset: 4100 + Int(available % UInt16(queueSize)) * 2, as: UInt16.self)
        arch_dma_barrier()
        available &+= 1
        area.storeBytes(of: available, toByteOffset: 4098, as: UInt16.self)
        arch_dma_barrier()
        outstanding = true
        register(0x50, 0)
    }
    private static func service() {
        guard let area, outstanding else { return }
        let index = UInt16(truncatingIfNeeded: mmio_read32(address(8192)) >> 16)
        if index == consumed { return }
        arch_dma_barrier()
        if index &- consumed != 1 { panic("virtio-rng used ring corrupt") }
        let slot = 8196 + Int(consumed % UInt16(queueSize)) * 8
        let id = area.load(fromByteOffset: slot, as: UInt32.self)
        let count = area.load(fromByteOffset: slot + 4, as: UInt32.self)
        if id != 0 || count > 4096 { panic("virtio-rng invalid completion") }
        consumed &+= 1; outstanding = false; cursor = 0; remaining = Int(count)
        let pending = mmio_read32(device + 0x60)
        if pending != 0 { register(0x64, pending) }
        if count == 0 { submit() }
    }
    static func read(into destination: UnsafeMutableRawPointer, count: Int) -> Int64 {
        if count == 0 { return 0 }
        guard device != 0, let area else { return -19 }
        service()
        if remaining == 0 { submit(); return -11 }
        let amount = count < remaining ? count : remaining
        destination.copyMemory(from: UnsafeRawPointer(area.advanced(by: 12288 + cursor)), byteCount: amount)
        area.advanced(by: 12288 + cursor).initializeMemory(as: UInt8.self, repeating: 0, count: amount)
        cursor += amount; remaining -= amount
        if remaining == 0 { submit() }
        return Int64(amount)
    }
    // AT_RANDOM must contain sixteen genuine bytes even when virtio completes
    // short buffers or has another DMA request pending. Keep partial bytes in
    // kernel storage across retries; a caller receives either the full tuple
    // or an error, never a partially initialized auxiliary-vector payload.
    static func execRandom(into destination: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard device != 0, let area else { return -19 }
        while execBytes < 16 {
            let amount = read(into: area.advanced(by: execScratch + execBytes), count: 16 - execBytes)
            if amount <= 0 { return amount == 0 ? -11 : amount }
            execBytes += Int(amount)
        }
        destination.copyMemory(from: UnsafeRawPointer(area.advanced(by: execScratch)), byteCount: 16)
        area.advanced(by: execScratch).initializeMemory(as: UInt8.self, repeating: 0, count: 16)
        execBytes = 0
        return 16
    }
    static func readable() -> Bool {
        guard device != 0 else { return false }
        service()
        return remaining > 0
    }
}
