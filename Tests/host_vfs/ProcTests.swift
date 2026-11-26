private func procRootIdentityChecks(_ context: Context) {
    let baseline = Heap.currentBytes
    let original = Int32(vopen(context, "/proc", 0x204000))
    expect(original >= 0 && POSIXVFS.fstat(context, fd: original, buffer: statBuffer) == 0,
           "open proc root through O_PATH for runtime safety validation")
    let originalDevice = statBuffer.load(as: UInt64.self)
    expect(statBuffer.load(fromByteOffset: 8, as: UInt64.self) == 1, "proc root exposes Linux inode one")
    let originalNode = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(context, fd: original)!].node)
    let originalSerial = POSIXVFS.nodes![originalNode].serial
    expect(stat(context, "/proc") == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == 1,
           "proc root path stat agrees with held descriptor")
    let listing = Int32(vopen(context, "/proc", 0x4000))
    expect(listing >= 0 && POSIXVFS.getdents64(context, fd: listing, buffer: buffer, count: 24) == 24
           && buffer.load(as: UInt64.self) == 1 && buffer.load(fromByteOffset: 19, as: UInt8.self) == 46,
           "proc root directory dot entry reports the same public inode")
    expect(POSIXVFS.close(context, fd: listing) == 0, "close proc root enumeration")
    expect(mkdir(context, "/tmp/proc-inode-view") == 0, "create proc identity mountpoint")
    expect(path("/tmp/proc-inode-view") { target, targetLength in
        path("proc") { type, typeLength in
            Mounts.mount(context, source: nil, sourceLength: 0, target: target, targetLength: targetLength,
                filesystem: type, filesystemLength: typeLength, flags: 0, data: nil, dataLength: 0)
        }
    } == 0, "mount independent proc filesystem")
    let fresh = Int32(vopen(context, "/tmp/proc-inode-view", 0x204000))
    expect(fresh >= 0 && POSIXVFS.fstat(context, fd: fresh, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == 1 && statBuffer.load(as: UInt64.self) != originalDevice,
           "fresh proc root has filesystem-local inode one on its own device")
    let freshNode = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(context, fd: fresh)!].node)
    expect(POSIXVFS.nodes![freshNode].serial != originalSerial && POSIXVFS.nodes![originalNode].serial == originalSerial,
           "public proc inode mapping preserves distinct internal allocation identities")
    expect(stat(context, "/tmp/proc-inode-view/self") == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) != 1,
           "proc child directory is not reported as a filesystem root")
    expect(POSIXVFS.close(context, fd: fresh) == 0 && path("/tmp/proc-inode-view") {
        Mounts.unmount(context, target: $0, length: $1, flags: 0)
    } == 0, "unmount independent proc filesystem after closing its handle")
    expect(POSIXVFS.fstat(context, fd: original, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == 1 && statBuffer.load(as: UInt64.self) == originalDevice,
           "original held proc identity remains stable after another proc mount lifecycle")
    expect(POSIXVFS.close(context, fd: original) == 0 && unlink(context, "/tmp/proc-inode-view", directory: true) == 0,
           "release proc root identity fixtures")
    expect(Heap.currentBytes == baseline, "proc root identity checks reclaim all temporary metadata")
}

