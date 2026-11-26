// SMP preemptive kernel and EL0 threads. User code executes concurrently on up
// to four CPUs; a recursive big-kernel lock serializes shared Swift kernel
// state while preserving the existing IRQ-guarded invariants. Every CPU has a
// dedicated exception stack and every saved context is an 800-byte IRQ frame.
enum Clock {
    static let schedulerFrequency: UInt64 = 200
    static let schedulerQuantumNanoseconds = 1_000_000_000 / schedulerFrequency
    private static var origin: UInt64 = 0
    private static var frequency: UInt64 = 1
    private static var realtimeOrigin: Int64 = 0
    private static var realtimeSampleSecond: UInt64 = 0

    static func initialize() {
        frequency = arch_frequency()
        if frequency < 200 { panic("generic timer frequency is too low") }
        origin = arch_counter()
        // QEMU virt exposes its PL031 RTC data register at this MMIO address.
        // The guest counter supplies fractions between RTC samples.
        realtimeOrigin = Int64(mmio_read32(0x09010000)) * 1000
    }

    static func milliseconds() -> UInt64 {
        let ticks = arch_counter() &- origin
        return (ticks / frequency) * 1000 + (ticks % frequency) * 1000 / frequency
    }

    static func ticksPerSecond() -> UInt64 { frequency }
    static func elapsedTicks() -> UInt64 { arch_counter() &- origin }
    static func realtimeMilliseconds() -> UInt64 {
        let elapsed = milliseconds()
        let second = elapsed / 1000
        if second != realtimeSampleSecond {
            realtimeSampleSecond = second
            let rtc = Int64(mmio_read32(0x09010000))
            let expected = realtimeOrigin / 1000 + Int64(second)
            // Ignore rounding at ordinary second boundaries. A restored VM
            // can have paused virtual time while the host RTC kept running.
            if abs(rtc - expected) > 1 { realtimeOrigin = (rtc - Int64(second)) * 1000 }
        }
        return UInt64(max(0, realtimeOrigin + Int64(elapsed)))
    }
}

typealias ThreadEntry = @convention(c) (UnsafeMutableRawPointer?) -> Int32

private enum ThreadState: UInt64 {
    case free, ready, running, sleeping, joining, mutex, syscall, stopped, finished
}

private struct ThreadRecord {
    var context: UInt64 = 0
    var stack: UnsafeMutableRawPointer? = nil
    var id: UInt64 = 0
    var state: ThreadState = .free
    var name: StaticString = ""
    var entry: ThreadEntry? = nil
    var argument: UnsafeMutableRawPointer? = nil
    var detached = false
    var killable = false
    var wakeAt: UInt64 = 0
    var switches: UInt64 = 0
    var preemptions: UInt64 = 0
    var work: UInt64 = 0
    var checksum: UInt64 = 0
    var period: UInt64 = 0
    var count: UInt64 = 0
    var waitingFor: UInt64 = 0
    var joiner: UInt64 = 0
    var waitingMutex: UInt64 = 0
    var waitSequence: UInt64 = 0
    var heldMutexes: UInt64 = 0
    var exitCode: Int32 = 0
    var userPID: Int32 = 0
    var addressSpace: UInt64 = 0
    var userTLS: UInt64 = 0
    var runningCPU: Int32 = -1
}

private struct SchedulerCPU {
    var current: Int32 = -1
    var dispatchCounter: UInt64 = 0
    var kernelCounter: UInt64 = 0
    var inKernel = true
    var outgoingTID: Int32 = 0
    var outgoingVoluntary = false
}

enum Scheduler {
    static let maximumCPUs = 4
    private static let capacity = 128
    private static let stackBytes = 32768
    private static let frameBytes = 800
    private static let canary: UInt64 = 0x53574946544F5321
    private static var records: UnsafeMutablePointer<ThreadRecord>? = nil
    private static var cpus: UnsafeMutablePointer<SchedulerCPU>? = nil
    private static var cursor = maximumCPUs
    private static var nextID: UInt64 = 1
    private static var waitSerial: UInt64 = 1
    private static var ticks: UInt64 = 0
    private static var loadOne: UInt64 = 0
    private static var loadFive: UInt64 = 0
    private static var loadFifteen: UInt64 = 0
    private static var nextLoadSample: UInt64 = 5000

