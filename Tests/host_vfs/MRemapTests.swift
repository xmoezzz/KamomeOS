// Actual VM/VFS checks for shared-file mremap: backing identity, transactional
// growth/movement, permissions, EOF, mount lifetime and exact resource recovery.
func runMRemapChecks() {
    runMRemapInPlaceChecks()
    runMRemapMovedPoolChecks()
    runMRemapReadonlyMountChecks()
    runMRemapAllocationFailureChecks()
}

private func runMRemapInPlaceChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let context = POSIXVFS.createContext()!, root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x1a000000
    let fd = Int32(path("mremap-in-place") { POSIXVFS.memoryCreate(context, name: $0, length: $1, flags: 3) })
    expect(fd >= 0 && POSIXVFS.ftruncate(context, fd: fd, length: 4096) == 0,
        "mremap creates the original one-page memfd pool")
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address,
        length: 4096, protection: 3, offset: 0, shared: true) == 0,
        "mremap maps the real shared pool before client growth")
    let first = VirtualMemory.translate(root: root, address: address, write: true)!
    expect(UserMemory.writeWord(root: root, address: address, value: 0x1122334455667788),
        "mremap original server mapping contains live client data")
    expect(POSIXVFS.ftruncate(context, fd: fd, length: 8192) == 0,
        "mremap client grows the backing file before pool resize")
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(context, fd: fd)!].node)
    let second = POSIXVFS.memoryBackingPage(node: node, page: 1, allocate: false)!
    let beforePages = VirtualMemory.usedPages(), beforeHeap = Heap.currentBytes
    let beforeReferences = POSIXVFS.nodes![node].references
    expect(VirtualMemory.remap(root: root, address: address, oldLength: 4091,
        newLength: 4101, flags: 0, newAddress: UInt64.max) == Int64(address),
        "mremap rounds byte lengths, grows in place and ignores the fifth argument without FIXED")
    expect(VirtualMemory.translate(root: root, address: address) == first
        && VirtualMemory.translate(root: root, address: address + 4096) == second
        && UserMemory.readWord(root: root, address: address) == 0x1122334455667788
        && UserMemory.readWord(root: root, address: address + 4096) == 0,
        "mremap growth keeps original backing identity and exposes the zero-filled new file page")
    expect(VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap
        && POSIXVFS.nodes![node].references == beforeReferences + 1,
        "mremap in-place growth adds exactly one leaf inode owner without duplicate backing")
    let equalPages = VirtualMemory.usedPages(), equalRefs = POSIXVFS.nodes![node].references
    expect(VirtualMemory.remap(root: root, address: address, oldLength: 4097,
        newLength: 8191, flags: 1) == Int64(address)
        && VirtualMemory.usedPages() == equalPages && POSIXVFS.nodes![node].references == equalRefs,
        "mremap equal rounded lengths preserve every mapping owner")
    expect(VirtualMemory.remap(root: root, address: address, oldLength: 8191,
        newLength: 17, flags: 0) == Int64(address)
        && VirtualMemory.translate(root: root, address: address) == first
        && !VirtualMemory.isMapped(root: root, address: address + 4096),
        "mremap shrink removes the rounded tail while preserving the first file frame")
    expect(POSIXVFS.close(context, fd: fd) == 0, "mremap closes the memfd while its remaining map stays live")
    expect(UserMemory.readWord(root: root, address: address) == 0x1122334455667788,
        "mremap remaining leaf owns closed memfd data")
    VirtualMemory.destroy(root: root)
    expect(POSIXVFS.nodes![node].kind == 0, "mremap last memfd mapping releases the anonymous inode")
    POSIXVFS.destroyContext(context)
    expect(VirtualMemory.usedPages() == pages && Heap.currentBytes == heap,
        "mremap in-place, equal-size and shrink paths recover exact pages and heap")
}

