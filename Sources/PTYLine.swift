// Software line discipline for one PTY pair. This state never touches PL011 or
// the console TTY. Kernel pointers only; callers hold the VFS IRQ exclusion.
// Noncanonical VTIME and VMIN > 1 require per-reader timers and are rejected.
struct PTYLine {
    static let capacity = 4096
    static let lineCapacity = 1024
    static let storageBytes = 64 + capacity * 3 + lineCapacity * 2
    var storage: UnsafeMutablePointer<UInt8>
    var inputHead = 0
    var inputCount = 0
    var records = 0
    var lineCount = 0
    var linePending = false
    var emptyEOF = false
    var literalNext = false
    var outputHead = 0
    var outputCount = 0
    var outputStopped = false
    var column = 0
    var rows: UInt16 = 0
    var columns: UInt16 = 0
    var xPixels: UInt16 = 0
    var yPixels: UInt16 = 0

    private var input: UnsafeMutablePointer<UInt8> { storage.advanced(by: 64) }
    private var marks: UnsafeMutablePointer<UInt8> { input.advanced(by: Self.capacity) }
    private var output: UnsafeMutablePointer<UInt8> { marks.advanced(by: Self.capacity) }
    private var edit: UnsafeMutablePointer<UInt8> { output.advanced(by: Self.capacity) }
    private var widths: UnsafeMutablePointer<UInt8> { edit.advanced(by: Self.lineCapacity) }
    private func flag(_ offset: Int) -> UInt32 {
        UnsafeRawPointer(storage).loadUnaligned(fromByteOffset: offset, as: UInt32.self)
    }
    private func control(_ index: Int, _ byte: UInt8) -> Bool {
        storage[17 + index] != 0 && storage[17 + index] == byte
    }
    var canonical: Bool { flag(12) & 2 != 0 }
    var readable: Bool { canonical ? records > 0 : inputCount > 0 }
    var acceptsInput: Bool { !linePending && (canonical || inputCount < Self.capacity) }
    var acceptsOutput: Bool { !outputStopped && Self.capacity - outputCount >= 2 }

    init(storage: UnsafeMutablePointer<UInt8>) {
        self.storage = storage
        storage.initialize(repeating: 0, count: Self.storageBytes)
        let raw = UnsafeMutableRawPointer(storage)
        raw.storeBytes(of: UInt32(0x500), as: UInt32.self) // ICRNL | IXON
        raw.storeBytes(of: UInt32(5), toByteOffset: 4, as: UInt32.self) // OPOST | ONLCR
        raw.storeBytes(of: UInt32(0xbf), toByteOffset: 8, as: UInt32.self) // B38400 | CS8 | CREAD
        raw.storeBytes(of: UInt32(0x8a3b), toByteOffset: 12, as: UInt32.self)
        storage[17] = 3; storage[18] = 28; storage[19] = 127; storage[20] = 21
        storage[21] = 4; storage[23] = 1; storage[25] = 17; storage[26] = 19
        storage[27] = 26; storage[29] = 18; storage[31] = 23; storage[32] = 22
    }

    @discardableResult
    private mutating func queueOutput(_ byte: UInt8) -> Bool {
        if outputCount == Self.capacity { return false }
        output[(outputHead + outputCount) % Self.capacity] = byte; outputCount += 1
        if byte == 13 { column = 0 }
        else if byte == 8 { if column > 0 { column -= 1 } }
        else if byte == 9 { column = (column + 8) & ~7 }
        else if byte >= 32 && byte != 127 { column += 1 }
        if column > 1048576 { column &= 7 }
        return true
    }

