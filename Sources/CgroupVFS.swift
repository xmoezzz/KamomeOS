// Concrete VFS view of the devices controller. These are control inodes backed
// by Cgroups state, not mutable regular files containing a fabricated snapshot.
private struct CgroupInode {
    var serial: UInt64 = 0
    var group: Int32 = -1
    var file: UInt8 = 0                 // 0 is a group directory.
}

extension POSIXVFS {
    static let cgroupControlKind: UInt32 = 13
    private static var cgroupInodes: UnsafeMutablePointer<CgroupInode>?
    private static var cgroupMountNode = -1

    private static func cgroupMetadata(_ node: Int) -> CgroupInode? {
        guard node >= 0, node < maximumNodes, let nodes, let table = cgroupInodes,
              table[node].group >= 0, table[node].serial == nodes[node].serial,
              nodes[node].links != 0 else { return nil }
        return table[node]
    }

    private static func cgroupMakeNode(parent: Int, name: UnsafePointer<UInt8>, length: Int,
                                      kind: UInt32, mode: UInt32) -> Int64 {
        let type: UInt32 = kind == 2 ? 0o40000 : 0o100000
        guard let node = allocateNode(kind: kind, mode: type | (mode & 0o777), parent: parent) else { return -28 }
        guard allocateName(parent: parent, node: node, path: name, start: 0, count: length) != nil else {
            nodes![node].links = 0; freeNodeIfUnreferenced(node); return -28
        }
        if kind == 2 { nodes![parent].links += 1 }
        nodes![parent].modified = Clock.realtimeMilliseconds()
        nodes![parent].changed = nodes![parent].modified
        return Int64(node)
    }

    private static func cgroupDeleteEntry(_ entry: Int) {
        let node = Int(entries![entry].node)
        let parent = Int(entries![entry].parent)
        clearName(entry)
        cgroupInodes![node] = CgroupInode()
        if nodes![node].kind == 2 { nodes![node].links = 0; nodes![parent].links -= 1 }
        else { nodes![node].links -= 1 }
        nodes![parent].modified = Clock.realtimeMilliseconds()
        nodes![parent].changed = nodes![parent].modified
        freeNodeIfUnreferenced(node)
    }

    private static func cgroupControlName(_ file: CgroupFile) -> StaticString {
        switch file {
        case .devicesList: return "devices.list"
        case .devicesAllow: return "devices.allow"
        case .devicesDeny: return "devices.deny"
        case .tasks: return "tasks"
        case .procs: return "cgroup.procs"
        }
    }

    private static func cgroupPopulate(directory: Int, group: Int32) -> Bool {
        cgroupInodes![directory] = CgroupInode(serial: nodes![directory].serial, group: group)
        for raw: UInt8 in 1...5 {
            let file = CgroupFile(rawValue: raw)!
            let name = cgroupControlName(file)
            let permissions: UInt32 = file == .devicesList ? 0o444 :
                (file == .devicesAllow || file == .devicesDeny ? 0o200 : 0o644)
            let created = cgroupMakeNode(parent: directory, name: name.utf8Start,
                length: name.utf8CodeUnitCount, kind: cgroupControlKind, mode: permissions)
            if created < 0 { return false }
            let node = Int(created)
            cgroupInodes![node] = CgroupInode(serial: nodes![node].serial, group: group, file: raw)
        }
        return true
    }

    private static func cgroupHaveSlots(_ required: Int) -> Bool {
        var inodes = 0
        var names = 0
        for i in 1..<maximumNodes where nodes![i].kind == 0 { inodes += 1 }
        for i in 0..<maximumNodes where entries![i].node < 0 { names += 1 }
        return inodes >= required && names >= required
    }

