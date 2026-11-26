// An executable owns an inode and its mount independently of its pathname or
// any user descriptor. Process fork/exec/exit explicitly retain/transfer/drop
// this value, just as they do an address space. All byte borrowing is IRQ-masked.
struct ExecutableFile {
    var location: VFSLocation
    var serial: UInt64
    var node: Int { Int(location.node) }
}

struct ExecutableFileBytes {
    var bytes: UnsafePointer<UInt8>
    var count: Int
    // Ordinary files borrow their contiguous image. A page-backed memfd needs
    // a temporary contiguous copy for the existing ELF loader's pointer ABI.
    var allocation: UnsafeMutableRawPointer? = nil

    func release() { if let allocation { Heap.deallocate(allocation) } }
}

extension POSIXVFS {
    static func executableValid(_ file: ExecutableFile) -> Bool {
        guard let nodes, file.node >= 0, file.node < maximumNodes else { return false }
        return nodes[file.node].serial == file.serial && nodes[file.node].references != 0
            && (nodes[file.node].kind == 1 || nodes[file.node].kind == 10)
    }

    // This selects a file; ELF/shebang validation still belongs to the loader.
    // AT_EMPTY_PATH accepts an O_PATH descriptor and ignores its current offset.
    static func openExecutable(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                               path: UnsafePointer<UInt8>, length: Int,
                               flags: UInt32 = 0) -> (ExecutableFile?, Int64) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if flags & ~UInt32(0x100 | 0x1000) != 0 { return (nil, -22) }
        let location: VFSLocation
        if length == 0 {
            if flags & 0x1000 == 0 { return (nil, -2) }
            if dirfd == atCurrentDirectory { location = Mounts.cwd(context) }
            else {
                guard let open = openIndex(context, fd: dirfd) else { return (nil, -9) }
                location = Mounts.description(open)
            }
        } else {
            let lookup = resolve(context, dirfd: dirfd, path: path, length: length,
                                 followFinalLink: flags & 0x100 == 0)
            if lookup.error != 0 { return (nil, lookup.error) }
            if lookup.node < 0 { return (nil, -2) }
            location = lookup.location
        }
        let node = Int(location.node)
        if node < 0 || node >= maximumNodes { return (nil, -2) }
        if nodes![node].mode & 0o170000 == 0o120000 { return (nil, -40) }
        if nodes![node].kind != 1 && nodes![node].kind != 10 { return (nil, -13) }
        if Mounts.flags(location) & Mounts.noExec != 0 { return (nil, -13) }
        let permission = permissionCheck(node: node, requested: 1)
        if permission < 0 { return (nil, permission) }
        if nodes![node].kind == 1 {
            for i in 0..<maximumOpenDescriptions {
                let value = descriptions![i]
                if value.references != 0 && value.node == Int32(node)
                    && value.flags & pathFlag == 0 && value.flags & readWriteMask != 0 { return (nil, -26) }
            }
            if VirtualMemory.fileHasWritableMappings(node: node) { return (nil, -26) }
        }
        let file = ExecutableFile(location: location, serial: nodes![node].serial)
        retainExecutable(file)
        return (file, 0)
    }

    // Copies of ExecutableFile are borrowed until explicitly retained.
    static func retainExecutable(_ file: ExecutableFile) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let nodes, file.node >= 0, file.node < maximumNodes,
              nodes[file.node].serial == file.serial,
              nodes[file.node].kind == 1 || nodes[file.node].kind == 10 else { panic("retain stale executable") }
        nodes[file.node].references += 1
        if nodes[file.node].kind == 1 { nodes[file.node].executions += 1 }
        Mounts.retainPath(file.location)
    }

    static func releaseExecutable(_ file: ExecutableFile) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !executableValid(file) { panic("release stale executable") }
        if nodes![file.node].kind == 1 {
            if nodes![file.node].executions == 0 { panic("executable lease underflow") }
            nodes![file.node].executions -= 1
        }
        nodes![file.node].references -= 1
        Mounts.releasePath(file.location)
        freeNodeIfUnreferenced(file.node)
    }

    static func executableCredentials(_ file: ExecutableFile) -> ProcessCredentials {
        let value = nodes![file.node]
        return callerCredentials().executing(mode: value.mode, uid: value.uid, gid: value.gid,
            suppressSetID: Mounts.flags(file.location) & Mounts.noSuid != 0)
    }

    // A copying reader for loaders that can consume individual ranges/pages.
    // It never consults a pathname or changes a user descriptor's offset.
    static func readExecutable(_ file: ExecutableFile, offset: Int, buffer: UnsafeMutableRawPointer,
                               count: Int) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !executableValid(file) { return -9 }
        if offset < 0 || count < 0 { return -22 }
        let size = nodes![file.node].size
        if offset >= size || count == 0 { return 0 }
        let amount = min(count, size - offset)
        if nodes![file.node].kind == 10 {
            return readMemoryFile(node: file.node, buffer: buffer, count: amount, offset: Int64(offset))
        }
        synchronizeRegularMappings(node: file.node, offset: offset, count: amount)
        guard let bytes = nodes![file.node].data else { return -5 }
        buffer.copyMemory(from: UnsafeRawPointer(bytes.advanced(by: offset)), byteCount: amount)
        nodes![file.node].accessed = Clock.realtimeMilliseconds()
        return Int64(amount)
    }

    static func executableBytes(_ file: ExecutableFile) -> (ExecutableFileBytes?, Int64) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !executableValid(file) { return (nil, -9) }
        let count = nodes![file.node].size
        if nodes![file.node].kind == 1 {
            synchronizeRegularMappings(node: file.node)
            let empty: StaticString = ""
            return (ExecutableFileBytes(bytes: nodes![file.node].data.map { UnsafePointer($0) } ?? empty.utf8Start,
                                        count: count), 0)
        }
        if count == 0 {
            let empty: StaticString = ""
            return (ExecutableFileBytes(bytes: empty.utf8Start, count: 0), 0)
        }
        guard let storage = Heap.allocate(byteCount: count) else { return (nil, -12) }
        let result = readMemoryFile(node: file.node, buffer: storage, count: count, offset: 0)
        if result != Int64(count) { Heap.deallocate(storage); return (nil, result < 0 ? result : -5) }
        return (ExecutableFileBytes(bytes: UnsafePointer(storage.assumingMemoryBound(to: UInt8.self)),
                                    count: count, allocation: storage), 0)
    }

    // Reopen /proc/<pid>/exe as a new OFD. No saved pathname is involved, so
    // unlink, rename and a caller's chroot cannot redirect the operation.
    static func reopenExecutable(_ context: UnsafeMutablePointer<VFSContext>, file: ExecutableFile,
                                 flags inputFlags: UInt32) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !executableValid(file) { return -2 }
        let flags = inputFlags & pathFlag != 0 ? inputFlags & (pathFlag | 0x4000 | 0x8000 | closeExecFlag) : inputFlags
        if flags & 0x4000 != 0 { return -20 }
        if flags & 0x8000 != 0 { return -40 }
        if flags & 0xc0 == 0xc0 { return -17 }
        if flags & UInt32(0x10000 | 0x2000) != 0 { return -95 }
        let supported: UInt32 = 0x121fc3 | pathFlag | closeExecFlag
        if flags & ~supported != 0 { return -22 }
        if flags & readWriteMask == 3 { return -22 }
        if flags & 0x200 != 0 && flags & readWriteMask == 0 { return -22 }
        let node = file.node
        if flags & pathFlag == 0 {
            let writing = flags & readWriteMask != 0
            if writing && nodes![node].kind == 1 && nodes![node].executions != 0 { return -26 }
            if writing && (nodes![node].readOnly || !Mounts.writable(file.location)) { return -30 }
            let access = permissionCheck(node: node, requested: writing ? (flags & readWriteMask == 1 ? 2 : 6) : 4)
            if access < 0 { return access }
        }
        guard let fd = freeDescriptor(context) else { return -24 }
        let status = flags & ~UInt32(0x40 | 0x80 | 0x100 | 0x200 | closeExecFlag)
        guard let open = allocateDescription(node: node, flags: status, location: file.location) else { return -23 }
        if flags & 0x200 != 0 {
            let result = nodes![node].kind == 10 ? resizeMemoryFile(node: node, length: 0) : resize(node: node, length: 0)
            if result < 0 { releaseDescription(open); return result }
        }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag == 0 ? 0 : 1)
        return Int64(fd)
    }
}
