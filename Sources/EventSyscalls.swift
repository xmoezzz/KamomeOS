// AArch64 select/epoll marshaling. Input fd sets are retained in continuations;
// zero-result retries must not erase the caller's interest set.
extension Syscalls {
    private static func selectMask(_ p: UnsafeMutablePointer<UserProcess>, address: UInt64, count: Int) -> (SelectFDSet, Int64) {
        if address == 0 || count == 0 { return (SelectFDSet(), 0) }
        let bytes = ((count + 63) / 64) * 8
        guard valid(p, address, bytes, write: true),
              VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: buffer(), count: bytes) else { return (SelectFDSet(), -14) }
        guard let result = SelectFDSet.decode(UnsafeRawPointer(buffer()), count: count,
            maximum: POSIXVFS.maximumDescriptors) else { return (SelectFDSet(), -9) }
        return (result, 0)
    }
    static func selectBegin(_ p: UnsafeMutablePointer<UserProcess>, count: UInt64, readers: UInt64,
                            writers: UInt64, exceptions: UInt64, timeout: UInt64, maskArgument: UInt64) -> Int64? {
        guard count <= 1024 else { return -22 }
        let (readMask, readError) = selectMask(p, address: readers, count: Int(count)); if readError != 0 { return readError }
        let (writeMask, writeError) = selectMask(p, address: writers, count: Int(count)); if writeError != 0 { return writeError }
        let (exceptMask, exceptError) = selectMask(p, address: exceptions, count: Int(count)); if exceptError != 0 { return exceptError }
        var deadline = UInt64.max
        if timeout != 0 {
            guard valid(p, timeout, 16, write: false) else { return -14 }
            guard let interval = duration(p, timeout) else { return -22 }
            deadline = relativeDeadline(interval)
        }
        var maskAddress: UInt64 = 0, maskSize: UInt64 = 0
        if maskArgument != 0 {
            guard VirtualMemory.copyIn(root: p.pointee.root, user: maskArgument, kernel: buffer(), count: 16) else { return -14 }
            maskAddress = buffer().load(as: UInt64.self); maskSize = buffer().load(fromByteOffset: 8, as: UInt64.self)
        }
        let masked = Signals.beginWaitMask(p, address: maskAddress, size: maskSize)
        if masked < 0 { return masked }
        let result = selectReady(p, count: Int(count), readers: readers, writers: writers, exceptions: exceptions,
            readMask: readMask, writeMask: writeMask, exceptMask: exceptMask, timeout: false)
        if result != -11 { Signals.endWaitMask(p); return result }
        p.pointee.selectReaders = readMask
        p.pointee.selectWriters = writeMask
        p.pointee.selectExceptions = exceptMask
        if Signals.hasDeliverable(p) {
            ProcessManager.block(p, kind: .pselect, a: count, b: readers, c: writers, d: exceptions,
                deadline: deadline)
            return nil
        }
        if Clock.milliseconds() >= deadline {
            let timed = selectReady(p, count: Int(count), readers: readers, writers: writers, exceptions: exceptions,
                readMask: readMask, writeMask: writeMask, exceptMask: exceptMask, timeout: true)
            Signals.endWaitMask(p); return timed
        }
        ProcessManager.block(p, kind: .pselect, a: count, b: readers, c: writers, d: exceptions,
            deadline: deadline)
        return nil
    }
    private static func selectReady(_ p: UnsafeMutablePointer<UserProcess>, count: Int,
        readers: UInt64, writers: UInt64, exceptions: UInt64,
        readMask: SelectFDSet, writeMask: SelectFDSet, exceptMask: SelectFDSet, timeout: Bool) -> Int64 {
        guard let files = p.pointee.context else { return -9 }
        var ready: Int64 = 0
        var reads = SelectFDSet(), writes = SelectFDSet(), excepts = SelectFDSet()
        for fd in 0..<min(count, POSIXVFS.maximumDescriptors) {
            let read = readMask.contains(fd), write = writeMask.contains(fd), exception = exceptMask.contains(fd)
            if !read && !write && !exception { continue }
            var interest: Int16 = 0
            if read { interest |= 1 }
            if write { interest |= 4 }
            if exception { interest |= 2 }
            let events = POSIXVFS.poll(files, fd: Int32(fd), events: interest)
            if events & 32 != 0 { return -9 }
            if read && events & (1 | 8 | 16) != 0 { reads.insert(fd); ready += 1 }
            if write && events & (4 | 8) != 0 { writes.insert(fd); ready += 1 }
            if exception && events & 2 != 0 { excepts.insert(fd); ready += 1 }
        }
        if ready == 0 && !timeout { return -11 }
        let bytes = ((count + 63) / 64) * 8
        for address in [readers, writers, exceptions] where address != 0 {
            if !valid(p, address, bytes, write: true) { return -14 }
        }
        func output(_ address: UInt64, _ mask: SelectFDSet) -> Bool {
            if address == 0 || bytes == 0 { return true }
            mask.encode(buffer(), count: count)
            return copyOut(p, address, bytes)
        }
        return output(readers, reads) && output(writers, writes) && output(exceptions, excepts) ? ready : -14
    }
    static func resumePselect(_ p: UnsafeMutablePointer<UserProcess>) -> Int64 {
        selectReady(p, count: Int(p.pointee.argument0), readers: p.pointee.argument1,
            writers: p.pointee.argument2, exceptions: p.pointee.argument3,
            readMask: p.pointee.selectReaders, writeMask: p.pointee.selectWriters, exceptMask: p.pointee.selectExceptions,
            timeout: Clock.milliseconds() >= p.pointee.deadline)
    }
    static func epollControl(_ p: UnsafeMutablePointer<UserProcess>, descriptor: Int32,
                            operation: Int32, target: Int32, event: UInt64) -> Int64 {
        guard let files = p.pointee.context else { return -9 }
        var events: UInt32 = 0, data: UInt64 = 0
        if operation != 2 {
            guard VirtualMemory.copyIn(root: p.pointee.root, user: event, kernel: buffer(), count: 16) else { return -14 }
            events = buffer().load(as: UInt32.self); data = buffer().load(fromByteOffset: 8, as: UInt64.self)
        }
        return POSIXVFS.epollControl(files, epfd: descriptor, operation: operation, fd: target, events: events, data: data)
    }
    private static func epollReady(_ p: UnsafeMutablePointer<UserProcess>, descriptor: Int32,
                                   events: UInt64, count: UInt64, expired: Bool) -> Int64 {
        guard count > 0, count <= UInt64(ioBytes / 16), let files = p.pointee.context else { return -22 }
        guard valid(p, events, Int(count) * 16, write: true) else { return -14 }
        let result = POSIXVFS.epollWait(files, epfd: descriptor, maxEvents: Int(count), buffer: buffer())
        if result > 0 && !copyOut(p, events, Int(result) * 16) { return -14 }
        return result == 0 && !expired ? -11 : result
    }
    static func epollBegin(_ p: UnsafeMutablePointer<UserProcess>, descriptor: UInt64, events: UInt64,
                           count: UInt64, timeout: UInt64, mask: UInt64, maskSize: UInt64, time64: Bool) -> Int64? {
        var deadline = UInt64.max
        if time64 {
            if timeout != 0 {
                guard valid(p, timeout, 16, write: false) else { return -14 }
                guard let interval = duration(p, timeout) else { return -22 }
                deadline = relativeDeadline(interval)
            }
        } else {
            let ms = Int32(truncatingIfNeeded: timeout)
            if ms >= 0 { deadline = relativeDeadline(UInt64(ms)) }
        }
        let masked = Signals.beginWaitMask(p, address: mask, size: maskSize)
        if masked < 0 { return masked }
        let result = epollReady(p, descriptor: Int32(truncatingIfNeeded: descriptor), events: events, count: count, expired: false)
        if result != -11 { Signals.endWaitMask(p); return result }
        if Signals.hasDeliverable(p) {
            ProcessManager.block(p, kind: .epoll, a: descriptor, b: events, c: count, deadline: deadline)
            return nil
        }
        if Clock.milliseconds() >= deadline { Signals.endWaitMask(p); return 0 }
        ProcessManager.block(p, kind: .epoll, a: descriptor, b: events, c: count, deadline: deadline)
        return nil
    }
    static func resumeEpoll(_ p: UnsafeMutablePointer<UserProcess>) -> Int64 {
        epollReady(p, descriptor: Int32(truncatingIfNeeded: p.pointee.argument0), events: p.pointee.argument1,
            count: p.pointee.argument2, expired: Clock.milliseconds() >= p.pointee.deadline)
    }
}
