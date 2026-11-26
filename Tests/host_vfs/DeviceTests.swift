func makeSpecial(_ c: Context, _ name: String, _ mode: UInt32, _ major: UInt32 = 0, _ minor: UInt32 = 0) -> Int64 {
    path(name) { POSIXVFS.mknodAt(c, dirfd: -100, path: $0, length: $1, mode: mode,
        device: UInt32(truncatingIfNeeded: DeviceNumbers.encode(major: major, minor: minor))) }
}

func runDeviceChecks() {
    expect(Cgroups.initialize(), "devices test controller initialized")
    let heap = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    let oldTID = hostCurrentTID, oldCredentials = hostCredentials
    expect(Cgroups.registerTask(tid: 1801, tgid: 1801, inheritingTID: 0), "device test task membership")
    hostCurrentTID = 1801; hostCredentials = ProcessCredentials()
    let base = "/tmp/devices-native"
    expect(mkdir(c, base) == 0, "special-node fixture directory")
    expect(makeSpecial(c, base + "/null", 0o20666, 1, 3) == 0
        && makeSpecial(c, base + "/zero", 0o20666, 1, 5) == 0
        && makeSpecial(c, base + "/full", 0o20666, 1, 7) == 0,
        "mknodat creates actual null, zero and full identities")
    expect(stat(c, base + "/full") == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) == 0o20644
        && statBuffer.load(fromByteOffset: 32, as: UInt64.self) == DeviceNumbers.encode(major: 1, minor: 7),
        "device stat reports character type, umask and real rdev")
    let null = Int32(vopen(c, base + "/null", 2)), zero = Int32(vopen(c, base + "/zero", 2))
    let full = Int32(vopen(c, base + "/full", 2))
    expect(null >= 0 && zero >= 0 && full >= 0, "supported device nodes open their actual drivers")
    expect(write(c, null, "discard") == 7 && read(c, null, 8).0 == 0, "new null node discards writes and returns EOF")
    expect(read(c, zero, 8).0 == 8 && buffer.load(as: UInt64.self) == 0
        && write(c, zero, "discard") == 7, "new zero node supplies zero bytes and discards writes")
    expect(read(c, full, 8).0 == 8 && buffer.load(as: UInt64.self) == 0
        && write(c, full, "x") == -28 && POSIXVFS.seek(c, fd: full, offset: 300, whence: 0) == 0,
        "full device reads zeros, rejects writes with ENOSPC and has a no-op seek")
    expect(POSIXVFS.close(c, fd: zero) == 0 && POSIXVFS.close(c, fd: full) == 0, "close zero/full devices")
    expect(makeSpecial(c, base + "/block", 0o60600, 0xabc, 0xabcde) == 0
        && stat(c, base + "/block") == 0
        && DeviceNumbers.major(statBuffer.load(fromByteOffset: 32, as: UInt64.self)) == 0xabc
        && DeviceNumbers.minor(statBuffer.load(fromByteOffset: 32, as: UInt64.self)) == 0xabcde
        && vopen(c, base + "/block") == -6,
        "full Linux major/minor encoding survives stat while absent block driver reports ENXIO")
    expect(makeSpecial(c, base + "/random", 0o20666, 1, 8) == 0
        && makeSpecial(c, base + "/urandom", 0o20666, 1, 9) == 0
        && !Entropy.present && vopen(c, base + "/random") == -19 && vopen(c, base + "/urandom") == -19,
        "native environment without an entropy device reports ENODEV instead of fabricating randomness")
    expect(makeSpecial(c, base + "/socket", 0o140600) == 0 && vopen(c, base + "/socket") == -6,
        "unbound socket inode has no fabricated transport")
    expect(makeSpecial(c, base + "/directory", 0o40755) == -1
        && makeSpecial(c, base + "/invalid", 0o30644) == -22,
        "mknodat refuses directories and invalid inode types")
    hostCredentials.effective &= ~(UInt64(1) << LinuxCapability.makeNode)
    expect(makeSpecial(c, base + "/denied", 0o20666, 1, 3) == -1 && stat(c, base + "/denied") == -2,
        "CAP_MKNOD denial creates no inode or name")
    expect(makeSpecial(c, base + "/fifo", 0o10666) == 0 && makeSpecial(c, base + "/ordinary", 0o644) == 0,
        "FIFO and ordinary creation do not require CAP_MKNOD")
    hostCredentials = ProcessCredentials()

    let group = Int32(path("device-policy") { Cgroups.create(parent: 0, name: $0, length: $1) })
    expect(group > 0, "device policy fixture group")
    func control(_ destination: Int32, _ file: CgroupFile, _ text: String) -> Int64 {
        path(text) { Cgroups.write(group: destination, file: file, buffer: $0, count: $1,
            callerTID: 1801, privileged: true) }
    }
    expect(control(group, .procs, "1801") == 4 && control(group, .devicesDeny, "a") == 1,
        "device test task enters deny-all cgroup")
    expect(write(c, null, "prior") == 5 && vopen(c, base + "/null") == -1,
        "device policy gates new opens while retaining already-open access")
    expect(control(group, .devicesAllow, "c 1:3 r") == 7
        && makeSpecial(c, base + "/limited", 0o20666, 1, 3) == -1,
        "read-only device rule does not confer mknod permission")
    expect(control(group, .devicesAllow, "c 1:3 m") == 7
        && makeSpecial(c, base + "/limited", 0o20666, 1, 3) == 0,
        "explicit devices cgroup m permission allows matching creation")
    let permitted = Int32(vopen(c, base + "/limited"))
    expect(permitted >= 0 && vopen(c, base + "/limited", 1) == -1
        && makeSpecial(c, base + "/denied", 0o20666, 1, 5) == -1,
        "device policy uses actual inode major/minor and access bits")
    expect(POSIXVFS.close(c, fd: permitted) == 0 && POSIXVFS.close(c, fd: null) == 0
        && control(0, .procs, "1801") == 4 && Cgroups.remove(group: group) == 0,
        "device policy fixture cleanup")

    runFIFOChecks(c, name: base + "/fifo")
    expect(mkdir(c, "/tmp/devices-bound") == 0, "device mount fixture")
    let bound = path(base) { source, sourceLength in path("/tmp/devices-bound") { target, targetLength in
        Mounts.mount(c, source: source, sourceLength: sourceLength, target: target, targetLength: targetLength,
            filesystem: nil, filesystemLength: 0, flags: 0x1000, data: nil, dataLength: 0)
    } }
    func remount(_ flags: UInt64) -> Int64 {
        path("/tmp/devices-bound") { Mounts.mount(c, source: nil, sourceLength: 0, target: $0, targetLength: $1,
            filesystem: nil, filesystemLength: 0, flags: flags, data: nil, dataLength: 0) }
    }
    expect(bound == 0 && remount(0x1021) == 0, "readonly bind view of device nodes")
    let readOnlyDevice = Int32(vopen(c, "/tmp/devices-bound/null", 2))
    let readOnlyFIFO = Int32(vopen(c, "/tmp/devices-bound/fifo", 2))
    expect(readOnlyDevice >= 0 && readOnlyFIFO >= 0 && write(c, readOnlyDevice, "x") == 1,
        "readonly filesystem permits actual device and FIFO I/O")
    expect(POSIXVFS.close(c, fd: readOnlyDevice) == 0 && POSIXVFS.close(c, fd: readOnlyFIFO) == 0
        && remount(0x1025) == 0 && vopen(c, "/tmp/devices-bound/null") == -13,
        "nodev remount blocks driver access")
    let pathOnly = Int32(vopen(c, "/tmp/devices-bound/null", POSIXVFS.pathFlag))
    expect(pathOnly >= 0 && POSIXVFS.fstat(c, fd: pathOnly, buffer: statBuffer) == 0
        && POSIXVFS.close(c, fd: pathOnly) == 0, "O_PATH still obtains metadata on a nodev mount")
    expect(path("/tmp/devices-bound") { Mounts.unmount(c, target: $0, length: $1, flags: 0) } == 0
        && unlink(c, "/tmp/devices-bound", directory: true) == 0, "device bind cleanup")
    for name in ["null", "zero", "full", "block", "random", "urandom", "socket", "fifo", "ordinary", "limited"] {
        expect(unlink(c, base + "/" + name) == 0, "remove special node \(name)")
    }
    expect(unlink(c, base, directory: true) == 0, "remove special-node fixture directory")
    Cgroups.unregisterTask(tid: 1801)
    hostCurrentTID = oldTID; hostCredentials = oldCredentials
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap, "device nodes, FIFO buffers, wait tokens and mounts reclaim exact heap baseline")
}

