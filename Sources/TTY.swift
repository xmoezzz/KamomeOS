// A bounded N_TTY-style line discipline for the single PL011 console.
// User pointers never enter this file. Root syscall code owns controlling-session
// checks, process-group membership, and background SIGTTIN/SIGTTOU policy.
// UART input is consumed only while enabled, leaving the rescue shell untouched.
// Input signals are queued by read/poll and delivered only from service(), on the
// scheduler stack: terminating a process must not free a context inside VFS I/O.
enum TTY {
    static let queueCapacity = 4096
    static let lineCapacity = 1024
    static let termiosBytes = 36

    private static let uart: UInt64 = 0x09000000
    private static let isig: UInt32 = 1
    private static let icanon: UInt32 = 2
    private static let echo: UInt32 = 8
    private static let echoe: UInt32 = 0x10
    private static let echok: UInt32 = 0x20
    private static let echonl: UInt32 = 0x40
    private static let noflsh: UInt32 = 0x80
    private static let tostop: UInt32 = 0x100
    private static let echoctl: UInt32 = 0x200
    private static let echoke: UInt32 = 0x800
    private static let iexten: UInt32 = 0x8000

    private static var settings: UnsafeMutablePointer<UInt8>? = nil
    private static var input: UnsafeMutablePointer<UInt8>? = nil
    private static var marks: UnsafeMutablePointer<UInt8>? = nil
    private static var edit: UnsafeMutablePointer<UInt8>? = nil
    private static var widths: UnsafeMutablePointer<UInt8>? = nil
    private static var output: UnsafeMutablePointer<UInt8>? = nil
    private static var inputHead = 0
    private static var inputCount = 0
    private static var records = 0
    private static var lineCount = 0
    private static var linePending = false
    private static var emptyEOF = false
    private static var literalNext = false
    private static var outputHead = 0
    private static var outputCount = 0
    private static var outputStopped = false
    private static var column = 0
    private static var enabled = false
    private(set) static var sessionID: Int32 = 0
    private(set) static var foregroundGroup: Int32 = 0
    private static var rows: UInt16 = 24
    private static var columns: UInt16 = 80
    private static var xPixels: UInt16 = 0
    private static var yPixels: UInt16 = 0
    private static var pendingInterrupt: Int32 = 0
    private static var pendingQuit: Int32 = 0
    private static var pendingSuspend: Int32 = 0
    private static var pendingWindow: Int32 = 0

    private static func flag(_ offset: Int) -> UInt32 {
        UnsafeRawPointer(settings!).loadUnaligned(fromByteOffset: offset, as: UInt32.self)
    }

    private static func setFlag(_ offset: Int, _ value: UInt32) {
        UnsafeMutableRawPointer(settings!).storeBytes(of: value, toByteOffset: offset, as: UInt32.self)
    }

    private static func control(_ index: Int, _ byte: UInt8) -> Bool {
        settings![17 + index] != 0 && settings![17 + index] == byte
    }

    static var tostopEnabled: Bool { settings != nil && flag(12) & tostop != 0 }

