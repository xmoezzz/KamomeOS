private func futexEncoding(_ operation: UInt32, _ operand: Int32, _ comparison: UInt32, _ argument: Int32) -> UInt32 {
    (operation << 28) | (comparison << 24)
        | ((UInt32(bitPattern: operand) & 4095) << 12) | (UInt32(bitPattern: argument) & 4095)
}

func runFutexChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let root = VirtualMemory.create()!, address = VirtualMemory.userBase + 0xe000000
    expect(VirtualMemory.map(root: root, address: address, length: 8192, protection: 3), "futex native writable words")
    let destination = address + 4096
    func store(_ value: UInt32) {
        var value = value
        expect(withUnsafePointer(to: &value) {
            VirtualMemory.copyOut(root: root, kernel: UnsafeRawPointer($0), user: destination, count: 4)
        }, "initialize actual checked futex word")
    }
    func word() -> UInt32 {
        var value: UInt32 = 0
        expect(withUnsafeMutablePointer(to: &value) {
            VirtualMemory.copyIn(root: root, user: destination, kernel: UnsafeMutableRawPointer($0), count: 4)
        }, "read actual futex memory")
        return value
    }
    var calls: [(UInt64, UInt64, UInt64)] = []
    func perform(_ encoded: UInt32, first: UInt64? = nil, second: UInt64? = nil,
                 flags: UInt32 = 0x85, wake1: UInt32 = 1, wake2: UInt32 = 2) -> Int64 {
        calls.removeAll()
        return Futexes.wakeOperation(root: root, address: first ?? address, destination: second ?? destination,
            flags: flags, wakeFirst: wake1, wakeSecond: wake2, encoded: encoded) {
                calls.append(($0, $1, $2)); return 0
            }
    }
    // Expected values are literal ABI vectors, not a second decoder.
    let arithmetic: [(UInt32, UInt32, Int32, UInt32)] = [
        (0, 123, -1, 0xffffffff), (0, 123, -2048, 0xfffff800), (0, 123, 2047, 2047),
        (1, 1, -2, 0xffffffff), (1, 0x7fffffff, 1, 0x80000000), (1, 0xffffffff, 1, 0),
        (2, 1, -2048, 0xfffff801), (3, 0x12345678, -1, 0), (4, 0x12345678, -1, 0xedcba987),
        (8, 0, 0, 1), (8, 0, 31, 0x80000000), (8, 0, 32, 1),
        (8, 0, -1, 0x80000000), (8, 0, -2048, 1), (8, 0, 2047, 0x80000000),
        (10, 1, 31, 0x80000001),
    ]
    for (operation, old, operand, expected) in arithmetic {
        store(old)
        expect(perform(futexEncoding(operation, operand, 0, 0)) == 0 && word() == expected,
            "all wake-op arithmetic, signed 12-bit operands, wrapping ADD and legacy masked shifts")
        expect(calls.first?.0 == address && calls.first?.2 == root,
            "private wake-op uses virtual address and address-space key")
    }
    // UAPI order: EQ, NE, LT, LE, GT, GE. Test both outcomes, including equal
    // values and signed extremes which differ from unsigned comparison.
    let comparisons: [(UInt32, UInt32, Int32, Bool)] = [
        (0, 0xffffffff, -1, true), (0, 0xffffffff, 0, false),
        (1, 0xffffffff, -1, false), (1, 0xffffffff, 0, true),
        (2, 0x80000000, -2048, true), (2, 0x7fffffff, 2047, false),
        (3, 0xfffff800, -2048, true), (3, 1, 0, false),
        (4, 0x7fffffff, -1, true), (4, 0, 0, false),
        (5, 0xfffff800, -2048, true), (5, 0x80000000, -2048, false),
    ]
    for (comparison, old, argument, condition) in comparisons {
        store(old)
        expect(perform(futexEncoding(1, 1, comparison, argument)) == 0 && word() == old &+ 1,
            "wake-op mutates word before comparing saved old value")
        expect(calls.count == (condition ? 2 : 1), "all six signed comparison opcodes select the actual second queue")
    }
    store(1)
    expect(perform(0x21000000, wake1: 1, wake2: 0x7fffffff) == 0
        && calls.count == 2 && calls[0].1 == 1 && calls[1].1 == 0x7fffffff && word() == 1,
        "exact Qt OR0/NE0 operation preserves word and forwards both wake limits")
    expect(perform(0x21000000, wake1: 0, wake2: 0xffffffff) == 0
        && calls.count == 2 && calls[0].1 == 1 && calls[1].1 == 1,
        "legacy zero and negative signed limits each attempt one actual wake")
    for operation: UInt32 in 5...7 {
        store(11)
        expect(perform(futexEncoding(operation, 1, 0, 11)) == -38 && word() == 11 && calls.isEmpty,
            "unsupported arithmetic operation returns ENOSYS without store or wake")
    }
    for comparison: UInt32 in 6...15 {
        store(11)
        expect(perform(futexEncoding(1, 1, comparison, 11)) == -38 && word() == 12 && calls.isEmpty,
            "unsupported comparison returns ENOSYS after store but before either wake")
    }
    store(5)
    expect(perform(0x21000000, first: UInt64.max, second: UInt64.max, flags: 0x185) == -38
        && calls.isEmpty && word() == 5, "unsupported realtime flag takes precedence over pointer faults")
    expect(perform(0x21000000, first: address + 1) == -22 && calls.isEmpty && word() == 5,
        "first unaligned futex rejects without mutation")
    expect(perform(0x21000000, second: destination + 1) == -22 && calls.isEmpty && word() == 5,
        "second unaligned futex rejects without mutation")
    expect(perform(0x21000000, second: UInt64.max - 3) == -14 && calls.isEmpty && word() == 5,
        "overflowing or kernel-space write address cannot expose a privileged alias")
    let unallocated = address + 0x100000
    let beforeUnmapped = VirtualMemory.usedPages()
    expect(perform(0x21000000, first: unallocated) == 0 && calls.count == 2
        && calls[0].0 == unallocated && VirtualMemory.usedPages() == beforeUnmapped,
        "private first key requires no VMA, translation or physical allocation")
    expect(perform(0x21000000, first: unallocated, flags: 5) == -14 && calls.isEmpty && word() == 5,
        "shared first key requires a real readable physical alias")
    expect(perform(0x21000000, second: unallocated) == -14 && calls.isEmpty && word() == 5,
        "missing destination never wakes the valid first queue")
    for protection in [1, 5, 0] {
        expect(VirtualMemory.protect(root: root, address: destination, length: 4096, protection: protection),
            "futex target protection transition")
        expect(perform(0x21000000) == -14 && calls.isEmpty,
            "OR0 still requires WRITE on read-only, executable and PROT_NONE words")
        expect(VirtualMemory.protect(root: root, address: destination, length: 4096, protection: 3) && word() == 5,
            "rejected write operation preserves its original bytes")
    }
    expect(VirtualMemory.protect(root: root, address: address, length: 4096, protection: 0)
        && perform(0x21000000) == 0 && calls.count == 2,
        "private first key remains usable with PROT_NONE because it is never read")
    expect(perform(0x21000000, flags: 5) == -14 && calls.isEmpty,
        "shared key cannot translate a PROT_NONE first address")
    expect(VirtualMemory.protect(root: root, address: address, length: 4096, protection: 1)
        && perform(0x21000000, flags: 5) == 0 && calls.count == 2
        && calls[0].0 == VirtualMemory.translate(root: root, address: address)
        && calls[1].0 == VirtualMemory.translate(root: root, address: destination) && calls[0].2 == 0,
        "shared keys use actual physical aliases and do not require a writable first word")
    VirtualMemory.destroy(root: root)
    expect(Heap.currentBytes == heap && VirtualMemory.usedPages() == pages,
        "futex arithmetic and rejected pointer operations return exact native resources")
    runImmutableFutexChecks()
}

