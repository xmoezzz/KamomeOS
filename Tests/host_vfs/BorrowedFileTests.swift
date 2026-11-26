func runBorrowedFileChecks() {
    let beforeHeap = Heap.currentBytes, beforePages = VirtualMemory.usedPages()
    let context = POSIXVFS.createContext()!, root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0xb000000
    let directory = "/tmp/borrowed-file-mount"
    expect(!POSIXVFS.configureNodeCapacity(4096), "VFS capacity cannot change after its tables are initialized")
    let deviceHeap = Heap.currentBytes, devicePages = VirtualMemory.usedPages()
    expect(GraphicsDevices.initialize() && !VirtioGPU.present && VirtioInput.count == 0,
        "missing graphics/input hardware is a successful serial-only initialization")
    expect(stat(context, "/dev/fb0") == -2 && stat(context, "/dev/input") == -2
        && Heap.currentBytes == deviceHeap && VirtualMemory.usedPages() == devicePages,
        "absent hardware publishes no dummy device nodes and consumes no DMA pages")
    expect(mkdir(context, directory) == 0 && path(directory) { target, length in path("tmpfs") {
        Mounts.mount(context, source: nil, sourceLength: 0, target: target, targetLength: length,
            filesystem: $0, filesystemLength: $1, flags: 0, data: nil, dataLength: 0)
    } } == 0, "independent tmpfs owns borrowed archive inode lifetime")

    // This is genuine host-owned memory outside the instrumented kernel heap.
    // Incorrect final Heap.deallocate triggers its invalid-free assertion.
    let externalSize = POSIXVFS.maximumFileBytes + 4096
    let external = UnsafeMutableRawPointer.allocate(byteCount: externalSize, alignment: 4096)
    external.initializeMemory(as: UInt8.self, repeating: 0, count: externalSize)
    external.storeBytes(of: UInt64(0x4142434445464748), as: UInt64.self)
    external.storeBytes(of: UInt32(0x5a030201), toByteOffset: 4096, as: UInt32.self)
    external.storeBytes(of: UInt64(0x8877665544332211), toByteOffset: 63 * 4096, as: UInt64.self)
    external.storeBytes(of: UInt64(0x1122334455667788), toByteOffset: externalSize - 4096, as: UInt64.self)
    let bytes = UnsafePointer(external.assumingMemoryBound(to: UInt8.self))
    let installHeap = Heap.currentBytes
    expect(path(directory + "/archive") {
        POSIXVFS.installBorrowedFile(path: $0, length: $1, bytes: bytes, count: externalSize)
    } && Heap.currentBytes == installHeap, "large immutable archive installation allocates no file-data copy")
    let fd = Int32(vopen(context, directory + "/archive"))
    expect(fd >= 0, "open borrowed archive read-only")
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(context, fd: fd)!].node)
    let serial = POSIXVFS.nodes![node].serial
    expect(POSIXVFS.nodes![node].borrowedData && POSIXVFS.nodes![node].readOnly
        && POSIXVFS.nodes![node].data == external.assumingMemoryBound(to: UInt8.self)
        && POSIXVFS.nodes![node].size == externalSize, "borrowed inode retains the actual permanent source pointer and size")
    expect(!path(directory + "/archive") {
        POSIXVFS.installBorrowedFile(path: $0, length: $1, bytes: bytes, count: 8)
    } && !POSIXVFS.installFile(path: "/tmp/borrowed-file-mount/archive", bytes: bytes, count: 8),
        "boot installers cannot replace an existing borrowed executable or mapping source")
    expect(vopen(context, directory + "/archive", 2) == -30
        && vopen(context, directory + "/archive", 0x202) == -30
        && path(directory + "/archive") { POSIXVFS.truncate(context, path: $0, length: $1, size: 0) } == -30
        && unlink(context, directory + "/archive") == -30,
        "archive write, truncate and unlink respect immutable inode policy")
    expect(read(context, fd, 8, offset: 0).1 == "HGFEDCBA", "read borrowed source bytes without materializing its full length")

    // Leave exactly enough physical memory for this private image and its two
    // page-table levels. A redundant immutable-file cache would make the same
    // real map fail with ENOMEM. The held frames are normal VM pool owners.
    let imagePages = 64
    let pressureBaseline = VirtualMemory.usedPages()
    let held = UnsafeMutablePointer<UInt64>.allocate(capacity: VirtualMemory.pageCount)
    let holdCount = VirtualMemory.pageCount - Int(pressureBaseline) - imagePages - 2
    var heldCount = 0
    while heldCount < holdCount, let physical = VirtualMemory.allocateSharedPage() {
        held[heldCount] = physical
        heldCount += 1
    }
    expect(heldCount == holdCount, "immutable map pressure fixture holds real physical pool pages")
    let privateResult = POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address,
        length: UInt64(imagePages * 4096), protection: 3, offset: 0, shared: false)
    expect(privateResult == 0 && VirtualMemory.usedPages() == UInt64(VirtualMemory.pageCount)
        && UserMemory.readWord(root: root, address: address) == 0x4142434445464748
        && UserMemory.readWord(root: root, address: address + UInt64((imagePages - 1) * 4096)) == 0x8877665544332211,
        "borrowed private image maps under a one-copy physical budget and contains real source bytes")
    var emptyBacking = true
    for page in 0..<imagePages {
        if POSIXVFS.memoryBackingPage(node: node, page: page, allocate: false) != nil { emptyBacking = false }
    }
    expect(emptyBacking && VirtualMemory.residentPages(root: root) == UInt64(imagePages),
        "immutable private pages allocate no redundant regular-file cache frames")
    expect(VirtualMemory.unmap(root: root, address: address, length: UInt64(imagePages * 4096)),
        "private image pressure mapping releases its inode and mount leases")
    for index in 0..<heldCount { VirtualMemory.releaseSharedPage(held[index]) }
    held.deallocate()
    expect(VirtualMemory.usedPages() == pressureBaseline,
        "one-copy pressure mapping and held frames return exact physical ownership")

    expect(path(directory + "/short") {
        POSIXVFS.installBorrowedFile(path: $0, length: $1, bytes: bytes, count: 4099)
    }, "short borrowed inode ends within its immutable backing page")
    let shortFD = Int32(vopen(context, directory + "/short"))
    expect(shortFD >= 0 && POSIXVFS.mapMemoryFile(context, fd: shortFD, root: root, address: address,
        length: 12288, protection: 1, offset: 0, shared: false) == 0
        && UserMemory.readWord(root: root, address: address + 4096) == 0x030201,
        "direct private copy zeroes bytes after partial EOF instead of exposing adjacent archive data")
    expect(!VirtualMemory.validate(root: root, address: address + 8192, length: 1)
        && VirtualMemory.fileFault(root: root, address: address + 8192)
        && !VirtualMemory.handleDemandFault(root: root, address: address + 8192, access: 1),
        "immutable file pages wholly beyond EOF retain real SIGBUS classification")
    expect(POSIXVFS.close(context, fd: shortFD) == 0
        && VirtualMemory.unmap(root: root, address: address, length: 12288)
        && VirtualMemory.usedPages() == pressureBaseline,
        "partial-EOF private mapping cleanup preserves exact page ownership")

    runImmutablePrivateMappingChecks(context, fd: fd, node: node, address: address + 0x400000)

    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address,
        length: 4096, protection: 1, offset: UInt64(externalSize - 4096), shared: true) == 0
        && UserMemory.readWord(root: root, address: address) == 0x1122334455667788,
        "actual borrowed-file mapping reads beyond the writable-file 128 MiB limit")
    expect(VirtualMemory.protectStatus(root: root, address: address, length: 4096, protection: 3) == -13
        && POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address + 4096,
            length: 4096, protection: 3, offset: 0, shared: true) == -13,
        "read-only borrowed mappings cannot gain shared write access")
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: address + 4096,
        length: 4096, protection: 3, offset: 0, shared: false) == 0
        && UserMemory.readWord(root: root, address: address + 4096) == 0x4142434445464748
        && UserMemory.writeWord(root: root, address: address + 4096, value: 0x99)
        && external.load(as: UInt64.self) == 0x4142434445464748,
        "private relocation mapping is writable without modifying external archive bytes")
    expect(POSIXVFS.fsync(context, fd: fd) == 0 && external.load(as: UInt64.self) == 0x4142434445464748,
        "fsync never writes cache pages back to immutable external archive storage")
    let child = VirtualMemory.clone(root: root)!
    expect(UserMemory.readWord(root: child, address: address) == 0x1122334455667788
        && UserMemory.writeWord(root: child, address: address + 4096, value: 0xaa)
        && UserMemory.readWord(root: root, address: address + 4096) == 0x99,
        "fork keeps borrowed read-only aliases and isolated private relocation pages")
    expect(path(directory) { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == -16,
        "borrowed-file descriptors and mappings hold the real filesystem lease")
    expect(path(directory) { Mounts.unmount(context, target: $0, length: $1, flags: 2) } == 0
        && POSIXVFS.close(context, fd: fd) == 0 && vopen(context, directory + "/archive") == -2,
        "lazy detach and final fd close remove the pathname while mapped bytes remain live")
    VirtualMemory.destroy(root: root)
    expect(POSIXVFS.nodes![node].serial == serial && UserMemory.readWord(root: child, address: address) == 0x1122334455667788,
        "child mappings retain the detached borrowed inode until their last unmap")
    VirtualMemory.destroy(root: child)
    expect(POSIXVFS.nodes![node].kind == 0 && external.load(as: UInt64.self) == 0x4142434445464748
        && external.load(fromByteOffset: externalSize - 4096, as: UInt64.self) == 0x1122334455667788,
        "final detached filesystem teardown reclaims inode/cache without freeing external storage")
    external.deallocate()
    expect(unlink(context, directory, directory: true) == 0, "borrowed archive fixture mountpoint cleanup")
    POSIXVFS.destroyContext(context)
    expect(Heap.currentBytes == beforeHeap && VirtualMemory.usedPages() == beforePages,
        "borrowed-file cache, mapping/mount references and page tables return to exact baseline")
}

