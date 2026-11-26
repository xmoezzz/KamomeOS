// EL0 processes, ELF/interpreter loading, fork/exec/wait, and syscall continuations.
// Process operations run IRQ-off; blocking syscalls save a continuation instead
// of blocking the shared exception stack. User pointers are never dereferenced.
enum UserMemory {
    static func readWord(root: UInt64, address: UInt64) -> UInt64? {
        var word: UInt64 = 0
        let okay = withUnsafeMutableBytes(of: &word) {
            VirtualMemory.copyIn(root: root, user: address, kernel: $0.baseAddress!, count: 8)
        }
        return okay ? word : nil
    }

    static func writeWord(root: UInt64, address: UInt64, value: UInt64) -> Bool {
        var word = value
        return withUnsafeBytes(of: &word) {
            VirtualMemory.copyOut(root: root, kernel: $0.baseAddress!, user: address, count: 8)
        }
    }

    static func string(root: UInt64, address: UInt64, into buffer: UnsafeMutablePointer<UInt8>, maximum: Int) -> Int64 {
        if address == 0 { return -14 }
        for i in 0..<maximum {
            let position = address.addingReportingOverflow(UInt64(i))
            if position.overflow || !VirtualMemory.copyIn(root: root, user: position.partialValue,
                    kernel: UnsafeMutableRawPointer(buffer.advanced(by: i)), count: 1) { return -14 }
            if buffer[i] == 0 { return Int64(i) }
        }
        return -36
    }
}

struct ExecArguments {
    static let maximum = 64
    static let stringBytes = 1024
    static let addressOffset = maximum * stringBytes * 2
    static let storageBytes = addressOffset + maximum * 16
    var storage: UnsafeMutableRawPointer
    var argc = 0
    var envc = 0

    static func create() -> ExecArguments? {
        guard let memory = Heap.allocate(byteCount: Self.storageBytes) else { return nil }
        memory.bindMemory(to: UInt8.self, capacity: Self.storageBytes).initialize(repeating: 0, count: Self.storageBytes)
        return ExecArguments(storage: memory)
    }

    func destroy() { Heap.deallocate(storage) }
    func text(_ index: Int) -> UnsafeMutablePointer<UInt8> {
        storage.advanced(by: index * Self.stringBytes).assumingMemoryBound(to: UInt8.self)
    }
    func length(_ index: Int) -> Int {
        var count = 0
        while count < Self.stringBytes && text(index)[count] != 0 { count += 1 }
        return count
    }
    func setAddress(_ index: Int, _ value: UInt64) { storage.storeBytes(of: value, toByteOffset: Self.addressOffset + index * 8, as: UInt64.self) }
    func address(_ index: Int) -> UInt64 { storage.load(fromByteOffset: Self.addressOffset + index * 8, as: UInt64.self) }

    mutating func environment(_ value: StaticString) -> Bool {
        if envc == Self.maximum || value.utf8CodeUnitCount >= Self.stringBytes { return false }
        let target = text(Self.maximum + envc)
        for i in 0..<value.utf8CodeUnitCount { target[i] = value.utf8Start[i] }
        target[value.utf8CodeUnitCount] = 0
        envc += 1
        return true
    }

    mutating func append(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        if argc == Self.maximum || count >= Self.stringBytes { return false }
        for i in 0..<count { text(argc)[i] = bytes[i] }
        text(argc)[count] = 0
        argc += 1
        return true
    }

    mutating func copyVectors(root: UInt64, argv: UInt64, envp: UInt64) -> Int64 {
        for which in 0..<2 {
            let base = which == 0 ? argv : envp
            if base == 0 { continue }
            var count = 0
            while count <= Self.maximum {
                let location = base.addingReportingOverflow(UInt64(count * 8))
                guard !location.overflow, let pointer = UserMemory.readWord(root: root, address: location.partialValue) else { return -14 }
                if pointer == 0 { break }
                if count == Self.maximum { return -7 }
                let size = UserMemory.string(root: root, address: pointer, into: text(which * Self.maximum + count), maximum: Self.stringBytes)
                if size < 0 { return size == -36 ? -7 : size }
                count += 1
            }
            if which == 0 { argc = count } else { envc = count }
        }
        return 0
    }
}

struct LoadedImage {
    var root: UInt64
    var entry: UInt64
    var stack: UInt64
    var breakBase: UInt64
    var credentials = ProcessCredentials()
    var executableFile: ExecutableFile? = nil
}

enum ELFLoader {
    static let stackTop: UInt64 = 0x108000000
    static let stackBytes: UInt64 = 1024 * 1024
    static let imageLimit: UInt64 = 0x104000000

