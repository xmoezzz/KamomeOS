// Synthetic ELF metadata exercises the actual Process.swift loader, physical
// page tables, anonymous reservations and rollback paths in the host fixture.
private struct LoaderSegment {
    var address: UInt64
    var bytes: [UInt8]
    var memory: UInt64
    var flags: UInt64
}

private func loaderELF(_ segments: [LoaderSegment], pie: Bool = false, interpreter: [UInt8]? = nil) -> [UInt8] {
    let programCount = segments.count + (interpreter == nil ? 0 : 1)
    var image = [UInt8](repeating: 0, count: 64 + programCount * 56)
    func write(_ offset: Int, _ value: UInt64, _ count: Int) {
        for index in 0..<count { image[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8)) }
    }
    image[0] = 0x7f; image[1] = 69; image[2] = 76; image[3] = 70
    image[4] = 2; image[5] = 1; image[6] = 1
    write(16, pie ? 3 : 2, 2); write(18, 183, 2); write(20, 1, 4)
    write(24, segments[0].address, 8); write(32, 64, 8)
    write(52, 64, 2); write(54, 56, 2); write(56, UInt64(programCount), 2)
    for (index, segment) in segments.enumerated() {
        let offset = 64 + index * 56
        write(offset, 1, 4); write(offset + 4, segment.flags, 4)
        write(offset + 8, UInt64(image.count), 8)
        write(offset + 16, segment.address, 8)
        write(offset + 32, UInt64(segment.bytes.count), 8)
        write(offset + 40, segment.memory, 8); write(offset + 48, 1, 8)
        image += segment.bytes
    }
    if let interpreter {
        let offset = 64 + segments.count * 56
        write(offset, 3, 4); write(offset + 8, UInt64(image.count), 8)
        write(offset + 32, UInt64(interpreter.count), 8)
        image += interpreter
    }
    return image
}

