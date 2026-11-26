// Kernel-thread API. Entry points are C-callable functions with an explicit
// pointer argument, so no captured closures or hosted concurrency runtime exist.
enum Thread {
    static func spawn(name: StaticString, entry: ThreadEntry,
                      argument: UnsafeMutableRawPointer? = nil) -> Int? {
        Scheduler.spawn(name: name, entry: entry, argument: argument)
    }

    static func currentID() -> UInt64 { Scheduler.currentID() }
    static func yield() { Scheduler.yield() }
    static func sleep(milliseconds: UInt64) { Scheduler.sleep(milliseconds: milliseconds) }
    static func join(_ id: Int) -> Int32? { Scheduler.join(id: id) }
    static func exit(_ code: Int32 = 0) -> Never { Scheduler.exit(code: code) }
}

private struct MutexStorage {
    var owner: UInt64 = 0
    var blocks: UInt64 = 0
}

// Explicit lifetime: create, share the value, then destroy only after all users
// have joined. Copies refer to the same lock; this is not a recursive mutex.
struct Mutex {
    private let storage: UnsafeMutablePointer<MutexStorage>

    static func create() -> Mutex? {
        guard let memory = Heap.allocate(byteCount: MemoryLayout<MutexStorage>.stride) else { return nil }
        let storage = memory.bindMemory(to: MutexStorage.self, capacity: 1)
        storage.initialize(to: MutexStorage())
        return Mutex(storage: storage)
    }

    func lock() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let id = Scheduler.currentIDLocked()
        if storage.pointee.owner == id { panic("recursive mutex lock") }
        if storage.pointee.owner == 0 {
            storage.pointee.owner = id
            Scheduler.acquiredMutexLocked()
            return
        }
        storage.pointee.blocks &+= 1
        Scheduler.blockOnMutexLocked(address: UInt64(UInt(bitPattern: storage)))
        // Unlock transfers ownership and increments the new owner's lock count
        // atomically before IRQs can allow this thread to resume.
        guard storage.pointee.owner == id else { panic("mutex handoff corrupted") }
    }

    func tryLock() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if storage.pointee.owner != 0 { return false }
        storage.pointee.owner = Scheduler.currentIDLocked()
        Scheduler.acquiredMutexLocked()
        return true
    }

    func unlock() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard storage.pointee.owner == Scheduler.currentIDLocked() else { panic("mutex unlocked by non-owner") }
        Scheduler.releaseMutexLocked()
        storage.pointee.owner = Scheduler.wakeMutexWaiterLocked(address: UInt64(UInt(bitPattern: storage))) ?? 0
    }

    func blockedCount() -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        return storage.pointee.blocks
    }

    func destroy() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard storage.pointee.owner == 0,
              !Scheduler.hasMutexWaiterLocked(address: UInt64(UInt(bitPattern: storage))) else { return false }
        storage.deinitialize(count: 1)
        Heap.deallocate(UnsafeMutableRawPointer(storage))
        return true
    }
}
