// Namespace descriptors contain an immutable namespace reference, independent
// of the task that exposed it through proc. A real detached nsfs mount owns the
// inode; open descriptions and bind mounts keep that mount/object alive.
enum NamespaceFiles {
    static let nodeKind: UInt32 = 18
    static let networkCode: UInt32 = 19
    static let ipcCode: UInt32 = 21
    static let mountCode: UInt32 = 22
    static let utsCode: UInt32 = 23
    static let pidCode: UInt32 = 24
    static let mountFlag: UInt64 = 0x20000
    static let filesystemMagic: UInt64 = 0x6e736673
    static var device: UInt64 { Mounts.namespaceFileDevice() }

    static func templateKind(node: Int) -> UInt64? {
        switch POSIXVFS.nodes![node].procCode {
        case networkCode: return Namespaces.newNetwork
        case ipcCode: return Namespaces.newIPC
        case mountCode: return mountFlag
        case utsCode: return Namespaces.newUTS
        case pidCode: return Namespaces.newPID
        default: return nil
        }
    }

    static func identifier(kind: UInt64, namespace: Int32) -> UInt64 {
        if kind == Namespaces.newNetwork { return NetworkNamespaces.identifier(namespace) }
        if kind == Namespaces.newIPC { return IPCNamespaces.identifier(namespace) }
        if kind == mountFlag { return Mounts.namespaceFileIdentifier(namespace) }
        if kind == Namespaces.newUTS { return Namespaces.utsIdentifier(namespace) }
        if kind == Namespaces.newPID { return Namespaces.pidIdentifier(namespace) }
        return 0
    }

    static func target(pid: Int32, observer: Int32, kind: UInt64 = Namespaces.newNetwork) -> (Int32?, Int64) {
        if Namespaces.visibleID(global: pid, in: observer) == 0 { return (nil, -2) }
        guard let task = ProcessManager.procSnapshot(pid: pid) else { return (nil, -2) }
        if !ProcFiles.mayInspect(pid: pid) { return (nil, -13) }
        let namespace: Int32
        if kind == Namespaces.newNetwork { namespace = task.namespaces.network }
        else if kind == Namespaces.newIPC { namespace = task.namespaces.ipc }
        else if kind == Namespaces.newUTS { namespace = task.namespaces.uts }
        else if kind == Namespaces.newPID { namespace = task.namespaces.activePID }
        else if kind == mountFlag {
            guard let context = task.context else { return (nil, -2) }
            namespace = context.pointee.mountNamespace
        } else { return (nil, -22) }
        if identifier(kind: kind, namespace: namespace) == 0 { return (nil, -2) }
        return (namespace, 0)
    }

    static func setns(_ process: UnsafeMutablePointer<UserProcess>, fd: Int32, type: UInt64) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let context = process.pointee.context,
              let open = POSIXVFS.openIndex(context, fd: fd) else { return -9 }
        let node = Int(POSIXVFS.descriptions![open].node), value = POSIXVFS.nodes![node]
        if value.kind != nodeKind || (type != 0 && type != value.namespaceKind) { return -22 }
        let privileged = process.pointee.credentials.has(LinuxCapability.systemAdmin)
        if value.namespaceKind == Namespaces.newNetwork {
            return Namespaces.joinNetwork(&process.pointee.namespaces, namespace: value.namespaceObject, privileged: privileged)
        }
        if value.namespaceKind == Namespaces.newIPC {
            return Namespaces.joinIPC(&process.pointee.namespaces, namespace: value.namespaceObject, privileged: privileged)
        }
        if value.namespaceKind == mountFlag {
            return Mounts.join(context, namespace: value.namespaceObject, credentials: process.pointee.credentials)
        }
        if value.namespaceKind == Namespaces.newUTS {
            return Namespaces.joinUTS(&process.pointee.namespaces, namespace: value.namespaceObject, privileged: privileged)
        }
        if value.namespaceKind == Namespaces.newPID {
            return Namespaces.joinPID(&process.pointee.namespaces, namespace: value.namespaceObject, privileged: privileged)
        }
        return -22
    }

    static func readlink(namespace: Int32, kind: UInt64 = Namespaces.newNetwork,
                         buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        if count <= 0 { return -22 }
        let identifier = identifier(kind: kind, namespace: namespace)
        if identifier == 0 { return -2 }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        var written = 0
        func byte(_ value: UInt8) { if written < count { bytes[written] = value }; written += 1 }
        let prefix: StaticString
        switch kind {
        case Namespaces.newNetwork: prefix = "net:["
        case Namespaces.newIPC: prefix = "ipc:["
        case Namespaces.newUTS: prefix = "uts:["
        case Namespaces.newPID: prefix = "pid:["
        default: prefix = "mnt:["
        }
        for i in 0..<prefix.utf8CodeUnitCount { byte(prefix.utf8Start[i]) }
        var divisor: UInt64 = 1
        while identifier / divisor >= 10 { divisor *= 10 }
        var remaining = identifier
        while divisor != 0 { byte(UInt8(remaining / divisor) + 48); remaining %= divisor; divisor /= 10 }
        byte(93)
        return Int64(min(written, count))
    }
}

