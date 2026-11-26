func runRegularMemoryChecks() {
    let heapBefore = Heap.currentBytes
    let pagesBefore = VirtualMemory.usedPages()
    let c = POSIXVFS.createContext()!
    let root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x500000
    let fd = Int32(vopen(c, "/tmp/regular-mapping", 0xc2))
    expect(fd >= 3 && POSIXVFS.ftruncate(c, fd: fd, length: 8192) == 0, "ordinary mapped file setup")
    expect(write(c, fd, "first", offset: 0) == 5 && write(c, fd, "second", offset: 4096) == 6,
        "ordinary mapped file contents")
    let beforeMapHeap = Heap.currentBytes, beforeMapPages = VirtualMemory.usedPages()
    for fail in 0...1 {
        Heap.failAfter = fail
        let result = POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address,
            length: 12288, protection: 3, offset: 0, shared: true)
        Heap.failAfter = -1
        expect(result == -12 && Heap.currentBytes == beforeMapHeap && VirtualMemory.usedPages() == beforeMapPages,
            "ordinary cache header/vector allocation rollback \(fail)")
    }
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address,
        length: 12288, protection: 3, offset: 0, shared: true) == 0, "ordinary shared map extends past EOF")
    let first = VirtualMemory.translate(root: root, address: address, write: true)!
    let second = VirtualMemory.translate(root: root, address: address + 4096, write: true)!
    expect(UnsafePointer<UInt8>(bitPattern: UInt(first))!.pointee == 102
        && UnsafePointer<UInt8>(bitPattern: UInt(second))!.pointee == 115, "ordinary mapping loads file bytes")
    expect(VirtualMemory.fileFault(root: root, address: address + 8192), "ordinary EOF reservation faults SIGBUS")
    let child = VirtualMemory.clone(root: root)!
    expect(VirtualMemory.translate(root: child, address: address) == first, "ordinary shared fork aliases same frame")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: child, address: address + 0x10000,
        length: 8192, protection: 1, offset: 0, shared: true) == 0, "ordinary second map aliases existing cache")
    expect(VirtualMemory.translate(root: child, address: address + 0x10000) == first,
        "independent maps use identical ordinary backing")
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(first))!.pointee = 77
    expect(read(c, fd, 5, offset: 0).1 == "Mirst", "ordinary shared store immediately visible to pread")
    expect(write(c, fd, "WRITE", offset: 4094) == 5, "ordinary pwrite spans cached pages")
    expect(UnsafePointer<UInt8>(bitPattern: UInt(first + 4094))!.pointee == 87
        && UnsafePointer<UInt8>(bitPattern: UInt(second))!.pointee == 73, "cross-page pwrite reaches both aliases")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address + 0x20000,
        length: 8192, protection: 3, offset: 0, shared: false) == 0, "ordinary private snapshot map")
    let privatePage = VirtualMemory.translate(root: root, address: address + 0x20000, write: true)!
    expect(privatePage != first && UnsafePointer<UInt8>(bitPattern: UInt(privatePage))!.pointee == 77,
        "ordinary private snapshot reads current shared data")
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(privatePage))!.pointee = 80
    expect(UnsafePointer<UInt8>(bitPattern: UInt(first))!.pointee == 77 && read(c, fd, 1, offset: 0).1 == "M",
        "ordinary private writes never reach shared file")
    let readonly = Int32(vopen(c, "/tmp/regular-mapping"))
    expect(POSIXVFS.mapMemoryFile(c, fd: readonly, root: root, address: address + 0x30000,
        length: 4096, protection: 3, offset: 0, shared: true) == -13, "readonly ordinary fd cannot map shared writable")
    expect(POSIXVFS.mapMemoryFile(c, fd: readonly, root: root, address: address + 0x30000,
        length: 4096, protection: 1, offset: 0, shared: true) == 0, "readonly ordinary shared map")
    expect(VirtualMemory.protectStatus(root: root, address: address + 0x30000, length: 4096, protection: 3) == -13,
        "ordinary readonly map cannot gain write permission")
    expect(POSIXVFS.mapMemoryFile(c, fd: readonly, root: root, address: address + 0x40000,
        length: 4096, protection: 3, offset: 0, shared: false) == 0, "readonly ordinary fd permits private writable copy")
    expect(POSIXVFS.close(c, fd: readonly) == 0, "readonly ordinary fd cleanup")
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(first))!.pointee = 83
    expect(POSIXVFS.fsync(c, fd: fd) == 0, "ordinary fsync publishes cached stores")
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(c, fd: fd)!].node)
    expect(POSIXVFS.nodes![node].data![0] == 83, "ordinary fsync reaches contiguous file image")
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(first))!.pointee = 69
    let image = path("/tmp/regular-mapping") { POSIXVFS.fileBytes(c, path: $0, length: $1) }
    expect(image?.0[0] == 69 && image?.1 == 8192, "ELF fileBytes sees cached stores")
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(first))!.pointee = 89
    expect(VirtualMemory.synchronize(root: root, address: address, length: 1, flags: 4) == 0
        && POSIXVFS.nodes![node].data![0] == 89, "msync rounds length and publishes real shared data")
    expect(VirtualMemory.synchronize(root: root, address: address + 1, length: 4096, flags: 4) == -22
        && VirtualMemory.synchronize(root: root, address: address, length: 4096, flags: 5) == -22
        && VirtualMemory.synchronize(root: root, address: address + 0x90000, length: 4096, flags: 4) == -12,
        "msync validates alignment, flags and holes")
    let cachedHeap = Heap.currentBytes, cachedPages = VirtualMemory.usedPages()
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address,
        length: 16 * 4096, protection: 3, offset: 0, shared: true) == -17,
        "ordinary failed overlapping map rolls back cache vector growth")
    expect(Heap.currentBytes == cachedHeap && VirtualMemory.usedPages() == cachedPages,
        "ordinary overlap rollback preserves exact page and heap ownership")
    Heap.failAfter = 0
    let failure = POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address + 0x60000,
        length: 16 * 4096, protection: 3, offset: 0, shared: true)
    Heap.failAfter = -1
    expect(failure == -12 && Heap.currentBytes == cachedHeap && VirtualMemory.usedPages() == cachedPages,
        "ordinary cache growth allocation failure retains old aliases")
    expect(POSIXVFS.ftruncate(c, fd: fd, length: 4097) == 0, "ordinary truncate partial last page")
    expect(UnsafePointer<UInt8>(bitPattern: UInt(second))!.pointee == 73
        && UnsafePointer<UInt8>(bitPattern: UInt(second + 1))!.pointee == 0,
        "ordinary truncated tail is zero through shared aliases")
    expect(POSIXVFS.ftruncate(c, fd: fd, length: 4096) == 0
        && VirtualMemory.fileFault(root: root, address: address + 4096)
        && VirtualMemory.fileFault(root: child, address: address + 0x11000), "ordinary shrink revokes every shared alias")
    expect(VirtualMemory.fileFault(root: root, address: address + 0x21000), "ordinary shrink also revokes private EOF pages")
    expect(POSIXVFS.ftruncate(c, fd: fd, length: 8192) == 0
        && VirtualMemory.translate(root: root, address: address + 4096) == second
        && UnsafePointer<UInt8>(bitPattern: UInt(second))!.pointee == 0,
        "ordinary truncate regrowth reconnects cleared shared frame")
    expect(write(c, fd, "G", offset: 8200) == 1, "ordinary pwrite grows beyond EOF reservation")
    let third = VirtualMemory.translate(root: root, address: address + 8192)
    expect(third != nil && UnsafePointer<UInt8>(bitPattern: UInt(third!))!.pointee == 0
        && UnsafePointer<UInt8>(bitPattern: UInt(third! + 8))!.pointee == 71,
        "ordinary write growth reconnects reservation and zero-fills gap")
    expect(unlink(c, "/tmp/regular-mapping") == 0 && POSIXVFS.close(c, fd: fd) == 0,
        "ordinary mapped inode survives unlink and final close")
    expect(VirtualMemory.translate(root: child, address: address) == first
        && UnsafePointer<UInt8>(bitPattern: UInt(first))!.pointee == 89, "ordinary aliases preserve unlinked inode contents")
    VirtualMemory.destroy(root: root)
    expect(UnsafePointer<UInt8>(bitPattern: UInt(first))!.pointee == 89, "ordinary child keeps cache alive after parent teardown")
    VirtualMemory.destroy(root: child)
    POSIXVFS.destroyContext(c)
    expect(VirtualMemory.usedPages() == pagesBefore, "ordinary cache backing, copies and tables fully reclaimed")
    expect(Heap.currentBytes == heapBefore, "ordinary cache vectors and unlinked inode fully reclaimed")
    runMappingMountChecks()
    runFileMappingLimitChecks()
}

func runFileMappingLimitChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let c = POSIXVFS.createContext()!
    let root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x800000
    let aliases = address + 0x100000
    let fd = Int32(vopen(c, "/tmp/mapping-limit", 0xc2))
    expect(fd >= 0 && POSIXVFS.ftruncate(c, fd: fd, length: 12288) == 0,
        "file mapping limit fixture")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address, length: 12288,
        protection: 3, offset: 0, shared: true) == 0, "file mapping limit range for partial unmap")
    let middle = VirtualMemory.translate(root: root, address: address + 4096, write: true)!
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(middle))!.pointee = 91
    var count = 0
    var result: Int64 = 0
    // Aliases use one actual file frame. Exhaust mapping metadata independently
    // of physical memory, then check all-or-nothing unmap and fork behavior.
    while count < 8192 {
        result = POSIXVFS.mapMemoryFile(c, fd: fd, root: root,
            address: aliases + UInt64(count) * 8192, length: 4096,
            protection: 1, offset: 0, shared: true)
        if result != 0 { break }
        count += 1
    }
    expect(result == -12 && count > 0 && count < 8192
        && VirtualMemory.usedPages() < UInt64(VirtualMemory.pageCount / 2),
        "file mapping metadata is bounded without exhausting physical frames")
    let fullHeap = Heap.currentBytes, fullPages = VirtualMemory.usedPages()
    expect(!VirtualMemory.unmap(root: root, address: address + 4096, length: 4096)
        && VirtualMemory.translate(root: root, address: address + 4096) == middle,
        "partial file unmap leaves every leaf intact when split metadata is unavailable")
    expect(VirtualMemory.mapAnonymous(root: root, address: address + 4096, length: 4096,
        protection: 3, fixed: true) == -12
        && UnsafePointer<UInt8>(bitPattern: UInt(middle))!.pointee == 91,
        "failed fixed anonymous replacement retains original file bytes and ownership")
    expect(Heap.currentBytes == fullHeap && VirtualMemory.usedPages() == fullPages,
        "failed mapping splits reclaim all temporary resources")
    expect(VirtualMemory.unmap(root: root, address: aliases + UInt64(count - 1) * 8192, length: 4096),
        "whole mapping removal frees metadata without requiring another slot")
    let forkHeap = Heap.currentBytes, forkPages = VirtualMemory.usedPages()
    expect(VirtualMemory.clone(root: root) == nil && Heap.currentBytes == forkHeap
        && VirtualMemory.usedPages() == forkPages,
        "fork rolls back already-retained mount paths when later mapping metadata allocation fails")
    expect(VirtualMemory.unmap(root: root, address: address + 4096, length: 4096)
        && !VirtualMemory.isMapped(root: root, address: address + 4096)
        && VirtualMemory.isMapped(root: root, address: address)
        && VirtualMemory.isMapped(root: root, address: address + 8192),
        "partial unmap succeeds after reclaiming one mapping metadata slot")
    expect(POSIXVFS.close(c, fd: fd) == 0 && unlink(c, "/tmp/mapping-limit") == 0,
        "mapping limit fixture retains inode after descriptor and name removal")
    VirtualMemory.destroy(root: root)
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap && VirtualMemory.usedPages() == pages,
        "exhausted mapping metadata, mount pins and file cache reclaim exact baselines")
}

func runMappingMountChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let c = POSIXVFS.createContext()!
    let root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x700000
    expect(mkdir(c, "/tmp/map-source") == 0 && mkdir(c, "/tmp/map-bound") == 0, "mapping mount fixture directories")
    let original = Int32(vopen(c, "/tmp/map-source/image", 0xc2))
    expect(original >= 0 && POSIXVFS.ftruncate(c, fd: original, length: 4096) == 0
        && POSIXVFS.fchmod(c, fd: original, mode: 0o4755) == 0, "mapping mount fixture privileged executable")
    let bound = path("/tmp/map-source") { source, sourceLength in
        path("/tmp/map-bound") { target, targetLength in
            Mounts.mount(c, source: source, sourceLength: sourceLength, target: target, targetLength: targetLength,
                filesystem: nil, filesystemLength: 0, flags: 0x1000, data: nil, dataLength: 0)
        }
    }
    expect(bound == 0, "bind mapped file view")
    let fd = Int32(vopen(c, "/tmp/map-bound/image", 2))
    let remounted = path("/tmp/map-bound") {
        Mounts.mount(c, source: nil, sourceLength: 0, target: $0, targetLength: $1,
            filesystem: nil, filesystemLength: 0, flags: 0x102b, data: nil, dataLength: 0)
    }
    expect(fd >= 0 && remounted == 0, "bind remount readonly nosuid noexec")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address, length: 4096,
        protection: 3, offset: 0, shared: true) == -30, "readonly mount rejects shared writable mapping through old fd")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address, length: 4096,
        protection: 5, offset: 0, shared: false) == -1, "noexec mount rejects executable private mapping")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address, length: 4096,
        protection: 1, offset: 0, shared: true) == 0, "readonly noexec mount permits read mapping")
    expect(VirtualMemory.protectStatus(root: root, address: address, length: 4096, protection: 3) == -13,
        "mprotect cannot upgrade shared mapping from readonly mount")
    expect(VirtualMemory.protectStatus(root: root, address: address, length: 4096, protection: 5) == -13,
        "mprotect cannot upgrade noexec file mapping")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address + 4096, length: 4096,
        protection: 3, offset: 0, shared: false) == 0, "readonly mount still permits private writable snapshot")
    expect(POSIXVFS.fchown(c, fd: fd, uid: 1000, gid: 1000) == -30,
        "readonly remount blocks ownership changes through existing fd")
    let lookup = path("/tmp/map-bound/image") { POSIXVFS.resolve(c, dirfd: -100, path: $0, length: $1) }
    var user = ProcessCredentials(); expect(user.setUID(1000) == 0, "nonroot execution fixture")
    let node = POSIXVFS.nodes![lookup.node]
    let executed = user.executing(mode: node.mode, uid: node.uid, gid: node.gid,
        suppressSetID: Mounts.flags(lookup.location) & Mounts.noSuid != 0)
    expect(executed.effectiveUID == 1000 && executed.permitted == 0, "actual nosuid mount metadata suppresses setuid transformation")
    VirtualMemory.destroy(root: root)
    expect(POSIXVFS.close(c, fd: fd) == 0 && POSIXVFS.close(c, fd: original) == 0,
        "close mapping mount descriptors")
    expect(path("/tmp/map-bound") { Mounts.unmount(c, target: $0, length: $1, flags: 0) } == 0,
        "mapping mount detaches after references released")
    expect(unlink(c, "/tmp/map-source/image") == 0 && unlink(c, "/tmp/map-source", directory: true) == 0
        && unlink(c, "/tmp/map-bound", directory: true) == 0, "mapping mount fixture cleanup")
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap && VirtualMemory.usedPages() == pages, "mount policy mapping tests reclaim all resources")
}
