// POSIX message queues are real named, priority-ordered objects in IPC domains.
// Their VFS inodes survive unlink while descriptors remain open. Filesystems
// own names; descriptor/mount references keep the IPC domain alive.
private struct QueueSlot {
    var next: Int32 = -1
    var length: Int = -1
    var priority: UInt32 = 0
}

struct MQueueNotification {
    var targetPID: Int32 = 0
    var signal: Int32 = 0
    var value: UInt64 = 0
    var senderPID: Int32 = 0
    var senderUID: UInt32 = 0
}

private struct MessageQueueState {
    var namespace: Int32 = 0
    var maximumMessages = 0
    var messageSize = 0
    var messages = 0
    var bytes = 0
    var head: Int32 = -1
    var receivers: Int32 = 0
    var notifyOwner: Int32 = 0
    var notifyType: Int32 = 0
    var notifySignal: Int32 = 0
    var notifyValue: UInt64 = 0
    var pending = MQueueNotification()
}

enum MessageQueues {
    static let nodeKind: UInt32 = 19
    static let maximumQueues = 64
    static let maximumMessages = 64
    static let maximumMessageSize = 8192
    static let filesystemMagic: UInt64 = 0x19800202
    private static var allocatedQueues = 0

    private static var stateBytes: Int { (MemoryLayout<MessageQueueState>.stride + 15) & ~15 }
    private static func state(_ node: Int) -> UnsafeMutablePointer<MessageQueueState> {
        UnsafeMutableRawPointer(POSIXVFS.nodes![node].data!).assumingMemoryBound(to: MessageQueueState.self)
    }
    private static func slots(_ node: Int) -> UnsafeMutablePointer<QueueSlot> {
        UnsafeMutableRawPointer(POSIXVFS.nodes![node].data!).advanced(by: stateBytes).assumingMemoryBound(to: QueueSlot.self)
    }
    private static func payload(_ node: Int, _ slot: Int) -> UnsafeMutablePointer<UInt8> {
        let s = state(node).pointee
        let header = (stateBytes + MemoryLayout<QueueSlot>.stride * s.maximumMessages + 15) & ~15
        return POSIXVFS.nodes![node].data!.advanced(by: header + slot * s.messageSize)
    }
    static func isDirectory(_ node: Int) -> Bool {
        node >= 0 && POSIXVFS.nodes![node].kind == 2 && Mounts.filesystemMagic(node: node) == filesystemMagic
    }
    private static func validName(_ name: UnsafePointer<UInt8>, _ length: Int) -> Int64 {
        if length <= 0 { return -2 }
        if length > POSIXVFS.maximumNameBytes { return -36 }
        if length == 1 && name[0] == 46 || length == 2 && name[0] == 46 && name[1] == 46 { return -13 }
        for i in 0..<length where name[i] == 0 || name[i] == 47 { return -13 }
        return 0
    }
    private static func entry(root: Int, name: UnsafePointer<UInt8>, length: Int) -> Int? {
        for i in 0..<POSIXVFS.maximumNodes where POSIXVFS.entries![i].node >= 0
            && POSIXVFS.entries![i].parent == Int32(root) && POSIXVFS.entries![i].length == length {
            let candidate = POSIXVFS.namePointer(i)
            var equal = true
            for j in 0..<length where candidate[j] != name[j] { equal = false; break }
            if equal { return i }
        }
        return nil
    }

    private static func create(root: Int, name: UnsafePointer<UInt8>, length: Int, mode: UInt32,
                               maximum: Int64, size: Int64) -> Int64 {
        if maximum <= 0 || maximum > Int64(maximumMessages) || size <= 0 || size > Int64(maximumMessageSize) { return -22 }
        if allocatedQueues >= maximumQueues { return -28 }
        let header = (stateBytes + MemoryLayout<QueueSlot>.stride * Int(maximum) + 15) & ~15
        let bytes = header + Int(maximum * size)
        guard let memory = Heap.allocate(byteCount: bytes) else { return -12 }
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        let result = POSIXVFS.createNode(parent: root, path: name, start: 0, count: length,
            kind: nodeKind, permissions: mode)
        if result < 0 { Heap.deallocate(memory); return result }
        let node = Int(result)
        POSIXVFS.nodes![node].data = memory.assumingMemoryBound(to: UInt8.self)
        POSIXVFS.nodes![node].capacity = bytes
        POSIXVFS.nodes![node].size = 80
        state(node).initialize(to: MessageQueueState(namespace: Mounts.messageQueueDomain(node: root)!,
            maximumMessages: Int(maximum), messageSize: Int(size)))
        slots(node).initialize(repeating: QueueSlot(), count: Int(maximum))
        allocatedQueues += 1
        return result
    }