extension POSIXVFS {
    static func releaseNamespaceNode(node: Int) {
        let value = nodes![node]
        if value.namespaceKind == Namespaces.newNetwork { NetworkNamespaces.release(value.namespaceObject) }
        if value.namespaceKind == Namespaces.newIPC { IPCNamespaces.release(value.namespaceObject) }
        if value.namespaceKind == NamespaceFiles.mountFlag { Mounts.releaseNamespace(value.namespaceObject) }
        if value.namespaceKind == Namespaces.newUTS { Namespaces.releaseUTS(value.namespaceObject) }
        if value.namespaceKind == Namespaces.newPID { Namespaces.releasePID(value.namespaceObject) }
    }

    static func procNamespaceMountSource(_ context: UnsafeMutablePointer<VFSContext>,
                                         lookup: VFSLookup) -> (VFSLookup, VFSLocation?)? {
        if lookup.node < 0 { return nil }
        guard let kind = NamespaceFiles.templateKind(node: lookup.node) else { return nil }
        var result = lookup
        let target = NamespaceFiles.target(pid: lookup.procPID, observer: lookup.procNamespace, kind: kind)
        guard let namespace = target.0 else { result.error = target.1; return (result, nil) }
        guard let node = allocateNode(kind: NamespaceFiles.nodeKind, mode: 0o100444, parent: 0) else {
            result.error = -28; return (result, nil)
        }
        nodes![node].links = 0
        nodes![node].readOnly = true
        nodes![node].uid = 0; nodes![node].gid = 0
        nodes![node].namespaceKind = kind
        nodes![node].namespaceObject = namespace
        nodes![node].serial = NamespaceFiles.identifier(kind: kind, namespace: namespace)
        if kind == Namespaces.newNetwork { NetworkNamespaces.retain(namespace) }
        else if kind == Namespaces.newIPC { IPCNamespaces.retain(namespace) }
        else if kind == Namespaces.newUTS { Namespaces.retainUTS(namespace) }
        else if kind == Namespaces.newPID { Namespaces.retainPID(namespace) }
        else { Mounts.retainNamespace(namespace) }
        guard let location = Mounts.anonymousNamespaceFile(context, node: node) else {
            freeNodeIfUnreferenced(node); result.error = -28; return (result, nil)
        }
        result.node = node; result.location = location
        result.procPID = 0; result.procNamespace = 0; result.procFD = -1
        result.procTaskOwner = 0
        return (result, location)
    }

    static func procNamespaceOpen(_ context: UnsafeMutablePointer<VFSContext>, lookup: VFSLookup,
                                  flags: UInt32) -> Int64? {
        if lookup.node < 0 || NamespaceFiles.templateKind(node: lookup.node) == nil { return nil }
        if flags & 0x8000 != 0 { return flags & pathFlag != 0 ? nil : -40 }
        if flags & 0x4000 != 0 { return -20 }
        if flags & (readWriteMask | 0x40 | 0x200 | 0x400) != 0 && flags & pathFlag == 0 { return -13 }
        guard let fd = freeDescriptor(context) else { return -24 }
        guard let (source, lease) = procNamespaceMountSource(context, lookup: lookup) else { return -22 }
        defer { if let lease { Mounts.releasePath(lease) } }
        if source.error != 0 { return source.error }
        guard let open = allocateDescription(node: source.node, flags: flags & ~closeExecFlag, location: source.location) else { return -23 }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
        return Int64(fd)
    }

    static func procNamespaceStat(lookup: VFSLookup, follow: Bool, buffer: UnsafeMutableRawPointer) -> Int64? {
        guard let kind = NamespaceFiles.templateKind(node: lookup.node) else { return nil }
        let target = NamespaceFiles.target(pid: lookup.procPID, observer: lookup.procNamespace, kind: kind)
        guard let namespace = target.0 else { return target.1 }
        writeStat(node: lookup.node, buffer: buffer)
        if follow {
            buffer.storeBytes(of: NamespaceFiles.device, as: UInt64.self)
            buffer.storeBytes(of: NamespaceFiles.identifier(kind: kind, namespace: namespace), toByteOffset: 8, as: UInt64.self)
            buffer.storeBytes(of: UInt32(0o100444), toByteOffset: 16, as: UInt32.self)
            buffer.storeBytes(of: UInt32(1), toByteOffset: 20, as: UInt32.self)
        }
        return 0
    }
}
