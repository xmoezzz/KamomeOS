func acquireExecutable(_ c: Context, _ name: String, dirfd: Int32 = -100,
                       flags: UInt32 = 0) -> (ExecutableFile?, Int64) {
    let bytes = Array(name.utf8) + [UInt8(0)]
    return bytes.withUnsafeBufferPointer {
        POSIXVFS.openExecutable(c, dirfd: dirfd, path: $0.baseAddress!, length: $0.count - 1, flags: flags)
    }
}

func runExecutableFileChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let c = POSIXVFS.createContext()!
    let base = "/tmp/executable-native"
    expect(mkdir(c, base) == 0, "executable lease fixture directory")
    let fd = Int32(vopen(c, base + "/program", 0x42, 0o755))
    expect(fd >= 0 && write(c, fd, "pinned executable bytes") == 23, "create executable contents")
    expect(acquireExecutable(c, base + "/program").1 == -26,
        "existing writable OFD prevents ordinary executable acquisition")
    expect(POSIXVFS.close(c, fd: fd) == 0, "close executable writer")
    let directory = Int32(vopen(c, base, POSIXVFS.pathFlag | 0x4000))
    let fileResult = acquireExecutable(c, "program", dirfd: directory)
    expect(fileResult.0 != nil && fileResult.1 == 0, "dirfd-relative executable acquisition")
    let file = fileResult.0!
    expect(POSIXVFS.nodes![file.node].executions == 1, "executable lease has explicit write-denial ownership")
    let beforeBytes = Heap.currentBytes
    Heap.failAfter = 0
    let ordinary = POSIXVFS.executableBytes(file)
    Heap.failAfter = -1
    expect(ordinary.0 != nil && ordinary.1 == 0 && ordinary.0!.allocation == nil
        && ordinary.0!.bytes == UnsafePointer(POSIXVFS.nodes![file.node].data!)
        && ordinary.0!.count == 23 && Heap.currentBytes == beforeBytes,
        "ordinary ELF bytes are borrowed without allocating or copying")
    ordinary.0!.release()
    expect(vopen(c, base + "/program", 1) == -26
        && vopen(c, base + "/program", 0x202) == -26
        && path(base + "/program") { POSIXVFS.truncate(c, path: $0, length: $1, size: 0) } == -26,
        "live ordinary executable rejects writable open, O_TRUNC and pathname truncate")
    let metadata = Int32(vopen(c, base + "/program", POSIXVFS.pathFlag | POSIXVFS.closeExecFlag))
    let fromFD = acquireExecutable(c, "", dirfd: metadata, flags: 0x1000)
    expect(fromFD.0?.serial == file.serial && POSIXVFS.nodes![file.node].executions == 2,
        "AT_EMPTY_PATH accepts an O_PATH CLOEXEC handle and adds an independent lease")
    POSIXVFS.releaseExecutable(fromFD.0!)
    expect(acquireExecutable(c, "", dirfd: metadata).1 == -2
        && acquireExecutable(c, "", dirfd: -2, flags: 0x1000).1 == -9
        && acquireExecutable(c, base + "/program", flags: 2).1 == -22
        && acquireExecutable(c, base).1 == -13,
        "exec path flags and invalid descriptor/type errors are preserved")
    expect(path(base + "/program") { target, length in path(base + "/link") {
        POSIXVFS.symbolicLinkAt(c, target: target, targetLength: length, dirfd: -100, path: $0, length: $1)
    } } == 0, "create executable symbolic link")
    expect(acquireExecutable(c, base + "/link", flags: 0x100).1 == -40,
        "AT_SYMLINK_NOFOLLOW refuses a final ordinary symlink")
    let viaLink = acquireExecutable(c, base + "/link")
    expect(viaLink.0?.serial == file.serial, "normal executable lookup follows symlink to same inode")
    POSIXVFS.releaseExecutable(viaLink.0!)
    let reopened = Int32(POSIXVFS.reopenExecutable(c, file: file, flags: 0))
    expect(reopened >= 0 && read(c, reopened, 6).1 == "pinned"
        && POSIXVFS.readExecutable(file, offset: 7, buffer: buffer, count: 10) == 10
        && String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: 10), as: UTF8.self) == "executable"
        && read(c, reopened, 11).1 == " executable",
        "pinned range reads do not change reopened OFD offsets")
    expect(POSIXVFS.reopenExecutable(c, file: file, flags: 1) == -26, "proc-style reopen cannot bypass text write denial")
    expect(POSIXVFS.close(c, fd: reopened) == 0 && POSIXVFS.close(c, fd: metadata) == 0,
        "close executable read/metadata handles")
    POSIXVFS.retainExecutable(file)
    expect(unlink(c, base + "/program") == 0 && POSIXVFS.executableValid(file),
        "unlinked executable remains alive through independent process leases")
    POSIXVFS.releaseExecutable(file)
    expect(POSIXVFS.nodes![file.node].executions == 1, "one retained child executable lease survives parent release")
    POSIXVFS.releaseExecutable(file)
    expect(!POSIXVFS.executableValid(file), "last executable lease frees unlinked inode")
    expect(unlink(c, base + "/link") == 0 && POSIXVFS.close(c, fd: directory) == 0
        && unlink(c, base, directory: true) == 0, "cleanup ordinary executable fixture")

    let mounted = "/tmp/executable-mount"
    expect(mkdir(c, mounted) == 0 && path(mounted) { target, length in path("tmpfs") {
        Mounts.mount(c, source: nil, sourceLength: 0, target: target, targetLength: length,
            filesystem: $0, filesystemLength: $1, flags: 0, data: nil, dataLength: 0)
    } } == 0, "mount independent tmpfs for executable lease")
    let mountWriter = Int32(vopen(c, mounted + "/image", 0x42, 0o755))
    expect(mountWriter >= 0 && write(c, mountWriter, "mount image") == 11 && POSIXVFS.close(c, fd: mountWriter) == 0,
        "create executable on separate filesystem")
    let mountFile = acquireExecutable(c, mounted + "/image").0!
    expect(path(mounted) { Mounts.unmount(c, target: $0, length: $1, flags: 0) } == -16,
        "live executable pins its mount against ordinary unmount")
    expect(path(mounted) { Mounts.mount(c, source: nil, sourceLength: 0, target: $0, targetLength: $1,
        filesystem: nil, filesystemLength: 0, flags: 0x28, data: nil, dataLength: 0) } == 0
        && acquireExecutable(c, mounted + "/image").1 == -13,
        "new executions observe noexec on the actual file mount")
    expect(path(mounted) { Mounts.unmount(c, target: $0, length: $1, flags: 2) } == 0
        && vopen(c, mounted + "/image") == -2, "lazy unmount removes executable pathname from namespace")
    let detached = Int32(POSIXVFS.reopenExecutable(c, file: mountFile, flags: 0))
    expect(detached >= 0 && read(c, detached, 11).1 == "mount image" && POSIXVFS.close(c, fd: detached) == 0,
        "detached executable mount remains usable through pinned inode")
    POSIXVFS.releaseExecutable(mountFile)
    expect(unlink(c, mounted, directory: true) == 0, "last pin releases detached filesystem tree")

    let memfd = Int32(path("exec-image") { POSIXVFS.memoryCreate(c, name: $0, length: $1, flags: 3) })
    expect(memfd >= 0 && POSIXVFS.ftruncate(c, fd: memfd, length: 8193) == 0
        && write(c, memfd, "page-boundary", offset: 4090) == 13,
        "prepare page-backed executable with a range crossing physical pages")
    let memory = acquireExecutable(c, "", dirfd: memfd, flags: 0x1000)
    expect(memory.0 != nil && memory.1 == 0, "memfd execution allows its writable creation descriptor")
    let memoryFile = memory.0!
    let memoryHeap = Heap.currentBytes
    Heap.failAfter = 0
    let failure = POSIXVFS.executableBytes(memoryFile)
    Heap.failAfter = -1
    expect(failure.0 == nil && failure.1 == -12 && Heap.currentBytes == memoryHeap,
        "memfd contiguous-image allocation failure leaves file and lease intact")
    expect(POSIXVFS.readExecutable(memoryFile, offset: 4090, buffer: buffer, count: 13) == 13
        && String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: 13), as: UTF8.self) == "page-boundary",
        "allocation-free pinned reader copies actual bytes across backing-page boundary")
    let image = POSIXVFS.executableBytes(memoryFile).0!
    expect(image.count == 8193 && image.allocation != nil && image.bytes[4089] == 0
        && image.bytes[4090] == 112 && image.bytes[4102] == 121 && image.bytes[8192] == 0,
        "contiguous memfd image contains actual data and zero-filled holes")
    image.release()
    expect(Heap.currentBytes == memoryHeap && POSIXVFS.close(c, fd: memfd) == 0,
        "temporary image releases exactly its allocation and file FD may close")
    expect(POSIXVFS.readExecutable(memoryFile, offset: 4090, buffer: buffer, count: 13) == 13,
        "executable pin retains anonymous backing after final descriptor close")
    POSIXVFS.releaseExecutable(memoryFile)
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap && VirtualMemory.usedPages() == pages,
        "ordinary/memfd executable leases reclaim all heap and physical pages")
}
