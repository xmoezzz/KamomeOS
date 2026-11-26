func namespaceFileTests(_ context: Context) {
    let baseline = Heap.currentBytes
    let savedNamespaces = hostNamespaces
    let initial = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 101, globalTGID: 101, thread: false)
    expect(initial.1 == 0 && initial.0 != nil, "nsfs host task namespace ownership")
    var task = initial.0!; Namespaces.commitTask(task)
    hostNamespaces = task; hostProcSnapshots[101]!.namespaces = task
    let rootFD = Int32(vopen(context, "/proc/self/ns/net", 0x80000))
    expect(rootFD >= 0 && POSIXVFS.fstat(context, fd: rootFD, buffer: statBuffer) == 0, "open real root network namespace handle")
    let rootInode = statBuffer.load(fromByteOffset: 8, as: UInt64.self)
    expect(rootInode == NetworkNamespaces.identifier(0) && statBuffer.load(as: UInt64.self) == Mounts.namespaceFileDevice(), "nsfs stable inode identity and encoded device")
    expect(POSIXVFS.fstatFS(context, fd: rootFD, buffer: statBuffer) == 0 && statBuffer.load(as: UInt64.self) == NamespaceFiles.filesystemMagic,
           "opened namespace object reports nsfs filesystem")
    expect(path("/proc/self/ns/net") { POSIXVFS.statFS(context, path: $0, length: $1, buffer: statBuffer) } == 0
           && statBuffer.load(as: UInt64.self) == NamespaceFiles.filesystemMagic,
           "statfs follows proc namespace magic link")
    expect(POSIXVFS.fstat(context, fd: rootFD, buffer: statBuffer) == 0, "restore namespace inode stat after filesystem checks")
    expect(statBuffer.load(fromByteOffset: 16, as: UInt32.self) == 0o100444, "namespace descriptor has regular readonly nsfs mode")
    let sameFD = Int32(vopen(context, "/proc/thread-self/ns/net"))
    expect(sameFD >= 0 && POSIXVFS.fstat(context, fd: sameFD, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == rootInode,
           "independent opens of same namespace share inode identity")
    expect(read(context, sameFD, 1).0 == -22 && POSIXVFS.seek(context, fd: sameFD, offset: 0, whence: 0) == -29,
           "namespace object is not a fabricated byte stream")
    expect(stat(context, "/proc/self/ns/net") == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == rootInode,
           "followed proc namespace stat agrees with opened object")
    let linkHandle = Int32(vopen(context, "/proc/self/ns/net", 0x208000))
    expect(linkHandle >= 0 && POSIXVFS.fstat(context, fd: linkHandle, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o120000,
           "O_PATH NOFOLLOW preserves proc namespace symlink")
    expect(POSIXVFS.fstatFS(context, fd: linkHandle, buffer: statBuffer) == 0 && statBuffer.load(as: UInt64.self) == 0x9fa0,
           "O_PATH NOFOLLOW namespace symlink retains procfs filesystem identity")
    let linkSize = path("") { POSIXVFS.readlinkAt(context, dirfd: linkHandle, path: $0, length: $1, buffer: buffer, count: 128) }
    expect(linkSize > 0 && String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(linkSize)), as: UTF8.self) == "net:[\(rootInode)]",
           "namespace symlink exposes the real namespace identifier")
    expect(POSIXVFS.close(context, fd: sameFD) == 0 && POSIXVFS.close(context, fd: linkHandle) == 0, "close temporary root namespace views")

    let created = Namespaces.prepareTask(parent: task, globalTID: 4040, globalTGID: 4040, thread: false, flags: Namespaces.newNetwork)
    expect(created.1 == 0 && created.0 != nil, "new isolated network task")
    let creator = created.0!; Namespaces.commitTask(creator)
    let privateNamespace = creator.network
    let privateIdentity = NetworkNamespaces.identifier(privateNamespace)
    hostProcSnapshots[4040] = hostProcSnapshots[101]
    hostProcSnapshots[4040]!.pid = 4040; hostProcSnapshots[4040]!.tgid = 4040
    hostProcSnapshots[4040]!.namespaces = creator
    let savedCredentials = hostCredentials
    hostCredentials.realUID = 1001; hostCredentials.effectiveUID = 1001; hostCredentials.filesystemUID = 1001
    hostCredentials.effective = 0
    expect(path("/proc/4040/ns/net") { POSIXVFS.statFS(context, path: $0, length: $1, buffer: statBuffer) } == -13,
           "namespace statfs enforces the target inspection permission")
    hostCredentials = savedCredentials
    let privateFD = Int32(vopen(context, "/proc/4040/ns/net"))
    expect(privateFD >= 0 && POSIXVFS.fstat(context, fd: privateFD, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == privateIdentity && privateIdentity != rootInode,
           "namespace handle captures the requested target domain")
    let mountpoint = Int32(vopen(context, "/tmp/nsfs-held", 0xc2))
    expect(mountpoint >= 0 && POSIXVFS.close(context, fd: mountpoint) == 0, "create regular nsfs bind mountpoint")
    let mounted = path("/proc/4040/ns/net") { source, sourceLength in
        path("/tmp/nsfs-held") { target, targetLength in
            Mounts.mount(context, source: source, sourceLength: sourceLength, target: target, targetLength: targetLength,
                filesystem: nil, filesystemLength: 0, flags: 0x1000, data: nil, dataLength: 0)
        }
    }
    expect(mounted == 0, "proc namespace magic link materializes a real bind source")
    Namespaces.releaseTask(creator); hostProcSnapshots.removeValue(forKey: 4040)
    expect(vopen(context, "/proc/4040/ns/net") == -2 && NetworkNamespaces.valid(privateNamespace), "handles and bind survive creator exit without phantom proc process")
    let held = Int32(vopen(context, "/tmp/nsfs-held"))
    expect(held >= 0 && POSIXVFS.fstat(context, fd: held, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == privateIdentity,
           "bound namespace keeps the captured object after target exit")
    let caller = ProcessManager.currentProcess()!
    let before = caller.pointee.namespaces.network
    caller.pointee.credentials.effective &= ~(UInt64(1) << LinuxCapability.systemAdmin)
    expect(NamespaceFiles.setns(caller, fd: held, type: Namespaces.newNetwork) == -1 && caller.pointee.namespaces.network == before,
           "setns enforces capability without partial state change")
    caller.pointee.credentials = hostCredentials
    expect(NamespaceFiles.setns(caller, fd: held, type: Namespaces.newUTS) == -22 && caller.pointee.namespaces.network == before,
           "setns rejects mismatched namespace type")
    expect(NamespaceFiles.setns(caller, fd: held, type: 0) == 0 && caller.pointee.namespaces.network == privateNamespace,
           "setns zero type adopts the actual held namespace")
    task = caller.pointee.namespaces; hostNamespaces = task; hostProcSnapshots[101]!.namespaces = task
    expect(POSIXVFS.close(context, fd: held) == 0 && POSIXVFS.close(context, fd: privateFD) == 0, "close namespace object handles")
    expect(path("/tmp/nsfs-held") { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == 0, "unmount final bound namespace file")
    expect(NetworkNamespaces.valid(privateNamespace), "joined task keeps namespace after final handle and unmount")
    expect(NamespaceFiles.setns(caller, fd: rootFD, type: Namespaces.newNetwork) == 0 && !NetworkNamespaces.valid(privateNamespace),
           "leaving last joined domain reclaims namespace")
    task = caller.pointee.namespaces; hostNamespaces = task; hostProcSnapshots[101]!.namespaces = task
    expect(POSIXVFS.close(context, fd: rootFD) == 0 && unlink(context, "/tmp/nsfs-held") == 0, "close final root handle and original covered inode")
    let ipcRoot = Int32(vopen(context, "/proc/self/ns/ipc"))
    expect(ipcRoot >= 0 && POSIXVFS.fstat(context, fd: ipcRoot, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == IPCNamespaces.identifier(0),
           "IPC namespace opens an actual distinct nsfs object")
    expect(Namespaces.unshare(&task, flags: Namespaces.newIPC, multithreaded: true) == 0, "create isolated IPC domain for namespace handle")
    let privateIPC = task.ipc
    hostNamespaces = task; hostProcSnapshots[101]!.namespaces = task
    let ipcHeld = Int32(vopen(context, "/proc/thread-self/ns/ipc"))
    expect(ipcHeld >= 0 && POSIXVFS.fstat(context, fd: ipcHeld, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == IPCNamespaces.identifier(privateIPC),
           "IPC handle retains selected task domain")
    let ipcCaller = ProcessManager.currentProcess()!
    expect(NamespaceFiles.setns(ipcCaller, fd: ipcRoot, type: Namespaces.newNetwork) == -22 && ipcCaller.pointee.namespaces.ipc == privateIPC,
           "network type cannot accept an IPC namespace object")
    expect(NamespaceFiles.setns(ipcCaller, fd: ipcRoot, type: Namespaces.newIPC) == 0 && IPCNamespaces.valid(privateIPC),
           "IPC namespace descriptor keeps domain after task leaves")
    task = ipcCaller.pointee.namespaces; hostNamespaces = task; hostProcSnapshots[101]!.namespaces = task
    expect(POSIXVFS.close(context, fd: ipcHeld) == 0 && !IPCNamespaces.valid(privateIPC), "last IPC nsfs handle release reclaims object")
    expect(POSIXVFS.close(context, fd: ipcRoot) == 0, "close root IPC handle")
    Namespaces.releaseTask(task)
    hostNamespaces = savedNamespaces; hostProcSnapshots[101]!.namespaces = savedNamespaces
    expect(Heap.currentBytes == baseline, "nsfs temporary leases and handles fully reclaim metadata")
    mountNamespaceFileTests(context)
    utsPIDNamespaceFileTests(context)
}

private func mountNamespaceFileTests(_ context: Context) {
    let baseline = Heap.currentBytes
    let savedSnapshot = hostProcSnapshots[101]!
    func bind(_ files: Context, _ source: String, _ target: String) -> Int64 {
        path(source) { s, sl in path(target) { t, tl in
            Mounts.mount(files, source: s, sourceLength: sl, target: t, targetLength: tl,
                filesystem: nil, filesystemLength: 0, flags: 0x1000, data: nil, dataLength: 0)
        } }
    }
    let rootNamespace = context.pointee.mountNamespace
    let root = Int32(vopen(context, "/proc/self/ns/mnt"))
    expect(root >= 0 && POSIXVFS.fstat(context, fd: root, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == Mounts.namespaceFileIdentifier(rootNamespace),
           "proc mount namespace descriptor captures actual mount tree identity")
    expect(mkdir(context, "/tmp/mntns-tree") == 0, "create mount namespace isolation directory")
    let holder = Int32(vopen(context, "/tmp/mntns-held", 0xc2))
    expect(holder >= 0 && POSIXVFS.close(context, fd: holder) == 0, "create namespace bind destination")
    let creator = POSIXVFS.cloneContext(context)!
    expect(Mounts.unshare(creator) == 0, "create independent mount namespace for target process")
    let privateNamespace = creator.pointee.mountNamespace
    expect(path("/tmp/mntns-tree") { t, tl in path("tmpfs") { f, fl in
        Mounts.mount(creator, source: nil, sourceLength: 0, target: t, targetLength: tl,
            filesystem: f, filesystemLength: fl, flags: 0, data: nil, dataLength: 0)
    } } == 0, "mount real private filesystem in target namespace")
    let privateFile = Int32(vopen(creator, "/tmp/mntns-tree/private", 0xc2))
    expect(privateFile >= 0 && write(creator, privateFile, "private-view") == 12
           && POSIXVFS.close(creator, fd: privateFile) == 0 && stat(context, "/tmp/mntns-tree/private") == -2,
           "private mount data is absent from original namespace")
    hostProcSnapshots[4040] = savedSnapshot
    hostProcSnapshots[4040]!.pid = 4040; hostProcSnapshots[4040]!.tgid = 4040
    hostProcSnapshots[4040]!.context = creator
    let selected = Int32(vopen(context, "/proc/4040/ns/mnt"))
    expect(selected >= 0 && POSIXVFS.fstat(context, fd: selected, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == Mounts.namespaceFileIdentifier(privateNamespace),
           "other-process mount namespace handle refers to selected namespace")
    let worker = POSIXVFS.cloneContext(context, shareDescriptors: true)!
    expect(chdir(worker, "/tmp") == 0, "mount worker starts with distinct cwd before setns")
    worker.pointee.creationMask = 0o077
    hostProcSnapshots[101]!.context = worker
    let caller = ProcessManager.currentProcess()!
    caller.pointee.credentials.effective &= ~(UInt64(1) << LinuxCapability.systemChroot)
    expect(NamespaceFiles.setns(caller, fd: selected, type: NamespaceFiles.mountFlag) == -1
           && worker.pointee.mountNamespace == rootNamespace && cwd(worker) == "/tmp",
           "mount setns requires chroot capability without changing state")
    caller.pointee.credentials = hostCredentials
    caller.pointee.credentials.effective &= ~(UInt64(1) << LinuxCapability.systemAdmin)
    expect(NamespaceFiles.setns(caller, fd: selected, type: 0) == -1,
           "mount setns requires administration capability")
    caller.pointee.credentials = hostCredentials
    POSIXVFS.retainContext(worker)
    expect(NamespaceFiles.setns(caller, fd: selected, type: NamespaceFiles.mountFlag) == -22
           && worker.pointee.mountNamespace == rootNamespace, "mount setns rejects shared CLONE_FS object")
    POSIXVFS.destroyContext(worker)
    expect(NamespaceFiles.setns(caller, fd: selected, type: NamespaceFiles.mountFlag) == 0
           && worker.pointee.mountNamespace == privateNamespace && cwd(worker) == "/"
           && worker.pointee.rootLocation.namespace == privateNamespace && worker.pointee.creationMask == 0o077,
           "private filesystem context joins mount tree and resets root/cwd while preserving umask")
    let retained = Int32(vopen(worker, "/tmp/mntns-tree/private"))
    expect(retained >= 0 && read(context, retained, 32).1 == "private-view",
           "setns preserves shared descriptor table and opens from selected mount tree")
    expect(stat(context, "/tmp/mntns-tree/private") == -2 && context.pointee.mountNamespace == rootNamespace,
           "other shared-FD task keeps its original mount view")
    expect(bind(worker, "/proc/self/ns/mnt", "/tmp/mntns-held") == -22,
           "binding a mount namespace into itself is rejected without a reference cycle")
    expect(bind(worker, "/proc/self/fd/\(root)", "/tmp/mntns-held") == -22,
           "binding an older mount namespace into a newer namespace is rejected")
    POSIXVFS.destroyContext(creator); hostProcSnapshots.removeValue(forKey: 4040)
    expect(vopen(context, "/proc/4040/ns/mnt") == -2 && Mounts.namespaceValid(privateNamespace),
           "mount namespace handle and joined worker survive creator process exit")
    expect(NamespaceFiles.setns(caller, fd: root, type: 0) == 0 && cwd(worker) == "/"
           && worker.pointee.mountNamespace == rootNamespace,
           "original mount handle restores actual root and cwd")
    expect(POSIXVFS.seek(context, fd: retained, offset: 0, whence: 0) == 0 && read(context, retained, 32).1 == "private-view",
           "old data descriptor retains its original mount after setns")
    hostProcSnapshots[101]!.context = context
    expect(bind(context, "/proc/self/fd/\(selected)", "/tmp/mntns-held") == 0,
           "older mount namespace may bind a younger namespace handle")
    let copied = POSIXVFS.createContext()!
    expect(Mounts.unshare(copied) == 0 && stat(copied, "/tmp/mntns-held") == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) != Mounts.namespaceFileIdentifier(privateNamespace),
           "mount namespace cloning excludes namespace-file binds and prevents future cycles")
    POSIXVFS.destroyContext(copied)
    POSIXVFS.destroyContext(worker)
    expect(POSIXVFS.close(context, fd: retained) == 0 && POSIXVFS.close(context, fd: selected) == 0,
           "close private mount path and namespace handle")
    expect(Mounts.namespaceValid(privateNamespace), "bind mount alone retains target namespace")
    expect(path("/tmp/mntns-held") { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == 0
           && !Mounts.namespaceValid(privateNamespace), "last namespace bind release reclaims private mount tree")
    expect(POSIXVFS.close(context, fd: root) == 0 && unlink(context, "/tmp/mntns-held") == 0
           && unlink(context, "/tmp/mntns-tree", directory: true) == 0, "remove mount namespace fixtures")
    hostProcSnapshots[101] = savedSnapshot
    for _ in 0..<(Mounts.maximumNamespaces * 2) {
        let temporary = POSIXVFS.createContext()!
        expect(Mounts.unshare(temporary) == 0, "mount namespace slot can be reused")
        let namespace = temporary.pointee.mountNamespace
        hostProcSnapshots[101]!.context = temporary
        let handle = Int32(vopen(temporary, "/proc/self/ns/mnt"))
        expect(handle >= 0 && POSIXVFS.close(temporary, fd: handle) == 0, "own mount namespace handle closes without self retention")
        POSIXVFS.destroyContext(temporary)
        expect(!Mounts.namespaceValid(namespace), "namespace descriptor does not leave self-reference cycle")
    }
    hostProcSnapshots[101] = savedSnapshot
    expect(Heap.currentBytes == baseline, "mount namespace handles, joins and cycles reclaim exact heap baseline")
}

private func utsPIDNamespaceFileTests(_ context: Context) {
    let baseline = Heap.currentBytes
    let savedSnapshot = hostProcSnapshots[101]!, savedNamespaces = hostNamespaces
    let prepared = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 101, globalTGID: 101, thread: false)
    expect(prepared.1 == 0 && prepared.0 != nil, "UTS/PID nsfs caller owns real namespace references")
    var task = prepared.0!; Namespaces.commitTask(task)
    hostNamespaces = task; hostProcSnapshots[101]!.namespaces = task
    func join(_ fd: Int32, _ kind: UInt64 = 0, privileged: Bool = true) -> Int64 {
        let caller = ProcessManager.currentProcess()!
        if !privileged { caller.pointee.credentials.effective = 0 }
        let result = NamespaceFiles.setns(caller, fd: fd, type: kind)
        task = caller.pointee.namespaces; hostNamespaces = task; hostProcSnapshots[101]!.namespaces = task
        return result
    }
    func link(_ name: String) -> String {
        let length = path(name) { POSIXVFS.readlinkAt(context, dirfd: -100, path: $0, length: $1, buffer: buffer, count: 128) }
        if length < 0 { return "error:\(length)" }
        return String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(length)), as: UTF8.self)
    }
    let rootUTS = Int32(vopen(context, "/proc/self/ns/uts"))
    let rootPID = Int32(vopen(context, "/proc/thread-self/ns/pid"))
    expect(rootUTS >= 0 && rootPID >= 0, "UTS and PID namespace paths expose actual descriptors")
    expect(POSIXVFS.fstat(context, fd: rootUTS, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == Namespaces.utsIdentifier(0),
           "root UTS descriptor captures stable backend identity")
    expect(POSIXVFS.fstat(context, fd: rootPID, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == Namespaces.pidIdentifier(0),
           "root PID descriptor captures stable backend identity")
    expect(link("/proc/self/ns/uts") == "uts:[\(Namespaces.utsIdentifier(0))]"
           && link("/proc/thread-self/ns/pid") == "pid:[\(Namespaces.pidIdentifier(0))]",
           "UTS and PID magic links use their real type and namespace identity")
    let utsPrepared = Namespaces.prepareTask(parent: task, globalTID: 4041, globalTGID: 4041, thread: false, flags: Namespaces.newUTS)
    expect(utsPrepared.1 == 0 && utsPrepared.0 != nil, "create actual UTS handle target")
    let utsCreator = utsPrepared.0!; Namespaces.commitTask(utsCreator)
    let privateUTS = utsCreator.uts, privateUTSIdentity = Namespaces.utsIdentifier(privateUTS)
    expect(path("retained-uts") { Namespaces.setName(uts: privateUTS, domain: false, bytes: $0, length: $1, privileged: true) } == 0,
           "configure isolated UTS target before joining")
    hostProcSnapshots[4041] = savedSnapshot
    hostProcSnapshots[4041]!.pid = 4041; hostProcSnapshots[4041]!.tgid = 4041
    hostProcSnapshots[4041]!.namespaces = utsCreator
    let utsHandle = Int32(vopen(context, "/proc/4041/ns/uts"))
    expect(utsHandle >= 0 && POSIXVFS.fstatFS(context, fd: utsHandle, buffer: statBuffer) == 0
           && statBuffer.load(as: UInt64.self) == NamespaceFiles.filesystemMagic,
           "UTS descriptor has a real nsfs mount")
    expect(link("/proc/4041/ns/uts") == "uts:[\(privateUTSIdentity)]", "other-task UTS link selects requested namespace")
    expect(join(utsHandle, Namespaces.newUTS, privileged: false) == -1 && task.uts == 0,
           "UTS descriptor join checks administration capability")
    expect(join(utsHandle, Namespaces.newPID) == -22 && task.uts == 0,
           "PID type rejects a UTS descriptor")
    expect(join(utsHandle) == 0 && task.uts == privateUTS && Namespaces.writeUname(uts: task.uts, buffer: buffer) == 0
           && String(cString: buffer.advanced(by: 65).assumingMemoryBound(to: CChar.self)) == "retained-uts",
           "setns adopts actual hostname state from UTS descriptor")
    let point = Int32(vopen(context, "/tmp/utsns-held", 0xc2))
    expect(point >= 0 && POSIXVFS.close(context, fd: point) == 0, "create UTS namespace bind destination")
    expect(path("/proc/4041/ns/uts") { s, sl in path("/tmp/utsns-held") { t, tl in
        Mounts.mount(context, source: s, sourceLength: sl, target: t, targetLength: tl,
            filesystem: nil, filesystemLength: 0, flags: 0x1000, data: nil, dataLength: 0)
    } } == 0, "bind UTS namespace object")
    Namespaces.releaseTask(utsCreator); hostProcSnapshots.removeValue(forKey: 4041)
    expect(POSIXVFS.close(context, fd: utsHandle) == 0 && join(rootUTS, Namespaces.newUTS) == 0
           && Namespaces.utsIdentifier(privateUTS) == privateUTSIdentity,
           "bind alone retains UTS after creator exit, descriptor close and caller departure")
    let boundUTS = Int32(vopen(context, "/tmp/utsns-held"))
    expect(boundUTS >= 0 && join(boundUTS) == 0 && task.uts == privateUTS,
           "bound UTS namespace can be rejoined after creating task exits")
    expect(join(rootUTS) == 0 && POSIXVFS.close(context, fd: boundUTS) == 0
           && path("/tmp/utsns-held") { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == 0
           && Namespaces.utsIdentifier(privateUTS) == 0 && unlink(context, "/tmp/utsns-held") == 0,
           "final UTS namespace mount release reclaims backend state")

    let pidPrepared = Namespaces.prepareTask(parent: task, globalTID: 4043, globalTGID: 4043, thread: false, flags: Namespaces.newPID)
    expect(pidPrepared.1 == 0 && pidPrepared.0 != nil, "create live PID namespace handle target")
    let pidCreator = pidPrepared.0!; Namespaces.commitTask(pidCreator)
    let privatePID = pidCreator.activePID, privatePIDIdentity = Namespaces.pidIdentifier(privatePID)
    hostProcSnapshots[4043] = savedSnapshot
    hostProcSnapshots[4043]!.pid = 4043; hostProcSnapshots[4043]!.tgid = 4043
    hostProcSnapshots[4043]!.namespaces = pidCreator
    let pidHandle = Int32(vopen(context, "/proc/4043/ns/pid"))
    expect(pidHandle >= 0 && link("/proc/4043/ns/pid") == "pid:[\(privatePIDIdentity)]"
           && path("/proc/4043/ns/pid") { POSIXVFS.statFS(context, path: $0, length: $1, buffer: statBuffer) } == 0
           && statBuffer.load(as: UInt64.self) == NamespaceFiles.filesystemMagic,
           "other-process PID namespace has real link, identity and nsfs filesystem")
    expect(join(pidHandle, Namespaces.newPID, privileged: false) == -1 && task.childrenPID == 0,
           "PID namespace descriptor join checks administration capability")
    expect(join(pidHandle, Namespaces.newUTS) == -22 && task.childrenPID == 0,
           "UTS type rejects a PID namespace descriptor")
    expect(join(pidHandle, Namespaces.newPID) == 0 && task.childrenPID == privatePID && task.activePID == 0
           && link("/proc/self/ns/pid") == "pid:[\(Namespaces.pidIdentifier(0))]",
           "PID setns changes only future children and proc self remains active namespace")
    let future = Namespaces.prepareTask(parent: task, globalTID: 4044, globalTGID: 4044, thread: false)
    expect(future.1 == 0 && future.0 != nil, "fork using selected PID namespace succeeds")
    Namespaces.commitTask(future.0!)
    expect(future.0!.activePID == privatePID && Namespaces.visibleID(global: 4044, in: privatePID) == 2,
           "fork through namespace handle joins existing init as PID2")
    Namespaces.releaseTask(future.0!)
    expect(join(rootPID) == 0 && Namespaces.markInitExited(global: 4043, namespace: privatePID),
           "restore parent children namespace before target init exits")
    Namespaces.releaseTask(pidCreator); hostProcSnapshots.removeValue(forKey: 4043)
    expect(vopen(context, "/proc/4043/ns/pid") == -2 && Namespaces.pidIdentifier(privatePID) == privatePIDIdentity,
           "open PID descriptor survives init exit without exposing phantom process")
    expect(join(pidHandle) == 0 && task.activePID == 0 && task.childrenPID == privatePID,
           "held dead PID namespace may still be selected for future children")
    expect(Namespaces.prepareTask(parent: task, globalTID: 4045, globalTGID: 4045, thread: false).1 == -12,
           "fork through dead PID namespace descriptor reports ENOMEM")
    expect(join(rootPID) == 0 && POSIXVFS.close(context, fd: pidHandle) == 0 && Namespaces.pidIdentifier(privatePID) == 0,
           "closing final dead PID namespace handle reclaims backend")
    expect(POSIXVFS.close(context, fd: rootUTS) == 0 && POSIXVFS.close(context, fd: rootPID) == 0,
           "close original UTS and PID namespace handles")
    Namespaces.releaseTask(task)
    hostNamespaces = savedNamespaces; hostProcSnapshots[101] = savedSnapshot
    expect(Heap.currentBytes == baseline, "UTS and PID namespace descriptors and bind mounts recover exact heap baseline")
}
