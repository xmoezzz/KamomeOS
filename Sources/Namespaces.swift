// PID identities remain kernel-global in the scheduler and process table.
// Each non-root PID identity owns an alias in its namespace and each ancestor.
// prepare/commit is transactional: a failed fork does not consume namespace
// PID 1 or make an unstarted task the child reaper. All methods run IRQ-masked.
struct TaskNamespaces {
    var activePID: Int32 = 0
    var childrenPID: Int32 = 0
    var uts: Int32 = 0
    var network: Int32 = 0
    var ipc: Int32 = 0
    var globalTID: Int32 = 0
    var globalTGID: Int32 = 0
}

private struct PIDNamespace {
    var references: UInt32 = 0
    var parent: Int32 = -1
    var depth: Int = 0
    var nextPID: Int32 = 1
    var initialProcess: Int32 = 0
    var dead = false
    var allocating = false
    var serial: UInt64 = 0
}

private struct PIDIdentity {
    var global: Int32 = 0
    var namespace: Int32 = 0
    var references: UInt32 = 0
    var pending = false
}

private struct UTSNamespace {
    var references: UInt32 = 0
    var serial: UInt64 = 0
}

enum Namespaces {
    static let newPID: UInt64 = 0x20000000
    static let newUTS: UInt64 = 0x04000000
    static let newNetwork: UInt64 = 0x40000000
    static let newIPC: UInt64 = 0x08000000
    static let supportedFlags = newPID | newUTS | newNetwork | newIPC
    static let maximumNamespaces = 64
    static let maximumDepth = 32
    private static let maximumIdentities = 256
    private static var pids: UnsafeMutablePointer<PIDNamespace>? = nil
    private static var identities: UnsafeMutablePointer<PIDIdentity>? = nil
    private static var numbers: UnsafeMutablePointer<Int32>? = nil
    private static var uts: UnsafeMutablePointer<UTSNamespace>? = nil
    private static var utsText: UnsafeMutablePointer<UInt8>? = nil
    private static var nextSerial: UInt64 = 3

