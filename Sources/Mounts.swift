// Mount paths are (namespace, mount, inode), not just an inode number. This is
// necessary for bind-root '..', chroot, cwd/dirfd handles and namespace copies.
// Tables are bounded and preallocated. Shared propagation is unsupported and
// rejected. A slave conversion of a private mount stays private, as on Linux:
// there is no peer or master from which it could inherit propagation events.
struct VFSLocation: Equatable {
    var namespace: Int32 = 0
    var mount: Int32 = 0
    var node: Int32 = 0
}

private struct MountNamespace {
    var active = false
    var references: UInt32 = 0
    var identifier: UInt64 = 0
    var root: Int32 = 0
}

private struct MountRecord {
    var active = false
    var attached = true
    var identifier: UInt32 = 0
    var parent: Int32 = -1
    var root: Int32 = 0
    var covered: Int32 = -1
    var filesystem: Int32 = 0
    var flags: UInt64 = 0
    var users: UInt32 = 0
}

private struct MountedFilesystem {
    var active = false
    var owned = false
    var root: Int32 = 0
    var kind: UInt32 = 0       // ramfs=1, proc=2, sysfs=3, cgroup=4, tmpfs=5, nsfs=6, mqueue=7, devpts=8.
    var minor: UInt32 = 0
    var references: UInt32 = 0
    var pidNamespace: Int32 = 0
    var ipcNamespace: Int32 = -1
    var readOnly = false
    var byteLimit: UInt64 = UInt64.max
    var inodeLimit: UInt64 = UInt64.max
}

private struct TmpfsOptions {
    var mode: UInt32 = 0o1777
    var uid: UInt32 = 0
    var gid: UInt32 = 0
    var bytes: UInt64 = UInt64.max
    var inodes: UInt64 = UInt64.max
}

private struct MountText {
    var buffer: UnsafeMutablePointer<UInt8>
    var capacity: Int
    var offset: Int64
    var position: Int64 = 0
    var written: Int = 0
    mutating func byte(_ value: UInt8) {
        if position >= offset && written < capacity { buffer[written] = value; written += 1 }
        position += 1
    }
    mutating func text(_ value: StaticString) {
        for i in 0..<value.utf8CodeUnitCount { byte(value.utf8Start[i]) }
    }
    mutating func decimal(_ value: UInt32) {
        if value >= 10 { decimal(value / 10) }
        byte(48 + UInt8(value % 10))
    }
    mutating func escaped(_ byte: UInt8) {
        if byte == 32 { text("\\040") }
        else if byte == 9 { text("\\011") }
        else if byte == 10 { text("\\012") }
        else if byte == 92 { text("\\134") }
        else { self.byte(byte) }
    }
}

enum Mounts {
    static let maximumNamespaces = 16
    static let maximumMounts = 32
    static let maximumFilesystems = 64
    static let readOnly: UInt64 = 1
    static let noSuid: UInt64 = 2
    static let noDevice: UInt64 = 4
    static let noExec: UInt64 = 8
    private static let bind: UInt64 = 0x1000
    private static let recursive: UInt64 = 0x4000
    private static let privateFlag: UInt64 = 0x40000
    private static var namespaces: UnsafeMutablePointer<MountNamespace>?
    private static var records: UnsafeMutablePointer<MountRecord>?
    private static var filesystems: UnsafeMutablePointer<MountedFilesystem>?
    private static var nextMountID: UInt32 = 2
    private static var nextNamespaceID: UInt64 = 2
    private static var nextDeviceMinor: UInt32 = 5
    private static let namespaceMinor: UInt32 = 0x6E73

