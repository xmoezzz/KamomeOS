// Allocation failure is recorded at the allocator and acted on only after the
// failed syscall/fault has unwound. This prevents killing an address space in
// the middle of a page-table or filesystem transaction.
enum MemoryPressure {
    static var generation: UInt64 = 0
    static var lastAllocator: UInt32 = 0 // 1 = kernel heap, 2 = physical-page pool
    static var lastRequest: UInt64 = 0
    static var availableAtFailure: UInt64 = 0
    static func allocationFailed(allocator: UInt32 = 0, requested: UInt64 = 0, available: UInt64 = 0) {
        lastAllocator = allocator
        lastRequest = requested
        availableAtFailure = available
        generation &+= 1
    }

    static func score(residentPages: UInt64, adjustment: Int32, totalPages: UInt64) -> Int64? {
        if adjustment <= -1000 || adjustment > 1000 { return nil }
        let resident = Int64(min(residentPages, UInt64(Int64.max / 2)))
        let total = Int64(min(totalPages, UInt64(Int64.max / 2000)))
        return max(1, resident + Int64(adjustment) * total / 1000)
    }
}
