// Device nodes carry their real Linux device number independently of the
// driver selected at open. Named FIFOs share one pipe object while endpoints
// exist. A blocked open owns an uninstalled OFD until rendezvous or cancellation.
struct VFSOpenWait {
    var open: Int32 = -1
    var generation: UInt64 = 0
    var descriptorFlags: UInt32 = 0
}

enum DeviceNumbers {
    static func major(_ value: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: ((value >> 8) & 0xfff) | ((value >> 32) & 0xfffff000))
    }
    static func minor(_ value: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: (value & 0xff) | ((value >> 12) & 0xffffff00))
    }
    static func encode(major: UInt32, minor: UInt32) -> UInt64 {
        UInt64(minor & 0xff) | (UInt64(major & 0xfff) << 8)
            | (UInt64(minor & ~UInt32(0xff)) << 12) | (UInt64(major & ~UInt32(0xfff)) << 32)
    }
}

extension POSIXVFS {
    static let deviceKind: UInt32 = 16
    static let unboundSocketKind: UInt32 = 17

    static func deviceInformation(node: Int) -> (type: UInt8, major: UInt32, minor: UInt32)? {
        let value = nodes![node]
        let type = value.mode & 0o170000
        if type != 0o20000 && type != 0o60000 { return nil }
        return (type == 0o20000 ? 99 : 98, DeviceNumbers.major(value.rdev), DeviceNumbers.minor(value.rdev))
    }