    @discardableResult
    static func initialize() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if namespaces != nil { return true }
        guard POSIXVFS.nodes != nil else { return false }
        let nsBytes = (maximumNamespaces * MemoryLayout<MountNamespace>.stride + 15) & ~15
        let mountBytes = (maximumNamespaces * maximumMounts * MemoryLayout<MountRecord>.stride + 15) & ~15
        let fsBytes = maximumFilesystems * MemoryLayout<MountedFilesystem>.stride
        guard let memory = Heap.allocate(byteCount: nsBytes + mountBytes + fsBytes) else { return false }
        let ns = memory.bindMemory(to: MountNamespace.self, capacity: maximumNamespaces)
        let mounts = memory.advanced(by: nsBytes).bindMemory(to: MountRecord.self, capacity: maximumNamespaces * maximumMounts)
        let fs = memory.advanced(by: nsBytes + mountBytes).bindMemory(to: MountedFilesystem.self, capacity: maximumFilesystems)
        ns.initialize(repeating: MountNamespace(), count: maximumNamespaces)
        mounts.initialize(repeating: MountRecord(), count: maximumNamespaces * maximumMounts)
        fs.initialize(repeating: MountedFilesystem(), count: maximumFilesystems)
        ns[0] = MountNamespace(active: true, references: 1, identifier: 1)
        mounts[0] = MountRecord(active: true, identifier: 1)
        fs[0] = MountedFilesystem(active: true, root: 0, kind: 1, minor: 1, references: 1)
        POSIXVFS.nodes![0].references += 1
        namespaces = ns; records = mounts; filesystems = fs
        IPCNamespaces.releaseFilesystem = { releaseMessageQueueFilesystem($0) }
        return true
    }

    private static func record(_ namespace: Int32, _ mount: Int32) -> UnsafeMutablePointer<MountRecord> {
        records!.advanced(by: Int(namespace) * maximumMounts + Int(mount))
    }

    private static func valid(_ path: VFSLocation) -> Bool {
        namespaces != nil && path.namespace >= 0 && path.namespace < Int32(maximumNamespaces)
            && namespaces![Int(path.namespace)].active && path.mount >= 0 && path.mount < Int32(maximumMounts)
            && record(path.namespace, path.mount).pointee.active && path.node >= 0
            && path.node < Int32(POSIXVFS.maximumNodes) && POSIXVFS.nodes![Int(path.node)].kind != 0
    }

    static func namespaceValid(_ namespace: Int32) -> Bool {
        namespaces != nil && namespace >= 0 && namespace < Int32(maximumNamespaces)
            && namespaces![Int(namespace)].active && namespaces![Int(namespace)].references != 0
    }

    static func namespaceFileIdentifier(_ namespace: Int32) -> UInt64 {
        namespaceValid(namespace) ? 0x70000000 + namespaces![Int(namespace)].identifier : 0
    }

    private static func mountNamespaceFile(_ node: Int32) -> Bool {
        let value = POSIXVFS.nodes![Int(node)]
        return value.kind == NamespaceFiles.nodeKind && value.namespaceKind == NamespaceFiles.mountFlag
    }

    private static func namespaceBindAllowed(node: Int32, into namespace: Int32) -> Bool {
        if !mountNamespaceFile(node) { return true }
        let target = POSIXVFS.nodes![Int(node)].namespaceObject
        // As with Linux mnt_ns_loop, namespace references in a mount tree may
        // point only to younger namespaces. This prevents ownership cycles.
        return namespaceValid(target)
            && namespaces![Int(namespace)].identifier < namespaces![Int(target)].identifier
    }

    private static func namespaceCopyAllowed(namespace: Int32, mount: Int32) -> Bool {
        var cursor = mount
        for _ in 0..<maximumMounts {
            if cursor < 0 { return true }
            let value = record(namespace, cursor).pointee
            if mountNamespaceFile(value.root) { return false }
            cursor = value.parent
        }
        return false
    }

    static func root(_ context: UnsafeMutablePointer<VFSContext>?) -> VFSLocation {
        if let context { return context.pointee.rootLocation }
        guard namespaces != nil else { return VFSLocation() }
        let mount = namespaces![0].root
        return VFSLocation(namespace: 0, mount: mount, node: record(0, mount).pointee.root)
    }

    static func cwd(_ context: UnsafeMutablePointer<VFSContext>) -> VFSLocation {
        VFSLocation(namespace: context.pointee.cwdNamespace, mount: context.pointee.cwdMount, node: context.pointee.cwd)
    }

    static func description(_ index: Int) -> VFSLocation {
        let value = POSIXVFS.descriptions![index]
        return VFSLocation(namespace: max(value.mountNamespace, 0), mount: max(value.mount, 0), node: value.node)
    }

    // Inode references are owned by VFS contexts/OFDs; these retain the path's
    // mount and namespace in addition to those inode references.
    static func retainNamespace(_ namespace: Int32) {
        namespaces![Int(namespace)].references += 1
    }

    static func retainPath(_ path: VFSLocation) {
        if !valid(path) { return }
        record(path.namespace, path.mount).pointee.users += 1
        retainNamespace(path.namespace)
    }

    private static func pin(_ value: MountRecord) {
        POSIXVFS.nodes![Int(value.root)].references += 1
        if value.covered >= 0 { POSIXVFS.nodes![Int(value.covered)].references += 1 }
        filesystems![Int(value.filesystem)].references += 1
        let fs = filesystems![Int(value.filesystem)]
        if fs.kind == 7 { IPCNamespaces.retain(fs.ipcNamespace) }
    }

    private static func dropFilesystem(_ index: Int32) {
        let fs = filesystems![Int(index)]
        if fs.references != 0 || !fs.owned { return }
        if fs.kind == 8 { DevPTS.destroyFilesystem(index) }
        // Cross-mount hard links are rejected. No open path can remain when its
        // final mount reference disappears, so the detached tree can be reaped.
        for i in 0..<POSIXVFS.maximumNodes where POSIXVFS.entries![i].node >= 0 {
            let node = Int(POSIXVFS.entries![i].node)
            if POSIXVFS.nodes![node].filesystem == index && POSIXVFS.nodes![node].kind != 2 { POSIXVFS.removeName(i) }
        }
        var progress = true
        while progress {
            progress = false
            for i in 0..<POSIXVFS.maximumNodes where POSIXVFS.entries![i].node >= 0 {
                let node = Int(POSIXVFS.entries![i].node)
                if POSIXVFS.nodes![node].filesystem != index || POSIXVFS.nodes![node].kind != 2 { continue }
                var empty = true
                for j in 0..<POSIXVFS.maximumNodes where POSIXVFS.entries![j].node >= 0 && POSIXVFS.entries![j].parent == Int32(node) { empty = false; break }
                if empty { POSIXVFS.removeName(i); progress = true }
            }
        }
        POSIXVFS.nodes![Int(fs.root)].links = 0
        POSIXVFS.freeNodeIfUnreferenced(Int(fs.root))
        if fs.kind == 2 && fs.pidNamespace != 0 { Namespaces.releasePID(fs.pidNamespace) }
        filesystems![Int(index)] = MountedFilesystem()
    }

    private static func erase(_ namespace: Int32, _ mount: Int32) {
        let value = record(namespace, mount).pointee
        let filesystem = filesystems![Int(value.filesystem)]
        record(namespace, mount).pointee = MountRecord()
        POSIXVFS.nodes![Int(value.root)].references -= 1
        POSIXVFS.freeNodeIfUnreferenced(Int(value.root))
        if value.covered >= 0 {
            POSIXVFS.nodes![Int(value.covered)].references -= 1
            POSIXVFS.freeNodeIfUnreferenced(Int(value.covered))
        }
        filesystems![Int(value.filesystem)].references -= 1
        dropFilesystem(value.filesystem)
        if filesystem.kind == 7 { IPCNamespaces.release(filesystem.ipcNamespace) }
    }

    private static func mountDepth(_ namespace: Int32, _ child: Int32, under ancestor: Int32) -> Int {
        var mount = child
        var depth = 0
        while mount >= 0 && depth < maximumMounts {
            if mount == ancestor { return depth }
            mount = record(namespace, mount).pointee.parent
            depth += 1
        }
        return -1
    }

    private static func collectDetached(_ namespace: Int32) {
        for top in 0..<maximumMounts {
            let value = record(namespace, Int32(top)).pointee
            if !value.active || value.attached || value.parent >= 0 { continue }
            var busy = false
            for i in 0..<maximumMounts where record(namespace, Int32(i)).pointee.active
                && mountDepth(namespace, Int32(i), under: Int32(top)) >= 0 {
                if record(namespace, Int32(i)).pointee.users != 0 { busy = true; break }
            }
            if busy { continue }
            for level in stride(from: maximumMounts - 1, through: 0, by: -1) {
                for i in 0..<maximumMounts where record(namespace, Int32(i)).pointee.active
                    && mountDepth(namespace, Int32(i), under: Int32(top)) == level { erase(namespace, Int32(i)) }
            }
        }
    }

    static func releaseNamespace(_ namespace: Int32) {
        namespaces![Int(namespace)].references -= 1
        if namespaces![Int(namespace)].references != 0 { return }
        // There can be no path users: each path holds a namespace reference.
        for level in stride(from: maximumMounts - 1, through: 0, by: -1) {
            for i in 0..<maximumMounts where record(namespace, Int32(i)).pointee.active {
                var depth = 0
                var parent = record(namespace, Int32(i)).pointee.parent
                while parent >= 0 && depth < maximumMounts { depth += 1; parent = record(namespace, parent).pointee.parent }
                if depth == level { erase(namespace, Int32(i)) }
            }
        }
        namespaces![Int(namespace)] = MountNamespace()
    }

    static func releasePath(_ path: VFSLocation) {
        if namespaces == nil || path.namespace < 0 || path.namespace >= Int32(maximumNamespaces)
            || path.mount < 0 || path.mount >= Int32(maximumMounts)
            || !record(path.namespace, path.mount).pointee.active { return }
        record(path.namespace, path.mount).pointee.users -= 1
        collectDetached(path.namespace)
        releaseNamespace(path.namespace)
    }

    static func follow(_ original: VFSLocation) -> VFSLocation {
        if !valid(original) { return original }
        var path = original
        for _ in 0..<maximumMounts {
            var selected: Int32 = -1
            var newest: UInt32 = 0
            for i in 0..<maximumMounts {
                let value = record(path.namespace, Int32(i)).pointee
                if value.active && value.attached && value.parent == path.mount && value.covered == path.node
                    && value.identifier > newest { selected = Int32(i); newest = value.identifier }
            }
            if selected < 0 { return path }
            path.mount = selected
            path.node = record(path.namespace, selected).pointee.root
        }
        return path
    }

    static func parent(_ original: VFSLocation, boundary: VFSLocation) -> VFSLocation {
        if original == boundary || original == follow(boundary) { return original }
        var path = original
        for _ in 0..<maximumMounts {
            let value = record(path.namespace, path.mount).pointee
            if path.node != value.root { break }
            if value.parent < 0 { return path }
            path.mount = value.parent; path.node = value.covered
            if path == boundary { return path }
        }
        let parent = POSIXVFS.nodes![Int(path.node)].parent
        if parent >= 0 { path.node = parent }
        return path
    }

    private static func within(_ original: VFSLocation, _ boundary: VFSLocation) -> Bool {
        if original.namespace != boundary.namespace { return false }
        var path = original
        for _ in 0..<(POSIXVFS.maximumNodes + maximumMounts) {
            if path == boundary || path == follow(boundary) { return true }
            let next = parent(path, boundary: boundary)
            if next == path { return false }
            path = next
        }
        return false
    }

    static func flags(_ path: VFSLocation) -> UInt64 {
        guard valid(path) else { return 0 }
        let value = record(path.namespace, path.mount).pointee
        return value.flags | (filesystems![Int(value.filesystem)].readOnly ? readOnly : 0)
    }
    static func writable(_ path: VFSLocation) -> Bool { flags(path) & readOnly == 0 }
    static func isMountRoot(_ path: VFSLocation) -> Bool {
        valid(path) && record(path.namespace, path.mount).pointee.root == path.node
    }

    static func isMountpoint(_ node: Int) -> Bool {
        if records == nil { return false }
        for n in 0..<maximumNamespaces where namespaces![n].active {
            for i in 0..<maximumMounts {
                let value = record(Int32(n), Int32(i)).pointee
                if value.active && value.attached && value.covered == Int32(node) { return true }
            }
        }
        return false
    }

    static func filesystemMagic(node: Int) -> UInt64 {
        if filesystems == nil { return 0x858458F6 }
        switch filesystems![Int(POSIXVFS.nodes![node].filesystem)].kind {
        case 2: return 0x9FA0
        case 3: return 0x62656572
        case 4: return 0x27E0EB
        case 5: return 0x01021994
        case 6: return 0x6E736673
        case 7: return MessageQueues.filesystemMagic
        case 8: return DevPTS.filesystemMagic
        default: return 0x858458F6
        }
    }

    static func deviceMinor(node: Int) -> UInt64 {
        filesystems == nil ? 1 : UInt64(filesystems![Int(POSIXVFS.nodes![node].filesystem)].minor)
    }

    private static func encodeDevice(_ minor: UInt64) -> UInt64 { (minor & 255) | ((minor & ~UInt64(255)) << 12) }
    static func deviceNumber(node: Int) -> UInt64 { encodeDevice(deviceMinor(node: node)) }
    static func namespaceFileDevice() -> UInt64 { encodeDevice(UInt64(namespaceMinor)) }

    private static func allocateDeviceMinor() -> UInt32? {
        if nextDeviceMinor == namespaceMinor { nextDeviceMinor += 1 }
        if nextDeviceMinor == UInt32.max { return nil }
        let result = nextDeviceMinor
        nextDeviceMinor += 1
        return result
    }

    static func procPIDNamespace(_ location: VFSLocation) -> Int32? {
        guard valid(location) else { return nil }
        let fs = filesystems![Int(record(location.namespace, location.mount).pointee.filesystem)]
        return fs.kind == 2 ? fs.pidNamespace : nil
    }

    static func messageQueueDomain(node: Int) -> Int32? {
        guard let filesystems, node >= 0 else { return nil }
        let fs = filesystems[Int(POSIXVFS.nodes![node].filesystem)]
        return fs.kind == 7 ? fs.ipcNamespace : nil
    }

    // One internal filesystem owner belongs to the IPC domain. It deliberately
    // does not retain that domain; visible/anonymous mounts do. This prevents a
    // namespace/filesystem reference cycle while keeping names across closes.
    static func messageQueueFilesystem(namespace: Int32) -> (Int, Int32)? {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard initialize(), IPCNamespaces.valid(namespace) else { return nil }
        let existing = IPCNamespaces.filesystem(namespace)
        if existing >= 0 { return (Int(filesystems![Int(existing)].root), existing) }
        guard let fs = freeFilesystem(), let minor = allocateDeviceMinor(),
              let root = POSIXVFS.allocateNode(kind: 2, mode: 0o41777, parent: 0) else { return nil }
        POSIXVFS.nodes![0].references -= 1
        POSIXVFS.nodes![root].parent = -1
        POSIXVFS.nodes![root].uid = 0; POSIXVFS.nodes![root].gid = 0
        POSIXVFS.nodes![root].filesystem = fs
        POSIXVFS.nodes![root].references += 1
        filesystems![Int(fs)] = MountedFilesystem(active: true, owned: true, root: Int32(root), kind: 7,
                                                   minor: minor, references: 1, ipcNamespace: namespace)
        IPCNamespaces.setFilesystem(namespace, fs)
        return (root, fs)
    }

    static func releaseMessageQueueFilesystem(_ filesystem: Int32) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        let fs = filesystems![Int(filesystem)]
        POSIXVFS.nodes![Int(fs.root)].references -= 1
        filesystems![Int(filesystem)].references -= 1
        dropFilesystem(filesystem)
    }

    static func messageQueuePath(_ context: UnsafeMutablePointer<VFSContext>, node: Int) -> VFSLocation? {
        let namespace = context.pointee.mountNamespace
        let fs = POSIXVFS.nodes![node].filesystem
        if filesystems![Int(fs)].kind != 7 { return nil }
        for i in 0..<maximumMounts {
            let value = record(namespace, Int32(i)).pointee
            if value.active && !value.attached && value.parent < 0 && value.root == Int32(node) && value.filesystem == fs {
                let path = VFSLocation(namespace: namespace, mount: Int32(i), node: Int32(node))
                retainPath(path); return path
            }
        }
        guard let mount = freeMount(namespace), nextMountID < UInt32.max else { return nil }
        let value = MountRecord(active: true, attached: false, identifier: nextMountID,
            root: Int32(node), filesystem: fs, flags: noSuid | noDevice | noExec)
        nextMountID += 1
        record(namespace, mount).pointee = value
        pin(value)
        let path = VFSLocation(namespace: namespace, mount: mount, node: Int32(node))
        retainPath(path)
        return path
    }

    static func canAllocateNode(parent: Int) -> Bool {
        guard let filesystems else { return true }
        let index = POSIXVFS.nodes![parent].filesystem
        let fs = filesystems[Int(index)]
        if !fs.active || fs.kind != 5 || fs.inodeLimit == UInt64.max { return true }
        var used: UInt64 = 0
        for i in 0..<POSIXVFS.maximumNodes where POSIXVFS.nodes![i].kind != 0 && POSIXVFS.nodes![i].filesystem == index { used += 1 }
        return used < fs.inodeLimit
    }

    // Charge materialized EOF and explicit fallocate commitments, including
    // KEEP_SIZE tails and unlinked files retained by an FD or mapping.
    // Truncation releases the commitment; spare cached heap capacity alone
    // never reserves quota for a later write.
    static func checkAllocation(node: Int, length: Int) -> Int64 {
        guard let filesystems else { return 0 }
        let index = POSIXVFS.nodes![node].filesystem
        let fs = filesystems[Int(index)]
        if !fs.active || fs.kind != 5 || fs.byteLimit == UInt64.max { return 0 }
        var bytes = (UInt64(max(length, 0)) + 4095) & ~UInt64(4095)
        for i in 0..<POSIXVFS.maximumNodes where i != node && POSIXVFS.nodes![i].kind == 1
            && POSIXVFS.nodes![i].filesystem == index {
            let value = POSIXVFS.nodes![i]
            bytes += (UInt64(max(value.size, value.preallocatedLength)) + 4095) & ~UInt64(4095)
        }
        return bytes <= fs.byteLimit ? 0 : -28
    }

    static func tmpfsStatistics(node: Int, defaultBlocks: UInt64, availableBlocks: UInt64,
                                availableInodes: UInt64) -> (UInt64, UInt64, UInt64, UInt64)? {
        guard let filesystems else { return nil }
        let index = POSIXVFS.nodes![node].filesystem
        let fs = filesystems[Int(index)]
        if !fs.active || fs.kind != 5 { return nil }
        var usedBytes: UInt64 = 0, usedNodes: UInt64 = 0
        for i in 0..<POSIXVFS.maximumNodes where POSIXVFS.nodes![i].kind != 0 && POSIXVFS.nodes![i].filesystem == index {
            usedNodes += 1
            if POSIXVFS.nodes![i].kind == 1 {
                let value = POSIXVFS.nodes![i]
                usedBytes += (UInt64(max(value.size, value.preallocatedLength)) + 4095) & ~UInt64(4095)
            }
        }
        let blocks = fs.byteLimit == UInt64.max ? defaultBlocks : min(defaultBlocks, fs.byteLimit / 4096)
        let nodes = min(UInt64(POSIXVFS.maximumNodes), fs.inodeLimit)
        return (blocks, min(availableBlocks, blocks > usedBytes / 4096 ? blocks - usedBytes / 4096 : 0),
                nodes, min(availableInodes, nodes > usedNodes ? nodes - usedNodes : 0))
    }

    private static func number(_ bytes: UnsafePointer<UInt8>, start: Int, count: Int,
                               base: UInt64 = 10, suffix: Bool = false) -> UInt64? {
        if count <= 0 { return nil }
        var end = start + count, multiplier: UInt64 = 1
        if suffix {
            switch bytes[end - 1] {
            case 107, 75: multiplier = 1024; end -= 1
            case 109, 77: multiplier = 1024 * 1024; end -= 1
            case 103, 71: multiplier = 1024 * 1024 * 1024; end -= 1
            default: break
            }
        }
        if end == start { return nil }
        var result: UInt64 = 0
        for i in start..<end {
            let digit = bytes[i]
            if digit < 48 || UInt64(digit - 48) >= base { return nil }
            let value = UInt64(digit - 48)
            if result > (UInt64.max - value) / base { return nil }
            result = result * base + value
        }
        return result <= UInt64.max / multiplier ? result * multiplier : nil
    }

    private static func tmpfsOptions(_ bytes: UnsafePointer<UInt8>?, count: Int) -> TmpfsOptions? {
        let owner = POSIXVFS.callerCredentials()
        var result = TmpfsOptions(uid: owner.filesystemUID, gid: owner.filesystemGID)
        if count == 0 { return result }
        guard let bytes, count > 0 else { return nil }
        var start = 0
        while start < count {
            var end = start
            while end < count && bytes[end] != 44 { end += 1 }
            var separator = start
            while separator < end && bytes[separator] != 61 { separator += 1 }
            if separator == start || separator == end { return nil }
            let valueStart = separator + 1, valueCount = end - valueStart
            let name = bytes.advanced(by: start), nameLength = separator - start
            if equals(name, nameLength, "mode") {
                guard let value = number(bytes, start: valueStart, count: valueCount, base: 8), value <= 0o7777 else { return nil }
                result.mode = UInt32(value)
            } else if equals(name, nameLength, "uid") || equals(name, nameLength, "gid") {
                guard let value = number(bytes, start: valueStart, count: valueCount), value < UInt64(UInt32.max) else { return nil }
                if name[0] == 117 { result.uid = UInt32(value) } else { result.gid = UInt32(value) }
            } else if equals(name, nameLength, "size") || equals(name, nameLength, "nr_blocks") {
                guard var value = number(bytes, start: valueStart, count: valueCount, suffix: true) else { return nil }
                if name[0] == 110 {
                    if value > UInt64.max / 4096 { return nil }
                    value *= 4096
                }
                if value > UInt64.max - 4095 { return nil }
                result.bytes = value == 0 ? UInt64.max : (value + 4095) & ~UInt64(4095)
            } else if equals(name, nameLength, "nr_inodes") {
                guard let value = number(bytes, start: valueStart, count: valueCount, suffix: true) else { return nil }
                result.inodes = value == 0 ? UInt64.max : value
            } else { return nil }
            start = end + 1
            if start == count { return nil }
        }
        return result
    }

    private static func equals(_ bytes: UnsafePointer<UInt8>?, _ count: Int, _ text: StaticString) -> Bool {
        guard let bytes, count == text.utf8CodeUnitCount else { return false }
        for i in 0..<count where bytes[i] != text.utf8Start[i] { return false }
        return true
    }

    private static func freeMount(_ namespace: Int32) -> Int32? {
        for i in 0..<maximumMounts where !record(namespace, Int32(i)).pointee.active { return Int32(i) }
        return nil
    }

    private static func freeFilesystem() -> Int32? {
        for i in 1..<maximumFilesystems where !filesystems![i].active { return Int32(i) }
        return nil
    }

    private static func attach(_ target: VFSLocation, root: Int32, filesystem: Int32, flags: UInt64) -> Int32? {
        guard let slot = freeMount(target.namespace), nextMountID < UInt32.max else { return nil }
        let value = MountRecord(active: true, identifier: nextMountID, parent: target.mount,
                                root: root, covered: target.node, filesystem: filesystem, flags: flags)
        nextMountID += 1
        record(target.namespace, slot).pointee = value
        pin(value)
        return slot
    }

    // Namespace descriptors are real anonymous nsfs inodes. Their detached
    // mount gives open FDs and bind mounts the same ownership path as named
    // filesystems. The caller receives one temporary path lease and must drop
    // it after allocating an OFD or publishing a bind mount (or on error).
    static func anonymousNamespaceFile(_ context: UnsafeMutablePointer<VFSContext>, node: Int) -> VFSLocation? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard initialize(), node > 0, node < POSIXVFS.maximumNodes,
              POSIXVFS.nodes![node].kind == NamespaceFiles.nodeKind else { return nil }
        // Mount namespace handles must not be owned by the namespace they pin.
        // Keep their detached mounts in the permanent kernel namespace; real
        // FD/bind path leases, rather than namespace membership, own the mount.
        let namespace: Int32 = POSIXVFS.nodes![node].namespaceKind == NamespaceFiles.mountFlag
            ? 0 : context.pointee.mountNamespace
        guard let fs = freeFilesystem(),
              let mount = freeMount(namespace), nextMountID < UInt32.max else { return nil }
        filesystems![Int(fs)] = MountedFilesystem(active: true, owned: true, root: Int32(node), kind: 6,
                                                   minor: namespaceMinor, readOnly: true)
        POSIXVFS.nodes![node].filesystem = fs
        POSIXVFS.nodes![node].links = 0
        let value = MountRecord(active: true, attached: false, identifier: nextMountID,
            root: Int32(node), filesystem: fs, flags: noSuid | noDevice | noExec | readOnly)
        nextMountID += 1
        record(namespace, mount).pointee = value
        pin(value)
        let location = VFSLocation(namespace: namespace, mount: mount, node: Int32(node))
        retainPath(location)
        return location
    }

    // A pseudo filesystem must already contain real VFS/controller nodes. This
    // registers its actual mount boundary and filesystem identity, never files.
    static func registerPseudo(path: StaticString, filesystem: StaticString, source: StaticString,
                               flags: UInt64, deviceMinor: UInt32) -> Int32 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard initialize() else { return -12 }
        if equals(path.utf8Start, path.utf8CodeUnitCount, "/") { return 1 }
        let lookup = POSIXVFS.resolve(nil, dirfd: -100, path: path.utf8Start, length: path.utf8CodeUnitCount)
        if lookup.error != 0 { return Int32(lookup.error) }
        if lookup.node < 0 { return -2 }
        let kind: UInt32
        if equals(filesystem.utf8Start, filesystem.utf8CodeUnitCount, "proc") { kind = 2 }
        else if equals(filesystem.utf8Start, filesystem.utf8CodeUnitCount, "sysfs") { kind = 3 }
        else if equals(filesystem.utf8Start, filesystem.utf8CodeUnitCount, "cgroup") { kind = 4 }
        else { return -19 }
        guard let fs = freeFilesystem(), freeMount(0) != nil, nextMountID < UInt32.max else { return -28 }
        // Replace the public directory entry with a distinct empty covered
        // directory. The already populated tree becomes the filesystem root.
        // Otherwise unmount would expose the same proc/sys/controller files.
        if lookup.entry < 0 || lookup.parent < 0 { return -22 }
        guard let covered = POSIXVFS.allocateNode(kind: 2, mode: POSIXVFS.nodes![lookup.node].mode,
                                                  parent: lookup.parent) else { return -28 }
        POSIXVFS.entries![lookup.entry].node = Int32(covered)
        POSIXVFS.nodes![lookup.node].parent = -1
        POSIXVFS.nodes![lookup.parent].references -= 1
        let pidNamespace = kind == 2 ? ProcessManager.currentPIDNamespace() : 0
        if pidNamespace != 0 { Namespaces.retainPID(pidNamespace) }
        filesystems![Int(fs)] = MountedFilesystem(active: true, root: Int32(lookup.node), kind: kind, minor: deviceMinor, pidNamespace: pidNamespace)
        for i in 1..<POSIXVFS.maximumNodes where POSIXVFS.nodes![i].kind != 0 {
            var node = Int32(i)
            for _ in 0..<POSIXVFS.maximumNodes {
                if node == Int32(lookup.node) { POSIXVFS.nodes![i].filesystem = fs; break }
                let parent = POSIXVFS.nodes![Int(node)].parent
                if parent < 0 || parent == node { break }
                node = parent
            }
        }
        let target = VFSLocation(namespace: 0, mount: lookup.parentLocation.mount, node: Int32(covered))
        // Mount slot, inode and identifier bounds were checked before namespace
        // replacement. No operation below allocates or can partially publish.
        let mount = attach(target, root: Int32(lookup.node), filesystem: fs, flags: flags)!
        return Int32(record(0, mount).pointee.identifier)
    }

    static func mount(_ context: UnsafeMutablePointer<VFSContext>, source: UnsafePointer<UInt8>?, sourceLength: Int,
                      target: UnsafePointer<UInt8>, targetLength: Int, filesystem: UnsafePointer<UInt8>?, filesystemLength: Int,
                      flags: UInt64, data: UnsafePointer<UInt8>?, dataLength: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !POSIXVFS.callerCredentials().has(LinuxCapability.systemAdmin) { return -1 }
        guard initialize() else { return -12 }
        let destination = POSIXVFS.resolve(context, dirfd: -100, path: target, length: targetLength)
        if destination.error != 0 { return destination.error }
        if destination.node < 0 { return -2 }
        let targetPath = destination.location
        if targetPath.namespace != context.pointee.mountNamespace { return -22 }
        if flags & (0x100000 | 0x20000) != 0 { return -95 } // shared/unbindable propagation
        let propagation = flags & (privateFlag | 0x80000)
        if propagation != 0 {
            if propagation == (privateFlag | 0x80000) || flags & ~(propagation | recursive) != 0 { return -22 }
            // Every currently supported mount is genuinely private; namespace
            // copies have independent tables and never propagate operations.
            // Linux fs/pnode.c do_make_slave() returns without adding a master
            // when the mount has neither a shared peer nor an existing master.
            return targetPath.node == record(targetPath.namespace, targetPath.mount).pointee.root ? 0 : -22
        }
        if flags & 32 != 0 {
            // A classic remount changes this mount only, even if callers keep
            // MS_REC from their preceding recursive bind operation.
            if flags & ~(UInt64(32) | bind | recursive | 15 | 0x1000000) != 0 || dataLength != 0 { return -95 }
            if targetPath.node != record(targetPath.namespace, targetPath.mount).pointee.root { return -22 }
            if flags & bind == 0 {
                let fs = record(targetPath.namespace, targetPath.mount).pointee.filesystem
                if filesystems![Int(fs)].kind != 5 { return -95 }
                // A filesystem remount changes superblock writability for all
                // bind aliases. MS_REMOUNT|MS_BIND only changes this mount.
                filesystems![Int(fs)].readOnly = flags & readOnly != 0
            }
            record(targetPath.namespace, targetPath.mount).pointee.flags = flags & 15
            return 0
        }
        if flags & bind != 0 {
            // Linux's initial bind copies source mount attributes and ignores
            // these ordinary attribute requests. BIND|REMOUNT above applies
            // the requested flags in the separate attribute-changing step.
            if flags & ~(bind | recursive | 15 | 0x1000000) != 0 { return -95 }
            guard let source, sourceLength > 0 else { return -22 }
            var origin = POSIXVFS.resolve(context, dirfd: -100, path: source, length: sourceLength)
            if origin.error != 0 { return origin.error }
            if origin.node < 0 { return -2 }
            var sourceLease: VFSLocation? = nil
            if let (materialized, lease) = POSIXVFS.procNamespaceMountSource(context, lookup: origin) {
                origin = materialized; sourceLease = lease
            }
            defer { if let sourceLease { releasePath(sourceLease) } }
            if origin.error != 0 { return origin.error }
            if !namespaceBindAllowed(node: Int32(origin.node), into: targetPath.namespace) { return -22 }
            if (POSIXVFS.nodes![origin.node].kind == 2) != (POSIXVFS.nodes![destination.node].kind == 2) { return -20 }
            // Copy map is allocated before publishing any mount. Recursive bind
            // imports only child mounts below the chosen source directory.
            guard let memory = Heap.allocate(byteCount: maximumMounts * MemoryLayout<Int32>.stride) else { return -12 }
            defer { Heap.deallocate(memory) }
            let map = memory.bindMemory(to: Int32.self, capacity: maximumMounts)
            map.initialize(repeating: -1, count: maximumMounts)
            var needed = 1
            if flags & recursive != 0 {
                for i in 0..<maximumMounts {
                    let value = record(origin.location.namespace, Int32(i)).pointee
                    if !value.active || !value.attached || value.parent < 0 { continue }
                    let covered = VFSLocation(namespace: origin.location.namespace, mount: value.parent, node: value.covered)
                    if within(covered, origin.location) {
                        if !namespaceBindAllowed(node: value.root, into: targetPath.namespace) { return -22 }
                        map[i] = -2; needed += 1
                    }
                }
            }
            var available = 0
            for i in 0..<maximumMounts where !record(targetPath.namespace, Int32(i)).pointee.active { available += 1 }
            if needed > available || UInt64(nextMountID) + UInt64(needed) >= UInt64(UInt32.max) { return -28 }
            let old = record(origin.location.namespace, origin.location.mount).pointee
            let mounted = attach(targetPath, root: Int32(origin.node), filesystem: old.filesystem, flags: old.flags)!
            map[Int(origin.location.mount)] = mounted
            for level in 1..<maximumMounts {
                for i in 0..<maximumMounts where map[i] == -2 {
                    let value = record(origin.location.namespace, Int32(i)).pointee
                    if mountDepth(origin.location.namespace, Int32(i), under: origin.location.mount) != level { continue }
                    let parent = map[Int(value.parent)]
                    if parent < 0 { continue }
                    let newTarget = VFSLocation(namespace: targetPath.namespace, mount: parent, node: value.covered)
                    map[i] = attach(newTarget, root: value.root, filesystem: value.filesystem, flags: value.flags)!
                }
            }
            return 0
        }
        let proc = equals(filesystem, filesystemLength, "proc")
        let sysfs = equals(filesystem, filesystemLength, "sysfs")
        let mqueue = equals(filesystem, filesystemLength, "mqueue")
        let devpts = equals(filesystem, filesystemLength, "devpts")
        if !proc && !sysfs && !mqueue && !devpts && !equals(filesystem, filesystemLength, "tmpfs") { return -19 }
        if flags & ~UInt64(15 | 0x1000000) != 0 { return -95 } // strictatime is already the VFS policy.
        if (proc || sysfs || mqueue) && dataLength != 0 { return -95 }
        if POSIXVFS.nodes![destination.node].kind != 2 { return -20 }
        if devpts {
            // Each mount owns a distinct PTY instance. Bind aliases and mount
            // namespace copies retain that superblock through ordinary pins.
            guard let fs = freeFilesystem(), freeMount(targetPath.namespace) != nil, nextMountID < UInt32.max,
                  let deviceMinor = allocateDeviceMinor() else { return -28 }
            guard let node = POSIXVFS.allocateNode(kind: 2, mode: 0o40755, parent: 0) else { return -28 }
            POSIXVFS.nodes![0].references -= 1
            POSIXVFS.nodes![node].parent = -1
            POSIXVFS.nodes![node].filesystem = fs
            filesystems![Int(fs)] = MountedFilesystem(active: true, owned: true, root: Int32(node), kind: 8,
                minor: deviceMinor, readOnly: flags & readOnly != 0)
            let populated = DevPTS.populate(root: node, filesystem: fs, data: data, length: dataLength)
            if populated < 0 { dropFilesystem(fs); return populated }
            guard attach(targetPath, root: Int32(node), filesystem: fs, flags: flags & 15) != nil else {
                dropFilesystem(fs); return -28
            }
            return 0
        }
        if mqueue {
            let domain = ProcessManager.currentProcess()?.pointee.namespaces.ipc ?? 0
            guard IPCNamespaces.initialize(), let fs = messageQueueFilesystem(namespace: domain) else { return -28 }
            return attach(targetPath, root: Int32(fs.0), filesystem: fs.1, flags: flags & 15) != nil ? 0 : -28
        }
        if sysfs {
            // All current sysfs nodes represent the same physical CPU/device
            // inventory. A new mount references that actual superblock; it
            // does not copy a directory tree or inherit unrelated child mounts.
            for i in 1..<maximumFilesystems where filesystems![i].active && filesystems![i].kind == 3 {
                return attach(targetPath, root: filesystems![i].root, filesystem: Int32(i), flags: flags & 15) != nil ? 0 : -28
            }
            return -19
        }
        guard let options = tmpfsOptions(proc ? nil : data, count: proc ? 0 : dataLength) else { return -22 }
        guard let fs = freeFilesystem(), freeMount(targetPath.namespace) != nil, nextMountID < UInt32.max,
              let deviceMinor = allocateDeviceMinor() else { return -28 }
        guard let node = POSIXVFS.allocateNode(kind: 2, mode: 0o40000 | (proc ? 0o555 : options.mode), parent: 0) else { return -28 }
        POSIXVFS.nodes![0].references -= 1
        POSIXVFS.nodes![node].parent = -1
        POSIXVFS.nodes![node].filesystem = fs
        POSIXVFS.nodes![node].uid = options.uid; POSIXVFS.nodes![node].gid = options.gid
        let pidNamespace = proc ? ProcessManager.currentPIDNamespace() : 0
        if pidNamespace != 0 { Namespaces.retainPID(pidNamespace) }
        filesystems![Int(fs)] = MountedFilesystem(active: true, owned: true, root: Int32(node), kind: proc ? 2 : 5,
            minor: deviceMinor, pidNamespace: pidNamespace, readOnly: flags & readOnly != 0,
            byteLimit: options.bytes, inodeLimit: options.inodes)
        if proc && !POSIXVFS.populateProcRoot(root: node) { dropFilesystem(fs); return -28 }
        guard attach(targetPath, root: Int32(node), filesystem: fs, flags: flags & 15) != nil else {
            dropFilesystem(fs); return -28
        }
        return 0
    }

    static func unmount(_ context: UnsafeMutablePointer<VFSContext>, target: UnsafePointer<UInt8>, length: Int, flags: UInt32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !POSIXVFS.callerCredentials().has(LinuxCapability.systemAdmin) { return -1 }
        if flags & ~UInt32(2) != 0 { return -95 }
        let lookup = POSIXVFS.resolve(context, dirfd: -100, path: target, length: length)
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        let path = lookup.location
        if path.namespace != context.pointee.mountNamespace { return -22 }
        let value = record(path.namespace, path.mount).pointee
        if path.mount == namespaces![Int(path.namespace)].root || path.node != value.root || !value.attached { return -22 }
        if flags == 0 {
            if value.users != 0 { return -16 }
            for i in 0..<maximumMounts where record(path.namespace, Int32(i)).pointee.active
                && record(path.namespace, Int32(i)).pointee.parent == path.mount { return -16 }
            erase(path.namespace, path.mount)
        } else {
            // MNT_DETACH hides the subtree now; open paths keep the actual tree
            // and its backing filesystem alive until their final references go.
            record(path.namespace, path.mount).pointee.attached = false
            record(path.namespace, path.mount).pointee.parent = -1
            record(path.namespace, path.mount).pointee.covered = -1
            POSIXVFS.nodes![Int(value.covered)].references -= 1
            POSIXVFS.freeNodeIfUnreferenced(Int(value.covered))
            collectDetached(path.namespace)
        }
        return 0
    }

    static func canUnshare(_ context: UnsafeMutablePointer<VFSContext>) -> Int64 {
        if !POSIXVFS.callerCredentials().has(LinuxCapability.systemAdmin) { return -1 }
        if !initialize() { return -12 }
        if nextNamespaceID >= 0x10000000 || UInt64(nextMountID) + UInt64(maximumMounts) >= UInt64(UInt32.max) { return -28 }
        for i in 1..<maximumNamespaces where !namespaces![i].active { return 0 }
        return -28
    }

    static func unshare(_ context: UnsafeMutablePointer<VFSContext>) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let check = canUnshare(context)
        if check < 0 { return check }
        var fresh: Int32 = 0
        for i in 1..<maximumNamespaces where !namespaces![i].active { fresh = Int32(i); break }
        let old = context.pointee.mountNamespace
        namespaces![Int(fresh)] = MountNamespace(active: true, references: 1, identifier: nextNamespaceID,
                                                root: namespaces![Int(old)].root)
        nextNamespaceID += 1
        for i in 0..<maximumMounts {
            var value = record(old, Int32(i)).pointee
            if !value.active || mountDepth(old, Int32(i), under: namespaces![Int(old)].root) < 0 { continue }
            // A copied namespace must not inherit nsfs mount references that
            // could point back into its ancestors and form reference cycles.
            if !namespaceCopyAllowed(namespace: old, mount: Int32(i)) { continue }
            value.identifier = nextMountID; nextMountID += 1; value.users = 0
            record(fresh, Int32(i)).pointee = value
            pin(value)
        }
        let oldRoot = context.pointee.rootLocation
        let oldCwd = cwd(context)
        context.pointee.mountNamespace = fresh
        if oldRoot.namespace == old && record(fresh, oldRoot.mount).pointee.active {
            context.pointee.rootLocation.namespace = fresh
            retainPath(context.pointee.rootLocation); releasePath(oldRoot)
        }
        if oldCwd.namespace == old && record(fresh, oldCwd.mount).pointee.active {
            context.pointee.cwdNamespace = fresh
            retainPath(cwd(context)); releasePath(oldCwd)
        }
        releaseNamespace(old)
        return 0
    }

    static func namespaceIdentifier(_ context: UnsafeMutablePointer<VFSContext>) -> UInt64 {
        namespaces![Int(context.pointee.mountNamespace)].identifier
    }

    static func join(_ context: UnsafeMutablePointer<VFSContext>, namespace: Int32,
                     credentials: ProcessCredentials) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !credentials.has(LinuxCapability.systemAdmin) || !credentials.has(LinuxCapability.systemChroot) { return -1 }
        if context.pointee.references != 1 || !namespaceValid(namespace) { return -22 }
        let mount = namespaces![Int(namespace)].root
        let next = follow(VFSLocation(namespace: namespace, mount: mount, node: record(namespace, mount).pointee.root))
        if !valid(next) || POSIXVFS.nodes![Int(next.node)].kind != 2 { return -22 }
        let oldNamespace = context.pointee.mountNamespace
        let oldRoot = context.pointee.rootLocation, oldCwd = cwd(context)
        // All checks are complete. Like Linux mntns_install, joining resets
        // both root and cwd to the target namespace root. Open descriptors and
        // their old mount identities are deliberately not rewritten.
        retainNamespace(namespace)
        retainPath(next); retainPath(next)
        POSIXVFS.nodes![Int(next.node)].references += 2
        context.pointee.mountNamespace = namespace
        context.pointee.rootLocation = next
        context.pointee.cwd = next.node; context.pointee.cwdNamespace = next.namespace; context.pointee.cwdMount = next.mount
        context.pointee.rootProcPID = 0; context.pointee.cwdProcPID = 0
        context.pointee.rootProcTaskOwner = 0; context.pointee.cwdProcTaskOwner = 0
        context.pointee.rootProcNamespace = procPIDNamespace(next) ?? 0
        context.pointee.cwdProcNamespace = context.pointee.rootProcNamespace
        POSIXVFS.nodes![Int(oldRoot.node)].references -= 1
        POSIXVFS.nodes![Int(oldCwd.node)].references -= 1
        releasePath(oldRoot); releasePath(oldCwd)
        POSIXVFS.freeNodeIfUnreferenced(Int(oldRoot.node)); POSIXVFS.freeNodeIfUnreferenced(Int(oldCwd.node))
        releaseNamespace(oldNamespace)
        return 0
    }

    static func changeRoot(_ context: UnsafeMutablePointer<VFSContext>, path: UnsafePointer<UInt8>, length: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !POSIXVFS.callerCredentials().has(LinuxCapability.systemChroot) { return -1 }
        let lookup = POSIXVFS.resolve(context, dirfd: -100, path: path, length: length)
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        if POSIXVFS.nodes![lookup.node].kind != 2 { return -20 }
        let check = POSIXVFS.permissionCheck(node: lookup.node, requested: 1)
        if check < 0 { return check }
        let old = context.pointee.rootLocation
        retainPath(lookup.location)
        POSIXVFS.nodes![lookup.node].references += 1
        context.pointee.rootLocation = lookup.location
        context.pointee.rootProcPID = lookup.procPID
        context.pointee.rootProcNamespace = lookup.procNamespace
        context.pointee.rootProcTaskOwner = lookup.procTaskOwner
        POSIXVFS.nodes![Int(old.node)].references -= 1
        releasePath(old)
        POSIXVFS.freeNodeIfUnreferenced(Int(old.node))
        // Linux chroot does not change cwd or close previously opened FDs.
        return 0
    }

    static func pivotRoot(_ context: UnsafeMutablePointer<VFSContext>, newRoot: UnsafePointer<UInt8>, newLength: Int,
                          putOld: UnsafePointer<UInt8>, oldLength: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !POSIXVFS.callerCredentials().has(LinuxCapability.systemAdmin) { return -1 }
        let new = POSIXVFS.resolve(context, dirfd: -100, path: newRoot, length: newLength)
        if new.error != 0 { return new.error }
        let old = POSIXVFS.resolve(context, dirfd: -100, path: putOld, length: oldLength)
        if old.error != 0 { return old.error }
        if new.node < 0 || old.node < 0 { return -2 }
        if POSIXVFS.nodes![new.node].kind != 2 || POSIXVFS.nodes![old.node].kind != 2 { return -20 }
        let previous = context.pointee.rootLocation
        let next = new.location, beneath = old.location
        let namespace = context.pointee.mountNamespace
        if previous.namespace != namespace || next.namespace != namespace || beneath.namespace != namespace { return -22 }
        if next.mount == previous.mount || beneath.mount == previous.mount { return -16 }
        let previousMount = record(namespace, previous.mount).pointee
        let nextMount = record(namespace, next.mount).pointee
        if previous.node != previousMount.root || next.node != nextMount.root
            || !previousMount.attached || !nextMount.attached || nextMount.parent < 0 { return -22 }
        if !within(next, previous) || !within(beneath, next) { return -22 }
        if POSIXVFS.nodes![new.node].links == 0 { return -2 }

        // All validation is complete. Keep mount indices and mount IDs stable:
        // open descriptors, mappings and cwd handles identify those mounts.
        // Only the topology and each affected fs-context root/cwd move.
        POSIXVFS.nodes![old.node].references += 1
        record(namespace, next.mount).pointee.parent = previousMount.parent
        record(namespace, next.mount).pointee.covered = previousMount.covered
        record(namespace, previous.mount).pointee.parent = beneath.mount
        record(namespace, previous.mount).pointee.covered = beneath.node
        if namespaces![Int(namespace)].root == previous.mount { namespaces![Int(namespace)].root = next.mount }
        if nextMount.covered >= 0 {
            POSIXVFS.nodes![Int(nextMount.covered)].references -= 1
            POSIXVFS.freeNodeIfUnreferenced(Int(nextMount.covered))
        }
        var cursor = POSIXVFS.contextHead
        while let fs = cursor {
            cursor = fs.pointee.nextContext
            if fs.pointee.rootLocation == previous {
                retainPath(next); POSIXVFS.nodes![Int(next.node)].references += 1
                fs.pointee.rootLocation = next
                fs.pointee.rootProcPID = new.procPID; fs.pointee.rootProcNamespace = new.procNamespace
                fs.pointee.rootProcTaskOwner = new.procTaskOwner
                POSIXVFS.nodes![Int(previous.node)].references -= 1
                releasePath(previous); POSIXVFS.freeNodeIfUnreferenced(Int(previous.node))
            }
            if cwd(fs) == previous {
                retainPath(next); POSIXVFS.nodes![Int(next.node)].references += 1
                fs.pointee.cwd = next.node; fs.pointee.cwdNamespace = next.namespace; fs.pointee.cwdMount = next.mount
                fs.pointee.cwdProcPID = new.procPID; fs.pointee.cwdProcNamespace = new.procNamespace
                fs.pointee.cwdProcTaskOwner = new.procTaskOwner
                POSIXVFS.nodes![Int(previous.node)].references -= 1
                releasePath(previous); POSIXVFS.freeNodeIfUnreferenced(Int(previous.node))
            }
        }
        return 0
    }

    // Find the name that names a path in its visible parent. Mount-root paths
    // are first translated to their covered mountpoint, not the source's name.
    private static func component(_ original: VFSLocation) -> (Int, VFSLocation)? {
        var path = original
        for _ in 0..<maximumMounts {
            let value = record(path.namespace, path.mount).pointee
            if path.node != value.root { break }
            if value.parent < 0 { return nil }
            path.mount = value.parent; path.node = value.covered
        }
        let parent = POSIXVFS.nodes![Int(path.node)].parent
        if parent < 0 || parent == path.node { return nil }
        for i in 0..<POSIXVFS.maximumNodes where POSIXVFS.entries![i].node == path.node && POSIXVFS.entries![i].parent == parent {
            return (i, VFSLocation(namespace: path.namespace, mount: path.mount, node: parent))
        }
        return nil
    }

    static func path(_ location: VFSLocation, relativeTo root: VFSLocation,
                     buffer: UnsafeMutablePointer<UInt8>, capacity: Int,
                     procPID: Int32 = 0, procTaskOwner: Int32 = 0, procNamespace: Int32 = 0) -> Int64 {
        if capacity <= 0 { return -34 }
        let boundary = follow(root)
        if location == root || location == boundary { buffer[0] = 47; return 1 }
        var current = location
        var cursor = capacity
        for _ in 0..<(POSIXVFS.maximumNodes + maximumMounts) {
            if current == root || current == boundary {
                let count = capacity - cursor
                for i in 0..<count { buffer[i] = buffer[cursor + i] }
                return Int64(count)
            }
            guard let (entry, parent) = component(current) else { return -2 }
            let code = POSIXVFS.nodes![Int(POSIXVFS.entries![entry].node)].procCode
            if procTaskOwner != 0 && (code == POSIXVFS.procTaskMemberCode || code == 1) {
                let global = code == 1 ? procTaskOwner : procPID
                var number = Namespaces.visibleID(global: global, in: procNamespace)
                if number == 0 { return -2 }
                repeat {
                    if cursor <= 1 { return -34 }
                    cursor -= 1; buffer[cursor] = UInt8(number % 10) + 48
                    number /= 10
                } while number != 0
                cursor -= 1; buffer[cursor] = 47
                current = parent
                continue
            }
            let length = POSIXVFS.entries![entry].length
            if length + 1 > cursor { return -34 }
            cursor -= length
            let name = POSIXVFS.namePointer(entry)
            for i in 0..<length { buffer[cursor + i] = name[i] }
            cursor -= 1; buffer[cursor] = 47
            current = parent
        }
        return -40
    }

    private static func kindName(_ kind: UInt32) -> StaticString {
        switch kind { case 2: return "proc"; case 3: return "sysfs"; case 4: return "cgroup"; case 5: return "tmpfs"; case 6: return "nsfs"; case 7: return "mqueue"; case 8: return "devpts"; default: return "ramfs" }
    }

    private static func options(_ flags: UInt64, output: inout MountText) {
        output.text(flags & readOnly != 0 ? "ro" : "rw")
        if flags & noSuid != 0 { output.text(",nosuid") }
        if flags & noDevice != 0 { output.text(",nodev") }
        if flags & noExec != 0 { output.text(",noexec") }
    }

    static func renderProc(_ context: UnsafeMutablePointer<VFSContext>, mountInfo: Bool,
                           buffer: UnsafeMutableRawPointer, count: Int, offset: Int64 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if count < 0 || offset < 0 { return -22 }
        guard let scratch = Heap.allocate(byteCount: POSIXVFS.maximumPathBytes * 2) else { return -12 }
        defer { Heap.deallocate(scratch) }
        let text = scratch.assumingMemoryBound(to: UInt8.self)
        let namespace = context.pointee.mountNamespace
        let boundary = context.pointee.rootLocation
        var output = MountText(buffer: buffer.assumingMemoryBound(to: UInt8.self), capacity: count, offset: offset)
        for i in 0..<maximumMounts {
            let value = record(namespace, Int32(i)).pointee
            if !value.active || mountDepth(namespace, Int32(i), under: namespaces![Int(namespace)].root) < 0 { continue }
            let location = VFSLocation(namespace: namespace, mount: Int32(i), node: value.root)
            let containsRoot = boundary.namespace == namespace && boundary.mount == Int32(i)
            if !containsRoot && !within(location, boundary) { continue }
            let fs = filesystems![Int(value.filesystem)]
            let name = kindName(fs.kind)
            if mountInfo {
                output.decimal(value.identifier); output.byte(32)
                output.decimal(value.parent < 0 ? value.identifier : record(namespace, value.parent).pointee.identifier)
                output.text(" 0:"); output.decimal(fs.minor); output.byte(32)
                // The root field is relative to the backing filesystem root.
                let rootNode = containsRoot ? boundary.node : value.root
                var rootLength = 0
                var node = rootNode
                var cursor = POSIXVFS.maximumPathBytes
                while node != fs.root && node >= 0 {
                    var found = -1
                    for j in 0..<POSIXVFS.maximumNodes where POSIXVFS.entries![j].node == node { found = j; break }
                    if found < 0 { break }
                    let length = POSIXVFS.entries![found].length
                    if length + 1 > cursor { return -36 }
                    cursor -= length
                    for j in 0..<length { text[cursor + j] = POSIXVFS.namePointer(found)[j] }
                    cursor -= 1; text[cursor] = 47
                    node = POSIXVFS.nodes![Int(node)].parent
                }
                rootLength = POSIXVFS.maximumPathBytes - cursor
                if rootLength == 0 { output.byte(47) }
                else { for j in cursor..<POSIXVFS.maximumPathBytes { output.escaped(text[j]) } }
                output.byte(32)
            } else { output.text(name); output.byte(32) }
            if containsRoot { output.byte(47) }
            else {
                let length = path(location, relativeTo: boundary, buffer: text, capacity: POSIXVFS.maximumPathBytes)
                if length < 0 { return length }
                for j in 0..<Int(length) { output.escaped(text[j]) }
            }
            output.byte(32)
            if mountInfo {
                options(value.flags, output: &output); output.text(" - "); output.text(name)
                output.byte(32); output.text(name); output.byte(32)
                output.text(value.flags & readOnly != 0 ? "ro" : "rw")
                if fs.kind == 4 { output.text(",devices") }
                if fs.kind == 8 {
                    let length = DevPTS.renderOptions(filesystem: value.filesystem, buffer: text, count: POSIXVFS.maximumPathBytes)
                    if length < 0 { return Int64(length) }
                    for j in 0..<length { output.byte(text[j]) }
                }
                output.byte(10)
            } else {
                output.text(name); output.byte(32); options(value.flags, output: &output)
                if fs.kind == 4 { output.text(",devices") }
                if fs.kind == 8 {
                    let length = DevPTS.renderOptions(filesystem: value.filesystem, buffer: text, count: POSIXVFS.maximumPathBytes)
                    if length < 0 { return Int64(length) }
                    for j in 0..<length { output.byte(text[j]) }
                }
                output.text(" 0 0\n")
            }
        }
        return Int64(output.written)
    }
}