    private struct Header {
        var bytes: UnsafePointer<UInt8>
        var count: Int
        var type: UInt16
        var programOffset: Int
        var programCount: Int
        func u32(_ offset: Int) -> UInt32 { UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        func u64(_ offset: Int) -> UInt64 { UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
    }

    private static func header(bytes: UnsafePointer<UInt8>, count: Int) -> Header? {
        guard count >= 64, bytes[0] == 0x7f, bytes[1] == 69, bytes[2] == 76, bytes[3] == 70,
              bytes[4] == 2, bytes[5] == 1, bytes[6] == 1 else { return nil }
        let data = UnsafeRawPointer(bytes)
        func u16(_ offset: Int) -> UInt16 { data.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }
        let type = u16(16)
        guard (type == 2 || type == 3), u16(18) == 183,
              data.loadUnaligned(fromByteOffset: 20, as: UInt32.self) == 1,
              u16(52) == 64, u16(54) == 56 else { return nil }
        let offset = data.loadUnaligned(fromByteOffset: 32, as: UInt64.self)
        let entries = Int(u16(56))
        guard entries > 0, entries <= 64, offset <= UInt64(count),
              UInt64(entries * 56) <= UInt64(count) - offset else { return nil }
        return Header(bytes: bytes, count: count, type: type, programOffset: Int(offset), programCount: entries)
    }

    // The returned pathname borrows the pinned executable's bytes. Resolve it
    // in the caller's actual mount/root context before building a new image.
    static func interpreter(bytes: UnsafePointer<UInt8>, count: Int) -> (path: UnsafePointer<UInt8>?, length: Int, error: Int64) {
        guard let elf = header(bytes: bytes, count: count) else { return (nil, 0, -8) }
        var result: UnsafePointer<UInt8>? = nil
        var length = 0
        for index in 0..<elf.programCount {
            let at = elf.programOffset + index * 56
            if elf.u32(at) != 3 { continue }
            let offset = elf.u64(at + 8), size = elf.u64(at + 32)
            guard result == nil, size >= 2, size <= UInt64(POSIXVFS.maximumPathBytes),
                  offset <= UInt64(count), size <= UInt64(count) - offset else { return (nil, 0, -8) }
            let path = bytes.advanced(by: Int(offset))
            guard path[Int(size) - 1] == 0 else { return (nil, 0, -8) }
            for character in 0..<(Int(size) - 1) where path[character] == 0 { return (nil, 0, -8) }
            result = path; length = Int(size) - 1
        }
        return (result, length, 0)
    }

    private static func loadSegments(_ elf: Header, root: UInt64, bias: UInt64,
                                     dynamicExecutable: Bool) -> (entry: UInt64, end: UInt64, phdr: UInt64, error: Int64) {
        let biasedEntry = elf.u64(24).addingReportingOverflow(bias)
        guard !biasedEntry.overflow else { return (0, 0, 0, -8) }
        let entry = biasedEntry.partialValue
        var imageEnd: UInt64 = 0, programAddress: UInt64 = 0
        var segments = 0, entryMapped = false
        for index in 0..<elf.programCount {
            let at = elf.programOffset + index * 56
            let type = elf.u32(at)
            if type == 2 && elf.type != 3 && !dynamicExecutable { return (0, 0, 0, -8) }
            if type != 1 { continue }
            let flags = elf.u32(at + 4), fileOffset = elf.u64(at + 8)
            let virtualAddress = elf.u64(at + 16)
            let biasedAddress = virtualAddress.addingReportingOverflow(bias)
            guard !biasedAddress.overflow else { return (0, 0, 0, -8) }
            let address = biasedAddress.partialValue
            let fileBytes = elf.u64(at + 32), memoryBytes = elf.u64(at + 40), alignment = elf.u64(at + 48)
            guard alignment <= 1 || (alignment & (alignment - 1) == 0
                && virtualAddress & (alignment - 1) == fileOffset & (alignment - 1)
                && bias & (alignment - 1) == 0) else { return (0, 0, 0, -8) }
            if memoryBytes == 0 {
                if fileBytes != 0 { return (0, 0, 0, -8) }
                continue
            }
            guard fileBytes <= memoryBytes, fileOffset <= UInt64(elf.count), fileBytes <= UInt64(elf.count) - fileOffset,
                  VirtualMemory.userAddressValid(address, length: memoryBytes), flags & 3 != 3 else { return (0, 0, 0, -8) }
            let bottom = address & ~UInt64(4095), top = (address + memoryBytes + 4095) & ~UInt64(4095)
            guard VirtualMemory.isRangeFree(root: root, address: bottom, length: top - bottom) else { return (0, 0, 0, -8) }
            let protection = (flags & 4 != 0 ? 1 : 0) | (flags & 2 != 0 ? 2 : 0) | (flags & 1 != 0 ? 4 : 0)
            // The last file page is zero-filled before copying. Only whole BSS
            // pages remain sparse; this also applies to the actual interpreter.
            let fileTop = fileBytes == 0 ? bottom : (address + fileBytes + 4095) & ~UInt64(4095)
            if fileTop > bottom {
                guard VirtualMemory.map(root: root, address: bottom, length: fileTop - bottom, protection: protection),
                      VirtualMemory.load(root: root, kernel: UnsafeRawPointer(elf.bytes.advanced(by: Int(fileOffset))),
                        user: address, count: Int(fileBytes)) else { return (0, 0, 0, -12) }
            }
            if top > fileTop && VirtualMemory.mapAnonymous(root: root, address: fileTop,
                length: top - fileTop, protection: protection) != 0 { return (0, 0, 0, -12) }
            let programOffset = UInt64(elf.programOffset)
            if programOffset >= fileOffset, programOffset - fileOffset <= fileBytes,
               UInt64(elf.programCount * 56) <= fileBytes - (programOffset - fileOffset) {
                programAddress = address + programOffset - fileOffset
            }
            if flags & 1 != 0 && entry >= address && entry < address + memoryBytes { entryMapped = true }
            imageEnd = max(imageEnd, top); segments += 1
        }
        guard segments > 0, entryMapped, VirtualMemory.validateExecutable(root: root, address: entry) else { return (0, 0, 0, -8) }
        return (entry, imageEnd, programAddress, 0)
    }

    private static func interpreterBias(_ elf: Header, root: UInt64) -> UInt64? {
        if elf.type == 2 { return 0 }
        var bottom = UInt64.max, top: UInt64 = 0, alignment: UInt64 = 4096
        for index in 0..<elf.programCount {
            let at = elf.programOffset + index * 56
            if elf.u32(at) != 1 || elf.u64(at + 40) == 0 { continue }
            let address = elf.u64(at + 16), size = elf.u64(at + 40), align = elf.u64(at + 48)
            guard address < VirtualMemory.userEnd, size <= VirtualMemory.userEnd - address,
                  align <= VirtualMemory.userEnd, align <= 1 || align & (align - 1) == 0 else { return nil }
            bottom = min(bottom, address & ~UInt64(4095))
            top = max(top, (address + size + 4095) & ~UInt64(4095)); alignment = max(alignment, align)
        }
        guard top > bottom, top - bottom <= VirtualMemory.userEnd - alignment else { return nil }
        let reservation = top - bottom + alignment - 4096
        guard let free = VirtualMemory.findFreeRange(root: root, hint: max(0x120000000, bottom), length: reservation),
              free >= bottom, free - bottom <= UInt64.max - alignment + 1 else { return nil }
        return (free - bottom + alignment - 1) & ~(alignment - 1)
    }

    static func load(bytes: UnsafePointer<UInt8>, count: Int, arguments: ExecArguments,
                     randomWords: (UInt64, UInt64), interpreter: ExecutableFileBytes? = nil,
                     credentials: ProcessCredentials = ProcessCredentials()) -> (LoadedImage?, Int64) {
        guard let main = header(bytes: bytes, count: count) else { return (nil, -8) }
        let requested = Self.interpreter(bytes: bytes, count: count)
        if requested.error != 0 || (requested.path != nil) != (interpreter != nil) { return (nil, -8) }
        let dynamic = requested.path != nil
        guard let root = VirtualMemory.create() else { return (nil, -12) }
        var success = false
        defer { if !success { VirtualMemory.destroy(root: root) } }
        let mapped = loadSegments(main, root: root, bias: main.type == 3 ? VirtualMemory.userBase : 0,
            dynamicExecutable: dynamic)
        if mapped.error != 0 { return (nil, mapped.error) }
        let entry = mapped.entry, imageEnd = mapped.end
        let programCount = main.programCount
        var programAddress = mapped.phdr
        if programAddress == 0 {
            programAddress = 0x106000000
            guard VirtualMemory.map(root: root, address: programAddress, length: 4096, protection: 1),
                  VirtualMemory.load(root: root, kernel: UnsafeRawPointer(bytes.advanced(by: main.programOffset)),
                    user: programAddress, count: programCount * 56) else { return (nil, -12) }
        }
        var startEntry = entry, interpreterBase: UInt64 = 0
        if let interpreter {
            let nested = Self.interpreter(bytes: interpreter.bytes, count: interpreter.count)
            guard nested.error == 0, nested.path == nil,
                  let loader = header(bytes: interpreter.bytes, count: interpreter.count),
                  let bias = interpreterBias(loader, root: root) else { return (nil, -8) }
            let loaded = loadSegments(loader, root: root, bias: bias, dynamicExecutable: true)
            if loaded.error != 0 { return (nil, loaded.error) }
            interpreterBase = bias; startEntry = loaded.entry
        }
        guard Signals.prepareImage(root: root) else { return (nil, -12) }
        guard VirtualMemory.map(root: root, address: stackTop - stackBytes, length: stackBytes, protection: 3) else { return (nil, -12) }
        var cursor = stackTop
        for which in 0..<2 {
            var index = which == 0 ? arguments.envc : arguments.argc
            let base = which == 0 ? ExecArguments.maximum : 0
            while index > 0 {
                index -= 1
                let size = arguments.length(base + index) + 1
                cursor -= UInt64(size)
                guard VirtualMemory.load(root: root, kernel: UnsafeRawPointer(arguments.text(base + index)), user: cursor, count: size) else { return (nil, -14) }
                arguments.setAddress(base + index, cursor)
            }
        }
        // The caller captures a complete tuple of genuine entropy before
        // loading. libc may dereference AT_RANDOM unconditionally, so a short
        // or pending device read must never produce an image without this entry.
        cursor = (cursor - 16) & ~UInt64(15)
        let randomAddress = cursor
        var randomBlock = randomWords
        let randomWritten = withUnsafeBytes(of: &randomBlock) {
            VirtualMemory.load(root: root, kernel: $0.baseAddress!, user: randomAddress, count: 16)
        }
        if !randomWritten { return (nil, -14) }
        let auxiliaryPairs = 17
        let wordCount = arguments.argc + arguments.envc + 3 + auxiliaryPairs * 2
        let stack = (cursor - UInt64(wordCount * 8)) & ~UInt64(15)
        var wordIndex = 0
        func push(_ value: UInt64) -> Bool {
            let okay = UserMemory.writeWord(root: root, address: stack + UInt64(wordIndex * 8), value: value)
            wordIndex += 1
            return okay
        }
        guard push(UInt64(arguments.argc)) else { return (nil, -14) }
        for i in 0..<arguments.argc { if !push(arguments.address(i)) { return (nil, -14) } }
        guard push(0) else { return (nil, -14) }
        for i in 0..<arguments.envc { if !push(arguments.address(ExecArguments.maximum + i)) { return (nil, -14) } }
        guard push(0),
              push(3), push(programAddress), push(4), push(56), push(5), push(UInt64(programCount)),
              push(6), push(4096), push(7), push(interpreterBase), push(8), push(0), push(9), push(entry),
              push(11), push(UInt64(credentials.realUID)), push(12), push(UInt64(credentials.effectiveUID)),
              push(13), push(UInt64(credentials.realGID)), push(14), push(UInt64(credentials.effectiveGID)),
              push(16), push(3), push(17), push(100), push(23),
              push(credentials.realUID != credentials.effectiveUID || credentials.realGID != credentials.effectiveGID ? 1 : 0),
              push(31), push(arguments.argc == 0 ? 0 : arguments.address(0)) else { return (nil, -14) }
        guard push(25), push(randomAddress), push(0), push(0) else { return (nil, -14) }
        success = true
        return (LoadedImage(root: root, entry: startEntry, stack: stack, breakBase: imageEnd, credentials: credentials), 0)
    }
}

enum PendingSyscall: UInt64 { case none, read, write, readVector, writeVector, wait, waitId, sleep, poll, ioctl, signalSuspend, vfork, futex, socket, pselect, epoll, flock, open, mqSend, mqReceive, exec, recordLock }

// A process owns one address space, descriptor table, disposition table and
// waitable identity. Scheduler tasks have distinct TIDs, register frames, TLS,
// masks and blocked syscalls. A zombie retains only this small shared record.
struct ProcessShared {
    var references: Int = 1
    var tgid: Int32 = 0
    var parent: Int32 = 0
    var parentTaskID: Int32 = 0
    var childSubreaper = false
    var oomScoreAdjustment: Int32 = 0
    var group: Int32 = 0
    var session: Int32 = 0
    var terminalDetached = false
    var execed = false
    var signals: UnsafeMutablePointer<SignalState>? = nil
    var root: UInt64 = 0
    var breakBase: UInt64 = 0
    var currentBreak: UInt64 = 0
    var nextMapping: UInt64 = 0x110000000
    var waitStatus: Int32 = 0
    var waitEvent: Int32 = 0
    var autoReap = false
    var executable: UnsafeMutablePointer<UInt8>? = nil
    var executableLength: Int = 0
    var executableFile: ExecutableFile? = nil
    var startedTicks: UInt64 = 0
    var userTicks: UInt64 = 0
    var systemTicks: UInt64 = 0
    var childUserTicks: UInt64 = 0
    var childSystemTicks: UInt64 = 0
    var minorFaults: UInt64 = 0
    var childMinorFaults: UInt64 = 0
    var peakResidentKB: UInt64 = 0
    var childPeakResidentKB: UInt64 = 0
    var voluntarySwitches: UInt64 = 0
    var involuntarySwitches: UInt64 = 0
}

struct UserProcess {
    var namespaces = TaskNamespaces()
    var state: UInt64 = 0 // 0 unused, 1 live, 2 zombie, 3 stopped.
    var pid: Int32 = 0 // Kernel task ID; getpid exposes the shared TGID instead.
    var credentials = ProcessCredentials()
    var shared: UnsafeMutablePointer<ProcessShared>? = nil
    var tgid: Int32 { shared?.pointee.tgid ?? 0 }
    var parent: Int32 {
        get { shared?.pointee.parent ?? 0 }
        set { shared!.pointee.parent = newValue }
    }
    var group: Int32 {
        get { shared?.pointee.group ?? 0 }
        set {
            let previous = shared!.pointee.group
            Namespaces.retainIdentity(global: newValue)
            shared!.pointee.group = newValue
            Namespaces.releaseIdentity(global: previous)
        }
    }
    var session: Int32 {
        get { shared?.pointee.session ?? 0 }
        set {
            let previous = shared!.pointee.session
            Namespaces.retainIdentity(global: newValue)
            shared!.pointee.session = newValue
            Namespaces.releaseIdentity(global: previous)
        }
    }
    var terminalDetached: Bool {
        get { shared?.pointee.terminalDetached ?? true }
        set { shared!.pointee.terminalDetached = newValue }
    }
    var execed: Bool {
        get { shared?.pointee.execed ?? false }
        set { shared!.pointee.execed = newValue }
    }
    var root: UInt64 {
        get { shared?.pointee.root ?? 0 }
        set { shared!.pointee.root = newValue }
    }
    // CLONE_FS shares this refcounted cwd/root/umask object. unshare(CLONE_FS)
    // splits it while retaining the same independently refcounted FD table.
    var context: UnsafeMutablePointer<VFSContext>? = nil
    var breakBase: UInt64 {
        get { shared?.pointee.breakBase ?? 0 }
        set { shared!.pointee.breakBase = newValue }
    }
    var currentBreak: UInt64 {
        get { shared?.pointee.currentBreak ?? 0 }
        set { shared!.pointee.currentBreak = newValue }
    }
    var nextMapping: UInt64 {
        get { shared?.pointee.nextMapping ?? 0 }
        set { shared!.pointee.nextMapping = newValue }
    }
    var waitStatus: Int32 {
        get { shared?.pointee.waitStatus ?? 0 }
        set { shared!.pointee.waitStatus = newValue }
    }
    var waitEvent: Int32 {
        get { shared?.pointee.waitEvent ?? 0 }
        set { shared!.pointee.waitEvent = newValue }
    }
    var autoReap: Bool {
        get { shared?.pointee.autoReap ?? false }
        set { shared!.pointee.autoReap = newValue }
    }
    var vforkParent: Int32 = 0
    var clearChildTID: UInt64 = 0
    var parentDeathSignal: Int32 = 0
    var signals: UnsafeMutablePointer<SignalState>? = nil
    var thread: Int = 0
    var frame: UInt64 = 0
    var pending: PendingSyscall = .none
    var argument0: UInt64 = 0
    var argument1: UInt64 = 0
    var argument2: UInt64 = 0
    var argument3: UInt64 = 0
    var argument4: UInt64 = 0
    var argument5: UInt64 = 0
    var argument6: UInt64 = 0
    var selectReaders = SelectFDSet()
    var selectWriters = SelectFDSet()
    var selectExceptions = SelectFDSet()
    var deadline: UInt64 = 0
    var userTicks: UInt64 = 0
    var systemTicks: UInt64 = 0
}

enum ProcessManager {
    // A blocked syscall resumes on the scheduler stack on behalf of this
    // task, which need not be the previously scheduled EL0 task.
    private static var servicingProcess: UnsafeMutablePointer<UserProcess>? = nil
    static let capacity = 64
    static let processCapacity = 32
    private static var processes: UnsafeMutablePointer<UserProcess>? = nil
    private static var nextPID: Int32 = 1
    private static var processCount = 0
    private static var initPID: Int32 = 0
    static var initProcessID: Int32 { initPID }

    static func initialize() -> Bool {
        guard Namespaces.initialize() else { return false }
        guard let memory = Heap.allocate(byteCount: MemoryLayout<UserProcess>.stride * capacity) else { return false }
        let table = memory.bindMemory(to: UserProcess.self, capacity: capacity)
        for i in 0..<capacity { table.advanced(by: i).initialize(to: UserProcess()) }
        processes = table
        return Syscalls.initialize()
    }

    static func lookup(_ pid: Int32) -> UnsafeMutablePointer<UserProcess>? {
        guard let processes else { return nil }
        for i in 0..<capacity where processes[i].state != 0 && processes[i].pid == pid { return processes.advanced(by: i) }
        return nil
    }

    static func currentProcess() -> UnsafeMutablePointer<UserProcess>? { servicingProcess ?? lookup(Scheduler.currentProcessID()) }

    static func currentPIDNamespace() -> Int32 { currentProcess()?.pointee.namespaces.activePID ?? 0 }
    static func visibleID(_ caller: UnsafeMutablePointer<UserProcess>, global: Int32) -> Int32 {
        Namespaces.visibleID(global: global, in: caller.pointee.namespaces.activePID)
    }
    static func lookupVisibleTask(_ caller: UnsafeMutablePointer<UserProcess>, pid: Int32) -> UnsafeMutablePointer<UserProcess>? {
        guard let global = Namespaces.globalID(local: pid, in: caller.pointee.namespaces.activePID) else { return nil }
        return lookup(global)
    }
    static func lookupVisibleProcess(_ caller: UnsafeMutablePointer<UserProcess>, pid: Int32) -> UnsafeMutablePointer<UserProcess>? {
        guard let global = Namespaces.globalID(local: pid, in: caller.pointee.namespaces.activePID) else { return nil }
        return lookupProcess(global)
    }
    static func groupIdentity(_ caller: UnsafeMutablePointer<UserProcess>, pid: Int32, session: Bool) -> Int64 {
        guard let target = pid == 0 ? caller : lookupVisibleProcess(caller, pid: pid) else { return -3 }
        return Int64(visibleID(caller, global: session ? target.pointee.session : target.pointee.group))
    }
    static func unshareNamespaces(_ caller: UnsafeMutablePointer<UserProcess>, flags: UInt64) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        let newMount: UInt64 = 0x20000, cloneFS: UInt64 = 0x200
        if flags & ~(Namespaces.supportedFlags | newMount | cloneFS) != 0 { return -22 }
        if flags == 0 { return 0 }
        if flags & ~cloneFS != 0 && !caller.pointee.credentials.has(LinuxCapability.systemAdmin) { return -1 }
        let multiple = (caller.pointee.shared?.pointee.references ?? 0) > 1
        let checked = Namespaces.canUnshare(caller.pointee.namespaces,
            flags: flags & Namespaces.supportedFlags, multithreaded: multiple)
        if checked < 0 { return checked }
        var detached: UnsafeMutablePointer<VFSContext>? = nil
        if flags & (newMount | cloneFS) != 0 {
            guard let original = caller.pointee.context else { return -3 }
            guard let copy = POSIXVFS.cloneContext(original, shareDescriptors: true) else { return -12 }
            detached = copy
        }
        var committed = false
        defer { if !committed, let detached { POSIXVFS.destroyContext(detached) } }
        if flags & newMount != 0 {
            let files = detached!
            let result = Mounts.canUnshare(files)
            if result < 0 { return result }
            let applied = Mounts.unshare(files)
            if applied < 0 { return applied }
        }
        // Both modules preflight under the same IRQ guard; this commit needs
        // only preallocated namespace slots and cannot invalidate mount work.
        let result = Namespaces.unshare(&caller.pointee.namespaces,
            flags: flags & Namespaces.supportedFlags, multithreaded: multiple)
        if result < 0 { return result }
        if let detached {
            let previous = caller.pointee.context!
            caller.pointee.context = detached
            POSIXVFS.destroyContext(previous)
        }
        committed = true
        return 0
    }