    @inline(__always)
    private static func cpuIndex() -> Int {
        let cpu = Int(arch_cpu_id())
        if cpu < 0 || cpu >= maximumCPUs { panic("CPU index outside scheduler range") }
        return cpu
    }

    @inline(__always)
    private static func currentSlotLocked() -> Int {
        guard let cpus else { return -1 }
        return Int(cpus[cpuIndex()].current)
    }

    static func onlineCPUCount() -> Int { Int(arch_online_cpu_count()) }
    static func currentCPU() -> Int { cpuIndex() }

    // The first SMP release keeps a user address space on at most one CPU at
    // a time.  Different processes and kernel threads still execute in true
    // parallel; this preserves the existing process teardown invariants while
    // the pthread teardown path is made fully remote-safe in a later release.
    private static func addressSpaceRunningElsewhere(_ root: UInt64, cpu: Int) -> Bool {
        guard root != 0, root != VirtualMemory.kernelRoot, let records else { return false }
        for i in maximumCPUs..<capacity where records[i].addressSpace == root &&
            records[i].runningCPU >= 0 && Int(records[i].runningCPU) != cpu { return true }
        return false
    }

    static func addressSpaceRunsOnOtherCPU(_ root: UInt64) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        return addressSpaceRunningElsewhere(root, cpu: cpuIndex())
    }

    static func activeTaskCount() -> Int {
        guard let records else { return 0 }
        var total = 0
        for i in maximumCPUs..<capacity where records[i].state != .free && records[i].state != .finished { total += 1 }
        return total
    }

    static func measuredLoads() -> (UInt64, UInt64, UInt64) {
        (loadOne << 5, loadFive << 5, loadFifteen << 5) // Linux sysinfo uses 16 fractional bits.
    }

    private static func sampleLoad() {
        let now = Clock.milliseconds()
        guard now >= nextLoadSample, let records else { return }
        var active: UInt64 = 0
        for i in maximumCPUs..<capacity where records[i].state == .ready || records[i].state == .running { active += 2048 }
        func smooth(_ old: UInt64, _ factor: UInt64) -> UInt64 {
            (old * factor + active * (2048 - factor) + (active >= old ? 2047 : 0)) / 2048
        }
        // Exponential averages sampled every five seconds, using eleven
        // fractional bits and decay constants for one, five and fifteen min.
        while now >= nextLoadSample {
            loadOne = smooth(loadOne, 1884); loadFive = smooth(loadFive, 2014); loadFifteen = smooth(loadFifteen, 2037)
            nextLoadSample += 5000
        }
    }

    static func enterKernel() {
        guard let cpus else { return }
        let cpu = cpuIndex()
        if cpus[cpu].inKernel { return }
        let current = Int(cpus[cpu].current)
        let now = arch_counter()
        if current >= 0, let records, records[current].userPID > 0 {
            ProcessManager.account(tid: records[current].userPID, ticks: now &- cpus[cpu].dispatchCounter, kernel: false)
        }
        cpus[cpu].kernelCounter = now
        cpus[cpu].inKernel = true
    }

    private static func accountKernel() {
        guard let cpus else { return }
        let cpu = cpuIndex()
        let current = Int(cpus[cpu].current)
        let now = arch_counter()
        if current >= 0, let records, records[current].userPID > 0 {
            ProcessManager.account(tid: records[current].userPID, ticks: now &- cpus[cpu].kernelCounter, kernel: true)
        }
        cpus[cpu].kernelCounter = now
    }

    static func initialize() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard records == nil,
              let memory = Heap.allocate(byteCount: MemoryLayout<ThreadRecord>.stride * capacity),
              let cpuMemory = Heap.allocate(byteCount: MemoryLayout<SchedulerCPU>.stride * maximumCPUs) else { return false }
        let table = memory.bindMemory(to: ThreadRecord.self, capacity: capacity)
        for i in 0..<capacity { table.advanced(by: i).initialize(to: ThreadRecord()) }
        records = table
        cpus = cpuMemory.bindMemory(to: SchedulerCPU.self, capacity: maximumCPUs)
        cpus!.initialize(repeating: SchedulerCPU(), count: maximumCPUs)
        // Each CPU owns a permanent idle context; idle stacks are never shared.
        for cpu in 0..<maximumCPUs {
            guard let stack = makeStack() else { return false }
            table[cpu].context = stack.1
            table[cpu].stack = stack.0
            table[cpu].id = 0
            table[cpu].state = .ready
            table[cpu].name = "idle"
            table[cpu].entry = idleThread
            table[cpu].detached = true
            table[cpu].runningCPU = -1
        }
        return true
    }

    private static func makeStack() -> (UnsafeMutableRawPointer, UInt64)? {
        guard let stack = Heap.allocate(byteCount: stackBytes, alignment: 16) else { return nil }
        stack.storeBytes(of: canary, as: UInt64.self)
        stack.storeBytes(of: ~canary, toByteOffset: 8, as: UInt64.self)
        let frame = stack.advanced(by: stackBytes - frameBytes)
        for offset in 0..<frameBytes { frame.storeBytes(of: UInt8(0), toByteOffset: offset, as: UInt8.self) }
        let entry: @convention(c) () -> Void = threadTrampoline
        frame.storeBytes(of: unsafeBitCast(entry, to: UInt64.self), toByteOffset: 248, as: UInt64.self)
        // EL1h, IRQ enabled, Debug/SError/FIQ masked. ERET restores this PSTATE.
        frame.storeBytes(of: UInt64(0x345), toByteOffset: 256, as: UInt64.self)
        return (stack, UInt64(UInt(bitPattern: frame)))
    }

    private static func find(_ id: UInt64) -> Int? {
        guard let records else { return nil }
        for i in 0..<capacity where records[i].state != .free && records[i].id == id { return i }
        return nil
    }

    static func spawn(name: StaticString, entry: ThreadEntry, argument: UnsafeMutableRawPointer?,
                      detached: Bool = false, killable: Bool = false,
                      period: UInt64 = 0, count: UInt64 = 0) -> Int? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let records, nextID < UInt64(Int.max) else { return nil }
        for slot in maximumCPUs..<capacity where records[slot].state == .free {
            guard let stack = makeStack() else { return nil }
            var record = ThreadRecord()
            record.context = stack.1
            record.stack = stack.0
            record.id = nextID
            record.state = .ready
            record.name = name
            record.entry = entry
            record.argument = argument
            record.detached = detached
            record.killable = killable
            record.period = period
            record.count = count
            records[slot] = record
            nextID += 1
            return Int(record.id)
        }
        return nil
    }

    static func spawnUser(pid: Int32, root: UInt64, entry: UInt64, stack userStack: UInt64,
                          copiedFrame: UnsafeRawPointer? = nil) -> Int? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard pid > 0, root != 0, root != VirtualMemory.kernelRoot,
              let records, nextID < UInt64(Int.max) else { return nil }
        for slot in maximumCPUs..<capacity where records[slot].state == .free {
            guard let stack = makeStack() else { return nil }
            let frame = UnsafeMutableRawPointer(bitPattern: UInt(stack.1))!
            if let copiedFrame {
                // Fork preserves registers, SIMD, condition flags and SP_EL0.
                // Only an already-saved EL0 context may enter this path.
                if copiedFrame.load(fromByteOffset: 256, as: UInt64.self) & 15 != 0 {
                    Heap.deallocate(stack.0)
                    return nil
                }
                frame.copyMemory(from: copiedFrame, byteCount: frameBytes)
            } else {
                frame.storeBytes(of: entry, toByteOffset: 248, as: UInt64.self)
                frame.storeBytes(of: UInt64(0x340), toByteOffset: 256, as: UInt64.self)
                frame.storeBytes(of: userStack, toByteOffset: 280, as: UInt64.self)
            }
            var record = ThreadRecord()
            record.context = stack.1
            record.stack = stack.0
            record.id = nextID
            record.state = .ready
            record.name = "user"
            record.detached = true
            record.userPID = pid
            record.addressSpace = root
            record.userTLS = copiedFrame == nil ? 0 : arch_read_tpidr_el0()
            records[slot] = record
            nextID += 1
            return Int(record.id)
        }
        return nil
    }

    static func userContext(thread: Int) -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard thread > 0, let records, let slot = find(UInt64(thread)),
              records[slot].userPID > 0, records[slot].state != .finished else {
            panic("invalid user thread context")
        }
        return records[slot].context
    }

    static func currentProcessID() -> Int32 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let current = currentSlotLocked()
        guard current >= 0, let records else { return 0 }
        return records[current].userPID
    }

    // These transitions do not issue a scheduling SVC: their callers already
    // run on the shared exception stack and will return through schedule().
    static func blockUser(thread: Int) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard thread > 0, let records, let slot = find(UInt64(thread)),
              records[slot].userPID > 0, records[slot].state != .finished else {
            panic("invalid user block")
        }
        records[slot].state = .syscall
        records[slot].runningCPU = -1
    }

    static func wakeUser(thread: Int) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard thread > 0, let records, let slot = find(UInt64(thread)),
              records[slot].userPID > 0, records[slot].state == .syscall else { return }
        records[slot].state = .ready
    }

    static func stopUser(thread: Int) {
        guard thread > 0, let records, let slot = find(UInt64(thread)), records[slot].userPID > 0 else { return }
        records[slot].state = .stopped
        records[slot].runningCPU = -1
    }

    static func resumeUser(thread: Int, blocked: Bool) {
        guard thread > 0, let records, let slot = find(UInt64(thread)), records[slot].userPID > 0,
              records[slot].state == .stopped else { return }
        records[slot].state = blocked ? .syscall : .ready
    }

    static func finishUser(thread: Int) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard thread > 0, let records, let slot = find(UInt64(thread)),
              records[slot].userPID > 0 else { panic("invalid user exit") }
        records[slot].addressSpace = VirtualMemory.kernelRoot
        records[slot].userTLS = 0
        let current = currentSlotLocked()
        if slot == current { arch_write_tpidr_el0(0) }
        records[slot].state = .finished
        records[slot].runningCPU = -1
        // retireFinished() owns stack reclamation; process zombies own no stack.
    }

    static func changeUserRoot(thread: Int, root: UInt64) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard thread > 0, root != 0, root != VirtualMemory.kernelRoot,
              let records, let slot = find(UInt64(thread)), records[slot].userPID > 0,
              records[slot].state != .finished else { panic("invalid user exec") }
        records[slot].addressSpace = root
        records[slot].userTLS = 0
        let current = currentSlotLocked()
        if slot == current { arch_write_tpidr_el0(0) }
    }

    static func changeUserIdentity(thread: Int, tid: Int32, tls: UInt64? = nil) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard tid > 0, let records, let slot = find(UInt64(thread)),
              records[slot].userPID > 0, records[slot].state != .finished else {
            panic("invalid user thread identity")
        }
        records[slot].userPID = tid
        if let tls {
            records[slot].userTLS = tls
            let current = currentSlotLocked()
            if slot == current { arch_write_tpidr_el0(tls) }
        }
    }

    static func startShell() -> Bool {
        spawn(name: "shell", entry: shellThread, argument: nil, detached: true) != nil
    }

    static func spawnDemo(periodMilliseconds: UInt64, count: UInt64) -> Int? {
        guard periodMilliseconds >= 1, periodMilliseconds <= 60000, count >= 1, count <= 1000 else { return nil }
        return spawn(name: "demo", entry: demoThread, argument: nil, detached: true,
                     killable: true, period: periodMilliseconds, count: count)
    }

    static func spawnBurn(milliseconds: UInt64) -> Int? {
        guard milliseconds >= 1, milliseconds <= 60000 else { return nil }
        return spawn(name: "burn", entry: burnThread, argument: nil, killable: true, period: milliseconds)
    }

    static func kill(id: Int) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let current = currentSlotLocked()
        guard id > 0, let records, let slot = find(UInt64(id)), slot != current,
              records[slot].killable, records[slot].heldMutexes == 0,
              records[slot].state != .finished, records[slot].state != .running else { return false }
        // Only the built-in demo/burn entries are killable. They hold no external
        // resources at a preemptible point; generic kernel threads are protected.
        records[slot].exitCode = -1
        records[slot].state = .finished
        return true
    }

    private static func checkStack(_ thread: ThreadRecord) {
        guard let stack = thread.stack,
              stack.load(as: UInt64.self) == canary,
              stack.load(fromByteOffset: 8, as: UInt64.self) == ~canary else { panic("thread stack corrupted") }
        let lower = UInt64(UInt(bitPattern: stack)) + 16
        let upper = UInt64(UInt(bitPattern: stack)) + UInt64(stackBytes - frameBytes)
        guard thread.context >= lower, thread.context <= upper,
              thread.context & 15 == 0 else { panic("thread context outside stack") }
    }

    private static func releaseStack(_ slot: Int) {
        guard let records, let stack = records[slot].stack else { return }
        checkStack(records[slot])
        Heap.deallocate(stack)
        records[slot].stack = nil
        records[slot].context = 0
    }

    private static func retireFinished() {
        guard let records else { return }
        for i in maximumCPUs..<capacity where records[i].state == .finished && records[i].runningCPU < 0 {
            // Only contexts no longer executing on any CPU can be reclaimed.
            // schedule() clears runningCPU after it has switched to the per-CPU IRQ stack.
            releaseStack(i)
            if records[i].joiner != 0, let waiter = find(records[i].joiner),
               records[waiter].state == .joining, records[waiter].waitingFor == records[i].id {
                records[waiter].state = .ready
            }
            if records[i].detached { records[i] = ThreadRecord() }
        }
    }

    private static func selectNext() -> UInt64 {
        guard let records, let cpus else { panic("scheduler not initialized") }
        let cpu = cpuIndex()
        let now = Clock.milliseconds()
        for i in maximumCPUs..<capacity where records[i].state == .sleeping && now >= records[i].wakeAt {
            records[i].state = .ready
        }
        while true {
            var selected = cpu
            for _ in maximumCPUs..<capacity {
                let candidate = cursor
                cursor += 1
                if cursor == capacity { cursor = maximumCPUs }
                if records[candidate].state == .ready && records[candidate].runningCPU < 0 {
                    let root = records[candidate].addressSpace
                    if records[candidate].userPID > 0 && addressSpaceRunningElsewhere(root, cpu: cpu) { continue }
                    selected = candidate
                    break
                }
            }
            checkStack(records[selected])
            cpus[cpu].current = Int32(selected)
            if records[selected].userPID > 0, let process = ProcessManager.lookup(records[selected].userPID) {
                process.pointee.frame = records[selected].context
                switch Signals.prepareReturn(process, frame: records[selected].context) {
                case .terminate(let signal):
                    ProcessManager.finish(process, status: signal)
                    retireFinished()
                    continue
                case .stop(let signal):
                    ProcessManager.stop(process, signal: signal)
                    continue
                case .none, .handler: break
                }
            }
            records[selected].state = .running
            records[selected].runningCPU = Int32(cpu)
            records[selected].switches &+= 1
            if cpus[cpu].outgoingTID > 0 && cpus[cpu].outgoingTID != records[selected].userPID,
               let outgoing = ProcessManager.lookup(cpus[cpu].outgoingTID), let shared = outgoing.pointee.shared {
                if cpus[cpu].outgoingVoluntary { shared.pointee.voluntarySwitches &+= 1 }
                else { shared.pointee.involuntarySwitches &+= 1 }
            }
            cpus[cpu].outgoingTID = 0
            // Cleanup may have temporarily switched to the kernel root.
            let root = records[selected].addressSpace
            VirtualMemory.activate(root: root == 0 ? VirtualMemory.kernelRoot : root)
            arch_write_tpidr_el0(records[selected].userPID == 0 ? 0 : records[selected].userTLS)
            cpus[cpu].dispatchCounter = arch_counter()
            cpus[cpu].inKernel = false
            return records[selected].context
        }
    }

    // A successfully repaired EL0 anonymous demand fault need not yield. This
    // is deliberately not the syscall return path: blocking, exec, exit, yield,
    // OOM recovery and all signal-return work retain the full scheduler path.
    // Called only on the exception stack after enterKernel(), with IRQs masked.
    static func tryResumeCurrentUser(_ process: UnsafeMutablePointer<UserProcess>,
                                     frame: UInt64) -> UInt64? {
        guard let cpus else { return nil }
        let cpu = cpuIndex()
        let current = Int(cpus[cpu].current)
        guard cpus[cpu].inKernel, current >= maximumCPUs, let records,
              records[current].state == .running,
              process.pointee.state == 1, process.pointee.pending == .none,
              process.pointee.thread > 0,
              records[current].id == UInt64(process.pointee.thread),
              records[current].userPID == process.pointee.pid,
              records[current].addressSpace == process.pointee.root,
              process.pointee.root != 0, process.pointee.root != VirtualMemory.kernelRoot,
              process.pointee.frame == frame, frame != 0, frame & 15 == 0,
              let signals = process.pointee.signals, !signals.pointee.suspendActive else { return nil }
        records[current].context = frame
        checkStack(records[current])
        // The assembly restore must resume AArch64 EL0 with timer IRQs enabled.
        let saved = UnsafeRawPointer(bitPattern: UInt(frame))!
        let pstate = saved.load(fromByteOffset: 256, as: UInt64.self)
        guard pstate & 31 == 0, pstate & 0x80 == 0 else { return nil }
        // Reuse the existing shared-signal claims/masks/ignored-signal rules.
        // Deliverable signals go through selectNext/prepareReturn unchanged.
        if Signals.hasDeliverable(process) { return nil }
        records[current].userTLS = arch_read_tpidr_el0()
        // handleDemandFault does not switch roots. Retain the idempotent check
        // so this epilogue never relies on a temporary root being restored later.
        VirtualMemory.activate(root: records[current].addressSpace)
        accountKernel()
        cpus[cpu].dispatchCounter = arch_counter()
        cpus[cpu].inKernel = false
        // Do not move the round-robin cursor, count a switch or rearm the timer.
        // A pending hardware tick still enters schedule(reason: 0) after ERET.
        return frame
    }

    // Called only on the IRQ/SVC stack with IRQs masked by exception entry.
    static func schedule(frame: UInt64, reason: UInt64) -> UInt64 {
        guard let cpus else { panic("scheduler not initialized") }
        let cpu = cpuIndex()
        let current = Int(cpus[cpu].current)
        guard current >= 0, let records else { panic("exception before thread start") }
        enterKernel()
        cpus[cpu].outgoingTID = records[current].userPID
        cpus[cpu].outgoingVoluntary = reason != 0
        records[current].context = frame
        if records[current].userPID > 0 && records[current].state != .finished {
            records[current].userTLS = arch_read_tpidr_el0()
        }
        if reason == 0 {
            ticks &+= 1
            if current >= maximumCPUs { records[current].preemptions &+= 1 }
        }
        // We are now on this CPU's dedicated exception stack.  The outgoing
        // thread's kernel/user stack is no longer live, so finished contexts may
        // safely be reclaimed by retireFinished().
        records[current].runningCPU = -1
        if records[current].state == .running {
            records[current].state = .ready
        }
        retireFinished()
        TTY.service()
        GraphicsDevices.service()
        POSIXVFS.refreshEvents()
        ProcessManager.poll()
        sampleLoad()
        accountKernel()
        return selectNext()
    }

    static func run() -> Never {
        let irq = arch_irq_save()
        let first = selectNext()
        arch_irq_restore(irq)
        arch_timer_init(Clock.ticksPerSecond() / Clock.schedulerFrequency)
        arch_start_first(first)
    }

    static func runSecondary() -> Never {
        let irq = arch_irq_save()
        let first = selectNext()
        arch_irq_restore(irq)
        arch_timer_init(Clock.ticksPerSecond() / Clock.schedulerFrequency)
        arch_start_first(first)
    }

    static func yield() {
        let irq = arch_irq_save()
        let current = currentSlotLocked()
        guard current >= 0, let records else { panic("yield outside a thread") }
        records[current].state = .ready
        // schedule() clears runningCPU after the SVC has switched stacks.
        arch_reschedule()
        arch_irq_restore(irq)
    }

    static func sleep(milliseconds: UInt64) {
        let irq = arch_irq_save()
        let current = currentSlotLocked()
        guard current >= maximumCPUs, let records else { panic("sleep outside a worker thread") }
        let sum = Clock.milliseconds().addingReportingOverflow(milliseconds)
        records[current].wakeAt = sum.overflow ? UInt64.max : sum.partialValue
        records[current].state = milliseconds == 0 ? .ready : .sleeping
        arch_reschedule()
        arch_irq_restore(irq)
    }

    static func exit(code: Int32) -> Never {
        let irq = arch_irq_save()
        let current = currentSlotLocked()
        guard current >= maximumCPUs, let records else { panic("invalid thread exit") }
        guard records[current].heldMutexes == 0 else { panic("thread exited while owning a mutex") }
        records[current].exitCode = code
        records[current].state = .finished
        // Keep runningCPU set until the scheduling SVC has moved execution to
        // the per-CPU IRQ stack.  Otherwise another CPU could reclaim this stack
        // while this very function is still using it.
        arch_reschedule()
        arch_irq_restore(irq)
        panic("finished thread resumed")
    }

    static func join(id: Int) -> Int32? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let current = currentSlotLocked()
        guard current >= maximumCPUs, id > 0, let records, let target = find(UInt64(id)), target != current,
              !records[target].detached else { return nil }
        let caller = records[current].id
        if records[target].joiner != 0 && records[target].joiner != caller { return nil }
        // Reject a cycle through join dependencies before blocking.
        var dependency = target
        for _ in 0..<capacity {
            if records[dependency].state != .joining { break }
            if records[dependency].waitingFor == caller { return nil }
            guard let next = find(records[dependency].waitingFor) else { return nil }
            dependency = next
        }
        records[target].joiner = caller
        if records[target].state != .finished {
            records[current].waitingFor = UInt64(id)
            records[current].state = .joining
            // Keep ownership until the scheduling SVC reaches the exception stack.
            arch_reschedule()
        }
        guard records[target].id == UInt64(id), records[target].state == .finished,
              records[target].joiner == caller else { panic("join completion corrupted") }
        let code = records[target].exitCode
        releaseStack(target)
        records[target] = ThreadRecord()
        records[current].waitingFor = 0
        return code
    }

    static func currentID() -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        return currentIDLocked()
    }

    static func currentIDLocked() -> UInt64 {
        let current = currentSlotLocked()
        guard current >= maximumCPUs, let records else { panic("operation requires a worker thread") }
        return records[current].id
    }

    static func ticksCount() -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        return ticks
    }

    static func currentPreemptions() -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let current = currentSlotLocked()
        guard current >= maximumCPUs, let records else { return 0 }
        return records[current].preemptions
    }

    static func recordWork(_ work: UInt64, checksum: UInt64) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let current = currentSlotLocked()
        guard current >= maximumCPUs, let records else { return }
        records[current].work = work
        records[current].checksum = checksum
    }

    static func parameters() -> (UInt64, UInt64, UInt64) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let current = currentSlotLocked()
        guard current >= maximumCPUs, let records else { panic("thread parameters unavailable") }
        return (records[current].id, records[current].period, records[current].count)
    }

    static func enterCurrent() -> Never {
        let irq = arch_irq_save()
        let current = currentSlotLocked()
        guard current >= 0, let records, let entry = records[current].entry else { panic("missing thread entry") }
        let argument = records[current].argument
        arch_irq_restore(irq)
        let code = entry(argument)
        exit(code: code)
    }

    // Mutex helpers require the caller to hold an IRQ guard. Storage is always
    // pointer-owned; no Swift inout/global borrow is kept over a blocking SVC.
    static func acquiredMutexLocked() {
        let current = currentSlotLocked()
        guard let records, current >= maximumCPUs else { panic("mutex outside a thread") }
        records[current].heldMutexes += 1
    }

    static func releaseMutexLocked() {
        let current = currentSlotLocked()
        guard let records, current >= maximumCPUs, records[current].heldMutexes > 0 else { panic("mutex accounting corrupted") }
        records[current].heldMutexes -= 1
    }

    static func blockOnMutexLocked(address: UInt64) {
        let current = currentSlotLocked()
        guard let records, current >= maximumCPUs else { panic("mutex wait outside a thread") }
        records[current].waitingMutex = address
        records[current].waitSequence = waitSerial
        waitSerial &+= 1
        records[current].state = .mutex
        arch_reschedule()
    }

    static func wakeMutexWaiterLocked(address: UInt64) -> UInt64? {
        guard let records else { return nil }
        var winner = -1
        var sequence = UInt64.max
        for i in maximumCPUs..<capacity where records[i].state == .mutex && records[i].waitingMutex == address {
            if records[i].waitSequence < sequence { winner = i; sequence = records[i].waitSequence }
        }
        if winner == -1 { return nil }
        records[winner].waitingMutex = 0
        records[winner].heldMutexes += 1
        records[winner].state = .ready
        return records[winner].id
    }

    static func hasMutexWaiterLocked(address: UInt64) -> Bool {
        guard let records else { return false }
        for i in maximumCPUs..<capacity where records[i].state == .mutex && records[i].waitingMutex == address { return true }
        return false
    }

    static func report() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let records else { return }
        Console.line("ID STATE SWITCHES PREEMPTIONS WORK NAME")
        for i in 0..<capacity where records[i].state != .free {
            let thread = records[i]
            Console.decimal(thread.id); Console.put(32)
            switch thread.state {
            case .ready: Console.write("ready ")
            case .running: Console.write("running ")
            case .sleeping: Console.write("sleeping ")
            case .joining: Console.write("join ")
            case .mutex: Console.write("mutex ")
            case .syscall: Console.write("syscall ")
            case .stopped: Console.write("stopped ")
            case .finished: Console.write("finished ")
            default: Console.write("unknown ")
            }
            Console.decimal(thread.switches); Console.put(32)
            Console.decimal(thread.preemptions); Console.put(32)
            Console.decimal(thread.work); Console.put(32)
            Console.line(thread.name)
        }
        Console.write("timer: ticks="); Console.decimal(ticks); Console.line(" hz=200 quantum_ms=5")
        Console.decimal(UInt64(capacity))
        Console.line(" thread slots, 32 KiB stacks, preemptive; join consumes completed threads.")
    }
}