    static func initialize() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if settings != nil { return true }
        let size = 64 + queueCapacity * 3 + lineCapacity * 2
        guard let memory = Heap.allocate(byteCount: size) else { return false }
        let bytes = memory.bindMemory(to: UInt8.self, capacity: size)
        bytes.initialize(repeating: 0, count: size)
        settings = bytes
        input = bytes.advanced(by: 64)
        marks = input!.advanced(by: queueCapacity)
        output = marks!.advanced(by: queueCapacity)
        edit = output!.advanced(by: queueCapacity)
        widths = edit!.advanced(by: lineCapacity)
        setFlag(0, 0x500) // ICRNL | IXON
        setFlag(4, 5) // OPOST | ONLCR
        setFlag(8, 0x10B2) // B115200 | CS8 | CREAD
        setFlag(12, isig | icanon | echo | echoe | echok | echoctl | echoke | iexten)
        settings![17] = 3       // VINTR ^C
        settings![18] = 28      // VQUIT ^\
        settings![19] = 127     // VERASE DEL
        settings![20] = 21      // VKILL ^U
        settings![21] = 4       // VEOF ^D
        settings![23] = 1       // VMIN
        settings![25] = 17      // VSTART ^Q
        settings![26] = 19      // VSTOP ^S
        settings![27] = 26      // VSUSP ^Z
        settings![29] = 18      // VREPRINT ^R
        settings![31] = 23      // VWERASE ^W
        settings![32] = 22      // VLNEXT ^V
        return true
    }

    static func setEnabled(_ value: Bool) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        enabled = value
    }

    // The process layer authorizes session attachment before calling this.
    @discardableResult
    static func attach(session: Int32, foregroundGroup group: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if session <= 0 || group <= 0 { return -22 }
        sessionID = session
        foregroundGroup = group
        return 0
    }

    static func detach() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        sessionID = 0
        foregroundGroup = 0
        pendingInterrupt = 0; pendingQuit = 0; pendingSuspend = 0; pendingWindow = 0
    }

    @discardableResult
    static func setForegroundGroup(_ group: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if sessionID == 0 { return -25 }
        if group <= 0 { return -22 }
        foregroundGroup = group
        return 0
    }

    private static func flushOutput() {
        if outputStopped { return }
        while outputCount > 0 && mmio_read32(uart + 0x18) & 0x20 == 0 {
            mmio_write32(uart, UInt32(output![outputHead]))
            outputHead = (outputHead + 1) % queueCapacity
            outputCount -= 1
        }
    }

    private static func queueOutput(_ byte: UInt8) -> Bool {
        if outputCount == queueCapacity { return false }
        output![(outputHead + outputCount) % queueCapacity] = byte
        outputCount += 1
        if byte == 13 { column = 0 }
        else if byte == 8 { if column > 0 { column -= 1 } }
        else if byte == 9 { column = (column + 8) & ~7 }
        else if byte >= 32 && byte != 127 { column += 1 }
        // Only the tab position is needed beyond the bounded display width.
        if column > 1048576 { column &= 7 }
        return true
    }

    private static func emit(_ original: UInt8) -> Bool {
        flushOutput()
        let flags = flag(4)
        var byte = original
        if flags & 1 != 0 {
            if flags & 2 != 0 && byte >= 97 && byte <= 122 { byte -= 32 } // OLCUC
            if flags & 8 != 0 && byte == 13 { byte = 10 } // OCRNL
            if flags & 0x10 != 0 && byte == 13 && column == 0 { return true } // ONOCR
            if byte == 10 && flags & 4 != 0 {
                if queueCapacity - outputCount < 2 { return false }
                _ = queueOutput(13)
                _ = queueOutput(10)
                flushOutput()
                return true
            }
            if byte == 10 && flags & 0x20 != 0 { column = 0 } // ONLRET
        }
        let accepted = queueOutput(byte)
        flushOutput()
        return accepted
    }

    @discardableResult
    private static func echoByte(_ byte: UInt8) -> UInt8 {
        if flag(12) & echo == 0 {
            if byte == 10 && flag(12) & (icanon | echonl) == (icanon | echonl) { _ = emit(10) }
            return 0
        }
        if flag(12) & echoctl != 0 && ((byte < 32 && byte != 9 && byte != 10) || byte == 127) {
            _ = emit(94)
            _ = emit(byte == 127 ? 63 : byte + 64)
            return 2
        }
        let before = column
        _ = emit(byte)
        if byte == 9 { return UInt8(8 - (before & 7)) }
        return byte == 10 || byte == 13 ? 0 : 1
    }

    private static func eraseCharacter() {
        if lineCount == 0 { return }
        let end = lineCount
        lineCount -= 1
        if flag(0) & 0x4000 != 0 {
            while lineCount > 0 && edit![lineCount] & 0xC0 == 0x80 { lineCount -= 1 }
        }
        if flag(12) & echo == 0 { return }
        if flag(12) & echoe != 0 {
            var width = 0
            for i in lineCount..<end { width += Int(widths![i]) }
            if flag(0) & 0x4000 != 0 && end - lineCount > 1 { width = 1 }
            for _ in 0..<width { _ = emit(8); _ = emit(32); _ = emit(8) }
        } else { _ = echoByte(settings![19]) }
    }

    private static func flushInput(discardHardware: Bool = false) {
        inputHead = 0; inputCount = 0; records = 0
        lineCount = 0; linePending = false; emptyEOF = false; literalNext = false
        if discardHardware && enabled {
            for _ in 0..<queueCapacity { if Console.read() == nil { break } }
        }
    }

    private static func queueInput(_ byte: UInt8, mark: UInt8) {
        let tail = (inputHead + inputCount) % queueCapacity
        input![tail] = byte
        marks![tail] = mark
        inputCount += 1
        if mark != 0 { records += 1 }
    }

    private static func commitLine() {
        if !linePending { return }
        if flag(12) & icanon != 0 {
            let needed = emptyEOF ? 1 : lineCount
            if queueCapacity - inputCount < needed { return }
            if emptyEOF { queueInput(0, mark: 2) }
            else {
                for i in 0..<lineCount { queueInput(edit![i], mark: i == lineCount - 1 ? 1 : 0) }
            }
            lineCount = 0; linePending = false; emptyEOF = false
        } else {
            let amount = min(lineCount, queueCapacity - inputCount)
            for i in 0..<amount { queueInput(edit![i], mark: 0) }
            if amount < lineCount {
                for i in amount..<lineCount { edit![i - amount] = edit![i] }
            }
            lineCount -= amount
            linePending = lineCount != 0
            emptyEOF = false
        }
    }

    private static func signalCharacter(_ byte: UInt8, signal: Int32) {
        let group = foregroundGroup
        if flag(12) & noflsh == 0 {
            flushInput()
            outputHead = 0; outputCount = 0
        }
        outputStopped = false
        _ = echoByte(byte)
        if flag(12) & echo != 0 { _ = emit(10) }
        if group <= 0 { return }
        if signal == 2 { pendingInterrupt = group }
        else if signal == 3 { pendingQuit = group }
        else if signal == 20 { pendingSuspend = group }
    }

    private static func receive(_ original: UInt8) {
        var byte = original
        let inputFlags = flag(0)
        let local = flag(12)
        if inputFlags & 0x20 != 0 { byte &= 0x7F } // ISTRIP
        if byte == 13 {
            if inputFlags & 0x80 != 0 { return } // IGNCR
            if inputFlags & 0x100 != 0 { byte = 10 } // ICRNL
        } else if byte == 10 && inputFlags & 0x40 != 0 { byte = 13 } // INLCR
        if !literalNext {
            if inputFlags & 0x400 != 0 {
                if control(8, byte) { outputStopped = false; flushOutput(); return }
                if control(9, byte) { outputStopped = true; return }
                if outputStopped && inputFlags & 0x800 != 0 { outputStopped = false; flushOutput() }
            }
            if local & isig != 0 {
                if control(0, byte) { signalCharacter(byte, signal: 2); return }
                if control(1, byte) { signalCharacter(byte, signal: 3); return }
                if control(10, byte) { signalCharacter(byte, signal: 20); return }
            }
        }
        commitLine()
        if linePending { if inputFlags & 0x2000 != 0 { _ = emit(7) }; return }
        if local & icanon == 0 {
            literalNext = false
            if inputCount < queueCapacity { queueInput(byte, mark: 0); _ = echoByte(byte) }
            else if inputFlags & 0x2000 != 0 { _ = emit(7) }
            return
        }
        if !literalNext {
            if control(2, byte) { eraseCharacter(); return }
            if control(3, byte) {
                if local & (echo | echoe | echoke) == (echo | echoe | echoke) {
                    while lineCount > 0 { eraseCharacter() }
                } else {
                    lineCount = 0
                    if local & echo != 0 {
                        _ = echoByte(byte)
                        if local & echok != 0 { _ = emit(10) }
                    }
                }
                return
            }
            if local & iexten != 0 {
                if control(14, byte) {
                    while lineCount > 0 && (edit![lineCount - 1] == 32 || edit![lineCount - 1] == 9) { eraseCharacter() }
                    while lineCount > 0 && edit![lineCount - 1] != 32 && edit![lineCount - 1] != 9 { eraseCharacter() }
                    return
                }
                if control(15, byte) {
                    literalNext = true
                    if local & echo != 0 { _ = emit(94); _ = emit(8) }
                    return
                }
                if control(12, byte) {
                    _ = echoByte(byte); _ = emit(10)
                    for i in 0..<lineCount { widths![i] = echoByte(edit![i]) }
                    return
                }
            }
            if control(4, byte) {
                emptyEOF = lineCount == 0
                linePending = true
                commitLine()
                return
            }
            if byte == 10 || control(11, byte) || (local & iexten != 0 && control(16, byte)) {
                edit![lineCount] = byte
                widths![lineCount] = echoByte(byte)
                lineCount += 1
                linePending = true
                commitLine()
                return
            }
        }
        literalNext = false
        if lineCount < lineCapacity - 1 {
            edit![lineCount] = byte
            widths![lineCount] = echoByte(byte)
            lineCount += 1
        } else { _ = emit(7) }
    }

    private static func pump() {
        guard enabled, settings != nil else { return }
        commitLine()
        for _ in 0..<256 {
            guard let byte = Console.read() else { break }
            receive(byte)
        }
        flushOutput()
    }

    static func service() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !enabled { return }
        pump()
        // Clear before callbacks: a signal may stop/exit any foreground process.
        let interrupt = pendingInterrupt; pendingInterrupt = 0
        let quit = pendingQuit; pendingQuit = 0
        let suspend = pendingSuspend; pendingSuspend = 0
        let window = pendingWindow; pendingWindow = 0
        if interrupt > 0 { _ = ProcessManager.signalGroup(pgid: interrupt, signal: 2) }
        if quit > 0 { _ = ProcessManager.signalGroup(pgid: quit, signal: 3) }
        if suspend > 0 { _ = ProcessManager.signalGroup(pgid: suspend, signal: 20) }
        if window > 0 { _ = ProcessManager.signalGroup(pgid: window, signal: 28) }
    }

    static func read(buffer: UnsafeMutableRawPointer, count: Int, nonblocking: Bool) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if count < 0 { return -22 }
        if count == 0 { return 0 }
        if !enabled || settings == nil { return -11 }
        pump()
        let canonical = flag(12) & icanon != 0
        if canonical && records == 0 { return -11 }
        if inputCount == 0 {
            return !canonical && !nonblocking && settings![23] == 0 ? 0 : -11
        }
        let destination = buffer.assumingMemoryBound(to: UInt8.self)
        var amount = 0
        while amount < count && inputCount > 0 {
            let mark = marks![inputHead]
            let byte = input![inputHead]
            inputHead = (inputHead + 1) % queueCapacity
            inputCount -= 1
            if mark != 0 { records -= 1 }
            if mark != 2 { destination[amount] = byte; amount += 1 }
            if canonical && mark != 0 { break }
        }
        commitLine()
        return Int64(amount)
    }

    static func write(buffer: UnsafeRawPointer, count: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if count < 0 { return -22 }
        if count == 0 { return 0 }
        if settings == nil { return -11 }
        let source = buffer.assumingMemoryBound(to: UInt8.self)
        var amount = 0
        while amount < count && emit(source[amount]) { amount += 1 }
        return amount == 0 ? -11 : Int64(amount)
    }

    static func poll(events: Int16) -> Int16 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if settings == nil { return 0 }
        pump()
        var ready: Int16 = 0
        if enabled && (flag(12) & icanon != 0 ? records > 0 : inputCount > 0) { ready |= 1 }
        if queueCapacity - outputCount >= 2 { ready |= 4 }
        return ready & events
    }

    private static func setTermios(_ source: UnsafeRawPointer, request: UInt64) -> Int64 {
        let inputFlags = source.loadUnaligned(as: UInt32.self)
        let outputFlags = source.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
        let controlFlags = source.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        let local = source.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
        let chars = source.assumingMemoryBound(to: UInt8.self)
        let supportedInput: UInt32 = 0x1 | 0x4 | 0x20 | 0x40 | 0x80 | 0x100 | 0x400 | 0x800 | 0x2000 | 0x4000
        let supportedLocal = isig | icanon | echo | echoe | echok | echonl | noflsh | tostop | echoctl | echoke | iexten
        if inputFlags & ~supportedInput != 0 || outputFlags & ~UInt32(0x3F) != 0 || local & ~supportedLocal != 0 { return -95 }
        // Hardware framing/baud changes are unsupported, rather than silently
        // claiming to reconfigure a fixed 115200 8N1 UART.
        if controlFlags & ~UInt32(0x800) != 0x10B2 || chars[16] != 0 { return -95 }
        if local & icanon == 0 && (chars[22] != 0 || chars[23] > 1) { return -95 }
        if request == 0x5403 || request == 0x5404 {
            flushOutput()
            if outputCount != 0 { return -11 }
            // With no software output pending, only the bounded UART FIFO can
            // remain; wait for those bytes before changing terminal settings.
            while mmio_read32(uart + 0x18) & 8 != 0 {}
        }
        let oldCanonical = flag(12) & icanon != 0
        let newCanonical = local & icanon != 0
        for i in 0..<termiosBytes { settings![i] = chars[i] }
        if inputFlags & 0x400 == 0 { outputStopped = false }
        if request == 0x5404 { flushInput(discardHardware: true) }
        else if oldCanonical != newCanonical {
            if !newCanonical {
                // Remove EOF tokens and record delimiters, retaining all bytes.
                let original = inputCount
                records = 0
                for _ in 0..<original {
                    let byte = input![inputHead]
                    let mark = marks![inputHead]
                    inputHead = (inputHead + 1) % queueCapacity
                    inputCount -= 1
                    if mark != 2 { queueInput(byte, mark: 0) }
                }
                linePending = lineCount != 0
                emptyEOF = false
                commitLine()
            } else {
                // Previously received raw bytes stay readable as one record.
                records = inputCount == 0 ? 0 : 1
                for i in 0..<inputCount { marks![(inputHead + i) % queueCapacity] = i == inputCount - 1 ? 1 : 0 }
                if lineCount != 0 { linePending = true; commitLine() }
            }
            literalNext = false
        }
        flushOutput()
        return 0
    }

    // Group/session authorization is performed by the syscall/process layer.
    static func ioctl(request: UInt64, argument: UInt64, buffer: UnsafeMutableRawPointer) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard settings != nil else { return -5 }
        switch request {
        case 0x5401:
            for i in 0..<termiosBytes { buffer.storeBytes(of: settings![i], toByteOffset: i, as: UInt8.self) }
            return 0
        case 0x5402, 0x5403, 0x5404: return setTermios(UnsafeRawPointer(buffer), request: request)
        case 0x540A: // TCXONC
            if argument == 0 { outputStopped = true }
            else if argument == 1 { outputStopped = false; flushOutput() }
            else if argument == 2 || argument == 3 { return emit(settings![argument == 2 ? 26 : 25]) ? 0 : -11 }
            else { return -22 }
            return 0
        case 0x540B: // TCFLSH
            if argument > 2 { return -22 }
            if argument == 0 || argument == 2 { flushInput(discardHardware: true) }
            if argument == 1 || argument == 2 { outputHead = 0; outputCount = 0 }
            return 0
        case 0x540F:
            if sessionID == 0 { return -25 }
            buffer.storeBytes(of: foregroundGroup, as: Int32.self)
            return 0
        case 0x5410: return setForegroundGroup(buffer.loadUnaligned(as: Int32.self))
        case 0x5411:
            buffer.storeBytes(of: Int32(outputCount), as: Int32.self)
            return 0
        case 0x5413:
            buffer.storeBytes(of: rows, as: UInt16.self)
            buffer.storeBytes(of: columns, toByteOffset: 2, as: UInt16.self)
            buffer.storeBytes(of: xPixels, toByteOffset: 4, as: UInt16.self)
            buffer.storeBytes(of: yPixels, toByteOffset: 6, as: UInt16.self)
            return 0
        case 0x5414:
            let newRows = buffer.loadUnaligned(as: UInt16.self)
            let newColumns = buffer.loadUnaligned(fromByteOffset: 2, as: UInt16.self)
            let newX = buffer.loadUnaligned(fromByteOffset: 4, as: UInt16.self)
            let newY = buffer.loadUnaligned(fromByteOffset: 6, as: UInt16.self)
            if rows != newRows || columns != newColumns || xPixels != newX || yPixels != newY { pendingWindow = foregroundGroup }
            rows = newRows; columns = newColumns; xPixels = newX; yPixels = newY
            return 0
        case 0x541B:
            pump()
            var count = 0
            for i in 0..<inputCount where marks![(inputHead + i) % queueCapacity] != 2 { count += 1 }
            buffer.storeBytes(of: Int32(count), as: Int32.self)
            return 0
        case 0x5422: detach(); return 0
        case 0x5423: return buffer.loadUnaligned(as: Int32.self) == 0 ? 0 : -95
        case 0x5424: buffer.storeBytes(of: Int32(0), as: Int32.self); return 0
        case 0x5429:
            if sessionID == 0 { return -25 }
            buffer.storeBytes(of: sessionID, as: Int32.self)
            return 0
        default: return -25
        }
    }
}