    static func lookupProcess(_ pid: Int32) -> UnsafeMutablePointer<UserProcess>? {
        guard let processes else { return nil }
        // The original leader can exit while other tasks remain alive.
        for i in 0..<capacity where processes[i].state != 0 && processes[i].tgid == pid {
            return processes.advanced(by: i)
        }
        return nil
    }

    private static func representative(_ slot: Int) -> Bool {
        guard let processes else { return false }
        for i in 0..<slot where processes[i].state != 0 && processes[i].shared == processes[slot].shared { return false }
        return true
    }

    private static func createShared(tgid: Int32, signals: UnsafeMutablePointer<SignalState>) -> UnsafeMutablePointer<ProcessShared>? {
        guard processCount < processCapacity,
              let memory = Heap.allocate(byteCount: MemoryLayout<ProcessShared>.stride) else { return nil }
        guard let pending = Signals.cloneThread(signals) else { Heap.deallocate(memory); return nil }
        guard let executable = Heap.allocate(byteCount: 256) else {
            Signals.destroy(pending); Heap.deallocate(memory); return nil
        }
        executable.initializeMemory(as: UInt8.self, repeating: 0, count: 256)
        let shared = memory.bindMemory(to: ProcessShared.self, capacity: 1)
        shared.initialize(to: ProcessShared(tgid: tgid, signals: pending,
            executable: executable.assumingMemoryBound(to: UInt8.self), startedTicks: Clock.elapsedTicks()))
        processCount += 1
        return shared
    }

    private static func releaseRecord(_ process: UnsafeMutablePointer<UserProcess>) {
        if let shared = process.pointee.shared { releaseShared(shared) }
        Namespaces.releaseTask(process.pointee.namespaces)
        process.pointee = UserProcess()
    }

    private static func releaseShared(_ shared: UnsafeMutablePointer<ProcessShared>) {
        shared.pointee.references -= 1
        if shared.pointee.references != 0 { return }
        Namespaces.releaseIdentity(global: shared.pointee.group)
        Namespaces.releaseIdentity(global: shared.pointee.session)
        if let signals = shared.pointee.signals { Signals.destroy(signals) }
        if let executable = shared.pointee.executable { Heap.deallocate(UnsafeMutableRawPointer(executable)) }
        if let file = shared.pointee.executableFile { POSIXVFS.releaseExecutable(file) }
        shared.deinitialize(count: 1)
        Heap.deallocate(UnsafeMutableRawPointer(shared))
        processCount -= 1
    }

    static func setExecutable(_ process: UnsafeMutablePointer<UserProcess>, path: UnsafePointer<UInt8>, length: Int) {
        guard let shared = process.pointee.shared, let bytes = shared.pointee.executable else { return }
        if let file = shared.pointee.executableFile, let context = process.pointee.context {
            if POSIXVFS.nodes![file.node].kind == 10, let (name, length) = POSIXVFS.memoryName(node: file.node) {
                let prefix: StaticString = "/memfd:"
                for i in 0..<prefix.utf8CodeUnitCount { bytes[i] = prefix.utf8Start[i] }
                let copied = min(length, 255 - prefix.utf8CodeUnitCount)
                for i in 0..<copied { bytes[prefix.utf8CodeUnitCount + i] = name[i] }
                let count = prefix.utf8CodeUnitCount + copied
                bytes[count] = 0; shared.pointee.executableLength = count
                return
            }
            let resolved = Mounts.path(file.location, relativeTo: context.pointee.rootLocation, buffer: bytes, capacity: 255)
            if resolved >= 0 {
                bytes[Int(resolved)] = 0; shared.pointee.executableLength = Int(resolved)
                return
            }
        }
        let count = min(length, 255)
        for i in 0..<count { bytes[i] = path[i] }
        bytes[count] = 0; shared.pointee.executableLength = count
    }

    static func account(tid: Int32, ticks: UInt64, kernel: Bool) {
        guard let task = lookup(tid), let shared = task.pointee.shared else { return }
        if kernel { task.pointee.systemTicks &+= ticks; shared.pointee.systemTicks &+= ticks }
        else { task.pointee.userTicks &+= ticks; shared.pointee.userTicks &+= ticks }
    }

    static func updateResidentPeak(_ process: UnsafeMutablePointer<UserProcess>) {
        guard let shared = process.pointee.shared, shared.pointee.root != 0 else { return }
        let kb = VirtualMemory.residentPages(root: shared.pointee.root) * 4
        if kb > shared.pointee.peakResidentKB { shared.pointee.peakResidentKB = kb }
    }

    static func liveTaskCount() -> Int {
        guard let processes else { return 0 }
        var count = 0
        for i in 0..<capacity where processes[i].state == 1 || processes[i].state == 3 { count += 1 }
        return count
    }

    static func procSnapshot(pid: Int32) -> ProcProcessSnapshot? {
        guard let task = lookup(pid) ?? lookupProcess(pid), let shared = task.pointee.shared else { return nil }
        var result = ProcProcessSnapshot()
        result.pid = pid; result.tgid = task.pointee.tgid
        result.parent = task.pointee.parent; result.group = task.pointee.group; result.session = task.pointee.session
        result.credentials = task.pointee.credentials
        result.namespaces = task.pointee.namespaces
        result.oomScoreAdjustment = shared.pointee.oomScoreAdjustment
        result.state = task.pointee.state == 2 ? 90 : (task.pointee.state == 3 ? 84 : (task.pointee.pending == .none ? 82 : 83))
        if let processes {
            for i in 0..<capacity where processes[i].state != 0 && processes[i].shared == shared { result.threads += 1 }
        }
        result.startedTicks = shared.pointee.startedTicks
        result.userTicks = pid == task.pointee.tgid ? shared.pointee.userTicks : task.pointee.userTicks
        result.systemTicks = pid == task.pointee.tgid ? shared.pointee.systemTicks : task.pointee.systemTicks
        result.childUserTicks = shared.pointee.childUserTicks; result.childSystemTicks = shared.pointee.childSystemTicks
        result.minorFaults = shared.pointee.minorFaults; result.childMinorFaults = shared.pointee.childMinorFaults
        result.root = task.pointee.root; result.breakBase = task.pointee.breakBase; result.stackTop = ELFLoader.stackTop
        if !task.pointee.terminalDetached && TTY.sessionID == task.pointee.session {
            result.terminalDevice = 0x500; result.foregroundGroup = TTY.foregroundGroup
        }
        if let signals = task.pointee.signals {
            result.signalPending = signals.pointee.pendingBits | (shared.pointee.signals?.pointee.pendingBits ?? 0)
            result.signalBlocked = signals.pointee.blocked
            for i in 0..<64 {
                let action = signals.pointee.actions[i]
                if action.handler == 1 { result.signalIgnored |= UInt64(1) << UInt64(i) }
                if action.handler > 1 { result.signalCaught |= UInt64(1) << UInt64(i) }
            }
        }
        if let executable = shared.pointee.executable { result.executable = UnsafePointer(executable) }
        result.executableLength = shared.pointee.executableLength; result.exitCode = task.pointee.waitStatus
        result.executableFile = shared.pointee.executableFile
        result.context = task.pointee.context
        return result
    }

    // /proc/<tgid>/task enumerates actual task records. The process-level
    // representative fallback must not resurrect an exited leader as a TID.
    static func procThreadExists(pid: Int32) -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        return lookup(pid) != nil
    }

    static func procThreadID(after: Int32, tgid: Int32) -> Int32? {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let processes else { return nil }
        var next: Int32? = nil
        for i in 0..<capacity where processes[i].state != 0
            && processes[i].tgid == tgid && processes[i].pid > after {
            if next == nil || processes[i].pid < next! { next = processes[i].pid }
        }
        return next
    }

