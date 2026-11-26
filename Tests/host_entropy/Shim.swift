// Test-only virtio transport: fixture bytes are deterministic so the real
// entropy driver can be checked for duplication, omission and short-read loss.
// Production obtains bytes exclusively from its virtio-rng device.
enum HostEntropyDevice {
    static let base: UInt64 = 0x0A000000
    static var online = false
    static var registers: [UInt64: UInt32] = [:]
    static var pending = false
    static var notifications = 0
    static var completed: UInt16 = 0
    static func pointer(_ register: UInt64) -> UInt64 {
        UInt64(registers[register] ?? 0) | UInt64(registers[register + 4] ?? 0) << 32
    }
    static func read(_ address: UInt64) -> UInt32 {
        if address == pointer(0xA0), address != 0 {
            return UnsafeRawPointer(bitPattern: UInt(address))!.load(as: UInt32.self)
        }
        guard online, address >= base, address < base + 0x200 else { return 0 }
        switch address - base {
        case 0: return 0x74726976
        case 4: return 2
        case 8: return 4
        case 0x10: return registers[0x14] == 1 ? 1 : 0
        case 0x34: return 8
        default: return registers[address - base] ?? 0
        }
    }
    static func write(_ address: UInt64, _ value: UInt32) {
        precondition(online && address >= base && address < base + 0x200)
        let offset = address - base
        if offset == 0x64 { registers[0x60] = (registers[0x60] ?? 0) & ~value }
        else { registers[offset] = value }
        if offset == 0x50 {
            precondition(!pending, "driver submitted an already outstanding descriptor")
            pending = true; notifications += 1
        }
    }
    static func complete(_ bytes: [UInt8]) {
        precondition(pending)
        let descriptor = UnsafeRawPointer(bitPattern: UInt(pointer(0x80)))!
        let address = descriptor.load(as: UInt64.self)
        let capacity = descriptor.load(fromByteOffset: 8, as: UInt32.self)
        precondition(descriptor.load(fromByteOffset: 12, as: UInt16.self) == 2)
        precondition(bytes.count <= Int(capacity))
        if !bytes.isEmpty {
            bytes.withUnsafeBytes {
                UnsafeMutableRawPointer(bitPattern: UInt(address))!.copyMemory(from: $0.baseAddress!, byteCount: $0.count)
            }
        }
        let used = UnsafeMutableRawPointer(bitPattern: UInt(pointer(0xA0)))!
        let slot = 4 + Int(completed % 8) * 8
        used.storeBytes(of: UInt32(0), toByteOffset: slot, as: UInt32.self)
        used.storeBytes(of: UInt32(bytes.count), toByteOffset: slot + 4, as: UInt32.self)
        completed &+= 1
        used.storeBytes(of: completed, toByteOffset: 2, as: UInt16.self)
        registers[0x60] = 1
        pending = false
    }
}

enum Heap {
    static var bytes = 0
    static func allocate(byteCount: Int, alignment: Int = 16) -> UnsafeMutableRawPointer? {
        bytes += byteCount
        return UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: alignment)
    }
}
func arch_irq_save() -> UInt64 { 0 }
func arch_irq_restore(_ value: UInt64) {}
func arch_dma_barrier() {}
func mmio_read32(_ address: UInt64) -> UInt32 { HostEntropyDevice.read(address) }
func mmio_write32(_ address: UInt64, _ value: UInt32) { HostEntropyDevice.write(address, value) }
func panic(_ message: StaticString) -> Never { fatalError(String(describing: message)) }
