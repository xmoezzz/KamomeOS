// Tests execute inside real kernel threads, including a no-call assembly loop
// that keeps register patterns live across asynchronous timer preemptions.
private struct ThreadCheckState {
    var mutex: Mutex
    var counter: UInt64 = 0
    var registerPasses: UInt64 = 0
    var registerFailures: UInt64 = 0
    var cpuMask: UInt64 = 0
}

enum ThreadChecks {
    private static var running = false

    static func run() -> Bool {
        let initialIRQ = arch_irq_save()
        if running { arch_irq_restore(initialIRQ); return false }
        running = true
        arch_irq_restore(initialIRQ)
        defer {
            let irq = arch_irq_save()
            running = false
            arch_irq_restore(irq)
        }

        guard let mutex = Mutex.create() else { return false }
        guard let memory = Heap.allocate(byteCount: MemoryLayout<ThreadCheckState>.stride) else {
            _ = mutex.destroy()
            return false
        }
        let state = memory.bindMemory(to: ThreadCheckState.self, capacity: 1)
        state.initialize(to: ThreadCheckState(mutex: mutex))

        // Queue all probes before joining so an SMP guest has enough runnable
        // work to occupy multiple CPUs at the same time.
        let probeA = Thread.spawn(name: "probe", entry: registerCheckWorker, argument: memory)
        let probeB = Thread.spawn(name: "probe", entry: registerCheckWorker, argument: memory)
        let probeC = Thread.spawn(name: "probe", entry: registerCheckWorker, argument: memory)
        let probeD = Thread.spawn(name: "probe", entry: registerCheckWorker, argument: memory)
        var registersOkay = probeA != nil && probeB != nil && probeC != nil && probeD != nil
        if let probeA { registersOkay = (Thread.join(probeA) == 0) && registersOkay }
        if let probeB { registersOkay = (Thread.join(probeB) == 0) && registersOkay }
        if let probeC { registersOkay = (Thread.join(probeC) == 0) && registersOkay }
        if let probeD { registersOkay = (Thread.join(probeD) == 0) && registersOkay }
        registersOkay = registersOkay && state.pointee.registerPasses == 4 && state.pointee.registerFailures == 0
        let cpuMask = state.pointee.cpuMask
        let smpObserved = Scheduler.onlineCPUCount() <= 1 || (cpuMask & (cpuMask &- 1)) != 0
        registersOkay = registersOkay && smpObserved

        let workerA = Thread.spawn(name: "mutex-worker", entry: mutexCheckWorker, argument: memory)
        let workerB = Thread.spawn(name: "mutex-worker", entry: mutexCheckWorker, argument: memory)
        var mutexOkay = workerA != nil && workerB != nil
        if let workerA {
            let code = Thread.join(workerA)
            mutexOkay = (code == 0) && mutexOkay
        }
        if let workerB {
            let code = Thread.join(workerB)
            mutexOkay = (code == 0) && mutexOkay
        }
        let counter = state.pointee.counter
        let blocks = mutex.blockedCount()
        mutexOkay = mutexOkay && counter == 64 && blocks > 0
        let badJoinsRejected = Thread.join(Int(Thread.currentID())) == nil && Thread.join(Int.max) == nil

        let irq = arch_irq_save()
        Console.line(registersOkay ? "PASS registers: GPR, all 32 SIMD, FPCR/FPSR across timer IRQs" : "FAIL registers")
        Console.write(registersOkay ? "PASS SMP: online=" : "FAIL SMP: online=")
        Console.decimal(UInt64(Scheduler.onlineCPUCount())); Console.write(" worker_cpu_mask="); Console.hex(cpuMask); Console.put(10)
        Console.line(registersOkay && badJoinsRejected ? "PASS threads: preemption, independent stacks, blocking join" : "FAIL threads")
        Console.write(mutexOkay ? "PASS mutex: counter=" : "FAIL mutex: counter=")
        Console.decimal(counter); Console.write(" expected=64 blocked="); Console.decimal(blocks); Console.put(10)
        arch_irq_restore(irq)

        let destroyed = mutex.destroy()
        state.deinitialize(count: 1)
        Heap.deallocate(memory)
        return registersOkay && mutexOkay && badJoinsRejected && destroyed
    }
}

@_cdecl("register_check_worker")
func registerCheckWorker(_ argument: UnsafeMutableRawPointer?) -> Int32 {
    guard let argument else { return 1 }
    let state = argument.assumingMemoryBound(to: ThreadCheckState.self)
    let before = Scheduler.currentPreemptions()
    let result = arch_register_probe(Clock.ticksPerSecond() / 20)
    let okay = result == 1 && Scheduler.currentPreemptions() > before
    let irq = arch_irq_save()
    let cpu = Scheduler.currentCPU()
    if cpu >= 0 && cpu < 64 { state.pointee.cpuMask |= UInt64(1) << UInt64(cpu) }
    if okay { state.pointee.registerPasses += 1 }
    else { state.pointee.registerFailures += 1 }
    arch_irq_restore(irq)
    return okay ? 0 : 1
}

@_cdecl("mutex_check_worker")
func mutexCheckWorker(_ argument: UnsafeMutableRawPointer?) -> Int32 {
    guard let argument else { return 1 }
    let state = argument.assumingMemoryBound(to: ThreadCheckState.self)
    let mutex = state.pointee.mutex
    for _ in 0..<32 {
        mutex.lock()
        let prior = state.pointee.counter
        // Intentionally switch while holding the mutex. The other worker must
        // block, then receive ownership, instead of racing this read/modify/write.
        Thread.yield()
        state.pointee.counter = prior + 1
        mutex.unlock()
        Thread.yield()
    }
    return 0
}