    // A proc root lists process groups, including an unreaped zombie or a
    // group whose original leader exited while another real task survives.
    // Individual nonleader TIDs remain addressable but are not root entries.
    static func procProcessExists(pid: Int32) -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        return lookupProcess(pid) != nil
    }

    static func procProcessID(after: Int32) -> Int32? {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let processes else { return nil }
        var next: Int32? = nil
        for i in 0..<capacity where processes[i].state != 0 && processes[i].tgid > after {
            if next == nil || processes[i].tgid < next! { next = processes[i].tgid }
        }
        return next
    }

    // Called only at a completed syscall/fault boundary with no in-progress
    // VFS/VM operation. The root init and explicit -1000 tasks are protected.
    static func reclaimAfterMemoryPressure() -> Bool {
        guard let processes else { return false }
        var victim: UnsafeMutablePointer<UserProcess>? = nil
        var highest: Int64 = -1
        for i in 0..<capacity where (processes[i].state == 1 || processes[i].state == 3) && representative(i) {
            let task = processes.advanced(by: i)
            if task.pointee.tgid == initPID || task.pointee.root == 0 ||
                Scheduler.addressSpaceRunsOnOtherCPU(task.pointee.root) { continue }
            guard let shared = task.pointee.shared,
                  let score = MemoryPressure.score(residentPages: VirtualMemory.residentPages(root: task.pointee.root),
                    adjustment: shared.pointee.oomScoreAdjustment, totalPages: UInt64(VirtualMemory.pageCount)) else { continue }
            if score > highest { highest = score; victim = task }
        }
        guard let victim else { return false }
        Console.write("OOM: terminating pid="); Console.decimal(UInt64(victim.pointee.tgid))
        Console.write(" resident_pages="); Console.decimal(VirtualMemory.residentPages(root: victim.pointee.root))
        Console.write(" allocator=")
        if MemoryPressure.lastAllocator == 1 { Console.write("heap") }
        else if MemoryPressure.lastAllocator == 2 { Console.write("pages") }
        else { Console.write("unknown") }
        Console.write(" request_bytes="); Console.decimal(MemoryPressure.lastRequest)
        Console.write(" available_at_failure="); Console.decimal(MemoryPressure.availableAtFailure)
        Console.write(" pool_used_now="); Console.decimal(VirtualMemory.usedPages())
        Console.write(" pool_total_pages="); Console.decimal(UInt64(VirtualMemory.pageCount))
        Console.write(" heap_free_now="); Console.decimal(Heap.freeBytes()); Console.put(10)
        finish(victim, status: 9)
        return true
    }

    static func setOOMScoreAdjustment(pid: Int32, value: Int32) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if value < -1000 || value > 1000 { return -22 }
        guard let target = lookup(pid) ?? lookupProcess(pid), let shared = target.pointee.shared else { return -3 }
        if value < shared.pointee.oomScoreAdjustment &&
            !(currentProcess()?.pointee.credentials.has(LinuxCapability.systemResource) ?? true) { return -13 }
        shared.pointee.oomScoreAdjustment = value
        return 0
    }

    static func writeUsage(_ target: UnsafeMutablePointer<UserProcess>, into buffer: UnsafeMutableRawPointer,
                           who: Int32 = 0, includeChildren: Bool = false) {
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 144)
        guard let shared = target.pointee.shared else { return }
        var user = who == 1 ? target.pointee.userTicks : (who == -1 ? shared.pointee.childUserTicks : shared.pointee.userTicks)
        var system = who == 1 ? target.pointee.systemTicks : (who == -1 ? shared.pointee.childSystemTicks : shared.pointee.systemTicks)
        if includeChildren { user &+= shared.pointee.childUserTicks; system &+= shared.pointee.childSystemTicks }
        let frequency = Clock.ticksPerSecond()
        for (index, ticks) in [(0, user), (16, system)] {
            buffer.storeBytes(of: Int64(ticks / frequency), toByteOffset: index, as: Int64.self)
            buffer.storeBytes(of: Int64((ticks % frequency) * 1_000_000 / frequency), toByteOffset: index + 8, as: Int64.self)
        }
        let peak = who == -1 ? shared.pointee.childPeakResidentKB : (includeChildren ? max(shared.pointee.peakResidentKB, shared.pointee.childPeakResidentKB) : shared.pointee.peakResidentKB)
        let faults = who == -1 ? shared.pointee.childMinorFaults : shared.pointee.minorFaults
        buffer.storeBytes(of: peak, toByteOffset: 32, as: UInt64.self)
        buffer.storeBytes(of: faults, toByteOffset: 64, as: UInt64.self)
        buffer.storeBytes(of: shared.pointee.voluntarySwitches, toByteOffset: 128, as: UInt64.self)
        buffer.storeBytes(of: shared.pointee.involuntarySwitches, toByteOffset: 136, as: UInt64.self)
    }

    static func discardPending(tgid: Int32, signal: Int32) {
        guard let processes else { return }
        var shared: UnsafeMutablePointer<SignalState>? = nil
        for i in 0..<capacity where processes[i].state != 0 && processes[i].tgid == tgid {
            if let state = processes[i].signals { Signals.discard(state, signal) }
            shared = processes[i].shared?.pointee.signals
        }
        if let shared { Signals.discard(shared, signal) }
    }

    private static func emptySlot() -> UnsafeMutablePointer<UserProcess>? {
        guard let processes else { return nil }
        for i in 0..<capacity where processes[i].state == 0 { return processes.advanced(by: i) }
        return nil
    }

    static func setResult(_ process: UnsafeMutablePointer<UserProcess>, _ result: Int64) {
        UnsafeMutableRawPointer(bitPattern: UInt(process.pointee.frame))!.storeBytes(of: UInt64(bitPattern: result), as: UInt64.self)
    }

    static func block(_ process: UnsafeMutablePointer<UserProcess>, kind: PendingSyscall,
                      a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0, d: UInt64 = 0,
                      e: UInt64 = 0, f: UInt64 = 0, g: UInt64 = 0, deadline: UInt64 = 0) {
        process.pointee.pending = kind
        process.pointee.argument0 = a
        process.pointee.argument1 = b
        process.pointee.argument2 = c
        process.pointee.argument3 = d
        process.pointee.argument4 = e
        process.pointee.argument5 = f
        process.pointee.argument6 = g
        process.pointee.deadline = deadline
        if deadline == 0 && (kind == .read || kind == .write || kind == .readVector || kind == .writeVector || kind == .socket),
           let files = process.pointee.context,
           let node = RouteNetlink.node(files, fd: Int32(truncatingIfNeeded: kind == .socket ? b : a)) {
            let sending = kind == .write || kind == .writeVector || (kind == .socket && (a == 206 || a == 211))
            let milliseconds = sending ? RouteNetlink.state(node).pointee.sendTimeout : RouteNetlink.state(node).pointee.receiveTimeout
            if milliseconds != 0 { process.pointee.deadline = Syscalls.relativeDeadline(milliseconds) }
        }
        Scheduler.blockUser(thread: process.pointee.thread)
    }

    static func cancelPendingResources(_ process: UnsafeMutablePointer<UserProcess>) {
        if process.pointee.pending == .open {
            POSIXVFS.cancelOpen(wait: VFSOpenWait(open: Int32(truncatingIfNeeded: process.pointee.argument0),
                generation: process.pointee.argument1, descriptorFlags: UInt32(truncatingIfNeeded: process.pointee.argument2)))
        }
        Syscalls.releaseMessageQueueWait(process)
    }

    private static func finishTaskResources(_ process: UnsafeMutablePointer<UserProcess>) {
        let previousService = servicingProcess
        servicingProcess = process
        defer { servicingProcess = previousService }
        cancelPendingResources(process)
        parentTaskExited(process)
        Cgroups.unregisterTask(tid: process.pointee.pid)
        Signals.releaseClaims(process)
        if process.pointee.clearChildTID != 0 {
            var zero: UInt32 = 0
            let copied = withUnsafeBytes(of: &zero) {
                VirtualMemory.copyOut(root: process.pointee.root, kernel: $0.baseAddress!, user: process.pointee.clearChildTID, count: 4)
            }
            if copied, let key = VirtualMemory.translate(root: process.pointee.root, address: process.pointee.clearChildTID) {
                _ = futexWake(key: key, maximum: 1)
            }
            process.pointee.clearChildTID = 0
        }
        process.pointee.pending = .none
        if let state = process.pointee.signals { Signals.destroy(state) }
        process.pointee.signals = nil
        if let context = process.pointee.context { POSIXVFS.destroyContext(context) }
        process.pointee.context = nil
        Scheduler.finishUser(thread: process.pointee.thread)
        completeVfork(process)
    }

    // SYS_exit is task-local. Only the final task creates a waitable process
    // zombie, closes descriptors and releases the address space.
    static func exitTask(_ process: UnsafeMutablePointer<UserProcess>, status: Int32) {
        guard process.pointee.state == 1 || process.pointee.state == 3,
              let shared = process.pointee.shared else { return }
        updateResidentPeak(process)
        finishTaskResources(process)
        if shared.pointee.references > 1 {
            releaseRecord(process)
            return
        }
        RecordLocks.release(owner: process.pointee.tgid)
        POSIXTimers.remove(owner: process.pointee.tgid)
        MessageQueues.processExited(process.pointee.tgid)
        if let file = shared.pointee.executableFile {
            shared.pointee.executableFile = nil
            POSIXVFS.releaseExecutable(file)
        }
        let root = process.pointee.root
        VirtualMemory.activate(root: VirtualMemory.kernelRoot)
        process.pointee.root = 0
        releaseAddressSpace(root)
        if let signals = shared.pointee.signals { Signals.destroy(signals) }
        shared.pointee.signals = nil
        process.pointee.waitStatus = status
        process.pointee.waitEvent = 0
        process.pointee.state = 2
        Namespaces.becomeGroupLeader(&process.pointee.namespaces)
        process.pointee.pid = process.pointee.tgid
        process.pointee.thread = 0
        process.pointee.frame = 0
        if process.pointee.tgid == process.pointee.session && TTY.sessionID == process.pointee.session {
            let foreground = TTY.foregroundGroup
            TTY.detach()
            process.pointee.terminalDetached = true
            if foreground > 0 {
                _ = signalGroup(pgid: foreground, signal: 1)
                _ = signalGroup(pgid: foreground, signal: 18)
            }
        }
        namespaceInitExited(process)
        notifyParent(process, code: status & 127 == 0 ? 1 : 2,
            status: status & 127 == 0 ? (status >> 8) & 255 : status & 127)
        adoptChildren(of: process.pointee.tgid)
    }

    // Fatal signals and exit_group terminate every task, with one SIGCHLD and
    // one wait status. The selected record survives as the process zombie.
    static func finish(_ process: UnsafeMutablePointer<UserProcess>, status: Int32) {
        guard process.pointee.state == 1 || process.pointee.state == 3,
              let processes else { return }
        // Never tear down an address space underneath a remote CPU.  Fatal
        // requests for a remotely-running process are converted into a pending
        // fatal signal; its own timer/syscall boundary performs the teardown.
        if process.pointee.root != 0 && Scheduler.addressSpaceRunsOnOtherCPU(process.pointee.root) {
            let encodedSignal = status & 127
            _ = Signals.queueProcess(process, signal: encodedSignal > 0 ? encodedSignal : 9)
            return
        }
        let shared = process.pointee.shared
        for i in 0..<capacity {
            let sibling = processes.advanced(by: i)
            if sibling != process && sibling.pointee.state != 0 && sibling.pointee.shared == shared {
                finishTaskResources(sibling)
                releaseRecord(sibling)
            }
        }
        exitTask(process, status: status)
    }

    private static func releaseAddressSpace(_ root: UInt64) {
        if root == 0 { return }
        if let processes {
            for i in 0..<capacity where processes[i].state != 0 && processes[i].root == root { return }
        }
        VirtualMemory.destroy(root: root)
    }

    private static func completeVfork(_ child: UnsafeMutablePointer<UserProcess>) {
        guard child.pointee.vforkParent != 0 else { return }
        if let parent = lookup(child.pointee.vforkParent), parent.pointee.state == 1,
           parent.pointee.pending == .vfork, parent.pointee.argument0 == UInt64(child.pointee.tgid) {
            parent.pointee.pending = .none
            setResult(parent, Int64(Namespaces.visibleID(global: child.pointee.tgid, in: parent.pointee.namespaces.activePID)))
            Scheduler.wakeUser(thread: parent.pointee.thread)
        }
        child.pointee.vforkParent = 0
    }

    private static func notifyParent(_ child: UnsafeMutablePointer<UserProcess>, code: Int32, status: Int32) {
        if let parent = lookupProcess(child.pointee.parent), parent.pointee.state == 1 || parent.pointee.state == 3 {
            Signals.childEvent(parent, pid: child.pointee.tgid, status: status, code: code)
            if child.pointee.state == 2 && Signals.discardsChildren(parent) { child.pointee.autoReap = true }
        }
    }

    private static func adoptChildren(of parentPID: Int32) {
        guard let processes else { return }
        let namespace = lookupProcess(parentPID)?.pointee.namespaces.activePID ?? 0
        let reaper = namespace == 0 ? initPID : Namespaces.initProcess(in: namespace)
        let candidate = reaper == parentPID ? nil : lookupProcess(reaper)
        var adopter = candidate != nil && (candidate!.pointee.state == 1 || candidate!.pointee.state == 3) ? reaper : 0
        var ancestor = lookupProcess(parentPID)?.pointee.parent ?? 0
        var depth = 0
        while ancestor > 0 && depth < processCapacity {
            guard let task = lookupProcess(ancestor) else { break }
            if task.pointee.namespaces.activePID != namespace { break }
            if (task.pointee.state == 1 || task.pointee.state == 3) && task.pointee.shared?.pointee.childSubreaper == true {
                adopter = task.pointee.tgid; break
            }
            ancestor = task.pointee.parent; depth += 1
        }
        for i in 0..<capacity where processes[i].state != 0 && processes[i].parent == parentPID && representative(i) {
            let child = processes.advanced(by: i)
            child.pointee.parent = adopter
            child.pointee.shared?.pointee.parentTaskID = adopter == 0 ? 0 : (lookupProcess(adopter)?.pointee.pid ?? 0)
            child.pointee.autoReap = adopter == 0
            if adopter != 0 && child.pointee.state == 2 {
                let status = child.pointee.waitStatus
                notifyParent(child, code: status & 127 == 0 ? 1 : 2,
                    status: status & 127 == 0 ? (status >> 8) & 255 : status & 127)
            }
        }
    }

    private static func namespaceInitExited(_ process: UnsafeMutablePointer<UserProcess>) {
        let namespace = process.pointee.namespaces.activePID
        guard Namespaces.markInitExited(global: process.pointee.tgid, namespace: namespace), let processes else { return }
        // The namespace cannot accept new children after its init exits. Kill
        // every remaining process in it and descendant namespaces, including
        // stopped tasks, through the real group teardown path.
        for i in 0..<capacity {
            let target = processes.advanced(by: i)
            if target != process && (target.pointee.state == 1 || target.pointee.state == 3)
                && target.pointee.tgid != process.pointee.tgid
                && Namespaces.isDescendant(target.pointee.namespaces.activePID, of: namespace) {
                finish(target, status: 9)
            }
        }
    }

    // Linux parent-death notifications follow the creating task, including
    // its exit while sibling threads in the parent process remain alive.
    private static func parentTaskExited(_ parent: UnsafeMutablePointer<UserProcess>) {
        guard let processes else { return }
        for i in 0..<capacity where processes[i].state == 1 || processes[i].state == 3 {
            let child = processes.advanced(by: i)
            if child.pointee.shared?.pointee.parentTaskID == parent.pointee.pid && child.pointee.parentDeathSignal != 0 {
                _ = Signals.queueProcess(child, signal: child.pointee.parentDeathSignal, sender: parent.pointee.tgid)
            }
        }
        var replacement: Int32 = 0
        for i in 0..<capacity where processes[i].pid != parent.pointee.pid && processes[i].tgid == parent.pointee.tgid && (processes[i].state == 1 || processes[i].state == 3) {
            replacement = processes[i].pid; break
        }
        if replacement != 0 {
            for i in 0..<capacity where processes[i].state != 0 && processes[i].shared?.pointee.parentTaskID == parent.pointee.pid {
                processes[i].shared?.pointee.parentTaskID = replacement
            }
        }
    }

    static func fork(_ parent: UnsafeMutablePointer<UserProcess>, shared: Bool = false,
                     namespaceFlags: UInt64 = 0, cloneParent: Bool = false, stack: UInt64 = 0) -> Int64 {
        if stack != 0 && (stack & 15 != 0 || !VirtualMemory.validate(root: parent.pointee.root,
            address: stack, length: 16, write: true)) { return stack & 15 != 0 ? -22 : -14 }
        if cloneParent && (namespaceFlags & Namespaces.newPID != 0 ||
            visibleID(parent, global: parent.pointee.tgid) == 1) { return -22 }
        guard let child = emptySlot(), nextPID < Int32.max, processCount < processCapacity,
              let context = parent.pointee.context else { return -11 }
        if namespaceFlags != 0 && !parent.pointee.credentials.has(LinuxCapability.systemAdmin) { return -1 }
        if namespaceFlags & ~(Namespaces.supportedFlags | UInt64(0x20000)) != 0 { return -22 }
        let pid = nextPID
        let prepared = Namespaces.prepareTask(parent: parent.pointee.namespaces, globalTID: pid, globalTGID: pid,
            thread: false, flags: namespaceFlags & Namespaces.supportedFlags)
        guard let namespaces = prepared.0 else { return prepared.1 }
        var namespaceTransferred = false
        defer { if !namespaceTransferred { Namespaces.releaseTask(namespaces) } }
        let root: UInt64
        if shared { root = parent.pointee.root }
        else {
            guard let copy = VirtualMemory.clone(root: parent.pointee.root) else { return -12 }
            root = copy
        }
        guard let signalState = parent.pointee.signals, let signals = Signals.clone(signalState) else {
            if !shared { VirtualMemory.destroy(root: root) }; return -12
        }
        guard let files = POSIXVFS.cloneContext(context) else {
            Signals.destroy(signals); if !shared { VirtualMemory.destroy(root: root) }; return -12
        }
        if namespaceFlags & 0x20000 != 0 {
            let result = Mounts.unshare(files)
            if result < 0 {
                POSIXVFS.destroyContext(files); Signals.destroy(signals)
                if !shared { VirtualMemory.destroy(root: root) }
                return result
            }
        }
        guard let group = createShared(tgid: pid, signals: signals) else {
            POSIXVFS.destroyContext(files); Signals.destroy(signals)
            if !shared { VirtualMemory.destroy(root: root) }; return -12
        }
        guard Cgroups.registerTask(tid: pid, tgid: pid, inheritingTID: parent.pointee.pid) else {
            POSIXVFS.destroyContext(files); Signals.destroy(signals); releaseShared(group)
            if !shared { VirtualMemory.destroy(root: root) }; return -11
        }
        guard let thread = Scheduler.spawnUser(pid: pid, root: root, entry: 0, stack: 0,
                copiedFrame: UnsafeRawPointer(bitPattern: UInt(parent.pointee.frame))!) else {
            Cgroups.unregisterTask(tid: pid)
            POSIXVFS.destroyContext(files); Signals.destroy(signals)
            releaseShared(group)
            if !shared { VirtualMemory.destroy(root: root) }; return -11
        }
        nextPID += 1
        var value = UserProcess()
        value.shared = group
        value.state = 1
        value.pid = pid
        value.namespaces = namespaces
        value.parent = cloneParent ? parent.pointee.parent : parent.pointee.tgid
        group.pointee.oomScoreAdjustment = parent.pointee.shared?.pointee.oomScoreAdjustment ?? 0
        group.pointee.parentTaskID = cloneParent ? (parent.pointee.shared?.pointee.parentTaskID ?? 0) : parent.pointee.pid
        value.credentials = parent.pointee.credentials
        value.group = parent.pointee.group
        value.session = parent.pointee.session
        value.terminalDetached = parent.pointee.terminalDetached
        value.signals = signals
        value.vforkParent = shared ? parent.pointee.pid : 0
        value.thread = thread
        value.root = root
        value.context = files
        value.frame = Scheduler.userContext(thread: thread)
        value.breakBase = parent.pointee.breakBase
        value.currentBreak = parent.pointee.currentBreak
        value.nextMapping = parent.pointee.nextMapping
        Namespaces.commitTask(namespaces)
        child.pointee = value
        namespaceTransferred = true
        if let source = parent.pointee.shared, let executable = source.pointee.executable {
            setExecutable(child, path: UnsafePointer(executable), length: source.pointee.executableLength)
        }
        if let file = parent.pointee.shared?.pointee.executableFile {
            POSIXVFS.retainExecutable(file)
            group.pointee.executableFile = file
        }
        updateResidentPeak(child)
        setResult(child, 0)
        if stack != 0 { UnsafeMutableRawPointer(bitPattern: UInt(value.frame))!.storeBytes(of: stack, toByteOffset: 280, as: UInt64.self) }
        if shared { block(parent, kind: .vfork, a: UInt64(pid)) }
        return Int64(Namespaces.visibleID(global: pid, in: parent.pointee.namespaces.activePID))
    }

    // Linux AArch64 clone(flags, stack, parent_tid, tls, child_tid). The
    // supported thread profile shares the VM, cwd/umask, files and dispositions.
    // CLONE_DETACHED is a historical no-op; ownership is decided by libc.
    static func cloneThread(_ parent: UnsafeMutablePointer<UserProcess>, flags: UInt64,
                            stack: UInt64, parentTID: UInt64, tls: UInt64, childTID: UInt64) -> Int64 {
        let required: UInt64 = 0x00010F00 // VM | FS | FILES | SIGHAND | THREAD.
        let supported = required | 0x00040000 | 0x00080000 | 0x00100000 | 0x00200000 | 0x00400000 | 0x01000000 | Namespaces.newUTS | Namespaces.newNetwork | Namespaces.newIPC
        if flags & required != required || flags & 255 != 0 { return -22 }
        if flags & Namespaces.newPID != 0 || parent.pointee.namespaces.childrenPID != parent.pointee.namespaces.activePID { return -22 }
        if flags & Namespaces.newIPC != 0 && flags & 0x00040000 != 0 { return -22 }
        if flags & ~supported != 0 { return -38 }
        guard stack != 0, stack & 15 == 0 else { return -22 }
        guard VirtualMemory.validate(root: parent.pointee.root, address: stack, length: 16, write: true) else { return -14 }
        if flags & 0x00100000 != 0 && !VirtualMemory.validate(root: parent.pointee.root, address: parentTID, length: 4, write: true) { return -14 }
        if flags & (0x00200000 | 0x01000000) != 0 && !VirtualMemory.validate(root: parent.pointee.root, address: childTID, length: 4, write: true) { return -14 }
        guard let child = emptySlot(), nextPID < Int32.max,
              let shared = parent.pointee.shared, let inherited = parent.pointee.signals else { return -11 }
        guard let signals = Signals.cloneThread(inherited) else { return -12 }
        let tid = nextPID
        if flags & (Namespaces.newUTS | Namespaces.newNetwork | Namespaces.newIPC) != 0 && !parent.pointee.credentials.has(LinuxCapability.systemAdmin) { Signals.destroy(signals); return -1 }
        let prepared = Namespaces.prepareTask(parent: parent.pointee.namespaces, globalTID: tid,
            globalTGID: parent.pointee.tgid, thread: true, flags: flags & Namespaces.supportedFlags)
        guard let namespaces = prepared.0 else { Signals.destroy(signals); return prepared.1 }
        var namespaceTransferred = false
        defer { if !namespaceTransferred { Namespaces.releaseTask(namespaces) } }
        guard Cgroups.registerTask(tid: tid, tgid: parent.pointee.tgid, inheritingTID: parent.pointee.pid) else {
            Signals.destroy(signals); return -11
        }
        guard let thread = Scheduler.spawnUser(pid: tid, root: parent.pointee.root, entry: 0, stack: 0,
                copiedFrame: UnsafeRawPointer(bitPattern: UInt(parent.pointee.frame))!) else {
            Cgroups.unregisterTask(tid: tid)
            Signals.destroy(signals)
            return -11
        }
        shared.pointee.references += 1
        var value = UserProcess()
        value.state = 1
        value.pid = tid
        value.namespaces = namespaces
        value.credentials = parent.pointee.credentials
        value.shared = shared
        value.context = parent.pointee.context
        if let context = value.context { POSIXVFS.retainContext(context) }
        value.signals = signals
        value.thread = thread
        value.frame = Scheduler.userContext(thread: thread)
        value.clearChildTID = flags & 0x00200000 != 0 ? childTID : 0
        Namespaces.commitTask(namespaces)
        child.pointee = value
        namespaceTransferred = true
        let frame = UnsafeMutableRawPointer(bitPattern: UInt(value.frame))!
        frame.storeBytes(of: stack, toByteOffset: 280, as: UInt64.self)
        setResult(child, 0)
        if flags & 0x00080000 != 0 { Scheduler.changeUserIdentity(thread: thread, tid: tid, tls: tls) }
        var storedTID = Namespaces.visibleID(global: tid, in: parent.pointee.namespaces.activePID)
        let written = withUnsafeBytes(of: &storedTID) { bytes in
            (flags & 0x00100000 == 0 || VirtualMemory.copyOut(root: parent.pointee.root, kernel: bytes.baseAddress!, user: parentTID, count: 4)) &&
            (flags & 0x01000000 == 0 || VirtualMemory.copyOut(root: parent.pointee.root, kernel: bytes.baseAddress!, user: childTID, count: 4))
        }
        if !written { panic("validated clone TID pointer changed") }
        nextPID += 1
        return Int64(storedTID)
    }

    private static func loadExecutable(context: UnsafeMutablePointer<VFSContext>, path: UnsafePointer<UInt8>,
                                       length: Int, arguments: ExecArguments, randomWords: (UInt64, UInt64), depth: Int = 0,
                                       dirfd: Int32 = -100, flags: UInt32 = 0) -> (LoadedImage?, Int64) {
        let (selected, selectionError) = POSIXVFS.openExecutable(context, dirfd: dirfd, path: path, length: length, flags: flags)
        guard let executable = selected else { return (nil, selectionError) }
        var transferred = false
        defer { if !transferred { POSIXVFS.releaseExecutable(executable) } }
        let (contents, contentError) = POSIXVFS.executableBytes(executable)
        guard let contents else { return (nil, contentError) }
        defer { contents.release() }
        let file = (contents.bytes, contents.count)
        if file.1 < 2 || file.0[0] != 35 || file.0[1] != 33 {
            let requested = ELFLoader.interpreter(bytes: file.0, count: file.1)
            if requested.error != 0 { return (nil, requested.error) }
            var interpreterFile: ExecutableFile? = nil
            var interpreterBytes: ExecutableFileBytes? = nil
            defer {
                interpreterBytes?.release()
                if let interpreterFile { POSIXVFS.releaseExecutable(interpreterFile) }
            }
            if let path = requested.path {
                let opened = POSIXVFS.openExecutable(context, dirfd: POSIXVFS.atCurrentDirectory,
                    path: path, length: requested.length)
                guard let selected = opened.0 else { return (nil, opened.1) }
                interpreterFile = selected
                let read = POSIXVFS.executableBytes(selected)
                guard let contents = read.0 else { return (nil, read.1) }
                interpreterBytes = contents
            }
            let (loaded, error) = ELFLoader.load(bytes: file.0, count: file.1, arguments: arguments,
                                               randomWords: randomWords, interpreter: interpreterBytes,
                                               credentials: POSIXVFS.executableCredentials(executable))
            guard var loaded else { return (nil, error) }
            loaded.executableFile = executable
            transferred = true
            return (loaded, 0)
        }
        // #! dispatch belongs to execve: honor the named interpreter instead of
        // depending on a shell's ENOEXEC fallback. Bound recursive interpreters.
        if depth == 4 { return (nil, -40) }
        let limit = file.1 < 256 ? file.1 : 256
        var end = 2
        while end < limit && file.0[end] != 10 && file.0[end] != 0 { end += 1 }
        if end == 256 { return (nil, -8) }
        while end > 2 && (file.0[end - 1] == 32 || file.0[end - 1] == 9) { end -= 1 }
        var start = 2
        while start < end && (file.0[start] == 32 || file.0[start] == 9) { start += 1 }
        if start == end { return (nil, -8) }
        var split = start
        while split < end && file.0[split] != 32 && file.0[split] != 9 { split += 1 }
        var option = split
        while option < end && (file.0[option] == 32 || file.0[option] == 9) { option += 1 }
        guard var rewritten = ExecArguments.create() else { return (nil, -12) }
        defer { rewritten.destroy() }
        guard rewritten.append(file.0.advanced(by: start), count: split - start) else { return (nil, -7) }
        // Linux passes everything after the interpreter as one optional argument.
        if option < end && !rewritten.append(file.0.advanced(by: option), count: end - option) { return (nil, -7) }
        if dirfd != -100 && (length == 0 || path[0] != 47) {
            // A script interpreter reopens its argument after exec. A CLOEXEC
            // directory/file descriptor would disappear before that reopen.
            if dirfd < 0 || dirfd >= Int32(POSIXVFS.maximumDescriptors) { return (nil, -9) }
            if context.pointee.descriptors[Int(dirfd)].flags & 1 != 0 { return (nil, -2) }
            let appended = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { storage -> Bool in
                let output = storage.baseAddress!, prefix: StaticString = "/proc/self/fd/"
                var count = prefix.utf8CodeUnitCount
                for i in 0..<count { output[i] = prefix.utf8Start[i] }
                var divisor: UInt32 = 1, remainder = UInt32(dirfd)
                while remainder / divisor >= 10 { divisor *= 10 }
                while divisor != 0 {
                    output[count] = UInt8(remainder / divisor) + 48; count += 1
                    remainder %= divisor; divisor /= 10
                }
                if length != 0 {
                    output[count] = 47; count += 1
                    for i in 0..<length { output[count + i] = path[i] }
                    count += length
                }
                return rewritten.append(UnsafePointer(output), count: count)
            }
            if !appended { return (nil, -7) }
        } else if !rewritten.append(path, count: length) { return (nil, -7) }
        if arguments.argc > 1 {
            for i in 1..<arguments.argc {
                if !rewritten.append(UnsafePointer(arguments.text(i)), count: arguments.length(i)) { return (nil, -7) }
            }
        }
        rewritten.envc = arguments.envc
        for i in 0..<arguments.envc {
            let index = ExecArguments.maximum + i
            for j in 0...arguments.length(index) { rewritten.text(index)[j] = arguments.text(index)[j] }
        }
        return loadExecutable(context: context, path: UnsafePointer(rewritten.text(0)),
            length: rewritten.length(0), arguments: rewritten, randomWords: randomWords, depth: depth + 1)
    }

    static func exec(_ process: UnsafeMutablePointer<UserProcess>, path: UnsafePointer<UInt8>, length: Int,
                     arguments: ExecArguments, dirfd: Int32 = -100, flags: UInt32 = 0) -> Int64 {
        guard let context = process.pointee.context else { return -3 }
        // Keep the old image intact while the entropy device refills. A short
        // device completion must not start libc with a missing AT_RANDOM.
        var randomWords: (UInt64, UInt64) = (0, 0)
        let randomResult = withUnsafeMutableBytes(of: &randomWords) { Entropy.execRandom(into: $0.baseAddress!) }
        if randomResult != 16 { return randomResult }
        let (image, error) = loadExecutable(context: context, path: path, length: length, arguments: arguments,
            randomWords: randomWords, dirfd: dirfd, flags: flags)
        guard let image else { return error }
        Signals.releaseClaims(process)
        POSIXTimers.remove(owner: process.pointee.tgid)
        // Commit only after the complete replacement ELF/stack is valid. A
        // successful exec from any task removes siblings and restores the TGID
        // as its surviving kernel TID; failed exec never disturbs other tasks.
        if let processes {
            for i in 0..<capacity {
                let sibling = processes.advanced(by: i)
                if sibling != process && sibling.pointee.state != 0 && sibling.pointee.shared == process.pointee.shared {
                    finishTaskResources(sibling)
                    releaseRecord(sibling)
                }
            }
        }
        let oldRoot = process.pointee.root
        VirtualMemory.activate(root: VirtualMemory.kernelRoot)
        process.pointee.root = image.root
        let oldCredentials = process.pointee.credentials
        process.pointee.credentials = image.credentials
        if oldCredentials.effectiveUID != image.credentials.effectiveUID
            || oldCredentials.effectiveGID != image.credentials.effectiveGID
            || oldCredentials.filesystemUID != image.credentials.filesystemUID
            || oldCredentials.filesystemGID != image.credentials.filesystemGID {
            process.pointee.parentDeathSignal = 0
        }
        process.pointee.breakBase = image.breakBase
        process.pointee.currentBreak = image.breakBase
        process.pointee.nextMapping = 0x110000000
        process.pointee.clearChildTID = 0
        process.pointee.execed = true
        if let previous = process.pointee.shared!.pointee.executableFile { POSIXVFS.releaseExecutable(previous) }
        process.pointee.shared!.pointee.executableFile = image.executableFile
        if length == 0 && arguments.argc != 0 {
            setExecutable(process, path: UnsafePointer(arguments.text(0)), length: arguments.length(0))
        } else { setExecutable(process, path: path, length: length) }
        updateResidentPeak(process)
        if !Cgroups.renameTask(oldTID: process.pointee.pid, newTID: process.pointee.tgid, newTGID: process.pointee.tgid) {
            panic("exec cgroup identity lost")
        }
        Namespaces.becomeGroupLeader(&process.pointee.namespaces)
        process.pointee.pid = process.pointee.tgid
        Scheduler.changeUserIdentity(thread: process.pointee.thread, tid: process.pointee.tgid)
        if let signals = process.pointee.signals { Signals.resetExec(signals) }
        let frame = UnsafeMutableRawPointer(bitPattern: UInt(process.pointee.frame))!
        for i in 0..<800 { frame.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self) }
        frame.storeBytes(of: image.entry, toByteOffset: 248, as: UInt64.self)
        frame.storeBytes(of: UInt64(0x340), toByteOffset: 256, as: UInt64.self)
        frame.storeBytes(of: image.stack, toByteOffset: 280, as: UInt64.self)
        Scheduler.changeUserRoot(thread: process.pointee.thread, root: image.root)
        POSIXVFS.closeOnExec(context, lockOwner: process.pointee.tgid)
        releaseAddressSpace(oldRoot)
        completeVfork(process)
        return 0
    }

    static func wait(_ parent: UnsafeMutablePointer<UserProcess>, wanted: Int32,
                     statusAddress: UInt64, options: UInt64, rusage: UInt64 = 0) -> Int64? {
        if rusage != 0 && !VirtualMemory.validate(root: parent.pointee.root, address: rusage, length: 144, write: true) { return -14 }
        if statusAddress != 0 && !VirtualMemory.validate(root: parent.pointee.root, address: statusAddress, length: 4, write: true) { return -14 }
        if options & ~UInt64(11) != 0 { return -22 } // WNOHANG | WUNTRACED | WCONTINUED.
        var wantedGlobal = wanted
        if wanted > 0 {
            guard let target = Namespaces.globalID(local: wanted, in: parent.pointee.namespaces.activePID) else { return -10 }
            wantedGlobal = target
        } else if wanted < -1 {
            let number = -Int64(wanted)
            guard number <= Int64(Int32.max), let target = Namespaces.globalID(local: Int32(number), in: parent.pointee.namespaces.activePID) else { return -10 }
            wantedGlobal = -target
        }
        guard let processes else { return -10 }
        var hasChild = false
        for i in 0..<capacity where processes[i].state != 0 && processes[i].parent == parent.pointee.tgid && representative(i) {
            if processes[i].state == 2 && processes[i].autoReap { continue }
            if wantedGlobal > 0 && processes[i].tgid != wantedGlobal { continue }
            if wanted == 0 && processes[i].group != parent.pointee.group { continue }
            if wantedGlobal < -1 && Int64(processes[i].group) != -Int64(wantedGlobal) { continue }
            hasChild = true
            let event = processes[i].waitEvent
            if processes[i].state == 2 || (options & 2 != 0 && event & 255 == 127) || (options & 8 != 0 && event == 65535) {
                if rusage != 0 {
                    writeUsage(processes.advanced(by: i), into: Syscalls.buffer(), includeChildren: true)
                    if !VirtualMemory.copyOut(root: parent.pointee.root, kernel: UnsafeRawPointer(Syscalls.buffer()), user: rusage, count: 144) { return -14 }
                }
                if statusAddress != 0 {
                    var status = processes[i].state == 2 ? processes[i].waitStatus : event
                    let okay = withUnsafeBytes(of: &status) {
                        VirtualMemory.copyOut(root: parent.pointee.root, kernel: $0.baseAddress!, user: statusAddress, count: 4)
                    }
                    if !okay { return -14 }
                }
                let result = Int64(visibleID(parent, global: processes[i].tgid))
                consumeChildEvent(parent, child: processes.advanced(by: i))
                return result
            }
        }
        if !hasChild { return -10 }
        return options & 1 != 0 ? 0 : nil
    }

    private static func consumeChildEvent(_ parent: UnsafeMutablePointer<UserProcess>,
                                          child: UnsafeMutablePointer<UserProcess>) {
        if child.pointee.state == 2 {
            if let from = child.pointee.shared, let into = parent.pointee.shared {
                into.pointee.childUserTicks &+= from.pointee.userTicks &+ from.pointee.childUserTicks
                into.pointee.childSystemTicks &+= from.pointee.systemTicks &+ from.pointee.childSystemTicks
                into.pointee.childMinorFaults &+= from.pointee.minorFaults &+ from.pointee.childMinorFaults
                into.pointee.childPeakResidentKB = max(into.pointee.childPeakResidentKB, max(from.pointee.peakResidentKB, from.pointee.childPeakResidentKB))
            }
            releaseRecord(child)
        } else { child.pointee.waitEvent = 0 }
    }

    // Linux/AArch64 waitid uses the 128-byte siginfo ABI, not wait4's encoded
    // integer status. A successful WNOWAIT observation must leave both the
    // event and child resource accounting available for a later waiter.
    static func waitId(_ parent: UnsafeMutablePointer<UserProcess>, type: Int32, id: Int32,
                       information: UInt64, options: UInt32, rusage: UInt64 = 0) -> Int64? {
        let allowed: UInt32 = 0xE100000F // NOHANG, STOPPED, EXITED, CONTINUED, NOWAIT, Linux child filters.
        if options & ~allowed != 0 || options & 14 == 0 { return -22 }
        if type < 0 || type > 2 { return -22 } // P_PIDFD is not implemented; never advertise it with EBADF.
        if (type == 1 && id <= 0) || (type == 2 && id < 0) { return -22 }
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        var target: Int32 = 0
        if type == 1 || (type == 2 && id != 0) {
            guard let global = Namespaces.globalID(local: id, in: parent.pointee.namespaces.activePID) else { return -10 }
            target = global
        } else if type == 2 { target = parent.pointee.group }
        guard let processes else { return -10 }
        var hasChild = false
        for i in 0..<capacity where processes[i].state != 0 && processes[i].parent == parent.pointee.tgid && representative(i) {
            let child = processes.advanced(by: i)
            if child.pointee.state == 2 && child.pointee.autoReap { continue }
            if type == 1 && child.pointee.tgid != target { continue }
            if type == 2 && child.pointee.group != target { continue }
            if options & 0x20000000 != 0 && child.pointee.shared?.pointee.parentTaskID != parent.pointee.pid { continue }
            // Every supported non-thread clone reports SIGCHLD. __WCLONE
            // alone therefore matches none; __WALL includes these children.
            if options & 0x80000000 != 0 && options & 0x40000000 == 0 { continue }
            let zombie = child.pointee.state == 2
            if zombie && options & 4 == 0 { continue }
            hasChild = true
            let event = child.pointee.waitEvent
            let stopped = !zombie && options & 2 != 0 && event & 255 == 127
            let continued = !zombie && options & 8 != 0 && event == 65535
            if !zombie && !stopped && !continued { continue }
            if information != 0 && !VirtualMemory.validate(root: parent.pointee.root, address: information, length: 128, write: true) { return -14 }
            if rusage != 0 && !VirtualMemory.validate(root: parent.pointee.root, address: rusage, length: 144, write: true) { return -14 }
            if rusage != 0 {
                writeUsage(child, into: Syscalls.buffer(), includeChildren: true)
                if !VirtualMemory.copyOut(root: parent.pointee.root, kernel: UnsafeRawPointer(Syscalls.buffer()), user: rusage, count: 144) { return -14 }
            }
            if information != 0 {
                let output = Syscalls.buffer()
                output.initializeMemory(as: UInt8.self, repeating: 0, count: 128)
                let status = zombie ? child.pointee.waitStatus : event
                let cause: Int32 = zombie ? (status & 127 == 0 ? 1 : (status & 128 == 0 ? 2 : 3)) : (stopped ? 5 : 6)
                let value: Int32 = zombie ? (status & 127 == 0 ? (status >> 8) & 255 : status & 127) : (stopped ? (status >> 8) & 255 : 18)
                output.storeBytes(of: Int32(17), toByteOffset: 0, as: Int32.self)
                output.storeBytes(of: cause, toByteOffset: 8, as: Int32.self)
                output.storeBytes(of: visibleID(parent, global: child.pointee.tgid), toByteOffset: 16, as: Int32.self)
                output.storeBytes(of: child.pointee.credentials.realUID, toByteOffset: 20, as: UInt32.self)
                output.storeBytes(of: value, toByteOffset: 24, as: Int32.self)
                if !VirtualMemory.copyOut(root: parent.pointee.root, kernel: UnsafeRawPointer(output), user: information, count: 128) { return -14 }
            }
            if options & 0x01000000 == 0 { consumeChildEvent(parent, child: child) }
            return 0
        }
        if !hasChild { return -10 }
        if options & 1 == 0 { return nil }
        if information != 0 {
            Syscalls.buffer().initializeMemory(as: UInt8.self, repeating: 0, count: 128)
            if !VirtualMemory.copyOut(root: parent.pointee.root, kernel: UnsafeRawPointer(Syscalls.buffer()), user: information, count: 128) { return -14 }
        }
        // With no available event Linux does not overwrite the optional rusage.
        return 0
    }

    static func sendSignal(pid: Int32, signal: Int32) -> Int64 {
        guard signal >= 0, signal <= 64 else { return -22 }
        let namespace = currentPIDNamespace()
        if pid == 0 {
            guard let caller = currentProcess() else { return -3 }
            return signalGroup(pgid: caller.pointee.group, signal: signal, checkCredentials: true)
        }
        if pid < -1 {
            let group = -Int64(pid)
            if group > Int64(Int32.max) { return -3 }
            guard let global = Namespaces.globalID(local: Int32(group), in: namespace) else { return -3 }
            return signalGroup(pgid: global, signal: signal, checkCredentials: true)
        }
        if pid == -1 {
            guard let processes else { return -3 }
            var result: Int64 = -3
            let caller = currentProcess()?.pointee.tgid ?? 0
            for i in 0..<capacity where processes[i].state != 0 && processes[i].tgid != caller && processes[i].tgid != 1 && representative(i) {
                if Namespaces.visibleID(global: processes[i].tgid, in: namespace) <= 1 { continue }
                let status = signalOne(processes.advanced(by: i), signal: signal)
                if status == 0 { result = 0 }
                else if result == -3 { result = status }
            }
            return result
        }
        guard let global = Namespaces.globalID(local: pid, in: namespace), let process = lookupProcess(global) else { return -3 }
        return signalOne(process, signal: signal)
    }

    static func threadSignal(tgid: Int32?, tid: Int32, signal: Int32) -> Int64 {
        guard signal >= 0, signal <= 64 else { return -22 }
        guard tid > 0, tgid == nil || tgid! > 0 else { return -22 }
        let namespace = currentPIDNamespace()
        guard let globalTID = Namespaces.globalID(local: tid, in: namespace), let task = lookup(globalTID), task.pointee.state != 2,
              tgid == nil || task.pointee.tgid == Namespaces.globalID(local: tgid!, in: namespace) else { return -3 }
        if let caller = currentProcess(), !signalPermission(caller, target: task, signal: signal) { return -1 }
        if signal == 0 { return 0 }
        if !namespaceSignalAllowed(task, signal: signal) { return 0 }
        return Signals.queue(task, signal: signal, sender: currentProcess()?.pointee.tgid ?? 0, code: -6)
    }

    static func signalPermission(_ caller: UnsafeMutablePointer<UserProcess>, target: UnsafeMutablePointer<UserProcess>,
                                  signal: Int32) -> Bool {
        Credentials.maySignal(caller: caller.pointee.credentials, target: target.pointee.credentials)
            || (signal == 18 && caller.pointee.session == target.pointee.session)
    }

    private static func signalOne(_ process: UnsafeMutablePointer<UserProcess>, signal: Int32,
                                   checkCredentials: Bool = true) -> Int64 {
        if checkCredentials, let caller = currentProcess(), !signalPermission(caller, target: process, signal: signal) { return -1 }
        if signal == 0 || process.pointee.state == 2 { return 0 }
        if !namespaceSignalAllowed(process, signal: signal) { return 0 }
        return Signals.queueProcess(process, signal: signal, sender: currentProcess()?.pointee.tgid ?? 0)
    }

    private static func namespaceSignalAllowed(_ target: UnsafeMutablePointer<UserProcess>, signal: Int32) -> Bool {
        let namespace = target.pointee.namespaces.activePID
        if namespace == 0 || Namespaces.initProcess(in: namespace) != target.pointee.tgid { return true }
        if let signals = target.pointee.signals, signals.pointee.actions[Int(signal - 1)].handler > 1 { return true }
        guard signal == 9 || signal == 19, let sender = currentProcess() else { return false }
        let source = sender.pointee.namespaces.activePID
        return source != namespace && Namespaces.isDescendant(namespace, of: source)
    }

    // SIGCONT resumes the whole thread group even when blocked or ignored.
    // Stop/continue generation cancels opposite pending signals on every task.
    static func signalGenerated(_ process: UnsafeMutablePointer<UserProcess>, signal: Int32) {
        let tgid = process.pointee.tgid
        if signal == 18 {
            for stop: Int32 in 19...22 { discardPending(tgid: tgid, signal: stop) }
        } else if signal >= 19 && signal <= 22 { discardPending(tgid: tgid, signal: 18) }
        if signal != 18 && signal != 9 { return }
        guard let processes else { return }
        var resumed = false
        for i in 0..<capacity where processes[i].state == 3 && processes[i].tgid == tgid {
            processes[i].state = 1
            Scheduler.resumeUser(thread: processes[i].thread, blocked: processes[i].pending != .none)
            resumed = true
        }
        if resumed && signal == 18 {
            process.pointee.waitEvent = 65535
            notifyParent(process, code: 6, status: 18)
        }
    }

    static func signalGroup(pgid: Int32, signal: Int32, checkCredentials: Bool = false) -> Int64 {
        guard signal >= 0, signal <= 64, pgid > 0, let processes else { return -22 }
        var result: Int64 = -3
        for i in 0..<capacity where processes[i].state != 0 && processes[i].group == pgid && representative(i) {
            let status = signalOne(processes.advanced(by: i), signal: signal, checkCredentials: checkCredentials)
            if status == 0 { result = 0 }
            else if result == -3 { result = status }
        }
        return result
    }

    static func stop(_ process: UnsafeMutablePointer<UserProcess>, signal: Int32) {
        if process.pointee.state != 1 { return }
        guard let processes else { return }
        let tgid = process.pointee.tgid
        for i in 0..<capacity where processes[i].state == 1 && processes[i].tgid == tgid {
            processes[i].state = 3
            Scheduler.stopUser(thread: processes[i].thread)
        }
        process.pointee.waitEvent = (signal << 8) | 127
        notifyParent(process, code: 5, status: signal)
    }

    static func groupExists(_ group: Int32, session: Int32) -> Bool {
        guard let processes else { return false }
        for i in 0..<capacity where processes[i].state != 0 && processes[i].group == group && processes[i].session == session { return true }
        return false
    }

    static func setGroup(_ caller: UnsafeMutablePointer<UserProcess>, pid: Int32, group: Int32) -> Int64 {
        if group < 0 { return -22 }
        guard let target = pid == 0 ? caller : lookupVisibleProcess(caller, pid: pid), target.pointee.state != 2 else { return -3 }
        if target.pointee.tgid != caller.pointee.tgid {
            if target.pointee.parent != caller.pointee.tgid { return -3 }
            if target.pointee.execed { return -13 }
        }
        guard let desired = group == 0 ? target.pointee.tgid : Namespaces.globalID(local: group, in: caller.pointee.namespaces.activePID) else { return -1 }
        if target.pointee.session != caller.pointee.session || target.pointee.tgid == target.pointee.session { return -1 }
        if desired != target.pointee.tgid && !groupExists(desired, session: caller.pointee.session) { return -1 }
        target.pointee.group = desired
        return 0
    }

    static func newSession(_ caller: UnsafeMutablePointer<UserProcess>) -> Int64 {
        if let processes {
            for i in 0..<capacity where processes[i].state != 0 && processes[i].group == caller.pointee.tgid { return -1 }
        }
        caller.pointee.group = caller.pointee.tgid
        caller.pointee.session = caller.pointee.tgid
        caller.pointee.terminalDetached = true
        return Int64(visibleID(caller, global: caller.pointee.tgid))
    }

    static func futexWake(key: UInt64, maximum: UInt64, privateRoot: UInt64 = 0, mask: UInt64 = 0xFFFFFFFF) -> Int64 {
        guard let processes else { return 0 }
        var woke: Int64 = 0
        for i in 0..<capacity where (processes[i].state == 1 || processes[i].state == 3) && processes[i].pending == .futex {
            if UInt64(woke) >= maximum { break }
            let process = processes.advanced(by: i)
            if process.pointee.argument0 != key || process.pointee.argument1 & mask == 0 || process.pointee.argument2 != privateRoot { continue }
            process.pointee.pending = .none
            setResult(process, 0)
            Scheduler.wakeUser(thread: process.pointee.thread)
            woke += 1
        }
        return woke
    }

    static func futexRequeue(key: UInt64, target: UInt64, maximumWake: UInt64, maximumMove: UInt64, privateRoot: UInt64 = 0) -> Int64 {
        let woke = futexWake(key: key, maximum: maximumWake, privateRoot: privateRoot)
        guard let processes else { return woke }
        var moved: UInt64 = 0
        for i in 0..<capacity where (processes[i].state == 1 || processes[i].state == 3) && processes[i].pending == .futex && processes[i].argument0 == key && processes[i].argument2 == privateRoot {
            if moved == maximumMove { break }
            // The sleeping syscall and its absolute timeout remain intact.
            // A later unlock now wakes this waiter through the destination key.
            processes[i].argument0 = target
            moved += 1
        }
        return woke + Int64(moved)
    }

    private static func pendingRecordLock(_ task: UnsafeMutablePointer<UserProcess>) -> RecordLock? {
        guard let context = task.pointee.context,
              let open = POSIXVFS.openIndex(context, fd: Int32(truncatingIfNeeded: task.pointee.argument0)),
              let descriptions = POSIXVFS.descriptions, descriptions[open].generation == task.pointee.argument1 else { return nil }
        return RecordLock(node: Int(descriptions[open].node), owner: task.pointee.tgid,
            type: Int16(task.pointee.argument4), range: RecordLockRange(first: Int64(task.pointee.argument2), last: Int64(task.pointee.argument3)))
    }

    static func recordLockWouldDeadlock(_ request: RecordLock) -> Bool {
        guard let processes else { return false }
        return withUnsafeTemporaryAllocation(of: Int32.self, capacity: processCapacity) { owners in
            var count = 1
            var index = 0
            owners[0] = request.owner
            func reachesRequester(_ wait: RecordLock) -> Bool {
                RecordLocks.conflict(wait) { lock in
                    if lock.owner == request.owner { return true }
                    if !owners.prefix(count).contains(lock.owner) {
                        owners[count] = lock.owner
                        count += 1
                    }
                    return false
                } != nil
            }
            if reachesRequester(request) { return true }
            index += 1
            while index < count {
                let owner = owners[index]
                for i in 0..<capacity where processes[i].pending == .recordLock && processes[i].tgid == owner {
                    if let wait = pendingRecordLock(processes.advanced(by: i)), reachesRequester(wait) { return true }
                }
                index += 1
            }
            return false
        }
    }

    // Called once per scheduling entry, always on the dedicated IRQ stack.
    static func poll() {
        guard let processes else { return }
        POSIXTimers.service()
        Syscalls.deliverQueueNotifications()
        for i in 0..<capacity {
            let process = processes.advanced(by: i)
            if process.pointee.state == 2 && process.pointee.autoReap { releaseRecord(process); continue }
            if process.pointee.state != 1 || process.pointee.pending == .none { continue }
            let previousService = servicingProcess
            servicingProcess = process
            defer { servicingProcess = previousService }
            if Signals.interruptBlocked(process) { continue }
            let kind = process.pointee.pending
            var result: Int64? = nil
            switch kind {
            case .exec:
                let value = Syscalls.execImage(process, number: process.pointee.argument0,
                    a: process.pointee.argument1, b: process.pointee.argument2,
                    c: process.pointee.argument3, d: process.pointee.argument4,
                    e: process.pointee.argument5)
                if value != -11 { result = value }
            case .mqSend, .mqReceive:
                let value = Syscalls.resumeMessageQueue(process)
                if value != -11 { Syscalls.releaseMessageQueueWait(process); result = value }
            case .open:
                if let files = process.pointee.context {
                    let value = POSIXVFS.resumeOpen(files, wait: VFSOpenWait(
                        open: Int32(truncatingIfNeeded: process.pointee.argument0), generation: process.pointee.argument1,
                        descriptorFlags: UInt32(truncatingIfNeeded: process.pointee.argument2)))
                    if value != -11 { result = value }
                } else { cancelPendingResources(process); result = -9 }
            case .read, .write, .readVector, .writeVector:
                let fd = Int32(truncatingIfNeeded: process.pointee.argument0)
                let writing = kind == .write || kind == .writeVector
                let value: Int64
                if kind == .readVector || kind == .writeVector {
                    value = Syscalls.vectorIO(process, write: writing, fd: fd,
                        vector: process.pointee.argument1, count: process.pointee.argument2)
                } else {
                    value = Syscalls.io(process, write: writing, fd: fd,
                        address: process.pointee.argument1, count: process.pointee.argument2)
                }
                if value == -32 && writing {
                    _ = Signals.queue(process, signal: 13)
                    result = value
                } else if value != -11 || (process.pointee.context != nil && POSIXVFS.isNonBlocking(process.pointee.context!, fd: fd)) {
                    result = value
                } else if process.pointee.deadline != 0 && process.pointee.deadline != UInt64.max && Clock.milliseconds() >= process.pointee.deadline {
                    result = -11
                }
            case .wait:
                result = wait(process, wanted: Int32(truncatingIfNeeded: process.pointee.argument0),
                              statusAddress: process.pointee.argument1, options: process.pointee.argument2, rusage: process.pointee.argument3)
            case .waitId:
                result = waitId(process, type: Int32(truncatingIfNeeded: process.pointee.argument0),
                    id: Int32(truncatingIfNeeded: process.pointee.argument1), information: process.pointee.argument2,
                    options: UInt32(truncatingIfNeeded: process.pointee.argument3), rusage: process.pointee.argument4)
            case .ioctl:
                let value = Syscalls.ioctl(process, fd: Int32(truncatingIfNeeded: process.pointee.argument0),
                    request: process.pointee.argument1, argument: process.pointee.argument2)
                if value != -11 { result = value }
            case .recordLock:
                let value = pendingRecordLock(process).map { RecordLocks.apply($0) } ?? -9
                if value != -11 { result = value }
            case .flock:
                if let files = process.pointee.context {
                    let value = POSIXVFS.flock(files, fd: Int32(truncatingIfNeeded: process.pointee.argument0),
                        operation: UInt32(truncatingIfNeeded: process.pointee.argument1))
                    if value != -11 { result = value }
                } else { result = -9 }
            case .sleep:
                if Clock.milliseconds() >= process.pointee.deadline { result = 0 }
            case .poll:
                let ready = Syscalls.pollDescriptors(process, address: process.pointee.argument0, count: process.pointee.argument1)
                // UInt64.max denotes an infinite wait, as it does for epoll
                // and futex. Do not read the emulated counter on every global
                // poll pass for a wait which cannot expire.
                if ready != 0 || (process.pointee.deadline != UInt64.max && Clock.milliseconds() >= process.pointee.deadline) { result = ready }
            case .futex:
                if process.pointee.deadline != UInt64.max && Clock.milliseconds() >= process.pointee.deadline { result = -110 }
            case .socket:
                let value = Syscalls.resumeSocket(process)
                if value != -11 { result = value }
                else if process.pointee.deadline != UInt64.max && process.pointee.deadline != 0 && Clock.milliseconds() >= process.pointee.deadline { result = -11 }
            case .pselect, .epoll:
                let value = kind == .pselect ? Syscalls.resumePselect(process) : Syscalls.resumeEpoll(process)
                if value != -11 { result = value }
                else if process.pointee.deadline != UInt64.max && Clock.milliseconds() >= process.pointee.deadline { result = 0 }
            case .signalSuspend, .vfork: break
            case .none: break
            }
            if let result {
                if kind == .poll || kind == .pselect || kind == .epoll { Signals.endWaitMask(process) }
                process.pointee.pending = .none
                setResult(process, result)
                Scheduler.wakeUser(thread: process.pointee.thread)
            }
        }
    }

    static func run(command: UnsafePointer<UInt8>, count: Int, interactive: Bool = false, asInit: Bool = false) -> Int32 {
        guard var arguments = ExecArguments.create() else { return -12 }
        defer { arguments.destroy() }
        var offset = 0
        while offset < count {
            while offset < count && command[offset] == 32 { offset += 1 }
            if offset == count { break }
            let start = offset
            while offset < count && command[offset] != 32 { offset += 1 }
            if !arguments.append(command.advanced(by: start), count: offset - start) { return -7 }
        }
        if arguments.argc == 0 { return -22 }
        _ = arguments.environment("PATH=/bin:/sbin:/usr/bin:/usr/sbin")
        _ = arguments.environment("HOME=/root")
        _ = arguments.environment("USER=root")
        _ = arguments.environment("LOGNAME=root")
        _ = arguments.environment("SHELL=/bin/sh")
        if interactive {
            _ = arguments.environment("TERM=vt100")
            _ = arguments.environment("PS1=/ # ")
        }
        // Kernel-launched init/rescue commands can sleep on their own stack;
        // no task slot, descriptor context or partial image is held meanwhile.
        var randomWords: (UInt64, UInt64) = (0, 0)
        while true {
            let saved = arch_irq_save()
            let result = withUnsafeMutableBytes(of: &randomWords) { Entropy.execRandom(into: $0.baseAddress!) }
            arch_irq_restore(saved)
            if result == 16 { break }
            if result != -11 { return Int32(result) }
            Thread.sleep(milliseconds: 1)
        }
        let irq = arch_irq_save()
        guard !asInit || initPID == 0, processCount < processCapacity,
              let process = emptySlot(), nextPID < Int32.max, let files = POSIXVFS.createContext() else {
            arch_irq_restore(irq); return -11
        }
        let executable = UnsafePointer(arguments.text(0))
        let pathLength = arguments.length(0)
        let (image, error) = loadExecutable(context: files, path: executable, length: pathLength,
            arguments: arguments, randomWords: randomWords)
        guard let image else { POSIXVFS.destroyContext(files); arch_irq_restore(irq); return Int32(error) }
        var transferredImage = false
        defer { if !transferredImage, let file = image.executableFile { POSIXVFS.releaseExecutable(file) } }
        guard let signals = Signals.create() else {
            POSIXVFS.destroyContext(files); VirtualMemory.destroy(root: image.root); arch_irq_restore(irq); return -12
        }
        let pid = nextPID
        guard let shared = createShared(tgid: pid, signals: signals) else {
            POSIXVFS.destroyContext(files); Signals.destroy(signals); VirtualMemory.destroy(root: image.root); arch_irq_restore(irq); return -12
        }
        let prepared = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: pid, globalTGID: pid, thread: false)
        guard let namespaces = prepared.0 else {
            releaseShared(shared); POSIXVFS.destroyContext(files); Signals.destroy(signals)
            VirtualMemory.destroy(root: image.root); arch_irq_restore(irq); return Int32(prepared.1)
        }
        guard Cgroups.registerTask(tid: pid, tgid: pid, inheritingTID: 0) else {
            Namespaces.releaseTask(namespaces)
            releaseShared(shared); POSIXVFS.destroyContext(files); Signals.destroy(signals); VirtualMemory.destroy(root: image.root); arch_irq_restore(irq); return -11
        }
        guard let thread = Scheduler.spawnUser(pid: pid, root: image.root, entry: image.entry, stack: image.stack) else {
            Namespaces.releaseTask(namespaces)
            Cgroups.unregisterTask(tid: pid)
            releaseShared(shared); POSIXVFS.destroyContext(files); Signals.destroy(signals); VirtualMemory.destroy(root: image.root); arch_irq_restore(irq); return -11
        }
        nextPID += 1
        var value = UserProcess()
        value.shared = shared
        value.state = 1; value.pid = pid; value.thread = thread; value.root = image.root
        value.credentials = image.credentials
        value.namespaces = namespaces
        value.group = pid; value.session = pid; value.signals = signals
        value.context = files; value.frame = Scheduler.userContext(thread: thread)
        value.breakBase = image.breakBase; value.currentBreak = image.breakBase
        value.terminalDetached = asInit
        shared.pointee.executableFile = image.executableFile
        transferredImage = true
        Namespaces.commitTask(namespaces)
        process.pointee = value
        setExecutable(process, path: executable, length: pathLength)
        updateResidentPeak(process)
        if asInit { initPID = pid }
        if interactive {
            if !asInit { TTY.attach(session: pid, foregroundGroup: pid) }
            TTY.setEnabled(true)
        }
        arch_irq_restore(irq)
        while true {
            let saved = arch_irq_save()
            guard let process = lookupProcess(pid) else { panic("kernel parent lost its child") }
            if process.pointee.state == 2 {
                let status = process.pointee.waitStatus
                releaseRecord(process)
                if asInit { initPID = 0 }
                if interactive { TTY.setEnabled(false); TTY.detach() }
                Console.write("process "); Console.decimal(UInt64(pid))
                if status & 127 == 0 {
                    Console.write(" exited status="); Console.decimal(UInt64((status >> 8) & 255))
                } else { Console.write(" terminated signal="); Console.decimal(UInt64(status & 127)) }
                Console.put(10)
                arch_irq_restore(saved)
                return status
            }
            arch_irq_restore(saved)
            Thread.sleep(milliseconds: 1)
        }
    }

    static func report() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        Console.line("PID PPID STATE ROOT")
        guard let processes else { return }
        for i in 0..<capacity where processes[i].state != 0 {
            Console.decimal(UInt64(processes[i].pid)); Console.put(32)
            Console.decimal(UInt64(processes[i].parent)); Console.put(32)
            Console.write(processes[i].state == 2 ? "zombie " : processes[i].state == 3 ? "stopped " : "live ")
            Console.hex(processes[i].root); Console.put(10)
        }
    }
}

