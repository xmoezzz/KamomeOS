func runMemoryChecks() {
    expect(VirtualMemory.initialize(externalArchive: hostArchiveEnabled), "MMU physical metadata initializes")
    expect(VirtualMemory.selfTest(), "actual MMU private-map selftest on host physical pool")
    let heapBefore = Heap.currentBytes
    let pagesBefore = VirtualMemory.usedPages()
    let sharedBefore = VirtualMemory.sharedMemoryPages()
    let c = POSIXVFS.createContext()!
    let fd = path("host-memfd") { POSIXVFS.memoryCreate(c, name: $0, length: $1, flags: 3) }
    expect(fd >= 0, "create memfd")
    let f = Int32(fd)
    expect(POSIXVFS.fcntl(c, fd: f, command: 1, argument: 0) == 1, "memfd CLOEXEC")
    expect(POSIXVFS.fcntl(c, fd: f, command: 1034, argument: 0) == 0, "memfd starts unsealed")
    expect(POSIXVFS.ftruncate(c, fd: f, length: 8192) == 0, "grow two backing pages")
    expect(VirtualMemory.sharedMemoryPages() == sharedBefore + 2, "sharedram counts actual memfd backing")
    expect(POSIXVFS.fstat(c, fd: f, buffer: statBuffer) == 0
        && statBuffer.load(fromByteOffset: 48, as: Int64.self) == 8192
        && statBuffer.load(fromByteOffset: 64, as: Int64.self) == 16
        && statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o100000,
        "memfd fstat reports regular mode, size and blocks")
    let root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x200000
    expect(POSIXVFS.mapMemoryFile(c, fd: f, root: root, address: address, length: 12288,
        protection: 3, offset: 0, shared: true) == 0, "map file with beyond-EOF reservation")
    expect(VirtualMemory.fileFault(root: root, address: address + 8192), "beyond EOF remains mapped but bus-faulting")
    let physical = VirtualMemory.translate(root: root, address: address, write: true)!
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(physical))!.pointee = 73
    expect(read(c, f, 1).1 == "I", "shared map updates file read")
    expect(write(c, f, "Q", offset: 4096) == 1, "pwrite updates shared backing")
    let second = VirtualMemory.translate(root: root, address: address + 4096)!
    expect(UnsafePointer<UInt8>(bitPattern: UInt(second))!.pointee == 81, "pwrite visible in mapped page")
    let child = VirtualMemory.clone(root: root)!
    expect(VirtualMemory.translate(root: child, address: address) == physical, "fork preserves shared physical identity")
    expect(POSIXVFS.mapMemoryFile(c, fd: f, root: root, address: address + 0x10000, length: 4096,
        protection: 3, offset: 0, shared: false) == 0, "private file snapshot")
    let privatePage = VirtualMemory.translate(root: root, address: address + 0x10000)!
    expect(privatePage != physical && UnsafePointer<UInt8>(bitPattern: UInt(privatePage))!.pointee == 73, "private snapshot isolated")
    expect(POSIXVFS.fcntl(c, fd: f, command: 1033, argument: 8) == -16, "write seal rejects existing shared writable VMAs")
    expect(POSIXVFS.ftruncate(c, fd: f, length: 4096) == 0, "shrink shared backing")
    expect(VirtualMemory.fileFault(root: root, address: address + 4096)
        && VirtualMemory.fileFault(root: child, address: address + 4096), "truncate invalidates both roots")
    expect(VirtualMemory.protectStatus(root: child, address: address + 4096, length: 4096, protection: 1) == 0
        && VirtualMemory.fileFault(root: child, address: address + 4096), "mprotect cannot revive EOF")
    expect(POSIXVFS.ftruncate(c, fd: f, length: 8192) == 0, "regrow shared backing")
    expect(VirtualMemory.translate(root: root, address: address + 4096) == second
        && UnsafePointer<UInt8>(bitPattern: UInt(second))!.pointee == 0, "regrowth reuses zeroed coherent aliases")
    expect(POSIXVFS.fcntl(c, fd: f, command: 1033, argument: 16) == 0, "future-write seal preserves existing maps")
    expect(write(c, f, "x", offset: 0) == -1, "future-write seal blocks syscall writes")
    expect(POSIXVFS.mapMemoryFile(c, fd: f, root: root, address: address + 0x20000, length: 4096,
        protection: 3, offset: 0, shared: true) == -1, "future-write seal blocks new writable aliases")
    expect(POSIXVFS.mapMemoryFile(c, fd: f, root: root, address: address + 0x20000, length: 4096,
        protection: 1, offset: 0, shared: true) == 0, "sealed readonly alias")
    expect(VirtualMemory.protectStatus(root: root, address: address + 0x20000, length: 4096, protection: 3) == -13,
        "mprotect cannot bypass future-write seal")
    expect(POSIXVFS.close(c, fd: f) == 0, "close last fd with mappings")
    expect(UnsafePointer<UInt8>(bitPattern: UInt(physical))!.pointee == 73, "mapping survives last close")
    expect(VirtualMemory.unmap(root: root, address: address, length: 4096), "partial file unmap")
    expect(VirtualMemory.translate(root: child, address: address) == physical, "other root survives partial unmap")
    VirtualMemory.destroy(root: root)
    VirtualMemory.destroy(root: child)
    let failedBaseline = Heap.currentBytes
    Heap.failAfter = 0
    let failed = path("oom") { POSIXVFS.memoryCreate(c, name: $0, length: $1, flags: 0) }
    Heap.failAfter = -1
    expect(failed == -12 && Heap.currentBytes == failedBaseline, "memfd allocation rollback")
    POSIXVFS.destroyContext(c)
    expect(VirtualMemory.usedPages() == pagesBefore, "all backing/alias/table pages reclaimed")
    expect(VirtualMemory.sharedMemoryPages() == sharedBefore, "sharedram drops reclaimed memfd backing")
    expect(Heap.currentBytes == heapBefore, "all memfd inode metadata reclaimed")
}