    static func mknodAt(_ context: UnsafeMutablePointer<VFSContext>, dirfd: Int32,
                        path: UnsafePointer<UInt8>, length: Int, mode: UInt32, device: UInt32) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        let requested = mode & 0o170000
        if requested == 0o40000 { return -1 }
        if requested != 0 && requested != 0o100000 && requested != 0o20000
            && requested != 0o60000 && requested != 0o10000 && requested != 0o140000 { return -22 }
        let lookup = resolve(context, dirfd: dirfd, path: path, length: length, followFinalLink: false)
        if lookup.error != 0 { return lookup.error }
        if lookup.node >= 0 { return -17 }
        if lookup.trailingSlash { return -2 }
        if lookup.parent < 0 || nodes![lookup.parent].kind != 2 { return -2 }
        if MessageQueues.isDirectory(lookup.parent) { return -1 }
        if DevPTS.isDirectory(lookup.parent) { return -1 }
        if !Mounts.writable(lookup.parentLocation) || nodes![lookup.parent].readOnly
            || cgroupNamespaceProtected(node: lookup.parent) { return -30 }
        let permission = permissionCheck(node: lookup.parent, requested: 3)
        if permission < 0 { return permission }
        let character = requested == 0o20000
        let block = requested == 0o60000
        let major = UInt32((device >> 8) & 0xfff)
        let minor = (device & 0xff) | ((device >> 12) & 0xfff00)
        if character || block {
            if !callerCredentials().has(LinuxCapability.makeNode) { return -1 }
            let tid = procCallerTID()
            if Cgroups.ready && tid != 0 && !Cgroups.allowsDevice(tid: tid, type: character ? 99 : 98,
                major: major, minor: minor, access: Cgroups.mknodAccess) { return -1 }
        }
        let kind: UInt32
        if requested == 0o10000 { kind = 4 }
        else if requested == 0o140000 { kind = unboundSocketKind }
        else if character && major == 5 && minor <= 1 { kind = 3 }
        else if character && major == 1 && minor == 3 { kind = 5 }
        else if character && major == 1 && minor == 5 { kind = 6 }
        else if character || block { kind = deviceKind }
        else { kind = 1 }
        let type = requested == 0 ? UInt32(0o100000) : requested
        guard let node = allocateNode(kind: kind, mode: type | ((mode & 0o7777) & ~context.pointee.creationMask),
            parent: lookup.parent) else { return -28 }
        if nodes![lookup.parent].mode & 0o2000 != 0 { nodes![node].gid = nodes![lookup.parent].gid }
        nodes![node].rdev = character || block ? DeviceNumbers.encode(major: major, minor: minor) : 0
        let created = lookup.withFinalName { name in
            allocateName(parent: lookup.parent, node: node, path: name, start: 0, count: lookup.lastLength)
        }
        guard created != nil else {
            nodes![node].links = 0; freeNodeIfUnreferenced(node); return -28
        }
        nodes![lookup.parent].modified = Clock.realtimeMilliseconds()
        nodes![lookup.parent].changed = nodes![lookup.parent].modified
        return 0
    }

    // Called after pathname/DAC validation. O_PATH opens preserve metadata
    // access without opening a driver or joining the FIFO's reader/writer set.
    static func specialOpen(_ context: UnsafeMutablePointer<VFSContext>, node: Int, flags: UInt32,
                            location: VFSLocation, pending: UnsafeMutablePointer<VFSOpenWait>?) -> Int64? {
        if flags & pathFlag != 0 { return nil }
        if nodes![node].kind == unboundSocketKind { return -6 }
        if let device = deviceInformation(node: node) {
            if Mounts.flags(location) & Mounts.noDevice != 0 { return -13 }
            if let result = GraphicsDevices.openDevice(node: node) { return result == 0 ? nil : result }
            if DevPTS.isEndpoint(node) || nodes![node].kind == DevPTS.multiplexerKind {
                return DevPTS.specialOpen(context, node: node, flags: flags, location: location)
            }
            if device.type != 99 { return -6 }
            if device.major == 5 && device.minor <= 1 { return nil }
            if device.major != 1 { return -6 }
            if device.minor == 3 || device.minor == 5 || device.minor == 7 { return nil }
            if device.minor == 8 || device.minor == 9 { return Entropy.present ? nil : -19 }
            return -6
        }
        if nodes![node].kind != 4 { return nil }
        let mode = flags & readWriteMask
        if mode == 1 && flags & nonblockFlag != 0 && nodes![node].readers == 0 { return -6 }
        guard let fd = freeDescriptor(context) else { return -24 }
        if nodes![node].data == nil {
            guard let storage = Heap.allocate(byteCount: pipeCapacity) else { return -12 }
            let bytes = storage.bindMemory(to: UInt8.self, capacity: pipeCapacity)
            bytes.initialize(repeating: 0, count: pipeCapacity)
            nodes![node].data = bytes; nodes![node].capacity = pipeCapacity
        }
        let opposite = mode == 0 ? nodes![node].pipeWriteEpoch : nodes![node].pipeReadEpoch
        let hadPeer = mode == 0 ? nodes![node].writers > 0 : nodes![node].readers > 0
        let status = flags & ~UInt32(0x40 | 0x80 | 0x200 | closeExecFlag | 0x100)
        guard let open = allocateDescription(node: node, flags: status, location: location) else {
            discardUnusedPipe(node: node); return -23
        }
        descriptions![open].pipePeerEpoch = opposite
        descriptions![open].pipeHadPeer = hadPeer || mode == 2
        if mode != 2 && flags & nonblockFlag == 0 && !hadPeer {
            guard let pending else { releaseDescription(open); return -11 }
            descriptions![open].fifoWaiting = true
            pending.pointee = VFSOpenWait(open: Int32(open), generation: descriptions![open].generation,
                descriptorFlags: flags & closeExecFlag != 0 ? 1 : 0)
            refreshEventsLocked()
            return -11
        }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
        refreshEventsLocked()
        return Int64(fd)
    }

    private static func pendingOpen(_ wait: VFSOpenWait) -> Int? {
        guard wait.open >= 0, wait.open < Int32(maximumOpenDescriptions) else { return nil }
        let open = Int(wait.open), value = descriptions![Int(wait.open)]
        return value.references != 0 && value.generation == wait.generation && value.fifoWaiting ? open : nil
    }

    static func resumeOpen(_ context: UnsafeMutablePointer<VFSContext>, wait: VFSOpenWait) -> Int64 {
        let irq = arch_irq_save(); defer { refreshEventsLocked(); arch_irq_restore(irq) }
        guard let open = pendingOpen(wait) else { return -9 }
        let value = descriptions![open], node = nodes![Int(value.node)]
        let reading = value.flags & readWriteMask == 0
        let peer = reading ? node.writers : node.readers
        let epoch = reading ? node.pipeWriteEpoch : node.pipeReadEpoch
        if peer == 0 && epoch == value.pipePeerEpoch { return -11 }
        guard let fd = freeDescriptor(context) else { cancelOpen(wait: wait); return -24 }
        descriptions![open].fifoWaiting = false
        descriptions![open].pipeHadPeer = true
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: wait.descriptorFlags & 1)
        return Int64(fd)
    }

    static func cancelOpen(wait: VFSOpenWait) {
        let irq = arch_irq_save(); defer { refreshEventsLocked(); arch_irq_restore(irq) }
        guard let open = pendingOpen(wait) else { return }
        descriptions![open].fifoWaiting = false
        releaseDescription(open)
    }

    static func pipeDescriptionOpened(_ open: Int) {
        let value = descriptions![open]
        if value.flags & pathFlag != 0 { return }
        let node = Int(value.node), mode = value.flags & readWriteMask
        if mode != 1 { nodes![node].readers += 1; nodes![node].pipeReadEpoch &+= 1 }
        if mode != 0 { nodes![node].writers += 1; nodes![node].pipeWriteEpoch &+= 1 }
    }

    private static func discardUnusedPipe(node: Int) {
        if nodes![node].readers != 0 || nodes![node].writers != 0 { return }
        if let data = nodes![node].data { Heap.deallocate(UnsafeMutableRawPointer(data)) }
        nodes![node].data = nil; nodes![node].capacity = 0
        nodes![node].pipeHead = 0; nodes![node].pipeCount = 0
    }

    static func pipeDescriptionClosed(_ open: Int) {
        let value = descriptions![open]
        if value.flags & pathFlag != 0 { return }
        let node = Int(value.node), mode = value.flags & readWriteMask
        if mode != 1 { nodes![node].readers -= 1 }
        if mode != 0 { nodes![node].writers -= 1 }
        discardUnusedPipe(node: node)
    }

    static func pipePoll(_ open: Int) -> UInt32 {
        let value = descriptions![open], node = nodes![Int(value.node)]
        if value.flags & pathFlag != 0 { return 0x20 }
        let mode = value.flags & readWriteMask
        var ready: UInt32 = 0
        if mode != 1 {
            if node.pipeCount > 0 { ready |= 1 }
            if node.writers > 0 { descriptions![open].pipeHadPeer = true }
            if node.writers == 0 && (value.pipeHadPeer || node.pipeWriteEpoch != value.pipePeerEpoch) { ready |= 0x10 }
        }
        if mode != 0 {
            if node.readers == 0 { ready |= 8 }
            if node.pipeCount < pipeCapacity { ready |= 4 }
        }
        return ready
    }

    static func readDevice(node: Int, buffer: UnsafeMutableRawPointer, count: Int, flags: UInt32) -> Int64? {
        if DevPTS.isEndpoint(node) { return DevPTS.read(node: node, buffer: buffer, count: count, flags: flags) }
        guard let device = deviceInformation(node: node) else { return nil }
        if count == 0 { return 0 }
        if device.type != 99 { return -6 }
        if device.major == 5 && device.minor <= 1 {
            return TTY.read(buffer: buffer, count: count, nonblocking: flags & nonblockFlag != 0)
        }
        if device.major != 1 { return -6 }
        switch device.minor {
        case 3: return 0
        case 5, 7: buffer.initializeMemory(as: UInt8.self, repeating: 0, count: count); return Int64(count)
        case 8, 9: return Entropy.read(into: buffer, count: count)
        default: return -6
        }
    }

    static func writeDevice(node: Int, buffer: UnsafeRawPointer, count: Int) -> Int64? {
        if DevPTS.isEndpoint(node) { return DevPTS.write(node: node, buffer: buffer, count: count) }
        guard let device = deviceInformation(node: node) else { return nil }
        if count == 0 { return 0 }
        if device.type != 99 { return -6 }
        if device.major == 5 && device.minor <= 1 { return TTY.write(buffer: buffer, count: count) }
        if device.major != 1 { return -6 }
        switch device.minor {
        case 3, 5: return Int64(count)
        case 7: return -28
        // The virtio entropy source has no input/mixing interface. Do not claim
        // that a successful write has mixed bytes into an entropy pool.
        case 8, 9: return -95
        default: return -6
        }
    }

    static func pollDevice(node: Int) -> UInt32? {
        if DevPTS.isEndpoint(node) { return DevPTS.ready(node: node) }
        guard let device = deviceInformation(node: node) else { return nil }
        if device.type != 99 { return 8 }
        if device.major == 5 && device.minor <= 1 { return UInt32(UInt16(bitPattern: TTY.poll(events: 0x7fff))) }
        if device.major == 1 && (device.minor == 8 || device.minor == 9) {
            if !Entropy.present { return 8 }
            return Entropy.readable() ? 1 : 0
        }
        return device.major == 1 && (device.minor == 3 || device.minor == 5 || device.minor == 7) ? 5 : 8
    }
}
