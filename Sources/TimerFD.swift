// Linux timerfd on the kernel's 1ms-resolution monotonic/realtime clocks.
// Timers are polled from real readiness checks; blocking stays in Process.
struct VFSTimerState {
    var clock: Int32 = 1
    var deadline: UInt64 = 0
    var interval: UInt64 = 0
    var expirations: UInt64 = 0
}
extension POSIXVFS {
    private static func timerState(_ node: Int) -> UnsafeMutablePointer<VFSTimerState> {
        UnsafeMutableRawPointer(nodes![node].data!).assumingMemoryBound(to: VFSTimerState.self)
    }
    private static func timerNow(_ state: UnsafeMutablePointer<VFSTimerState>) -> UInt64 {
        state.pointee.clock == 0 ? Clock.realtimeMilliseconds() : Clock.milliseconds()
    }
    private static func updateTimer(_ state: UnsafeMutablePointer<VFSTimerState>) {
        let now = timerNow(state)
        if state.pointee.deadline == 0 || now < state.pointee.deadline { return }
        let count = state.pointee.interval == 0 ? 1 : (now - state.pointee.deadline) / state.pointee.interval + 1
        let sum = state.pointee.expirations.addingReportingOverflow(count)
        state.pointee.expirations = sum.overflow ? UInt64.max : sum.partialValue
        if state.pointee.interval == 0 { state.pointee.deadline = 0 }
        else {
            let advance = count.multipliedReportingOverflow(by: state.pointee.interval)
            let next = state.pointee.deadline.addingReportingOverflow(advance.partialValue)
            state.pointee.deadline = advance.overflow || next.overflow ? UInt64.max : next.partialValue
        }
    }
    static func timerCreate(_ context: UnsafeMutablePointer<VFSContext>, clock: Int32, flags: UInt32) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if clock != 0 && clock != 1 && clock != 7 { return -22 }
        if flags & ~(nonblockFlag | closeExecFlag) != 0 { return -22 }
        guard let fd = freeDescriptor(context) else { return -24 }
        guard let node = allocateNode(kind: 11, mode: 0o600, parent: 0) else { return -23 }
        nodes![node].links = 0
        guard let memory = Heap.allocate(byteCount: MemoryLayout<VFSTimerState>.stride) else { freeNodeIfUnreferenced(node); return -12 }
        nodes![node].data = memory.assumingMemoryBound(to: UInt8.self)
        nodes![node].capacity = MemoryLayout<VFSTimerState>.stride
        memory.bindMemory(to: VFSTimerState.self, capacity: 1).initialize(to: VFSTimerState(clock: clock))
        guard let open = allocateDescription(node: node, flags: 2 | (flags & nonblockFlag)) else { freeNodeIfUnreferenced(node); return -23 }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & closeExecFlag != 0 ? 1 : 0)
        return Int64(fd)
    }
    private static func timerValue(_ state: UnsafeMutablePointer<VFSTimerState>, into buffer: UnsafeMutableRawPointer) {
        updateTimer(state)
        let now = timerNow(state)
        let remaining = state.pointee.deadline > now ? state.pointee.deadline - now : 0
        buffer.storeBytes(of: state.pointee.interval / 1000, as: UInt64.self)
        buffer.storeBytes(of: state.pointee.interval % 1000 * 1000000, toByteOffset: 8, as: UInt64.self)
        buffer.storeBytes(of: remaining / 1000, toByteOffset: 16, as: UInt64.self)
        buffer.storeBytes(of: remaining % 1000 * 1000000, toByteOffset: 24, as: UInt64.self)
    }
    static func timerGet(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, value: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 11 { return -22 }
        timerValue(timerState(node), into: value)
        return 0
    }
    static func timerSet(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, flags: UInt32,
                         initial: UInt64, interval: UInt64, oldValue: UnsafeMutableRawPointer?) -> Int64 {
        let irq = arch_irq_save(); defer { refreshEventsLocked(); arch_irq_restore(irq) }
        if flags & ~UInt32(1) != 0 { return -22 }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![open].node)
        if nodes![node].kind != 11 { return -22 }
        let state = timerState(node)
        var deadline = initial
        if initial != 0 && flags & 1 == 0 {
            let sum = timerNow(state).addingReportingOverflow(initial)
            let rounded = sum.partialValue.addingReportingOverflow(1)
            if sum.overflow || rounded.overflow { return -22 }
            deadline = rounded.partialValue
        }
        if let oldValue { timerValue(state, into: oldValue) }
        state.pointee.interval = interval; state.pointee.deadline = deadline; state.pointee.expirations = 0
        return 0
    }
    static func timerRead(node: Int, buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        if count < 8 { return -22 }
        let state = timerState(node); updateTimer(state)
        if state.pointee.expirations == 0 { return -11 }
        let value = state.pointee.expirations; state.pointee.expirations = 0
        for i in 0..<8 { buffer.storeBytes(of: UInt8(truncatingIfNeeded: value >> UInt64(i * 8)), toByteOffset: i, as: UInt8.self) }
        return 8
    }
    static func timerReady(node: Int) -> UInt32 {
        let state = timerState(node); updateTimer(state)
        return state.pointee.expirations > 0 ? 1 : 0
    }
}
