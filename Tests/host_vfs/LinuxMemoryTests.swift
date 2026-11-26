func runLinuxMemoryChecks() {
    let before = VirtualMemory.usedPages()
    let heapBefore = Heap.currentBytes
    let root = VirtualMemory.create()!
    let initial = VirtualMemory.usedPages()
    let sharedBefore = VirtualMemory.sharedMemoryPages()
    expect(VirtualMemory.map(root: root, address: 0x50000000_00, length: 4096, protection: 3, shared: true),
        "map physically shared anonymous page")
    let sharedChild = VirtualMemory.clone(root: root)!
    expect(VirtualMemory.sharedMemoryPages() == sharedBefore + 1, "sharedram counts shared anonymous frame once across fork")
    VirtualMemory.destroy(root: sharedChild)
    expect(VirtualMemory.unmap(root: root, address: 0x50000000_00, length: 4096)
        && VirtualMemory.sharedMemoryPages() == sharedBefore, "sharedram releases final anonymous alias")
    let low: UInt64 = 0x400000
    let high: UInt64 = 0x4000000000
    let huge: UInt64 = 2 * 1024 * 1024 * 1024
    expect(VirtualMemory.map(root: root, address: low, length: 4096, protection: 5), "ordinary low Linux ELF address maps")
    expect(VirtualMemory.validateExecutable(root: root, address: low), "low Linux code is executable")
    expect(!VirtualMemory.map(root: root, address: 0x09000000, length: 4096, protection: 3), "UART mapping cannot be replaced")
    expect(!VirtualMemory.map(root: root, address: 0x40200000, length: 4096, protection: 3), "kernel mapping cannot be replaced")
    let lowCost = VirtualMemory.usedPages()
    expect(VirtualMemory.mapAnonymous(root: root, address: high, length: huge, protection: 0) == 0,
        "two GiB virtual reservation fits without physical commitment")
    expect(VirtualMemory.usedPages() == lowCost && VirtualMemory.isMapped(root: root, address: high + huge - 1),
        "reservation tracks its entire extent without page tables")
    expect(!VirtualMemory.validate(root: root, address: high, length: 1)
        && VirtualMemory.permissionFault(root: root, address: high, access: 1), "PROT_NONE denies uncommitted access")
    expect(!VirtualMemory.isRangeFree(root: root, address: high, length: huge), "free-range search sees reservations")
    expect(VirtualMemory.findFreeRange(root: root, hint: high, length: 4096) == high + huge,
        "free-range search skips sparse reservation in one interval")
    let at = high + 1024 * 1024 * 1024
    expect(VirtualMemory.mapAnonymous(root: root, address: at, length: 8192, protection: 3, fixed: true) == 0,
        "MAP_FIXED replaces middle of reservation")
    expect(VirtualMemory.usedPages() == lowCost, "fixed anonymous commit remains demand-paged")
    expect(VirtualMemory.handleDemandFault(root: root, address: at, access: 2), "first write fault commits zero page")
    let physical = VirtualMemory.translate(root: root, address: at, write: true)!
    expect(UnsafePointer<UInt64>(bitPattern: UInt(physical))!.pointee == 0, "new private page starts zero")
    UnsafeMutablePointer<UInt64>(bitPattern: UInt(physical))!.pointee = 0x12345678
    expect(VirtualMemory.mincore(root: root, address: at, length: 8192, buffer: statBuffer, capacity: 128) == 0
        && statBuffer.load(as: UInt8.self) == 1 && statBuffer.load(fromByteOffset: 1, as: UInt8.self) == 0,
        "mincore distinguishes resident and reserved pages")
    expect(VirtualMemory.mapAnonymous(root: root, address: at, length: 4096, protection: 3,
        fixed: true, noReplace: true) == -17, "NOREPLACE collision retains old map")
    expect(UnsafePointer<UInt64>(bitPattern: UInt(physical))!.pointee == 0x12345678, "NOREPLACE retains old bytes")
    expect(VirtualMemory.protectStatus(root: root, address: at + 4096, length: 4096, protection: 1) == 0,
        "mprotect splits lazy region")
    expect(!VirtualMemory.handleDemandFault(root: root, address: at + 4096, access: 2), "uncommitted read-only map rejects write")
    expect(VirtualMemory.handleDemandFault(root: root, address: at + 4096, access: 1), "uncommitted read-only map allows read fault")
    let child = VirtualMemory.clone(root: root)!
    expect(VirtualMemory.validateExecutable(root: child, address: low), "clone includes low Linux code")
    let childPhysical = VirtualMemory.translate(root: child, address: at, write: true)!
    expect(childPhysical != physical && UnsafePointer<UInt64>(bitPattern: UInt(childPhysical))!.pointee == 0x12345678,
        "clone copies only resident anonymous contents")
    expect(VirtualMemory.permissionFault(root: child, address: high, access: 1), "clone retains sparse PROT_NONE reservation")
    expect(VirtualMemory.advise(root: root, address: at, length: 4096, advice: 4) == 0,
        "MADV_DONTNEED releases private frame")
    expect(VirtualMemory.mincore(root: root, address: at, length: 4096, buffer: statBuffer, capacity: 128) == 0
        && statBuffer.load(as: UInt8.self) == 0, "discard reports nonresident without losing virtual ownership")
    let reset = VirtualMemory.translate(root: root, address: at)!
    expect(UnsafePointer<UInt64>(bitPattern: UInt(reset))!.pointee == 0
        && UnsafePointer<UInt64>(bitPattern: UInt(childPhysical))!.pointee == 0x12345678,
        "discard faults back zero without modifying fork child")
    expect(VirtualMemory.unmap(root: root, address: high + 4096, length: huge - 8192), "partial sparse unmap splits boundaries")
    expect(VirtualMemory.isMapped(root: root, address: high) && !VirtualMemory.isMapped(root: root, address: at)
        && VirtualMemory.isMapped(root: root, address: high + huge - 4096), "partial unmap retains only boundary intervals")
    expect(VirtualMemory.findFreeRange(root: root, hint: UInt64.max, length: 4096) != nil,
        "invalid nonfixed hint falls back to valid user address")
    expect(VirtualMemory.protectStatus(root: root, address: high, length: huge, protection: 3) == -12,
        "mprotect rejects holes atomically")
    expect(!VirtualMemory.validate(root: root, address: high, length: 1), "failed mprotect retains boundary protection")
    expect(VirtualMemory.virtualBytes(root: root) == 12288, "logical map accounting excludes kernel and sparse holes")
    var ordered = true, previous: UInt64 = 0
    VirtualMemory.visitMappings(root: child) { start, end, _, _, _, _ in
        ordered = ordered && start >= previous; previous = end; return true
    }
    expect(ordered && VirtualMemory.virtualBytes(root: child) == huge + 4096,
        "mapping visitor emits ordered regions without double-counting resident anonymous pages")
    let many: UInt64 = 0x2000000000
    expect(VirtualMemory.mapAnonymous(root: root, address: many, length: 5000 * 4096, protection: 0) == 0,
        "reserve repeated runtime commitment region")
    var committed = true
    for page in 0..<5000 {
        if VirtualMemory.mapAnonymous(root: root, address: many + UInt64(page) * 4096,
            length: 4096, protection: 3, fixed: true) != 0 { committed = false; break }
    }
    expect(committed, "adjacent commits coalesce beyond total interval slot capacity")
    VirtualMemory.destroy(root: child)
    VirtualMemory.destroy(root: root)
    expect(initial > before && VirtualMemory.usedPages() == before, "all low/high page tables and resident pages reclaimed")
    expect(Heap.currentBytes == heapBefore, "sparse VMA metadata pool has no dynamic heap leak")
}
