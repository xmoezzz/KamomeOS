#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// Run the production allocator in a real, aligned host arena. No allocator
// logic is duplicated here; only architecture/console dependencies are replaced.
let arenaBytes = 16 * 1024 * 1024
let arena = UnsafeMutableRawPointer.allocate(byteCount: arenaBytes, alignment: 65536)
func arch_heap_start() -> UInt64 { UInt64(UInt(bitPattern: arena)) }
func arch_heap_end() -> UInt64 { arch_heap_start() + UInt64(arenaBytes) }
func arch_irq_save() -> UInt64 { 0 }
func arch_irq_restore(_ mask: UInt64) {}
func panic(_ message: StaticString) -> Never { fatalError(String(describing: message)) }
enum Console {
    static func write(_ text: StaticString) { print(text, terminator: "") }
    static func line(_ text: StaticString) { print(text) }
    static func decimal(_ number: UInt64) { print(number, terminator: "") }
    static func put(_ byte: UInt8) { print(String(UnicodeScalar(byte)), terminator: "") }
}
var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !condition() { print("FAIL heap regression: \(message)"); exit(1) }
}
func relative(_ pointer: UnsafeMutableRawPointer) -> UInt64 {
    UInt64(UInt(bitPattern: pointer)) - arch_heap_start()
}

Heap.initialize()
let initial = Heap.freeBytes()
expect(initial == UInt64(arenaBytes) && Heap.selfTest(), "clean-arena selftest")

// Two live sentinels keep free holes physically separate. The second hole was
// allocated for 100 bytes/alignment64, so it can fit100 but cannot fit129.
let firstHole = Heap.allocate(byteCount: 97)!
let guardA = Heap.allocate(byteCount: 16)!
let smallerHole = Heap.allocate(byteCount: 100, alignment: 64)!
let guardB = Heap.allocate(byteCount: 16)!
guardA.storeBytes(of: UInt64(0x1122334455667788), as: UInt64.self)
guardB.storeBytes(of: UInt64(0x8877665544332211), as: UInt64.self)
Heap.deallocate(firstHole)
Heap.deallocate(smallerHole)
let fragmentedFree = Heap.freeBytes()

// Reproduce the old selftest's exact sequence and demonstrate valid first-fit
// behavior: the smaller replacement correctly selects an earlier free hole.
let a = Heap.allocate(byteCount: 97)!
let b = Heap.allocate(byteCount: 129, alignment: 64)!
let c = Heap.allocate(byteCount: 513, alignment: 4096)!
Heap.deallocate(b)
let smallerReplacement = Heap.allocate(byteCount: 100, alignment: 64)!
expect(smallerReplacement == smallerHole && smallerReplacement != b, "smaller request uses earlier suitable hole")
expect(UInt(bitPattern: smallerReplacement) & 63 == 0 && UInt(bitPattern: c) & 4095 == 0, "alignment remains correct")
print("First-fit proof: released129-byte payload at +\(relative(b)); replacement100-byte payload at +\(relative(smallerReplacement)); earlier hole at +\(relative(smallerHole))")
Heap.deallocate(smallerReplacement)
Heap.deallocate(a)
Heap.deallocate(c)
expect(Heap.freeBytes() == fragmentedFree, "probe fully restores free space")
expect(guardA.load(as: UInt64.self) == 0x1122334455667788 && guardB.load(as: UInt64.self) == 0x8877665544332211, "probe preserves live sentinels")

let result = Heap.selfTest()
let after = Heap.freeBytes()
let sentinels = guardA.load(as: UInt64.self) == 0x1122334455667788 && guardB.load(as: UInt64.self) == 0x8877665544332211
print("Fragmented-arena selftest: result=\(result), free_before=\(fragmentedFree), free_after=\(after), live_sentinels_intact=\(sentinels)")
expect(after == fragmentedFree && sentinels, "selftest has no leak or live-data corruption")
expect(result, "selftest must accept valid fragmented first-fit state")

Heap.deallocate(guardA)
Heap.deallocate(guardB)
expect(Heap.freeBytes() == initial, "all blocks reclaimed")
guard let entire = Heap.allocate(byteCount: arenaBytes - 48) else {
    print("FAIL heap regression: adjacent free blocks did not coalesce")
    exit(1)
}
expect(Heap.freeBytes() == 0, "coalesced arena supports one maximum-size allocation")
let pressure = MemoryPressure.generation
expect(Heap.allocate(byteCount: 64) == nil && MemoryPressure.generation != pressure,
       "actual exhaustion records pressure for a later safe reclaim boundary")
expect(MemoryPressure.score(residentPages: 999, adjustment: -1000, totalPages: 10000) == nil,
       "OOM protection excludes even the largest protected process")
expect(MemoryPressure.score(residentPages: 100, adjustment: 500, totalPages: 10000)! >
       MemoryPressure.score(residentPages: 4000, adjustment: 0, totalPages: 10000)!,
       "explicit OOM adjustment changes victim priority")
entire.storeBytes(of: UInt8(0x5A), as: UInt8.self)
entire.storeBytes(of: UInt8(0xA5), toByteOffset: arenaBytes - 49, as: UInt8.self)
expect(entire.load(as: UInt8.self) == 0x5A && entire.load(fromByteOffset: arenaBytes - 49, as: UInt8.self) == 0xA5, "whole-arena payload boundaries")
Heap.deallocate(entire)
expect(Heap.freeBytes() == initial && Heap.selfTest(), "final reclamation and clean selftest")
arena.deallocate()
print("PASS production heap regression: \(checks) assertions")