    @discardableResult
    private mutating func emit(_ original: UInt8) -> Bool {
        if outputStopped { return false }
        let flags = flag(4)
        var byte = original
        if flags & 1 != 0 {
            if flags & 2 != 0 && byte >= 97 && byte <= 122 { byte -= 32 }
            if flags & 8 != 0 && byte == 13 { byte = 10 }
            if flags & 0x10 != 0 && byte == 13 && column == 0 { return true }
            if byte == 10 && flags & 4 != 0 {
                if Self.capacity - outputCount < 2 { return false }
                queueOutput(13); queueOutput(10); return true
            }
            if byte == 10 && flags & 0x20 != 0 { column = 0 }
        }
        return queueOutput(byte)
    }

    @discardableResult
    private mutating func echoByte(_ byte: UInt8) -> UInt8 {
        let local = flag(12)
        if local & 8 == 0 {
            if byte == 10 && local & 0x42 == 0x42 { emit(10) }
            return 0
        }
        if local & 0x200 != 0 && ((byte < 32 && byte != 9 && byte != 10) || byte == 127) {
            emit(94); emit(byte == 127 ? 63 : byte + 64); return 2
        }
        let before = column
        emit(byte)
        return byte == 9 ? UInt8(8 - (before & 7)) : (byte == 10 || byte == 13 ? 0 : 1)
    }

    private mutating func erase() {
        if lineCount == 0 { return }
        let end = lineCount
        lineCount -= 1
        if flag(0) & 0x4000 != 0 {
            while lineCount > 0 && edit[lineCount] & 0xc0 == 0x80 { lineCount -= 1 }
        }
        if flag(12) & 8 == 0 { return }
        if flag(12) & 0x10 == 0 { echoByte(storage[19]); return }
        var width = 0
        for i in lineCount..<end { width += Int(widths[i]) }
        if flag(0) & 0x4000 != 0 && end - lineCount > 1 { width = 1 }
        for _ in 0..<width { emit(8); emit(32); emit(8) }
    }

    mutating func flushInput() {
        inputHead = 0; inputCount = 0; records = 0; lineCount = 0
        linePending = false; emptyEOF = false; literalNext = false
    }
    mutating func flushOutput() { outputHead = 0; outputCount = 0 }

    private mutating func queueInput(_ byte: UInt8, mark: UInt8) {
        let tail = (inputHead + inputCount) % Self.capacity
        input[tail] = byte; marks[tail] = mark; inputCount += 1
        if mark != 0 { records += 1 }
    }
    private mutating func commitLine() {
        if !linePending { return }
        if canonical {
            let needed = emptyEOF ? 1 : lineCount
            if Self.capacity - inputCount < needed { return }
            if emptyEOF { queueInput(0, mark: 2) }
            else { for i in 0..<lineCount { queueInput(edit[i], mark: i == lineCount - 1 ? 1 : 0) } }
            lineCount = 0; linePending = false; emptyEOF = false
        } else {
            let amount = min(lineCount, Self.capacity - inputCount)
            for i in 0..<amount { queueInput(edit[i], mark: 0) }
            if amount < lineCount { for i in amount..<lineCount { edit[i - amount] = edit[i] } }
            lineCount -= amount; linePending = lineCount != 0; emptyEOF = false
        }
    }

