// AArch64 timerfd ABI marshaling.
extension Syscalls {
    private static func timerSpec(_ p: UnsafeMutablePointer<UserProcess>, address: UInt64)
        -> (value: (interval: UInt64, initial: UInt64)?, error: Int64) {
        guard VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: buffer(), count: 32) else { return (nil, -14) }
        func milliseconds(_ offset: Int) -> UInt64? {
            let seconds = buffer().load(fromByteOffset: offset, as: Int64.self)
            let nanos = buffer().load(fromByteOffset: offset + 8, as: Int64.self)
            guard seconds >= 0, nanos >= 0, nanos < 1_000_000_000,
                  UInt64(seconds) <= (UInt64.max - 1000) / 1000 else { return nil }
            return UInt64(seconds) * 1000 + (UInt64(nanos) + 999_999) / 1_000_000
        }
        guard let interval = milliseconds(0), let initial = milliseconds(16) else { return (nil, -22) }
        return ((interval, initial), 0)
    }

    private static func copyTimerSpec(_ p: UnsafeMutablePointer<UserProcess>, address: UInt64,
                                      interval: UInt64, remaining: UInt64) -> Bool {
        buffer().storeBytes(of: interval / 1000, as: UInt64.self)
        buffer().storeBytes(of: interval % 1000 * 1_000_000, toByteOffset: 8, as: UInt64.self)
        buffer().storeBytes(of: remaining / 1000, toByteOffset: 16, as: UInt64.self)
        buffer().storeBytes(of: remaining % 1000 * 1_000_000, toByteOffset: 24, as: UInt64.self)
        return copyOut(p, address, 32)
    }

    static func posixTimerOperation(_ p: UnsafeMutablePointer<UserProcess>, number: UInt64,
                                    id: Int32, b: UInt64, c: UInt64, d: UInt64) -> Int64 {
        let owner = p.pointee.tgid
        if number == 107 {
            if id != 0 && id != 1 && id != 7 { return id == 2 || id == 3 ? -95 : -22 }
            var signal: Int32 = 14
            var thread: Int32 = 0
            var value: UInt64? = nil
            if b != 0 {
                guard VirtualMemory.copyIn(root: p.pointee.root, user: b, kernel: buffer(), count: 64) else { return -14 }
                value = buffer().load(as: UInt64.self)
                signal = buffer().load(fromByteOffset: 8, as: Int32.self)
                let notification = buffer().load(fromByteOffset: 12, as: Int32.self)
                switch notification {
                case 0: break // SIGEV_SIGNAL
                case 1: signal = 0 // SIGEV_NONE
                case 4: // Linux SIGEV_THREAD_ID, used by libc dispatchers.
                    let tid = buffer().load(fromByteOffset: 16, as: Int32.self)
                    guard let target = ProcessManager.lookupVisibleTask(p, pid: tid),
                          target.pointee.tgid == owner, target.pointee.state != 2 else { return -22 }
                    thread = target.pointee.pid
                default: return -22
                }
                if notification != 1 && (signal < 1 || signal > 64) { return -22 }
            }
            guard valid(p, c, 4, write: true) else { return -14 }
            let created = POSIXTimers.create(owner: owner, clock: id, signal: signal, thread: thread, value: value)
            if created < 0 { return created }
            buffer().storeBytes(of: Int32(created), as: Int32.self)
            if copyOut(p, c, 4) { return 0 }
            POSIXTimers.remove(owner: owner, id: Int32(created))
            return -14
        }

        guard let timer = POSIXTimers.find(id, owner: owner) else { return -22 }
        switch number {
        case 108: return copyTimerSpec(p, address: b, interval: timer.pointee.interval, remaining: timer.pointee.remaining()) ? 0 : -14
        case 109: return Int64(timer.pointee.deliveredOverrun)
        case 110:
            if b & ~UInt64(1) != 0 { return -22 }
            let spec = timerSpec(p, address: c)
            guard let (interval, initial) = spec.value else { return spec.error }
            var deadline = initial
            if b == 0 && initial != 0 {
                let (relative, overflow) = timer.pointee.now().addingReportingOverflow(initial)
                if overflow { return -75 }
                deadline = relative
            }
            if d != 0 && !copyTimerSpec(p, address: d, interval: timer.pointee.interval, remaining: timer.pointee.remaining()) { return -14 }
            timer.pointee.interval = interval
            timer.pointee.deadline = deadline
            return 0
        case 111:
            POSIXTimers.remove(owner: owner, id: id)
            return 0
        default: return -38
        }
    }

    static func timerOperation(_ p: UnsafeMutablePointer<UserProcess>, number: UInt64,
                               descriptor: Int32, flags: UInt64, newAddress: UInt64, oldAddress: UInt64) -> Int64 {
        guard let files = p.pointee.context else { return -9 }
        if number == 85 { return POSIXVFS.timerCreate(files, clock: descriptor, flags: UInt32(truncatingIfNeeded: flags)) }
        if number == 87 {
            guard valid(p, flags, 32, write: true) else { return -14 }
            let result = POSIXVFS.timerGet(files, fd: descriptor, value: buffer())
            return result == 0 && !copyOut(p, flags, 32) ? -14 : result
        }
        if flags & ~UInt64(1) != 0 { return -22 }
        guard oldAddress == 0 || valid(p, oldAddress, 32, write: true) else { return -14 }
        let spec = timerSpec(p, address: newAddress)
        guard let (interval, initial) = spec.value else { return spec.error }
        let result = POSIXVFS.timerSet(files, fd: descriptor, flags: UInt32(flags), initial: initial,
            interval: interval, oldValue: oldAddress == 0 ? nil : buffer())
        return result == 0 && oldAddress != 0 && !copyOut(p, oldAddress, 32) ? -14 : result
    }
}
