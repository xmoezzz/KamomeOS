#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

func arch_irq_save() -> UInt64 { 0 }
func arch_irq_restore(_ mask: UInt64) {}
func mmio_read32(_ address: UInt64) -> UInt32 {
    (HostUART.position == HostUART.input.count ? 0x10 : 0) | (HostUART.blocked ? 0x20 : 0)
}
func mmio_write32(_ address: UInt64, _ value: UInt32) {
    if address == 0x09000000 { HostUART.output.append(UInt8(truncatingIfNeeded: value)) }
}

enum HostUART {
    static var input: [UInt8] = []
    static var position = 0
    static var output: [UInt8] = []
    static var blocked = false
    static func feed(_ text: String) { input += Array(text.utf8) }
    static func clear() { input = []; position = 0; output = []; blocked = false }
    static func read() -> UInt8? {
        if position == input.count { return nil }
        let byte = input[position]
        position += 1
        return byte
    }
    static var text: String { String(decoding: output, as: UTF8.self) }
}

enum ProcessManager {
    static var signals: [(Int32, Int32)] = []
    static func signalGroup(pgid: Int32, signal: Int32) -> Int64 {
        signals.append((pgid, signal))
        return 0
    }
}

enum Heap {
    static var blocks: [UInt: Int] = [:]
    static var failAfter = -1
    static var largestAllocation = 0
    static var currentBytes: Int { blocks.values.reduce(0, +) }
    static func allocate(byteCount: Int, alignment: Int = 16) -> UnsafeMutableRawPointer? {
        if failAfter == 0 { return nil }
        if failAfter > 0 { failAfter -= 1 }
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: alignment)
        blocks[UInt(bitPattern: pointer)] = byteCount
        largestAllocation = max(largestAllocation, byteCount)
        return pointer
    }
    static func deallocate(_ pointer: UnsafeMutableRawPointer) {
        precondition(blocks.removeValue(forKey: UInt(bitPattern: pointer)) != nil, "double/invalid free")
        pointer.deallocate()
    }
}

enum Clock {
    static var tick: UInt64 = 1_780_000_000_000
    static func realtimeMilliseconds() -> UInt64 { tick += 1; return tick }
}

enum Console {
    static func read() -> UInt8? { HostUART.read() }
    static func write(_ pointer: UnsafePointer<UInt8>, count: Int) {}
    static func write(_ text: StaticString) {}
    static func decimal(_ number: UInt64) {}
    static func hex(_ number: UInt64) {}
    static func line(_ text: StaticString) {}
}
