// Virtio 1.2 MMIO GPU, 2D resource/scanout only. The device reads the same
// reference-counted RAM pages that fbdev maps into EL0. No host-rendered window
// or fake framebuffer substitutes for RESOURCE_TRANSFER_TO_HOST_2D + FLUSH.
enum VirtioGPU {
    static let width = 1024
    static let height = 768
    static let stride = width * 4
    static let byteCount = stride * height
    static let pageCount = byteCount / 4096
    private(set) static var pages: UnsafeMutablePointer<UInt64>? = nil
    private(set) static var completedFrames: UInt64 = 0
    private(set) static var detected = false
    private(set) static var failure: UInt32 = 0
    private static var device: UInt64 = 0
    private static var area: UnsafeMutableRawPointer? = nil
    private static var allocatedPages = 0
    private static var available: UInt16 = 0
    private static var consumed: UInt16 = 0
    private static var fence: UInt64 = 0
    private static var expectedResponse: UInt32 = 0
    private static var pending = false
    private static var pendingSince: UInt64 = 0
    private static var scanout: UInt32 = 0
    private static var ready = false
    private static var phase = 0 // 1 transfer, 2 flush
    private static var lastFrame: UInt64 = 0
    private static var requested = false
    private static let queueSize = 8
    private static let requestOffset = 12288
    private static let responseOffset = 28672
    static var present: Bool { ready && failure == 0 }