private func procExecutableChecks(_ context: Context) {
    let baseline = Heap.currentBytes
    let originalSnapshot = hostProcSnapshots[101]!
    let otherSnapshot = hostProcSnapshots[202]!
    let display: StaticString = "/tmp/proc-executable"
    func linkText(_ name: String, directory: Int32 = -100) -> (Int64, String) {
        path(name) {
            let count = POSIXVFS.readlinkAt(context, dirfd: directory, path: $0, length: $1, buffer: buffer, count: 8192)
            let text = count > 0 ? String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(count)), as: UTF8.self) : ""
            return (count, text)
        }
    }
    let writer = Int32(vopen(context, "/tmp/proc-executable", 0xc2, 0o755))
    expect(writer >= 0 && write(context, writer, "pinned-image") == 12 && POSIXVFS.close(context, fd: writer) == 0,
           "create executable inode fixture")
    let selected = path("/tmp/proc-executable") { POSIXVFS.openExecutable(context, dirfd: -100, path: $0, length: $1) }
    expect(selected.1 == 0 && selected.0 != nil, "capture executable inode and mount lease")
    let executable = selected.0!
    hostProcSnapshots[101]!.executableFile = executable
    hostProcSnapshots[101]!.executable = display.utf8Start
    hostProcSnapshots[101]!.executableLength = display.utf8CodeUnitCount
    let first = Int32(vopen(context, "/proc/self/exe"))
    let linkHandle = Int32(vopen(context, "/proc/self/exe", 0x208000))
    expect(first >= 0 && read(context, first, 6).1 == "pinned", "proc exe reopens actual loaded inode")
    expect(linkHandle >= 0 && POSIXVFS.fstat(context, fd: linkHandle, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o120000,
           "O_PATH NOFOLLOW holds executable magic link itself")
    expect(linkText("", directory: linkHandle).1 == "/tmp/proc-executable", "held executable symlink readlink names captured inode")
    expect(vopen(context, "/proc/self/exe", 0x8000) == -40, "ordinary O_NOFOLLOW rejects executable magic link")
    expect(stat(context, "/proc/self/exe") == 0 && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == executable.serial,
           "proc exe followed stat reports actual pinned inode")
    expect(rename(context, "/tmp/proc-executable", "/tmp/proc-executable-renamed") == 0,
           "rename running executable without changing image identity")
    let replacement = Int32(vopen(context, "/tmp/proc-executable", 0xc2, 0o755))
    expect(replacement >= 0 && write(context, replacement, "replacement") == 11 && POSIXVFS.close(context, fd: replacement) == 0,
           "replace original executable pathname with another inode")
    let renamed = Int32(vopen(context, "/proc/self/exe"))
    expect(renamed >= 0 && read(context, renamed, 32).1 == "pinned-image" && read(context, first, 32).1 == "-image",
           "proc executable reopen stays on loaded inode with independent offsets")
    expect(linkText("/proc/self/exe").1 == "/tmp/proc-executable-renamed", "executable readlink follows live inode rename")
    expect(mkdir(context, "/tmp/proc-executable-jail") == 0, "create executable chroot fixture")
    let isolated = POSIXVFS.cloneContext(context)!
    let captured = Int32(vopen(isolated, "/proc/self", 0x204000))
    expect(captured >= 0 && path("/tmp/proc-executable-jail") { Mounts.changeRoot(isolated, path: $0, length: $1) } == 0
           && chdir(isolated, "/") == 0, "capture proc task directory before chroot")
    expect(vopen(isolated, "/tmp/proc-executable") == -2, "chroot cannot resolve original executable pathname")
    let afterRoot = Int32(vopen(isolated, "exe", 0, 0, captured))
    expect(afterRoot >= 0 && read(isolated, afterRoot, 32).1 == "pinned-image",
           "captured proc directory follows executable inode independently of caller chroot")
    expect(unlink(context, "/tmp/proc-executable-renamed") == 0, "unlink loaded image while lease survives")
    let unlinked = Int32(vopen(context, "/proc/self/exe"))
    expect(unlinked >= 0 && read(context, unlinked, 32).1 == "pinned-image",
           "unlinked executable remains reopenable from actual image lease")
    expect(linkText("/proc/self/exe").1.hasSuffix(" (deleted)"), "unlinked executable readlink marks deleted entry")
    hostProcSnapshots[202]!.executableFile = executable
    let savedCredentials = hostCredentials
    hostCredentials.filesystemUID = 1001; hostCredentials.effective = 0
    expect(vopen(context, "/proc/202/exe") == -13 && stat(context, "/proc/202/exe") == -13
           && linkText("/proc/202/exe").0 == -13, "executable magic links enforce process inspection permission")
    hostCredentials = savedCredentials
    POSIXVFS.destroyContext(isolated)
    expect(unlink(context, "/tmp/proc-executable-jail", directory: true) == 0, "remove executable chroot fixture")
    for fd in [first, renamed, unlinked] { expect(POSIXVFS.close(context, fd: fd) == 0, "close proc executable data handles") }
    let memory = path("proc-image") { Int32(POSIXVFS.memoryCreate(context, name: $0, length: $1, flags: 1)) }
    expect(memory >= 0 && write(context, memory, "memfd-image") == 11, "create anonymous executable image fixture")
    let selectedMemory = path("") { POSIXVFS.openExecutable(context, dirfd: memory, path: $0, length: $1, flags: 0x1000) }
    expect(selectedMemory.1 == 0 && selectedMemory.0 != nil && POSIXVFS.close(context, fd: memory) == 0,
           "anonymous executable lease outlives originating descriptor")
    let memoryFile = selectedMemory.0!
    hostProcSnapshots[101]!.executableFile = memoryFile
    let memoryReader = Int32(vopen(context, "/proc/self/exe"))
    expect(memoryReader >= 0 && read(context, memoryReader, 32).1 == "memfd-image",
           "proc executable reads page-backed anonymous image")
    expect(linkText("", directory: linkHandle).1 == "/memfd:proc-image (deleted)",
           "held proc executable symlink reflects actual replacement image and anonymous name")
    expect(POSIXVFS.close(context, fd: memoryReader) == 0 && POSIXVFS.close(context, fd: linkHandle) == 0,
           "close anonymous executable and held magic link")
    hostProcSnapshots[101] = originalSnapshot; hostProcSnapshots[202] = otherSnapshot
    POSIXVFS.releaseExecutable(memoryFile); POSIXVFS.releaseExecutable(executable)
    expect(unlink(context, "/tmp/proc-executable") == 0, "remove independent replacement executable")
    expect(Heap.currentBytes == baseline, "executable pins, memfd data and captured directories reclaim exact heap baseline")
}

