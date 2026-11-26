func runDevPTSChecks() {
    let baseline = Heap.currentBytes
    let oldCredentials = hostCredentials, oldTID = hostCurrentTID
    hostCredentials = ProcessCredentials(); hostCurrentTID = 0
    let c = POSIXVFS.createContext()!
    let base = "/tmp/pty-driver"
    expect(mkdir(c, base) == 0, "PTY driver mount directory")
    expect(path(base) { target, targetLength in path("devpts") { fs, fsLength in
        path("newinstance,mode=0620,ptmxmode=0666,gid=5") { data, count in
            Mounts.mount(c, source: fs, sourceLength: fsLength, target: target, targetLength: targetLength,
                filesystem: fs, filesystemLength: fsLength, flags: 10, data: data, dataLength: count)
        }
    } } == 0, "PTY driver real devpts instance")
    func ioctl(_ fd: Int32, _ request: UInt64, _ argument: UInt64 = 0) -> Int64 {
        POSIXVFS.ioctl(c, fd: fd, request: request, argument: argument, buffer: buffer)
    }
    let beforePair = Heap.currentBytes
    for allocation in 0..<3 {
        Heap.failAfter = allocation
        let result = vopen(c, base + "/ptmx", 2 | POSIXVFS.nonblockFlag)
        Heap.failAfter = -1
        expect(result == -12 && stat(c, base + "/0") == -2 && Heap.currentBytes == beforePair,
               "PTY pair allocation failure rolls back both endpoints and index")
    }
    Heap.failAfter = 0
    let metadata = Int32(vopen(c, base + "/ptmx", POSIXVFS.pathFlag))
    Heap.failAfter = -1
    expect(metadata >= 0 && stat(c, base + "/0") == -2 && ioctl(metadata, 0x80045430) == -9,
           "O_PATH ptmx obtains metadata without allocating a PTY")
    expect(POSIXVFS.close(c, fd: metadata) == 0, "close PTY metadata handle")
    let master = Int32(vopen(c, base + "/ptmx", 2 | 0x100 | POSIXVFS.nonblockFlag | POSIXVFS.closeExecFlag))
    expect(master >= 0 && ioctl(master, 0x80045430) == 0 && buffer.load(as: UInt32.self) == 0
           && POSIXVFS.fcntl(c, fd: master, command: 1, argument: 0) == 1,
           "ptmx allocates locked PTY zero with CLOEXEC")
    expect(read(c, master, 1).0 == -11 && POSIXVFS.poll(c, fd: master, events: 1) == 0,
           "unopened slave produces neither premature hangup nor EOF")
    expect(ioctl(master, 0x80045439) == 0 && buffer.load(as: Int32.self) == 1
           && vopen(c, base + "/0", 2 | 0x800) == -5
           && ioctl(master, 0x5441, 2 | 0x800) == -5, "locked slave rejects pathname and peer opens")
    buffer.storeBytes(of: Int32(0), as: Int32.self)
    expect(ioctl(master, 0x40045431) == 0 && ioctl(master, 0x5441, 0x200002) == -22,
           "unlock pair and reject unsupported PTPEER flags transactionally")
    let slave = Int32(ioctl(master, 0x5441, 2 | 0x100 | 0x800 | 0x80000))
    expect(slave >= 0 && POSIXVFS.fcntl(c, fd: slave, command: 1, argument: 0) == 1
           && ioctl(slave, 0x80045430) == -25, "PTPEER installs genuine slave descriptor with requested flags")
    expect(mkdir(c, base + "/illegal") == -1 && vopen(c, base + "/file", 0x42) == -1
           && makeSpecial(c, base + "/fifo", 0o10600) == -1 && unlink(c, base + "/ptmx") == -1
           && rename(c, base + "/0", base + "/renamed") == -1 && link(c, base + "/0", "/tmp/pty-link") == -1,
           "devpts namespace contains only kernel-owned multiplexer and slave inodes")
    expect(write(c, master, "hi\n") == 3 && read(c, slave, 16).1 == "hi\n"
           && read(c, master, 16).1 == "hi\r\n", "default canonical PTY input echoes through the paired master")
    expect(write(c, master, "ab\u{7f}c\n") == 5 && read(c, slave, 16).1 == "ac\n",
           "canonical erase edits the real slave input record")
    _ = read(c, master, 64)
    expect(write(c, master, "end\u{4}") == 4 && read(c, slave, 16).1 == "end"
           && write(c, master, "\u{4}") == 1 && read(c, slave, 16).0 == 0,
           "canonical EOF completes bytes or returns one empty EOF record")
    _ = read(c, master, 64)
    expect(ioctl(slave, 0x5401) == 0, "read independent PTY termios")
    buffer.storeBytes(of: UInt32(0), as: UInt32.self)
    buffer.storeBytes(of: UInt32(0), toByteOffset: 4, as: UInt32.self)
    buffer.storeBytes(of: UInt32(0), toByteOffset: 12, as: UInt32.self)
    buffer.storeBytes(of: UInt8(0), toByteOffset: 22, as: UInt8.self)
    buffer.storeBytes(of: UInt8(1), toByteOffset: 23, as: UInt8.self)
    expect(ioctl(slave, 0x5402) == 0, "switch pair to VMIN1 VTIME0 raw mode")
    expect(write(c, master, "raw\u{0}\u{4}") == 5 && read(c, slave, 16).1 == "raw\u{0}\u{4}"
           && write(c, slave, "back\n") == 5 && read(c, master, 16).1 == "back\n",
           "raw PTY bytes preserve NUL/control/newline in both directions")
    expect(ioctl(slave, 0x5401) == 0, "save raw termios for unsupported timing check")
    buffer.storeBytes(of: UInt8(1), toByteOffset: 22, as: UInt8.self)
    expect(ioctl(slave, 0x5402) == -95 && ioctl(slave, 0x5401) == 0
           && buffer.load(fromByteOffset: 22, as: UInt8.self) == 0,
           "unsupported read timer is rejected without changing termios")
    buffer.storeBytes(of: UInt16(51), as: UInt16.self)
    buffer.storeBytes(of: UInt16(132), toByteOffset: 2, as: UInt16.self)
    buffer.storeBytes(of: UInt16(1056), toByteOffset: 4, as: UInt16.self)
    buffer.storeBytes(of: UInt16(816), toByteOffset: 6, as: UInt16.self)
    expect(ioctl(master, 0x5414) == 0 && ioctl(slave, 0x5413) == 0
           && buffer.load(as: UInt16.self) == 51 && buffer.load(fromByteOffset: 2, as: UInt16.self) == 132,
           "master window update is visible on its actual slave")
    expect(ioctl(slave, 0x540e) == -95 && ioctl(slave, 0x540f) == -25,
           "PTY controlling session never aliases the unrelated UART session")
    let epoll = Int32(POSIXVFS.epollCreate(c, flags: 0))
    expect(epoll >= 0 && POSIXVFS.epollControl(c, epfd: epoll, operation: 1, fd: slave,
        events: 0x80000001, data: 0x505459) == 0, "slave is a genuine epoll source")
    expect(write(c, master, "edge") == 4 && POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 1
           && buffer.load(fromByteOffset: 8, as: UInt64.self) == 0x505459
           && POSIXVFS.epollWait(c, epfd: epoll, maxEvents: 1, buffer: buffer) == 0,
           "PTY readiness produces one edge for a persistent readable level")
    expect(read(c, slave, 8).1 == "edge" && POSIXVFS.close(c, fd: epoll) == 0, "drain epoll slave fixture")
    buffer.initializeMemory(as: UInt8.self, repeating: 0x71, count: 8192)
    expect(POSIXVFS.write(c, fd: master, buffer: UnsafeRawPointer(buffer), count: 8192) == 4096
           && POSIXVFS.write(c, fd: master, buffer: UnsafeRawPointer(buffer), count: 1) == -11
           && POSIXVFS.poll(c, fd: master, events: 4) == 0,
           "raw master writes expose bounded partial transfer and real backpressure")
    expect(ioctl(slave, 0x541b) == 0 && buffer.load(as: Int32.self) == 4096
           && read(c, slave, 4096).0 == 4096 && POSIXVFS.poll(c, fd: master, events: 4) == 4,
           "draining actual raw bytes restores writable readiness")
    let clone = POSIXVFS.cloneContext(c)!
    expect(POSIXVFS.close(c, fd: slave) == 0 && write(clone, slave, "clone") == 5
           && read(c, master, 16).1 == "clone", "fork-shared OFD retains the same actual PTY endpoint")
    expect(POSIXVFS.close(clone, fd: slave) == 0 && read(c, master, 1).0 == -5
           && POSIXVFS.poll(c, fd: master, events: 1) & 0x10 != 0,
           "last slave OFD produces master EIO and HUP")
    POSIXVFS.destroyContext(clone)
    let reopened = Int32(vopen(c, base + "/0", 2 | 0x800))
    expect(reopened >= 0 && POSIXVFS.poll(c, fd: master, events: 1) == 0
           && write(c, master, "again") == 5 && read(c, reopened, 8).1 == "again",
           "reopening a live slave clears hangup and keeps pair termios")
    let retained = Int32(vopen(c, base + "/0", POSIXVFS.pathFlag))
    expect(retained >= 0 && POSIXVFS.close(c, fd: master) == 0 && stat(c, base + "/0") == -2
           && read(c, reopened, 1).0 == 0 && write(c, reopened, "x") == -5,
           "last master close unlinks slave and leaves opened slave in genuine hangup")
    expect(POSIXVFS.close(c, fd: reopened) == 0 && POSIXVFS.fstat(c, fd: retained, buffer: statBuffer) == 0,
           "O_PATH retains an unlinked slave inode without retaining a live endpoint")
    let next = Int32(vopen(c, base + "/ptmx", 2 | 0x800))
    expect(next >= 0 && ioctl(next, 0x80045430) == 0 && buffer.load(as: UInt32.self) == 1,
           "unlinked slave metadata prevents premature PTY index reuse")
    expect(POSIXVFS.close(c, fd: retained) == 0 && POSIXVFS.close(c, fd: next) == 0
           && Heap.currentBytes == beforePair, "final PTY inode references reclaim both endpoint headers and queues")
    expect(path(base) { Mounts.unmount(c, target: $0, length: $1, flags: 0) } == 0
           && unlink(c, base, directory: true) == 0, "unmount PTY driver filesystem")
    POSIXVFS.destroyContext(c); hostCredentials = oldCredentials; hostCurrentTID = oldTID
    expect(Heap.currentBytes == baseline, "PTY driver pairs, root references, namespace and OFDs recover exact heap baseline")
}