    private mutating func receive(_ original: UInt8) -> Bool {
        var byte = original
        let inputFlags = flag(0), local = flag(12)
        if inputFlags & 0x20 != 0 { byte &= 0x7f }
        if byte == 13 {
            if inputFlags & 0x80 != 0 { return true }
            if inputFlags & 0x100 != 0 { byte = 10 }
        } else if byte == 10 && inputFlags & 0x40 != 0 { byte = 13 }
        if !literalNext {
            if inputFlags & 0x400 != 0 {
                if control(8, byte) { outputStopped = false; return true }
                if control(9, byte) { outputStopped = true; return true }
                if outputStopped && inputFlags & 0x800 != 0 { outputStopped = false }
            }
            if local & 1 != 0 && (control(0, byte) || control(1, byte) || control(10, byte)) {
                // There is no controlling session in this bounded PTY profile.
                // Like an unattached Linux PTY, signal characters are consumed
                // but there is no foreground process group to signal.
                if local & 0x80 == 0 { flushInput(); flushOutput() }
                outputStopped = false; echoByte(byte)
                if local & 8 != 0 { emit(10) }
                return true
            }
        }
        commitLine()
        if linePending { return false }
        if !canonical {
            if inputCount == Self.capacity { return false }
            literalNext = false; queueInput(byte, mark: 0); echoByte(byte); return true
        }
        if !literalNext {
            if control(2, byte) { erase(); return true }
            if control(3, byte) {
                if local & 0x818 == 0x818 { while lineCount > 0 { erase() } }
                else {
                    lineCount = 0
                    if local & 8 != 0 { echoByte(byte); if local & 0x20 != 0 { emit(10) } }
                }
                return true
            }
            if local & 0x8000 != 0 {
                if control(14, byte) {
                    while lineCount > 0 && (edit[lineCount - 1] == 32 || edit[lineCount - 1] == 9) { erase() }
                    while lineCount > 0 && edit[lineCount - 1] != 32 && edit[lineCount - 1] != 9 { erase() }
                    return true
                }
                if control(15, byte) { literalNext = true; if local & 8 != 0 { emit(94); emit(8) }; return true }
                if control(12, byte) {
                    echoByte(byte); emit(10)
                    for i in 0..<lineCount { widths[i] = echoByte(edit[i]) }
                    return true
                }
            }
            if control(4, byte) {
                emptyEOF = lineCount == 0; linePending = true; commitLine(); return true
            }
            if byte == 10 || control(11, byte) || (local & 0x8000 != 0 && control(16, byte)) {
                edit[lineCount] = byte; widths[lineCount] = echoByte(byte); lineCount += 1
                linePending = true; commitLine(); return true
            }
        }
        literalNext = false
        if lineCount < Self.lineCapacity - 1 {
            edit[lineCount] = byte; widths[lineCount] = echoByte(byte); lineCount += 1
        } else { emit(7) } // Keep space for the canonical delimiter.
        return true
    }

