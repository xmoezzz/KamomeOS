func runFilesystemSharingChecks() {
    let baseline = Heap.currentBytes
    let first = POSIXVFS.createContext()!
    expect(mkdir(first, "/tmp/fs-sharing") == 0, "CLONE_FS test directory")
    let second = POSIXVFS.cloneContext(first, shareDescriptors: true)!
    expect(second != first && second.pointee.descriptors == first.pointee.descriptors,
           "split FS retains the actual shared descriptor table")
    expect(second.pointee.descriptorTable == first.pointee.descriptorTable,
           "split FS references one table owner")
    expect(chdir(second, "/tmp/fs-sharing") == 0 && cwd(first) == "/" && cwd(second) == "/tmp/fs-sharing",
           "unshared cwd remains independent")
    second.pointee.creationMask = 0o077
    expect(first.pointee.creationMask == 0o022, "unshared umask remains independent")
    let fd = Int32(vopen(second, "data", 0x42))
    expect(fd >= 0 && POSIXVFS.openIndex(first, fd: fd) == POSIXVFS.openIndex(second, fd: fd),
           "open from private FS installs into shared FD table")
    expect(write(first, fd, "abcdef") == 6 && POSIXVFS.seek(second, fd: fd, offset: 0, whence: 0) == 0,
           "shared descriptors retain shared offsets")
    expect(read(second, fd, 2).1 == "ab" && read(first, fd, 2).1 == "cd", "unshare FS does not dup open descriptions")
    let privateFDs = POSIXVFS.cloneContext(second)!
    expect(POSIXVFS.close(second, fd: fd) == 0 && POSIXVFS.openIndex(first, fd: fd) == nil,
           "close affects all contexts sharing the table")
    expect(read(privateFDs, fd, 2).1 == "ef", "fork table survives original shared-table close")
    POSIXVFS.retainContext(second)
    POSIXVFS.destroyContext(second)
    expect(cwd(second) == "/tmp/fs-sharing", "one task exit keeps shared FS alive")
    POSIXVFS.destroyContext(first)
    let survivorFD = Int32(vopen(second, "data", 0))
    expect(survivorFD >= 0 && read(second, survivorFD, 6).1 == "abcdef", "private FS outlives the original task")
    expect(POSIXVFS.close(second, fd: survivorFD) == 0 && POSIXVFS.close(privateFDs, fd: fd) == 0,
           "all table references close independently")
    expect(unlink(second, "data") == 0 && chdir(second, "/") == 0 && chdir(privateFDs, "/") == 0,
           "FS sharing test cleanup")
    expect(unlink(second, "/tmp/fs-sharing", directory: true) == 0, "remove shared test directory")
    POSIXVFS.destroyContext(second); POSIXVFS.destroyContext(privateFDs)
    expect(POSIXVFS.contextHead == nil && Heap.currentBytes == baseline,
           "FS contexts, descriptor tables and registry reclaim exactly")
}
