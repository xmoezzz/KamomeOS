func runFixedMappingChecks() {
    let beforeHeap = Heap.currentBytes, beforePages = VirtualMemory.usedPages()
    let context = POSIXVFS.createContext()!, root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x9000000
    let fd = Int32(vopen(context, "/tmp/fixed-library", 0xc2))
    expect(fd >= 0 && POSIXVFS.ftruncate(context, fd: fd, length: 12288) == 0, "fixed-file fixture created")
    expect(write(context, fd, "ONE", offset: 0) == 3 && write(context, fd, "TWO", offset: 4096) == 3
        && write(context, fd, "THREE", offset: 8192) == 5, "fixed-file initialized pages")
    expect(VirtualMemory.mapAnonymous(root: root, address: address, length: 20480, protection: 3) == 0,
        "anonymous reservation for library segment replacement")
    expect(UserMemory.writeWord(root: root, address: address, value: 0x11)
        && UserMemory.writeWord(root: root, address: address + 16384, value: 0x22), "neighbors have live contents")
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address + 4096, length: 12288,
        protection: 1, offset: 0, shared: false, fixed: true) == 0, "private file MAP_FIXED replaces only middle reservation")
    expect(UserMemory.readWord(root: root, address: address) == 0x11
        && UserMemory.readWord(root: root, address: address + 16384) == 0x22
        && UserMemory.readWord(root: root, address: address + 4096) == 0x454e4f,
        "replacement has file bytes and preserves both outside ranges")
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address + 4096, length: 4096,
        protection: 3, offset: 4096, shared: false, fixed: true, noReplace: true) == -17,
        "file MAP_FIXED_NOREPLACE reports existing anonymous/file occupancy")
    expect(VirtualMemory.protectStatus(root: root, address: address + 4096, length: 4096, protection: 3) == 0
        && UserMemory.writeWord(root: root, address: address + 4096, value: 0x77)
        && read(context, fd, 3, offset: 0).1 == "ONE", "private file relocation writes remain isolated")
    let child = VirtualMemory.clone(root: root)!
    expect(UserMemory.writeWord(root: child, address: address + 4096, value: 0x88)
        && UserMemory.readWord(root: root, address: address + 4096) == 0x77, "fork retains private replacement isolation")
    VirtualMemory.destroy(root: child)
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address + 8192, length: 4096,
        protection: 3, offset: 4096, shared: true, fixed: true) == 0, "shared fixed mapping splits an old file mapping")
    expect(UserMemory.writeWord(root: root, address: address + 8192, value: 0x59)
        && read(context, fd, 1, offset: 4096).1 == "Y", "shared replacement aliases real file backing")
    let sharedChild = VirtualMemory.clone(root: root)!
    expect(VirtualMemory.translate(root: sharedChild, address: address + 8192)
        == VirtualMemory.translate(root: root, address: address + 8192), "fork shares fixed shared mapping")
    VirtualMemory.destroy(root: sharedChild)

    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(context, fd: fd)!].node)
    POSIXVFS.nodes![node].readOnly = true
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address + 12288, length: 4096,
        protection: 3, offset: 0, shared: true, fixed: true) == -30, "readonly archive policy rejects writable fixed aliases")
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address + 12288, length: 4096,
        protection: 1, offset: 0, shared: true, fixed: true) == 0
        && VirtualMemory.protectStatus(root: root, address: address + 12288, length: 4096, protection: 3) == -13,
        "readonly file mapping cannot regain write through mprotect")
    POSIXVFS.nodes![node].readOnly = false

    let reservation = address + 0x100000
    expect(VirtualMemory.mapAnonymous(root: root, address: reservation, length: 12288, protection: 3) == 0
        && UserMemory.writeWord(root: root, address: reservation + 4096, value: 0xa5), "rollback target is an existing three-page VMA")
    let crowded = VirtualMemory.create()!
    var count = 0
    while count < 4096 && VirtualMemory.mapAnonymous(root: crowded,
        address: 0x2000000000 + UInt64(count) * 8192, length: 4096, protection: 0) == 0 { count += 1 }
    expect(count > 4000 && count < 4096, "exhaust interval metadata independently from physical pages")
    let crowdedPages = VirtualMemory.usedPages(), crowdedHeap = Heap.currentBytes
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: reservation + 4096, length: 4096,
        protection: 1, offset: 0, shared: false, fixed: true) == -12, "failed fixed replacement cannot allocate required old-VMA split")
    expect(UserMemory.readWord(root: root, address: reservation + 4096) == 0xa5
        && VirtualMemory.usedPages() == crowdedPages && Heap.currentBytes == crowdedHeap,
        "failed preparation preserves old bytes and reclaims staged pages, tables and mapping leases")
    VirtualMemory.destroy(root: crowded)
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: reservation + 4096, length: 4096,
        protection: 1, offset: 0, shared: false, fixed: true) == 0, "same fixed replacement succeeds after metadata is released")
    expect(unlink(context, "/tmp/fixed-library") == 0 && POSIXVFS.close(context, fd: fd) == 0,
        "all fixed mappings hold the actual unlinked inode")
    VirtualMemory.destroy(root: root)
    POSIXVFS.destroyContext(context)
    expect(VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap,
        "fixed mappings return exact file cache, inode, mount, VMA and page ownership")
    runSharedDevicePageChecks()
}

