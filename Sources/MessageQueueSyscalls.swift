// Linux mq_* ABI, including retained blocking operations. A blocked sender
// owns a copied kernel payload; descriptor reuse cannot redirect a pending
// operation. Every output range is validated before removing a queue message.
extension Syscalls {
    private static func mqTimeout(_ p: UnsafeMutablePointer<UserProcess>, _ address: UInt64) -> (UInt64, Int64) {
        if address == 0 { return (UInt64.max, 0) }
        let target = buffer().advanced(by: 24576)
        guard VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: target, count: 16) else { return (0, -14) }
        let seconds = target.load(as: Int64.self), nanos = target.load(fromByteOffset: 8, as: Int64.self)
        if seconds < 0 || nanos < 0 || nanos >= 1_000_000_000 { return (0, -22) }
        if UInt64(seconds) > (UInt64.max - 1000) / 1000 { return (UInt64.max, 0) }
        return (UInt64(seconds) * 1000 + (UInt64(nanos) + 999_999) / 1_000_000, 0)
    }

    static func messageQueueOperation(_ p: UnsafeMutablePointer<UserProcess>, number: UInt64,
                                      a: UInt64, b: UInt64, c: UInt64, d: UInt64, e: UInt64) -> Int64? {
        guard let files = p.pointee.context else { return -9 }
        let fd = Int32(truncatingIfNeeded: a)
        switch number {
        case 180, 181:
            let name = buffer().advanced(by: 26000).assumingMemoryBound(to: UInt8.self)
            let length = UserMemory.string(root: p.pointee.root, address: a, into: name, maximum: 256)
            if length < 0 { return length }
            if number == 181 { return MessageQueues.unlink(namespace: p.pointee.namespaces.ipc, name: UnsafePointer(name), length: Int(length)) }
            var maximum: Int64? = nil, size: Int64? = nil
            if b & 0x40 != 0 && d != 0 {
                guard VirtualMemory.copyIn(root: p.pointee.root, user: d, kernel: buffer(), count: 64) else { return -14 }
                maximum = buffer().load(fromByteOffset: 8, as: Int64.self)
                size = buffer().load(fromByteOffset: 16, as: Int64.self)
            }
            return MessageQueues.open(files, namespace: p.pointee.namespaces.ipc, name: UnsafePointer(name), length: Int(length),
                flags: UInt32(truncatingIfNeeded: b), mode: UInt32(truncatingIfNeeded: c), maxMessages: maximum, messageSize: size)
        case 182, 183:
            let receiving = number == 183
            if !receiving && c > UInt64(MessageQueues.maximumMessageSize) { return -90 }
            let amount = Int(min(c, UInt64(MessageQueues.maximumMessageSize)))
            guard valid(p, b, amount, write: receiving),
                  !receiving || d == 0 || valid(p, d, 4, write: true) else { return -14 }
            let (deadline, timeError) = mqTimeout(p, e)
            if timeError < 0 { return timeError }
            let result: Int64
            if receiving { result = mqReceive(p, open: nil, fd: fd, address: b, count: amount, priorityAddress: d) }
            else {
                guard VirtualMemory.copyIn(root: p.pointee.root, user: b, kernel: buffer(), count: amount) else { return -14 }
                result = MessageQueues.send(files, fd: fd, buffer: UnsafeRawPointer(buffer()), count: amount,
                    priority: UInt32(truncatingIfNeeded: d), senderPID: p.pointee.tgid, senderUID: p.pointee.credentials.realUID)
            }
            if result != -11 || POSIXVFS.isNonBlocking(files, fd: fd) { deliverQueueNotifications(); return result }
            if deadline != UInt64.max && Clock.realtimeMilliseconds() >= deadline { return -110 }
            let held = MessageQueues.beginWait(files, fd: fd, receiving: receiving)
            if held < 0 { return held }
            if receiving { ProcessManager.block(p, kind: .mqReceive, a: UInt64(held), b: b, c: UInt64(amount), d: d, deadline: deadline) }
            else {
                guard let payload = Heap.allocate(byteCount: max(amount, 1)) else { MessageQueues.endWait(open: Int(held), receiving: false); return -12 }
                payload.copyMemory(from: UnsafeRawPointer(buffer()), byteCount: amount)
                ProcessManager.block(p, kind: .mqSend, a: UInt64(held), b: UInt64(UInt(bitPattern: payload)),
                    c: UInt64(amount), d: UInt64(UInt32(truncatingIfNeeded: d)), deadline: deadline)
            }
            return nil
        case 184:
            if b == 0 { return MessageQueues.notify(files, fd: fd, type: nil, signal: 0, value: 0, ownerPID: p.pointee.tgid) }
            guard VirtualMemory.copyIn(root: p.pointee.root, user: b, kernel: buffer(), count: 64) else { return -14 }
            return MessageQueues.notify(files, fd: fd, type: buffer().load(fromByteOffset: 12, as: Int32.self),
                signal: buffer().load(fromByteOffset: 8, as: Int32.self), value: buffer().load(as: UInt64.self), ownerPID: p.pointee.tgid)
        case 185:
            if c != 0 && !valid(p, c, 64, write: true) { return -14 }
            var flags: Int64? = nil
            if b != 0 {
                guard VirtualMemory.copyIn(root: p.pointee.root, user: b, kernel: buffer(), count: 64) else { return -14 }
                flags = buffer().load(as: Int64.self)
            }
            let result = MessageQueues.attributes(files, fd: fd, newFlags: flags, buffer: c == 0 ? nil : buffer())
            if result < 0 { return result }
            return c == 0 || copyOut(p, c, 64) ? 0 : -14
        default: return -38
        }
    }

    private static func mqReceive(_ p: UnsafeMutablePointer<UserProcess>, open: Int?, fd: Int32,
                                  address: UInt64, count: Int, priorityAddress: UInt64) -> Int64 {
        guard let files = p.pointee.context, valid(p, address, count, write: true),
              priorityAddress == 0 || valid(p, priorityAddress, 4, write: true) else { return -14 }
        var priority: UInt32 = 0
        let result: Int64
        if let open { result = MessageQueues.receive(open: open, buffer: buffer(), count: count, priority: &priority) }
        else { result = MessageQueues.receive(files, fd: fd, buffer: buffer(), count: count, priority: &priority) }
        if result < 0 { return result }
        if !copyOut(p, address, Int(result)) { return -14 }
        if priorityAddress != 0 {
            let copied = withUnsafeBytes(of: &priority) {
                VirtualMemory.copyOut(root: p.pointee.root, kernel: $0.baseAddress!, user: priorityAddress, count: 4)
            }
            if !copied { return -14 }
        }
        return result
    }

    static func resumeMessageQueue(_ p: UnsafeMutablePointer<UserProcess>) -> Int64 {
        let result: Int64
        if p.pointee.pending == .mqReceive {
            result = mqReceive(p, open: Int(p.pointee.argument0), fd: -1, address: p.pointee.argument1,
                count: Int(p.pointee.argument2), priorityAddress: p.pointee.argument3)
        } else {
            result = MessageQueues.send(open: Int(p.pointee.argument0),
                buffer: UnsafeRawPointer(bitPattern: UInt(p.pointee.argument1))!, count: Int(p.pointee.argument2),
                priority: UInt32(p.pointee.argument3), senderPID: p.pointee.tgid, senderUID: p.pointee.credentials.realUID)
        }
        deliverQueueNotifications()
        if result == -11 && p.pointee.deadline != UInt64.max && Clock.realtimeMilliseconds() >= p.pointee.deadline { return -110 }
        return result
    }

    static func releaseMessageQueueWait(_ p: UnsafeMutablePointer<UserProcess>) {
        let receiving = p.pointee.pending == .mqReceive
        if !receiving && p.pointee.pending != .mqSend { return }
        MessageQueues.endWait(open: Int(p.pointee.argument0), receiving: receiving)
        if !receiving, let payload = UnsafeMutableRawPointer(bitPattern: UInt(p.pointee.argument1)) { Heap.deallocate(payload) }
    }

    static func deliverQueueNotifications() {
        while let notification = MessageQueues.peekNotification() {
            var result: Int64 = -3
            if let target = ProcessManager.lookupProcess(notification.targetPID) {
                result = Signals.queueProcess(target, signal: notification.signal, sender: notification.senderPID,
                    code: -3, value: notification.value, senderUID: notification.senderUID)
            }
            if result == -11 { break }
            _ = MessageQueues.takeNotification()
            MessageQueues.releaseNotification(notification)
        }
    }
}
