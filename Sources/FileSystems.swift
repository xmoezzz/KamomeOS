// Linux statfs describes the concrete RAM, proc, sys and devices-cgroup views.
// All storage in this kernel is volatile; there is no backing block device.
extension POSIXVFS {
    static func filesystemStats(node: Int, buffer: UnsafeMutableRawPointer) -> Int64 {
        guard let nodes, node >= 0, node < maximumNodes, nodes[node].kind != 0 else { return -2 }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 120)
        let magic: UInt64 = nodes[node].kind == NamespaceFiles.nodeKind
            ? NamespaceFiles.filesystemMagic : Mounts.filesystemMagic(node: node)
        let blockSize: UInt64 = magic == 0x1cd1 ? 1024 : 4096
        buffer.storeBytes(of: magic, as: UInt64.self)
        buffer.storeBytes(of: blockSize, toByteOffset: 8, as: UInt64.self)
        if magic == 0x858458f6 || magic == 0x01021994 {
            let physical = UInt64(VirtualMemory.pageCount) * 4096
            let heap = arch_heap_end() - arch_heap_start()
            let free = Heap.freeBytes() + physical - VirtualMemory.usedPages() * 4096
            var unused: UInt64 = 0
            for i in 1..<maximumNodes where nodes[i].kind == 0 { unused += 1 }
            let quota = Mounts.tmpfsStatistics(node: node, defaultBlocks: (heap + physical) / 4096,
                availableBlocks: free / 4096, availableInodes: unused)
            buffer.storeBytes(of: quota?.0 ?? (heap + physical) / 4096, toByteOffset: 16, as: UInt64.self)
            buffer.storeBytes(of: quota?.1 ?? free / 4096, toByteOffset: 24, as: UInt64.self)
            buffer.storeBytes(of: quota?.1 ?? free / 4096, toByteOffset: 32, as: UInt64.self)
            buffer.storeBytes(of: quota?.2 ?? UInt64(maximumNodes), toByteOffset: 40, as: UInt64.self)
            buffer.storeBytes(of: quota?.3 ?? unused, toByteOffset: 48, as: UInt64.self)
        }
        buffer.storeBytes(of: magic, toByteOffset: 56, as: UInt64.self)
        buffer.storeBytes(of: UInt64(maximumNameBytes), toByteOffset: 64, as: UInt64.self)
        buffer.storeBytes(of: blockSize, toByteOffset: 72, as: UInt64.self)
        return 0
    }

    static func statFS(_ context: UnsafeMutablePointer<VFSContext>, path: UnsafePointer<UInt8>,
                       length: Int, buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        var lookup = resolve(context, dirfd: atCurrentDirectory, path: path, length: length)
        if lookup.error < 0 { return lookup.error }
        // statfs follows a proc namespace magic link, including target access
        // checks. fstatfs on an O_PATH|O_NOFOLLOW descriptor instead describes
        // its procfs symlink inode, not the nsfs object behind that symlink.
        var lease: VFSLocation? = nil
        if let (materialized, retained) = procNamespaceMountSource(context, lookup: lookup) {
            lookup = materialized; lease = retained
        }
        defer { if let lease { Mounts.releasePath(lease) } }
        if lookup.error < 0 { return lookup.error }
        let result = filesystemStats(node: lookup.node, buffer: buffer)
        if result == 0 { buffer.storeBytes(of: Mounts.flags(lookup.location) & 15, toByteOffset: 80, as: UInt64.self) }
        return result
    }

    static func fstatFS(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                        buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let index = openIndex(context, fd: fd) else { return -9 }
        let result = filesystemStats(node: Int(descriptions![index].node), buffer: buffer)
        if result == 0 { buffer.storeBytes(of: Mounts.flags(Mounts.description(index)) & 15, toByteOffset: 80, as: UInt64.self) }
        return result
    }
}
