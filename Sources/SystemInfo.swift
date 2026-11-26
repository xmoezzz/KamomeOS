// Linux AArch64 struct sysinfo (112 bytes). The usable memory total includes
// the physical frame pool and allocator heap, excluding the reserved kernel
// image/boot stacks. Values come from the live allocators and scheduler.
enum SystemInfo {
    static func write(buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 112)
        let poolBytes = UInt64(VirtualMemory.pageCount) * VirtualMemory.pageSize
        let heapBytes = arch_heap_end() - arch_heap_start()
        let freePoolBytes = (UInt64(VirtualMemory.pageCount) - VirtualMemory.usedPages()) * VirtualMemory.pageSize
        let loads = Scheduler.measuredLoads()
        let tasks = Scheduler.activeTaskCount()
        buffer.storeBytes(of: Int64(Clock.milliseconds() / 1000), toByteOffset: 0, as: Int64.self)
        buffer.storeBytes(of: loads.0, toByteOffset: 8, as: UInt64.self)
        buffer.storeBytes(of: loads.1, toByteOffset: 16, as: UInt64.self)
        buffer.storeBytes(of: loads.2, toByteOffset: 24, as: UInt64.self)
        buffer.storeBytes(of: poolBytes + heapBytes, toByteOffset: 32, as: UInt64.self)
        buffer.storeBytes(of: freePoolBytes + Heap.freeBytes(), toByteOffset: 40, as: UInt64.self)
        buffer.storeBytes(of: VirtualMemory.sharedMemoryPages() * VirtualMemory.pageSize,
                          toByteOffset: 48, as: UInt64.self)
        // There are no block-device buffers, swap, or highmem zones.
        buffer.storeBytes(of: UInt16(tasks < Int(UInt16.max) ? tasks : Int(UInt16.max)),
                          toByteOffset: 80, as: UInt16.self)
        buffer.storeBytes(of: UInt32(1), toByteOffset: 104, as: UInt32.self)
        return 0
    }
}