    mutating func masterWrite(_ buffer: UnsafeRawPointer, count: Int) -> Int64 {
        if count == 0 { return 0 }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        var amount = 0
        while amount < count && receive(bytes[amount]) { amount += 1 }
        return amount == 0 ? -11 : Int64(amount)
    }
    mutating func slaveWrite(_ buffer: UnsafeRawPointer, count: Int) -> Int64 {
        if count == 0 { return 0 }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        var amount = 0
        while amount < count && emit(bytes[amount]) { amount += 1 }
        return amount == 0 ? -11 : Int64(amount)
    }
    mutating func masterRead(_ buffer: UnsafeMutableRawPointer, count: Int) -> Int64 {
        if count == 0 { return 0 }
        if outputCount == 0 { return -11 }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self), amount = min(count, outputCount)
        for i in 0..<amount { bytes[i] = output[(outputHead + i) % Self.capacity] }
        outputHead = (outputHead + amount) % Self.capacity; outputCount -= amount
        return Int64(amount)
    }
    mutating func slaveRead(_ buffer: UnsafeMutableRawPointer, count: Int, nonblocking: Bool) -> Int64 {
        if count == 0 { return 0 }
        commitLine()
        if canonical && records == 0 { return -11 }
        if inputCount == 0 { return !canonical && !nonblocking && storage[23] == 0 ? 0 : -11 }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        var amount = 0
        while amount < count && inputCount > 0 {
            let mark = marks[inputHead], byte = input[inputHead]
            inputHead = (inputHead + 1) % Self.capacity; inputCount -= 1
            if mark != 0 { records -= 1 }
            if mark != 2 { bytes[amount] = byte; amount += 1 }
            if canonical && mark != 0 { break }
        }
        commitLine(); return Int64(amount)
    }

    private mutating func setTermios(_ buffer: UnsafeRawPointer, request: UInt64) -> Int64 {
        let inputFlags = buffer.loadUnaligned(as: UInt32.self)
        let outputFlags = buffer.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
        let controlFlags = buffer.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        let local = buffer.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
        let chars = buffer.assumingMemoryBound(to: UInt8.self)
        let inputMask: UInt32 = 0x6de7
        let localMask: UInt32 = 0x8bfb
        if inputFlags & ~inputMask != 0 || outputFlags & ~UInt32(0x3f) != 0
            || controlFlags & ~UInt32(0x1fff) != 0 || local & ~localMask != 0 || chars[16] != 0 { return -95 }
        if local & 2 == 0 && (chars[22] != 0 || chars[23] > 1) { return -95 }
        if (request == 0x5403 || request == 0x5404) && outputCount != 0 { return -11 }
        let wasCanonical = canonical, nowCanonical = local & 2 != 0
        for i in 0..<36 { storage[i] = chars[i] }
        if inputFlags & 0x400 == 0 { outputStopped = false }
        if request == 0x5404 { flushInput() }
        else if wasCanonical != nowCanonical {
            if !nowCanonical {
                let original = inputCount
                records = 0
                for _ in 0..<original {
                    let byte = input[inputHead], mark = marks[inputHead]
                    inputHead = (inputHead + 1) % Self.capacity; inputCount -= 1
                    if mark != 2 { queueInput(byte, mark: 0) }
                }
                linePending = lineCount > 0; emptyEOF = false; commitLine()
            } else if inputCount > 0 {
                marks[(inputHead + inputCount - 1) % Self.capacity] = 1; records = 1
            }
        }
        return 0
    }

    mutating func ioctl(master: Bool, request: UInt64, argument: UInt64, buffer: UnsafeMutableRawPointer) -> Int64 {
        switch request {
        case 0x5401:
            for i in 0..<36 { buffer.storeBytes(of: storage[i], toByteOffset: i, as: UInt8.self) }
            return 0
        case 0x5402, 0x5403, 0x5404: return setTermios(UnsafeRawPointer(buffer), request: request)
        case 0x540a:
            if argument == 0 { outputStopped = true }
            else if argument == 1 { outputStopped = false }
            else if argument == 2 || argument == 3 { return emit(storage[argument == 2 ? 26 : 25]) ? 0 : -11 }
            else { return -22 }
            return 0
        case 0x540b:
            if argument > 2 { return -22 }
            if argument == 0 || argument == 2 { flushInput() }
            if argument == 1 || argument == 2 { flushOutput() }
            return 0
        case 0x5411: buffer.storeBytes(of: Int32(master ? inputCount : outputCount), as: Int32.self); return 0
        case 0x541b:
            var available = master ? outputCount : 0
            if !master { for i in 0..<inputCount where marks[(inputHead + i) % Self.capacity] != 2 { available += 1 } }
            buffer.storeBytes(of: Int32(available), as: Int32.self); return 0
        case 0x5413:
            buffer.storeBytes(of: rows, as: UInt16.self); buffer.storeBytes(of: columns, toByteOffset: 2, as: UInt16.self)
            buffer.storeBytes(of: xPixels, toByteOffset: 4, as: UInt16.self); buffer.storeBytes(of: yPixels, toByteOffset: 6, as: UInt16.self)
            return 0
        case 0x5414:
            rows = buffer.loadUnaligned(as: UInt16.self); columns = buffer.loadUnaligned(fromByteOffset: 2, as: UInt16.self)
            xPixels = buffer.loadUnaligned(fromByteOffset: 4, as: UInt16.self); yPixels = buffer.loadUnaligned(fromByteOffset: 6, as: UInt16.self)
            return 0
        case 0x5423: return buffer.loadUnaligned(as: Int32.self) == 0 ? 0 : -95
        case 0x5424: buffer.storeBytes(of: Int32(0), as: Int32.self); return 0
        case 0x540e: return -95 // Controlling sessions require a per-process terminal identity.
        case 0x540f, 0x5410, 0x5422, 0x5429: return -25
        default: return -25
        }
    }
}
