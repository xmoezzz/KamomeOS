// pselect interests are small value types: blocking and signal interruption
// never acquire a separate allocation or a pointer into syscall scratch.
struct SelectFDSet {
    static let capacity = 256
    private var word0: UInt64 = 0
    private var word1: UInt64 = 0
    private var word2: UInt64 = 0
    private var word3: UInt64 = 0

    func word(_ index: Int) -> UInt64 {
        switch index {
        case 0: return word0
        case 1: return word1
        case 2: return word2
        case 3: return word3
        default: return 0
        }
    }

    private mutating func setWord(_ index: Int, _ value: UInt64) {
        switch index {
        case 0: word0 = value
        case 1: word1 = value
        case 2: word2 = value
        case 3: word3 = value
        default: break
        }
    }

    func contains(_ descriptor: Int) -> Bool {
        guard descriptor >= 0, descriptor < Self.capacity else { return false }
        return word(descriptor / 64) & (UInt64(1) << UInt64(descriptor % 64)) != 0
    }

    mutating func insert(_ descriptor: Int) {
        guard descriptor >= 0, descriptor < Self.capacity else { return }
        let index = descriptor / 64
        setWord(index, word(index) | (UInt64(1) << UInt64(descriptor % 64)))
    }

    // The ABI permits nfds up to 1024. Bits outside nfds are padding, while
    // selected descriptors beyond the active profile must produce EBADF.
    static func decode(_ bytes: UnsafeRawPointer, count: Int, maximum: Int) -> SelectFDSet? {
        guard count >= 0, count <= 1024, maximum >= 0, maximum <= Self.capacity else { return nil }
        var result = SelectFDSet()
        for index in 0..<((count + 63) / 64) {
            let validBits = min(64, count - index * 64)
            let validMask = validBits == 64 ? UInt64.max : (UInt64(1) << UInt64(validBits)) - 1
            let value = bytes.loadUnaligned(fromByteOffset: index * 8, as: UInt64.self) & validMask
            let allowedBits = min(64, max(0, maximum - index * 64))
            let allowedMask = allowedBits == 64 ? UInt64.max : (UInt64(1) << UInt64(allowedBits)) - 1
            if value & ~allowedMask != 0 { return nil }
            if index < Self.capacity / 64 { result.setWord(index, value) }
        }
        return result
    }

    func encode(_ bytes: UnsafeMutableRawPointer, count: Int) {
        for index in 0..<((count + 63) / 64) {
            let validBits = min(64, count - index * 64)
            let mask = validBits == 64 ? UInt64.max : (UInt64(1) << UInt64(validBits)) - 1
            bytes.storeBytes(of: word(index) & mask, toByteOffset: index * 8, as: UInt64.self)
        }
    }
}
