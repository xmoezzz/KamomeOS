// Proc descriptor directories are live views of one captured task's descriptor
// table. Decimal children are magic links: following one uses the referenced
// inode and mount directly, even after chroot or unlink. Reopening creates a new
// open description; dup continues to share the original description and offset.
extension POSIXVFS {
    // Static root names precede dynamic process groups. The dynamic cookie
    // stores the last global TGID; names are translated through this proc
    // mount's retained PID namespace, independent of the current reader.
    static func procRootGetdents(_ context: UnsafeMutablePointer<VFSContext>, open: Int,
                                 buffer: UnsafeMutableRawPointer, count: Int) -> Int64? {
        let description = descriptions![open]
        let node = Int(description.node)
        if nodes![node].procCode != 100 { return nil }
        if count < 0 || description.offset < 0 { return -22 }
        let location = Mounts.description(open)
        let observer = Mounts.procPIDNamespace(location) ?? description.procNamespace
        let dynamicStart = Int64(maximumNodes + 2)
        var template = -1
        for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(node) {
            let child = Int(entries![i].node)
            if nodes![child].procCode == 1 { template = child; break }
        }
        if template < 0 { return -2 }
        var cursor = description.offset
        var written = 0
        while cursor <= dynamicStart + Int64(Int32.max) {
            let entryNode: Int
            let name: UnsafePointer<UInt8>?
            let nameLength: Int
            let next: Int64
            var global: Int32 = 0, visible: Int32 = 0
            if cursor == 0 {
                let dot: StaticString = "."
                name = dot.utf8Start; nameLength = 1; entryNode = node; next = 1
            } else if cursor == 1 {
                let dotdot: StaticString = ".."
                name = dotdot.utf8Start; nameLength = 2
                entryNode = Int(Mounts.parent(location, boundary: context.pointee.rootLocation).node); next = 2
            } else if cursor < dynamicStart {
                let entry = Int(cursor - 2)
                if entries![entry].node < 0 || entries![entry].parent != Int32(node) { cursor += 1; continue }
                entryNode = Int(entries![entry].node)
                // Internal proc inode templates are never public names.
                if nodes![entryNode].procCode == procTaskMemberCode || nodes![entryNode].procCode == 16 {
                    cursor += 1; continue
                }
                name = UnsafePointer(namePointer(entry)); nameLength = entries![entry].length; next = cursor + 1
            } else {
                var after = Int32(cursor - dynamicStart)
                while let candidate = ProcessManager.procProcessID(after: after) {
                    after = candidate
                    let local = Namespaces.visibleID(global: candidate, in: observer)
                    if local != 0 { global = candidate; visible = local; break }
                }
                if global == 0 { break }
                var digits = 1, remaining = visible
                while remaining >= 10 { digits += 1; remaining /= 10 }
                name = nil; nameLength = digits; entryNode = template; next = dynamicStart + Int64(global)
            }
            let length = (19 + nameLength + 1 + 7) & ~7
            if length > count - written {
                if written == 0 { return -22 }
                break
            }
            let record = buffer.advanced(by: written)
            record.initializeMemory(as: UInt8.self, repeating: 0, count: length)
            record.storeBytes(of: procTaskInode(node: entryNode, pid: global, owner: 0), as: UInt64.self)
            record.storeBytes(of: next, toByteOffset: 8, as: Int64.self)
            record.storeBytes(of: UInt16(length), toByteOffset: 16, as: UInt16.self)
            record.storeBytes(of: UInt8((nodes![entryNode].mode >> 12) & 15), toByteOffset: 18, as: UInt8.self)
            if let name {
                for i in 0..<nameLength { record.storeBytes(of: name[i], toByteOffset: 19 + i, as: UInt8.self) }
            } else {
                var remaining = visible
                for i in 0..<nameLength {
                    record.storeBytes(of: UInt8(remaining % 10) + 48, toByteOffset: 19 + nameLength - i - 1, as: UInt8.self)
                    remaining /= 10
                }
            }
            written += length; cursor = next
        }
        descriptions![open].offset = cursor
        return Int64(written)
    }

