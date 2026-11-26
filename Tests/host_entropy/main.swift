#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

var checks = 0
func expect(_ value: @autoclosure () -> Bool, _ label: String) {
    checks += 1
    if !value() { print("FAIL entropy: \(label)"); exit(1) }
}
var destination = [UInt8](repeating: 0xcc, count: 24)
func execRead() -> Int64 {
    destination.withUnsafeMutableBytes { Entropy.execRandom(into: $0.baseAddress!.advanced(by: 4)) }
}
func ordinaryRead(_ count: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: count)
    let result = bytes.withUnsafeMutableBytes { Entropy.read(into: $0.baseAddress!, count: count) }
    expect(result == Int64(count), "ordinary read obtains its complete available bytes")
    return bytes
}
func values(_ start: Int, _ count: Int) -> [UInt8] {
    (start..<(start + count)).map { UInt8(truncatingIfNeeded: $0) }
}
func untouched() -> Bool { destination.allSatisfy { $0 == 0xcc } }
func guardsIntact() -> Bool {
    destination.prefix(4).allSatisfy { $0 == 0xcc } && destination.suffix(4).allSatisfy { $0 == 0xcc }
}
expect(execRead() == -19 && untouched(), "missing device does not supply fabricated bytes or alter output")
expect(!Entropy.initialize() && Heap.bytes == 0, "absent transport has no allocated queue")
HostEntropyDevice.online = true
expect(Entropy.initialize() && Entropy.present, "real driver negotiates the fixture virtio transport")
expect(Heap.bytes == 16384 && HostEntropyDevice.pending, "one coherent queue allocation and initial request")
expect(execRead() == -11 && untouched(), "pending DMA is nonblocking and leaves all caller bytes untouched")
HostEntropyDevice.complete(values(1, 3))
expect(execRead() == -11 && untouched(), "first three bytes are retained privately across EAGAIN")
HostEntropyDevice.complete(values(4, 5))
expect(execRead() == -11 && untouched(), "second short completion accumulates without exposing a partial tuple")
HostEntropyDevice.complete([])
expect(execRead() == -11 && untouched() && HostEntropyDevice.pending,
    "empty completion resubmits and preserves the eight already gathered bytes")
HostEntropyDevice.complete(values(9, 8))
expect(execRead() == 16 && Array(destination[4..<20]) == values(1, 16) && guardsIntact(),
    "3+5+0+8 device bytes become one exact tuple in original order")
let scratch = UnsafePointer<UInt8>(bitPattern: UInt(HostEntropyDevice.pointer(0x80) + 256))!
expect((0..<16).allSatisfy { scratch[$0] == 0 }, "delivered private scratch is wiped")

destination = [UInt8](repeating: 0xcc, count: 24)
expect(execRead() == -11 && untouched(), "delivered bytes are not reused when the next tuple is pending")
HostEntropyDevice.complete(values(80, 32))
expect(ordinaryRead(8) == values(80, 8), "ordinary entropy reads precede a tuple without duplication")
expect(execRead() == 16 && Array(destination[4..<20]) == values(88, 16) && guardsIntact(),
    "exec consumes exactly its sixteen bytes from a shared completed buffer")
expect(ordinaryRead(8) == values(104, 8), "remaining buffer bytes stay available to ordinary readers")

// Cross the eight-entry used-ring wrap repeatedly with short completions.
for iteration in 0..<10 {
    destination = [UInt8](repeating: 0xcc, count: 24)
    let start = 120 + iteration * 16
    HostEntropyDevice.complete(values(start, 1))
    expect(execRead() == -11 && untouched(), "one-byte completion waits without a caller-visible partial write")
    HostEntropyDevice.complete(values(start + 1, 15))
    expect(execRead() == 16 && Array(destination[4..<20]) == values(start, 16) && guardsIntact(),
        "used-ring wrap preserves exact entropy ordering and tuple boundaries")
}
expect(HostEntropyDevice.pending && Heap.bytes == 16384,
    "fragmented retries leave one request outstanding and allocate no extra kernel memory")
print("PASS entropy native: \(checks) checks; exact exec tuples, fragmented DMA, EAGAIN, interleaved readers and used-ring wrap")
