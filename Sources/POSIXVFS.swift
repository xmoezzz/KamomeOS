// A bounded, hierarchical in-memory POSIX filesystem. All pointers accepted by
// this file are KERNEL pointers: syscall code must validate/copy user memory.
// Namespace links, inode lifetime, open descriptions, and fd slots are distinct.
// Dup/fork share open-description offsets; unlink does not invalidate open files.
// All operations are atomic against single-core preemption and NEVER block.
// A blocking pipe/tty operation returns -EAGAIN for the process layer to retry.

struct VFSDescriptor {
    var description: Int32 = -1
    var flags: UInt32 = 0
}

struct VFSDescriptorTable {
    var references: UInt32 = 1
}

struct VFSContext {
    var cwd: Int32
    var creationMask: UInt32
    var descriptors: UnsafeMutablePointer<VFSDescriptor>
    var descriptorTable: UnsafeMutablePointer<VFSDescriptorTable>? = nil
    var references: UInt32 = 1
    var nextContext: UnsafeMutablePointer<VFSContext>? = nil
    var cwdProcPID: Int32 = 0
    var cwdProcNamespace: Int32 = 0
    var cwdProcTaskOwner: Int32 = 0
    var rootProcPID: Int32 = 0
    var rootProcNamespace: Int32 = 0
    var rootProcTaskOwner: Int32 = 0
    var mountNamespace: Int32 = 0
    var rootLocation = VFSLocation()
    var cwdNamespace: Int32 = 0
    var cwdMount: Int32 = 0
}

struct VFSNode {
    var kind: UInt32 = 0 // 0 free, 1 regular, 2 directory, 3 tty, 4 pipe, 5 null, 6 zero, 7 UNIX socket, 8 eventfd, 9 epoll, 10 memfd, 11 timerfd
    var mode: UInt32 = 0
    var uid: UInt32 = 0
    var gid: UInt32 = 0
    var rdev: UInt64 = 0
    var filesystem: Int32 = 0
    var serial: UInt64 = 0
    var links: UInt32 = 0
    var references: UInt32 = 0 // OFDs, cwd handles, and live child directories
    var executions: UInt32 = 0 // pinned ordinary executable images deny writes
    var parent: Int32 = 0
    var size: Int = 0
    var capacity: Int = 0
    // Page-rounded fallocate commitment, including KEEP_SIZE bytes past EOF.
    // Cached spare heap capacity is separate and does not consume tmpfs quota.
    var preallocatedLength: Int = 0
    var data: UnsafeMutablePointer<UInt8>? = nil
    // Permanent read-only boot archives are mapped by the kernel, not allocated
    // by Heap. Their owner outlives every inode and mapping in this boot.
    var borrowedData = false
    var accessed: UInt64 = 0
    var modified: UInt64 = 0
    var changed: UInt64 = 0
    var pipeHead: Int = 0
    var pipeCount: Int = 0
    var readers: Int = 0
    var writers: Int = 0
    var pipeReadEpoch: UInt64 = 0
    var pipeWriteEpoch: UInt64 = 0
    var readOnly = false
    var procCode: UInt32 = 0
    var namespaceKind: UInt64 = 0
    var namespaceObject: Int32 = 0
}

struct VFSName {
    var node: Int32 = -1
    var parent: Int32 = 0
    var length: Int = 0
    var nextInBucket: Int32 = -1
}

struct VFSOpenDescription {
    var references: UInt32 = 0
    var inflight: UInt32 = 0 // SCM_RIGHTS / a listener's pending accept queue
    var generation: UInt64 = 0 // protects weak epoll interests from slot reuse
    var marked = false // AF_UNIX inflight cycle collection, with IRQs masked
    var node: Int32 = -1
    var flags: UInt32 = 0
    var offset: Int64 = 0
    var deviceClock: Int32 = 0 // evdev timestamp clock, shared by dup/fork.
    var fileLock: UInt8 = 0 // flock: 0 unlocked, 1 shared, 2 exclusive; dup/fork share it.
    var fifoWaiting = false
    var pipeHadPeer = false
    var pipePeerEpoch: UInt64 = 0
    var procPID: Int32 = 0
    var procNamespace: Int32 = 0
    var procFD: Int32 = -1
    var procTaskOwner: Int32 = 0
    var mountNamespace: Int32 = -1
    var mount: Int32 = -1
}

struct VFSLookup {
    var node = -1
    var parent = -1
    var entry = -1
    var lastStart = 0
    var lastLength = 0
    // A recursive symlink walk may finish in a temporary expanded pathname.
    // Keep the final component by value for callers that create/rename entries.
    var finalName = (UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                     UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                     UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                     UInt64(0), UInt64(0), UInt64(0), UInt64(0))
    var trailingSlash = false
    var error: Int64 = 0
    var procPID: Int32 = 0
    var procNamespace: Int32 = 0
    var procFD: Int32 = -1
    var procTaskOwner: Int32 = 0
    var location = VFSLocation()
    var parentLocation = VFSLocation()

    func withFinalName<T>(_ body: (UnsafePointer<UInt8>) -> T) -> T {
        withUnsafeBytes(of: finalName) { body($0.baseAddress!.assumingMemoryBound(to: UInt8.self)) }
    }
}

enum POSIXVFS {
    private(set) static var maximumDescriptors = 64
    private(set) static var maximumNodes = 512
    private(set) static var maximumOpenDescriptions = 256
    static let maximumPathBytes = 256
    static let maximumNameBytes = 127
    static let maximumFileBytes = 128 * 1024 * 1024
    // Large upstream DSOs remain immutable in the boot archive. They never
    // consume a contiguous heap allocation or enlarge writable RAM-file limits.
    static let maximumBorrowedFileBytes = 256 * 1024 * 1024
    static let maximumMemoryFileBytes = 16 * 1024 * 1024
    static let pipeCapacity = 4096
    static let atCurrentDirectory: Int32 = -100

    static let readWriteMask: UInt32 = 3
    private static let createFlag: UInt32 = 0x40
    private static let exclusiveFlag: UInt32 = 0x80
    private static let truncateFlag: UInt32 = 0x200
    private static let appendFlag: UInt32 = 0x400
    static let nonblockFlag: UInt32 = 0x800
    // Linux AArch64 overrides these asm-generic open bits. Keep them aligned
    // with musl arch/aarch64/bits/fcntl.h, not the host compiler's constants.
    private static let directoryFlag: UInt32 = 0x4000
    private static let nofollowFlag: UInt32 = 0x8000
    private static let directFlag: UInt32 = 0x10000
    private static let largefileFlag: UInt32 = 0x20000
    private static let asynchronousFlag: UInt32 = 0x2000
    static let closeExecFlag: UInt32 = 0x80000
    static let pathFlag: UInt32 = 0x200000
    // O_LARGEFILE is accepted as an inert status bit for the 64-bit ABI.
    private static let supportedOpenFlags: UInt32 = 3 | 0x40 | 0x80 | 0x100 | 0x200 | 0x400 | 0x800 | 0x1000 | directoryFlag | nofollowFlag | largefileFlag | 0x100000 | pathFlag

    static var nodes: UnsafeMutablePointer<VFSNode>? = nil
    static var entries: UnsafeMutablePointer<VFSName>? = nil
    private static var names: UnsafeMutablePointer<UInt8>? = nil
    private static var nameBuckets: UnsafeMutablePointer<Int32>? = nil
    static var descriptions: UnsafeMutablePointer<VFSOpenDescription>? = nil
    static var contextHead: UnsafeMutablePointer<VFSContext>? = nil
    private static var nextSerial: UInt64 = 1
    private static var nextDescriptionGeneration: UInt64 = 1
    private static var terminalNode = -1

    static func configureNodeCapacity(_ count: Int) -> Bool {
        guard nodes == nil, count >= 512, count <= 8192 else { return false }
        maximumNodes = count
        return true
    }

    // Capacities are fixed before any OFD or descriptor table is allocated;
    // every table's clone, close and destruction paths use this same profile.
    static func configureDescriptorCapacity(desktop: Bool) -> Bool {
        guard nodes == nil, descriptions == nil, contextHead == nil else { return false }
        maximumDescriptors = desktop ? 256 : 64
        maximumOpenDescriptions = desktop ? 1024 : 256
        return true
    }