    private static func address(_ offset: Int) -> UInt64 { UInt64(UInt(bitPattern: area!)) + UInt64(offset) }
    private static func reg(_ offset: UInt64, _ value: UInt32) { mmio_write32(device + offset, value) }
    private static func pointer(_ offset: UInt64, _ value: UInt64) {
        reg(offset, UInt32(truncatingIfNeeded: value)); reg(offset + 4, UInt32(truncatingIfNeeded: value >> 32))
    }
    private static func put(_ offset: Int, _ value: UInt32) {
        area!.storeBytes(of: value, toByteOffset: requestOffset + offset, as: UInt32.self)
    }
    private static func word(_ offset: Int, _ value: UInt64) {
        area!.storeBytes(of: value, toByteOffset: requestOffset + offset, as: UInt64.self)
    }
    private static func begin(_ command: UInt32) {
        area!.advanced(by: requestOffset).initializeMemory(as: UInt8.self, repeating: 0, count: 16384)
        area!.advanced(by: responseOffset).initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
        fence &+= 1
        put(0, command); put(4, 1); word(8, fence) // FENCE: response means the operation completed.
    }
    private static func rectangle() {
        put(24, 0); put(28, 0); put(32, UInt32(width)); put(36, UInt32(height))
    }
    private static func submit(_ size: Int, response: UInt32 = 0x1100) {
        let area = area!
        area.storeBytes(of: address(requestOffset), as: UInt64.self)
        area.storeBytes(of: UInt32(size), toByteOffset: 8, as: UInt32.self)
        area.storeBytes(of: UInt16(1), toByteOffset: 12, as: UInt16.self)
        area.storeBytes(of: UInt16(1), toByteOffset: 14, as: UInt16.self)
        area.storeBytes(of: address(responseOffset), toByteOffset: 16, as: UInt64.self)
        area.storeBytes(of: UInt32(4096), toByteOffset: 24, as: UInt32.self)
        area.storeBytes(of: UInt16(2), toByteOffset: 28, as: UInt16.self)
        area.storeBytes(of: UInt16(0), toByteOffset: 30, as: UInt16.self)
        area.storeBytes(of: UInt16(1), toByteOffset: 4096, as: UInt16.self) // Poll, no used IRQ.
        area.storeBytes(of: UInt16(0), toByteOffset: 4100 + Int(available % UInt16(queueSize)) * 2, as: UInt16.self)
        arch_dma_barrier()
        available &+= 1
        area.storeBytes(of: available, toByteOffset: 4098, as: UInt16.self)
        expectedResponse = response; pending = true; pendingSince = Clock.milliseconds()
        arch_dma_barrier(); reg(0x50, 0)
    }
    // 0 pending, 1 completed, -1 device/transport failure.
    private static func completion() -> Int {
        guard let area, pending else { return 1 }
        let used = UInt16(truncatingIfNeeded: mmio_read32(address(8192)) >> 16)
        if used == consumed {
            if Clock.milliseconds() - pendingSince > 2000 { failure = 0xffff0001; return -1 }
            return 0
        }
        arch_dma_barrier()
        let slot = 8196 + Int(consumed % UInt16(queueSize)) * 8
        let identifier = area.load(fromByteOffset: slot, as: UInt32.self)
        let size = area.load(fromByteOffset: slot + 4, as: UInt32.self)
        let minimumSize: UInt32 = expectedResponse == 0x1101 ? 408 : 24
        if used &- consumed != 1 || identifier != 0 || size < minimumSize || size > 4096 {
            failure = 0xffff0002; return -1
        }
        let response = area.load(fromByteOffset: responseOffset, as: UInt32.self)
        let flags = area.load(fromByteOffset: responseOffset + 4, as: UInt32.self)
        let returnedFence = area.load(fromByteOffset: responseOffset + 8, as: UInt64.self)
        consumed &+= 1; pending = false
        let interrupts = mmio_read32(device + 0x60) & 3
        if interrupts != 0 { reg(0x64, interrupts) }
        if response != expectedResponse || flags & 1 == 0 || returnedFence != fence {
            failure = response == expectedResponse ? 0xffff0003 : response; return -1
        }
        return 1
    }
    private static func wait() -> Bool {
        while true {
            let status = completion()
            if status != 0 { return status > 0 }
        }
    }
    private static func discard() {
        ready = false
        if device != 0 {
            reg(0x70, 0); arch_dma_barrier()
            // A device must stop all DMA before acknowledging reset. If it does
            // not, retain its allocations rather than free live DMA memory.
            if mmio_read32(device + 0x70) != 0 { return }
        }
        if let pages {
            for i in 0..<allocatedPages { VirtualMemory.releaseSharedPage(pages[i]) }
            Heap.deallocate(UnsafeMutableRawPointer(pages))
        }
        pages = nil; allocatedPages = 0
        if let area { Heap.deallocate(area) }
        area = nil; device = 0; pending = false
    }
    static func initialize() -> Bool {
        if ready { return present }
        for index in 0..<32 {
            let base = UInt64(0x0a000000) + UInt64(index) * 0x200
            if mmio_read32(base) == 0x74726976 && mmio_read32(base + 4) == 2 && mmio_read32(base + 8) == 16 {
                device = base; detected = true; break
            }
        }
        if device == 0 { return false }
        reg(0x70, 0); reg(0x70, 1); reg(0x70, 3)
        reg(0x14, 1)
        if mmio_read32(device + 0x10) & 1 == 0 { failure = 0xffff0010; discard(); return false }
        reg(0x24, 0); reg(0x20, 0)
        reg(0x24, 1); reg(0x20, 1)
        reg(0x70, 11)
        if mmio_read32(device + 0x70) & 8 == 0 { failure = 0xffff0011; discard(); return false }
        reg(0x30, 0)
        guard mmio_read32(device + 0x34) >= UInt32(queueSize),
              let memory = Heap.allocate(byteCount: 32768, alignment: 4096) else {
            failure = 0xffff0012; discard(); return false
        }
        area = memory; memory.initializeMemory(as: UInt8.self, repeating: 0, count: 32768)
        guard let pageStorage = Heap.allocate(byteCount: pageCount * MemoryLayout<UInt64>.stride) else {
            failure = 0xffff0013; discard(); return false
        }
        pages = pageStorage.bindMemory(to: UInt64.self, capacity: pageCount)
        for i in 0..<pageCount {
            guard let page = VirtualMemory.allocateSharedPage() else { failure = 0xffff0014; discard(); return false }
            pages![i] = page; allocatedPages += 1
        }
        reg(0x38, UInt32(queueSize))
        pointer(0x80, address(0)); pointer(0x90, address(4096)); pointer(0xa0, address(8192))
        reg(0x44, 1); reg(0x70, 15)
        begin(0x0100); submit(24, response: 0x1101)
        guard wait() else { discard(); return false }
        var found = false
        for i in 0..<16 {
            if memory.load(fromByteOffset: responseOffset + 24 + i * 24 + 16, as: UInt32.self) != 0 {
                scanout = UInt32(i); found = true; break
            }
        }
        if !found { failure = 0xffff0015; discard(); return false }
        begin(0x0101); put(24, 1); put(28, 2); put(32, UInt32(width)); put(36, UInt32(height))
        submit(40); guard wait() else { discard(); return false }
        begin(0x0106); put(24, 1); put(28, UInt32(pageCount))
        for i in 0..<pageCount { word(32 + i * 16, pages![i]); put(40 + i * 16, 4096) }
        submit(32 + pageCount * 16); guard wait() else { discard(); return false }
        begin(0x0103); rectangle(); put(40, scanout); put(44, 1)
        submit(48); guard wait() else { discard(); return false }
        ready = true; requested = true; lastFrame = Clock.milliseconds()
        service()
        return true
    }
    static func refreshSoon() { if present { requested = true } }
    static func service() {
        guard present else { return }
        if pending {
            let result = completion()
            if result <= 0 {
                if result < 0 { Console.write("virtio-gpu failed: "); Console.hex(UInt64(failure)); Console.put(10) }
                return
            }
            if phase == 1 {
                begin(0x0104); rectangle(); put(40, 1); submit(48); phase = 2
                return
            }
            if phase == 2 { completedFrames &+= 1; lastFrame = Clock.milliseconds(); phase = 0 }
        }
        if requested || Clock.milliseconds() - lastFrame >= 33 {
            requested = false
            arch_dma_barrier()
            begin(0x0105); rectangle(); word(40, 0); put(48, 1)
            submit(56); phase = 1
        }
    }
    static func transfer(buffer: UnsafeMutableRawPointer, offset: Int, count: Int, write: Bool) {
        var position = offset, copied = 0
        while copied < count {
            let page = position / 4096, within = position & 4095
            let amount = min(4096 - within, count - copied)
            let physical = UnsafeMutableRawPointer(bitPattern: UInt(pages![page]))!.advanced(by: within)
            if write { physical.copyMemory(from: UnsafeRawPointer(buffer.advanced(by: copied)), byteCount: amount) }
            else { buffer.advanced(by: copied).copyMemory(from: UnsafeRawPointer(physical), byteCount: amount) }
            position += amount; copied += amount
        }
        if write { refreshSoon() }
    }
}
