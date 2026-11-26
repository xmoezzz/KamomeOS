struct POSIXTimer {
    var id: Int32
    var owner: Int32
    var clock: Int32
    var signal: Int32
    var thread: Int32
    var value: UInt64
    var interval: UInt64 = 0
    var deadline: UInt64 = 0
    var pending = false
    var overrun: UInt64 = 0
    var deliveredOverrun: Int32 = 0
    var next: UnsafeMutablePointer<POSIXTimer>? = nil

    func now() -> UInt64 { clock == 0 ? Clock.realtimeMilliseconds() : Clock.milliseconds() }
    func remaining() -> UInt64 {
        let current = now()
        return deadline > current ? deadline - current : 0
    }
}

// The scheduler and system calls access these process-owned timers under the
// kernel lock. Storage comes from the existing kernel heap.
enum POSIXTimers {
    private static var head: UnsafeMutablePointer<POSIXTimer>? = nil
    private static var nextID: Int32 = 0

    static func find(_ id: Int32, owner: Int32? = nil) -> UnsafeMutablePointer<POSIXTimer>? {
        var cursor = head
        while let timer = cursor {
            if timer.pointee.id == id && (owner == nil || timer.pointee.owner == owner) { return timer }
            cursor = timer.pointee.next
        }
        return nil
    }

    static func create(owner: Int32, clock: Int32, signal: Int32, thread: Int32, value: UInt64?) -> Int64 {
        guard let bytes = Heap.allocate(byteCount: MemoryLayout<POSIXTimer>.stride) else { return -11 }
        while find(nextID) != nil { nextID = nextID == .max ? 0 : nextID + 1 }
        let id = nextID
        nextID = nextID == .max ? 0 : nextID + 1
        let timer = bytes.bindMemory(to: POSIXTimer.self, capacity: 1)
        timer.initialize(to: POSIXTimer(id: id, owner: owner, clock: clock, signal: signal,
            thread: thread, value: value ?? UInt64(id), next: head))
        head = timer
        return Int64(id)
    }

    static func remove(owner: Int32, id: Int32? = nil) {
        var cursor = head
        var previous: UnsafeMutablePointer<POSIXTimer>? = nil
        while let timer = cursor {
            let value = timer.pointee
            cursor = value.next
            if value.owner == owner && (id == nil || value.id == id) {
                if let previous { previous.pointee.next = cursor } else { head = cursor }
                if value.pending, let state = notificationState(value) {
                    Signals.removeTimer(state, signal: value.signal, id: value.id)
                }
                timer.deinitialize(count: 1)
                Heap.deallocate(UnsafeMutableRawPointer(timer))
            } else {
                previous = timer
            }
        }
    }

    private static func target(_ timer: POSIXTimer) -> UnsafeMutablePointer<UserProcess>? {
        let task = timer.thread == 0 ? ProcessManager.lookupProcess(timer.owner) : ProcessManager.lookup(timer.thread)
        guard let task, task.pointee.tgid == timer.owner, task.pointee.state != 2 else { return nil }
        return task
    }

    private static func notificationState(_ timer: POSIXTimer) -> UnsafeMutablePointer<SignalState>? {
        guard let task = target(timer) else { return nil }
        return timer.thread == 0 ? task.pointee.shared?.pointee.signals : task.pointee.signals
    }

    static func consume(id: Int32, delivery: Bool) -> Int32 {
        guard let timer = find(id) else { return 0 }
        let overrun = Int32(timer.pointee.overrun)
        if delivery { timer.pointee.deliveredOverrun = overrun }
        timer.pointee.pending = false
        timer.pointee.overrun = 0
        return overrun
    }

    static func service() {
        var cursor = head
        while let timer = cursor {
            let value = timer.pointee
            cursor = value.next
            if value.deadline == 0 { continue }
            let now = value.now()
            if value.deadline > now { continue }
            let expirations = value.interval == 0 ? 1 : (now - value.deadline) / value.interval + 1
            if value.pending {
                addOverruns(timer, expirations)
            } else if value.signal != 0, let task = target(value), let state = notificationState(value) {
                let result = Signals.queueTimer(task, state: state, signal: value.signal, id: value.id, value: value.value)
                // Retry if another signal occupies the queue, counting the
                // elapsed expirations once the notification can be inserted.
                if result == -11 { continue }
                if result == 0 {
                    timer.pointee.pending = true
                    addOverruns(timer, expirations - 1)
                }
            }
            if value.interval == 0 {
                timer.pointee.deadline = 0
            } else {
                let (advance, overflow1) = value.interval.multipliedReportingOverflow(by: expirations)
                let (deadline, overflow2) = value.deadline.addingReportingOverflow(advance)
                timer.pointee.deadline = overflow1 || overflow2 ? UInt64.max : deadline
            }
        }
    }

    private static func addOverruns(_ timer: UnsafeMutablePointer<POSIXTimer>, _ count: UInt64) {
        let room = UInt64(Int32.max) - timer.pointee.overrun
        timer.pointee.overrun += min(count, room)
    }
}