@_cdecl("kernel_user_fault")
public func kernelUserFault(_ frame: UInt64, _ esr: UInt64, _ far: UInt64) -> UInt64 {
    Scheduler.enterKernel()
    guard let process = ProcessManager.currentProcess() else { panic("EL0 fault without process") }
    process.pointee.frame = frame
    let exception = (esr >> 26) & 63
    let abort = exception == 0x20 || exception == 0x24
    let access = exception == 0x20 ? 4 : (esr & (1 << 6) != 0 ? 2 : 1)
    let pressure = MemoryPressure.generation
    if abort && VirtualMemory.handleDemandFault(root: process.pointee.root, address: far, access: access) {
        if let shared = process.pointee.shared { shared.pointee.minorFaults &+= 1 }
        if let resumed = Scheduler.tryResumeCurrentUser(process, frame: frame) { return resumed }
        return Scheduler.schedule(frame: frame, reason: 1)
    }
    if MemoryPressure.generation != pressure && ProcessManager.reclaimAfterMemoryPressure() {
        return Scheduler.schedule(frame: frame, reason: 1)
    }
    Console.write("USER FAULT pid="); Console.decimal(UInt64(process.pointee.pid))
    Console.write(" ESR="); Console.hex(esr); Console.write(" FAR="); Console.hex(far)
    let saved = UnsafePointer<UInt64>(bitPattern: UInt(frame))!
    // The architecture frame stores ELR at byte 248 and SP_EL0 at byte 280.
    Console.write(" PC="); Console.hex(saved[31]); Console.write(" SP="); Console.hex(saved[35])
    Console.write(" LR="); Console.hex(saved[30]); Console.write(" TLS="); Console.hex(arch_read_tpidr_el0())
    for index in 0..<5 {
        Console.write(" x"); Console.decimal(UInt64(index)); Console.put(61); Console.hex(saved[index])
    }
    Console.put(10)
    let bus = abort && VirtualMemory.fileFault(root: process.pointee.root, address: far, access: access)
    let signal: Int32 = bus ? 7 : (abort ? 11 : 4)
    let faultStatus = esr & 63
    let denied = abort && VirtualMemory.permissionFault(root: process.pointee.root, address: far, access: access)
    let code: Int32 = bus || denied || (signal == 11 && faultStatus >= 0x0C && faultStatus <= 0x0F) ? 2 : 1
    let address = abort ? far : UnsafePointer<UInt64>(bitPattern: UInt(frame))![31]
    if !Signals.queueFault(process, signal: signal, faultAddress: address, code: code) { ProcessManager.finish(process, status: signal) }
    return Scheduler.schedule(frame: frame, reason: 1)
}
