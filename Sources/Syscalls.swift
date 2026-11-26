// Linux AArch64 syscall ABI for the implemented POSIX core. Unsupported calls
// return -ENOSYS. All user-memory access goes through checked page translation.
enum Syscalls {
    private static var scratch: UnsafeMutableRawPointer? = nil
    private static var traceCount = 0
    static let ioBytes = 16384

    static func trace(_ process: UnsafeMutablePointer<UserProcess>, _ words: UnsafePointer<UInt64>) -> Bool {
        if !BootConfiguration.traceSyscalls || traceCount >= 16384 { return false }
        if BootConfiguration.traceOCI {
            if words[8] == 98 || words[8] == 101 || words[8] == 113 || words[8] == 131
                || words[8] == 124 || words[8] == 139 || words[8] == 172 || words[8] == 178 { return false }
            guard let shared = process.pointee.shared, let name = shared.pointee.executable else { return false }
            var found = false
            if shared.pointee.executableLength >= 4 {
                for i in 0...(shared.pointee.executableLength - 4) {
                    if name[i] == 114 && name[i + 1] == 117 && name[i + 2] == 110 && name[i + 3] == 99 { found = true; break }
                }
            }
            if !found { return false }
        }
        traceCount += 1
        Console.write("SVC pid="); Console.decimal(UInt64(process.pointee.pid))
        Console.write(" nr="); Console.decimal(words[8])
        for i in 0..<6 { Console.put(32); Console.hex(words[i]) }
        Console.put(10)
        return true
    }

    static func traceResult(tid: Int32, number: UInt64, result: Int64?) {
        Console.write("SVC return pid="); Console.decimal(UInt64(tid))
        Console.write(" nr="); Console.decimal(number)
        if let result { Console.write(" result="); Console.hex(UInt64(bitPattern: result)) }
        else { Console.write(" blocked") }
        Console.put(10)
    }

    static func initialize() -> Bool {
        scratch = Heap.allocate(byteCount: 32768)
        return scratch != nil
    }

