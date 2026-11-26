extension Syscalls {
    static func scheduling(_ caller: UnsafeMutablePointer<UserProcess>, number: UInt64,
                           a: UInt64, b: UInt64, c: UInt64) -> Int64 {
        let value = Int32(truncatingIfNeeded: a)
        // The only implemented policy is SCHED_OTHER, with static priority 0.
        if number == 125 || number == 126 { return value == 0 ? 0 : -22 }
        if value < 0 { return -22 }
        guard let task = value == 0 ? caller : ProcessManager.lookupVisibleTask(caller, pid: value) else { return -3 }

        switch number {
        case 120: return 0 // sched_getscheduler
        case 121: // sched_getparam
            clear(4)
            return copyOut(caller, b, 4) ? 0 : -14
        case 118, 119: // sched_setparam and sched_setscheduler
            if number == 119 && Int32(truncatingIfNeeded: b) != 0 { return -22 }
            let address = number == 118 ? b : c
            guard VirtualMemory.copyIn(root: caller.pointee.root, user: address, kernel: buffer(), count: 4) else { return -14 }
            if buffer().load(as: Int32.self) != 0 { return -22 }
            let credentials = caller.pointee.credentials
            let target = task.pointee.credentials
            return credentials.has(LinuxCapability.systemNice) || credentials.effectiveUID == target.effectiveUID ||
                credentials.effectiveUID == target.realUID ? 0 : -1
        case 127: // sched_rr_get_interval reports the existing dispatch quantum.
            clear(16)
            buffer().storeBytes(of: Int64(Clock.schedulerQuantumNanoseconds), toByteOffset: 8, as: Int64.self)
            return copyOut(caller, b, 16) ? 0 : -14
        default: return -38
        }
    }

    static func clockQuery(_ caller: UnsafeMutablePointer<UserProcess>, id: Int32,
                           address: UInt64, resolution: Bool) -> Int64 {
        var seconds: UInt64 = 0
        var nanoseconds: UInt64
        if id == 0 || id == 1 || id == 7 {
            if resolution {
                nanoseconds = 1_000_000
            } else {
                let milliseconds = id == 0 ? Clock.realtimeMilliseconds() : Clock.milliseconds()
                seconds = milliseconds / 1000
                nanoseconds = milliseconds % 1000 * 1_000_000
            }
        } else {
            let frequency = Clock.ticksPerSecond()
            let thread: Bool
            let userOnly: Bool
            let target: UnsafeMutablePointer<UserProcess>
            if id == 2 || id == 3 {
                thread = id == 3
                userOnly = false
                target = caller
            } else if id < 0 && id & 3 != 3 {
                // Linux encodes CPU clock IDs with the inverted PID or TID.
                let pid = ~(id >> 3)
                thread = id & 4 != 0
                userOnly = id & 3 == 1
                let other = thread ? ProcessManager.lookupVisibleTask(caller, pid: pid) :
                    ProcessManager.lookupVisibleProcess(caller, pid: pid)
                guard let task = pid == 0 ? caller : other,
                      !thread || task.pointee.tgid == caller.pointee.tgid else { return -22 }
                target = task
            } else {
                return -22
            }
            if resolution {
                nanoseconds = (1_000_000_000 + frequency - 1) / frequency
            } else {
                let user = thread ? target.pointee.userTicks : target.pointee.shared?.pointee.userTicks ?? 0
                let system = thread ? target.pointee.systemTicks : target.pointee.shared?.pointee.systemTicks ?? 0
                let ticks = userOnly ? user : user &+ system
                seconds = ticks / frequency
                nanoseconds = (ticks % frequency) * 1_000_000_000 / frequency
            }
        }
        if resolution && address == 0 { return 0 }
        buffer().storeBytes(of: seconds, as: UInt64.self)
        buffer().storeBytes(of: nanoseconds, toByteOffset: 8, as: UInt64.self)
        return copyOut(caller, address, 16) ? 0 : -14
    }
}