func runELFLoaderChecks() {
    let beforePages = VirtualMemory.usedPages()
    let beforeHeap = Heap.currentBytes
    let arguments = ExecArguments.create()!
    let testRandom: (UInt64, UInt64) = (0x0123456789abcdef, 0xfedcba9876543210)
    let base = VirtualMemory.userBase
    let text = LoaderSegment(address: base + 0x10000, bytes: [0xc0, 0x03, 0x5f, 0xd6], memory: 4096, flags: 5)
    let payload = (0..<4101).map { UInt8(truncatingIfNeeded: $0 * 17 + 3) }
    let data = LoaderSegment(address: base + 0x200011, bytes: payload, memory: 32 * 1024 * 1024, flags: 6)
    let pure = LoaderSegment(address: base + 0x500007b, bytes: [], memory: 8209, flags: 4)
    let executable = LoaderSegment(address: base + 0x5500000, bytes: [], memory: 4096, flags: 5)
    func load(_ segments: [LoaderSegment], pie: Bool = false) -> (LoadedImage?, Int64) {
        let bytes = loaderELF(segments, pie: pie)
        return bytes.withUnsafeBufferPointer {
            ELFLoader.load(bytes: $0.baseAddress!, count: $0.count, arguments: arguments, randomWords: testRandom)
        }
    }
    func copy(_ root: UInt64, _ address: UInt64, _ count: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0xff, count: count)
        let okay = result.withUnsafeMutableBytes {
            VirtualMemory.copyIn(root: root, user: address, kernel: $0.baseAddress!, count: count)
        }
        expect(okay, "actual ELF bytes remain readable at their requested virtual address")
        return result
    }
    func residency(_ root: UInt64, _ address: UInt64, _ pages: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xff, count: pages)
        let result = bytes.withUnsafeMutableBytes {
            VirtualMemory.mincore(root: root, address: address, length: UInt64(pages) * 4096,
                buffer: $0.baseAddress!, capacity: pages)
        }
        expect(result == 0, "mincore describes every reserved ELF BSS page")
        return bytes
    }
    let (loaded, error) = load([text, data, pure, executable])
    expect(error == 0 && loaded != nil, "actual ELF loader accepts mixed file/BSS and pure-zero segments")
    let image = loaded!
    var randomAddress: UInt64 = 0
    // argc=0 and envc=0 leave three initial words before the auxiliary vector.
    for index in 0..<18 {
        let key = UserMemory.readWord(root: image.root, address: image.stack + 24 + UInt64(index) * 16)!
        if key == 0 { break }
        if key == 25 { randomAddress = UserMemory.readWord(root: image.root, address: image.stack + 32 + UInt64(index) * 16)! }
    }
    expect(randomAddress != 0 && randomAddress & 15 == 0
        && UserMemory.readWord(root: image.root, address: randomAddress) == testRandom.0
        && UserMemory.readWord(root: image.root, address: randomAddress + 8) == testRandom.1,
        "every image publishes AT_RANDOM pointing to the exact complete caller-provided tuple")
    let fileEnd = data.address + UInt64(payload.count)
    let firstBSSPage = (fileEnd + 4095) & ~UInt64(4095)
    let dataEnd = (data.address + data.memory + 4095) & ~UInt64(4095)
    let bssPages = Int((dataEnd - firstBSSPage) / 4096)
    expect(VirtualMemory.residentPages(root: image.root) < 300,
        "32 MiB untouched ELF BSS does not consume resident frames")
    expect(copy(image.root, data.address, payload.count) == payload,
        "unaligned file payload retains every initialized byte across the page boundary")
    expect(copy(image.root, fileEnd, Int(firstBSSPage - fileEnd)).allSatisfy { $0 == 0 },
        "BSS within the final partial file page is zero after copying exactly filesz bytes")
    expect(residency(image.root, firstBSSPage, bssPages).allSatisfy { $0 == 0 },
        "every full BSS page starts reserved and nonresident")
    expect(UserMemory.readWord(root: image.root, address: firstBSSPage) == 0,
        "first BSS read faults a real zero-filled page")
    expect(UserMemory.writeWord(root: image.root, address: dataEnd - 4096, value: 0x12345678),
        "last BSS page faults with its original write permission")
    expect(residency(image.root, firstBSSPage, bssPages).reduce(0) { $0 + Int($1) } == 2,
        "only touched first/last BSS pages become resident")
    let pureBottom = pure.address & ~UInt64(4095)
    expect(residency(image.root, pureBottom, 3) == [0, 0, 0],
        "unaligned filesz-zero PT_LOAD reserves the complete rounded range without pages")
    expect(!VirtualMemory.validate(root: image.root, address: pure.address, length: 1, write: true)
        && residency(image.root, pureBottom, 3) == [0, 0, 0],
        "a forbidden write does not commit a read-only pure BSS page")
    expect(UserMemory.readWord(root: image.root, address: pure.address) == 0
        && residency(image.root, pureBottom, 3) == [1, 0, 0],
        "read-only pure BSS materializes on a permitted read")
    expect(VirtualMemory.validateExecutable(root: image.root, address: executable.address)
        && !VirtualMemory.validate(root: image.root, address: executable.address, length: 1, write: true),
        "pure executable BSS preserves execute/read permission and denies writes")
    let child = VirtualMemory.clone(root: image.root)!
    expect(residency(child, firstBSSPage, bssPages) == residency(image.root, firstBSSPage, bssPages),
        "fork copies touched BSS leaves and preserves holes")
    expect(UserMemory.writeWord(root: child, address: firstBSSPage, value: 9)
        && UserMemory.readWord(root: image.root, address: firstBSSPage) == 0,
        "forked BSS writes are isolated from parent bytes")
    expect(UserMemory.readWord(root: child, address: firstBSSPage + 4096) == 0
        && residency(image.root, firstBSSPage + 4096, 1) == [0],
        "a child first touch leaves the parent's corresponding BSS page nonresident")
    VirtualMemory.destroy(root: child)
    VirtualMemory.destroy(root: image.root)
    expect(VirtualMemory.usedPages() == beforePages, "BSS roots, intervals and present frames all reclaim")

    let overlap = LoaderSegment(address: firstBSSPage + 17, bytes: [], memory: 4096, flags: 6)
    let rejected = load([text, data, overlap])
    expect(rejected.0 == nil && rejected.1 == -8 && VirtualMemory.usedPages() == beforePages,
        "a later PT_LOAD overlapping a reserved BSS page fails with complete rollback")
    var oversized = data; oversized.memory = 1
    let invalidSize = load([text, oversized])
    expect(invalidSize.0 == nil && invalidSize.1 == -8 && VirtualMemory.usedPages() == beforePages,
        "filesz larger than memsz still rejects and releases the partial image")
    var writableCode = executable; writableCode.flags = 7
    let invalidPermissions = load([text, data, writableCode])
    expect(invalidPermissions.0 == nil && invalidPermissions.1 == -8 && VirtualMemory.usedPages() == beforePages,
        "W+X BSS remains rejected after earlier reservations were established")

    var reservedAddresses: [UInt64] = [0x40000000, 0x7ffff000, 0x80000000, 0xbffff000]
    if hostArchiveEnabled { reservedAddresses += [0xc0000000, 0xfffff000] }
    for address in reservedAddresses {
        let forbidden = LoaderSegment(address: address, bytes: text.bytes, memory: 4096, flags: 5)
        let result = load([forbidden])
        expect(result.0 == nil && result.1 == -8 && VirtualMemory.usedPages() == beforePages,
            "actual ELF loader rejects every privileged RAM/archive boundary without retaining pages")
    }
    let crossing = LoaderSegment(address: 0x3ffff000, bytes: text.bytes, memory: 8192, flags: 5)
    let crossingResult = load([crossing])
    expect(crossingResult.0 == nil && crossingResult.1 == -8 && VirtualMemory.usedPages() == beforePages,
        "ELF segment crossing into reserved RAM fails transactionally")
    if !hostArchiveEnabled {
        let ordinary = LoaderSegment(address: 0xc0010000, bytes: text.bytes, memory: 4096, flags: 5)
        let result = load([ordinary])
        expect(result.0 != nil && result.1 == 0,
            "normal profile accepts ordinary ELF virtual addresses in the disabled archive slot")
        if let image = result.0 { VirtualMemory.destroy(root: image.root) }
        expect(VirtualMemory.usedPages() == beforePages, "normal-profile low ELF releases its user-owned slot-three tables")
    }

    // Leave one VMA slot: the first BSS reservation succeeds, the second fails.
    // The loader must release that interval and all eagerly copied file pages.
    let crowded = VirtualMemory.create()!
    var prepared = true
    for index in 0..<4095 {
        if VirtualMemory.mapAnonymous(root: crowded, address: 0x2000000000 + UInt64(index) * 8192,
            length: 4096, protection: 0) != 0 { prepared = false; break }
    }
    expect(prepared, "reserve disjoint metadata intervals for a transactional loader failure")
    let crowdedPages = VirtualMemory.usedPages()
    let exhausted = load([text, data, pure])
    expect(exhausted.0 == nil && exhausted.1 == -12 && VirtualMemory.usedPages() == crowdedPages,
        "BSS reservation exhaustion rolls back both eager pages and prior BSS reservations")
    expect(VirtualMemory.mapAnonymous(root: crowded, address: 0x3000000000, length: 4096, protection: 0) == 0,
        "failed ELF load returns its temporarily allocated VMA slot")
    VirtualMemory.destroy(root: crowded)

    let pieText = LoaderSegment(address: 0x10000, bytes: text.bytes, memory: 4096, flags: 5)
    let pieBSS = LoaderSegment(address: 0x20007b, bytes: [], memory: 8192, flags: 6)
    let positionIndependent = load([pieText, pieBSS], pie: true)
    expect(positionIndependent.1 == 0 && positionIndependent.0 != nil,
        "static PIE applies the same load bias to lazy BSS")
    if let pie = positionIndependent.0 {
        expect(pie.entry == base + pieText.address && residency(pie.root, base + 0x200000, 3) == [0, 0, 0]
            && UserMemory.readWord(root: pie.root, address: base + pieBSS.address) == 0,
            "biased pure BSS remains sparse and materializes zero at the relocated address")
        VirtualMemory.destroy(root: pie.root)
    }
    let pathname = Array("/lib/ld-test.so".utf8) + [UInt8(0)]
    let dynamicMain = loaderELF([pieText, pieBSS], pie: true, interpreter: pathname)
    let dynamicInterpreter = loaderELF([pieText, pieBSS], pie: true)
    func dynamicLoad(_ main: [UInt8], _ loader: [UInt8]?) -> (LoadedImage?, Int64) {
        main.withUnsafeBufferPointer { mainBytes in
            if let loader {
                return loader.withUnsafeBufferPointer { interpreterBytes in
                    ELFLoader.load(bytes: mainBytes.baseAddress!, count: mainBytes.count, arguments: arguments,
                        randomWords: testRandom, interpreter: ExecutableFileBytes(bytes: interpreterBytes.baseAddress!, count: interpreterBytes.count))
                }
            }
            return ELFLoader.load(bytes: mainBytes.baseAddress!, count: mainBytes.count, arguments: arguments, randomWords: testRandom)
        }
    }
    let parsed = dynamicMain.withUnsafeBufferPointer { bytes -> (Int, Int64, Bool) in
        let result = ELFLoader.interpreter(bytes: bytes.baseAddress!, count: bytes.count)
        return (result.length, result.error, result.path.map { Array(UnsafeBufferPointer(start: $0, count: result.length + 1)) == pathname } ?? false)
    }
    expect(parsed.0 == pathname.count - 1 && parsed.1 == 0 && parsed.2, "PT_INTERP pathname is validated and borrowed without copying")
    let linked = dynamicLoad(dynamicMain, dynamicInterpreter)
    expect(linked.0 != nil && linked.1 == 0, "main and real interpreter metadata load in one transactional root")
    if let image = linked.0 {
        var loaderBase: UInt64 = 0, mainEntry: UInt64 = 0, phnum: UInt64 = 0
        for index in 0..<18 {
            let key = UserMemory.readWord(root: image.root, address: image.stack + 24 + UInt64(index) * 16)!
            let value = UserMemory.readWord(root: image.root, address: image.stack + 32 + UInt64(index) * 16)!
            if key == 0 { break }
            if key == 7 { loaderBase = value }; if key == 9 { mainEntry = value }; if key == 5 { phnum = value }
        }
        expect(loaderBase != 0 && image.entry == loaderBase + pieText.address
            && mainEntry == base + pieText.address && phnum == 3,
            "execution starts at interpreter while AT_ENTRY and PHDR count still describe main executable")
        expect(image.breakBase == (base + pieBSS.address + pieBSS.memory + 4095) & ~UInt64(4095),
            "interpreter allocation does not move the main program break")
        expect(residency(image.root, loaderBase + 0x200000, 3) == [0, 0, 0], "interpreter BSS is demand-zero too")
        VirtualMemory.destroy(root: image.root)
    }
    expect(dynamicLoad(dynamicMain, nil).1 == -8, "a missing resolved interpreter cannot silently start main entry")
    expect(dynamicLoad(dynamicMain, dynamicMain).1 == -8, "recursive PT_INTERP is rejected before commit")
    expect(dynamicLoad(dynamicInterpreter, dynamicInterpreter).1 == -8, "unexpected interpreter for static image is rejected")
    let badPath = loaderELF([pieText], pie: true, interpreter: Array("/lib/no-terminator".utf8))
    expect(dynamicLoad(badPath, dynamicInterpreter).1 == -8, "unterminated PT_INTERP path is rejected")
    let emptyPath = loaderELF([pieText], pie: true, interpreter: [0])
    expect(dynamicLoad(emptyPath, dynamicInterpreter).1 == -8, "empty PT_INTERP is rejected")
    let embeddedNUL = loaderELF([pieText], pie: true, interpreter: [47, 0, 120, 0])
    expect(dynamicLoad(embeddedNUL, dynamicInterpreter).1 == -8, "ambiguous embedded-NUL interpreter is rejected")
    var duplicate = dynamicMain
    // Replace the second LOAD with another INTERP; duplicate headers must fail.
    duplicate.replaceSubrange(120..<176, with: dynamicMain[176..<232])
    expect(dynamicLoad(duplicate, dynamicInterpreter).1 == -8, "duplicate PT_INTERP headers are rejected")
    var badAlignment = dynamicInterpreter
    badAlignment[64 + 48] = 3
    expect(dynamicLoad(dynamicMain, badAlignment).1 == -8, "non-power-of-two interpreter segment alignment is rejected")
    var invalidEntry = dynamicInterpreter
    for offset in 24..<32 { invalidEntry[offset] = 0 }
    expect(dynamicLoad(dynamicMain, invalidEntry).1 == -8, "interpreter entry must belong to its own executable segment")
    arguments.destroy()
    expect(VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap,
        "all ELF success/failure paths recover exact physical pages and kernel heap")
}
