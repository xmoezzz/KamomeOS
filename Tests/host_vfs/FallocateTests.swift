func fallocateStat(_ c: Context, _ fd: Int32) -> (Int64, Int64) {
    expect(POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0, "fallocate fixture fstat")
    return (statBuffer.load(fromByteOffset: 48, as: Int64.self),
            statBuffer.load(fromByteOffset: 64, as: Int64.self))
}

func runFallocateChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let c = POSIXVFS.createContext()!
    let directory = "/tmp/fallocate-native"
    expect(mkdir(c, directory) == 0, "fallocate fixture directory")
    let name = directory + "/file"
    let fd = Int32(vopen(c, name, 0xc2))
    expect(fd >= 0 && write(c, fd, "abcdef") == 6
        && POSIXVFS.seek(c, fd: fd, offset: 2, whence: 0) == 2, "fallocate fixture bytes and position")
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(c, fd: fd)!].node)
    let duplicate = Int32(POSIXVFS.dup(c, oldFD: fd))
    expect(duplicate >= 0 && POSIXVFS.fallocate(c, fd: duplicate, mode: 1, offset: 0, length: 12288) == 0,
        "KEEP_SIZE commits three real pages through a shared open description")
    var info = fallocateStat(c, fd)
    expect(info.0 == 6 && info.1 == 24 && POSIXVFS.nodes![node].capacity >= 12288
        && POSIXVFS.nodes![node].preallocatedLength == 12288,
        "KEEP_SIZE retains EOF while stat reports the committed storage")
    expect(read(c, fd, 6, offset: 0).1 == "abcdef" && read(c, fd, 1, offset: 6).0 == 0
        && POSIXVFS.seek(c, fd: duplicate, offset: 0, whence: 1) == 2,
        "reservation preserves file contents, EOF reads and all OFD offsets")
    var zero = true
    for index in 6..<12288 where POSIXVFS.nodes![node].data![index] != 0 { zero = false }
    expect(zero, "preallocated bytes have real zero-filled backing")
    let committedHeap = Heap.currentBytes
    Heap.failAfter = 0
    let grew = POSIXVFS.ftruncate(c, fd: fd, length: 8192)
    let wrote = write(c, fd, "Z", offset: 8191)
    Heap.failAfter = -1
    info = fallocateStat(c, fd)
    expect(grew == 0 && wrote == 1 && info.0 == 8192 && info.1 == 24
        && Heap.currentBytes == committedHeap,
        "growth and writes within a reservation succeed with every new heap allocation disabled")
    expect(POSIXVFS.ftruncate(c, fd: fd, length: 8192) == 0 && fallocateStat(c, fd).1 == 16,
        "same-size truncate releases the beyond-EOF reservation, matching Linux")
    expect(POSIXVFS.ftruncate(c, fd: fd, length: 6) == 0 && fallocateStat(c, fd).1 == 8
        && POSIXVFS.ftruncate(c, fd: fd, length: 0) == 0 && fallocateStat(c, fd).1 == 0,
        "shrinking truncate releases reserved pages through the new EOF")

    expect(write(c, fd, "base", offset: 0) == 4, "prepare atomic allocation failure")
    let old = POSIXVFS.nodes![node]
    let oldHeap = Heap.currentBytes
    Heap.failAfter = 0
    let failed = POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: 0, length: 65536)
    Heap.failAfter = -1
    let after = POSIXVFS.nodes![node]
    expect(failed == -28 && after.data == old.data && after.size == old.size
        && after.capacity == old.capacity && after.preallocatedLength == old.preallocatedLength
        && after.modified == old.modified && after.changed == old.changed
        && Heap.currentBytes == oldHeap && read(c, fd, 4, offset: 0).1 == "base"
        && POSIXVFS.seek(c, fd: fd, offset: 0, whence: 1) == 2,
        "failed physical heap reservation preserves bytes, pointer, metadata, quota promise and offset")
    expect(POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: -1, length: 1) == -22
        && POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: 0, length: 0) == -22
        && POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: 0, length: -1) == -22,
        "negative offsets and nonpositive lengths are EINVAL")
    expect(POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: Int64.max, length: 1) == -27
        && POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: 0, length: Int64.max) == -27
        && POSIXVFS.fallocate(c, fd: fd, mode: 1, offset: Int64(POSIXVFS.maximumFileBytes), length: 1) == -27,
        "overflow and the real ordinary-file ceiling fail before allocation")
    for mode: UInt32 in [2, 3, 8, 16, 32, 0x80000000] {
        expect(POSIXVFS.fallocate(c, fd: fd, mode: mode, offset: 0, length: 4096) == -95,
            "unimplemented extent operations never report successful allocation")
    }
    let readonly = Int32(vopen(c, name))
    let pathOnly = Int32(vopen(c, name, POSIXVFS.pathFlag))
    expect(POSIXVFS.fallocate(c, fd: -1, mode: 0, offset: 0, length: 1) == -9
        && POSIXVFS.fallocate(c, fd: readonly, mode: 0, offset: 0, length: 1) == -9
        && POSIXVFS.fallocate(c, fd: pathOnly, mode: 0, offset: 0, length: 1) == -9,
        "fallocate requires an actual writable non-O_PATH file description")
    expect(POSIXVFS.close(c, fd: readonly) == 0 && POSIXVFS.close(c, fd: pathOnly) == 0,
        "close allocation-policy descriptors")
    expect(POSIXVFS.pipe2(c, flags: 0, output: pipeBuffer) == 0
        && POSIXVFS.fallocate(c, fd: pipeBuffer[1], mode: 0, offset: 0, length: 1) == -29,
        "writable pipes reject allocation with ESPIPE")
    expect(POSIXVFS.close(c, fd: pipeBuffer[0]) == 0 && POSIXVFS.close(c, fd: pipeBuffer[1]) == 0,
        "allocation pipe fixture cleanup")
    expect(POSIXVFS.fallocate(c, fd: 1, mode: 0, offset: 0, length: 1) == -19,
        "the real writable terminal descriptor rejects allocation with ENODEV")
    let memfd = Int32(path("fallocate-native") { POSIXVFS.memoryCreate(c, name: $0, length: $1, flags: 3) })
    expect(memfd >= 0 && POSIXVFS.fallocate(c, fd: memfd, mode: 0, offset: 0, length: 4096) == -95
        && POSIXVFS.fallocate(c, fd: memfd, mode: 1, offset: 0, length: 4096) == -95
        && fallocateStat(c, memfd).0 == 0 && POSIXVFS.close(c, fd: memfd) == 0,
        "unsupported memfd reservation stays explicit and does not modify size or bypass seals")

    let kdeBytes: Int64 = 16_875_624
    expect(POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: 0, length: kdeBytes) == 0
        && POSIXVFS.nodes![node].capacity == 16_879_616
        && POSIXVFS.nodes![node].preallocatedLength == 16_879_616,
        "the actual KDE cache request commits its rounded 4121 pages without a 16 MiB ceiling")
    Heap.failAfter = 0
    let lastWrite = write(c, fd, "K", offset: kdeBytes - 1)
    Heap.failAfter = -1
    expect(lastWrite == 1 && read(c, fd, 4, offset: 0).1 == "base"
        && read(c, fd, 1, offset: kdeBytes - 2).1 == "\0"
        && read(c, fd, 1, offset: kdeBytes - 1).1 == "K"
        && POSIXVFS.seek(c, fd: duplicate, offset: 0, whence: 1) == 2,
        "real large allocation preserves original bytes, zero extension, final-byte writes and position")
    expect(unlink(c, name) == 0 && POSIXVFS.close(c, fd: duplicate) == 0
        && POSIXVFS.close(c, fd: fd) == 0, "last unlinked description releases the contiguous commitment")

    let replacement = Int32(vopen(c, directory + "/replacement", 0xc2))
    expect(replacement >= 0 && POSIXVFS.fallocate(c, fd: replacement, mode: 1, offset: 0, length: 8192) == 0,
        "prepare installer replacement reservation")
    let byte: StaticString = "N"
    expect(POSIXVFS.installFile(path: "/tmp/fallocate-native/replacement", bytes: byte.utf8Start, count: 1),
        "boot installer replaces ordinary file bytes")
    let replacementNode = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(c, fd: replacement)!].node)
    expect(POSIXVFS.nodes![replacementNode].preallocatedLength == 0
        && fallocateStat(c, replacement).0 == 1 && fallocateStat(c, replacement).1 == 1,
        "installer replacement clears the old preallocation promise")
    expect(POSIXVFS.close(c, fd: replacement) == 0 && unlink(c, directory + "/replacement") == 0,
        "replacement fixture cleanup")
    runFallocateMappingChecks(c, directory)
    runFallocateQuotaChecks(c, directory)
    expect(unlink(c, directory, directory: true) == 0, "remove fallocate fixture directory")
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap && VirtualMemory.usedPages() == pages,
        "fallocate, cache aliases, reservations and detached tmpfs return exact resource ownership")
}