    static func buffer() -> UnsafeMutableRawPointer {
        guard let scratch else { panic("syscall buffers not initialized") }
        return scratch
    }
    private static func pathBuffer(_ index: Int = 0) -> UnsafeMutablePointer<UInt8> {
        buffer().advanced(by: 16384 + index * 512).assumingMemoryBound(to: UInt8.self)
    }
    private static func path(_ process: UnsafeMutablePointer<UserProcess>, _ address: UInt64, _ index: Int = 0) -> Int64 {
        UserMemory.string(root: process.pointee.root, address: address, into: pathBuffer(index), maximum: 256)
    }
    static func valid(_ p: UnsafeMutablePointer<UserProcess>, _ address: UInt64, _ count: Int, write: Bool) -> Bool {
        count >= 0 && VirtualMemory.validate(root: p.pointee.root, address: address, length: UInt64(count), write: write)
    }
    static func copyOut(_ p: UnsafeMutablePointer<UserProcess>, _ address: UInt64, _ count: Int) -> Bool {
        VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(buffer()), user: address, count: count)
    }
    static func clear(_ count: Int) {
        let bytes = buffer().assumingMemoryBound(to: UInt8.self)
        for i in 0..<count { bytes[i] = 0 }
    }
    static func zeroUser(_ p: UnsafeMutablePointer<UserProcess>, address: UInt64, count: Int) -> Bool {
        guard count <= ioBytes else { return false }
        clear(count)
        return copyOut(p, address, count)
    }

    static func io(_ p: UnsafeMutablePointer<UserProcess>, write: Bool, fd: Int32,
                   address: UInt64, count: UInt64, offset: Int64? = nil) -> Int64 {
        guard let files = p.pointee.context, count <= UInt64(Int.max) else { return -22 }
        if offset == nil, let result = terminalAccess(p, fd: fd, writing: write) { return result }
        if write && offset == nil && count > UInt64(POSIXVFS.socketCapacity) && POSIXVFS.isSequencedPacket(files, fd: fd) { return -90 }
        let amount = Int(count < UInt64(ioBytes) ? count : UInt64(ioBytes))
        guard valid(p, address, amount, write: !write) else { return -14 }
        if write {
            guard VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: buffer(), count: amount) else { return -14 }
            if let offset { return POSIXVFS.pwrite(files, fd: fd, buffer: UnsafeRawPointer(buffer()), count: amount, offset: offset) }
            return POSIXVFS.write(files, fd: fd, buffer: UnsafeRawPointer(buffer()), count: amount)
        }
        let result: Int64
        if let offset { result = POSIXVFS.pread(files, fd: fd, buffer: buffer(), count: amount, offset: offset) }
        else { result = POSIXVFS.read(files, fd: fd, buffer: buffer(), count: amount) }
        if result > 0 && !copyOut(p, address, Int(result)) { return -14 }
        return result
    }

    static func pollDescriptors(_ p: UnsafeMutablePointer<UserProcess>, address: UInt64, count: UInt64) -> Int64 {
        guard count <= UInt64(POSIXVFS.maximumDescriptors), let files = p.pointee.context else { return -22 }
        let bytes = Int(count) * 8
        guard valid(p, address, bytes, write: true),
              VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: buffer(), count: bytes) else { return -14 }
        var ready: Int64 = 0
        for i in 0..<Int(count) {
            let fd = buffer().load(fromByteOffset: i * 8, as: Int32.self)
            let events = buffer().load(fromByteOffset: i * 8 + 4, as: Int16.self)
            let returned: Int16 = fd < 0 ? 0 : POSIXVFS.poll(files, fd: fd, events: events)
            buffer().storeBytes(of: returned, toByteOffset: i * 8 + 6, as: Int16.self)
            if returned != 0 { ready += 1 }
        }
        return copyOut(p, address, bytes) ? ready : -14
    }

    static func duration(_ p: UnsafeMutablePointer<UserProcess>, _ address: UInt64) -> UInt64? {
        guard VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: buffer(), count: 16) else { return nil }
        let seconds = buffer().load(as: Int64.self)
        let nanoseconds = buffer().load(fromByteOffset: 8, as: Int64.self)
        guard seconds >= 0, nanoseconds >= 0, nanoseconds < 1_000_000_000,
              UInt64(seconds) <= (UInt64.max - 999) / 1000 else { return nil }
        return UInt64(seconds) * 1000 + (UInt64(nanoseconds) + 999999) / 1000000
    }

    static func relativeDeadline(_ interval: UInt64) -> UInt64 {
        // milliseconds() truncates the hardware counter. A nonzero relative
        // request needs one extra resolution tick to avoid waking early.
        let rounded = interval.addingReportingOverflow(interval == 0 ? 0 : 1)
        if rounded.overflow { return UInt64.max }
        let sum = Clock.milliseconds().addingReportingOverflow(rounded.partialValue)
        return sum.overflow ? UInt64.max : sum.partialValue
    }

    static func vectorIO(_ p: UnsafeMutablePointer<UserProcess>, write: Bool,
                         fd: Int32, vector: UInt64, count: UInt64) -> Int64 {
        guard count <= 16, let files = p.pointee.context else { return -22 }
        if let result = terminalAccess(p, fd: fd, writing: write) { return result }
        // Keep the copied iovec separate from the I/O bytes. One VFS operation
        // preserves shared offsets and aggregate PIPE_BUF write atomicity.
        let vectors = buffer().advanced(by: 18432)
        guard VirtualMemory.copyIn(root: p.pointee.root, user: vector, kernel: vectors, count: Int(count) * 16) else { return -14 }
        var total: UInt64 = 0
        for i in 0..<Int(count) {
            let size = vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self)
            if size > UInt64(Int64.max) - total { return -22 }
            total += size
        }
        // Linux's empty vector operation does not invoke the socket writer;
        // scalar write(fd, "", 0) does and can publish an empty packet.
        if total == 0 && POSIXVFS.isSequencedPacket(files, fd: fd) { return 0 }
        if write && total > UInt64(POSIXVFS.socketCapacity) && POSIXVFS.isSequencedPacket(files, fd: fd) { return -90 }
        let amount = Int(total < UInt64(ioBytes) ? total : UInt64(ioBytes))
        var cursor = 0
        for i in 0..<Int(count) {
            let address = vectors.load(fromByteOffset: i * 16, as: UInt64.self)
            let size = vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self)
            let used = Int(size < UInt64(amount - cursor) ? size : UInt64(amount - cursor))
            guard valid(p, address, used, write: !write) else { return -14 }
            if write && !VirtualMemory.copyIn(root: p.pointee.root, user: address, kernel: buffer().advanced(by: cursor), count: used) { return -14 }
            cursor += used
            if cursor == amount { break }
        }
        if write { return POSIXVFS.write(files, fd: fd, buffer: UnsafeRawPointer(buffer()), count: amount) }
        let result = POSIXVFS.read(files, fd: fd, buffer: buffer(), count: amount)
        if result <= 0 { return result }
        cursor = 0
        for i in 0..<Int(count) {
            let address = vectors.load(fromByteOffset: i * 16, as: UInt64.self)
            let size = vectors.load(fromByteOffset: i * 16 + 8, as: UInt64.self)
            let remaining = UInt64(result) - UInt64(cursor)
            let used = Int(size < remaining ? size : remaining)
            guard VirtualMemory.copyOut(root: p.pointee.root, kernel: UnsafeRawPointer(buffer().advanced(by: cursor)), user: address, count: used) else { return -14 }
            cursor += used
            if cursor == Int(result) { break }
        }
        return result
    }

    private static func blocksOrIgnores(_ p: UnsafeMutablePointer<UserProcess>, signal: Int32) -> Bool {
        guard let state = p.pointee.signals else { return false }
        return state.pointee.blocked & (UInt64(1) << UInt64(signal - 1)) != 0 || state.pointee.actions[Int(signal - 1)].handler == 1
    }

    private static func terminalAccess(_ p: UnsafeMutablePointer<UserProcess>, fd: Int32, writing: Bool) -> Int64? {
        guard let files = p.pointee.context, POSIXVFS.isTerminal(files, fd: fd),
              !p.pointee.terminalDetached, TTY.sessionID == p.pointee.session, TTY.foregroundGroup > 0,
              TTY.foregroundGroup != p.pointee.group, !writing || TTY.tostopEnabled else { return nil }
        let signal: Int32 = writing ? 22 : 21
        if blocksOrIgnores(p, signal: signal) { return writing ? nil : -5 }
        _ = ProcessManager.signalGroup(pgid: p.pointee.group, signal: signal)
        return -11 // Save the I/O continuation; default signal action stops it.
    }

    static func ioctl(_ p: UnsafeMutablePointer<UserProcess>, fd: Int32, request rawRequest: UInt64, argument: UInt64) -> Int64 {
        // Linux's ioctl command is an unsigned int, even on the 64-bit ABI.
        // musl accepts an int request and can sign-extend high-bit _IOR values.
        let request = UInt64(UInt32(truncatingIfNeeded: rawRequest))
        guard let files = p.pointee.context else { return -9 }
        let terminal = POSIXVFS.isTerminal(files, fd: fd)
        if terminal && request == 0x540E { // TIOCSCTTY
            if p.pointee.session != p.pointee.tgid { return -1 }
            if TTY.sessionID != 0 && TTY.sessionID != p.pointee.session { return -1 }
            let result = TTY.attach(session: p.pointee.session, foregroundGroup: p.pointee.group)
            if result == 0 { p.pointee.terminalDetached = false }
            return result
        }
        if terminal && request == 0x5422 { // TIOCNOTTY
            if p.pointee.terminalDetached || TTY.sessionID != p.pointee.session { return -25 }
            p.pointee.terminalDetached = true
            // A child drops only its own controlling-terminal association.
            // Session-wide detach and foreground SIGHUP/SIGCONT belong to the leader.
            if p.pointee.tgid != p.pointee.session { return 0 }
            let group = TTY.foregroundGroup
            TTY.detach()
            if p.pointee.tgid == p.pointee.session && group > 0 {
                _ = ProcessManager.signalGroup(pgid: group, signal: 1)
                _ = ProcessManager.signalGroup(pgid: group, signal: 18)
            }
            return 0
        }
        guard let layout = POSIXVFS.ioctlLayout(request: request) else {
            return POSIXVFS.ioctl(files, fd: fd, request: request, argument: argument, buffer: buffer())
        }
        if layout.input > 0 && !VirtualMemory.copyIn(root: p.pointee.root, user: argument, kernel: buffer(), count: layout.input) { return -14 }
        if layout.output > 0 && !valid(p, argument, layout.output, write: true) { return -14 }
        if terminal && (request == 0x540F || request == 0x5410 || request == 0x5429) {
            if p.pointee.terminalDetached || TTY.sessionID != p.pointee.session { return -25 }
        }
        if terminal && request == 0x5410 {
            let group = buffer().load(as: Int32.self)
            if group <= 0 { return -22 }
            if !ProcessManager.groupExists(group, session: p.pointee.session) { return -1 }
        }
        let changesTerminal = (request >= 0x5402 && request <= 0x5404) || request == 0x5410 || request == 0x540A || request == 0x540B
        if terminal && changesTerminal && !p.pointee.terminalDetached && TTY.sessionID == p.pointee.session && TTY.foregroundGroup != p.pointee.group && !blocksOrIgnores(p, signal: 22) {
            _ = ProcessManager.signalGroup(pgid: p.pointee.group, signal: 22)
            return -11 // Retain the ioctl until a stopped background job resumes.
        }
        let result = POSIXVFS.ioctl(files, fd: fd, request: request, argument: argument, buffer: buffer())
        if result >= 0 && layout.output > 0 && !copyOut(p, argument, layout.output) { return -14 }
        return result
    }

    private static func resourceLimit(_ p: UnsafeMutablePointer<UserProcess>, resource: UInt64,
                                      newAddress: UInt64, oldAddress: UInt64) -> Int64 {
        let limit: UInt64
        switch resource {
        case 0: limit = UInt64.max
        case 1: limit = UInt64(POSIXVFS.maximumFileBytes)
        case 2: limit = ELFLoader.imageLimit - VirtualMemory.userBase
        case 3: limit = ELFLoader.stackBytes
        case 4, 8: limit = 0
        case 5: limit = UInt64(VirtualMemory.pageCount) * 4096
        case 6: limit = UInt64(ProcessManager.capacity)
        case 7: limit = UInt64(POSIXVFS.maximumDescriptors)
        case 9: limit = VirtualMemory.userEnd - VirtualMemory.userBase
        default: return -22
        }
        if newAddress != 0 {
            guard let soft = UserMemory.readWord(root: p.pointee.root, address: newAddress),
                  newAddress <= UInt64.max - 8,
                  let hard = UserMemory.readWord(root: p.pointee.root, address: newAddress + 8) else { return -14 }
            if soft > hard { return -22 }
            if soft != limit || hard != limit { return -1 } // Fixed kernel resource ceilings.
        }
        if oldAddress != 0 {
            buffer().storeBytes(of: limit, as: UInt64.self)
            buffer().storeBytes(of: limit, toByteOffset: 8, as: UInt64.self)
            if !copyOut(p, oldAddress, 16) { return -14 }
        }
        return 0
    }

    private static func futex(_ p: UnsafeMutablePointer<UserProcess>, address: UInt64, operation: UInt64,
                              value: UInt64, timeout: UInt64, destination: UInt64, bitset: UInt64) -> Int64? {
        let flags = UInt32(truncatingIfNeeded: operation)
        if flags & ~UInt32(0x180) == 5 {
            return Futexes.wakeOperation(root: p.pointee.root, address: address, destination: destination,
                flags: flags, wakeFirst: UInt32(truncatingIfNeeded: value),
                wakeSecond: UInt32(truncatingIfNeeded: timeout), encoded: UInt32(truncatingIfNeeded: bitset)) {
                ProcessManager.futexWake(key: $0, maximum: $1, privateRoot: $2)
            }
        }
        if address & 3 != 0 || operation & ~UInt64(0x1FF) != 0 { return -22 }
        let command = operation & 127
        // PI is a recognized, unavailable optional capability. Unmodified
        // musl forwards this error from pthread_mutexattr_setprotocol, so
        // Kamome reports EOPNOTSUPP without touching the word or queuing a
        // waiter. This is not a claim about Linux CONFIG_FUTEX_PI=n errno.
        switch command {
        case 6, 7, 8, 11, 12, 13: return -95
        default: break
        }
        guard let physical = VirtualMemory.translate(root: p.pointee.root, address: address),
              valid(p, address, 4, write: false) else { return -14 }
        let privateRoot = operation & 128 != 0 ? p.pointee.root : 0
        let key = privateRoot != 0 ? address : physical
        if command == 1 || command == 10 {
            if Int32(truncatingIfNeeded: value) < 0 { return -22 }
            if command == 10 && UInt32(truncatingIfNeeded: bitset) == 0 { return -22 }
            return ProcessManager.futexWake(key: key, maximum: value & 0x7FFFFFFF, privateRoot: privateRoot,
                mask: command == 10 ? bitset & 0xFFFFFFFF : 0xFFFFFFFF)
        }
        if command == 3 || command == 4 {
            if destination & 3 != 0 || Int32(truncatingIfNeeded: value) < 0 || Int32(truncatingIfNeeded: timeout) < 0 { return -22 }
            guard let target = VirtualMemory.translate(root: p.pointee.root, address: destination),
                  valid(p, destination, 4, write: false) else { return -14 }
            let targetKey = privateRoot != 0 ? destination : target
            if targetKey == key { return -22 }
            if command == 4 && UnsafePointer<UInt32>(bitPattern: UInt(physical))!.pointee != UInt32(truncatingIfNeeded: bitset) { return -11 }
            return ProcessManager.futexRequeue(key: key, target: targetKey,
                maximumWake: value & 0x7FFFFFFF, maximumMove: timeout & 0x7FFFFFFF, privateRoot: privateRoot)
        }
        guard command == 0 || command == 9 else { return -38 }
        if command == 9 && UInt32(truncatingIfNeeded: bitset) == 0 { return -22 }
        let actual = UnsafePointer<UInt32>(bitPattern: UInt(physical))!.pointee
        if actual != UInt32(truncatingIfNeeded: value) { return -11 }
        var deadline = UInt64.max
        if timeout != 0 {
            guard valid(p, timeout, 16, write: false) else { return -14 }
            guard let interval = duration(p, timeout) else { return -22 }
            if command == 0 { deadline = relativeDeadline(interval) }
            else if operation & 256 != 0 {
                let real = Clock.realtimeMilliseconds()
                deadline = interval <= real ? Clock.milliseconds() : relativeDeadline(interval - real)
            } else { deadline = interval }
        }
        if deadline <= Clock.milliseconds() { return -110 }
        ProcessManager.block(p, kind: .futex, a: key,
            b: command == 9 ? bitset & 0xFFFFFFFF : 0xFFFFFFFF, c: privateRoot, deadline: deadline)
        return nil
    }

    private static func utimens(_ p: UnsafeMutablePointer<UserProcess>, fd: Int32,
                                pathAddress: UInt64, timesAddress: UInt64, flags: UInt64) -> Int64 {
        guard let files = p.pointee.context else { return -9 }
        let now = Clock.realtimeMilliseconds()
        var access: UInt64? = now
        var modification: UInt64? = now
        var allowWriter = timesAddress == 0
        if timesAddress != 0 {
            guard VirtualMemory.copyIn(root: p.pointee.root, user: timesAddress, kernel: buffer(), count: 32) else { return -14 }
            var bothNow = true
            for index in 0..<2 {
                let seconds = buffer().load(fromByteOffset: index * 16, as: Int64.self)
                let nanos = buffer().load(fromByteOffset: index * 16 + 8, as: Int64.self)
                if nanos != 1_073_741_823 { bothNow = false }
                let value: UInt64?
                if nanos == 1_073_741_822 { value = nil } // UTIME_OMIT ignores tv_sec.
                else if nanos == 1_073_741_823 { value = now } // UTIME_NOW.
                else {
                    guard seconds >= 0, nanos >= 0, nanos < 1_000_000_000,
                          UInt64(seconds) <= (UInt64.max - 999) / 1000 else { return -22 }
                    value = UInt64(seconds) * 1000 + UInt64(nanos) / 1_000_000
                }
                if index == 0 { access = value } else { modification = value }
            }
            allowWriter = bothNow
            // Linux treats two UTIME_OMIT fields as a no-op before pathname lookup.
            if access == nil && modification == nil { return 0 }
        }
        if flags & ~UInt64(0x100) != 0 { return -22 }
        if pathAddress == 0 {
            return POSIXVFS.utimensAt(files, dirfd: fd, path: nil, length: 0,
                atimeMilliseconds: access, mtimeMilliseconds: modification, flags: UInt32(flags), allowWriter: allowWriter)
        }
        let size = path(p, pathAddress)
        if size < 0 { return size }
        return POSIXVFS.utimensAt(files, dirfd: fd, path: UnsafePointer(pathBuffer()), length: Int(size),
            atimeMilliseconds: access, mtimeMilliseconds: modification, flags: UInt32(flags), allowWriter: allowWriter)
    }

    private static func stat(_ p: UnsafeMutablePointer<UserProcess>, fd: Int32, pathAddress: UInt64?,
                             flags: UInt32, destination: UInt64) -> Int64 {
        guard let files = p.pointee.context, valid(p, destination, 128, write: true) else { return -14 }
        let result: Int64
        if let pathAddress {
            let size = path(p, pathAddress)
            if size < 0 { return size }
            result = POSIXVFS.statAt(files, dirfd: fd, path: UnsafePointer(pathBuffer()), length: Int(size), flags: flags, buffer: buffer())
        } else { result = POSIXVFS.fstat(files, fd: fd, buffer: buffer()) }
        if result < 0 { return result }
        return copyOut(p, destination, 128) ? 0 : -14
    }

    // Retrying an entropy wait revalidates and recopies every user argument.
    // No pointer into a temporary argv/path buffer survives the scheduling turn.
    static func execImage(_ p: UnsafeMutablePointer<UserProcess>, number: UInt64,
                          a: UInt64, b: UInt64, c: UInt64, d: UInt64, e: UInt64) -> Int64 {
        guard number == 221 || number == 281 else { return -38 }
        let size = path(p, number == 221 ? a : b)
        if size < 0 { return size }
        guard var arguments = ExecArguments.create() else { return -12 }
        defer { arguments.destroy() }
        let copied = arguments.copyVectors(root: p.pointee.root, argv: number == 221 ? b : c, envp: number == 221 ? c : d)
        if copied < 0 { return copied }
        return ProcessManager.exec(p, path: UnsafePointer(pathBuffer()), length: Int(size), arguments: arguments,
            dirfd: number == 221 ? -100 : Int32(truncatingIfNeeded: a),
            flags: number == 221 ? 0 : UInt32(truncatingIfNeeded: e))
    }

    private static func mmap(_ p: UnsafeMutablePointer<UserProcess>, address: UInt64, length: UInt64,
                             protection: UInt64, flags: UInt64, fd: UInt64, offset: UInt64) -> Int64 {
        guard length > 0, length <= VirtualMemory.userEnd - 4096, protection <= 7 else { return -22 }
        if protection & 6 == 6 { return -13 }
        let kind = flags & 3
        guard kind == 1 || kind == 2 else { return -22 }
        let supported: UInt64 = 3 | 0x10 | 0x20 | 0x4000 | 0x8000 | 0x20000 | 0x100000
        if flags & ~supported != 0 { return -95 }
        let anonymous = flags & 0x20 != 0
        let fixed = flags & (0x10 | 0x100000) != 0
        let noReplace = flags & 0x100000 != 0
        let populate = flags & 0x8000 != 0
        if offset & 4095 != 0 || (fixed && address & 4095 != 0) { return -22 }
        if anonymous && (Int64(bitPattern: fd) != -1 || offset != 0) { return -22 }
        guard let files = p.pointee.context else { return -9 }
        let amount = (length + 4095) & ~UInt64(4095)
        let candidate: UInt64
        if fixed {
            guard VirtualMemory.userAddressValid(address, length: amount) else { return -22 }
            candidate = address
        } else {
            guard let found = VirtualMemory.findFreeRange(root: p.pointee.root,
                hint: address == 0 ? p.pointee.nextMapping : address & ~UInt64(4095), length: amount) else { return -12 }
            candidate = found
        }
        if anonymous && kind == 2 {
            let result = VirtualMemory.mapAnonymous(root: p.pointee.root, address: candidate, length: amount,
                protection: Int(protection), fixed: fixed, noReplace: noReplace, populate: populate)
            if result < 0 { return result }
        } else {
            if anonymous {
                // Shared anonymous replacement has no current driver/loader
                // caller; reject it until its ownership transaction is defined.
                if fixed { return -95 }
                guard VirtualMemory.map(root: p.pointee.root, address: candidate, length: amount,
                    protection: Int(protection), shared: true) else { return -12 }
            } else {
                let result: Int64
                if let device = GraphicsDevices.mapFramebuffer(files, fd: Int32(truncatingIfNeeded: fd),
                    root: p.pointee.root, address: candidate, length: amount, protection: Int(protection),
                    offset: offset, shared: kind == 1, fixed: fixed, noReplace: noReplace) {
                    result = device
                } else {
                    result = POSIXVFS.mapMemoryFile(files, fd: Int32(truncatingIfNeeded: fd), root: p.pointee.root,
                        address: candidate, length: amount, protection: Int(protection), offset: offset, shared: kind == 1,
                        fixed: fixed, noReplace: noReplace)
                }
                if result < 0 { return result }
            }
        }
        if !fixed { p.pointee.nextMapping = candidate + amount }
        return Int64(candidate)
    }

    static func dispatch(_ p: UnsafeMutablePointer<UserProcess>, number: UInt64,
                         a: UInt64, b: UInt64, c: UInt64, d: UInt64, e: UInt64, f: UInt64) -> Int64? {
        guard let files = p.pointee.context else { return -3 }
        let fd = Int32(truncatingIfNeeded: a)
        switch number {
        case 5...16: // set/get/list/remove xattrs on pathname, nofollow path or FD.
            let setting = number <= 7
            let listing = number >= 11 && number <= 13
            let removing = number >= 14
            let descriptor = number == 7 || number == 10 || number == 13 || number == 16
            let nofollow = number == 6 || number == 9 || number == 12 || number == 15
            let pathLength = descriptor ? 0 : path(p, a)
            if pathLength < 0 { return pathLength }
            if !listing {
                let nameLength = path(p, b, 1)
                if nameLength < 0 { return nameLength == -36 ? -34 : nameLength }
                if nameLength == 0 { return -34 }
            }
            if setting {
                if e & ~UInt64(3) != 0 || e == 3 { return -22 }
                if d > 65536 { return -7 }
                if !valid(p, c, Int(d), write: false) { return -14 }
            }
            return POSIXVFS.extendedAttributes(files, descriptor: descriptor ? fd : nil,
                path: descriptor ? nil : UnsafePointer(pathBuffer()), length: Int(pathLength), nofollow: nofollow,
                list: listing, mutation: setting || removing)
        case 90, 91, 143...152, 158, 159, 174...177:
            return Credentials.syscall(p, number: number, a: a, b: b, c: c, d: d, e: e) ?? -38
        case 122, 123: // The scheduler exposes one online CPU (CPU 0).
            if a != 0 && ProcessManager.lookupVisibleTask(p, pid: Int32(truncatingIfNeeded: a)) == nil { return -3 }
            if number == 122 {
                if b == 0 { return -22 }
                guard VirtualMemory.copyIn(root: p.pointee.root, user: c, kernel: buffer(), count: 1) else { return -14 }
                return buffer().load(as: UInt8.self) & 1 != 0 ? 0 : -22
            }
            if b < 8 { return -22 }
            clear(8); buffer().storeBytes(of: UInt64(1), as: UInt64.self)
            return copyOut(p, c, 8) ? 8 : -14
        case 19: return POSIXVFS.eventFD(files, initial: UInt32(truncatingIfNeeded: a), flags: UInt32(truncatingIfNeeded: b))
        case 20: return POSIXVFS.epollCreate(files, flags: UInt32(truncatingIfNeeded: a))
        case 21: return epollControl(p, descriptor: fd, operation: Int32(truncatingIfNeeded: b), target: Int32(truncatingIfNeeded: c), event: d)
        case 22, 441: return epollBegin(p, descriptor: a, events: b, count: c, timeout: d, mask: e, maskSize: f, time64: number == 441)
        case 17: // getcwd
            if b > UInt64(ioBytes) { return -34 }
            guard valid(p, a, Int(b), write: true) else { return -14 }
            let result = POSIXVFS.getcwd(files, buffer: buffer(), count: Int(b))
            return result > 0 && !copyOut(p, a, Int(result)) ? -14 : result
        case 23: return POSIXVFS.dup(files, oldFD: fd)
        case 24: return POSIXVFS.dupTo(files, oldFD: fd, newFD: Int32(truncatingIfNeeded: b),
                                      flags: UInt32(truncatingIfNeeded: c), lockOwner: p.pointee.tgid)
        case 25:
            let operation = Int32(truncatingIfNeeded: b)
            if operation >= 5 && operation <= 7 {
                return recordLock(p, files: files, fd: fd, operation: operation, address: c)
            }
            return POSIXVFS.fcntl(files, fd: fd, command: operation, argument: c)
        case 32:
            let result = POSIXVFS.flock(files, fd: fd, operation: UInt32(truncatingIfNeeded: b))
            if result == -11 && b & 4 == 0 { ProcessManager.block(p, kind: .flock, a: a, b: b); return nil }
            return result
        case 29:
            let result = ioctl(p, fd: fd, request: b, argument: c)
            if result == -11 {
                ProcessManager.block(p, kind: .ioctl, a: a, b: b, c: c)
                return nil
            }
            return result
        case 43, 44: // statfs/fstatfs
            guard valid(p, b, 120, write: true) else { return -14 }
            let result: Int64
            if number == 43 {
                let size = path(p, a)
                if size < 0 { return size }
                result = POSIXVFS.statFS(files, path: UnsafePointer(pathBuffer()), length: Int(size), buffer: buffer())
            } else { result = POSIXVFS.fstatFS(files, fd: fd, buffer: buffer()) }
            if result < 0 { return result }
            return copyOut(p, b, 120) ? 0 : -14
        case 39:
            if !p.pointee.credentials.has(LinuxCapability.systemAdmin) { return -1 }
            let size = path(p, a)
            if size < 0 { return size }
            return Mounts.unmount(files, target: UnsafePointer(pathBuffer()), length: Int(size), flags: UInt32(truncatingIfNeeded: b))
        case 40:
            if !p.pointee.credentials.has(LinuxCapability.systemAdmin) { return -1 }
            let targetLength = path(p, b, 1)
            if targetLength < 0 { return targetLength }
            let sourceLength = a == 0 ? 0 : path(p, a)
            if sourceLength < 0 { return sourceLength }
            let typeLength = c == 0 ? 0 : path(p, c, 2)
            if typeLength < 0 { return typeLength }
            let dataLength = e == 0 ? 0 : path(p, e, 3)
            if dataLength < 0 { return dataLength }
            return Mounts.mount(files, source: a == 0 ? nil : UnsafePointer(pathBuffer()), sourceLength: Int(sourceLength),
                target: UnsafePointer(pathBuffer(1)), targetLength: Int(targetLength),
                filesystem: c == 0 ? nil : UnsafePointer(pathBuffer(2)), filesystemLength: Int(typeLength), flags: d,
                data: e == 0 ? nil : UnsafePointer(pathBuffer(3)), dataLength: Int(dataLength))
        case 41:
            if !p.pointee.credentials.has(LinuxCapability.systemAdmin) { return -1 }
            let newLength = path(p, a)
            if newLength < 0 { return newLength }
            let oldLength = path(p, b, 1)
            if oldLength < 0 { return oldLength }
            return Mounts.pivotRoot(files, newRoot: UnsafePointer(pathBuffer()), newLength: Int(newLength),
                putOld: UnsafePointer(pathBuffer(1)), oldLength: Int(oldLength))
        case 78: // readlinkat
            if d == 0 { return -22 }
            let amount = Int(min(d, UInt64(ioBytes)))
            guard valid(p, c, amount, write: true) else { return -14 }
            let size = path(p, b)
            if size < 0 { return size }
            let result = POSIXVFS.readlinkAt(files, dirfd: fd, path: UnsafePointer(pathBuffer()),
                length: Int(size), buffer: buffer(), count: amount)
            if result < 0 { return result }
            return copyOut(p, c, Int(result)) ? result : -14
        case 33: // mknodat
            let size = path(p, b)
            if size < 0 { return size }
            return POSIXVFS.mknodAt(files, dirfd: fd, path: UnsafePointer(pathBuffer()), length: Int(size),
                mode: UInt32(truncatingIfNeeded: c), device: UInt32(truncatingIfNeeded: d))
        case 34, 35, 48, 53, 56: // *at path operations
            let size = path(p, b)
            if size < 0 { return size }
            let text = UnsafePointer(pathBuffer())
            if number == 34 { return POSIXVFS.mkdirAt(files, dirfd: fd, path: text, length: Int(size), mode: UInt32(truncatingIfNeeded: c)) }
            if number == 35 { return POSIXVFS.unlinkAt(files, dirfd: fd, path: text, length: Int(size), flags: UInt32(truncatingIfNeeded: c)) }
            if number == 48 { return POSIXVFS.accessAt(files, dirfd: fd, path: text, length: Int(size), mode: UInt32(truncatingIfNeeded: c)) }
            if number == 53 { return POSIXVFS.chmodAt(files, dirfd: fd, path: text, length: Int(size), mode: UInt32(truncatingIfNeeded: c)) }
            var pending = VFSOpenWait()
            let opened = POSIXVFS.openAt(files, dirfd: fd, path: text, length: Int(size),
                flags: UInt32(truncatingIfNeeded: c), mode: UInt32(truncatingIfNeeded: d), pending: &pending)
            if opened == -11 && pending.open >= 0 {
                ProcessManager.block(p, kind: .open, a: UInt64(pending.open), b: pending.generation, c: UInt64(pending.descriptorFlags))
                return nil
            }
            return opened
        case 36: // symlinkat(target, newdirfd, linkpath)
            let targetLength = path(p, a)
            if targetLength < 0 { return targetLength }
            let linkLength = path(p, c, 1)
            if linkLength < 0 { return linkLength }
            return POSIXVFS.symbolicLinkAt(files, target: UnsafePointer(pathBuffer()), targetLength: Int(targetLength),
                dirfd: Int32(truncatingIfNeeded: b), path: UnsafePointer(pathBuffer(1)), length: Int(linkLength))
        case 37, 38, 276: // linkat, renameat, renameat2
            let first = path(p, b)
            if first < 0 { return first }
            let second = path(p, d, 1)
            if second < 0 { return second }
            if number == 37 {
                return POSIXVFS.linkAt(files, oldDirfd: fd, oldPath: UnsafePointer(pathBuffer()), oldLength: Int(first),
                    newDirfd: Int32(truncatingIfNeeded: c), newPath: UnsafePointer(pathBuffer(1)), newLength: Int(second), flags: UInt32(truncatingIfNeeded: e))
            }
            return POSIXVFS.renameAt(files, oldDirfd: fd, oldPath: UnsafePointer(pathBuffer()), oldLength: Int(first),
                newDirfd: Int32(truncatingIfNeeded: c), newPath: UnsafePointer(pathBuffer(1)), newLength: Int(second), flags: number == 276 ? UInt32(truncatingIfNeeded: e) : 0)
        case 45, 49: // truncate, chdir
            let size = path(p, a)
            if size < 0 { return size }
            if number == 45 { return POSIXVFS.truncate(files, path: UnsafePointer(pathBuffer()), length: Int(size), size: Int64(bitPattern: b)) }
            return POSIXVFS.chdir(files, path: UnsafePointer(pathBuffer()), length: Int(size))
        case 46: return POSIXVFS.ftruncate(files, fd: fd, length: Int64(bitPattern: b))
        case 47: return POSIXVFS.fallocate(files, fd: fd, mode: UInt32(truncatingIfNeeded: b),
            offset: Int64(bitPattern: c), length: Int64(bitPattern: d))
        case 50: return POSIXVFS.fchdir(files, fd: fd)
        case 51:
            if !p.pointee.credentials.has(LinuxCapability.systemChroot) { return -1 }
            let size = path(p, a)
            if size < 0 { return size }
            return Mounts.changeRoot(files, path: UnsafePointer(pathBuffer()), length: Int(size))
        case 52: return POSIXVFS.fchmod(files, fd: fd, mode: UInt32(truncatingIfNeeded: b))
        case 54: // fchownat
            let size = path(p, b)
            if size < 0 { return size }
            return POSIXVFS.chownAt(files, dirfd: fd, path: UnsafePointer(pathBuffer()), length: Int(size),
                uid: UInt32(truncatingIfNeeded: c), gid: UInt32(truncatingIfNeeded: d), flags: UInt32(truncatingIfNeeded: e))
        case 55: return POSIXVFS.fchown(files, fd: fd, uid: UInt32(truncatingIfNeeded: b), gid: UInt32(truncatingIfNeeded: c))
        case 57: return POSIXVFS.close(files, fd: fd, lockOwner: p.pointee.tgid)
        case 59: // pipe2
            guard valid(p, a, 8, write: true) else { return -14 }
            let output = buffer().assumingMemoryBound(to: Int32.self)
            let result = POSIXVFS.pipe2(files, flags: UInt32(truncatingIfNeeded: b), output: output)
            if result < 0 { return result }
            if !copyOut(p, a, 8) { _ = POSIXVFS.close(files, fd: output[0]); _ = POSIXVFS.close(files, fd: output[1]); return -14 }
            return 0
        case 61: // getdents64
            let amount = Int(c < UInt64(ioBytes) ? c : UInt64(ioBytes))
            guard valid(p, b, amount, write: true) else { return -14 }
            let result = POSIXVFS.getdents64(files, fd: fd, buffer: buffer(), count: amount)
            return result > 0 && !copyOut(p, b, Int(result)) ? -14 : result
        case 62: return POSIXVFS.seek(files, fd: fd, offset: Int64(bitPattern: b), whence: Int32(truncatingIfNeeded: c))
        case 63, 64: // read/write, blocking pipe/UART continuations
            let result = io(p, write: number == 64, fd: fd, address: b, count: c)
            if result == -32 && number == 64 { _ = Signals.queue(p, signal: 13) }
            if result == -11 && !POSIXVFS.isNonBlocking(files, fd: fd) {
                ProcessManager.block(p, kind: number == 63 ? .read : .write, a: a, b: b, c: c)
                return nil
            }
            return result
        case 65, 66:
            let result = vectorIO(p, write: number == 66, fd: fd, vector: b, count: c)
            if result == -32 && number == 66 { _ = Signals.queue(p, signal: 13) }
            if result == -11 && !POSIXVFS.isNonBlocking(files, fd: fd) {
                ProcessManager.block(p, kind: number == 65 ? .readVector : .writeVector, a: a, b: b, c: c)
                return nil
            }
            return result
        case 67, 68: return io(p, write: number == 68, fd: fd, address: b, count: c, offset: Int64(bitPattern: d))
        case 72: return selectBegin(p, count: a, readers: b, writers: c, exceptions: d, timeout: e, maskArgument: f)
        case 73: // ppoll: temporary mask installation is atomic with entering the wait.
            var deadline = UInt64.max
            if c != 0 {
                guard valid(p, c, 16, write: false) else { return -14 }
                guard let interval = duration(p, c) else { return -22 }
                deadline = relativeDeadline(interval)
            }
            let masked = Signals.beginWaitMask(p, address: d, size: e)
            if masked < 0 { return masked }
            let result = pollDescriptors(p, address: a, count: b)
            // Ready descriptors and validation errors take precedence. A pending
            // signal interrupts only when no event can be returned, including
            // a zero-time wait that would otherwise restore its old mask early.
            if result != 0 { Signals.endWaitMask(p); return result }
            if Signals.hasDeliverable(p) {
                ProcessManager.block(p, kind: .poll, a: a, b: b, deadline: deadline)
                return nil
            }
            if Clock.milliseconds() >= deadline {
                Signals.endWaitMask(p)
                return result
            }
            ProcessManager.block(p, kind: .poll, a: a, b: b, deadline: deadline)
            return nil
        case 79: return stat(p, fd: fd, pathAddress: b, flags: UInt32(truncatingIfNeeded: d), destination: c)
        case 80: return stat(p, fd: fd, pathAddress: nil, flags: 0, destination: b)
        case 82, 83: return POSIXVFS.fsync(files, fd: fd)
        case 85, 86, 87: return timerOperation(p, number: number, descriptor: fd, flags: b, newAddress: c, oldAddress: d)
        case 88: return utimens(p, fd: fd, pathAddress: b, timesAddress: c, flags: d)
        case 93, 94:
            if number == 93 { ProcessManager.exitTask(p, status: Int32(a & 255) << 8) }
            else { ProcessManager.finish(p, status: Int32(a & 255) << 8) }
            return nil
        case 96: // set_tid_address, used by musl's initial thread setup.
            p.pointee.clearChildTID = a
            return Int64(ProcessManager.visibleID(p, global: p.pointee.pid))
        case 97: return ProcessManager.unshareNamespaces(p, flags: a)
        case 98: return futex(p, address: a, operation: b, value: c, timeout: d, destination: e, bitset: f)
        case 101, 115: // nanosleep / clock_nanosleep
            let request = number == 101 ? a : c
            let remainder = number == 101 ? b : d
            if number == 115 && (a != 0 && a != 1 || b > 1) { return -22 }
            let absolute = number == 115 && b == 1
            guard valid(p, request, 16, write: false), absolute || remainder == 0 || valid(p, remainder, 16, write: true) else { return -14 }
            guard let interval = duration(p, request) else { return -22 }
            var deadline: UInt64
            if number == 115 && b == 1 {
                if a == 0 {
                    let nowReal = Clock.realtimeMilliseconds()
                    let delay = interval > nowReal ? interval - nowReal : 0
                    let sum = Clock.milliseconds().addingReportingOverflow(delay)
                    deadline = sum.overflow ? UInt64.max : sum.partialValue
                } else { deadline = interval }
            } else {
                deadline = relativeDeadline(interval)
            }
            if deadline <= Clock.milliseconds() { return 0 }
            ProcessManager.block(p, kind: .sleep, a: absolute ? 0 : remainder, deadline: deadline)
            return nil
        case 107...111:
            return posixTimerOperation(p, number: number, id: fd, b: b, c: c, d: d)
        case 113, 114:
            return clockQuery(p, id: fd, address: b, resolution: number == 114)
        case 118...121, 125...127:
            return scheduling(p, number: number, a: a, b: b, c: c)
        case 124: return 0 // Every syscall return passes through the scheduler.
        case 129: return ProcessManager.sendSignal(pid: fd, signal: Int32(truncatingIfNeeded: b))
        case 130: return ProcessManager.threadSignal(tgid: nil, tid: fd, signal: Int32(truncatingIfNeeded: b))
        case 131: return ProcessManager.threadSignal(tgid: fd, tid: Int32(truncatingIfNeeded: b), signal: Int32(truncatingIfNeeded: c))
        case 132: return Signals.altstack(p, newAddress: a, oldAddress: b)
        case 133: return Signals.suspend(p, maskAddress: a, size: b)
        case 134: return Signals.action(p, signal: fd, actionAddress: b, oldAddress: c, size: d)
        case 135: return Signals.mask(p, how: fd, setAddress: b, oldAddress: c, size: d)
        case 136: return Signals.pending(p, address: a, size: b)
        case 138: // rt_sigqueueinfo: an unprivileged queued signal with caller identity.
            guard let target = ProcessManager.lookupVisibleProcess(p, pid: fd), target.pointee.state != 2 else { return -3 }
            if b < 1 || b > 64 { return -22 }
            if !ProcessManager.signalPermission(p, target: target, signal: Int32(b)) { return -1 }
            guard VirtualMemory.copyIn(root: p.pointee.root, user: c, kernel: buffer(), count: 128) else { return -14 }
            let code = buffer().load(fromByteOffset: 8, as: Int32.self)
            if code != -1 { return -1 }
            let value = buffer().load(fromByteOffset: 24, as: UInt64.self)
            return Signals.queueProcess(target, signal: Int32(b), sender: p.pointee.tgid, code: code, value: value)
        case 139:
            if !Signals.sigreturn(p, frame: p.pointee.frame) { ProcessManager.finish(p, status: 11) }
            return nil // Preserve the restored x0 and PC.
        case 142: // reboot, restricted to the published Linux magic values.
            if !p.pointee.credentials.has(22) { return -1 }
            if UInt32(truncatingIfNeeded: a) != 0xFEE1DEAD || UInt32(truncatingIfNeeded: b) != 672274793 { return -22 }
            if UInt32(truncatingIfNeeded: c) == 0x4321FEDC || UInt32(truncatingIfNeeded: c) == 0xCDEF0123 { arch_poweroff() }
            if UInt32(truncatingIfNeeded: c) == 0x01234567 { arch_reboot() }
            return -22
        case 154: return ProcessManager.setGroup(p, pid: fd, group: Int32(truncatingIfNeeded: b))
        case 155, 156:
            return ProcessManager.groupIdentity(p, pid: fd, session: number == 156)
        case 157: return ProcessManager.newSession(p)
        case 160: // uname: six 65-byte Linux utsname fields.
            let result = Namespaces.writeUname(uts: p.pointee.namespaces.uts, buffer: buffer())
            if result < 0 { return result }
            return copyOut(p, a, 390) ? 0 : -14
        case 161, 162:
            if b > 64 { return -22 }
            guard VirtualMemory.copyIn(root: p.pointee.root, user: a, kernel: buffer(), count: Int(b)) else { return -14 }
            return Namespaces.setName(uts: p.pointee.namespaces.uts, domain: number == 162,
                bytes: UnsafeRawPointer(buffer()).assumingMemoryBound(to: UInt8.self), length: Int(b), privileged: p.pointee.credentials.has(LinuxCapability.systemAdmin))
        case 163: return resourceLimit(p, resource: a, newAddress: 0, oldAddress: b)
        case 164: return resourceLimit(p, resource: a, newAddress: b, oldAddress: 0)
        case 165: // getrusage: measured CPU times and actual resident memory.
            let who = Int32(truncatingIfNeeded: a)
            if who != 0 && who != -1 && who != 1 { return -22 }
            guard valid(p, b, 144, write: true) else { return -14 }
            ProcessManager.updateResidentPeak(p)
            ProcessManager.writeUsage(p, into: buffer(), who: who)
            return copyOut(p, b, 144) ? 0 : -14
        case 166: return Int64(POSIXVFS.umask(files, mask: UInt32(truncatingIfNeeded: a)))
        case 167:
            switch a {
            case 1: // PR_SET_PDEATHSIG; fork starts with zero, ordinary exec preserves it.
                if b > 64 { return -22 }
                p.pointee.parentDeathSignal = Int32(b)
                return 0
            case 2:
                buffer().storeBytes(of: p.pointee.parentDeathSignal, as: Int32.self)
                return copyOut(p, b, 4) ? 0 : -14
            case 36:
                p.pointee.shared?.pointee.childSubreaper = b != 0
                return 0
            case 37:
                buffer().storeBytes(of: Int32(p.pointee.shared?.pointee.childSubreaper == true ? 1 : 0), as: Int32.self)
                return copyOut(p, b, 4) ? 0 : -14
            default: return Credentials.syscall(p, number: 167, a: a, b: b, c: c, d: d, e: e) ?? -22
            }
        case 169: // gettimeofday
            if a != 0 {
                let milliseconds = Clock.realtimeMilliseconds()
                buffer().storeBytes(of: Int64(milliseconds / 1000), as: Int64.self)
                buffer().storeBytes(of: Int64(milliseconds % 1000 * 1000), toByteOffset: 8, as: Int64.self)
                if !copyOut(p, a, 16) { return -14 }
            }
            if b != 0 && !zeroUser(p, address: b, count: 8) { return -14 }
            return 0
        case 172: return Int64(ProcessManager.visibleID(p, global: p.pointee.tgid))
        case 178: return Int64(ProcessManager.visibleID(p, global: p.pointee.pid))
        case 179:
            guard valid(p, a, 112, write: true) else { return -14 }
            let result = SystemInfo.write(buffer: buffer())
            return result < 0 ? result : (copyOut(p, a, 112) ? 0 : -14)
        case 180...185: return messageQueueOperation(p, number: number, a: a, b: b, c: c, d: d, e: e)
        case 173: return Int64(ProcessManager.visibleID(p, global: p.pointee.parent))
        case 198...212, 242, 278:
            let result = socketOperation(p, number: number, a: a, b: b, c: c, d: d, e: e, f: f)
            if result == -11 && socketShouldBlock(p, number: number, a: a, c: c, d: d) {
                ProcessManager.block(p, kind: .socket, a: number, b: a, c: b, d: c, e: d, f: e, g: f)
                return nil
            }
            return result
        case 214: // Linux brk returns the current break on allocation failure.
            if a == 0 { return Int64(p.pointee.currentBreak) }
            if a < p.pointee.breakBase || a > ELFLoader.imageLimit { return Int64(p.pointee.currentBreak) }
            let old = (p.pointee.currentBreak + 4095) & ~UInt64(4095)
            let new = (a + 4095) & ~UInt64(4095)
            if new > old && !VirtualMemory.map(root: p.pointee.root, address: old, length: new - old, protection: 3) { return Int64(p.pointee.currentBreak) }
            if new < old { _ = VirtualMemory.unmap(root: p.pointee.root, address: new, length: old - new) }
            p.pointee.currentBreak = a
            return Int64(a)
        case 215: // munmap
            guard a & 4095 == 0, b > 0, b <= VirtualMemory.userEnd - VirtualMemory.userBase else { return -22 }
            return VirtualMemory.unmap(root: p.pointee.root, address: a, length: (b + 4095) & ~UInt64(4095)) ? 0 : -22
        case 216: // mremap: transactional growth/move of an existing shared file mapping.
            let result = VirtualMemory.remap(root: p.pointee.root, address: a,
                oldLength: b, newLength: c, flags: d, newAddress: e)
            if result >= 0 && UInt64(result) != a {
                p.pointee.nextMapping = UInt64(result) + ((c + 4095) & ~UInt64(4095))
            }
            return result
        case 220:
            if a & 0x10000 != 0 { return ProcessManager.cloneThread(p, flags: a, stack: b, parentTID: c, tls: d, childTID: e) }
            let namespaceFlags = a & (Namespaces.supportedFlags | 0x20000)
            let processFlags = a & ~namespaceFlags
            let cloneParent = processFlags & 0x8000 != 0
            let baseFlags = processFlags & ~UInt64(0x8000)
            if baseFlags == 0x4111 && b == 0 {
                let result = ProcessManager.fork(p, shared: true, namespaceFlags: namespaceFlags, cloneParent: cloneParent)
                return result < 0 ? result : nil
            }
            guard baseFlags == 17 else { return -38 }
            return ProcessManager.fork(p, namespaceFlags: namespaceFlags, cloneParent: cloneParent, stack: b)
        case 221, 281: // execve/execveat; failed loads leave the old image intact.
            let result = execImage(p, number: number, a: a, b: b, c: c, d: d, e: e)
            if result == -11 {
                ProcessManager.block(p, kind: .exec, a: number, b: a, c: b, d: c, e: d, f: e)
                return nil
            }
            return result
        case 222: return mmap(p, address: a, length: b, protection: c, flags: d, fd: e, offset: f)
        case 227: return VirtualMemory.synchronize(root: p.pointee.root, address: a, length: b, flags: Int(truncatingIfNeeded: c))
        case 232: // mincore: one residency byte per page, including large VMAs.
            if a & 4095 != 0 || b == 0 || b > VirtualMemory.userEnd - 4095 { return -22 }
            let rounded = (b + 4095) & ~UInt64(4095)
            let pages = rounded / 4096
            guard pages <= UInt64(Int.max), valid(p, c, Int(pages), write: true) else { return -14 }
            var done: UInt64 = 0
            while done < pages {
                let amount = min(pages - done, UInt64(ioBytes))
                let result = VirtualMemory.mincore(root: p.pointee.root, address: a + done * 4096,
                    length: amount * 4096, buffer: buffer(), capacity: Int(amount))
                if result < 0 { return result }
                if !copyOut(p, c + done, Int(amount)) { return -14 }
                done += amount
            }
            return 0
        case 233: return VirtualMemory.advise(root: p.pointee.root, address: a, length: b, advice: Int(truncatingIfNeeded: c))
        case 226: // mprotect
            guard a & 4095 == 0, b <= VirtualMemory.userEnd - VirtualMemory.userBase, c <= 7 else { return -22 }
            if b == 0 { return 0 }
            if c & 6 == 6 { return -13 }
            return VirtualMemory.protectStatus(root: p.pointee.root, address: a, length: (b + 4095) & ~UInt64(4095), protection: Int(c))
        case 279: // memfd_create: anonymous page-backed files, not pathname entries.
            let size = path(p, a)
            if size < 0 { return size }
            if b > UInt64(UInt32.max) { return -22 }
            return POSIXVFS.memoryCreate(files, name: UnsafePointer(pathBuffer()), length: Int(size), flags: UInt32(b))
        case 95: // waitid: real child events, with optional non-consuming observation.
            if let result = ProcessManager.waitId(p, type: Int32(truncatingIfNeeded: a), id: Int32(truncatingIfNeeded: b),
                information: c, options: UInt32(truncatingIfNeeded: d), rusage: e) { return result }
            ProcessManager.block(p, kind: .waitId, a: a, b: b, c: c, d: d, e: e)
            return nil
        case 260: // wait4
            if b != 0 && !valid(p, b, 4, write: true) { return -14 }
            if let result = ProcessManager.wait(p, wanted: fd, statusAddress: b, options: c, rusage: d) { return result }
            ProcessManager.block(p, kind: .wait, a: a, b: b, c: c, d: d)
            return nil
        case 261:
            if a != 0 && a != UInt64(ProcessManager.visibleID(p, global: p.pointee.tgid)) { return -3 }
            return resourceLimit(p, resource: b, newAddress: c, oldAddress: d)
        case 268: return NamespaceFiles.setns(p, fd: fd, type: b)
        default: return -38
        }
    }
}

@_cdecl("kernel_syscall")
public func kernelSyscall(_ frame: UInt64) -> UInt64 {
    Scheduler.enterKernel()
    guard let process = ProcessManager.currentProcess() else { panic("SVC without user process") }
    process.pointee.frame = frame
    let words = UnsafePointer<UInt64>(bitPattern: UInt(frame))!
    let traceNumber = words[8], traceTID = process.pointee.pid
    let traced = Syscalls.trace(process, words)
    let pressure = MemoryPressure.generation
    let result = Syscalls.dispatch(process, number: words[8], a: words[0], b: words[1], c: words[2], d: words[3], e: words[4], f: words[5])
    if traced { Syscalls.traceResult(tid: traceTID, number: traceNumber, result: result) }
    if result == -12 && MemoryPressure.generation != pressure { _ = ProcessManager.reclaimAfterMemoryPressure() }
    if let result, process.pointee.state == 1 { ProcessManager.setResult(process, result) }
    return Scheduler.schedule(frame: frame, reason: 1)
}
