// VFS integration for dynamic proc/sys files. Named nodes describe the virtual
// namespace; each open gets a private immutable snapshot inode. dup/fork share
// that open description and offset, and its final close frees the snapshot.
extension POSIXVFS {
    static let procTaskDirectoryCode: UInt32 = 25
    static let procTaskMemberCode: UInt32 = 26
    private static var procRootNode = -1
    private static var sysRootNode = -1

    static func procCallerTID() -> Int32 { ProcessManager.currentProcess()?.pointee.pid ?? 0 }

    static func procExecutableLocation(pid: Int32, pidNamespace: Int32) -> (VFSLocation?, Int64) {
        if Namespaces.visibleID(global: pid, in: pidNamespace) == 0 { return (nil, -2) }
        guard let process = ProcessManager.procSnapshot(pid: pid), let executable = process.executableFile else { return (nil, -2) }
        if !ProcFiles.mayInspect(pid: pid) { return (nil, -13) }
        if !executableValid(executable) { return (nil, -2) }
        return (executable.location, 0)
    }

    private static func procExecutableReadlink(_ context: UnsafeMutablePointer<VFSContext>,
                                               pid: Int32, pidNamespace: Int32,
                                               buffer: UnsafeMutableRawPointer, count: Int) -> Int64? {
        guard let process = ProcessManager.procSnapshot(pid: pid), let file = process.executableFile else { return nil }
        let target = procExecutableLocation(pid: pid, pidNamespace: pidNamespace)
        guard target.0 != nil else { return target.1 }
        var output = ProcLinkText(bytes: buffer.assumingMemoryBound(to: UInt8.self), capacity: count)
        if let (name, length) = memoryName(node: file.node) {
            output.text("/memfd:")
            for i in 0..<length { output.byte(name[i]) }
            output.text(" (deleted)")
        } else {
            let result = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maximumPathBytes) { storage -> Int64 in
                let bytes = storage.baseAddress!
                var length = Mounts.path(file.location, relativeTo: context.pointee.rootLocation,
                                         buffer: bytes, capacity: maximumPathBytes)
                if length == -2 {
                    length = Mounts.path(file.location,
                        relativeTo: VFSLocation(namespace: file.location.namespace, mount: 0, node: 0),
                        buffer: bytes, capacity: maximumPathBytes)
                }
                if length >= 0 {
                    for i in 0..<Int(length) { output.byte(bytes[i]) }
                } else if let name = process.executable, process.executableLength > 0 {
                    // Unlinked inode data stays pinned. Its original display
                    // name is owned by ProcessShared independently of argv.
                    for i in 0..<process.executableLength { output.byte(name[i]) }
                } else { return length }
                return 0
            }
            if result < 0 { return result }
            if nodes![file.node].links == 0 { output.text(" (deleted)") }
        }
        return Int64(min(output.length, count))
    }

    private static func procCreate(parent: Int, name: StaticString, directory: Bool, code: UInt32 = 0) -> Int {
        let result = createNode(parent: parent, path: name.utf8Start, start: 0,
            count: name.utf8CodeUnitCount, kind: directory ? 2 : 12, permissions: directory ? 0o555 : 0o444)
        if result >= 0 { nodes![Int(result)].readOnly = true; nodes![Int(result)].procCode = code }
        return Int(result)
    }

    static func populateProcRoot(root: Int) -> Bool {
        nodes![root].readOnly = true
        nodes![root].procCode = 100
        let selfNode = procCreate(parent: root, name: "self", directory: true, code: 1)
        let threadNode = procCreate(parent: root, name: "thread-self", directory: true, code: 14)
        if selfNode < 0 || threadNode < 0 { return false }
        let tasks = procCreate(parent: selfNode, name: "task", directory: true, code: procTaskDirectoryCode)
        if tasks < 0 { return false }
        let member = procCreate(parent: tasks, name: ".task-template", directory: true, code: procTaskMemberCode)
        if member < 0 { return false }
        for parent in [selfNode, threadNode, member] {
            if procCreate(parent: parent, name: "stat", directory: false, code: 2) < 0 { return false }
            if procCreate(parent: parent, name: "status", directory: false, code: 3) < 0 { return false }
            if procCreate(parent: parent, name: "maps", directory: false, code: 4) < 0 { return false }
            if procCreate(parent: parent, name: "mountinfo", directory: false, code: 5) < 0 { return false }
            if procCreate(parent: parent, name: "mounts", directory: false, code: 6) < 0 { return false }
            if procCreate(parent: parent, name: "cgroup", directory: false, code: 7) < 0 { return false }
            let executable = procCreate(parent: parent, name: "exe", directory: false, code: 8)
            if executable < 0 { return false }
            nodes![executable].mode = 0o120777
            let descriptors = procCreate(parent: parent, name: "fd", directory: true, code: 15)
            if descriptors < 0 { return false }
            let descriptor = procCreate(parent: descriptors, name: ".fd-template", directory: false, code: 16)
            if descriptor < 0 { return false }
            nodes![descriptor].mode = 0o120700
            let namespaces = procCreate(parent: parent, name: "ns", directory: true, code: 18)
            if namespaces < 0 { return false }
            let network = procCreate(parent: namespaces, name: "net", directory: false, code: NamespaceFiles.networkCode)
            if network < 0 { return false }
            nodes![network].mode = 0o120777
            let ipc = procCreate(parent: namespaces, name: "ipc", directory: false, code: NamespaceFiles.ipcCode)
            if ipc < 0 { return false }
            nodes![ipc].mode = 0o120777
            let mount = procCreate(parent: namespaces, name: "mnt", directory: false, code: NamespaceFiles.mountCode)
            if mount < 0 { return false }
            nodes![mount].mode = 0o120777
            let uts = procCreate(parent: namespaces, name: "uts", directory: false, code: NamespaceFiles.utsCode)
            if uts < 0 { return false }
            nodes![uts].mode = 0o120777
            let pid = procCreate(parent: namespaces, name: "pid", directory: false, code: NamespaceFiles.pidCode)
            if pid < 0 { return false }
            nodes![pid].mode = 0o120777
            let oom = procCreate(parent: parent, name: "oom_score_adj", directory: false, code: 20)
            if oom < 0 { return false }
            nodes![oom].readOnly = false; nodes![oom].mode = 0o100644
        }
        if procCreate(parent: root, name: "mounts", directory: false, code: 6) < 0 { return false }
        if procCreate(parent: root, name: "cgroups", directory: false, code: 9) < 0 { return false }
        if procCreate(parent: root, name: "cpuinfo", directory: false, code: 13) < 0 { return false }
        if procCreate(parent: root, name: "meminfo", directory: false, code: 17) < 0 { return false }
        return true
    }

    static func initializeProcFiles() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if procRootNode >= 0 { return true }
        procRootNode = procCreate(parent: 0, name: "proc", directory: true)
        sysRootNode = procCreate(parent: 0, name: "sys", directory: true)
        if procRootNode < 0 || sysRootNode < 0 { return false }
        if !populateProcRoot(root: procRootNode) { return false }
        let devices = procCreate(parent: sysRootNode, name: "devices", directory: true)
        if devices < 0 { return false }
        let system = procCreate(parent: devices, name: "system", directory: true)
        if system < 0 { return false }
        let cpu = procCreate(parent: system, name: "cpu", directory: true)
        if cpu < 0 { return false }
        if procCreate(parent: cpu, name: "online", directory: false, code: 10) < 0 { return false }
        if procCreate(parent: cpu, name: "possible", directory: false, code: 11) < 0 { return false }
        if procCreate(parent: cpu, name: "present", directory: false, code: 12) < 0 { return false }
        ProcFiles.setOnlineCPUs(mask: 1)
        if ProcFiles.recordMount(path: "/", filesystem: "ramfs", source: "ramfs", options: "rw", superOptions: "rw", deviceMinor: 1) < 0 { return false }
        if ProcFiles.recordMount(path: "/proc", filesystem: "proc", source: "proc", options: "rw,nosuid,nodev,noexec", superOptions: "rw", deviceMinor: 2) < 0 { return false }
        if ProcFiles.recordMount(path: "/sys", filesystem: "sysfs", source: "sysfs", options: "ro,nosuid,nodev,noexec", superOptions: "ro", deviceMinor: 3) < 0 { return false }
        return true
    }

    static func procLookup(parent: Int, path: UnsafePointer<UInt8>, start: Int, count: Int,
                           pidNamespace: Int32 = 0) -> (Int, Int32)? {
        if parent < 0 || nodes![parent].procCode != 100 || count <= 0 { return nil }
        var selfNode = -1
        var threadNode = -1
        for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(parent) {
            let child = Int(entries![i].node)
            if nodes![child].procCode == 1 { selfNode = child }
            if nodes![child].procCode == 14 { threadNode = child }
        }
        let selfName: StaticString = "self"
        let threadName: StaticString = "thread-self"
        var isSelf = count == selfName.utf8CodeUnitCount
        var isThread = count == threadName.utf8CodeUnitCount
        for i in 0..<count {
            if isSelf && path[start + i] != selfName.utf8Start[i] { isSelf = false }
            if isThread && path[start + i] != threadName.utf8Start[i] { isThread = false }
        }
        if isSelf || isThread {
            guard let task = ProcessManager.currentProcess() else { return nil }
            let global = isThread ? task.pointee.pid : task.pointee.tgid
            if Namespaces.visibleID(global: global, in: pidNamespace) == 0 { return (-1, 0) }
            return (isThread ? threadNode : selfNode, global)
        }
        guard let pid = procDecimalID(path: path, start: start, count: count),
              let global = Namespaces.globalID(local: pid, in: pidNamespace),
              ProcessManager.procThreadExists(pid: global) || ProcessManager.procProcessExists(pid: global) else { return nil }
        return (selfNode, global)
    }

    private static func procDecimalID(path: UnsafePointer<UInt8>, start: Int, count: Int) -> Int32? {
        if count == 0 || path[start] == 48 { return nil }
        var value: Int32 = 0
        for i in 0..<count {
            let digit = path[start + i]
            if digit < 48 || digit > 57 || value > (Int32.max - Int32(digit - 48)) / 10 { return nil }
            value = value * 10 + Int32(digit - 48)
        }
        return value > 0 ? value : nil
    }

    // A captured task path has two identities: the task owning /proc/PID/task
    // and the selected member TID. Keep both across openat, cwd and magic FDs;
    // a visible TID from another group must never turn into an alias here.
    static func procTaskCheck(pid: Int32, owner: Int32, pidNamespace: Int32) -> Int64 {
        if owner == 0 { return 0 }
        guard Namespaces.visibleID(global: owner, in: pidNamespace) != 0,
              Namespaces.visibleID(global: pid, in: pidNamespace) != 0,
              ProcessManager.procThreadExists(pid: owner), ProcessManager.procThreadExists(pid: pid),
              let group = ProcessManager.procSnapshot(pid: owner),
              let member = ProcessManager.procSnapshot(pid: pid), group.tgid == member.tgid else { return -2 }
        return 0
    }

    static func procTaskLookup(parent: Int, path: UnsafePointer<UInt8>, start: Int, count: Int,
                               owner: Int32, pidNamespace: Int32) -> (Int, Int32)? {
        if nodes![parent].procCode != procTaskDirectoryCode { return nil }
        guard owner != 0, let tid = procDecimalID(path: path, start: start, count: count),
              let global = Namespaces.globalID(local: tid, in: pidNamespace),
              procTaskCheck(pid: global, owner: owner, pidNamespace: pidNamespace) == 0 else { return (-1, 0) }
        for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(parent) {
            let node = Int(entries![i].node)
            if nodes![node].procCode == procTaskMemberCode { return (node, global) }
        }
        return (-1, 0)
    }

    static func procTaskInode(node: Int, pid: Int32, owner: Int32) -> UInt64 {
        let code = nodes![node].procCode
        if pid != 0 && (code == 1 || code == 14) {
            return (nodes![node].serial << 32) ^ UInt64(UInt32(bitPattern: pid))
        }
        if owner != 0 && (code == procTaskDirectoryCode || code == procTaskMemberCode) {
            let identity = code == procTaskDirectoryCode ? owner : pid
            return (nodes![node].serial << 32) ^ UInt64(UInt32(bitPattern: identity))
        }
        return inodeNumber(node: node)
    }

    static func procTaskStat(node: Int, pid: Int32, owner: Int32, pidNamespace: Int32,
                             buffer: UnsafeMutableRawPointer) -> Int64? {
        let code = nodes![node].procCode
        if code == 1 || code == 14 {
            guard pid != 0, Namespaces.visibleID(global: pid, in: pidNamespace) != 0,
                  ProcessManager.procThreadExists(pid: pid) ||
                    (code == 1 && ProcessManager.procProcessExists(pid: pid)) else { return -2 }
            writeStat(node: node, buffer: buffer)
            buffer.storeBytes(of: procTaskInode(node: node, pid: pid, owner: 0), toByteOffset: 8, as: UInt64.self)
            if let credentials = ProcessManager.procSnapshot(pid: pid)?.credentials {
                buffer.storeBytes(of: credentials.effectiveUID, toByteOffset: 24, as: UInt32.self)
                buffer.storeBytes(of: credentials.effectiveGID, toByteOffset: 28, as: UInt32.self)
            }
            return 0
        }
        if code != procTaskDirectoryCode && code != procTaskMemberCode { return nil }
        if owner == 0 { return -2 }
        let result = procTaskCheck(pid: pid, owner: owner, pidNamespace: pidNamespace)
        if result < 0 { return result }
        writeStat(node: node, buffer: buffer)
        buffer.storeBytes(of: procTaskInode(node: node, pid: pid, owner: owner), toByteOffset: 8, as: UInt64.self)
        if let credentials = ProcessManager.procSnapshot(pid: pid)?.credentials {
            buffer.storeBytes(of: credentials.effectiveUID, toByteOffset: 24, as: UInt32.self)
            buffer.storeBytes(of: credentials.effectiveGID, toByteOffset: 28, as: UInt32.self)
        }
        return 0
    }

    private static func procFile(node: Int, pid: Int32, pidNamespace: Int32 = 0) -> ProcFile? {
        let code = nodes![node].procCode
        let target = pid != 0 ? pid : (ProcessManager.currentProcess()?.pointee.tgid ?? 0)
        switch code {
        case 2: return ProcFile(kind: .stat, pid: target, pidNamespace: pidNamespace)
        case 3: return ProcFile(kind: .status, pid: target, pidNamespace: pidNamespace)
        case 4: return ProcFile(kind: .maps, pid: target, pidNamespace: pidNamespace)
        case 5: return ProcFile(kind: .mountinfo, pid: target, pidNamespace: pidNamespace)
        case 6: return ProcFile(kind: .mounts, pid: nodes![Int(nodes![node].parent)].procCode == 100 ? 0 : target, pidNamespace: pidNamespace)
        case 7: return ProcFile(kind: .cgroup, pid: target, pidNamespace: pidNamespace)
        case 8: return ProcFile(kind: .executableLink, pid: target, pidNamespace: pidNamespace)
        case 9: return ProcFile(kind: .cgroups)
        case 10: return ProcFile(kind: .cpuOnline)
        case 11: return ProcFile(kind: .cpuPossible)
        case 12: return ProcFile(kind: .cpuPresent)
        case 13: return ProcFile(kind: .cpuInfo)
        case 17: return ProcFile(kind: .memInfo)
        case 20: return ProcFile(kind: .oomScoreAdjustment, pid: target, pidNamespace: pidNamespace)
        default: return nil
        }
    }

    static func procOpen(_ context: UnsafeMutablePointer<VFSContext>, node: Int, flags: UInt32, pid: Int32,
                         location: VFSLocation, pidNamespace: Int32 = 0) -> Int64? {
        if nodes![node].procCode == 20 {
            if Namespaces.visibleID(global: pid, in: pidNamespace) == 0 || ProcessManager.procSnapshot(pid: pid) == nil { return -2 }
            if flags & 0x4000 != 0 { return -20 }
            guard let fd = freeDescriptor(context) else { return -24 }
            guard let open = allocateDescription(node: node, flags: flags & ~UInt32(0x40 | 0x80 | 0x200 | closeExecFlag), location: location) else { return -23 }
            descriptions![open].procPID = pid; descriptions![open].procNamespace = pidNamespace
            context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
            return Int64(fd)
        }
        if nodes![node].procCode == 15 {
            if Namespaces.visibleID(global: pid, in: pidNamespace) == 0 || ProcessManager.procSnapshot(pid: pid)?.context == nil { return -2 }
            if !ProcFiles.mayInspect(pid: pid) { return -13 }
            return nil
        }
        guard let file = procFile(node: node, pid: pid, pidNamespace: pidNamespace) else { return nil }
        if flags & (readWriteMask | 0x40 | 0x200 | 0x400) != 0 { return -30 }
        if flags & 0x4000 != 0 { return -20 }
        if file.kind == .executableLink {
            if flags & 0x8000 != 0 { return -40 }
            if !ProcFiles.mayInspect(pid: file.pid) { return -13 }
            guard let process = ProcessManager.procSnapshot(pid: file.pid), let executable = process.executableFile else { return -2 }
            return reopenExecutable(context, file: executable, flags: flags)
        }
        guard let fd = freeDescriptor(context) else { return -24 }
        var capacity = 4096
        while capacity <= 256 * 1024 {
            guard let storage = Heap.allocate(byteCount: capacity) else { return -12 }
            let length = ProcFiles.render(file, buffer: storage, capacity: capacity)
            if length == -28 { Heap.deallocate(storage); capacity *= 2; continue }
            if length < 0 { Heap.deallocate(storage); return length }
            guard let snapshot = allocateNode(kind: 12, mode: 0o100444, parent: 0) else { Heap.deallocate(storage); return -28 }
            nodes![snapshot].links = 0
            nodes![snapshot].serial = nodes![node].serial
            nodes![snapshot].readOnly = true
            nodes![snapshot].procCode = nodes![node].procCode
            nodes![snapshot].filesystem = nodes![node].filesystem
            nodes![snapshot].data = storage.assumingMemoryBound(to: UInt8.self)
            nodes![snapshot].size = Int(length)
            nodes![snapshot].capacity = capacity
            let snapshotLocation = VFSLocation(namespace: location.namespace, mount: location.mount, node: Int32(snapshot))
            guard let open = allocateDescription(node: snapshot, flags: flags & ~closeExecFlag, location: snapshotLocation) else {
                freeNodeIfUnreferenced(snapshot); return -23
            }
            descriptions![open].procPID = file.pid
            descriptions![open].procNamespace = pidNamespace
            context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
            return Int64(fd)
        }
        return -28
    }

    static func procStat(_ context: UnsafeMutablePointer<VFSContext>, node: Int, pid: Int32,
                         flags: UInt32, buffer: UnsafeMutableRawPointer, pidNamespace: Int32 = 0) -> Int64? {
        guard let file = procFile(node: node, pid: pid, pidNamespace: pidNamespace) else { return nil }
        if file.pid != 0 && ProcessManager.procSnapshot(pid: file.pid) == nil { return -2 }
        if file.kind == .executableLink && flags & 0x100 == 0 {
            let target = procExecutableLocation(pid: file.pid, pidNamespace: pidNamespace)
            guard let executable = target.0 else { return target.1 }
            writeStat(node: Int(executable.node), buffer: buffer)
            return 0
        }
        writeStat(node: node, buffer: buffer)
        return 0
    }

    static func readlinkAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                           path: UnsafePointer<UInt8>, length: Int,
                           buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if count <= 0 { return -22 }
        var lookup: VFSLookup
        if length == 0 {
            guard let open = openIndex(context, fd: dirfd) else { return -9 }
            let value = descriptions![open]
            lookup = VFSLookup(node: Int(value.node), procPID: value.procPID, procNamespace: value.procNamespace,
                               procFD: value.procFD, procTaskOwner: value.procTaskOwner, location: Mounts.description(open))
        } else { lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: false) }
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        if let kind = NamespaceFiles.templateKind(node: lookup.node) {
            let target = NamespaceFiles.target(pid: lookup.procPID, observer: lookup.procNamespace, kind: kind)
            guard let namespace = target.0 else { return target.1 }
            return NamespaceFiles.readlink(namespace: namespace, kind: kind, buffer: buffer, count: count)
        }
        if nodes![lookup.node].procCode == 16 {
            return procFDReadlink(context, pid: lookup.procPID, fd: lookup.procFD,
                                  pidNamespace: lookup.procNamespace, buffer: buffer, count: count)
        }
        if let (target, targetLength) = symbolicLinkTarget(node: lookup.node) {
            let copied = min(targetLength, count)
            for i in 0..<copied { buffer.storeBytes(of: target[i], toByteOffset: i, as: UInt8.self) }
            return Int64(copied)
        }
        if nodes![lookup.node].procCode == 1 || nodes![lookup.node].procCode == 14 {
            guard let task = ProcessManager.procSnapshot(pid: lookup.procPID) else { return -2 }
            let file = ProcFile(kind: nodes![lookup.node].procCode == 1 ? .selfLink : .threadSelfLink,
                pid: lookup.procPID, tgid: task.tgid, pidNamespace: lookup.procNamespace)
            return ProcFiles.readlink(file, buffer: buffer, capacity: count)
        }
        guard let file = procFile(node: lookup.node, pid: lookup.procPID, pidNamespace: lookup.procNamespace) else { return -22 }
        if file.kind == .executableLink,
           let result = procExecutableReadlink(context, pid: file.pid, pidNamespace: file.pidNamespace,
                                                buffer: buffer, count: count) { return result }
        return ProcFiles.readlink(file, buffer: buffer, capacity: count)
    }

    static func procFilesystem(node: Int) -> UInt64? {
        let magic = Mounts.filesystemMagic(node: node)
        return magic == 0x9fa0 || magic == 0x62656572 ? magic : nil
    }
}