private func runImmutableFutexChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let context = POSIXVFS.createContext()!, root = VirtualMemory.create()!
    let directory = "/tmp/futex-immutable"
    expect(mkdir(context, directory) == 0 && path(directory) { target, length in path("tmpfs") {
        Mounts.mount(context, source: nil, sourceLength: 0, target: target, targetLength: length,
            filesystem: $0, filesystemLength: $1, flags: 0, data: nil, dataLength: 0)
    } } == 0, "futex immutable fixture owns a disposable filesystem")
    let bytes = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
    bytes.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
    bytes.storeBytes(of: UInt32(17), as: UInt32.self)
    expect(path(directory + "/word") {
        POSIXVFS.installBorrowedFile(path: $0, length: $1,
            bytes: UnsafePointer(bytes.assumingMemoryBound(to: UInt8.self)), count: 4096)
    }, "immutable futex source is genuine externally owned memory")
    let fd = Int32(vopen(context, directory + "/word"))
    let address = VirtualMemory.userBase + 0xf000000
    for (index, protection) in [1, 5, 0].enumerated() {
        let target = address + UInt64(index * 4096)
        expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: root, address: target,
            length: 4096, protection: protection, offset: 0, shared: false) == 0,
            "map actual immutable cache alias for futex permission checks")
        var wakes = 0
        expect(Futexes.wakeOperation(root: root, address: address + 0x100000, destination: target,
            flags: 0x85, wakeFirst: 1, wakeSecond: 1, encoded: 0x21000000) { _, _, _ in
                wakes += 1; return 0
            } == -14 && wakes == 0 && bytes.load(as: UInt32.self) == 17,
            "futex cannot bypass RO/RX/PROT_NONE immutable private aliases through EL1")
    }
    let original = VirtualMemory.translate(root: root, address: address + 4096)!
    expect(VirtualMemory.protect(root: root, address: address, length: 4096, protection: 3)
        && VirtualMemory.translate(root: root, address: address, write: true) != original,
        "mprotect detaches immutable futex target before granting WRITE")
    expect(Futexes.wakeOperation(root: root, address: address + 0x100000, destination: address,
        flags: 0x85, wakeFirst: 1, wakeSecond: 1, encoded: futexEncoding(0, 99, 0, 17)) { _, _, _ in 0 } == 0
        && UserMemory.readWord(root: root, address: address) == 99
        && UserMemory.readWord(root: root, address: address + 4096) == 17 && bytes.load(as: UInt32.self) == 17,
        "futex update to detached private word leaves canonical executable alias and archive bytes unchanged")
    expect(POSIXVFS.close(context, fd: fd) == 0, "close immutable futex file")
    VirtualMemory.destroy(root: root)
    expect(path(directory) { Mounts.unmount(context, target: $0, length: $1, flags: 0) } == 0
        && unlink(context, directory, directory: true) == 0,
        "immutable futex mappings release their mount and inode leases")
    POSIXVFS.destroyContext(context); bytes.deallocate()
    expect(Heap.currentBytes == heap && VirtualMemory.usedPages() == pages,
        "immutable futex alias rejection and detached update recover exact pages and heap")
}