@_cdecl("kernel_schedule")
public func kernelSchedule(_ frame: UInt64, _ reason: UInt64) -> UInt64 {
    Scheduler.schedule(frame: frame, reason: reason)
}

@_cdecl("thread_trampoline")
public func threadTrampoline() { Scheduler.enterCurrent() }

@_cdecl("idle_thread")
func idleThread(_ argument: UnsafeMutableRawPointer?) -> Int32 {
    while true { arch_wait_for_interrupt() }
}

@_cdecl("shell_thread")
func shellThread(_ argument: UnsafeMutableRawPointer?) -> Int32 {
    guard kernelSelfTest() else { panic("boot selftest failed") }
    if BootConfiguration.rescueMode {
        Console.line("Rescue console: type help. Files live in RAM and disappear at reboot.")
        Shell.run()
    }
    Console.line("Starting /sbin/init as PID 1 at EL0.")
    let command: StaticString = "/sbin/init"
    let status = ProcessManager.run(command: command.utf8Start, count: command.utf8CodeUnitCount, interactive: true, asInit: true)
    if status < 0 { panic("cannot start /sbin/init") }
    panic("PID 1 exited")
}

@_cdecl("demo_thread")
func demoThread(_ argument: UnsafeMutableRawPointer?) -> Int32 {
    let (id, period, count) = Scheduler.parameters()
    for iteration in 1...count {
        Thread.sleep(milliseconds: period)
        let irq = arch_irq_save()
        Console.write("[job "); Console.decimal(id)
        Console.write("] tick "); Console.decimal(iteration); Console.put(10)
        arch_irq_restore(irq)
    }
    let irq = arch_irq_save()
    Console.write("[job "); Console.decimal(id); Console.line("] done")
    arch_irq_restore(irq)
    return 0
}

@_cdecl("burn_thread")
func burnThread(_ argument: UnsafeMutableRawPointer?) -> Int32 {
    let (id, duration, _) = Scheduler.parameters()
    let deadline = Clock.milliseconds() + duration
    var work: UInt64 = 0
    var value = id ^ 0x9E3779B97F4A7C15
    // No yield, sleep, or scheduling trap anywhere in this CPU-bound loop.
    while Clock.milliseconds() < deadline {
        for _ in 0..<1024 {
            value ^= value << 13
            value ^= value >> 7
            value ^= value << 17
            work &+= 1
        }
        Scheduler.recordWork(work, checksum: value)
    }
    let irq = arch_irq_save()
    Console.write("[burn "); Console.decimal(id); Console.write("] done work=")
    Console.decimal(work); Console.put(10)
    arch_irq_restore(irq)
    return 0
}