    static func initialize() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if nodes != nil { return true }
        guard TTY.initialize() else { return false }
        guard Namespaces.initialize() else { return false }
        let inodeBytes = MemoryLayout<VFSNode>.stride * maximumNodes
        let entryBytes = MemoryLayout<VFSName>.stride * maximumNodes
        let openBytes = MemoryLayout<VFSOpenDescription>.stride * maximumOpenDescriptions
        let nameBytes = (maximumNameBytes + 1) * maximumNodes
        let bucketOffset = inodeBytes + entryBytes + openBytes + nameBytes
        let bucketBytes = MemoryLayout<Int32>.stride * maximumNodes
        guard let allocation = Heap.allocate(byteCount: bucketOffset + bucketBytes) else { return false }
        let inodeTable = allocation.bindMemory(to: VFSNode.self, capacity: maximumNodes)
        let entryTable = allocation.advanced(by: inodeBytes).bindMemory(to: VFSName.self, capacity: maximumNodes)
        let openTable = allocation.advanced(by: inodeBytes + entryBytes).bindMemory(to: VFSOpenDescription.self, capacity: maximumOpenDescriptions)
        let nameTable = allocation.advanced(by: inodeBytes + entryBytes + openBytes).bindMemory(to: UInt8.self, capacity: nameBytes)
        let buckets = allocation.advanced(by: bucketOffset).bindMemory(to: Int32.self, capacity: maximumNodes)
        for i in 0..<maximumNodes {
            inodeTable.advanced(by: i).initialize(to: VFSNode())
            entryTable.advanced(by: i).initialize(to: VFSName())
        }
        for i in 0..<maximumOpenDescriptions { openTable.advanced(by: i).initialize(to: VFSOpenDescription()) }
        nameTable.initialize(repeating: 0, count: nameBytes)
        buckets.initialize(repeating: -1, count: maximumNodes)
        nodes = inodeTable
        entries = entryTable
        descriptions = openTable
        names = nameTable
        nameBuckets = buckets
        let now = Clock.realtimeMilliseconds()
        inodeTable[0] = VFSNode(kind: 2, mode: 0o40755, serial: nextSerial, links: 2, references: 1,
                               accessed: now, modified: now, changed: now)
        nextSerial += 1
        let bin: StaticString = "bin"
        let temporary: StaticString = "tmp"
        let devices: StaticString = "dev"
        let terminal: StaticString = "tty"
        if createNode(parent: 0, path: bin.utf8Start, start: 0, count: bin.utf8CodeUnitCount, kind: 2, permissions: 0o755) < 0 { return false }
        if createNode(parent: 0, path: temporary.utf8Start, start: 0, count: temporary.utf8CodeUnitCount, kind: 2, permissions: 0o1777) < 0 { return false }
        let dev = createNode(parent: 0, path: devices.utf8Start, start: 0, count: devices.utf8CodeUnitCount, kind: 2, permissions: 0o755)
        if dev < 0 { return false }
        let tty = createNode(parent: Int(dev), path: terminal.utf8Start, start: 0, count: terminal.utf8CodeUnitCount, kind: 3, permissions: 0o666)
        if tty < 0 { return false }
        terminalNode = Int(tty)
        // A future process must still obtain a UART even if /dev/tty is unlinked.
        inodeTable[Int(tty)].references += 1
        let console: StaticString = "console"
        guard allocateName(parent: Int(dev), node: Int(tty), path: console.utf8Start,
                           start: 0, count: console.utf8CodeUnitCount) != nil else { return false }
        inodeTable[Int(tty)].links += 1
        let null: StaticString = "null"
        let zero: StaticString = "zero"
        if createNode(parent: Int(dev), path: null.utf8Start, start: 0, count: null.utf8CodeUnitCount,
                      kind: 5, permissions: 0o666) < 0 { return false }
        if createNode(parent: Int(dev), path: zero.utf8Start, start: 0, count: zero.utf8CodeUnitCount,
                      kind: 6, permissions: 0o666) < 0 { return false }
        return Mounts.initialize()
    }

    static func namePointer(_ index: Int) -> UnsafeMutablePointer<UInt8> {
        names!.advanced(by: index * (maximumNameBytes + 1))
    }

    private static func equalName(_ index: Int, _ path: UnsafePointer<UInt8>, start: Int, count: Int) -> Bool {
        guard entries![index].length == count else { return false }
        let name = namePointer(index)
        for i in 0..<count where name[i] != path[start + i] { return false }
        return true
    }

    private static func lookupEntry(parent: Int, path: UnsafePointer<UInt8>, start: Int, count: Int) -> Int? {
        guard let entries, let nameBuckets else { return nil }
        let bucket = nameBucket(parent: parent, bytes: path.advanced(by: start), count: count)
        var index = nameBuckets[bucket]
        while index >= 0 {
            let i = Int(index)
            if entries[i].parent == Int32(parent), equalName(i, path, start: start, count: count) { return i }
            index = entries[i].nextInBucket
        }
        return nil
    }

    private static func nameBucket(parent: Int, bytes: UnsafePointer<UInt8>, count: Int) -> Int {
        var hash = UInt64(0xcbf29ce484222325) ^ UInt64(parent)
        for i in 0..<count { hash = (hash ^ UInt64(bytes[i])) &* 0x100000001b3 }
        return Int(hash % UInt64(maximumNodes))
    }

    private static func indexName(_ index: Int) {
        let entries = entries!
        let bucket = nameBucket(parent: Int(entries[index].parent), bytes: namePointer(index), count: entries[index].length)
        // Keep slot order for lookups and leave the getdents64 cursor unchanged.
        var previous = -1
        var current = Int(nameBuckets![bucket])
        while current >= 0 && current < index {
            previous = current
            current = Int(entries[current].nextInBucket)
        }
        entries[index].nextInBucket = Int32(current)
        if previous >= 0 { entries[previous].nextInBucket = Int32(index) }
        else { nameBuckets![bucket] = Int32(index) }
    }

    private static func unindexName(_ index: Int) {
        let entries = entries!
        let bucket = nameBucket(parent: Int(entries[index].parent), bytes: namePointer(index), count: entries[index].length)
        var previous = -1
        var current = Int(nameBuckets![bucket])
        while current >= 0 && current < index {
            previous = current
            current = Int(entries[current].nextInBucket)
        }
        guard current == index else { panic("VFS name missing from its index") }
        let next = entries[index].nextInBucket
        if previous >= 0 { entries[previous].nextInBucket = next }
        else { nameBuckets![bucket] = next }
    }

    static func clearName(_ index: Int) {
        unindexName(index)
        entries![index] = VFSName()
        namePointer(index)[0] = 0
    }

    static func openIndex(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32) -> Int? {
        guard fd >= 0, fd < Int32(maximumDescriptors), let descriptions else { return nil }
        let index = Int(context.pointee.descriptors[Int(fd)].description)
        guard index >= 0, index < maximumOpenDescriptions, descriptions[index].references > 0 else { return nil }
        return index
    }

    static func resolve(_ context: UnsafeMutablePointer<VFSContext>?, dirfd: Int32,
                        path: UnsafePointer<UInt8>, length: Int, followFinalLink: Bool = true,
                        relativeTo: VFSLocation? = nil, procPID: Int32 = 0,
                        procNamespace: Int32 = 0, procTaskOwner: Int32 = 0, linkDepth: Int = 0) -> VFSLookup {
        var result = VFSLookup()
        var traversedLinks = linkDepth
        guard let nodes else { result.error = -5; return result }
        if length <= 0 { result.error = -2; return result }
        if length > maximumPathBytes { result.error = -36; return result }
        for i in 0..<length where path[i] == 0 { result.error = -22; return result }
        let root = Mounts.root(context)
        var location = root
        result.procPID = context?.pointee.rootProcPID ?? 0
        result.procNamespace = context?.pointee.rootProcNamespace ?? 0
        result.procTaskOwner = context?.pointee.rootProcTaskOwner ?? 0
        if path[0] != 47 {
            if let relativeTo {
                location = relativeTo; result.procPID = procPID; result.procNamespace = procNamespace
                result.procTaskOwner = procTaskOwner
            } else if let context {
                if dirfd == atCurrentDirectory {
                    location = Mounts.cwd(context); result.procPID = context.pointee.cwdProcPID
                    result.procNamespace = context.pointee.cwdProcNamespace
                    result.procTaskOwner = context.pointee.cwdProcTaskOwner
                }
                else {
                    guard let index = openIndex(context, fd: dirfd) else { result.error = -9; return result }
                    location = Mounts.description(index)
                    result.procPID = descriptions![index].procPID
                    result.procNamespace = descriptions![index].procNamespace
                    result.procTaskOwner = descriptions![index].procTaskOwner
                }
            } else if dirfd != atCurrentDirectory { result.error = -9; return result }
        }
        location = Mounts.follow(location)
        var current = Int(location.node)
        if current < 0 || current >= maximumNodes || nodes[current].kind != 2 { result.error = -20; return result }
        result.error = procTaskCheck(pid: result.procPID, owner: result.procTaskOwner, pidNamespace: result.procNamespace)
        if result.error < 0 { return result }
        result.trailingSlash = path[length - 1] == 47
        var offset = 0
        while offset < length {
            while offset < length && path[offset] == 47 { offset += 1 }
            if offset == length { break }
            if nodes[current].kind != 2 { result.error = -20; return result }
            let permission = permissionCheck(node: current, requested: 1)
            if permission < 0 { result.error = permission; return result }
            let start = offset
            while offset < length && path[offset] != 47 { offset += 1 }
            let count = offset - start
            if count > maximumNameBytes { result.error = -36; return result }
            var rest = offset
            while rest < length && path[rest] == 47 { rest += 1 }
            let final = rest == length
            result.parent = current
            result.parentLocation = location
            result.lastStart = start
            result.lastLength = count
            withUnsafeMutableBytes(of: &result.finalName) { name in
                for i in 0..<count { name[i] = path[start + i] }
                name[count] = 0
            }
            result.entry = -1
            result.procFD = -1
            if count == 1 && path[start] == 46 {
                result.node = current
            } else if count == 2 && path[start] == 46 && path[start + 1] == 46 {
                let previous = current
                location = Mounts.parent(location, boundary: root)
                location = Mounts.follow(location)
                current = Int(location.node)
                if current != previous {
                    if nodes[previous].procCode == procTaskMemberCode && nodes[current].procCode == procTaskDirectoryCode {
                        result.procPID = result.procTaskOwner
                    } else if nodes[previous].procCode == procTaskDirectoryCode {
                        result.procPID = result.procTaskOwner; result.procTaskOwner = 0
                    }
                    if nodes[current].procCode == 100 { result.procPID = 0; result.procTaskOwner = 0 }
                }
                result.node = current
            } else if let special = procFDLookup(parent: current, path: path, start: start, count: count,
                                                 pid: result.procPID, pidNamespace: result.procNamespace) {
                if special.error != 0 { result.error = special.error; return result }
                if final && !followFinalLink && !result.trailingSlash {
                    current = special.node; location.node = Int32(current)
                    result.procFD = special.fd
                } else {
                    var targetPID = result.procPID
                    var targetFD = special.fd
                    var targetNamespace = result.procNamespace
                    while true {
                        if traversedLinks >= 40 { result.error = -40; return result }; traversedLinks += 1
                        let target = procFDDescription(pid: targetPID, fd: targetFD, pidNamespace: targetNamespace)
                        guard let open = target.0 else { result.error = target.1; return result }
                        let value = descriptions![open]
                        current = Int(value.node); location = Mounts.description(open)
                        result.procPID = value.procPID; result.procNamespace = value.procNamespace
                        result.procTaskOwner = value.procTaskOwner
                        if nodes[current].procCode != 16 { break }
                        targetPID = value.procPID; targetFD = value.procFD; targetNamespace = value.procNamespace
                    }
                    result.parentLocation = Mounts.parent(location, boundary: root)
                    result.parent = Int(result.parentLocation.node)
                }
                result.node = current
            } else if let special = procTaskLookup(parent: current, path: path, start: start, count: count,
                                                   owner: result.procTaskOwner, pidNamespace: result.procNamespace) {
                if special.0 < 0 { result.error = -2; return result }
                current = special.0; location.node = Int32(current)
                result.procPID = special.1; result.node = current
            } else if let special = procLookup(parent: current, path: path, start: start, count: count,
                                               pidNamespace: Mounts.procPIDNamespace(location) ?? result.procNamespace) {
                if special.0 < 0 { result.error = -2; return result }
                current = special.0
                location.node = Int32(current)
                result.procPID = special.1
                result.procNamespace = Mounts.procPIDNamespace(location) ?? result.procNamespace
                result.procTaskOwner = 0
                result.node = current
            } else if let entry = lookupEntry(parent: current, path: path, start: start, count: count) {
                current = Int(entries![entry].node)
                location.node = Int32(current)
                location = Mounts.follow(location)
                current = Int(location.node)
                result.node = current
                result.entry = entry
                if nodes[current].procCode == procTaskDirectoryCode { result.procTaskOwner = result.procPID }
            } else {
                result.node = -1
                result.location = location
                if !final { result.error = -2 }
                return result
            }
            if nodes[current].procCode == 8 && (!final || followFinalLink || result.trailingSlash) {
                if traversedLinks >= 40 { result.error = -40; return result }; traversedLinks += 1
                let target = procExecutableLocation(pid: result.procPID, pidNamespace: result.procNamespace)
                guard let executable = target.0 else { result.error = target.1; return result }
                location = executable; current = Int(executable.node); result.node = current
                result.parentLocation = Mounts.parent(location, boundary: root)
                result.parent = Int(result.parentLocation.node)
                result.procPID = 0; result.procNamespace = 0; result.procFD = -1
                result.procTaskOwner = 0
            }
            if nodes[current].kind == 15 && (!final || followFinalLink || result.trailingSlash) {
                if traversedLinks >= 40 { result.error = -40; return result }
                guard let (target, targetLength) = symbolicLinkTarget(node: current), targetLength > 0 else {
                    result.error = -2; return result
                }
                let remaining = length - offset
                if targetLength + remaining > maximumPathBytes { result.error = -36; return result }
                return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maximumPathBytes) { storage in
                    let combined = storage.baseAddress!
                    for i in 0..<targetLength { combined[i] = target[i] }
                    for i in 0..<remaining { combined[targetLength + i] = path[offset + i] }
                    return resolve(context, dirfd: atCurrentDirectory, path: UnsafePointer(combined),
                        length: targetLength + remaining, followFinalLink: followFinalLink,
                        relativeTo: result.parentLocation, procPID: result.procPID,
                        procNamespace: result.procNamespace, procTaskOwner: result.procTaskOwner,
                        linkDepth: traversedLinks + 1)
                }
            }
        }
        if result.node < 0 { result.node = current }
        result.location = location
        result.error = procTaskCheck(pid: result.procPID, owner: result.procTaskOwner, pidNamespace: result.procNamespace)
        if result.error < 0 { return result }
        if result.trailingSlash && nodes[result.node].kind != 2 { result.error = -20 }
        return result
    }

    static func allocateNode(kind: UInt32, mode: UInt32, parent: Int) -> Int? {
        guard let nodes else { return nil }
        if !Mounts.canAllocateNode(parent: parent) { return nil }
        for i in 1..<maximumNodes where nodes[i].kind == 0 {
            let now = Clock.realtimeMilliseconds()
            let credentials = callerCredentials()
            nodes[i] = VFSNode(kind: kind, mode: mode, uid: credentials.filesystemUID,
                               gid: credentials.filesystemGID, filesystem: nodes[parent].filesystem, serial: nextSerial,
                               links: kind == 2 ? 2 : 1, parent: Int32(parent),
                               accessed: now, modified: now, changed: now)
            nextSerial += 1
            if kind == 3 { nodes[i].rdev = DeviceNumbers.encode(major: 5, minor: 0) }
            else if kind == 5 { nodes[i].rdev = DeviceNumbers.encode(major: 1, minor: 3) }
            else if kind == 6 { nodes[i].rdev = DeviceNumbers.encode(major: 1, minor: 5) }
            if kind == 2 { nodes[parent].references += 1 }
            return i
        }
        return nil
    }

    static func allocateName(parent: Int, node: Int, path: UnsafePointer<UInt8>, start: Int, count: Int) -> Int? {
        guard let entries else { return nil }
        for i in 0..<maximumNodes where entries[i].node < 0 {
            let destination = namePointer(i)
            for b in 0..<count { destination[b] = path[start + b] }
            destination[count] = 0
            entries[i] = VFSName(node: Int32(node), parent: Int32(parent), length: count)
            indexName(i)
            return i
        }
        return nil
    }

    static func freeNodeIfUnreferenced(_ index: Int) {
        guard index != 0, let nodes, nodes[index].links == 0, nodes[index].references == 0 else { return }
        let parent = Int(nodes[index].parent)
        let wasDirectory = nodes[index].kind == 2
        if nodes[index].kind == 10 { destroyMemoryFile(node: index) }
        if nodes[index].kind == NamespaceFiles.nodeKind { releaseNamespaceNode(node: index) }
        if nodes[index].kind == MessageQueues.nodeKind { MessageQueues.destroy(node: index) }
        if DevPTS.isEndpoint(index) { DevPTS.destroyNode(index) }
        if let memory = nodes[index].data, !nodes[index].borrowedData { Heap.deallocate(UnsafeMutableRawPointer(memory)) }
        nodes[index] = VFSNode()
        if wasDirectory && parent >= 0 {
            nodes[parent].references -= 1
            freeNodeIfUnreferenced(parent)
        }
    }

    static func createNode(parent: Int, path: UnsafePointer<UInt8>, start: Int, count: Int,
                                   kind: UInt32, permissions: UInt32) -> Int64 {
        guard let nodes, parent >= 0, nodes[parent].kind == 2, nodes[parent].links > 0 else { return -2 }
        if MessageQueues.isDirectory(parent) && kind != MessageQueues.nodeKind { return -1 }
        if DevPTS.isDirectory(parent) { return -1 }
        let type: UInt32 = kind == 2 ? 0o40000 : ((kind == 3 || kind == 5 || kind == 6) ? 0o20000 : 0o100000)
        guard let index = allocateNode(kind: kind, mode: type | (permissions & 0o7777), parent: parent) else { return -28 }
        if nodes[parent].mode & 0o2000 != 0 {
            nodes[index].gid = nodes[parent].gid
            if kind == 2 { nodes[index].mode |= 0o2000 }
        }
        guard allocateName(parent: parent, node: index, path: path, start: start, count: count) != nil else {
            nodes[index].links = 0
            freeNodeIfUnreferenced(index)
            return -28
        }
        if kind == 2 { nodes[parent].links += 1 }
        nodes[parent].modified = Clock.realtimeMilliseconds()
        nodes[parent].changed = nodes[parent].modified
        return Int64(index)
    }

    static func allocateDescription(node: Int, flags: UInt32, location: VFSLocation? = nil) -> Int? {
        guard let descriptions, let nodes else { return nil }
        for i in 0..<maximumOpenDescriptions where descriptions[i].references == 0 {
            descriptions[i] = VFSOpenDescription(references: 1, generation: nextDescriptionGeneration, node: Int32(node), flags: flags, offset: 0)
            if let location {
                descriptions[i].mountNamespace = location.namespace
                descriptions[i].mount = location.mount
                Mounts.retainPath(location)
            }
            nextDescriptionGeneration &+= 1
            nodes[node].references += 1
            if nodes[node].kind == 4 { pipeDescriptionOpened(i) }
            if DevPTS.isEndpoint(node) { DevPTS.descriptionOpened(i) }
            GraphicsDevices.opened(i)
            return i
        }
        return nil
    }

    static func releaseDescription(_ index: Int) {
        let descriptions = descriptions!
        let nodes = nodes!
        descriptions[index].references -= 1
        if descriptions[index].references != 0 { return }
        let node = Int(descriptions[index].node)
        let path = descriptions[index].mount >= 0 ? Mounts.description(index) : nil
        if nodes[node].kind == 4 { pipeDescriptionClosed(index) }
        if nodes[node].kind == 7 && descriptions[index].flags & pathFlag == 0 { socketLastClose(node: node) }
        if nodes[node].kind == RouteNetlink.kind && descriptions[index].flags & pathFlag == 0 { RouteNetlink.lastClose(node) }
        if DevPTS.isEndpoint(node) { DevPTS.descriptionClosed(index) }
        GraphicsDevices.closed(index)
        descriptions[index] = VFSOpenDescription()
        nodes[node].references -= 1
        if let path { Mounts.releasePath(path) }
        freeNodeIfUnreferenced(node)
    }

    static func freeDescriptor(_ context: UnsafeMutablePointer<VFSContext>, minimum: Int = 0) -> Int? {
        if minimum < 0 || minimum >= maximumDescriptors { return nil }
        for i in minimum..<maximumDescriptors where context.pointee.descriptors[i].description < 0 { return i }
        return nil
    }

    private static func emptyContext(cwd: Int32, mask: UInt32, source: UnsafeMutablePointer<VFSContext>? = nil,
                                     shareDescriptors: Bool = false) -> UnsafeMutablePointer<VFSContext>? {
        guard let memory = Heap.allocate(byteCount: MemoryLayout<VFSContext>.stride) else { return nil }
        let table: UnsafeMutablePointer<VFSDescriptorTable>
        let slots: UnsafeMutablePointer<VFSDescriptor>
        if shareDescriptors, let source, let owner = source.pointee.descriptorTable {
            table = owner; slots = source.pointee.descriptors; table.pointee.references += 1
        } else {
            let header = MemoryLayout<VFSDescriptorTable>.stride
            guard let storage = Heap.allocate(byteCount: header + maximumDescriptors * MemoryLayout<VFSDescriptor>.stride) else {
                Heap.deallocate(memory); return nil
            }
            table = storage.bindMemory(to: VFSDescriptorTable.self, capacity: 1)
            table.initialize(to: VFSDescriptorTable())
            slots = storage.advanced(by: header).bindMemory(to: VFSDescriptor.self, capacity: maximumDescriptors)
            for i in 0..<maximumDescriptors { slots.advanced(by: i).initialize(to: VFSDescriptor()) }
        }
        let context = memory.bindMemory(to: VFSContext.self, capacity: 1)
        context.initialize(to: VFSContext(cwd: cwd, creationMask: mask, descriptors: slots, descriptorTable: table))
        if let source {
            context.pointee.mountNamespace = source.pointee.mountNamespace
            context.pointee.rootLocation = source.pointee.rootLocation
            context.pointee.cwdNamespace = source.pointee.cwdNamespace
            context.pointee.cwdMount = source.pointee.cwdMount
            context.pointee.rootProcPID = source.pointee.rootProcPID
            context.pointee.rootProcNamespace = source.pointee.rootProcNamespace
            context.pointee.rootProcTaskOwner = source.pointee.rootProcTaskOwner
            context.pointee.cwdProcNamespace = source.pointee.cwdProcNamespace
            context.pointee.cwdProcTaskOwner = source.pointee.cwdProcTaskOwner
        } else {
            let root = Mounts.root(nil)
            context.pointee.mountNamespace = root.namespace
            context.pointee.rootLocation = root
            context.pointee.cwd = root.node
            context.pointee.cwdNamespace = root.namespace
            context.pointee.cwdMount = root.mount
        }
        Mounts.retainNamespace(context.pointee.mountNamespace)
        Mounts.retainPath(context.pointee.rootLocation)
        Mounts.retainPath(Mounts.cwd(context))
        nodes![Int(context.pointee.rootLocation.node)].references += 1
        nodes![Int(context.pointee.cwd)].references += 1
        context.pointee.nextContext = contextHead
        contextHead = context
        return context
    }

    static func createContext() -> UnsafeMutablePointer<VFSContext>? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard nodes != nil, terminalNode >= 0, let context = emptyContext(cwd: 0, mask: 0o022) else { return nil }
        for fd in 0..<3 {
            guard let open = allocateDescription(node: terminalNode, flags: fd == 0 ? 0 : 1) else {
                destroyContext(context)
                return nil
            }
            context.pointee.descriptors[fd].description = Int32(open)
        }
        return context
    }

    static func cloneContext(_ source: UnsafeMutablePointer<VFSContext>, shareDescriptors: Bool = false) -> UnsafeMutablePointer<VFSContext>? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let context = emptyContext(cwd: source.pointee.cwd, mask: source.pointee.creationMask,
                                         source: source, shareDescriptors: shareDescriptors) else { return nil }
        context.pointee.cwdProcPID = source.pointee.cwdProcPID
        if !shareDescriptors {
            for fd in 0..<maximumDescriptors {
                let slot = source.pointee.descriptors[fd]
                context.pointee.descriptors[fd] = slot
                if slot.description >= 0 { descriptions![Int(slot.description)].references += 1 }
            }
        }
        return context
    }

    static func retainContext(_ context: UnsafeMutablePointer<VFSContext>) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        context.pointee.references += 1
    }

    static func destroyContext(_ context: UnsafeMutablePointer<VFSContext>) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        context.pointee.references -= 1
        if context.pointee.references != 0 { return }
        if contextHead == context { contextHead = context.pointee.nextContext }
        else {
            var previous = contextHead
            while let current = previous {
                if current.pointee.nextContext == context { current.pointee.nextContext = context.pointee.nextContext; break }
                previous = current.pointee.nextContext
            }
        }
        if let table = context.pointee.descriptorTable {
            if table.pointee.references == 1 {
                for fd in 0..<maximumDescriptors where context.pointee.descriptors[fd].description >= 0 { _ = close(context, fd: Int32(fd)) }
            }
            table.pointee.references -= 1
            if table.pointee.references == 0 {
                context.pointee.descriptors.deinitialize(count: maximumDescriptors)
                table.deinitialize(count: 1)
                Heap.deallocate(UnsafeMutableRawPointer(table))
            }
        }
        let cwd = Int(context.pointee.cwd)
        let root = context.pointee.rootLocation
        let oldCwd = Mounts.cwd(context)
        nodes![cwd].references -= 1
        nodes![Int(root.node)].references -= 1
        Mounts.releasePath(root)
        Mounts.releasePath(oldCwd)
        Mounts.releaseNamespace(context.pointee.mountNamespace)
        freeNodeIfUnreferenced(cwd)
        freeNodeIfUnreferenced(Int(root.node))
        context.deinitialize(count: 1)
        Heap.deallocate(UnsafeMutableRawPointer(context))
    }

    static func closeOnExec(_ context: UnsafeMutablePointer<VFSContext>, lockOwner: Int32? = nil) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        for fd in 0..<maximumDescriptors where context.pointee.descriptors[fd].flags & 1 != 0 {
            _ = close(context, fd: Int32(fd), lockOwner: lockOwner)
        }
    }

    static func close(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, lockOwner: Int32? = nil) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag == 0 {
            let node = Int(descriptions![open].node)
            if let lockOwner { RecordLocks.release(owner: lockOwner, node: node) }
            MessageQueues.closed(node: node, ownerPID: ProcessManager.currentProcess()?.pointee.tgid ?? 0)
        }
        context.pointee.descriptors[Int(fd)] = VFSDescriptor()
        releaseDescription(open)
        collectInflightSockets()
        refreshEventsLocked()
        return 0
    }

    static func openAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32, path: UnsafePointer<UInt8>,
                       length: Int, flags inputFlags: UInt32, mode: UInt32,
                       pending: UnsafeMutablePointer<VFSOpenWait>? = nil) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let flags = inputFlags & pathFlag != 0 ? inputFlags & (pathFlag | directoryFlag | nofollowFlag | closeExecFlag) : inputFlags
        if flags & (directFlag | asynchronousFlag) != 0 { return -95 }
        // AArch64 __O_TMPFILE is 0x400000, combined with O_DIRECTORY.
        // libc/Rust callers use EOPNOTSUPP to select their named-file fallback.
        if flags & 0x404000 == 0x404000 && (flags & readWriteMask == 1 || flags & readWriteMask == 2) { return -95 }
        if flags & ~(supportedOpenFlags | closeExecFlag) != 0 || flags & readWriteMask == 3 { return -22 }
        if flags & truncateFlag != 0 && flags & readWriteMask == 0 { return -22 }
        guard let fd = freeDescriptor(context) else { return -24 }
        // Reserve an OFD before O_CREAT/O_TRUNC can mutate the namespace/content.
        var hasDescription = false
        for i in 0..<maximumOpenDescriptions where descriptions![i].references == 0 { hasDescription = true; break }
        if !hasDescription { return -23 }
        let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: flags & nofollowFlag == 0)
        if lookup.error != 0 { return lookup.error }
        if let result = messageQueueOpen(context, lookup: lookup, flags: flags, mode: mode) { return result }
        var node = lookup.node
        if node < 0 {
            if flags & createFlag == 0 { return -2 }
            if !Mounts.writable(lookup.parentLocation) { return -30 }
            let permission = permissionCheck(node: lookup.parent, requested: 3)
            if permission < 0 { return permission }
            if nodes![lookup.parent].readOnly || cgroupNamespaceProtected(node: lookup.parent) { return -30 }
            if lookup.trailingSlash || flags & directoryFlag != 0 { return -21 }
            let created = lookup.withFinalName { name in
                createNode(parent: lookup.parent, path: name, start: 0,
                           count: lookup.lastLength, kind: 1, permissions: mode & ~context.pointee.creationMask)
            }
            if created < 0 { return created }
            node = Int(created)
        } else if flags & (createFlag | exclusiveFlag) == (createFlag | exclusiveFlag) { return -17 }
        var location = lookup.node >= 0 ? lookup.location : lookup.parentLocation
        location.node = Int32(node)
        if let result = procNamespaceOpen(context, lookup: lookup, flags: flags) { return result }
        if flags & pathFlag != 0 {
            if flags & directoryFlag != 0 && nodes![node].kind != 2 { return -20 }
            guard let open = allocateDescription(node: node, flags: flags & ~closeExecFlag, location: location) else { return -23 }
            descriptions![open].procPID = lookup.procPID
            descriptions![open].procNamespace = lookup.procNamespace
            descriptions![open].procFD = lookup.procFD
            descriptions![open].procTaskOwner = lookup.procTaskOwner
            context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
            return Int64(fd)
        }
        if nodes![node].kind == 15 || nodes![node].procCode == 16 { return -40 }
        if nodes![node].kind == 1 && nodes![node].executions != 0 && flags & readWriteMask != 0 { return -26 }
        if (nodes![node].kind == 1 || nodes![node].kind == 12 || nodes![node].kind == 13) && flags & readWriteMask != 0 && !Mounts.writable(location) { return -30 }
        let requested: UInt32 = flags & readWriteMask == 0 ? 4 : (flags & readWriteMask == 1 ? 2 : 6)
        let permission = procControlPermission(node: node, pid: lookup.procPID, requested: requested)
            ?? permissionCheck(node: node, requested: requested)
        if permission < 0 { return permission }
        if let result = procOpen(context, node: node, flags: flags, pid: lookup.procPID,
            location: lookup.location, pidNamespace: lookup.procNamespace) { return result }
        if let result = cgroupOpen(node: node, flags: flags, tid: procCallerTID()), result < 0 { return result }
        if nodes![node].readOnly && flags & (readWriteMask | truncateFlag) != 0 { return -30 }
        let kind = nodes![node].kind
        if (kind == 3 || kind == 5 || kind == 6) && Mounts.flags(location) & Mounts.noDevice != 0 { return -13 }
        if kind == 7 || kind == 8 || kind == 9 || kind == 11 || kind == 14 { return -6 }
        if flags & directoryFlag != 0 && kind != 2 { return -20 }
        if kind == 2 && (flags & readWriteMask != 0 || flags & truncateFlag != 0) { return -21 }
        if let result = specialOpen(context, node: node, flags: flags, location: location, pending: pending) { return result }
        if flags & truncateFlag != 0 && kind == 1 {
            let result = resize(node: node, length: 0)
            if result != 0 { return result }
        }
        let statusFlags = flags & ~(createFlag | exclusiveFlag | truncateFlag | closeExecFlag | 0x100)
        guard let open = allocateDescription(node: node, flags: statusFlags, location: location) else { return -23 }
        descriptions![open].procPID = lookup.procPID
        descriptions![open].procNamespace = lookup.procNamespace
        descriptions![open].procFD = lookup.procFD
        descriptions![open].procTaskOwner = lookup.procTaskOwner
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
        return Int64(fd)
    }

    static func dup(_ context: UnsafeMutablePointer<VFSContext>, oldFD: Int32, minimum: Int32 = 0,
                    closeOnExec: Bool = false) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: oldFD) else { return -9 }
        if minimum < 0 || minimum >= Int32(maximumDescriptors) { return -22 }
        guard let fd = freeDescriptor(context, minimum: Int(minimum)) else { return -24 }
        descriptions![open].references += 1
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: closeOnExec ? 1 : 0)
        return Int64(fd)
    }

    static func dupTo(_ context: UnsafeMutablePointer<VFSContext>, oldFD: Int32, newFD: Int32,
                      flags: UInt32 = 0, allowSame: Bool = false, lockOwner: Int32? = nil) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~closeExecFlag != 0 { return -22 }
        guard let open = openIndex(context, fd: oldFD) else { return -9 }
        if newFD < 0 || newFD >= Int32(maximumDescriptors) { return -9 }
        if oldFD == newFD { return allowSame ? Int64(newFD) : -22 }
        // Increment first: the destination might refer to this same OFD.
        descriptions![open].references += 1
        if context.pointee.descriptors[Int(newFD)].description >= 0 {
            _ = close(context, fd: newFD, lockOwner: lockOwner)
        }
        context.pointee.descriptors[Int(newFD)] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
        return Int64(newFD)
    }

    static func fcntl(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, command: Int32, argument: UInt64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 && command != 0 && command != 1 && command != 2 && command != 3 && command != 1030 { return -9 }
        switch command {
        case 0, 1030:
            if argument >= UInt64(maximumDescriptors) { return -22 }
            return dup(context, oldFD: fd, minimum: Int32(argument), closeOnExec: command == 1030)
        case 1: return Int64(context.pointee.descriptors[Int(fd)].flags & 1)
        case 2:
            context.pointee.descriptors[Int(fd)].flags = UInt32(argument & 1)
            return 0
        case 3: return Int64(descriptions![open].flags)
        case 4:
            if argument & UInt64(directFlag | asynchronousFlag) != 0 { return -95 }
            let mutable = appendFlag | nonblockFlag
            descriptions![open].flags = (descriptions![open].flags & ~mutable) | (UInt32(truncatingIfNeeded: argument) & mutable)
            return 0
        case 1033, 1034:
            return memorySeals(node: Int(descriptions![open].node), command: command, argument: argument)
        default: return -38
        }
    }

    static func isNonBlocking(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return false }
        return descriptions![open].flags & nonblockFlag != 0
    }

    private static func reserve(node: Int, capacity needed: Int, allocationLength: Int? = nil) -> Int64 {
        if nodes![node].borrowedData { return -30 }
        let charged = allocationLength ?? max(needed, nodes![node].preallocatedLength)
        let quota = Mounts.checkAllocation(node: node, length: charged)
        if quota < 0 { return quota }
        let nodes = nodes!
        if needed <= nodes[node].capacity { return 0 }
        if needed > maximumFileBytes { return -27 }
        var capacity = nodes[node].capacity == 0 ? 64 : nodes[node].capacity
        while capacity < needed && needed <= 1024 * 1024 {
            capacity = capacity > maximumFileBytes / 2 ? maximumFileBytes : capacity * 2
        }
        if needed > 1024 * 1024 { capacity = (needed + 4095) & ~4095 }
        synchronizeRegularMappings(node: node)
        guard let memory = Heap.allocate(byteCount: capacity) else { return -28 }
        let bytes = memory.bindMemory(to: UInt8.self, capacity: capacity)
        bytes.initialize(repeating: 0, count: capacity)
        if let old = nodes[node].data {
            for i in 0..<nodes[node].size { bytes[i] = old[i] }
            Heap.deallocate(UnsafeMutableRawPointer(old))
        }
        nodes[node].data = bytes
        nodes[node].capacity = capacity
        return 0
    }

    static func resize(node: Int, length: Int) -> Int64 {
        let nodes = nodes!
        if nodes[node].borrowedData { return -30 }
        if nodes[node].kind == 1 && nodes[node].executions != 0 { return -26 }
        if length < 0 { return -22 }
        if length > maximumFileBytes { return -27 }
        synchronizeRegularMappings(node: node)
        let oldLength = nodes[node].size
        // Linux shmem drops preallocation beyond a same-size or shrinking
        // truncate, but growing within a prior reservation preserves its tail.
        let reservation = length <= oldLength
            ? min(nodes[node].preallocatedLength, (length + 4095) & ~4095)
            : nodes[node].preallocatedLength
        let result = reserve(node: node, capacity: length, allocationLength: max(length, reservation))
        if result != 0 { return result }
        if let bytes = nodes[node].data {
            let lower = length < nodes[node].size ? length : nodes[node].size
            let upper = length > nodes[node].size ? length : nodes[node].size
            for i in lower..<upper { bytes[i] = 0 }
        }
        nodes[node].size = length
        nodes[node].preallocatedLength = reservation
        regularMappingResized(node: node, oldLength: oldLength)
        nodes[node].modified = Clock.realtimeMilliseconds()
        nodes[node].changed = nodes[node].modified
        return 0
    }

    static func read(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                     buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { refreshEventsLocked(); arch_irq_restore(irq) }
        return readOperation(context, fd: fd, buffer: buffer, count: count, explicitOffset: nil)
    }

    static func pread(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                      buffer: UnsafeMutableRawPointer, count: Int, offset: Int64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        return readOperation(context, fd: fd, buffer: buffer, count: count, explicitOffset: offset)
    }

    private static func readOperation(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                                      buffer: UnsafeMutableRawPointer, count: Int, explicitOffset: Int64?) -> Int64 {
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        if count < 0 { return -22 }
        let descriptions = descriptions!
        let nodes = nodes!
        if descriptions[open].flags & readWriteMask == 1 { return -9 }
        let node = Int(descriptions[open].node)
        if nodes[node].kind == NamespaceFiles.nodeKind { return -22 }
        if nodes[node].kind == 2 { return -21 }
        if explicitOffset != nil && nodes[node].kind != 1 && nodes[node].kind != 5 && nodes[node].kind != 6 && nodes[node].kind != deviceKind && nodes[node].kind != 10 && nodes[node].kind != 12 && nodes[node].kind != 13 && nodes[node].kind != MessageQueues.nodeKind { return -29 }
        if let explicitOffset, explicitOffset < 0 { return -22 }
        if nodes[node].kind == RouteNetlink.kind {
            var flags: UInt32 = 0
            return RouteNetlink.receive(node, buffer: buffer, count: count, flags: 0, returnedFlags: &flags)
        }
        if nodes[node].kind == 7 {
            if count == 0 { return 0 }
            var rightsCount = 0
            var messageFlags: UInt32 = 0
            return receiveMessage(context, fd: fd, buffer: buffer, count: count, flags: 0,
                                  rights: nil, rightsCapacity: 0, rightsCount: &rightsCount, messageFlags: &messageFlags)
        }
        if nodes[node].kind == 8 { return eventRead(node: node, buffer: buffer, count: count) }
        if nodes[node].kind == 9 { return -22 }
        if nodes[node].kind == 11 { return timerRead(node: node, buffer: buffer, count: count) }
        if count == 0 { return 0 }
        let destination = buffer.assumingMemoryBound(to: UInt8.self)
        if let result = GraphicsDevices.read(open: open, buffer: buffer, count: count, offset: explicitOffset) { return result }
        if let result = readDevice(node: node, buffer: buffer, count: count, flags: descriptions[open].flags) { return result }
        if nodes[node].kind == 4 {
            if nodes[node].pipeCount == 0 { return nodes[node].writers == 0 ? 0 : -11 }
            let amount = count < nodes[node].pipeCount ? count : nodes[node].pipeCount
            for i in 0..<amount {
                destination[i] = nodes[node].data![(nodes[node].pipeHead + i) % pipeCapacity]
            }
            nodes[node].pipeHead = (nodes[node].pipeHead + amount) % pipeCapacity
            nodes[node].pipeCount -= amount
            return Int64(amount)
        }
        let offset = explicitOffset ?? descriptions[open].offset
        if offset < 0 { return -22 }
        if nodes[node].kind == MessageQueues.nodeKind {
            let result = MessageQueues.status(node: node, buffer: buffer, count: count, offset: offset)
            if result >= 0 && explicitOffset == nil { descriptions[open].offset = offset + result }
            return result
        }
        if let result = procControlRead(open: open, buffer: buffer, count: count, offset: offset) {
            if result >= 0 && explicitOffset == nil { descriptions[open].offset = offset + result }
            return result
        }
        if let result = cgroupRead(node: node, buffer: buffer, count: count, offset: offset) {
            if result >= 0 && explicitOffset == nil { descriptions[open].offset = offset + result }
            return result
        }
        if nodes[node].kind == 10 {
            let result = readMemoryFile(node: node, buffer: buffer, count: count, offset: offset)
            if result >= 0 && explicitOffset == nil { descriptions[open].offset = offset + result }
            return result
        }
        if offset >= Int64(nodes[node].size) { return 0 }
        if nodes[node].kind == 1 { synchronizeRegularMappings(node: node, offset: Int(offset), count: count) }
        let available = nodes[node].size - Int(offset)
        let amount = count < available ? count : available
        let source = nodes[node].data!
        for i in 0..<amount { destination[i] = source[Int(offset) + i] }
        if explicitOffset == nil { descriptions[open].offset = offset + Int64(amount) }
        nodes[node].accessed = Clock.realtimeMilliseconds()
        return Int64(amount)
    }

    static func write(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                      buffer: UnsafeRawPointer, count: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { refreshEventsLocked(); arch_irq_restore(irq) }
        return writeOperation(context, fd: fd, buffer: buffer, count: count, explicitOffset: nil)
    }

    static func pwrite(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                       buffer: UnsafeRawPointer, count: Int, offset: Int64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        return writeOperation(context, fd: fd, buffer: buffer, count: count, explicitOffset: offset)
    }

    private static func writeOperation(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                                       buffer: UnsafeRawPointer, count: Int, explicitOffset: Int64?) -> Int64 {
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        if count < 0 { return -22 }
        let descriptions = descriptions!
        let nodes = nodes!
        if descriptions[open].flags & readWriteMask == 0 { return -9 }
        let node = Int(descriptions[open].node)
        if nodes[node].kind == 1 && nodes[node].executions != 0 { return -26 }
        if nodes[node].kind == MessageQueues.nodeKind { return -22 }
        if nodes[node].kind == 2 { return -21 }
        if nodes[node].readOnly { return -30 }
        if (nodes[node].kind == 1 || nodes[node].kind == 12 || nodes[node].kind == 13) && !Mounts.writable(Mounts.description(open)) { return -30 }
        if explicitOffset != nil && nodes[node].kind != 1 && nodes[node].kind != 5 && nodes[node].kind != 6 && nodes[node].kind != deviceKind && nodes[node].kind != 10 && nodes[node].kind != 12 && nodes[node].kind != 13 { return -29 }
        if let explicitOffset, explicitOffset < 0 { return -22 }
        if nodes[node].procCode == 20 {
            let offset = explicitOffset ?? descriptions[open].offset
            if offset < 0 || Int64(count) > Int64.max - offset { return -27 }
            if let result = procControlWrite(open: open, buffer: buffer, count: count) {
                if result >= 0 && explicitOffset == nil { descriptions[open].offset = offset + result }
                return result
            }
        }
        if let result = cgroupWrite(node: node, buffer: buffer, count: count, callerTID: procCallerTID(),
            privileged: callerCredentials().has(LinuxCapability.systemAdmin)) {
            if result >= 0 && explicitOffset == nil { descriptions[open].offset += result }
            return result
        }
        if nodes[node].kind == RouteNetlink.kind { return RouteNetlink.send(node, buffer: buffer, count: count, flags: 0) }
        if nodes[node].kind == 7 {
            return sendMessage(context, fd: fd, buffer: buffer, count: count, flags: 0, rights: nil, rightsCount: 0)
        }
        if nodes[node].kind == 8 { return eventWrite(node: node, buffer: buffer, count: count) }
        if nodes[node].kind == 9 { return -22 }
        if nodes[node].kind == 11 { return -22 }
        if count == 0 { return 0 }
        let source = buffer.assumingMemoryBound(to: UInt8.self)
        if let result = GraphicsDevices.write(open: open, buffer: buffer, count: count, offset: explicitOffset) { return result }
        if let result = writeDevice(node: node, buffer: buffer, count: count) { return result }
        if nodes[node].kind == 4 {
            if nodes[node].readers == 0 { return -32 }
            let space = pipeCapacity - nodes[node].pipeCount
            // Writes <= PIPE_BUF are atomic: never publish a partial record.
            if space == 0 || (count <= pipeCapacity && space < count) { return -11 }
            let amount = count < space ? count : space
            let tail = (nodes[node].pipeHead + nodes[node].pipeCount) % pipeCapacity
            for i in 0..<amount { nodes[node].data![(tail + i) % pipeCapacity] = source[i] }
            nodes[node].pipeCount += amount
            return Int64(amount)
        }
        let offset: Int64
        if let explicitOffset { offset = explicitOffset }
        else { offset = descriptions[open].flags & appendFlag != 0 ? Int64(nodes[node].size) : descriptions[open].offset }
        if offset < 0 { return -22 }
        if nodes[node].kind == 10 {
            let result = writeMemoryFile(node: node, buffer: buffer, count: count, offset: offset)
            if result >= 0 && explicitOffset == nil { descriptions[open].offset = offset + result }
            return result
        }
        if offset > Int64(maximumFileBytes) || count > maximumFileBytes - Int(offset) { return -27 }
        let end = Int(offset) + count
        let oldLength = nodes[node].size
        if end > oldLength { synchronizeRegularMappings(node: node) }
        let allocation = reserve(node: node, capacity: end)
        if allocation != 0 { return allocation }
        let destination = nodes[node].data!
        if Int(offset) > nodes[node].size { for i in nodes[node].size..<Int(offset) { destination[i] = 0 } }
        for i in 0..<count { destination[Int(offset) + i] = source[i] }
        if end > nodes[node].size { nodes[node].size = end }
        if end > oldLength { regularMappingResized(node: node, oldLength: oldLength) }
        regularMappingWritten(node: node, offset: Int(offset), count: count)
        clearPrivilegesAfterWrite(node: node)
        if explicitOffset == nil { descriptions[open].offset = Int64(end) }
        nodes[node].modified = Clock.realtimeMilliseconds()
        nodes[node].changed = nodes[node].modified
        return Int64(count)
    }

    static func seek(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, offset: Int64, whence: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![open].node)
        if let result = GraphicsDevices.seek(open: open, offset: offset, whence: whence) { return result }
        if nodes![node].kind == deviceKind { return 0 }
        if nodes![node].kind == 3 || nodes![node].kind == 4 || (nodes![node].kind >= 7 && nodes![node].kind != 10 && nodes![node].kind != 12 && nodes![node].kind != 13 && nodes![node].kind != MessageQueues.nodeKind) { return -29 }
        if nodes![node].kind == 5 || nodes![node].kind == 6 { return 0 }
        let base: Int64
        switch whence {
        case 0: base = 0
        case 1: base = descriptions![open].offset
        case 2:
            if nodes![node].kind == 2 { return -22 }
            base = Int64(nodes![node].size)
        default: return -22
        }
        let result = base.addingReportingOverflow(offset)
        if result.overflow || result.partialValue < 0 { return -22 }
        descriptions![open].offset = result.partialValue
        return result.partialValue
    }

    static func mkdirAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                        path: UnsafePointer<UInt8>, length: Int, mode: UInt32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: false)
        if lookup.error != 0 { return lookup.error }
        if lookup.node >= 0 { return -17 }
        if !Mounts.writable(lookup.parentLocation) { return -30 }
        let permission = permissionCheck(node: lookup.parent, requested: 3)
        if permission < 0 { return permission }
        if let result = lookup.withFinalName({ cgroupMkdir(parent: lookup.parent, name: $0, length: lookup.lastLength, mode: mode) }) { return result }
        if nodes![lookup.parent].readOnly { return -30 }
        let result = lookup.withFinalName { name in
            createNode(parent: lookup.parent, path: name, start: 0,
                       count: lookup.lastLength, kind: 2, permissions: mode & ~context.pointee.creationMask)
        }
        return result < 0 ? result : 0
    }

    private static func isEmptyDirectory(_ node: Int) -> Bool {
        for i in 0..<maximumNodes where entries![i].node >= 0 && entries![i].parent == Int32(node) { return false }
        return true
    }

    static func removeName(_ entry: Int) {
        let node = Int(entries![entry].node)
        let parent = Int(entries![entry].parent)
        let nodes = nodes!
        clearName(entry)
        if nodes[node].kind == 2 {
            nodes[node].links = 0
            nodes[parent].links -= 1
        } else { nodes[node].links -= 1 }
        nodes[node].changed = Clock.realtimeMilliseconds()
        nodes[parent].changed = nodes[node].changed
        nodes[parent].modified = nodes[node].changed
        freeNodeIfUnreferenced(node)
    }

    static func unlinkAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                         path: UnsafePointer<UInt8>, length: Int, flags: UInt32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~UInt32(0x200) != 0 { return -22 }
        let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: false)
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        if lookup.node == 0 { return -16 }
        if lookup.entry < 0 { return -22 }
        if DevPTS.isDirectory(lookup.parent) { return -1 }
        if Mounts.isMountRoot(lookup.location) || Mounts.isMountpoint(lookup.node) { return -16 }
        if !Mounts.writable(lookup.parentLocation) { return -30 }
        let permission = permissionCheck(node: lookup.parent, requested: 3)
        if permission < 0 { return permission }
        if !stickyRemovalAllowed(parent: lookup.parent, node: lookup.node) { return -1 }
        if let result = cgroupUnlink(node: lookup.node, entry: lookup.entry, flags: flags) { return result }
        if nodes![lookup.node].readOnly || nodes![lookup.parent].readOnly { return -30 }
        let directory = nodes![lookup.node].kind == 2
        if flags & 0x200 != 0 {
            if !directory { return -20 }
            if !isEmptyDirectory(lookup.node) { return -39 }
        } else if directory { return -21 }
        removeName(lookup.entry)
        return 0
    }

    static func renameAt(_ context: UnsafeMutablePointer<VFSContext>, oldDirfd: Int32,
                         oldPath: UnsafePointer<UInt8>, oldLength: Int, newDirfd: Int32,
                         newPath: UnsafePointer<UInt8>, newLength: Int, flags: UInt32 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        // RENAME_NOREPLACE is supported; exchange/whiteout are not fabricated.
        if flags & ~UInt32(1) != 0 { return -22 }
        let source = resolve(context, dirfd: oldDirfd, path: oldPath, length: oldLength, followFinalLink: false)
        if source.error != 0 { return source.error }
        if source.node < 0 { return -2 }
        if nodes![source.node].kind == MessageQueues.nodeKind { return -1 }
        if DevPTS.isDirectory(source.parent) { return -1 }
        if source.node == 0 { return -16 }
        if source.entry < 0 { return -22 }
        let destination = resolve(context, dirfd: newDirfd, path: newPath, length: newLength, followFinalLink: false)
        if destination.error != 0 { return destination.error }
        if MessageQueues.isDirectory(destination.parent) { return -1 }
        if DevPTS.isDirectory(destination.parent) { return -1 }
        if destination.node == 0 { return -16 }
        if destination.lastLength == 0 || (destination.node >= 0 && destination.entry < 0) { return -22 }
        if nodes![source.node].readOnly || nodes![source.parent].readOnly || nodes![destination.parent].readOnly ||
           cgroupNamespaceProtected(node: source.node) || cgroupNamespaceProtected(node: destination.parent) ||
           (destination.node >= 0 && (nodes![destination.node].readOnly || cgroupNamespaceProtected(node: destination.node))) { return -30 }
        if destination.node >= 0 && flags & 1 != 0 { return -17 }
        if source.node == destination.node { return 0 }
        if Mounts.isMountRoot(source.location) || Mounts.isMountpoint(source.node)
            || (destination.node >= 0 && (Mounts.isMountRoot(destination.location) || Mounts.isMountpoint(destination.node))) { return -16 }
        if source.location.namespace != destination.parentLocation.namespace || source.location.mount != destination.parentLocation.mount { return -18 }
        if !Mounts.writable(source.parentLocation) || !Mounts.writable(destination.parentLocation) { return -30 }
        let sourcePermission = permissionCheck(node: source.parent, requested: 3)
        let destinationPermission = permissionCheck(node: destination.parent, requested: 3)
        if sourcePermission < 0 { return sourcePermission }
        if destinationPermission < 0 { return destinationPermission }
        if !stickyRemovalAllowed(parent: source.parent, node: source.node)
            || (destination.node >= 0 && !stickyRemovalAllowed(parent: destination.parent, node: destination.node)) { return -1 }
        let nodes = nodes!
        let sourceIsDirectory = nodes[source.node].kind == 2
        if destination.trailingSlash && !sourceIsDirectory { return -20 }
        if nodes[destination.parent].links == 0 { return -2 }
        if sourceIsDirectory {
            var ancestor = destination.parent
            for _ in 0..<maximumNodes {
                if ancestor == source.node { return -22 }
                if ancestor == 0 || nodes[ancestor].parent < 0 { break }
                ancestor = Int(nodes[ancestor].parent)
            }
        }
        if destination.node >= 0 {
            let destinationIsDirectory = nodes[destination.node].kind == 2
            if sourceIsDirectory && !destinationIsDirectory { return -20 }
            if !sourceIsDirectory && destinationIsDirectory { return -21 }
            if destinationIsDirectory && !isEmptyDirectory(destination.node) { return -39 }
            removeName(destination.entry)
        }
        let oldParent = Int(entries![source.entry].parent)
        let newParent = destination.parent
        unindexName(source.entry)
        let name = namePointer(source.entry)
        destination.withFinalName { value in for i in 0..<destination.lastLength { name[i] = value[i] } }
        name[destination.lastLength] = 0
        entries![source.entry].parent = Int32(newParent)
        entries![source.entry].length = destination.lastLength
        indexName(source.entry)
        if sourceIsDirectory && oldParent != newParent {
            nodes[oldParent].links -= 1
            nodes[newParent].links += 1
            nodes[newParent].references += 1
            nodes[source.node].parent = Int32(newParent)
            nodes[oldParent].references -= 1
            freeNodeIfUnreferenced(oldParent)
        }
        let now = Clock.realtimeMilliseconds()
        nodes[source.node].changed = now
        nodes[oldParent].modified = now
        nodes[oldParent].changed = now
        nodes[newParent].modified = now
        nodes[newParent].changed = now
        return 0
    }

    static func linkAt(_ context: UnsafeMutablePointer<VFSContext>, oldDirfd: Int32,
                       oldPath: UnsafePointer<UInt8>, oldLength: Int, newDirfd: Int32,
                       newPath: UnsafePointer<UInt8>, newLength: Int, flags: UInt32 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~UInt32(0x400) != 0 { return -22 }
        let source = resolve(context, dirfd: oldDirfd, path: oldPath, length: oldLength, followFinalLink: flags & 0x400 != 0)
        if source.error != 0 { return source.error }
        if source.node < 0 { return -2 }
        if nodes![source.node].kind == MessageQueues.nodeKind { return -1 }
        if DevPTS.isEndpoint(source.node) || nodes![source.node].kind == DevPTS.multiplexerKind { return -1 }
        if nodes![source.node].kind == 2 { return -1 }
        let destination = resolve(context, dirfd: newDirfd, path: newPath, length: newLength, followFinalLink: false)
        if destination.error != 0 { return destination.error }
        if MessageQueues.isDirectory(destination.parent) { return -1 }
        if DevPTS.isDirectory(destination.parent) { return -1 }
        if destination.node >= 0 { return -17 }
        if nodes![source.node].readOnly || nodes![destination.parent].readOnly ||
           cgroupNamespaceProtected(node: source.node) || cgroupNamespaceProtected(node: destination.parent) { return -30 }
        if destination.trailingSlash { return -2 }
        if source.location.namespace != destination.parentLocation.namespace || source.location.mount != destination.parentLocation.mount { return -18 }
        if !Mounts.writable(destination.parentLocation) { return -30 }
        let permission = permissionCheck(node: destination.parent, requested: 3)
        if permission < 0 { return permission }
        if nodes![destination.parent].links == 0 { return -2 }
        let created = destination.withFinalName { name in
            allocateName(parent: destination.parent, node: source.node, path: name,
                         start: 0, count: destination.lastLength)
        }
        guard created != nil else { return -28 }
        nodes![source.node].links += 1
        nodes![source.node].changed = Clock.realtimeMilliseconds()
        nodes![destination.parent].modified = Clock.realtimeMilliseconds()
        return 0
    }

    static func chdir(_ context: UnsafeMutablePointer<VFSContext>, path: UnsafePointer<UInt8>, length: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let lookup = resolve(context, dirfd: atCurrentDirectory, path: path, length: length)
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        if nodes![lookup.node].kind != 2 { return -20 }
        let permission = permissionCheck(node: lookup.node, requested: 1)
        if permission < 0 { return permission }
        changeDirectory(context, location: lookup.location, procPID: lookup.procPID,
                        procNamespace: lookup.procNamespace, procTaskOwner: lookup.procTaskOwner)
        return 0
    }

    static func fchdir(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 2 { return -20 }
        let permission = permissionCheck(node: node, requested: 1)
        if permission < 0 { return permission }
        let value = descriptions![open]
        let valid = procTaskCheck(pid: value.procPID, owner: value.procTaskOwner, pidNamespace: value.procNamespace)
        if valid < 0 { return valid }
        changeDirectory(context, location: Mounts.description(open), procPID: value.procPID,
                        procNamespace: value.procNamespace, procTaskOwner: value.procTaskOwner)
        return 0
    }

    private static func changeDirectory(_ context: UnsafeMutablePointer<VFSContext>, location: VFSLocation,
                                        procPID: Int32, procNamespace: Int32, procTaskOwner: Int32) {
        let previous = Int(context.pointee.cwd)
        let oldPath = Mounts.cwd(context)
        let node = Int(location.node)
        Mounts.retainPath(location)
        nodes![node].references += 1
        context.pointee.cwd = Int32(node)
        context.pointee.cwdNamespace = location.namespace
        context.pointee.cwdMount = location.mount
        context.pointee.cwdProcPID = procPID
        context.pointee.cwdProcNamespace = procNamespace
        context.pointee.cwdProcTaskOwner = procTaskOwner
        nodes![previous].references -= 1
        Mounts.releasePath(oldPath)
        freeNodeIfUnreferenced(previous)
    }

    static func getcwd(_ context: UnsafeMutablePointer<VFSContext>, buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if count <= 0 { return -34 }
        let valid = procTaskCheck(pid: context.pointee.cwdProcPID, owner: context.pointee.cwdProcTaskOwner,
                                  pidNamespace: context.pointee.cwdProcNamespace)
        if valid < 0 { return valid }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        let written = Mounts.path(Mounts.cwd(context), relativeTo: context.pointee.rootLocation, buffer: bytes, capacity: count - 1,
                                 procPID: context.pointee.cwdProcPID, procTaskOwner: context.pointee.cwdProcTaskOwner,
                                 procNamespace: context.pointee.cwdProcNamespace)
        if written < 0 { return written }
        bytes[Int(written)] = 0
        return written + 1
    }

    // Linux reserves inode 1 for the root of each proc filesystem. The node's
    // allocation serial remains unique internally; only its public inode value
    // is filesystem-local. Bind views retain the same (device, inode) pair.
    static func inodeNumber(node: Int) -> UInt64 {
        if let value = DevPTS.inodeNumber(node: node) { return value }
        let value = nodes![node]
        return value.kind == 2 && value.procCode == 100 && Mounts.filesystemMagic(node: node) == 0x9fa0
            ? 1 : value.serial
    }

    static func writeStat(node: Int, buffer: UnsafeMutableRawPointer) {
        let value = nodes![node]
        for i in 0..<128 { buffer.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self) }
        buffer.storeBytes(of: value.kind == NamespaceFiles.nodeKind ? NamespaceFiles.device : Mounts.deviceNumber(node: node), toByteOffset: 0, as: UInt64.self)
        buffer.storeBytes(of: inodeNumber(node: node), toByteOffset: 8, as: UInt64.self)
        buffer.storeBytes(of: value.mode, toByteOffset: 16, as: UInt32.self)
        buffer.storeBytes(of: value.kind == NamespaceFiles.nodeKind ? UInt32(1) : value.links, toByteOffset: 20, as: UInt32.self)
        buffer.storeBytes(of: value.uid, toByteOffset: 24, as: UInt32.self)
        buffer.storeBytes(of: value.gid, toByteOffset: 28, as: UInt32.self)
        buffer.storeBytes(of: value.rdev, toByteOffset: 32, as: UInt64.self)
        buffer.storeBytes(of: Int64(value.kind == 1 || value.kind == 10 || value.kind == 15 || value.kind == MessageQueues.nodeKind ? value.size : 0), toByteOffset: 48, as: Int64.self)
        buffer.storeBytes(of: Int32(4096), toByteOffset: 56, as: Int32.self)
        let allocatedLength = value.kind == 1 ? max(value.size, value.preallocatedLength) : value.size
        buffer.storeBytes(of: Int64(value.kind == 1 || value.kind == 10 ? (allocatedLength + 511) / 512 : 0), toByteOffset: 64, as: Int64.self)
        buffer.storeBytes(of: Int64(value.accessed / 1000), toByteOffset: 72, as: Int64.self)
        buffer.storeBytes(of: (value.accessed % 1000) * 1_000_000, toByteOffset: 80, as: UInt64.self)
        buffer.storeBytes(of: Int64(value.modified / 1000), toByteOffset: 88, as: Int64.self)
        buffer.storeBytes(of: (value.modified % 1000) * 1_000_000, toByteOffset: 96, as: UInt64.self)
        buffer.storeBytes(of: Int64(value.changed / 1000), toByteOffset: 104, as: Int64.self)
        buffer.storeBytes(of: (value.changed % 1000) * 1_000_000, toByteOffset: 112, as: UInt64.self)
    }

    static func statAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32, path: UnsafePointer<UInt8>,
                       length: Int, flags: UInt32, buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~UInt32(0x100 | 0x800 | 0x1000) != 0 { return -22 }
        if length == 0 && flags & 0x1000 != 0 {
            if dirfd == atCurrentDirectory { writeStat(node: Int(context.pointee.cwd), buffer: buffer); return 0 }
            return fstat(context, fd: dirfd, buffer: buffer)
        }
        let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: flags & 0x100 == 0)
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        if let result = procTaskStat(node: lookup.node, pid: lookup.procPID, owner: lookup.procTaskOwner,
                                     pidNamespace: lookup.procNamespace, buffer: buffer) { return result }
        if let result = procNamespaceStat(lookup: lookup, follow: flags & 0x100 == 0, buffer: buffer) { return result }
        if nodes![lookup.node].procCode == 16 {
            return procFDStat(node: lookup.node, pid: lookup.procPID, fd: lookup.procFD,
                              pidNamespace: lookup.procNamespace, buffer: buffer)
        }
        if let result = procStat(context, node: lookup.node, pid: lookup.procPID, flags: flags,
            buffer: buffer, pidNamespace: lookup.procNamespace) { return result }
        writeStat(node: lookup.node, buffer: buffer)
        return 0
    }

    static func fstat(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        let value = descriptions![open]
        if let result = procTaskStat(node: Int(value.node), pid: value.procPID, owner: value.procTaskOwner,
                                     pidNamespace: value.procNamespace, buffer: buffer) { return result }
        if nodes![Int(value.node)].procCode == 16 {
            return procFDStat(node: Int(value.node), pid: value.procPID, fd: value.procFD,
                              pidNamespace: value.procNamespace, buffer: buffer)
        }
        writeStat(node: Int(descriptions![open].node), buffer: buffer)
        return 0
    }

    static func getdents64(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                          buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 2 { return -20 }
        let value = descriptions![open]
        let valid = procTaskCheck(pid: value.procPID, owner: value.procTaskOwner, pidNamespace: value.procNamespace)
        if valid < 0 { return valid }
        if let result = procRootGetdents(context, open: open, buffer: buffer, count: count) { return result }
        if let result = procTaskGetdents(open: open, buffer: buffer, count: count) { return result }
        if let result = procFDGetdents(open: open, buffer: buffer, count: count) { return result }
        if count < 0 { return -22 }
        if descriptions![open].offset >= Int64(maximumNodes + 2) { return 0 }
        var cursor = Int(descriptions![open].offset)
        var written = 0
        while cursor < maximumNodes + 2 {
            let name: UnsafePointer<UInt8>
            let nameLength: Int
            let entryNode: Int
            let dot: StaticString = "."
            let dotdot: StaticString = ".."
            if cursor == 0 { name = dot.utf8Start; nameLength = 1; entryNode = node }
            else if cursor == 1 { name = dotdot.utf8Start; nameLength = 2; entryNode = Int(Mounts.parent(Mounts.description(open), boundary: context.pointee.rootLocation).node) }
            else {
                let entry = cursor - 2
                if entries![entry].node < 0 || entries![entry].parent != Int32(node) { cursor += 1; continue }
                name = UnsafePointer(namePointer(entry))
                nameLength = entries![entry].length
                entryNode = Int(entries![entry].node)
            }
            let length = (19 + nameLength + 1 + 7) & ~7
            if length > count - written {
                if written == 0 { return -22 }
                break
            }
            let record = buffer.advanced(by: written)
            for i in 0..<length { record.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self) }
            record.storeBytes(of: procTaskInode(node: entryNode, pid: value.procPID, owner: value.procTaskOwner), as: UInt64.self)
            record.storeBytes(of: Int64(cursor + 1), toByteOffset: 8, as: Int64.self)
            record.storeBytes(of: UInt16(length), toByteOffset: 16, as: UInt16.self)
            let type = UInt8((nodes![entryNode].mode >> 12) & 15)
            record.storeBytes(of: type, toByteOffset: 18, as: UInt8.self)
            for i in 0..<nameLength { record.storeBytes(of: name[i], toByteOffset: 19 + i, as: UInt8.self) }
            written += length
            cursor += 1
        }
        descriptions![open].offset = Int64(cursor)
        return Int64(written)
    }

    static func pipe2(_ context: UnsafeMutablePointer<VFSContext>, flags: UInt32,
                      output: UnsafeMutablePointer<Int32>) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~(closeExecFlag | nonblockFlag) != 0 { return -22 }
        guard let readFD = freeDescriptor(context), let writeFD = freeDescriptor(context, minimum: readFD + 1) else { return -24 }
        var available = 0
        for i in 0..<maximumOpenDescriptions where descriptions![i].references == 0 { available += 1 }
        if available < 2 { return -23 }
        guard let node = allocateNode(kind: 4, mode: 0o10600, parent: 0) else { return -28 }
        nodes![node].links = 0
        guard let memory = Heap.allocate(byteCount: pipeCapacity) else { freeNodeIfUnreferenced(node); return -12 }
        let bytes = memory.bindMemory(to: UInt8.self, capacity: pipeCapacity)
        bytes.initialize(repeating: 0, count: pipeCapacity)
        nodes![node].data = bytes
        nodes![node].capacity = pipeCapacity
        guard let readOpen = allocateDescription(node: node, flags: flags & nonblockFlag) else {
            freeNodeIfUnreferenced(node)
            return -23
        }
        guard let writeOpen = allocateDescription(node: node, flags: 1 | (flags & nonblockFlag)) else {
            releaseDescription(readOpen)
            return -23
        }
        context.pointee.descriptors[readFD] = VFSDescriptor(description: Int32(readOpen), flags: flags & closeExecFlag != 0 ? 1 : 0)
        context.pointee.descriptors[writeFD] = VFSDescriptor(description: Int32(writeOpen), flags: flags & closeExecFlag != 0 ? 1 : 0)
        output[0] = Int32(readFD)
        output[1] = Int32(writeFD)
        return 0
    }

    static func poll(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, events: Int16) -> Int16 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return 0x20 }
        return Int16(truncatingIfNeeded: pollDescription(open) & UInt32(UInt16(bitPattern: events) | 0x38))
    }

    // The event subsystem watches descriptions, not descriptor numbers. A dup
    // keeps an interest alive even after the original number has been closed.
    static func pollDescription(_ open: Int) -> UInt32 {
        if descriptions![open].flags & pathFlag != 0 { return 0x20 }
        let node = Int(descriptions![open].node)
        let kind = nodes![node].kind
        var ready: UInt32 = 0
        if let result = GraphicsDevices.poll(open: open) { return result }
        if let result = pollDevice(node: node) { return result }
        if kind == 4 { return pipePoll(open) }
        else if kind == 7 { return socketReady(node: node) }
        else if kind == 8 { return eventReady(node: node) }
        else if kind == 9 { return epollReady(node: node) ? 1 : 0 }
        else if kind == 11 { return timerReady(node: node) }
        else if kind == RouteNetlink.kind { return RouteNetlink.ready(node) }
        else if kind == MessageQueues.nodeKind { return MessageQueues.ready(node: node) }
        else { ready = 5 }
        return ready
    }

    static func isTerminal(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return false }
        return nodes![Int(descriptions![open].node)].kind == 3
    }

    // Linux AArch64 kernel ioctl wire sizes. A zero-byte argument is an immediate
    // integer (or absent), not a user pointer. Unknown requests return ENOTTY.
    static func ioctlLayout(request: UInt64) -> (input: Int, output: Int)? {
        if let layout = GraphicsDevices.ioctlLayout(request) { return layout }
        switch request {
        case 0x5401: return (0, 36)
        case 0x5402, 0x5403, 0x5404: return (36, 0)
        case 0x5413: return (0, 8)
        case 0x5414: return (8, 0)
        case 0x540F, 0x5411, 0x541B, 0x5424, 0x5429: return (0, 4)
        case 0x5410, 0x5421, 0x5423: return (4, 0)
        case 0x80045430, 0x80045439: return (0, 4)
        case 0x40045431: return (4, 0)
        case 0x5441: return (0, 0)
        case 0x540A, 0x540B, 0x540E, 0x5422, 0x5450, 0x5451: return (0, 0)
        default: return nil
        }
    }

    static func ioctl(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, request: UInt64,
                      argument: UInt64, buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save()
        defer { refreshEventsLocked(); arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        if request == 0x5450 || request == 0x5451 {
            context.pointee.descriptors[Int(fd)].flags = request == 0x5451 ? 1 : 0
            return 0
        }
        if request == 0x5421 { // FIONBIO is per open description, just like F_SETFL.
            let nonblocking = buffer.loadUnaligned(as: Int32.self) != 0
            if nonblocking { descriptions![open].flags |= nonblockFlag }
            else { descriptions![open].flags &= ~nonblockFlag }
            return 0
        }
        let node = Int(descriptions![open].node)
        let kind = nodes![node].kind
        if kind == 3 { return TTY.ioctl(request: request, argument: argument, buffer: buffer) }
        if DevPTS.isEndpoint(node) { return DevPTS.ioctl(context, open: open, request: request, argument: argument, buffer: buffer) }
        if let result = GraphicsDevices.ioctl(open: open, request: request, argument: argument, buffer: buffer) { return result }
        if request == 0x541B && kind == 7 {
            buffer.storeBytes(of: Int32(socketState(node).pointee.dataCount), as: Int32.self)
            return 0
        }
        if request == 0x541B && (kind == 1 || kind == 4) {
            let offset = descriptions![open].offset
            let size = nodes![node].size
            let available = kind == 4 ? nodes![node].pipeCount : (offset < Int64(size) ? size - Int(offset) : 0)
            buffer.storeBytes(of: Int32(available), as: Int32.self)
            return 0
        }
        return -25
    }

    static func ftruncate(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, length: Int64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        if descriptions![open].flags & readWriteMask == 0 { return -22 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 1 && nodes![node].kind != 10 { return -22 }
        if nodes![node].readOnly { return -30 }
        if !Mounts.writable(Mounts.description(open)) { return -30 }
        if length < 0 { return -22 }
        if length > Int64(maximumFileBytes) { return -27 }
        let result = nodes![node].kind == 10 ? resizeMemoryFile(node: node, length: Int(length))
            : resize(node: node, length: Int(length))
        if result == 0 { clearPrivilegesAfterWrite(node: node) }
        return result
    }

    // Ordinary RAM files commit a contiguous zero-initialized allocation.
    // A successful reservation therefore guarantees that later writes within
    // the range need no additional heap allocation. It never moves the OFD's
    // offset. Metadata and EOF are published only after all allocation succeeds.
    static func fallocate(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                          mode: UInt32, offset: Int64, length: Int64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        let flags = descriptions![open].flags
        if flags & pathFlag != 0 { return -9 }
        if offset < 0 || length <= 0 { return -22 }
        if mode & ~UInt32(1) != 0 { return -95 }
        if flags & readWriteMask == 0 { return -9 }
        let node = Int(descriptions![open].node)
        let kind = nodes![node].kind
        if kind == 4 { return -29 }
        if kind == 2 { return -21 }
        if kind == 10 { return -95 } // memfd allocation/seal transactions are not implemented here.
        if kind != 1 { return -19 }
        if nodes![node].readOnly || nodes![node].borrowedData
            || !Mounts.writable(Mounts.description(open)) { return -30 }
        if nodes![node].executions != 0 { return -26 }
        if offset > Int64(maximumFileBytes) || length > Int64(maximumFileBytes) - offset { return -27 }
        let end = Int(offset + length)
        let oldLength = nodes![node].size
        let reservation = max(nodes![node].preallocatedLength, (end + 4095) & ~4095)
        synchronizeRegularMappings(node: node)
        let result = reserve(node: node, capacity: reservation,
                             allocationLength: max(oldLength, reservation))
        if result < 0 { return result }
        if mode == 0 && end > oldLength {
            nodes![node].data!.advanced(by: oldLength).initialize(repeating: 0, count: end - oldLength)
            nodes![node].size = end
            regularMappingResized(node: node, oldLength: oldLength)
        }
        nodes![node].preallocatedLength = reservation
        clearPrivilegesAfterWrite(node: node)
        nodes![node].modified = Clock.realtimeMilliseconds()
        nodes![node].changed = nodes![node].modified
        return 0
    }

    static func truncate(_ context: UnsafeMutablePointer<VFSContext>, path: UnsafePointer<UInt8>,
                         length: Int, size: Int64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let lookup = resolve(context, dirfd: atCurrentDirectory, path: path, length: length)
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        if nodes![lookup.node].kind == 2 { return -21 }
        if nodes![lookup.node].readOnly || cgroupNamespaceProtected(node: lookup.node) { return -30 }
        if nodes![lookup.node].kind != 1 || size < 0 { return -22 }
        if size > Int64(maximumFileBytes) { return -27 }
        if !Mounts.writable(lookup.location) { return -30 }
        let access = permissionCheck(node: lookup.node, requested: 2)
        if access < 0 { return access }
        let result = resize(node: lookup.node, length: Int(size))
        if result == 0 { clearPrivilegesAfterWrite(node: lookup.node) }
        return result
    }

    static func accessAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                         path: UnsafePointer<UInt8>, length: Int, mode: UInt32, flags: UInt32 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if mode & ~UInt32(7) != 0 || flags & ~UInt32(0x100 | 0x200) != 0 { return -22 }
        let lookup = resolve(context, dirfd: dirfd, path: path, length: length)
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        if mode & 2 != 0 && !Mounts.writable(lookup.location) { return -30 }
        if mode & 1 != 0 && nodes![lookup.node].kind != 2 && Mounts.flags(lookup.location) & Mounts.noExec != 0 { return -13 }
        return permissionCheck(node: lookup.node, requested: mode, real: flags & 0x200 == 0)
    }

    static func fchmod(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, mode: UInt32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].readOnly || cgroupNamespaceProtected(node: node) { return -30 }
        if !Mounts.writable(Mounts.description(open)) { return -30 }
        if !metadataOwner(node: node) { return -1 }
        nodes![node].mode = changedMode(node: node, requested: mode)
        nodes![node].changed = Clock.realtimeMilliseconds()
        return 0
    }

    static func chmodAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                        path: UnsafePointer<UInt8>, length: Int, mode: UInt32, flags: UInt32 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~UInt32(0x100) != 0 { return -22 }
        let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: flags & 0x100 == 0)
        if lookup.error != 0 { return lookup.error }
        if lookup.node < 0 { return -2 }
        if nodes![lookup.node].kind == 15 || nodes![lookup.node].procCode == 16 { return -95 }
        if nodes![lookup.node].readOnly || cgroupNamespaceProtected(node: lookup.node) { return -30 }
        if !Mounts.writable(lookup.location) { return -30 }
        if !metadataOwner(node: lookup.node) { return -1 }
        nodes![lookup.node].mode = changedMode(node: lookup.node, requested: mode)
        nodes![lookup.node].changed = Clock.realtimeMilliseconds()
        return 0
    }

    // The syscall layer validates/converts timespecs and resolves UTIME_NOW.
    // A nil timestamp is UTIME_OMIT, never "set to now". Timestamp precision is
    // the filesystem's existing millisecond resolution. Null path is futimens.
    static func utimensAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                          path: UnsafePointer<UInt8>?, length: Int,
                          atimeMilliseconds: UInt64?, mtimeMilliseconds: UInt64?, flags: UInt32,
                          allowWriter: Bool = false) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        // Linux skips even path/flag validation when both values are OMIT.
        if atimeMilliseconds == nil && mtimeMilliseconds == nil { return 0 }
        if flags & ~UInt32(0x100) != 0 { return -22 }
        let node: Int
        if let path {
            let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: flags & 0x100 == 0)
            if lookup.error != 0 { return lookup.error }
            if lookup.node < 0 { return -2 }
            if !Mounts.writable(lookup.location) { return -30 }
            node = lookup.node
        } else {
            if flags != 0 { return -22 }
            if dirfd == atCurrentDirectory { return -14 }
            guard let open = openIndex(context, fd: dirfd) else { return -9 }
            if descriptions![open].flags & pathFlag != 0 { return -9 }
            if !Mounts.writable(Mounts.description(open)) { return -30 }
            node = Int(descriptions![open].node)
        }
        if nodes![node].readOnly || cgroupNamespaceProtected(node: node) { return -30 }
        if !metadataOwner(node: node) {
            if !allowWriter { return -1 }
            let access = permissionCheck(node: node, requested: 2)
            if access < 0 { return access }
        }
        if let atimeMilliseconds { nodes![node].accessed = atimeMilliseconds }
        if let mtimeMilliseconds { nodes![node].modified = mtimeMilliseconds }
        nodes![node].changed = Clock.realtimeMilliseconds()
        return 0
    }

    static func umask(_ context: UnsafeMutablePointer<VFSContext>, mask: UInt32) -> UInt32 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let prior = context.pointee.creationMask
        context.pointee.creationMask = mask & 0o777
        return prior
    }

    static func fsync(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![open].node)
        let kind = nodes![node].kind
        if kind == 1 { synchronizeRegularMappings(node: node) }
        // All accepted writes have already reached this volatile filesystem.
        // This guarantees RAM visibility, not persistence across power loss.
        return kind == 1 || kind == 2 ? 0 : -22
    }

    static func installFile(path: StaticString, bytes: UnsafePointer<UInt8>, count: Int, mode: UInt32 = 0o755) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard nodes != nil, count >= 0, count <= maximumFileBytes else { return false }
        let lookup = resolve(nil, dirfd: atCurrentDirectory, path: path.utf8Start, length: path.utf8CodeUnitCount)
        if lookup.error != 0 || lookup.trailingSlash { return false }
        if lookup.node >= 0 && nodes![lookup.node].kind != 1 { return false }
        if lookup.node >= 0 && nodes![lookup.node].borrowedData { return false }
        var replacement: UnsafeMutablePointer<UInt8>? = nil
        if count > 0 {
            guard let memory = Heap.allocate(byteCount: count) else { return false }
            replacement = memory.bindMemory(to: UInt8.self, capacity: count)
            for i in 0..<count { replacement!.advanced(by: i).initialize(to: bytes[i]) }
        }
        var node = lookup.node
        if node < 0 {
            let result = lookup.withFinalName { name in
                createNode(parent: lookup.parent, path: name, start: 0,
                           count: lookup.lastLength, kind: 1, permissions: mode)
            }
            if result < 0 {
                if let replacement { Heap.deallocate(UnsafeMutableRawPointer(replacement)) }
                return false
            }
            node = Int(result)
        }
        let oldLength = nodes![node].size
        if let old = nodes![node].data { Heap.deallocate(UnsafeMutableRawPointer(old)) }
        nodes![node].data = replacement
        nodes![node].size = count
        nodes![node].capacity = count
        nodes![node].preallocatedLength = 0
        regularMappingResized(node: node, oldLength: oldLength)
        nodes![node].mode = 0o100000 | (mode & 0o7777)
        nodes![node].modified = Clock.realtimeMilliseconds()
        nodes![node].changed = nodes![node].modified
        return true
    }

    // Boot-only installation. The caller guarantees that these bytes remain
    // privileged, readable and immutable until machine shutdown. Existing
    // names are rejected so no open/mapped executable can change underneath it.
    static func installBorrowedFile(path: UnsafePointer<UInt8>, length: Int,
                                    bytes: UnsafePointer<UInt8>, count: Int,
                                    mode: UInt32 = 0o644) -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard nodes != nil, length > 0, length <= maximumPathBytes,
              count >= 0, count <= maximumBorrowedFileBytes else { return false }
        let lookup = resolve(nil, dirfd: atCurrentDirectory, path: path, length: length, followFinalLink: false)
        guard lookup.error == 0, !lookup.trailingSlash, lookup.node < 0,
              lookup.parent >= 0 else { return false }
        let made = lookup.withFinalName { name in
            createNode(parent: lookup.parent, path: name, start: 0,
                count: lookup.lastLength, kind: 1, permissions: mode)
        }
        guard made >= 0 else { return false }
        let node = Int(made)
        nodes![node].data = UnsafeMutablePointer(mutating: bytes)
        nodes![node].size = count
        nodes![node].capacity = count
        nodes![node].preallocatedLength = 0
        nodes![node].borrowedData = true
        nodes![node].readOnly = true
        return true
    }

    // The caller must keep IRQs masked while consuming this borrowed pointer.
    // Mutating/unlinking the file after the caller unmasks IRQs may invalidate it.
    static func fileBytes(_ context: UnsafeMutablePointer<VFSContext>?, path: UnsafePointer<UInt8>, length: Int,
                          executable: Bool = false) -> (UnsafePointer<UInt8>, Int)? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let lookup = resolve(context, dirfd: atCurrentDirectory, path: path, length: length)
        guard lookup.error == 0, lookup.node >= 0, nodes![lookup.node].kind == 1 else { return nil }
        if executable && Mounts.flags(lookup.location) & Mounts.noExec != 0 { return nil }
        if executable && nodes![lookup.node].mode & 0o111 == 0 { return nil }
        synchronizeRegularMappings(node: lookup.node)
        if let bytes = nodes![lookup.node].data { return (UnsafePointer(bytes), nodes![lookup.node].size) }
        let empty: StaticString = ""
        return (empty.utf8Start, 0)
    }

    static func report() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let nodes, let descriptions else { Console.line("POSIX VFS is not initialized"); return }
        var usedNodes: UInt64 = 0
        var usedDescriptions: UInt64 = 0
        var fileBytes: UInt64 = 0
        for i in 0..<maximumNodes where nodes[i].kind != 0 {
            usedNodes += 1
            fileBytes += UInt64(nodes[i].capacity)
        }
        for i in 0..<maximumOpenDescriptions where descriptions[i].references > 0 { usedDescriptions += 1 }
        Console.write("posixvfs: nodes="); Console.decimal(usedNodes)
        Console.write(" ofds="); Console.decimal(usedDescriptions)
        Console.write(" data_bytes="); Console.decimal(fileBytes)
        Console.line(" (volatile hierarchical tmpfs)")
    }
}