    // Task directories enumerate the current group membership, rather than
    // publishing the hidden inode template or every process in the system.
    // Cookies retain the last global TID, while names use the proc mount's
    // PID namespace. A dup shares this cursor just like other directories.
    static func procTaskGetdents(open: Int, buffer: UnsafeMutableRawPointer, count: Int) -> Int64? {
        let description = descriptions![open]
        let node = Int(description.node)
        if nodes![node].procCode != procTaskDirectoryCode { return nil }
        if count < 0 || description.offset < 0 { return -22 }
        guard description.procTaskOwner != 0,
              let owner = ProcessManager.procSnapshot(pid: description.procTaskOwner) else { return -2 }
        var template = -1
        for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(node) {
            let child = Int(entries![i].node)
            if nodes![child].procCode == procTaskMemberCode { template = child; break }
        }
        if template < 0 { return -2 }
        var cursor = description.offset
        var written = 0
        while cursor <= Int64(Int32.max) + 2 {
            var tid: Int32 = 0, visible: Int32 = 0
            if cursor >= 2 {
                var after = Int32(cursor - 2)
                while let candidate = ProcessManager.procThreadID(after: after, tgid: owner.tgid) {
                    after = candidate
                    let local = Namespaces.visibleID(global: candidate, in: description.procNamespace)
                    if local != 0 { tid = candidate; visible = local; break }
                }
                if tid == 0 { break }
            }
            var digits = 1
            if visible > 0 { var rest = visible; while rest >= 10 { digits += 1; rest /= 10 } }
            let nameLength = cursor == 1 ? 2 : digits
            let length = (19 + nameLength + 1 + 7) & ~7
            if length > count - written {
                if written == 0 { return -22 }
                break
            }
            let record = buffer.advanced(by: written)
            record.initializeMemory(as: UInt8.self, repeating: 0, count: length)
            let inode = cursor == 0 ? procTaskInode(node: node, pid: description.procPID, owner: description.procTaskOwner) :
                (cursor == 1 ? procTaskInode(node: Int(nodes![node].parent), pid: description.procTaskOwner, owner: 0) :
                    procTaskInode(node: template, pid: tid, owner: description.procTaskOwner))
            let next = cursor < 2 ? cursor + 1 : Int64(tid) + 2
            record.storeBytes(of: inode, as: UInt64.self)
            record.storeBytes(of: next, toByteOffset: 8, as: Int64.self)
            record.storeBytes(of: UInt16(length), toByteOffset: 16, as: UInt16.self)
            record.storeBytes(of: UInt8(4), toByteOffset: 18, as: UInt8.self)
            if cursor < 2 {
                record.storeBytes(of: UInt8(46), toByteOffset: 19, as: UInt8.self)
                if cursor == 1 { record.storeBytes(of: UInt8(46), toByteOffset: 20, as: UInt8.self) }
            } else {
                var remaining = visible
                for i in 0..<digits {
                    record.storeBytes(of: UInt8(remaining % 10) + 48, toByteOffset: 19 + digits - i - 1, as: UInt8.self)
                    remaining /= 10
                }
            }
            written += length; cursor = next
        }
        descriptions![open].offset = cursor
        return Int64(written)
    }

    static func procFDDescription(pid: Int32, fd: Int32, pidNamespace: Int32) -> (Int?, Int64) {
        if fd < 0 || fd >= Int32(maximumDescriptors) || Namespaces.visibleID(global: pid, in: pidNamespace) == 0 { return (nil, -2) }
        guard let context = ProcessManager.procSnapshot(pid: pid)?.context else { return (nil, -2) }
        if !ProcFiles.mayInspect(pid: pid) { return (nil, -13) }
        guard let open = openIndex(context, fd: fd) else { return (nil, -2) }
        return (open, 0)
    }