func runFIFOChecks(_ c: Context, name: String) {
    let heap = Heap.currentBytes
    expect(stat(c, name) == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o10000,
        "named FIFO reports its real inode type")
    expect(vopen(c, name, 1 | POSIXVFS.nonblockFlag) == -6, "nonblocking FIFO writer requires a reader")
    let reader = Int32(vopen(c, name, POSIXVFS.nonblockFlag))
    expect(reader >= 0 && read(c, reader, 1).0 == 0
        && POSIXVFS.poll(c, fd: reader, events: 1) == 0, "new nonblocking FIFO reader gets EOF without premature POLLHUP")
    let writer = Int32(vopen(c, name, 1 | POSIXVFS.nonblockFlag))
    expect(writer >= 0 && write(c, writer, "pipe") == 4 && read(c, reader, 4).1 == "pipe", "named FIFO transports actual bytes")
    expect(POSIXVFS.close(c, fd: writer) == 0 && POSIXVFS.poll(c, fd: reader, events: 1) & 0x10 != 0
        && read(c, reader, 1).0 == 0, "FIFO peer closure produces HUP and EOF")
    expect(POSIXVFS.close(c, fd: reader) == 0 && Heap.currentBytes == heap,
        "last FIFO endpoint frees the pipe object while its name remains")
    let both = Int32(vopen(c, name, 2))
    expect(both >= 0 && write(c, both, "self") == 4 && read(c, both, 4).1 == "self",
        "Linux O_RDWR FIFO joins both reader and writer sets")
    expect(POSIXVFS.close(c, fd: both) == 0, "close readwrite FIFO endpoint")

    var wait = VFSOpenWait()
    let blocked = path(name) { POSIXVFS.openAt(c, dirfd: -100, path: $0, length: $1, flags: 0,
        mode: 0, pending: &wait) }
    expect(blocked == -11 && wait.open >= 0 && POSIXVFS.openIndex(c, fd: 3) == nil,
        "blocking FIFO open retains an uninstalled OFD")
    let briefly = Int32(vopen(c, name, 1 | POSIXVFS.nonblockFlag))
    expect(briefly >= 0 && POSIXVFS.close(c, fd: briefly) == 0, "peer can rendezvous then close before opener resumes")
    let resumed = Int32(POSIXVFS.resumeOpen(c, wait: wait))
    expect(resumed >= 0 && read(c, resumed, 1).0 == 0 && POSIXVFS.poll(c, fd: resumed, events: 1) & 0x10 != 0,
        "FIFO epoch preserves completed rendezvous after peer exit")
    POSIXVFS.cancelOpen(wait: wait)
    expect(POSIXVFS.close(c, fd: resumed) == 0, "stale cancel cannot close an installed FIFO descriptor")

    var cancelled = VFSOpenWait()
    expect(path(name) { POSIXVFS.openAt(c, dirfd: -100, path: $0, length: $1, flags: 1,
        mode: 0, pending: &cancelled) } == -11, "blocking writer wait fixture")
    POSIXVFS.cancelOpen(wait: cancelled); POSIXVFS.cancelOpen(wait: cancelled)
    expect(Heap.currentBytes == heap && vopen(c, name, 1 | POSIXVFS.nonblockFlag) == -6,
        "interrupt/exit cancellation releases counters and buffers exactly once")
    let reused = Int32(vopen(c, name, 2))
    POSIXVFS.cancelOpen(wait: cancelled)
    expect(reused >= 0 && write(c, reused, "new") == 3 && read(c, reused, 3).1 == "new",
        "generation guard protects a reused open-description slot")
    expect(POSIXVFS.close(c, fd: reused) == 0, "reused FIFO descriptor cleanup")

    var exhausted = VFSOpenWait()
    expect(path(name) { POSIXVFS.openAt(c, dirfd: -100, path: $0, length: $1, flags: 0,
        mode: 0, pending: &exhausted) } == -11, "FIFO EMFILE completion fixture")
    let peer = Int32(vopen(c, name, 1 | POSIXVFS.nonblockFlag))
    expect(peer >= 0 && POSIXVFS.close(c, fd: peer) == 0, "FIFO completion fixture rendezvous")
    var duplicates: [Int32] = []
    while true {
        let fd = POSIXVFS.dup(c, oldFD: 1)
        if fd < 0 { expect(fd == -24, "fill descriptor table before FIFO completion"); break }
        duplicates.append(Int32(fd))
    }
    expect(POSIXVFS.resumeOpen(c, wait: exhausted) == -24 && POSIXVFS.resumeOpen(c, wait: exhausted) == -9,
        "FIFO completion error consumes its retained OFD")
    for fd in duplicates { expect(POSIXVFS.close(c, fd: fd) == 0, "release FIFO EMFILE fixture descriptor") }
    let metadata = Int32(vopen(c, name, POSIXVFS.pathFlag))
    expect(metadata >= 0 && vopen(c, name, 1 | POSIXVFS.nonblockFlag) == -6
        && POSIXVFS.fchown(c, fd: metadata, uid: 0, gid: 0) == -9,
        "O_PATH FIFO descriptor joins neither endpoint set and disallows fchown")
    expect(POSIXVFS.close(c, fd: metadata) == 0 && Heap.currentBytes == heap,
        "all FIFO token and endpoint paths reclaim exact heap baseline")
}