private func runMRemapMovedPoolChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let context = POSIXVFS.createContext()!, root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x1b000000
    let alias = address + 0x400000
    let fd = Int32(path("mremap-moved") { POSIXVFS.memoryCreate(context, name: $0, length: $1, flags: 3) })
    expect(fd >= 0 && POSIXVFS.ftruncate(context, fd: fd, length: 12288) == 0,
        "mremap moved pool has an existing nonzero file offset")
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address,
        length: 8192, protection: 3, offset: 4096, shared: true) == 0,
        "mremap maps file pages one and two, not file offset zero")
    expect(VirtualMemory.mapAnonymous(root: root, address: address + 8192, length: 4096, protection: 3) == 0
        && UserMemory.writeWord(root: root, address: address + 8192, value: 0xa1b2c3d4),
        "mremap adjacent occupied mapping forces a real MAYMOVE path")
    expect(UserMemory.writeWord(root: root, address: address, value: 0x3132333435363738)
        && UserMemory.writeWord(root: root, address: address + 4096, value: 0x4142434445464748),
        "mremap prepares distinct contents in both original pages")
    let first = VirtualMemory.translate(root: root, address: address)!
    let second = VirtualMemory.translate(root: root, address: address + 4096)!
    let child = VirtualMemory.clone(root: root)!
    expect(POSIXVFS.ftruncate(context, fd: fd, length: 20480) == 0
        && POSIXVFS.mapMemoryFile(context, fd: fd, root: child, address: alias,
            length: 20480, protection: 3, offset: 0, shared: true) == 0,
        "mremap independent client alias exposes the complete enlarged pool")
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(context, fd: fd)!].node)
    let serial = POSIXVFS.nodes![node].serial
    expect(POSIXVFS.close(context, fd: fd) == 0, "mremap can operate after the original fd is closed")
    let beforeHeap = Heap.currentBytes, beforePages = VirtualMemory.usedPages()
    let beforeRefs = POSIXVFS.nodes![node].references
    expect(VirtualMemory.remap(root: root, address: address, oldLength: 4097,
        newLength: 12289, flags: 0) == -12,
        "mremap cannot grow through an occupied neighbor without MAYMOVE")
    expect(VirtualMemory.translate(root: root, address: address) == first
        && VirtualMemory.translate(root: root, address: address + 4096) == second
        && UserMemory.readWord(root: root, address: address + 8192) == 0xa1b2c3d4
        && VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap
        && POSIXVFS.nodes![node].references == beforeRefs,
        "mremap collision failure leaves both mappings, data and ownership unchanged")
    for flags in [UInt64(8), UInt64.max] {
        expect(VirtualMemory.remap(root: root, address: address, oldLength: 8192,
            newLength: 16384, flags: flags) == -22, "mremap rejects unknown flags without mutation")
    }
    for flags in [UInt64(2), UInt64(4)] {
        expect(VirtualMemory.remap(root: root, address: address, oldLength: 8192,
            newLength: 16384, flags: flags) == -22, "mremap FIXED/DONTUNMAP require MAYMOVE")
    }
    for flags in [UInt64(3), UInt64(5)] {
        expect(VirtualMemory.remap(root: root, address: address, oldLength: 8192,
            newLength: 16384, flags: flags, newAddress: alias + 0x1000000) == -95,
            "mremap explicitly rejects supported-flag combinations whose operation is not implemented")
    }
    expect(VirtualMemory.remap(root: root, address: address, oldLength: 0, newLength: 4096, flags: 0) == -22
        && VirtualMemory.remap(root: root, address: address, oldLength: 0, newLength: 4096, flags: 1) == -95
        && VirtualMemory.remap(root: root, address: address + 1, oldLength: 8192, newLength: 16384, flags: 1) == -22
        && VirtualMemory.remap(root: root, address: address, oldLength: 8192, newLength: 0, flags: 1) == -22
        && VirtualMemory.remap(root: root, address: address, oldLength: UInt64.max, newLength: 16384, flags: 1) == -22
        && VirtualMemory.remap(root: root, address: address, oldLength: 8192, newLength: UInt64.max, flags: 1) == -22,
        "mremap validates zero, alignment and overflow without dereferencing an invalid range")
    expect(VirtualMemory.remap(root: root, address: VirtualMemory.kernelRAMStart,
        oldLength: 4096, newLength: 8192, flags: 1) == -22
        && VirtualMemory.remap(root: root, address: VirtualMemory.userEnd - 4096,
            oldLength: 8192, newLength: 8192, flags: 1) == -22
        && VirtualMemory.remap(root: root, address: alias + 0x800000,
            oldLength: 4096, newLength: 8192, flags: 1) == -14
        && VirtualMemory.remap(root: root, address: address + 8192,
            oldLength: 4096, newLength: 8192, flags: 1) == -95,
        "mremap rejects privileged/bounded ranges, actual holes and unsupported anonymous movement")
    expect(VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap
        && POSIXVFS.nodes![node].references == beforeRefs,
        "mremap unsupported and invalid requests preserve every resource owner")
    let result = VirtualMemory.remap(root: root, address: address, oldLength: 4097, newLength: 12289, flags: 1)
    expect(result > 0 && result != Int64(address), "mremap MAYMOVE actually relocates the enlarged pool")
    let moved = UInt64(result)
    expect(!VirtualMemory.isMapped(root: root, address: address)
        && !VirtualMemory.isMapped(root: root, address: address + 4096)
        && UserMemory.readWord(root: root, address: address + 8192) == 0xa1b2c3d4,
        "mremap removes only the old interval and preserves the occupied neighbor")
    expect(VirtualMemory.translate(root: root, address: moved) == first
        && VirtualMemory.translate(root: root, address: moved + 4096) == second
        && VirtualMemory.translate(root: root, address: moved + 8192)
            == VirtualMemory.translate(root: child, address: alias + 12288)
        && VirtualMemory.translate(root: root, address: moved + 12288)
            == VirtualMemory.translate(root: child, address: alias + 16384)
        && POSIXVFS.nodes![node].serial == serial,
        "mremap keeps the same inode, original frames and contiguous nonzero-offset backing pages")
    expect(UserMemory.readWord(root: root, address: moved + 8192) == 0
        && UserMemory.writeWord(root: child, address: address, value: 0x51525354)
        && UserMemory.readWord(root: root, address: moved) == 0x51525354
        && UserMemory.writeWord(root: root, address: moved + 12288, value: 0x61626364)
        && UserMemory.readWord(root: child, address: alias + 16384) == 0x61626364,
        "mremap preserves fork visibility and real bidirectional sharing in the new tail")
    VirtualMemory.destroy(root: root)
    expect(POSIXVFS.nodes![node].serial == serial
        && UserMemory.readWord(root: child, address: alias + 16384) == 0x61626364,
        "mremap parent teardown does not invalidate the independent client alias")
    VirtualMemory.destroy(root: child)
    expect(POSIXVFS.nodes![node].kind == 0, "mremap final fork/client alias reclaims the closed inode")
    POSIXVFS.destroyContext(context)
    expect(VirtualMemory.usedPages() == pages && Heap.currentBytes == heap,
        "mremap forced move and rejected requests recover exact pages and heap")
}

private func runMRemapReadonlyMountChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let context = POSIXVFS.createContext()!, root = VirtualMemory.create()!
    let directory = "/tmp/mremap-mount", filename = directory + "/pool"
    let address = VirtualMemory.userBase + 0x1c000000
    expect(mkdir(context, directory) == 0, "mremap mountpoint fixture")
    let mounted = path(directory) { target, length in
        path("tmpfs") { filesystem, filesystemLength in
            Mounts.mount(context, source: nil, sourceLength: 0, target: target, targetLength: length,
                filesystem: filesystem, filesystemLength: filesystemLength, flags: 8,
                data: nil, dataLength: 0)
        }
    }
    expect(mounted == 0, "mremap creates an actual noexec tmpfs mount")
    let writer = Int32(vopen(context, filename, 0xc2)), reader = Int32(vopen(context, filename))
    expect(writer >= 0 && reader >= 0 && POSIXVFS.ftruncate(context, fd: writer, length: 4096) == 0
        && write(context, writer, "Q", offset: 0) == 1, "mremap readonly file with an EOF reservation")
    expect(POSIXVFS.mapMemoryFile(context, fd: reader, root: root, address: address,
        length: 8192, protection: 1, offset: 0, shared: true) == 0
        && VirtualMemory.fileFault(root: root, address: address + 4096),
        "mremap tracks a readonly invalid EOF leaf before growth")
    expect(POSIXVFS.close(context, fd: reader) == 0, "mremap drops the readonly descriptor owner")
    expect(VirtualMemory.remap(root: root, address: address, oldLength: 8192,
        newLength: 16384, flags: 0) == Int64(address), "mremap can enlarge an EOF-reserved shared file interval")
    expect(VirtualMemory.fileFault(root: root, address: address + 4096)
        && VirtualMemory.fileFault(root: root, address: address + 12288)
        && !VirtualMemory.validate(root: root, address: address, length: 1, write: true)
        && VirtualMemory.protectStatus(root: root, address: address, length: 16384, protection: 3) == -13
        && VirtualMemory.protectStatus(root: root, address: address, length: 16384, protection: 5) == -13,
        "mremap retains EOF faults and readonly/noexec permission ceilings on every new leaf")
    expect(POSIXVFS.ftruncate(context, fd: writer, length: 12288) == 0
        && UserMemory.readWord(root: root, address: address + 8192) == 0
        && VirtualMemory.fileFault(root: root, address: address + 12288),
        "mremap enlarged interval participates in later actual ftruncate regrowth")
    let child = VirtualMemory.clone(root: root)!
    expect(unlink(context, filename) == 0 && POSIXVFS.close(context, fd: writer) == 0,
        "mremap inode and mount survive unlink and final fd close")
    expect(path(directory) { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == -16,
        "mremap mapping and fork hold a real busy mount lease")
    VirtualMemory.destroy(root: root)
    expect(UserMemory.readWord(root: child, address: address) == 81
        && path(directory) { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == -16,
        "mremap fork retains file bytes and mount after parent destruction")
    VirtualMemory.destroy(root: child)
    expect(path(directory) { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == 0
        && unlink(context, directory, directory: true) == 0,
        "mremap final mapping releases the mount and unlinked inode")
    POSIXVFS.destroyContext(context)
    expect(VirtualMemory.usedPages() == pages && Heap.currentBytes == heap,
        "mremap readonly EOF and mount lifetime checks recover exact pages and heap")
}

private func runMRemapAllocationFailureChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let context = POSIXVFS.createContext()!, root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x1d000000
    let filename = "/tmp/mremap-allocation-failure"
    let fd = Int32(vopen(context, filename, 0xc2))
    expect(fd >= 0 && POSIXVFS.ftruncate(context, fd: fd, length: 9 * 4096) == 0
        && write(context, fd, "ORIGINAL", offset: 0) == 8
        && POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address,
            length: 4096, protection: 3, offset: 0, shared: true) == 0,
        "mremap allocation fixture has a real ordinary shared cache")
    let physical = VirtualMemory.translate(root: root, address: address)!
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(context, fd: fd)!].node)
    let beforeHeap = Heap.currentBytes, beforePages = VirtualMemory.usedPages()
    let beforeRefs = POSIXVFS.nodes![node].references
    Heap.failAfter = 0
    let failed = VirtualMemory.remap(root: root, address: address, oldLength: 4096,
        newLength: 9 * 4096, flags: 1)
    Heap.failAfter = -1
    expect(failed == -12 && VirtualMemory.translate(root: root, address: address) == physical
        && !VirtualMemory.isMapped(root: root, address: address + 4096)
        && read(context, fd, 8, offset: 0).1 == "ORIGINAL"
        && POSIXVFS.nodes![node].references == beforeRefs
        && VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap,
        "mremap real cache-allocation failure preserves original data, PTEs, inode refs and resources")
    expect(VirtualMemory.remap(root: root, address: address, oldLength: 4096,
        newLength: 9 * 4096, flags: 0) == Int64(address)
        && VirtualMemory.translate(root: root, address: address) == physical
        && UserMemory.readWord(root: root, address: address + 8 * 4096) == 0,
        "mremap retry after allocation failure succeeds without corrupting shared cache ownership")
    expect(unlink(context, filename) == 0 && POSIXVFS.close(context, fd: fd) == 0,
        "mremap allocation fixture drops pathname and descriptor")
    VirtualMemory.destroy(root: root)
    POSIXVFS.destroyContext(context)
    expect(VirtualMemory.usedPages() == pages && Heap.currentBytes == heap,
        "mremap allocation failure and successful retry recover exact pages and heap")
}
