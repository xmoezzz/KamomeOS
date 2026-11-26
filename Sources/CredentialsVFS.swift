extension POSIXVFS {
    static func callerCredentials() -> ProcessCredentials {
        ProcessManager.currentProcess()?.pointee.credentials ?? ProcessCredentials()
    }

    static func permissionCheck(node: Int, requested: UInt32, credentials supplied: ProcessCredentials? = nil,
                                real: Bool = false) -> Int64 {
        guard let nodes, node >= 0, node < maximumNodes, nodes[node].kind != 0 else { return -2 }
        if requested & ~UInt32(7) != 0 { return -22 }
        if requested == 0 { return 0 }
        if requested & 2 != 0 && nodes[node].readOnly { return -30 }
        var credentials = supplied ?? callerCredentials()
        if real {
            credentials.filesystemUID = credentials.realUID; credentials.filesystemGID = credentials.realGID
            credentials.effective = credentials.realUID == 0 ? credentials.permitted : 0
        }
        let shift: UInt32 = credentials.filesystemUID == nodes[node].uid ? 6
            : (credentials.belongsToGroup(nodes[node].gid) ? 3 : 0)
        if (nodes[node].mode >> shift) & requested == requested { return 0 }
        if credentials.has(LinuxCapability.dacOverride)
            && (requested & 1 == 0 || nodes[node].kind == 2 || nodes[node].mode & 0o111 != 0) { return 0 }
        if credentials.has(LinuxCapability.dacReadSearch) && requested & 2 == 0
            && (nodes[node].kind == 2 || requested & 1 == 0) { return 0 }
        return -13
    }

    static func metadataOwner(node: Int, credentials: ProcessCredentials? = nil) -> Bool {
        let credentials = credentials ?? callerCredentials()
        return credentials.filesystemUID == nodes![node].uid || credentials.has(LinuxCapability.fileOwner)
    }

    static func stickyRemovalAllowed(parent: Int, node: Int) -> Bool {
        let credentials = callerCredentials()
        return nodes![parent].mode & 0o1000 == 0 || credentials.filesystemUID == nodes![parent].uid
            || credentials.filesystemUID == nodes![node].uid || credentials.has(LinuxCapability.fileOwner)
    }

    static func clearPrivilegesAfterWrite(node: Int) {
        if callerCredentials().has(LinuxCapability.fileSetID) { return }
        let old = nodes![node].mode
        nodes![node].mode &= ~UInt32(0o4000)
        if nodes![node].mode & 0o10 != 0 { nodes![node].mode &= ~UInt32(0o2000) }
        if nodes![node].mode != old { nodes![node].changed = Clock.realtimeMilliseconds() }
    }

    static func changedMode(node: Int, requested: UInt32) -> UInt32 {
        var mode = requested & 0o7777
        let credentials = callerCredentials()
        if !credentials.has(LinuxCapability.fileSetID) && !credentials.belongsToGroup(nodes![node].gid) {
            mode &= ~UInt32(0o2000)
        }
        return (nodes![node].mode & 0o170000) | mode
    }

    // UInt32.max is the Linux -1 sentinel, independently for each ID.
    private static func changeOwner(node: Int, uid: UInt32, gid: UInt32,
                                    credentials: ProcessCredentials) -> Int64 {
        guard let nodes, node >= 0, node < maximumNodes, nodes[node].kind != 0 else { return -2 }
        if nodes[node].readOnly || cgroupNamespaceProtected(node: node) { return -30 }
        if !credentials.has(LinuxCapability.chown) {
            if credentials.filesystemUID != nodes[node].uid { return -1 }
            if uid != UInt32.max && uid != nodes[node].uid { return -1 }
            if gid != UInt32.max && gid != nodes[node].gid && !credentials.belongsToGroup(gid) { return -1 }
        }
        if uid != UInt32.max { nodes[node].uid = uid }
        if gid != UInt32.max { nodes[node].gid = gid }
        // Linux clears privilege bits on ownership changes of non-directories;
        // a non-executable setgid bit denotes mandatory locking and is retained.
        if nodes[node].kind != 2 {
            nodes[node].mode &= ~UInt32(0o4000)
            if nodes[node].mode & 0o10 != 0 { nodes[node].mode &= ~UInt32(0o2000) }
        }
        nodes[node].changed = Clock.realtimeMilliseconds()
        return 0
    }

    static func fchown(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                       uid: UInt32, gid: UInt32, credentials: ProcessCredentials? = nil) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        if !Mounts.writable(Mounts.description(open)) { return -30 }
        return changeOwner(node: Int(descriptions![open].node), uid: uid, gid: gid,
            credentials: credentials ?? callerCredentials())
    }

    static func chownAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                        path: UnsafePointer<UInt8>, length: Int, uid: UInt32, gid: UInt32,
                        flags: UInt32 = 0, credentials: ProcessCredentials? = nil) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~UInt32(0x100 | 0x1000) != 0 { return -22 }
        let node: Int
        if length == 0 && flags & 0x1000 != 0 {
            if dirfd == atCurrentDirectory {
                if !Mounts.writable(Mounts.cwd(context)) { return -30 }
                node = Int(context.pointee.cwd)
            }
            else {
                guard let open = openIndex(context, fd: dirfd) else { return -9 }
                if !Mounts.writable(Mounts.description(open)) { return -30 }
                node = Int(descriptions![open].node)
            }
        } else {
            let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: flags & 0x100 == 0)
            if lookup.error != 0 { return lookup.error }
            if lookup.node < 0 { return -2 }
            if !Mounts.writable(lookup.location) { return -30 }
            node = lookup.node
        }
        return changeOwner(node: node, uid: uid, gid: gid, credentials: credentials ?? callerCredentials())
    }
}
