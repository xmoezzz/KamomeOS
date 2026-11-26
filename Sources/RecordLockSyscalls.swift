extension Syscalls {
    static func recordLock(_ process: UnsafeMutablePointer<UserProcess>, files: UnsafeMutablePointer<VFSContext>,
                           fd: Int32, operation: Int32, address: UInt64) -> Int64? {
        guard let open = POSIXVFS.openIndex(files, fd: fd) else { return -9 }
        let description = POSIXVFS.descriptions![open]
        if description.flags & POSIXVFS.pathFlag != 0 { return -9 }
        let node = Int(description.node)
        let file = POSIXVFS.nodes![node]
        if file.kind != 1 && file.kind != 10 { return -22 }

        // Linux AArch64 struct flock: two shorts, two off_t values, and pid_t.
        let bytes = buffer()
        guard VirtualMemory.copyIn(root: process.pointee.root, user: address, kernel: bytes, count: 32) else { return -14 }
        let type = bytes.load(as: Int16.self)
        if type != RecordLocks.read && type != RecordLocks.write && (type != RecordLocks.unlock || operation == 5) { return -22 }
        let access = description.flags & POSIXVFS.readWriteMask
        if operation != 5 && ((type == RecordLocks.read && access == 1) || (type == RecordLocks.write && access == 0)) { return -9 }
        let base: Int64
        switch bytes.load(fromByteOffset: 2, as: Int16.self) {
        case 0: base = 0
        case 1: base = description.offset
        case 2: base = Int64(file.size)
        default: return -22
        }
        let (start, startOverflow) = base.addingReportingOverflow(bytes.load(fromByteOffset: 8, as: Int64.self))
        if startOverflow { return -75 }
        if start < 0 { return -22 }

        let length = bytes.load(fromByteOffset: 16, as: Int64.self)
        var range = RecordLockRange(first: start, last: .max)
        if length < 0 {
            range.first = start + length
            range.last = start - 1
            if range.first < 0 { return -22 }
        } else if length > 0 {
            let (last, overflow) = start.addingReportingOverflow(length - 1)
            if overflow { return -75 }
            range.last = last
        }

        let request = RecordLock(node: node, owner: process.pointee.tgid, type: type, range: range)
        if operation == 5 {
            guard let conflict = RecordLocks.conflict(request) else {
                bytes.storeBytes(of: RecordLocks.unlock, as: Int16.self)
                return copyOut(process, address, 32) ? 0 : -14
            }
            clear(32)
            bytes.storeBytes(of: conflict.type, as: Int16.self)
            bytes.storeBytes(of: conflict.range.first, toByteOffset: 8, as: Int64.self)
            let length = conflict.range.last == .max ? 0 : conflict.range.last - conflict.range.first + 1
            bytes.storeBytes(of: length, toByteOffset: 16, as: Int64.self)
            let pid = ProcessManager.visibleID(process, global: conflict.owner)
            bytes.storeBytes(of: pid, toByteOffset: 24, as: Int32.self)
            return copyOut(process, address, 32) ? 0 : -14
        }

        let result = RecordLocks.apply(request)
        if result != -11 || operation != 7 { return result }
        if ProcessManager.recordLockWouldDeadlock(request) { return -35 }
        // Freeze the range before sleeping, independent of later seek, resize,
        // or user changes to struct flock. Reject any replacement descriptor.
        ProcessManager.block(process, kind: .recordLock, a: UInt64(UInt32(bitPattern: fd)),
            b: description.generation, c: UInt64(range.first), d: UInt64(range.last), e: UInt64(type))
        return nil
    }
}