private func procTaskChecks(_ context: Context) {
    let baseline = Heap.currentBytes
    let savedSnapshot = hostProcSnapshots[101]!, savedNamespaces = hostNamespaces
    let savedCredentials = hostCredentials
    let leaderResult = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 101, globalTGID: 101, thread: false)
    expect(leaderResult.1 == 0 && leaderResult.0 != nil, "task directory leader has real namespace identity")
    var leader = leaderResult.0!; Namespaces.commitTask(leader)
    let workerResult = Namespaces.prepareTask(parent: leader, globalTID: 111, globalTGID: 101,
                                             thread: true, flags: Namespaces.newNetwork)
    expect(workerResult.1 == 0 && workerResult.0 != nil, "task directory worker has a distinct network namespace")
    let worker = workerResult.0!; Namespaces.commitTask(worker)
    hostNamespaces = leader; hostProcSnapshots[101]!.namespaces = leader
    hostProcSnapshots[111] = savedSnapshot
    hostProcSnapshots[111]!.pid = 111; hostProcSnapshots[111]!.namespaces = worker
    let privateID = NetworkNamespaces.identifier(worker.network)
    func openedIdentity(_ name: String, _ dirfd: Int32 = -100) -> Int32 {
        let fd = Int32(vopen(context, name, 0x80000, 0, dirfd))
        expect(fd >= 0 && POSIXVFS.fstat(context, fd: fd, buffer: statBuffer) == 0,
               "open genuine namespace through proc task path \(name)")
        expect(statBuffer.load(fromByteOffset: 8, as: UInt64.self) == privateID,
               "proc task path selects actual worker namespace \(name)")
        return fd
    }
    func directoryNames(_ fd: Int32) -> [String: UInt64] {
        var names: [String: UInt64] = [:]
        while true {
            let size = POSIXVFS.getdents64(context, fd: fd, buffer: buffer, count: 48)
            expect(size >= 0, "task directory supports partial getdents reads")
            if size == 0 { return names }
            var offset = 0
            while offset < Int(size) {
                let record = buffer.advanced(by: offset)
                let length = Int(record.load(fromByteOffset: 16, as: UInt16.self))
                expect(length >= 24 && offset + length <= Int(size)
                       && record.load(fromByteOffset: 18, as: UInt8.self) == 4,
                       "task directory emits valid aligned directory records")
                let bytes = record.advanced(by: 19).assumingMemoryBound(to: UInt8.self)
                var count = 0; while bytes[count] != 0 { count += 1 }
                let name = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
                expect(names[name] == nil, "task directory does not duplicate a member across partial reads")
                names[name] = record.load(as: UInt64.self)
                offset += length
            }
        }
    }
    let original = Int32(vopen(context, "/proc/self/ns/net"))
    expect(original >= 0, "hold leader network namespace for restoration")
    let exact = openedIdentity("/proc/101/task/111/ns/net")
    let selfPath = openedIdentity("/proc/self/task/111/ns/net")
    let tasks = Int32(vopen(context, "/proc/self/task", 0x4000))
    let member = Int32(vopen(context, "111", 0x204000, 0, tasks))
    expect(tasks >= 0 && member >= 0, "capture actual task list and O_PATH member directory")
    let names = directoryNames(tasks)
    expect(Set(names.keys) == Set([".", "..", "101", "111"]), "enumeration includes only actual group members and hides templates")
    expect(POSIXVFS.fstat(context, fd: tasks, buffer: statBuffer) == 0
           && names["."] == statBuffer.load(fromByteOffset: 8, as: UInt64.self), "task list dot inode agrees with fstat")
    expect(POSIXVFS.fstat(context, fd: member, buffer: statBuffer) == 0
           && names["111"] == statBuffer.load(fromByteOffset: 8, as: UInt64.self)
           && names["101"] != names["111"], "each task directory has a stable distinct public inode")
    for invalid in ["202", "0", "0111", "-1", "111x", ".task-template"] {
        expect(vopen(context, invalid + "/ns/net", 0, 0, tasks) == -2,
               "task directory rejects foreign or invalid member \(invalid)")
    }
    hostCurrentTID = 202
    let relative = openedIdentity("ns/net", member)
    let magic = openedIdentity("/proc/self/fd/\(member)/ns/net")
    expect(POSIXVFS.close(context, fd: relative) == 0 && POSIXVFS.close(context, fd: magic) == 0,
           "captured task dirfd and magic link keep member identity across caller changes")
    hostCredentials.filesystemUID = 1001; hostCredentials.effectiveUID = 1001; hostCredentials.effective = 0
    expect(vopen(context, "/proc/101/task/111/ns/net") == -13
           && vopen(context, "ns/net", 0, 0, member) == -13,
           "task namespace paths enforce target inspection permissions even through captured directories")
    hostCredentials = savedCredentials; hostCurrentTID = 101
    expect(chdir(context, "/proc/101/task/111") == 0 && cwd(context) == "/proc/101/task/111",
           "task cwd renders actual numeric member without internal template names")
    let fromCWD = openedIdentity("ns/net")
    let copied = POSIXVFS.cloneContext(context)!
    let cloned = Int32(vopen(copied, "ns/net"))
    expect(cloned >= 0 && POSIXVFS.fstat(copied, fd: cloned, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == privateID,
           "forked filesystem context retains captured task cwd identities")
    POSIXVFS.destroyContext(copied)
    let sibling = Int32(vopen(context, "../101/ns/net"))
    expect(sibling >= 0 && POSIXVFS.fstat(context, fd: sibling, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == NetworkNamespaces.identifier(leader.network),
           "task parent traversal selects requested sibling instead of current thread")
    expect(chdir(context, "/") == 0, "leave task cwd")
    let ownerTraversal = openedIdentity("/proc/111/task/101/../../ns/net")
    for fd in [selfPath, fromCWD, sibling, ownerTraversal] {
        expect(POSIXVFS.close(context, fd: fd) == 0, "close temporary task namespace descriptor")
    }
    let cover = Int32(vopen(context, "/tmp/proc-task-held", 0xc2))
    expect(cover >= 0 && POSIXVFS.close(context, fd: cover) == 0, "create task namespace bind destination")
    expect(path("/proc/101/task/111/ns/net") { source, sl in path("/tmp/proc-task-held") { target, tl in
        Mounts.mount(context, source: source, sourceLength: sl, target: target, targetLength: tl,
                     filesystem: nil, filesystemLength: 0, flags: 0x1000, data: nil, dataLength: 0)
    }} == 0, "Moby task namespace bind captures a real backend lease")
    hostProcSnapshots.removeValue(forKey: 111); Namespaces.releaseTask(worker)
    expect(vopen(context, "/proc/101/task/111/ns/net") == -2
           && vopen(context, "ns/net", 0, 0, member) == -2, "exited member disappears through absolute and captured-dirfd paths")
    expect(POSIXVFS.seek(context, fd: tasks, offset: 0, whence: 0) == 0
           && Set(directoryNames(tasks).keys) == Set([".", "..", "101"]), "task enumeration observes thread exit on rewind")
    let bound = openedIdentity("/tmp/proc-task-held")
    let caller = ProcessManager.currentProcess()!
    expect(NamespaceFiles.setns(caller, fd: exact, type: Namespaces.newNetwork) == 0,
           "held task namespace handle remains joinable after worker exits")
    leader = caller.pointee.namespaces; hostNamespaces = leader; hostProcSnapshots[101]!.namespaces = leader
    expect(NamespaceFiles.setns(caller, fd: original, type: Namespaces.newNetwork) == 0, "restore actual leader network domain")
    leader = caller.pointee.namespaces; hostNamespaces = leader; hostProcSnapshots[101]!.namespaces = leader
    for fd in [original, exact, bound, tasks, member] { expect(POSIXVFS.close(context, fd: fd) == 0, "close retained proc task descriptor") }
    expect(path("/tmp/proc-task-held") { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == 0
           && !NetworkNamespaces.valid(worker.network) && unlink(context, "/tmp/proc-task-held") == 0,
           "final task namespace mount release reclaims the actual network object")
    Namespaces.releaseTask(leader)
    hostProcSnapshots[101] = savedSnapshot; hostNamespaces = savedNamespaces
    expect(Heap.currentBytes == baseline, "task directory and namespace paths return every inode mount and heap lease")
    procTaskPIDNamespaceChecks(context)
}

private func procTaskPIDNamespaceChecks(_ context: Context) {
    let baseline = Heap.currentBytes
    let savedNamespaces = hostNamespaces, savedTID = hostCurrentTID
    let leaderResult = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 4111, globalTGID: 4111,
                                             thread: false, flags: Namespaces.newPID)
    expect(leaderResult.1 == 0 && leaderResult.0 != nil, "create task fixture PID namespace")
    let leader = leaderResult.0!; Namespaces.commitTask(leader)
    let workerResult = Namespaces.prepareTask(parent: leader, globalTID: 4112, globalTGID: 4111, thread: true)
    expect(workerResult.1 == 0 && workerResult.0 != nil, "create actual thread local PID identity")
    let worker = workerResult.0!; Namespaces.commitTask(worker)
    for task in [leader, worker] {
        hostProcSnapshots[task.globalTID] = hostProcSnapshots[101]
        hostProcSnapshots[task.globalTID]!.pid = task.globalTID; hostProcSnapshots[task.globalTID]!.tgid = 4111
        hostProcSnapshots[task.globalTID]!.namespaces = task
    }
    hostCurrentTID = 4111; hostNamespaces = leader
    expect(mkdir(context, "/tmp/proc-task-local") == 0, "create PID namespace proc mount target")
    expect(path("/tmp/proc-task-local") { target, tl in path("proc") { fs, fl in
        Mounts.mount(context, source: nil, sourceLength: 0, target: target, targetLength: tl,
                     filesystem: fs, filesystemLength: fl, flags: 0, data: nil, dataLength: 0)
    }} == 0, "fresh proc mount captures task PID namespace")
    let descriptor = Int32(vopen(context, "/tmp/proc-task-local/1/task/2/ns/net"))
    expect(descriptor >= 0 && POSIXVFS.fstat(context, fd: descriptor, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == NetworkNamespaces.identifier(worker.network),
           "task namespace path translates both local process and local thread identifiers")
    expect(vopen(context, "/tmp/proc-task-local/1/task/4112/ns/net") == -2
           && vopen(context, "/tmp/proc-task-local/101/task/101/ns/net") == -2,
           "mounted proc does not accept global TIDs or expose invisible ancestor tasks")
    let member = Int32(vopen(context, "/tmp/proc-task-local/1/task/2", 0x204000))
    hostCurrentTID = 101; hostNamespaces = savedNamespaces
    let relative = Int32(vopen(context, "ns/net", 0, 0, member))
    expect(relative >= 0, "captured task directory preserves mount observer PID namespace across callers")
    expect(chdir(context, "/tmp/proc-task-local/1/task/2") == 0 && cwd(context) == "/tmp/proc-task-local/1/task/2",
           "task cwd renders IDs in the mounted proc observer namespace")
    expect(chdir(context, "/") == 0, "leave namespace-local task directory")
    for fd in [descriptor, member, relative] { expect(POSIXVFS.close(context, fd: fd) == 0, "close local-ID task namespace descriptor") }
    expect(path("/tmp/proc-task-local") { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == 0
           && unlink(context, "/tmp/proc-task-local", directory: true) == 0, "unmount and remove namespace-local proc tree")
    for task in [worker, leader] { hostProcSnapshots.removeValue(forKey: task.globalTID); Namespaces.releaseTask(task) }
    hostCurrentTID = savedTID; hostNamespaces = savedNamespaces
    expect(Heap.currentBytes == baseline, "local task namespace proc mount returns all references")
}

func procVFSTests() {
    expect(POSIXVFS.initializeProcFiles(), "mount actual proc/sys namespace")
    expect(POSIXVFS.initializeProcFiles(), "proc init idempotent")
    expect(Cgroups.initialize(), "proc membership controller init")
    expect(Cgroups.registerTask(tid: 101, tgid: 101, inheritingTID: 0), "proc live task registration")
    let image: StaticString = "/bin/proc-host"
    let root = VirtualMemory.create()!
    expect(VirtualMemory.map(root: root, address: 0x10000, length: 4096, protection: 5), "proc executable mapping")
    hostProcSnapshots[101] = ProcProcessSnapshot(pid: 101, tgid: 101, parent: 1, group: 101, session: 101,
        state: 82, threads: 1, startedTicks: 1200, userTicks: 330, root: root,
        executable: image.utf8Start, executableLength: image.utf8CodeUnitCount)
    hostProcSnapshots[202] = hostProcSnapshots[101]
    hostProcSnapshots[202]!.pid = 202; hostProcSnapshots[202]!.tgid = 202
    hostCurrentTID = 101
    let context = POSIXVFS.createContext()!
    hostProcSnapshots[101]!.context = context
    hostProcSnapshots[202]!.context = context
    let baseline = Heap.currentBytes
    procRootIdentityChecks(context)
    procRootEnumerationChecks(context)
    let old = Int32(vopen(context, "/proc/self/status"))
    expect(old >= 0, "open dynamic status")
    let snapshot = read(context, old, 8192, offset: 0).1
    expect(snapshot.contains("Pid:\t101\n") && snapshot.contains("Threads:\t1\n"), "status is live task data")
    hostProcSnapshots[101]!.threads = 3
    let fresh = Int32(vopen(context, "/proc/self/status"))
    expect(read(context, fresh, 8192).1.contains("Threads:\t3\n"), "new open obtains new snapshot")
    expect(read(context, old, 8192, offset: 0).1 == snapshot, "old open keeps stable snapshot")
    let prefix = read(context, old, 7).1
    let duplicate = Int32(POSIXVFS.dup(context, oldFD: old))
    expect(prefix + read(context, duplicate, 8192).1 == snapshot, "dup shares snapshot offset")
    expect(POSIXVFS.seek(context, fd: old, offset: 0, whence: 0) == 0, "proc seek")
    expect(read(context, duplicate, 8192).1 == snapshot, "seek affects shared OFD")
    for fd in [old, fresh, duplicate] { expect(POSIXVFS.close(context, fd: fd) == 0, "close status snapshot") }
    expect(Heap.currentBytes == baseline, "snapshot allocations fully reclaimed")
    let directory = Int32(vopen(context, "/proc/self", 0x4000))
    expect(directory >= 0, "open proc process directory")
    hostCurrentTID = 202
    let relative = Int32(vopen(context, "status", 0, 0, directory))
    expect(read(context, relative, 8192).1.contains("Pid:\t101\n"), "openat retains process directory target")
    expect(POSIXVFS.close(context, fd: relative) == 0, "close relative proc snapshot")
    expect(chdir(context, "/proc/self") == 0, "chdir into process directory")
    hostCurrentTID = 101
    let fromCWD = Int32(vopen(context, "status"))
    expect(read(context, fromCWD, 8192).1.contains("Pid:\t202\n"), "cwd retains target PID across caller changes")
    expect(POSIXVFS.close(context, fd: fromCWD) == 0 && chdir(context, "/") == 0, "close cwd proc snapshot")
    expect(POSIXVFS.close(context, fd: directory) == 0, "close process directory")
    let numeric = Int32(vopen(context, "/proc/101/status"))
    expect(read(context, numeric, 8192).1.contains("Pid:\t101\n"), "numeric PID lookup")
    expect(POSIXVFS.close(context, fd: numeric) == 0, "close numeric status")
    expect(vopen(context, "/proc/999999/status") == -2, "missing task returns ENOENT")
    expect(vopen(context, "/proc/self/ns/cgroup") == -2, "no invented cgroup namespace")
    let mapFD = Int32(vopen(context, "/proc/self/maps"))
    let oldMaps = read(context, mapFD, 8192, offset: 0).1
    expect(oldMaps.contains("00010000-00011000 r-xp"), "maps uses actual VM")
    expect(VirtualMemory.mapAnonymous(root: root, address: 0x30000, length: 8192, protection: 3) == 0, "add real mapping")
    let newMaps = Int32(vopen(context, "/proc/self/maps"))
    expect(read(context, newMaps, 8192).1.contains("00030000-00032000 rw-p"), "fresh maps observes reservation")
    expect(read(context, mapFD, 8192, offset: 0).1 == oldMaps, "maps snapshot survives VMA changes")
    expect(POSIXVFS.close(context, fd: mapFD) == 0 && POSIXVFS.close(context, fd: newMaps) == 0, "close maps snapshots")
    let cpu = Int32(vopen(context, "/sys/devices/system/cpu/online"))
    expect(read(context, cpu, 16).1 == "0\n", "registered CPU set")
    let cpuNode = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(context, fd: cpu)!].node)
    expect(POSIXVFS.procFilesystem(node: cpuNode) == 0x62656572, "snapshot preserves sysfs identity")
    expect(POSIXVFS.close(context, fd: cpu) == 0, "close CPU snapshot")
    let linkLength = path("/proc/self/exe") {
        POSIXVFS.readlinkAt(context, dirfd: -100, path: $0, length: $1, buffer: buffer, count: 8192)
    }
    expect(linkLength == Int64(image.utf8CodeUnitCount), "readlink executable length")
    expect(String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(linkLength)), as: UTF8.self) == "/bin/proc-host", "readlink actual executable")
    expect(vopen(context, "/proc/self/status", 1) == -30, "proc writable open rejected")
    expect(vopen(context, "/proc/forged", 0x41) == -30, "proc fake file creation rejected")
    expect(mkdir(context, "/sys/forged") == -30, "sysfs fake directory creation rejected")
    expect(unlink(context, "/proc/self/status") == -30, "proc inode unlink rejected")
    expect(rename(context, "/proc/self/status", "/tmp/stolen-status") == -30, "proc rename rejected")
    expect(link(context, "/proc/self/status", "/tmp/aliased-status") == -30, "proc hardlink rejected")
    expect(Heap.currentBytes == baseline, "all proc snapshot buffers reclaimed")
    let oom = Int32(vopen(context, "/proc/self/oom_score_adj", 2))
    expect(oom >= 0 && read(context, oom, 16).1 == "0\n", "OOM control reads actual initial process setting")
    expect(write(context, oom, "500\n") == 4 && hostProcSnapshots[101]!.oomScoreAdjustment == 500, "OOM control updates actual target setting")
    expect(write(context, oom, "500\0") == 4 && hostProcSnapshots[101]!.oomScoreAdjustment == 500, "OOM control accepts runc's NUL-terminated numeric payload")
    expect(write(context, oom, "500\0unused") == 10 && hostProcSnapshots[101]!.oomScoreAdjustment == 500, "OOM control parsing stops at NUL while accounting the full write")
    expect(read(context, oom, 16, offset: 0).1 == "500\n", "OOM pread observes live setting through existing OFD")
    expect(read(context, oom, 2, offset: 1).1 == "00", "OOM control partial reads and offsets")
    for value in ["1001", "-1001", "garbage", "5 0", "+", "", "99999999999999999999999"] {
        expect(write(context, oom, value) == -22 && hostProcSnapshots[101]!.oomScoreAdjustment == 500, "invalid OOM setting preserves process state")
    }
    let savedCredentials = hostCredentials
    hostCredentials.effective &= ~(UInt64(1) << LinuxCapability.systemResource)
    expect(write(context, oom, "400") == -13 && hostProcSnapshots[101]!.oomScoreAdjustment == 500, "lowering OOM adjustment requires resource capability")
    expect(write(context, oom, " 600\n") == 5 && hostProcSnapshots[101]!.oomScoreAdjustment == 600, "unprivileged OOM increase allowed")
    hostCredentials = savedCredentials
    expect(write(context, oom, "-1000") == 5 && read(context, oom, 16, offset: 0).1 == "-1000\n", "privileged OOM immunity setting roundtrips")
    expect(write(context, oom, "0") == 1 && POSIXVFS.close(context, fd: oom) == 0, "restore and close OOM control")
    expect(Heap.currentBytes == baseline, "OOM control holds no synthetic snapshot allocation")
    procFDTests(context)
    namespaceFileTests(context)
    procTaskChecks(context)
    procExecutableChecks(context)
    POSIXVFS.destroyContext(context)
    Cgroups.unregisterTask(tid: 101)
    hostCurrentTID = 0; hostProcSnapshots.removeAll()
    VirtualMemory.destroy(root: root)
}
