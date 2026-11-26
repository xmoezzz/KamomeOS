// These RAM/pseudo filesystems do not store extended attributes. Expose that
// filesystem capability through the Linux xattr ABI: an existing inode has an
// empty attribute list; named reads and mutations return EOPNOTSUPP. In
// particular, never claim to have installed security.capability or an ACL.
extension POSIXVFS {
    static func extendedAttributes(_ context: UnsafeMutablePointer<VFSContext>, descriptor: Int32?,
                                   path: UnsafePointer<UInt8>?, length: Int, nofollow: Bool,
                                   list: Bool, mutation: Bool) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        let node: Int, location: VFSLocation
        if let descriptor {
            guard let open = openIndex(context, fd: descriptor) else { return -9 }
            if descriptions![open].flags & pathFlag != 0 { return -9 }
            node = Int(descriptions![open].node); location = Mounts.description(open)
        } else {
            guard let path else { return -14 }
            let lookup = resolve(context, dirfd: atCurrentDirectory, path: path,
                                 length: length, followFinalLink: !nofollow)
            if lookup.error != 0 { return lookup.error }
            if lookup.node < 0 { return -2 }
            node = lookup.node; location = lookup.location
        }
        if mutation && (!Mounts.writable(location) || nodes![node].readOnly) { return -30 }
        return list ? 0 : -95
    }
}
