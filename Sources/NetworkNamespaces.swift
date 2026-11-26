// Refcounted network domains. Tasks, sockets and nsfs handles each own a
// reference; an empty domain is destroyed only after its last owner leaves.
// The only registered device is an independent software loopback per domain.
struct NetworkNamespace {
    var references: UInt32 = 0
    var serial: UInt64 = 0
    var loopbackUp = false
    var loopbackConfigured = false
    var mtu: UInt32 = 65536
    var transmittedPackets: UInt64 = 0
    var receivedPackets: UInt64 = 0
    var transmittedBytes: UInt64 = 0
    var receivedBytes: UInt64 = 0
    var droppedPackets: UInt64 = 0
}

enum NetworkNamespaces {
    static let capacity = 64
    private static var records: UnsafeMutablePointer<NetworkNamespace>? = nil
    private static var nextSerial: UInt64 = 0x50000001

    static func initialize() -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if records != nil { return true }
        guard let storage = Heap.allocate(byteCount: capacity * MemoryLayout<NetworkNamespace>.stride) else { return false }
        let values = storage.bindMemory(to: NetworkNamespace.self, capacity: capacity)
        values.initialize(repeating: NetworkNamespace(), count: capacity)
        values[0] = NetworkNamespace(references: 1, serial: 0x50000000, loopbackUp: true, loopbackConfigured: true)
        records = values
        return true
    }
    static func valid(_ identifier: Int32) -> Bool {
        records != nil && identifier >= 0 && identifier < Int32(capacity) && records![Int(identifier)].references != 0
    }
    static func canCreate() -> Bool {
        if !initialize() || nextSerial >= 0x60000000 { return false }
        for i in 1..<capacity where records![i].references == 0 { return true }
        return false
    }
    static func create() -> Int32? {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !canCreate() { return nil }
        for i in 1..<capacity where records![i].references == 0 {
            records![i] = NetworkNamespace(references: 1, serial: nextSerial)
            nextSerial += 1
            return Int32(i)
        }
        return nil
    }
    static func retain(_ identifier: Int32) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if valid(identifier) { records![Int(identifier)].references += 1 }
    }
    static func release(_ identifier: Int32) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if !valid(identifier) || (identifier == 0 && records![0].references == 1) { return }
        records![Int(identifier)].references -= 1
        if records![Int(identifier)].references == 0 { records![Int(identifier)] = NetworkNamespace() }
    }
    static func identifier(_ identifier: Int32) -> UInt64 { valid(identifier) ? records![Int(identifier)].serial : 0 }
    static func snapshot(_ identifier: Int32) -> NetworkNamespace? { valid(identifier) ? records![Int(identifier)] : nil }
    static func flags(_ identifier: Int32) -> UInt32 {
        guard let value = snapshot(identifier) else { return 0 }
        return 8 | (value.loopbackUp ? 0x10041 : 0)
    }
    static func setLoopback(_ identifier: Int32, up: Bool? = nil, mtu: UInt32? = nil) -> Int64 {
        if !valid(identifier) { return -22 }
        if let mtu, mtu < 68 || mtu > 65536 { return -22 }
        if let up {
            records![Int(identifier)].loopbackUp = up
            if up { records![Int(identifier)].loopbackConfigured = true }
        }
        if let mtu { records![Int(identifier)].mtu = mtu }
        return 0
    }
    static func configure(_ identifier: Int32, from value: NetworkNamespace) {
        if !valid(identifier) { return }
        records![Int(identifier)].loopbackUp = value.loopbackUp
        records![Int(identifier)].loopbackConfigured = value.loopbackConfigured
        records![Int(identifier)].mtu = value.mtu
    }
    static func account(_ identifier: Int32, bytes: Int, delivered: Bool) {
        if !valid(identifier) || bytes < 0 { return }
        records![Int(identifier)].transmittedPackets &+= 1
        records![Int(identifier)].transmittedBytes &+= UInt64(bytes)
        if delivered {
            records![Int(identifier)].receivedPackets &+= 1
            records![Int(identifier)].receivedBytes &+= UInt64(bytes)
        } else { records![Int(identifier)].droppedPackets &+= 1 }
    }
}