    static func open(_ context: UnsafeMutablePointer<VFSContext>, namespace: Int32,
                     name: UnsafePointer<UInt8>, length: Int, flags: UInt32, mode: UInt32,
                     maxMessages: Int64? = nil, messageSize: Int64? = nil) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        let check = validName(name, length)
        if check < 0 { return check }
        if flags & ~(UInt32(3 | 0x40 | 0x80 | 0x800 | 0x80000)) != 0 || flags & 3 == 3 { return -22 }
        if !IPCNamespaces.valid(namespace) { return -22 }
        guard let fs = Mounts.messageQueueFilesystem(namespace: namespace) else { return -28 }
        return openAtRoot(context, root: fs.0, name: name, length: length, flags: flags,
                          mode: mode, maxMessages: maxMessages, messageSize: messageSize, location: nil)
    }

    static func openAtRoot(_ context: UnsafeMutablePointer<VFSContext>, root: Int,
                           name: UnsafePointer<UInt8>, length: Int, flags: UInt32, mode: UInt32,
                           maxMessages: Int64? = nil, messageSize: Int64? = nil,
                           location: VFSLocation?) -> Int64 {
        let check = validName(name, length)
        if check < 0 { return check }
        let search = POSIXVFS.permissionCheck(node: root, requested: 1)
        if search < 0 { return search }
        guard let fd = POSIXVFS.freeDescriptor(context) else { return -24 }
        var freeDescription = false
        for i in 0..<POSIXVFS.maximumOpenDescriptions where POSIXVFS.descriptions![i].references == 0 { freeDescription = true; break }
        if !freeDescription { return -23 }
        var node = entry(root: root, name: name, length: length).map { Int(POSIXVFS.entries![$0].node) } ?? -1
        var created = false
        if node < 0 {
            if flags & 0x40 == 0 { return -2 }
            if let location, !Mounts.writable(location) { return -30 }
            let access = POSIXVFS.permissionCheck(node: root, requested: 3)
            if access < 0 { return access }
            let result = create(root: root, name: name, length: length,
                mode: mode & ~context.pointee.creationMask, maximum: maxMessages ?? 10, size: messageSize ?? 8192)
            if result < 0 { return result }
            node = Int(result); created = true
        } else if flags & 0xc0 == 0xc0 { return -17 }
        if POSIXVFS.nodes![node].kind != nodeKind { return -22 }
        let requested: UInt32 = flags & 3 == 0 ? 4 : (flags & 3 == 1 ? 2 : 6)
        if !created {
            let access = POSIXVFS.permissionCheck(node: node, requested: requested)
            if access < 0 { return access }
        }
        let path: VFSLocation
        if var location { location.node = Int32(node); path = location; Mounts.retainPath(path) }
        else {
            guard let anonymous = Mounts.messageQueuePath(context, node: node) else {
                if created, let name = entry(root: root, name: name, length: length) { POSIXVFS.removeName(name) }
                return -28
            }
            path = anonymous
        }
        defer { Mounts.releasePath(path) }
        guard let open = POSIXVFS.allocateDescription(node: node, flags: flags & UInt32(3 | 0x800), location: path) else {
            if created, let name = entry(root: root, name: name, length: length) { POSIXVFS.removeName(name) }
            return -23
        }
        // Linux mq_open always creates a close-on-exec descriptor.
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: 1)
        return Int64(fd)
    }

    static func unlink(namespace: Int32, name: UnsafePointer<UInt8>, length: Int) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        let check = validName(name, length)
        if check < 0 { return check }
        if !IPCNamespaces.valid(namespace) { return -22 }
        guard let fs = Mounts.messageQueueFilesystem(namespace: namespace),
              let name = entry(root: fs.0, name: name, length: length) else { return -2 }
        let access = POSIXVFS.permissionCheck(node: fs.0, requested: 3)
        if access < 0 { return access }
        let node = Int(POSIXVFS.entries![name].node)
        if !POSIXVFS.stickyRemovalAllowed(parent: fs.0, node: node) { return -1 }
        POSIXVFS.removeName(name)
        return 0
    }

    private static func queue(_ open: Int) -> Int? {
        if open < 0 || open >= POSIXVFS.maximumOpenDescriptions { return nil }
        let value = POSIXVFS.descriptions![open]
        let node = Int(value.node)
        if value.references == 0 || value.flags & POSIXVFS.pathFlag != 0 || node < 0 || POSIXVFS.nodes![node].kind != nodeKind { return nil }
        return node
    }

    static func send(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, buffer: UnsafeRawPointer,
                     count: Int, priority: UInt32, senderPID: Int32, senderUID: UInt32) -> Int64 {
        guard let open = POSIXVFS.openIndex(context, fd: fd) else { return -9 }
        return send(open: open, buffer: buffer, count: count, priority: priority, senderPID: senderPID, senderUID: senderUID)
    }
    static func send(open: Int, buffer: UnsafeRawPointer, count: Int, priority: UInt32,
                     senderPID: Int32, senderUID: UInt32) -> Int64 {
        let irq = arch_irq_save(); defer { POSIXVFS.refreshEventsLocked(); arch_irq_restore(irq) }
        guard let node = queue(open), POSIXVFS.descriptions![open].flags & 3 != 0 else { return -9 }
        if priority >= 32768 || count < 0 { return -22 }
        let s = state(node)
        if count > s.pointee.messageSize { return -90 }
        if s.pointee.messages == s.pointee.maximumMessages { return -11 }
        var free = -1
        let messages = slots(node)
        for i in 0..<s.pointee.maximumMessages where messages[i].length < 0 { free = i; break }
        if free < 0 { return -11 }
        let destination = payload(node, free), source = buffer.assumingMemoryBound(to: UInt8.self)
        for i in 0..<count { destination[i] = source[i] }
        var previous: Int32 = -1, cursor = s.pointee.head
        while cursor >= 0 && messages[Int(cursor)].priority >= priority { previous = cursor; cursor = messages[Int(cursor)].next }
        messages[free] = QueueSlot(next: cursor, length: count, priority: priority)
        if previous < 0 { s.pointee.head = Int32(free) } else { messages[Int(previous)].next = Int32(free) }
        let wasEmpty = s.pointee.messages == 0
        s.pointee.messages += 1; s.pointee.bytes += count
        if wasEmpty && s.pointee.receivers == 0 && s.pointee.notifyOwner != 0 {
            if s.pointee.notifyType == 0 {
                s.pointee.pending = MQueueNotification(targetPID: s.pointee.notifyOwner,
                    signal: s.pointee.notifySignal, value: s.pointee.notifyValue, senderPID: senderPID, senderUID: senderUID)
                Namespaces.retainIdentity(global: senderPID)
            } else { Namespaces.releaseIdentity(global: s.pointee.notifyOwner) }
            s.pointee.notifyOwner = 0
        }
        POSIXVFS.nodes![node].modified = Clock.realtimeMilliseconds()
        return 0
    }

    static func receive(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, buffer: UnsafeMutableRawPointer,
                        count: Int, priority: inout UInt32) -> Int64 {
        guard let open = POSIXVFS.openIndex(context, fd: fd) else { return -9 }
        return receive(open: open, buffer: buffer, count: count, priority: &priority)
    }
    static func receive(open: Int, buffer: UnsafeMutableRawPointer, count: Int, priority: inout UInt32) -> Int64 {
        let irq = arch_irq_save(); defer { POSIXVFS.refreshEventsLocked(); arch_irq_restore(irq) }
        guard let node = queue(open), POSIXVFS.descriptions![open].flags & 3 != 1 else { return -9 }
        let s = state(node)
        if count < s.pointee.messageSize { return -90 }
        if s.pointee.head < 0 { return -11 }
        let index = Int(s.pointee.head), message = slots(node)[index]
        let destination = buffer.assumingMemoryBound(to: UInt8.self), source = payload(node, index)
        for i in 0..<message.length { destination[i] = source[i] }
        priority = message.priority
        s.pointee.head = message.next; s.pointee.messages -= 1; s.pointee.bytes -= message.length
        slots(node)[index] = QueueSlot()
        POSIXVFS.nodes![node].accessed = Clock.realtimeMilliseconds()
        return Int64(message.length)
    }

    static func attributes(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                           newFlags: Int64?, buffer: UnsafeMutableRawPointer?) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let open = POSIXVFS.openIndex(context, fd: fd), let node = queue(open) else { return -9 }
        if let newFlags, newFlags & ~Int64(0x800) != 0 { return -22 }
        let s = state(node).pointee
        if let buffer {
            buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
            buffer.storeBytes(of: Int64(POSIXVFS.descriptions![open].flags & 0x800), as: Int64.self)
            buffer.storeBytes(of: Int64(s.maximumMessages), toByteOffset: 8, as: Int64.self)
            buffer.storeBytes(of: Int64(s.messageSize), toByteOffset: 16, as: Int64.self)
            buffer.storeBytes(of: Int64(s.messages), toByteOffset: 24, as: Int64.self)
        }
        if let newFlags { POSIXVFS.descriptions![open].flags = (POSIXVFS.descriptions![open].flags & ~UInt32(0x800)) | UInt32(newFlags) }
        return 0
    }

    static func notify(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, type: Int32?, signal: Int32,
                       value: UInt64, ownerPID: Int32) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let open = POSIXVFS.openIndex(context, fd: fd), let node = queue(open) else { return -9 }
        let s = state(node)
        guard let type else {
            if s.pointee.notifyOwner == ownerPID { Namespaces.releaseIdentity(global: ownerPID); s.pointee.notifyOwner = 0 }
            return 0
        }
        if type == 2 { return -95 }
        if type != 0 && type != 1 || type == 0 && (signal < 1 || signal > 64) || ownerPID <= 0 { return -22 }
        if s.pointee.notifyOwner != 0 || s.pointee.pending.targetPID != 0 { return -16 }
        s.pointee.notifyOwner = ownerPID; s.pointee.notifyType = type
        s.pointee.notifySignal = signal; s.pointee.notifyValue = value
        Namespaces.retainIdentity(global: ownerPID)
        return 0
    }

    static func takeNotification() -> MQueueNotification? {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let nodes = POSIXVFS.nodes else { return nil }
        for i in 1..<POSIXVFS.maximumNodes where nodes[i].kind == nodeKind {
            let s = state(i)
            if s.pointee.pending.targetPID != 0 {
                let result = s.pointee.pending; s.pointee.pending = MQueueNotification(); return result
            }
        }
        return nil
    }
    static func peekNotification() -> MQueueNotification? {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        // The existing lifetime count includes named, unlinked-open and
        // notification-owning queues; zero therefore excludes pending work.
        guard allocatedQueues != 0, let nodes = POSIXVFS.nodes else { return nil }
        for i in 1..<POSIXVFS.maximumNodes where nodes[i].kind == nodeKind {
            let pending = state(i).pointee.pending
            if pending.targetPID != 0 { return pending }
        }
        return nil
    }
    static func releaseNotification(_ value: MQueueNotification) {
        Namespaces.releaseIdentity(global: value.targetPID); Namespaces.releaseIdentity(global: value.senderPID)
    }
    static func closed(node: Int, ownerPID: Int32) {
        if POSIXVFS.nodes![node].kind != nodeKind { return }
        let s = state(node)
        if s.pointee.notifyOwner == ownerPID { Namespaces.releaseIdentity(global: ownerPID); s.pointee.notifyOwner = 0 }
    }
    static func processExited(_ ownerPID: Int32) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let nodes = POSIXVFS.nodes else { return }
        for i in 1..<POSIXVFS.maximumNodes where nodes[i].kind == nodeKind {
            closed(node: i, ownerPID: ownerPID)
            let s = state(i)
            if s.pointee.pending.targetPID == ownerPID {
                let notification = s.pointee.pending
                s.pointee.pending = MQueueNotification()
                releaseNotification(notification)
            }
        }
    }
    static func destroy(node: Int) {
        if POSIXVFS.nodes![node].data == nil { return }
        let s = state(node).pointee
        if s.notifyOwner != 0 { Namespaces.releaseIdentity(global: s.notifyOwner) }
        if s.pending.targetPID != 0 { releaseNotification(s.pending) }
        allocatedQueues -= 1
    }

    // A blocked syscall owns this OFD even if another task closes/reuses its fd.
    // Call endWait on completion, interruption, timeout and process teardown.
    static func beginWait(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, receiving: Bool) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let open = POSIXVFS.openIndex(context, fd: fd), let node = queue(open) else { return -9 }
        POSIXVFS.descriptions![open].references += 1
        if receiving { state(node).pointee.receivers += 1 }
        return Int64(open)
    }
    static func endWait(open: Int, receiving: Bool) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let node = queue(open) else { return }
        if receiving { state(node).pointee.receivers -= 1 }
        POSIXVFS.releaseDescription(open)
    }
    static func ready(node: Int) -> UInt32 {
        let s = state(node).pointee
        return (s.messages > 0 ? UInt32(1) : 0) | (s.messages < s.maximumMessages ? UInt32(4) : 0)
    }
    static func status(node: Int, buffer: UnsafeMutableRawPointer, count: Int, offset: Int64) -> Int64 {
        if count < 0 || offset < 0 { return -22 }
        let s = state(node).pointee
        let destination = buffer.assumingMemoryBound(to: UInt8.self)
        var position: Int64 = 0, written = 0
        func byte(_ value: UInt8) {
            if position >= offset && written < count { destination[written] = value; written += 1 }; position += 1
        }
        func text(_ value: StaticString) { for i in 0..<value.utf8CodeUnitCount { byte(value.utf8Start[i]) } }
        func number(_ value: UInt64) {
            if value >= 10 { number(value / 10) }; byte(48 + UInt8(value % 10))
        }
        text("QSIZE:"); number(UInt64(s.bytes)); text(" NOTIFY:"); number(UInt64(s.notifyOwner == 0 ? 0 : s.notifyType))
        text(" SIGNO:"); number(UInt64(max(s.notifySignal, 0))); text(" NOTIFY_PID:")
        number(UInt64(max(Namespaces.visibleID(global: s.notifyOwner, in: ProcessManager.currentPIDNamespace()), 0))); byte(10)
        return Int64(written)
    }
}
