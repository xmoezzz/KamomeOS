extension POSIXVFS {
    static func messageQueueOpen(_ context: UnsafeMutablePointer<VFSContext>, lookup: VFSLookup,
                                 flags: UInt32, mode: UInt32) -> Int64? {
        if lookup.node >= 0 {
            if nodes![lookup.node].kind == MessageQueues.nodeKind && flags & 0x200 != 0 { return -22 }
            return nil
        }
        if !MessageQueues.isDirectory(lookup.parent) { return nil }
        if flags & 0x40 == 0 { return -2 }
        if lookup.trailingSlash || flags & 0x4000 != 0 { return -21 }
        if flags & ~(UInt32(3 | 0x40 | 0x80 | 0x800 | 0x80000)) != 0 { return -22 }
        let result = lookup.withFinalName { name in
            MessageQueues.openAtRoot(context, root: lookup.parent, name: name, length: lookup.lastLength,
                flags: flags, mode: mode, location: lookup.parentLocation)
        }
        // Ordinary open follows its own O_CLOEXEC argument. mq_open itself
        // always sets close-on-exec, as required by its Linux syscall ABI.
        if result >= 0 { context.pointee.descriptors[Int(result)].flags = flags & 0x80000 != 0 ? 1 : 0 }
        return result
    }
}
