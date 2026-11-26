// Actual IPC domain identities and ownership; queue filesystems are created lazily.
private struct IPCNamespaceRecord {
    var references: UInt32 = 0
    var serial: UInt64 = 0
    var filesystem: Int32 = -1
}

enum IPCNamespaces {
    static let maximumNamespaces = 64
    private static var domains: UnsafeMutablePointer<IPCNamespaceRecord>?
    private static var nextSerial: UInt64 = 0x60000001
    static var releaseFilesystem: ((Int32) -> Void)?

    static func initialize() -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if domains != nil { return true }
        guard let memory = Heap.allocate(byteCount: MemoryLayout<IPCNamespaceRecord>.stride * maximumNamespaces) else { return false }
        let table = memory.bindMemory(to: IPCNamespaceRecord.self, capacity: maximumNamespaces)
        table.initialize(repeating: IPCNamespaceRecord(), count: maximumNamespaces)
        table[0] = IPCNamespaceRecord(references: 1, serial: 0x60000000)
        domains = table
        return true
    }

    static func valid(_ namespace: Int32) -> Bool {
        domains != nil && namespace >= 0 && namespace < Int32(maximumNamespaces) && domains![Int(namespace)].references != 0
    }
    static func identifier(_ namespace: Int32) -> UInt64 { valid(namespace) ? domains![Int(namespace)].serial : 0 }
    static func canCreate() -> Bool {
        if !initialize() || nextSerial >= 0x70000000 { return false }
        for i in 1..<maximumNamespaces where domains![i].references == 0 { return true }
        return false
    }
    static func create() -> Int32? {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !canCreate() { return nil }
        for i in 1..<maximumNamespaces where domains![i].references == 0 {
            domains![i] = IPCNamespaceRecord(references: 1, serial: nextSerial)
            nextSerial += 1
            return Int32(i)
        }
        return nil
    }
    static func retain(_ namespace: Int32) { if valid(namespace) { domains![Int(namespace)].references += 1 } }
    static func release(_ namespace: Int32) {
        guard valid(namespace), namespace != 0 || domains![0].references > 1 else { return }
        domains![Int(namespace)].references -= 1
        if domains![Int(namespace)].references != 0 { return }
        let filesystem = domains![Int(namespace)].filesystem
        domains![Int(namespace)] = IPCNamespaceRecord()
        if filesystem >= 0 {
            guard let releaseFilesystem else { panic("missing IPC filesystem owner release") }
            releaseFilesystem(filesystem)
        }
    }
    static func filesystem(_ namespace: Int32) -> Int32 { valid(namespace) ? domains![Int(namespace)].filesystem : -1 }
    static func setFilesystem(_ namespace: Int32, _ filesystem: Int32) { domains![Int(namespace)].filesystem = filesystem }
}