func runFallocateMappingChecks(_ c: Context, _ directory: String) {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let fd = Int32(vopen(c, directory + "/mapped", 0xc2))
    expect(fd >= 0 && write(c, fd, "abcdef") == 6
        && POSIXVFS.fallocate(c, fd: fd, mode: 1, offset: 0, length: 12288) == 0,
        "mapped fallocate fixture and retained beyond-EOF storage")
    let root = VirtualMemory.create()!, address = VirtualMemory.userBase + 0x3b000000
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address, length: 12288,
        protection: 3, offset: 0, shared: true) == 0
        && POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address + 0x10000, length: 4096,
        protection: 3, offset: 0, shared: false) == 0, "map real shared and private file pages")
    let shared = VirtualMemory.translate(root: root, address: address, write: true)!
    let privatePage = VirtualMemory.translate(root: root, address: address + 0x10000, write: true)!
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(shared))!.pointee = 77
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(privatePage))!.pointee = 80
    expect(VirtualMemory.fileFault(root: root, address: address + 4096)
        && POSIXVFS.fallocate(c, fd: fd, mode: 1, offset: 4096, length: 4096) == 0
        && VirtualMemory.fileFault(root: root, address: address + 4096),
        "KEEP_SIZE retains genuine SIGBUS boundaries despite committed capacity")
    expect(POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: 4096, length: 4096) == 0
        && read(c, fd, 6, offset: 0).1 == "Mbcdef"
        && VirtualMemory.translate(root: root, address: address + 4096) != nil
        && VirtualMemory.fileFault(root: root, address: address + 8192)
        && UnsafePointer<UInt8>(bitPattern: UInt(privatePage))!.pointee == 80,
        "mode zero growth preserves dirty shared bytes, private copies and exact EOF validity")
    let second = VirtualMemory.translate(root: root, address: address + 4096, write: true)!
    expect(UnsafePointer<UInt64>(bitPattern: UInt(second))!.pointee == 0,
        "new shared page becomes visible with actual zero contents")
    let child = VirtualMemory.clone(root: root)!
    expect(VirtualMemory.translate(root: child, address: address) == shared,
        "fork retains shared file-frame ownership after preallocation")
    let before = Heap.currentBytes, frameCount = VirtualMemory.usedPages()
    Heap.failAfter = 0
    let failed = POSIXVFS.fallocate(c, fd: fd, mode: 0, offset: 0, length: 65536)
    Heap.failAfter = -1
    expect(failed == -28 && Heap.currentBytes == before && VirtualMemory.usedPages() == frameCount
        && VirtualMemory.translate(root: root, address: address) == shared
        && VirtualMemory.translate(root: child, address: address + 4096) == second
        && fallocateStat(c, fd).0 == 8192,
        "allocation failure preserves both roots, backing references and EOF")
    expect(unlink(c, directory + "/mapped") == 0
        && POSIXVFS.fallocate(c, fd: fd, mode: 1, offset: 0, length: 16384) == 0
        && POSIXVFS.close(c, fd: fd) == 0, "unlinked open file can reserve real space")
    VirtualMemory.destroy(root: root)
    expect(UnsafePointer<UInt8>(bitPattern: UInt(shared))!.pointee == 77,
        "child mapping keeps the unlinked preallocated inode alive")
    VirtualMemory.destroy(root: child)
    expect(Heap.currentBytes == heap && VirtualMemory.usedPages() == pages,
        "last mapped owner releases reservation, cache and private pages")
}