    // Invoked after POSIXVFS and ProcFiles mount registration are initialized.
    // This profile has one mounted v1 devices hierarchy and no cgroup namespace.
    static func initializeCgroups() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if cgroupMountNode >= 0 { return true }
        guard nodes != nil, Cgroups.initialize() else { return false }
        if cgroupInodes == nil {
            guard let storage = Heap.allocate(byteCount: maximumNodes * MemoryLayout<CgroupInode>.stride) else { return false }
            let table = storage.bindMemory(to: CgroupInode.self, capacity: maximumNodes)
            table.initialize(repeating: CgroupInode(), count: maximumNodes)
            cgroupInodes = table
        }
        // Reserve for missing ancestor directories plus the mounted root/controls.
        if !cgroupHaveSlots(9) { return false }
        let sys: StaticString = "/sys"
        let fs: StaticString = "/sys/fs"
        let cgroup: StaticString = "/sys/fs/cgroup"
        for step in 0..<3 {
            let path = step == 0 ? sys : (step == 1 ? fs : cgroup)
            let lookup = resolve(nil, dirfd: atCurrentDirectory, path: path.utf8Start, length: path.utf8CodeUnitCount)
            if lookup.error != 0 { return false }
            if lookup.node >= 0 {
                if nodes![lookup.node].kind != 2 { return false }
                nodes![lookup.node].readOnly = true
            } else {
                let created = cgroupMakeNode(parent: lookup.parent, name: path.utf8Start.advanced(by: lookup.lastStart),
                    length: lookup.lastLength, kind: 2, mode: 0o555)
                if created < 0 { return false }
                nodes![Int(created)].readOnly = true
            }
        }
        let mount: StaticString = "/sys/fs/cgroup/devices"
        let lookup = resolve(nil, dirfd: atCurrentDirectory, path: mount.utf8Start, length: mount.utf8CodeUnitCount)
        if lookup.error != 0 || lookup.node >= 0 { return false }
        let created = cgroupMakeNode(parent: lookup.parent, name: mount.utf8Start.advanced(by: lookup.lastStart),
                                    length: lookup.lastLength, kind: 2, mode: 0o755)
        if created < 0 { return false }
        let node = Int(created)
        if !cgroupPopulate(directory: node, group: Cgroups.rootGroup) { return false }
        let mountID = ProcFiles.recordMount(path: mount, filesystem: "cgroup", source: "cgroup",
            options: "rw,nosuid,nodev,noexec", superOptions: "rw,devices", deviceMinor: 4, parentID: 3)
        if mountID < 0 { return false }
        cgroupMountNode = node
        return true
    }

    static func cgroupNamespaceProtected(node: Int) -> Bool { cgroupMetadata(node) != nil }
    static func cgroupFilesystem(node: Int) -> Bool { cgroupMetadata(node) != nil }

    // nil means that an ordinary VFS operation should handle this parent.
    static func cgroupMkdir(parent: Int, name: UnsafePointer<UInt8>, length: Int, mode: UInt32) -> Int64? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let info = cgroupMetadata(parent) else { return nil }
        if info.file != 0 { return -20 }
        if !cgroupHaveSlots(6) { return -28 }
        let group = Cgroups.create(parent: info.group, name: name, length: length)
        if group < 0 { return group }
        let created = cgroupMakeNode(parent: parent, name: name, length: length, kind: 2, mode: mode)
        if created < 0 { _ = Cgroups.remove(group: Int32(group)); return created }
        // Preflight above covers every allocation and name entry under this IRQ
        // guard, so populate cannot run out of resources after publishing a name.
        if !cgroupPopulate(directory: Int(created), group: Int32(group)) {
            for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(created) { cgroupDeleteEntry(i) }
            for i in 0..<maximumNodes where entries![i].node == Int32(created) { cgroupDeleteEntry(i); break }
            _ = Cgroups.remove(group: Int32(group))
            return -28
        }
        return 0
    }

    static func cgroupUnlink(node: Int, entry: Int, flags: UInt32) -> Int64? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let info = cgroupMetadata(node) else { return nil }
        if node == cgroupMountNode { return -16 }
        if info.file != 0 { return -1 }
        if flags & 0x200 == 0 { return -21 }
        if entry < 0 { return -22 }
        // Reject open directories/control files, including cwd and shared OFDs.
        // Therefore a removed group slot cannot alias an old descriptor.
        if nodes![node].references != 0 { return -16 }
        for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(node) {
            let child = Int(entries![i].node)
            if nodes![child].kind == 2 { return -39 }
            if nodes![child].references != 0 { return -16 }
        }
        let removed = Cgroups.remove(group: info.group)
        if removed < 0 { return removed }
        for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(node) { cgroupDeleteEntry(i) }
        cgroupDeleteEntry(entry)
        return 0
    }

    static func cgroupOpen(node: Int, flags: UInt32, tid: Int32) -> Int64? {
        if let info = cgroupMetadata(node), let file = CgroupFile(rawValue: info.file) {
            let access = flags & readWriteMask
            if file == .devicesList && access != 0 { return -13 }
            if (file == .devicesAllow || file == .devicesDeny) && access != 1 { return -13 }
            return 0
        }
        // tid=0 is an explicit kernel-context open, never an unregistered guest.
        if !Cgroups.ready || tid == 0 { return nil }
        guard let device = deviceInformation(node: node) else { return nil }
        let mode = flags & readWriteMask
        let access = mode == 0 ? Cgroups.readAccess :
            (mode == 1 ? Cgroups.writeAccess : Cgroups.readAccess | Cgroups.writeAccess)
        return Cgroups.allowsDevice(tid: tid, type: device.type, major: device.major,
            minor: device.minor, access: access) ? 0 : -1
    }

    static func cgroupRead(node: Int, buffer: UnsafeMutableRawPointer, count: Int, offset: Int64) -> Int64? {
        guard let info = cgroupMetadata(node), let file = CgroupFile(rawValue: info.file) else { return nil }
        return Cgroups.read(group: info.group, file: file, buffer: buffer, count: count, offset: offset)
    }

    static func cgroupWrite(node: Int, buffer: UnsafeRawPointer, count: Int,
                            callerTID: Int32, privileged: Bool) -> Int64? {
        guard let info = cgroupMetadata(node), let file = CgroupFile(rawValue: info.file) else { return nil }
        return Cgroups.write(group: info.group, file: file, buffer: buffer, count: count,
                             callerTID: callerTID, privileged: privileged)
    }
}