private func runImmutablePrivateMappingChecks(_ context: UnsafeMutablePointer<VFSContext>,
                                              fd: Int32, node: Int, address: UInt64) {
    let beforeHeap = Heap.currentBytes, beforePages = VirtualMemory.usedPages()
    let beforeReferences = POSIXVFS.nodes![node].references
    let first = VirtualMemory.create()!, second = VirtualMemory.create()!
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: first, address: address,
        length: 12288, protection: 5, offset: 0, shared: false) == 0,
        "immutable private executable image maps through real cache backing")
    let firstPhysical = (0..<3).map { VirtualMemory.translate(root: first, address: address + UInt64($0 * 4096))! }
    let secondBaseline = VirtualMemory.usedPages()
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: second, address: address,
        length: 12288, protection: 1, offset: 0, shared: false) == 0
        && VirtualMemory.usedPages() == secondBaseline + 2,
        "second private read-only process adds page tables but no duplicate image frames")
    var sameFrames = true
    for index in 0..<3 {
        if VirtualMemory.translate(root: second, address: address + UInt64(index * 4096)) != firstPhysical[index] {
            sameFrames = false
        }
    }
    expect(sameFrames && VirtualMemory.validateExecutable(root: first, address: address)
        && !VirtualMemory.validateExecutable(root: second, address: address)
        && !VirtualMemory.validate(root: first, address: address, length: 1, write: true),
        "shared immutable bytes retain each private mapping's independent RX/R permissions")
    var privateMapping = false
    _ = VirtualMemory.visitMappings(root: first) { start, end, protection, shared, inode, offset in
        if start == address && end == address + 12288 && protection == 5 && !shared && inode == node && offset == 0 {
            privateMapping = true
        }
        return true
    }
    expect(privateMapping, "immutable page reuse remains MAP_PRIVATE in mapping metadata")
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: second, address: address + 0x10000,
        length: 4096, protection: 1, offset: 0, shared: true) == 0
        && VirtualMemory.translate(root: second, address: address + 0x10000) == firstPhysical[0]
        && VirtualMemory.protectStatus(root: second, address: address + 0x10000, length: 4096, protection: 3) == -13,
        "genuine shared readonly alias reuses backing but can never become writable")

    let beforeFork = VirtualMemory.usedPages(), fork = VirtualMemory.clone(root: first)!
    // A root owns L1 + the low-MMIO L2, plus the image's user L2 and L3.
    expect(VirtualMemory.usedPages() == beforeFork + 4
        && VirtualMemory.translate(root: fork, address: address) == firstPhysical[0],
        "fork retains immutable private cache aliases and allocates only its page tables")
    let beforeFixed = VirtualMemory.usedPages()
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: first, address: address,
        length: 12288, protection: 5, offset: 0, shared: false, fixed: true) == 0
        && VirtualMemory.usedPages() == beforeFixed
        && VirtualMemory.translate(root: first, address: address) == firstPhysical[0],
        "loader-style fixed RX remap preserves shared physical image and exact ownership")
    expect(VirtualMemory.mapAnonymous(root: first, address: address + 12288,
        length: 8192, protection: 1) == 0, "protection transaction also covers a lazy anonymous neighbor")

    let planPages = VirtualMemory.usedPages(), planHeap = Heap.currentBytes
    Heap.failAfter = 0
    let planFailure = VirtualMemory.protectStatus(root: first, address: address, length: 16384, protection: 3)
    Heap.failAfter = -1
    expect(planFailure == -12 && VirtualMemory.usedPages() == planPages && Heap.currentBytes == planHeap
        && VirtualMemory.translate(root: first, address: address) == firstPhysical[0]
        && VirtualMemory.permissionFault(root: first, address: address + 12288, access: 2),
        "write-detachment plan allocation failure leaves file and anonymous permissions untouched")

    let held = UnsafeMutablePointer<UInt64>.allocate(capacity: VirtualMemory.pageCount)
    let holdCount = VirtualMemory.pageCount - Int(VirtualMemory.usedPages()) - 2
    var heldCount = 0
    while heldCount < holdCount, let physical = VirtualMemory.allocateSharedPage() {
        held[heldCount] = physical; heldCount += 1
    }
    expect(heldCount == holdCount, "write-detachment rollback fixture leaves only two real free frames")
    let pressurePages = VirtualMemory.usedPages(), pressureHeap = Heap.currentBytes
    let pressureReferences = POSIXVFS.nodes![node].references
    let backingReferences = firstPhysical.map { VirtualMemory.pageReferences($0) }
    expect(VirtualMemory.protectStatus(root: first, address: address, length: 16384, protection: 3) == -12,
        "three-page write upgrade reports ENOMEM after two successful staged copies")
    var unchanged = true
    for index in 0..<3 {
        let at = address + UInt64(index * 4096)
        if VirtualMemory.translate(root: first, address: at) != firstPhysical[index]
            || VirtualMemory.pageReferences(firstPhysical[index]) != backingReferences[index]
            || VirtualMemory.validate(root: first, address: at, length: 1, write: true) { unchanged = false }
    }
    expect(unchanged && VirtualMemory.usedPages() == pressurePages && Heap.currentBytes == pressureHeap
        && POSIXVFS.nodes![node].references == pressureReferences
        && VirtualMemory.validateExecutable(root: first, address: address)
        && VirtualMemory.permissionFault(root: first, address: address + 12288, access: 2),
        "partial preparation failure rolls back every copy, owner, permission and VMA change")
    for index in 0..<heldCount { VirtualMemory.releaseSharedPage(held[index]) }
    held.deallocate()

    expect(VirtualMemory.protectStatus(root: first, address: address, length: 16384, protection: 3) == 0
        && VirtualMemory.translate(root: first, address: address) != firstPhysical[0]
        && UserMemory.writeWord(root: first, address: address, value: 0xdecafbad)
        && UserMemory.readWord(root: second, address: address) == 0x4142434445464748
        && UserMemory.readWord(root: fork, address: address) == 0x4142434445464748
        && read(context, fd, 8, offset: 0).1 == "HGFEDCBA",
        "successful write upgrade isolates all private changes from other processes and archive bytes")
    expect(VirtualMemory.protectStatus(root: first, address: address, length: 4096, protection: 7) == -22
        && !VirtualMemory.validateExecutable(root: first, address: address),
        "write detachment preserves the kernel's W^X rule")
    expect(VirtualMemory.protectStatus(root: first, address: address, length: 4096, protection: 1) == 0,
        "modified private page can be downgraded to read-only")
    let detachedPhysical = VirtualMemory.translate(root: first, address: address)!
    let privateFork = VirtualMemory.clone(root: first)!
    expect(VirtualMemory.translate(root: privateFork, address: address) != detachedPhysical
        && UserMemory.readWord(root: privateFork, address: address) == 0xdecafbad,
        "fork still copies modified private pages after their read-only downgrade")
    Heap.failAfter = 0
    let ownUpgrade = VirtualMemory.protectStatus(root: privateFork, address: address, length: 4096, protection: 3)
    Heap.failAfter = -1
    expect(ownUpgrade == 0 && UserMemory.writeWord(root: privateFork, address: address, value: 0x1122)
        && UserMemory.readWord(root: first, address: address) == 0xdecafbad,
        "already-private page upgrades without a new copy and remains fork-isolated")
    VirtualMemory.destroy(root: privateFork)

    let noneAddress = address + 0x20000
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: first, address: noneAddress,
        length: 4096, protection: 0, offset: 0, shared: false) == 0
        && !VirtualMemory.validate(root: first, address: noneAddress, length: 1)
        && VirtualMemory.permissionFault(root: first, address: noneAddress, access: 1),
        "PROT_NONE immutable aliases remain inaccessible")
    expect(VirtualMemory.protectStatus(root: first, address: noneAddress, length: 4096, protection: 3) == 0
        && VirtualMemory.translate(root: first, address: noneAddress) != firstPhysical[0]
        && UserMemory.writeWord(root: first, address: noneAddress, value: 0xaabb)
        && UserMemory.readWord(root: second, address: address) == 0x4142434445464748,
        "PROT_NONE to WRITE detaches before any user access")

    let mountPath = "/tmp/borrowed-file-mount", noexecAddress = address + 0x30000
    expect(path(mountPath) { Mounts.mount(context, source: nil, sourceLength: 0,
        target: $0, targetLength: $1, filesystem: nil, filesystemLength: 0,
        flags: 32 | Mounts.noExec, data: nil, dataLength: 0) } == 0,
        "immutable sharing fixture remounts its real path noexec")
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: first, address: noexecAddress,
        length: 4096, protection: 1, offset: 0, shared: false) == 0
        && VirtualMemory.protectStatus(root: first, address: noexecAddress, length: 4096, protection: 5) == -13,
        "cached executable bytes do not bypass a new mapping's noexec mount policy")
    expect(path(mountPath) { Mounts.mount(context, source: nil, sourceLength: 0,
        target: $0, targetLength: $1, filesystem: nil, filesystemLength: 0,
        flags: 32, data: nil, dataLength: 0) } == 0,
        "immutable sharing fixture restores original mount flags")

    let shortFD = Int32(vopen(context, mountPath + "/short")), eofAddress = address + 0x40000
    expect(shortFD >= 0 && POSIXVFS.mapMemoryFile(context, fd: shortFD, root: second,
        address: eofAddress, length: 12288, protection: 1, offset: 0, shared: false) == 0
        && VirtualMemory.protectStatus(root: second, address: eofAddress, length: 12288, protection: 3) == 0
        && UserMemory.readWord(root: second, address: eofAddress + 4096) == 0x030201,
        "private write detachment preserves partial-EOF zero bytes")
    expect(!VirtualMemory.validate(root: second, address: eofAddress + 8192, length: 1, write: true)
        && VirtualMemory.fileFault(root: second, address: eofAddress + 8192, access: 2)
        && POSIXVFS.close(context, fd: shortFD) == 0,
        "detaching invalid EOF descriptors cannot turn SIGBUS into accessible zero memory")

    expect(VirtualMemory.unmap(root: first, address: noexecAddress, length: 4096),
        "remove final extra canonical alias before cache-owner reclamation")
    VirtualMemory.destroy(root: fork)
    VirtualMemory.destroy(root: second)
    expect(POSIXVFS.memoryBackingPage(node: node, page: 0, allocate: false) == nil
        && UserMemory.readWord(root: first, address: address) == 0xdecafbad
        && UserMemory.readWord(root: first, address: noneAddress) == 0xaabb,
        "last readonly alias evicts its unused canonical frame while private inode leases remain live")
    let fresh = VirtualMemory.create()!
    expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: fresh, address: address,
        length: 4096, protection: 1, offset: 0, shared: false) == 0
        && UserMemory.readWord(root: fresh, address: address) == 0x4142434445464748,
        "later readonly mapping repopulates canonical bytes from the immutable archive")
    VirtualMemory.destroy(root: fresh)
    VirtualMemory.destroy(root: first)
    expect(VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap
        && POSIXVFS.nodes![node].references == beforeReferences,
        "immutable private sharing, detach plans, cache owners and mount leases all reclaim exactly")
}
