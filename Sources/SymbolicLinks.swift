// Ordinary symlinks store target bytes independently of namespace entries.
// A target is interpreted by the resolver relative to the containing directory
// (or the caller's root for an absolute target), never by string-prefix escape.
extension POSIXVFS {
    static func symbolicLinkTarget(node: Int) -> (UnsafePointer<UInt8>, Int)? {
        guard node >= 0, node < maximumNodes, nodes![node].kind == 15,
              let data = nodes![node].data else { return nil }
        return (UnsafePointer(data), nodes![node].size)
    }

    static func symbolicLinkAt(_ context: UnsafeMutablePointer<VFSContext>,
                               target: UnsafePointer<UInt8>, targetLength: Int,
                               dirfd: Int32, path: UnsafePointer<UInt8>, length: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if targetLength <= 0 { return -2 }
        if targetLength > maximumPathBytes { return -36 }
        for i in 0..<targetLength where target[i] == 0 { return -22 }
        let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: false)
        if lookup.error != 0 { return lookup.error }
        if lookup.node >= 0 { return -17 }
        if lookup.trailingSlash || lookup.parent < 0 { return -2 }
        if MessageQueues.isDirectory(lookup.parent) { return -1 }
        if DevPTS.isDirectory(lookup.parent) { return -1 }
        if !Mounts.writable(lookup.parentLocation) || nodes![lookup.parent].readOnly
            || cgroupNamespaceProtected(node: lookup.parent) { return -30 }
        let permission = permissionCheck(node: lookup.parent, requested: 3)
        if permission < 0 { return permission }
        guard let storage = Heap.allocate(byteCount: targetLength + 1) else { return -12 }
        storage.copyMemory(from: UnsafeRawPointer(target), byteCount: targetLength)
        storage.storeBytes(of: UInt8(0), toByteOffset: targetLength, as: UInt8.self)
        guard let node = allocateNode(kind: 15, mode: 0o120777, parent: lookup.parent) else {
            Heap.deallocate(storage); return -28
        }
        nodes![node].data = storage.assumingMemoryBound(to: UInt8.self)
        nodes![node].size = targetLength
        nodes![node].capacity = targetLength + 1
        if nodes![lookup.parent].mode & 0o2000 != 0 { nodes![node].gid = nodes![lookup.parent].gid }
        let entry = lookup.withFinalName { name in
            allocateName(parent: lookup.parent, node: node, path: name, start: 0, count: lookup.lastLength)
        }
        guard entry != nil else {
            nodes![node].links = 0; freeNodeIfUnreferenced(node); return -28
        }
        nodes![lookup.parent].modified = Clock.realtimeMilliseconds()
        nodes![lookup.parent].changed = nodes![lookup.parent].modified
        return 0
    }
}