    static func procFDLookup(parent: Int, path: UnsafePointer<UInt8>, start: Int, count: Int,
                             pid: Int32, pidNamespace: Int32) -> (node: Int, fd: Int32, error: Int64)? {
        if nodes![parent].procCode != 15 { return nil }
        if count == 0 || (count > 1 && path[start] == 48) { return (-1, -1, -2) }
        var fd: Int32 = 0
        for i in 0..<count {
            let character = path[start + i]
            if character < 48 || character > 57 || fd > (Int32.max - Int32(character - 48)) / 10 { return (-1, -1, -2) }
            fd = fd * 10 + Int32(character - 48)
        }
        let target = procFDDescription(pid: pid, fd: fd, pidNamespace: pidNamespace)
        if target.0 == nil { return (-1, fd, target.1) }
        for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(parent) {
            let node = Int(entries![i].node)
            if nodes![node].procCode == 16 { return (node, fd, 0) }
        }
        return (-1, fd, -2)
    }

    private static func procFDInode(directory: Int, pid: Int32, fd: Int32) -> UInt64 {
        (nodes![directory].serial << 32) ^ (UInt64(UInt32(bitPattern: pid)) << 8) ^ UInt64(UInt32(bitPattern: fd) + 2)
    }

    static func procFDStat(node: Int, pid: Int32, fd: Int32, pidNamespace: Int32,
                           buffer: UnsafeMutableRawPointer) -> Int64 {
        let target = procFDDescription(pid: pid, fd: fd, pidNamespace: pidNamespace)
        guard let open = target.0 else { return target.1 }
        writeStat(node: node, buffer: buffer)
        buffer.storeBytes(of: procFDInode(directory: Int(nodes![node].parent), pid: pid, fd: fd), toByteOffset: 8, as: UInt64.self)
        let mode = descriptions![open].flags & readWriteMask
        let permissions: UInt32 = mode == 0 ? 0o500 : (mode == 1 ? 0o300 : 0o700)
        buffer.storeBytes(of: UInt32(0o120000) | permissions, toByteOffset: 16, as: UInt32.self)
        if let credentials = ProcessManager.procSnapshot(pid: pid)?.credentials {
            buffer.storeBytes(of: credentials.effectiveUID, toByteOffset: 24, as: UInt32.self)
            buffer.storeBytes(of: credentials.effectiveGID, toByteOffset: 28, as: UInt32.self)
        }
        return 0
    }

    static func procFDGetdents(open: Int, buffer: UnsafeMutableRawPointer, count: Int) -> Int64? {
        let description = descriptions![open]
        let node = Int(description.node)
        if nodes![node].procCode != 15 { return nil }
        if count < 0 { return -22 }
        if Namespaces.visibleID(global: description.procPID, in: description.procNamespace) == 0 { return -2 }
        guard let target = ProcessManager.procSnapshot(pid: description.procPID)?.context else { return -2 }
        if !ProcFiles.mayInspect(pid: description.procPID) { return -13 }
        var cursor = Int(description.offset)
        if cursor < 0 { return -22 }
        var written = 0
        while cursor < maximumDescriptors + 2 {
            let fd = cursor - 2
            if fd >= 0 && openIndex(target, fd: Int32(fd)) == nil { cursor += 1; continue }
            var digits = 1
            if fd >= 0 { var remainder = fd; while remainder >= 10 { digits += 1; remainder /= 10 } }
            let nameLength = cursor == 1 ? 2 : digits
            let length = (19 + nameLength + 1 + 7) & ~7
            if length > count - written {
                if written == 0 { return -22 }
                break
            }
            let record = buffer.advanced(by: written)
            record.initializeMemory(as: UInt8.self, repeating: 0, count: length)
            let inode = cursor == 0 ? inodeNumber(node: node) : (cursor == 1 ?
                procTaskInode(node: Int(nodes![node].parent), pid: description.procPID, owner: description.procTaskOwner) :
                procFDInode(directory: node, pid: description.procPID, fd: Int32(fd)))
            record.storeBytes(of: inode, as: UInt64.self)
            record.storeBytes(of: Int64(cursor + 1), toByteOffset: 8, as: Int64.self)
            record.storeBytes(of: UInt16(length), toByteOffset: 16, as: UInt16.self)
            record.storeBytes(of: UInt8(cursor < 2 ? 4 : 10), toByteOffset: 18, as: UInt8.self)
            if cursor < 2 {
                record.storeBytes(of: UInt8(46), toByteOffset: 19, as: UInt8.self)
                if cursor == 1 { record.storeBytes(of: UInt8(46), toByteOffset: 20, as: UInt8.self) }
            } else {
                var remaining = fd
                for i in 0..<digits {
                    record.storeBytes(of: UInt8(remaining % 10) + 48, toByteOffset: 19 + digits - i - 1, as: UInt8.self)
                    remaining /= 10
                }
            }
            written += length; cursor += 1
        }
        descriptions![open].offset = Int64(cursor)
        return Int64(written)
    }