private func runSharedDevicePageChecks() {
    let before = VirtualMemory.usedPages(), heap = Heap.currentBytes
    let context = POSIXVFS.createContext()!
    expect(path("/tmp/mapped-device") { POSIXVFS.mknodAt(context, dirfd: -100, path: $0, length: $1,
        mode: 0o20666, device: 0x103) } == 0, "shared driver mapping has a real character-device inode")
    let fd = Int32(vopen(context, "/tmp/mapped-device"))
    let location = Mounts.description(POSIXVFS.openIndex(context, fd: fd)!)
    let node = Int(location.node), serial = POSIXVFS.nodes![Int(location.node)].serial
    let owner = VirtualMemory.allocateSharedPage()!
    let other = VirtualMemory.allocateSharedPage()!
    let third = VirtualMemory.allocateSharedPage()!
    let frames = [owner, other, third]
    let root = VirtualMemory.create()!, address = VirtualMemory.userBase + 0xa000000
    let mapped = frames.withUnsafeBufferPointer {
        VirtualMemory.mapSharedPages(root: root, address: address, pages: $0.baseAddress!, count: $0.count,
            protection: 1, mayWrite: false, location: location)
    }
    expect(mapped == 0 && VirtualMemory.pageReferences(owner) == 2, "device owner and readonly user alias each hold a page reference")
    expect(VirtualMemory.protectStatus(root: root, address: address, length: 12288, protection: 3) == -13
        && VirtualMemory.protectStatus(root: root, address: address, length: 12288, protection: 5) == -13,
        "device aliases cannot gain unauthorized write or any execute access")
    let child = VirtualMemory.clone(root: root)!
    expect(VirtualMemory.translate(root: child, address: address) == owner && VirtualMemory.pageReferences(owner) == 3,
        "fork shares genuine driver pages without copying")
    expect(VirtualMemory.unmap(root: root, address: address + 4096, length: 4096)
        && unlink(context, "/tmp/mapped-device") == 0 && POSIXVFS.close(context, fd: fd) == 0,
        "partial device unmap splits its inode/mount lease before unlink and fd close")
    expect(POSIXVFS.nodes![node].serial == serial && POSIXVFS.nodes![node].references == 3,
        "two parent intervals and the cloned interval retain the actual unlinked device inode")
    VirtualMemory.releaseSharedPage(owner); VirtualMemory.releaseSharedPage(other); VirtualMemory.releaseSharedPage(third)
    VirtualMemory.destroy(root: root)
    expect(VirtualMemory.pageReferences(owner) == 1 && VirtualMemory.translate(root: child, address: address) == owner,
        "last child mapping remains live after driver and parent references close")
    VirtualMemory.destroy(root: child)
    expect(POSIXVFS.nodes![node].kind == 0, "final device mapping releases its unlinked inode")
    POSIXVFS.destroyContext(context)
    expect(VirtualMemory.usedPages() == before && Heap.currentBytes == heap,
        "device page mappings, inode/mount leases and page tables fully reclaim")
}