    static func initialize() -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !NetworkNamespaces.initialize() || !IPCNamespaces.initialize() { return false }
        if pids != nil { return true }
        let pidBytes = maximumNamespaces * MemoryLayout<PIDNamespace>.stride
        let identityBytes = maximumIdentities * MemoryLayout<PIDIdentity>.stride
        let numberBytes = maximumIdentities * (maximumDepth + 1) * 4
        let utsBytes = maximumNamespaces * MemoryLayout<UTSNamespace>.stride
        guard let storage = Heap.allocate(byteCount: pidBytes + identityBytes + numberBytes + utsBytes + maximumNamespaces * 130) else { return false }
        let pidTable = storage.bindMemory(to: PIDNamespace.self, capacity: maximumNamespaces)
        pidTable.initialize(repeating: PIDNamespace(), count: maximumNamespaces)
        let identityTable = storage.advanced(by: pidBytes).bindMemory(to: PIDIdentity.self, capacity: maximumIdentities)
        identityTable.initialize(repeating: PIDIdentity(), count: maximumIdentities)
        let numberTable = storage.advanced(by: pidBytes + identityBytes).bindMemory(to: Int32.self,
            capacity: maximumIdentities * (maximumDepth + 1))
        numberTable.initialize(repeating: 0, count: maximumIdentities * (maximumDepth + 1))
        let utsTable = storage.advanced(by: pidBytes + identityBytes + numberBytes)
            .bindMemory(to: UTSNamespace.self, capacity: maximumNamespaces)
        utsTable.initialize(repeating: UTSNamespace(), count: maximumNamespaces)
        let textTable = storage.advanced(by: pidBytes + identityBytes + numberBytes + utsBytes)
            .bindMemory(to: UInt8.self, capacity: maximumNamespaces * 130)
        textTable.initialize(repeating: 0, count: maximumNamespaces * 130)
        pidTable[0] = PIDNamespace(references: 1, serial: 1)
        utsTable[0] = UTSNamespace(references: 1, serial: 2)
        pids = pidTable; identities = identityTable; numbers = numberTable; uts = utsTable; utsText = textTable
        let host: StaticString = "kamome", domain: StaticString = "localdomain"
        for i in 0..<host.utf8CodeUnitCount { textTable[i] = host.utf8Start[i] }
        for i in 0..<domain.utf8CodeUnitCount { textTable[65 + i] = domain.utf8Start[i] }
        return true
    }

    private static func validPID(_ namespace: Int32) -> Bool {
        namespace >= 0 && namespace < Int32(maximumNamespaces) && pids != nil && pids![Int(namespace)].references != 0
    }

    private static func validUTS(_ namespace: Int32) -> Bool {
        namespace >= 0 && namespace < Int32(maximumNamespaces) && uts != nil && uts![Int(namespace)].references != 0
    }

    static func retainPID(_ namespace: Int32) { if validPID(namespace) { pids![Int(namespace)].references += 1 } }
    static func releasePID(_ namespace: Int32) {
        guard validPID(namespace), namespace != 0 || pids![0].references > 1 else { return }
        pids![Int(namespace)].references -= 1
        if pids![Int(namespace)].references != 0 { return }
        let parent = pids![Int(namespace)].parent
        pids![Int(namespace)] = PIDNamespace()
        if parent >= 0 { releasePID(parent) }
    }
    static func retainUTS(_ namespace: Int32) { if validUTS(namespace) { uts![Int(namespace)].references += 1 } }
    static func releaseUTS(_ namespace: Int32) {
        guard validUTS(namespace), namespace != 0 || uts![0].references > 1 else { return }
        uts![Int(namespace)].references -= 1
        if uts![Int(namespace)].references == 0 { uts![Int(namespace)] = UTSNamespace() }
    }

    private static func freePIDSlot() -> Int? {
        for i in 1..<maximumNamespaces where pids![i].references == 0 { return i }
        return nil
    }
    private static func freeUTSSlot() -> Int? {
        for i in 1..<maximumNamespaces where uts![i].references == 0 { return i }
        return nil
    }
    private static func createPID(parent: Int32) -> Int32? {
        guard validPID(parent), pids![Int(parent)].depth < maximumDepth, let slot = freePIDSlot() else { return nil }
        retainPID(parent)
        pids![slot] = PIDNamespace(references: 1, parent: parent,
            depth: pids![Int(parent)].depth + 1, serial: nextSerial)
        nextSerial += 1
        return Int32(slot)
    }
    private static func createUTS(copying parent: Int32) -> Int32? {
        guard validUTS(parent), let slot = freeUTSSlot() else { return nil }
        uts![slot] = UTSNamespace(references: 1, serial: nextSerial); nextSerial += 1
        for i in 0..<130 { utsText![slot * 130 + i] = utsText![Int(parent) * 130 + i] }
        return Int32(slot)
    }

    static func isDescendant(_ namespace: Int32, of ancestor: Int32) -> Bool {
        guard validPID(namespace), validPID(ancestor) else { return false }
        var current = namespace
        for _ in 0...maximumDepth {
            if current == ancestor { return true }
            current = pids![Int(current)].parent
            if current < 0 { return false }
        }
        return false
    }

    private static func identity(_ global: Int32) -> Int? {
        guard let identities else { return nil }
        for i in 0..<maximumIdentities where identities[i].references != 0 && identities[i].global == global { return i }
        return nil
    }
    static func visibleID(global: Int32, in namespace: Int32) -> Int32 {
        if global <= 0 { return 0 }
        if namespace == 0 { return global }
        guard validPID(namespace), let record = identity(global), !identities![record].pending,
              isDescendant(identities![record].namespace, of: namespace) else { return 0 }
        return numbers![record * (maximumDepth + 1) + pids![Int(namespace)].depth]
    }
    static func globalID(local: Int32, in namespace: Int32) -> Int32? {
        if local <= 0 { return nil }
        if namespace == 0 { return local }
        guard validPID(namespace), let identities else { return nil }
        let depth = pids![Int(namespace)].depth
        for i in 0..<maximumIdentities where identities[i].references != 0 && !identities[i].pending &&
            numbers![i * (maximumDepth + 1) + depth] == local && isDescendant(identities[i].namespace, of: namespace) {
            return identities[i].global
        }
        return nil
    }

    static func retainIdentity(global: Int32) {
        if let record = identity(global) { identities![record].references += 1 }
    }
    static func releaseIdentity(global: Int32) {
        guard let record = identity(global) else { return }
        identities![record].references -= 1
        if identities![record].references != 0 { return }
        let namespace = identities![record].namespace
        if identities![record].pending {
            var current = namespace
            while current > 0 { pids![Int(current)].allocating = false; current = pids![Int(current)].parent }
        }
        identities![record] = PIDIdentity()
        releasePID(namespace)
    }

    private static func prepareIdentity(global: Int32, namespace: Int32) -> Int64 {
        if namespace == 0 { return 0 }
        guard validPID(namespace), let identities else { return -22 }
        var current = namespace
        while current > 0 {
            if pids![Int(current)].dead { return -12 }
            if pids![Int(current)].allocating { return -11 }
            if pids![Int(current)].nextPID == Int32.max { return -11 }
            current = pids![Int(current)].parent
        }
        var slot = -1
        for i in 0..<maximumIdentities where identities[i].references == 0 { slot = i; break }
        if slot < 0 { return -11 }
        identities[slot] = PIDIdentity(global: global, namespace: namespace, references: 1, pending: true)
        for i in 0...maximumDepth { numbers![slot * (maximumDepth + 1) + i] = 0 }
        numbers![slot * (maximumDepth + 1)] = global
        current = namespace
        while current > 0 {
            numbers![slot * (maximumDepth + 1) + pids![Int(current)].depth] = pids![Int(current)].nextPID
            pids![Int(current)].allocating = true
            current = pids![Int(current)].parent
        }
        retainPID(namespace)
        return 0
    }

    static func prepareTask(parent: TaskNamespaces, globalTID: Int32, globalTGID: Int32,
                            thread: Bool, flags: UInt64 = 0) -> (TaskNamespaces?, Int64) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !initialize() { return (nil, -12) }
        if flags & ~supportedFlags != 0 || globalTID <= 0 || globalTGID <= 0 { return (nil, -22) }
        if thread && (flags & newPID != 0 || parent.childrenPID != parent.activePID) { return (nil, -22) }
        if flags & newPID != 0 && parent.childrenPID != parent.activePID { return (nil, -22) }
        let active = thread ? parent.activePID : parent.childrenPID
        if !validPID(active) || !validUTS(parent.uts) || !NetworkNamespaces.valid(parent.network) || !IPCNamespaces.valid(parent.ipc) { return (nil, -22) }
        if pids![Int(active)].dead { return (nil, -12) }
        var child = TaskNamespaces(activePID: active, childrenPID: active, uts: parent.uts, network: parent.network, ipc: parent.ipc,
                                   globalTID: globalTID, globalTGID: globalTGID)
        if flags & newPID != 0 {
            guard let namespace = createPID(parent: active) else { return (nil, -28) }
            child.activePID = namespace; child.childrenPID = namespace
        } else { retainPID(active) }
        if flags & newUTS != 0 {
            guard let namespace = createUTS(copying: parent.uts) else { releasePID(child.childrenPID); return (nil, -28) }
            child.uts = namespace
        } else { retainUTS(parent.uts) }
        if flags & newNetwork != 0 {
            guard let namespace = NetworkNamespaces.create() else {
                releasePID(child.childrenPID); releaseUTS(child.uts); return (nil, -28)
            }
            child.network = namespace
        } else { NetworkNamespaces.retain(parent.network) }
        if flags & newIPC != 0 {
            guard let namespace = IPCNamespaces.create() else {
                releasePID(child.childrenPID); releaseUTS(child.uts); NetworkNamespaces.release(child.network)
                return (nil, -28)
            }
            child.ipc = namespace
        } else { IPCNamespaces.retain(parent.ipc) }
        let result = prepareIdentity(global: globalTID, namespace: child.activePID)
        if result < 0 {
            releasePID(child.childrenPID); releaseUTS(child.uts); NetworkNamespaces.release(child.network)
            IPCNamespaces.release(child.ipc)
            return (nil, result)
        }
        if globalTID != globalTGID { retainIdentity(global: globalTGID) }
        return (child, 0)
    }

    static func commitTask(_ task: TaskNamespaces) {
        guard let record = identity(task.globalTID), identities![record].pending else { return }
        var current = task.activePID
        while current > 0 {
            let number = numbers![record * (maximumDepth + 1) + pids![Int(current)].depth]
            pids![Int(current)].nextPID = number + 1
            pids![Int(current)].allocating = false
            if current == task.activePID && number == 1 { pids![Int(current)].initialProcess = task.globalTGID }
            current = pids![Int(current)].parent
        }
        identities![record].pending = false
    }
    static func releaseTask(_ task: TaskNamespaces) {
        if task.globalTID == 0 { return }
        releaseIdentity(global: task.globalTID)
        if task.globalTID != task.globalTGID { releaseIdentity(global: task.globalTGID) }
        releasePID(task.childrenPID); releaseUTS(task.uts); NetworkNamespaces.release(task.network)
        IPCNamespaces.release(task.ipc)
    }
    static func becomeGroupLeader(_ task: inout TaskNamespaces) {
        if task.globalTID == task.globalTGID { return }
        // The task's existing TGID reference becomes its own identity reference.
        releaseIdentity(global: task.globalTID)
        task.globalTID = task.globalTGID
    }

    static func canUnshare(_ task: TaskNamespaces, flags: UInt64, multithreaded: Bool) -> Int64 {
        if !initialize() { return -12 }
        if flags & ~supportedFlags != 0 { return -22 }
        if flags & newPID != 0 {
            if multithreaded || task.childrenPID != task.activePID { return -22 }
            if !validPID(task.activePID) { return -22 }
            if pids![Int(task.activePID)].depth >= maximumDepth || freePIDSlot() == nil { return -28 }
        }
        if flags & newUTS != 0 && (!validUTS(task.uts) || freeUTSSlot() == nil) { return -28 }
        if flags & newNetwork != 0 && (!NetworkNamespaces.valid(task.network) || !NetworkNamespaces.canCreate()) { return -28 }
        if flags & newIPC != 0 && (!IPCNamespaces.valid(task.ipc) || !IPCNamespaces.canCreate()) { return -28 }
        return 0
    }
    static func unshare(_ task: inout TaskNamespaces, flags: UInt64, multithreaded: Bool) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        let check = canUnshare(task, flags: flags, multithreaded: multithreaded)
        if check < 0 { return check }
        if flags & newPID != 0 {
            let namespace = createPID(parent: task.activePID)!
            releasePID(task.childrenPID); task.childrenPID = namespace
        }
        if flags & newUTS != 0 {
            let namespace = createUTS(copying: task.uts)!
            releaseUTS(task.uts); task.uts = namespace
        }
        if flags & newNetwork != 0 {
            let namespace = NetworkNamespaces.create()!
            NetworkNamespaces.release(task.network); task.network = namespace
        }
        if flags & newIPC != 0 {
            let namespace = IPCNamespaces.create()!
            IPCNamespaces.release(task.ipc); task.ipc = namespace
        }
        return 0
    }

    static func joinNetwork(_ task: inout TaskNamespaces, namespace: Int32, privileged: Bool) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !privileged { return -1 }
        if !NetworkNamespaces.valid(namespace) { return -22 }
        NetworkNamespaces.retain(namespace)
        NetworkNamespaces.release(task.network)
        task.network = namespace
        return 0
    }

    static func joinIPC(_ task: inout TaskNamespaces, namespace: Int32, privileged: Bool) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !privileged { return -1 }
        if !IPCNamespaces.valid(namespace) { return -22 }
        IPCNamespaces.retain(namespace)
        IPCNamespaces.release(task.ipc)
        task.ipc = namespace
        return 0
    }

    static func joinUTS(_ task: inout TaskNamespaces, namespace: Int32, privileged: Bool) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !privileged { return -1 }
        if !validUTS(namespace) { return -22 }
        retainUTS(namespace)
        releaseUTS(task.uts)
        task.uts = namespace
        return 0
    }

    static func joinPID(_ task: inout TaskNamespaces, namespace: Int32, privileged: Bool) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !privileged { return -1 }
        if !isDescendant(namespace, of: task.activePID) { return -22 }
        // setns selects the namespace of future children. The caller keeps all
        // of its current PID/TID aliases. A held namespace whose init exited
        // remains selectable; prepareTask/prepareIdentity reject its forks.
        retainPID(namespace)
        releasePID(task.childrenPID)
        task.childrenPID = namespace
        return 0
    }

    static func initProcess(in namespace: Int32) -> Int32 { validPID(namespace) ? pids![Int(namespace)].initialProcess : 0 }
    static func markInitExited(global: Int32, namespace: Int32) -> Bool {
        guard namespace != 0, validPID(namespace), pids![Int(namespace)].initialProcess == global else { return false }
        pids![Int(namespace)].dead = true
        return true
    }
    static func pidIdentifier(_ namespace: Int32) -> UInt64 { validPID(namespace) ? pids![Int(namespace)].serial : 0 }
    static func utsIdentifier(_ namespace: Int32) -> UInt64 { validUTS(namespace) ? uts![Int(namespace)].serial : 0 }

    static func setName(uts namespace: Int32, domain: Bool, bytes: UnsafePointer<UInt8>,
                        length: Int, privileged: Bool) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !privileged { return -1 }
        if length < 0 || length > 64 || !validUTS(namespace) { return -22 }
        let base = Int(namespace) * 130 + (domain ? 65 : 0)
        for i in 0..<65 { utsText![base + i] = i < length ? bytes[i] : 0 }
        return 0
    }
    static func writeUname(uts namespace: Int32, buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !validUTS(namespace) { return -22 }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 390)
        func field(_ text: StaticString, _ index: Int) {
            for i in 0..<text.utf8CodeUnitCount { buffer.storeBytes(of: text.utf8Start[i], toByteOffset: index * 65 + i, as: UInt8.self) }
        }
        field("Kamome", 0); field("0.5", 2); field("Embedded Swift", 3); field("aarch64", 4)
        for i in 0..<65 {
            buffer.storeBytes(of: utsText![Int(namespace) * 130 + i], toByteOffset: 65 + i, as: UInt8.self)
            buffer.storeBytes(of: utsText![Int(namespace) * 130 + 65 + i], toByteOffset: 325 + i, as: UInt8.self)
        }
        return 0
    }
}
