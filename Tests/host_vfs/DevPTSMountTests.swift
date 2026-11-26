func runDevPTSMountChecks() {
    expect(Namespaces.initialize(), "devpts mount fixture namespace tables")
    expect(POSIXVFS.initializeProcFiles(), "devpts descriptor-target fixture proc filesystem")
    let baseline = Heap.currentBytes, baselinePages = VirtualMemory.usedPages()
    let oldTID = hostCurrentTID, oldNamespaces = hostNamespaces, oldCredentials = hostCredentials
    let c = POSIXVFS.createContext()!
    let prepared = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 9810, globalTGID: 9810, thread: false)
    expect(prepared.1 == 0 && prepared.0 != nil, "devpts mount fixture task namespace references")
    let task = prepared.0!; Namespaces.commitTask(task)
    hostCurrentTID = 9810; hostNamespaces = task; hostCredentials = ProcessCredentials()
    hostProcSnapshots[9810] = ProcProcessSnapshot(pid: 9810, tgid: 9810, namespaces: task, context: c)
    let first = "/tmp/devpts-mount-a", second = "/tmp/devpts-mount-b", alias = "/tmp/devpts-mount-alias"
    for name in [first, second, alias] { expect(mkdir(c, name) == 0, "devpts covered mount directory") }
    func mount(_ target: String, _ options: String, flags: UInt64 = 10) -> Int64 {
        path(target) { t, tl in path("devpts") { f, fl in
            path(options) { d, dl in
                Mounts.mount(c, source: f, sourceLength: fl, target: t, targetLength: tl,
                    filesystem: f, filesystemLength: fl, flags: flags, data: dl == 0 ? nil : d, dataLength: dl)
            }
        } }
    }
    func unmount(_ context: Context, _ target: String, flags: UInt32 = 0) -> Int64 {
        path(target) { Mounts.unmount(context, target: $0, length: $1, flags: flags) }
    }
    func io(_ fd: Int32, _ request: UInt64) -> Int64 {
        POSIXVFS.ioctl(c, fd: fd, request: request, argument: 0, buffer: buffer)
    }
    func inode(_ name: String) -> UInt64 {
        expect(stat(c, name) == 0, "stat devpts fixture inode")
        return statBuffer.load(fromByteOffset: 8, as: UInt64.self)
    }
    let covered = inode(first), beforeFailure = Heap.currentBytes
    for invalid in ["unknown=1", "mode=08", "ptmxmode=0999", "uid=-1", "gid=4294967295", "uid=18446744073709551616", "max=-1"] {
        expect(mount(first, invalid) == -22 && inode(first) == covered && stat(c, first + "/ptmx") == -2,
               "invalid devpts options fail before publishing filesystem")
        expect(Heap.currentBytes == beforeFailure, "invalid devpts mount reclaims all provisional metadata")
    }
    Heap.failAfter = 0
    let failed = mount(first, "newinstance,ptmxmode=0666,mode=0620,gid=5")
    Heap.failAfter = -1
    expect(failed == -12 && inode(first) == covered && Heap.currentBytes == beforeFailure,
           "devpts metadata allocation failure rolls back inode and filesystem slot")

    let destination = Int32(vopen(c, first, POSIXVFS.pathFlag | 0x4000))
    expect(destination >= 0, "runc-style mount destination O_PATH descriptor")
    let mounted = mount("/proc/thread-self/fd/\(destination)", "newinstance,ptmxmode=0666,mode=0620,gid=5")
    expect(mounted == 0, "runc default devpts options mount through captured proc descriptor target: \(mounted)")
    expect(POSIXVFS.close(c, fd: destination) == 0 && stat(c, first + "/ptmx") == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == 2
           && statBuffer.load(fromByteOffset: 16, as: UInt32.self) == 0o20666
           && statBuffer.load(fromByteOffset: 32, as: UInt64.self) == DeviceNumbers.encode(major: 5, minor: 2),
           "devpts populates a real ptmx character device with requested mode")
    expect(path(first) { POSIXVFS.statFS(c, path: $0, length: $1, buffer: statBuffer) } == 0
           && statBuffer.load(as: UInt64.self) == 0x1cd1
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == 1024
           && statBuffer.load(fromByteOffset: 72, as: UInt64.self) == 1024
           && statBuffer.load(fromByteOffset: 80, as: UInt64.self) == 10,
           "devpts statfs reports actual type, block size and mount flags")
    expect(mount(second, "newinstance,uid=123,gid=456,mode=0600,ptmxmode=0660,max=1") == 0,
           "second devpts mount owns independent options and allocation limit")
    expect(stat(c, first) == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == 1,
           "devpts filesystem root exposes Linux inode one")
    let firstDevice = statBuffer.load(as: UInt64.self)
    expect(stat(c, second) == 0 && statBuffer.load(as: UInt64.self) != firstDevice,
           "independent devpts instances have distinct filesystem devices")
    c.pointee.creationMask = 0o077
    let firstMaster = Int32(vopen(c, first + "/ptmx", 2 | 0x800))
    let secondMaster = Int32(vopen(c, second + "/ptmx", 2 | 0x800))
    expect(firstMaster >= 0 && secondMaster >= 0 && io(firstMaster, 0x80045430) == 0 && buffer.load(as: UInt32.self) == 0,
           "first devpts instance allocates actual PTY index zero")
    expect(POSIXVFS.fstat(c, fd: firstMaster, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == 2
           && statBuffer.load(fromByteOffset: 32, as: UInt64.self) == DeviceNumbers.encode(major: 5, minor: 2),
           "opened PTY master preserves runc-required ptmx inode and device identity")
    expect(io(secondMaster, 0x80045430) == 0 && buffer.load(as: UInt32.self) == 0,
           "independent devpts instance has its own PTY index space")
    expect(stat(c, first + "/0") == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) == 0o20620
           && statBuffer.load(fromByteOffset: 28, as: UInt32.self) == 5,
           "slave mode and group come from devpts mount options, independent of umask")
    expect(stat(c, second + "/0") == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) == 0o20600
           && statBuffer.load(fromByteOffset: 24, as: UInt32.self) == 123
           && statBuffer.load(fromByteOffset: 28, as: UInt32.self) == 456,
           "explicit devpts uid and gid apply to actual slave inode")
    expect(vopen(c, second + "/ptmx", 2 | 0x800) == -28,
           "per-instance devpts max prevents allocating a second PTY")
    expect(path(first) { s, sl in path(alias) { t, tl in
        Mounts.mount(c, source: s, sourceLength: sl, target: t, targetLength: tl,
            filesystem: nil, filesystemLength: 0, flags: 0x1000, data: nil, dataLength: 0)
    } } == 0 && inode(alias + "/0") == inode(first + "/0"),
           "devpts bind aliases retain the same PTY filesystem and inode")
    buffer.storeBytes(of: Int32(0), as: Int32.self)
    expect(io(firstMaster, 0x40045431) == 0, "unlock first PTY slave")
    let slave = Int32(vopen(c, alias + "/0", 2 | 0x800))
    expect(slave >= 0, "open real slave through devpts bind alias")
    let copied = POSIXVFS.createContext()!
    expect(Mounts.unshare(copied) == 0 && stat(copied, first + "/0") == 0,
           "copied mount namespace retains existing devpts superblock")
    let length = Mounts.renderProc(c, mountInfo: true, buffer: buffer, count: 16384)
    let mountInfo = length >= 0 ? String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(length)), as: UTF8.self) : ""
    expect(mountInfo.contains(first + " rw,nosuid,noexec - devpts devpts rw,gid=5,mode=620,ptmxmode=666")
           && mountInfo.contains(second + " rw,nosuid,noexec - devpts devpts rw,uid=123,gid=456,mode=600,ptmxmode=660,max=1"),
           "mountinfo reports each actual devpts option set")
    expect(unmount(c, first) == -16 && unmount(c, first, flags: 2) == 0 && stat(c, first + "/ptmx") == -2
           && stat(copied, first + "/ptmx") == 0,
           "lazy detach hides one devpts mount while copied namespace preserves it")
    expect(unmount(c, alias, flags: 2) == 0 && stat(c, alias + "/0") == -2,
           "detach final visible alias while PTY descriptors retain actual filesystem")
    POSIXVFS.destroyContext(copied)
    expect(write(c, slave, "retained-pty") == 12 && read(c, firstMaster, 32).1 == "retained-pty",
           "master and slave remain connected after every visible alias disappears")
    expect(POSIXVFS.fstatFS(c, fd: slave, buffer: statBuffer) == 0 && statBuffer.load(as: UInt64.self) == 0x1cd1,
           "detached slave descriptor retains devpts filesystem identity")
    expect(POSIXVFS.close(c, fd: firstMaster) == 0 && POSIXVFS.close(c, fd: slave) == 0,
           "last detached PTY descriptions release their filesystem")
    expect(POSIXVFS.close(c, fd: secondMaster) == 0 && unmount(c, second) == 0,
           "independent devpts instance closes and unmounts")
    for name in [first, second, alias] { expect(unlink(c, name, directory: true) == 0, "remove covered devpts mount directory") }
    POSIXVFS.destroyContext(c); Namespaces.releaseTask(task); hostProcSnapshots.removeValue(forKey: 9810)
    hostCurrentTID = oldTID; hostNamespaces = oldNamespaces; hostCredentials = oldCredentials
    expect(Heap.currentBytes == baseline && VirtualMemory.usedPages() == baselinePages,
           "devpts failed mounts, instances, namespace copies, bind aliases and detached PTYs recover exact resources")
}