    static func procFDReadlink(_ context: UnsafeMutablePointer<VFSContext>, pid: Int32, fd: Int32,
                               pidNamespace: Int32, buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        let target = procFDDescription(pid: pid, fd: fd, pidNamespace: pidNamespace)
        guard let open = target.0 else { return target.1 }
        if count <= 0 { return -22 }
        let node = Int(descriptions![open].node)
        var output = ProcLinkText(bytes: buffer.assumingMemoryBound(to: UInt8.self), capacity: count)
        switch nodes![node].kind {
        case NamespaceFiles.nodeKind:
            return NamespaceFiles.readlink(namespace: nodes![node].namespaceObject, kind: nodes![node].namespaceKind, buffer: buffer, count: count)
        case 4 where nodes![node].links == 0:
            output.text("pipe:["); output.decimal(nodes![node].serial); output.text("]")
        case 7, 14: output.text("socket:["); output.decimal(nodes![node].serial); output.text("]")
        case 8: output.text("anon_inode:[eventfd]")
        case 9: output.text("anon_inode:[eventpoll]")
        case 11: output.text("anon_inode:[timerfd]")
        case 10:
            guard let (name, length) = memoryName(node: node) else { return -2 }
            output.text("/memfd:")
            for i in 0..<length { output.byte(name[i]) }
            output.text(" (deleted)")
        default:
            let result = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maximumPathBytes) { storage -> Int64 in
                let bytes = storage.baseAddress!
                let location = Mounts.description(open)
                let value = descriptions![open]
                var length = Mounts.path(location, relativeTo: context.pointee.rootLocation,
                                         buffer: bytes, capacity: maximumPathBytes, procPID: value.procPID,
                                         procTaskOwner: value.procTaskOwner, procNamespace: value.procNamespace)
                if length == -2 {
                    length = Mounts.path(location, relativeTo: VFSLocation(namespace: location.namespace, mount: 0, node: 0),
                                         buffer: bytes, capacity: maximumPathBytes, procPID: value.procPID,
                                         procTaskOwner: value.procTaskOwner, procNamespace: value.procNamespace)
                }
                if length < 0 { return length }
                for i in 0..<Int(length) { output.byte(bytes[i]) }
                return 0
            }
            if result < 0 { return result }
        }
        return Int64(min(output.length, count))
    }
}

// Shared bounded renderer for proc descriptor and executable magic links.
struct ProcLinkText {
    var bytes: UnsafeMutablePointer<UInt8>
    var capacity: Int
    var length = 0
    mutating func byte(_ value: UInt8) { if length < capacity { bytes[length] = value }; length += 1 }
    mutating func text(_ value: StaticString) { for i in 0..<value.utf8CodeUnitCount { byte(value.utf8Start[i]) } }
    mutating func decimal(_ value: UInt64) {
        var divisor: UInt64 = 1
        while value / divisor >= 10 { divisor *= 10 }
        var remaining = value
        while divisor != 0 { byte(UInt8(remaining / divisor) + 48); remaining %= divisor; divisor /= 10 }
    }
}