func runFallocateQuotaChecks(_ c: Context, _ directory: String) {
    let target = directory + "/quota"
    expect(mkdir(c, target) == 0, "preallocation tmpfs mountpoint")
    func mount(_ flags: UInt64 = 0, options: String = "") -> Int64 {
        path(target) { location, locationCount in path("tmpfs") { type, typeCount in path(options) { data, count in
            Mounts.mount(c, source: nil, sourceLength: 0, target: location, targetLength: locationCount,
                filesystem: type, filesystemLength: typeCount, flags: flags,
                data: count == 0 ? nil : data, dataLength: count)
        } } }
    }
    expect(mount(options: "size=12k") == 0, "mount a three-page filesystem quota")
    let first = Int32(vopen(c, target + "/first", 0xc2)), second = Int32(vopen(c, target + "/second", 0xc2))
    expect(first >= 0 && second >= 0 && write(c, first, "abcdef") == 6
        && POSIXVFS.fallocate(c, fd: first, mode: 1, offset: 0, length: 12288) == 0,
        "KEEP_SIZE consumes actual tmpfs quota past its six-byte EOF")
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(c, fd: first)!].node)
    let usage = Mounts.tmpfsStatistics(node: node, defaultBlocks: 100, availableBlocks: 100, availableInodes: 100)!
    expect(usage.0 == 3 && usage.1 == 0
        && POSIXVFS.fallocate(c, fd: second, mode: 0, offset: 0, length: 4096) == -28
        && fallocateStat(c, second).0 == 0 && fallocateStat(c, second).1 == 0,
        "statfs accounts reservations and another inode cannot spend their quota")
    expect(POSIXVFS.fallocate(c, fd: first, mode: 1, offset: 0, length: 12289) == -28
        && fallocateStat(c, first).0 == 6 && fallocateStat(c, first).1 == 24,
        "quota failure does not grow allocation metadata or EOF")
    expect(POSIXVFS.ftruncate(c, fd: first, length: 8192) == 0 && write(c, second, "x") == -28,
        "growth within a reservation retains its remaining quota commitment")
    expect(POSIXVFS.ftruncate(c, fd: first, length: 8192) == 0 && write(c, second, "x") == 1,
        "same-size truncate releases its unused quota for another file")
    expect(mount(33) == 0
        && POSIXVFS.fallocate(c, fd: first, mode: 0, offset: 0, length: 4096) == -30
        && mount(32) == 0, "preopened writable descriptors observe read-only mount policy")
    expect(unlink(c, target + "/first") == 0
        && POSIXVFS.fallocate(c, fd: second, mode: 1, offset: 0, length: 8192) == -28,
        "unlinked open inode retains its reserved quota")
    expect(POSIXVFS.close(c, fd: first) == 0
        && POSIXVFS.fallocate(c, fd: second, mode: 1, offset: 0, length: 12288) == 0,
        "last close releases quota for a real new reservation")
    expect(path(target) { Mounts.unmount(c, target: $0, length: $1, flags: 2) } == 0
        && POSIXVFS.fallocate(c, fd: second, mode: 0, offset: 0, length: 4096) == 0,
        "held file reserves storage on its actual lazily detached tmpfs")
    expect(POSIXVFS.close(c, fd: second) == 0 && unlink(c, target, directory: true) == 0,
        "last detached filesystem owner releases every file reservation")
}
