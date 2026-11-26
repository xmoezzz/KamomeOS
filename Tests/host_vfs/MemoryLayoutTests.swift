// Inspect the actual production page tables. Host allocations supply frames,
// but none of these checks substitutes a second VM implementation for the
// kernel's address guards, clone, walker or destruction paths.
private func layoutWords(_ address: UInt64) -> UnsafeMutablePointer<UInt64> {
    UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!
}

private func layoutLeaf(_ root: UInt64, _ address: UInt64) -> UInt64 {
    let mask: UInt64 = 0x0000fffffffff000
    let first = layoutWords(root)[Int(address >> 30)]
    if first & 3 != 3 { return first }
    let second = layoutWords(first & mask)[Int((address >> 21) & 511)]
    if second & 3 != 3 { return second }
    return layoutWords(second & mask)[Int((address >> 12) & 511)]
}

private func layoutDeviceTree(base: UInt64, bytes: UInt64) -> [UInt8] {
    var structure = [UInt8]()
    func word(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) {
            structure.append(UInt8(truncatingIfNeeded: value >> shift))
        }
    }
    func name(_ value: String) {
        structure += Array(value.utf8) + [0]
        while structure.count & 3 != 0 { structure.append(0) }
    }
    word(1); name("")
    word(1); name("memory@40000000")
    word(3); word(16); word(0)
    word(UInt32(truncatingIfNeeded: base >> 32)); word(UInt32(truncatingIfNeeded: base))
    word(UInt32(truncatingIfNeeded: bytes >> 32)); word(UInt32(truncatingIfNeeded: bytes))
    word(2); word(2); word(9)
    let strings = Array("reg\0".utf8)
    let structureStart = 56 // Header followed by the empty reservation map.
    var result = [UInt8](repeating: 0, count: structureStart) + structure + strings
    func header(_ at: Int, _ value: UInt32) {
        for index in 0..<4 { result[at + index] = UInt8(truncatingIfNeeded: value >> ((3 - index) * 8)) }
    }
    header(0, 0xd00dfeed); header(4, UInt32(result.count))
    header(8, UInt32(structureStart)); header(12, UInt32(structureStart + structure.count))
    header(16, 40); header(20, 17); header(24, 16)
    header(32, UInt32(strings.count)); header(36, UInt32(structure.count))
    return result
}

func runMemoryLayoutChecks() {
    let page: UInt64 = 4096
    let heapBefore = Heap.currentBytes
    let pagesBefore = VirtualMemory.usedPages()
    expect(VirtualMemory.pageCount == 262144
        && arch_page_pool_end() - arch_page_pool_start() == 1024 * 1024 * 1024,
        "physical pool exposes the actual one-GiB capacity")
    expect(VirtualMemory.kernelRAMStart == 0x40000000 && VirtualMemory.kernelRAMEnd == 0xc0000000
        && VirtualMemory.archiveStart == 0xc0000000 && VirtualMemory.archiveEnd == 0x100000000
        && VirtualMemory.userBase == 0x100000000,
        "base RAM, optional archive and unchanged ELF base have adjacent disjoint extents")
    expect(pagesBefore == 1027, "permanent kernel owns one root, two L2 and 1024 L3 tables")

    let kernel = VirtualMemory.kernelRoot
    let root = VirtualMemory.create()!
    let rootWords = layoutWords(root)
    let kernelWords = layoutWords(kernel)
    for index in 1...2 {
        expect(rootWords[index] == kernelWords[index] && kernelWords[index] & 3 == 3,
            "both privileged RAM slots share the actual permanent kernel table")
    }
    for address: UInt64 in [0x40000000, 0x7ffff000, 0x80000000, 0x80001000, 0xbffff000] {
        let leaf = layoutLeaf(root, address)
        expect(leaf & 3 == 3 && leaf & 0x0000fffffffff000 == address
            && leaf & 0x40 == 0 && leaf & (UInt64(1) << 53) != 0 && leaf & (UInt64(1) << 54) != 0,
            "base-RAM physical aliases are privileged, normal memory and execute-never")
        expect(!VirtualMemory.userAddressValid(address, length: page)
            && !VirtualMemory.validate(root: root, address: address, length: 1)
            && VirtualMemory.translate(root: root, address: address) == nil,
            "user-pointer and translation paths reject every reserved RAM boundary")
        expect(!VirtualMemory.map(root: root, address: address, length: page, protection: 3)
            && VirtualMemory.mapAnonymous(root: root, address: address, length: page,
                protection: 3, fixed: true) == -22
            && VirtualMemory.protectStatus(root: root, address: address, length: page, protection: 3) == -22
            && !VirtualMemory.unmap(root: root, address: address, length: page),
            "mapping, replacement, protection and unmap cannot modify privileged RAM")
    }
    let text = layoutLeaf(kernel, arch_kernel_text_start())
    let rodata = layoutLeaf(kernel, arch_kernel_rodata_start())
    expect(text & 0xc0 == 0x80 && text & (UInt64(1) << 53) == 0 && text & (UInt64(1) << 54) != 0,
        "expanded RAM preserves EL1 readonly executable text and denies EL0")
    expect(rodata & 0xc0 == 0x80 && rodata & (UInt64(3) << 53) == UInt64(3) << 53,
        "expanded RAM preserves privileged readonly nonexecutable rodata")
    expect(!VirtualMemory.userAddressValid(0x3ffff000, length: 8192)
        && !VirtualMemory.userAddressValid(0xbffff000, length: 8192),
        "range validation rejects crossings into and out of the reserved RAM slots")

    let low: UInt64 = 0x3ffff000
    let high = VirtualMemory.userBase
    expect(VirtualMemory.map(root: root, address: low, length: page, protection: 3)
        && VirtualMemory.map(root: root, address: high, length: page, protection: 3),
        "user pages on the outer RAM boundary and unchanged ELF base remain usable")
    expect(UserMemory.writeWord(root: root, address: low, value: 0x11223344)
        && UserMemory.writeWord(root: root, address: high, value: 0x55667788),
        "boundary user pages have real separate backing")
    let expectedFree: UInt64 = hostArchiveEnabled ? high + page : 0xc0000000
    expect(VirtualMemory.findFreeRange(root: root, hint: low, length: page) == expectedFree,
        "free-range search skips both kernel slots and the enabled archive slot")
    let ordinaryPages = VirtualMemory.usedPages()
    let oldSecond = rootWords[2]
    rootWords[2] = 0
    expect(!VirtualMemory.map(root: root, address: high + 0x20000, length: page, protection: 3),
        "private-root validation rejects a root missing its second kernel RAM slot")
    rootWords[2] = oldSecond
    expect(VirtualMemory.usedPages() == ordinaryPages, "invalid-root rejection allocates no frames")

    if hostArchiveEnabled {
        expect(rootWords[3] == kernelWords[3]
            && rootWords[3] == (VirtualMemory.archiveStart | 0x0060000000000785),
            "archive is one permanent EL1 readonly/PXN/UXN block, separate from page-pool ownership")
        for address in [VirtualMemory.archiveStart, VirtualMemory.archiveEnd - page] {
            expect(!VirtualMemory.userAddressValid(address, length: page)
                && !VirtualMemory.validate(root: root, address: address, length: 1)
                && !VirtualMemory.validateExecutable(root: root, address: address)
                && VirtualMemory.mapAnonymous(root: root, address: address, length: page,
                    protection: 3, fixed: true) == -22
                && !VirtualMemory.unmap(root: root, address: address, length: page),
                "archive endpoints cannot be read, executed, replaced or unmapped by users")
        }
        let archive = rootWords[3]
        rootWords[3] = 0
        expect(!VirtualMemory.map(root: root, address: high + 0x20000, length: page, protection: 3),
            "private-root validation requires the enabled archive mapping")
        rootWords[3] = archive
    } else {
        expect(rootWords[3] == 0 && kernelWords[3] == 0
            && VirtualMemory.userAddressValid(VirtualMemory.archiveStart, length: page),
            "normal profile leaves the absent archive's virtual slot available to users")
        expect(VirtualMemory.map(root: root, address: VirtualMemory.archiveStart, length: page, protection: 3),
            "normal profile can own a real user page in the disabled archive slot")
    }
    let userPages: UInt64 = hostArchiveEnabled ? 2 : 3
    expect(VirtualMemory.residentPages(root: root) == userPages
        && VirtualMemory.virtualBytes(root: root) == userPages * page,
        "resident and virtual accounting exclude both privileged RAM slots and optional archive")
    let child = VirtualMemory.clone(root: root)!
    expect(layoutWords(child)[1] == kernelWords[1] && layoutWords(child)[2] == kernelWords[2]
        && (!hostArchiveEnabled || layoutWords(child)[3] == kernelWords[3])
        && VirtualMemory.residentPages(root: child) == userPages,
        "fork shares permanent kernel tables without copying or counting their leaves")
    expect(UserMemory.readWord(root: child, address: low) == 0x11223344
        && UserMemory.writeWord(root: child, address: low, value: 9)
        && UserMemory.readWord(root: root, address: low) == 0x11223344,
        "expanded reserved ranges retain ordinary private fork isolation")
    expect(VirtualMemory.unmap(root: root, address: low, length: page)
        && rootWords[2] == kernelWords[2], "pruning user tables preserves the second privileged RAM slot")
    VirtualMemory.destroy(root: root)
    expect(UserMemory.readWord(root: child, address: high) == 0x55667788
        && layoutWords(child)[2] == kernelWords[2], "child remains usable after parent table destruction")
    VirtualMemory.destroy(root: child)
    expect(VirtualMemory.usedPages() == pagesBefore && Heap.currentBytes == heapBefore,
        "clone/prune/destroy return exact ownership without freeing permanent RAM/archive tables")

    func covered(_ data: [UInt8], available: Int? = nil) -> Bool {
        data.withUnsafeBufferPointer {
            BootArchive.hasArchiveRAM(bytes: $0.baseAddress!, count: available ?? $0.count)
        }
    }
    let desktop = layoutDeviceTree(base: 0x40000000, bytes: 3072 * 1024 * 1024)
    expect(covered(desktop), "FDT coverage accepts the complete three-GiB desktop physical window")
    expect(!covered(layoutDeviceTree(base: 0x40000000, bytes: 2048 * 1024 * 1024))
        && !covered(layoutDeviceTree(base: 0x40000000, bytes: 1024 * 1024 * 1024)),
        "desktop archive admission rejects both normal RAM and the previous boot profile")
    expect(!covered(layoutDeviceTree(base: 0x40000000, bytes: 3072 * 1024 * 1024 - 1))
        && !covered(layoutDeviceTree(base: 0xc0001000, bytes: 1024 * 1024 * 1024))
        && !covered(layoutDeviceTree(base: 0x40000000, bytes: UInt64.max)),
        "FDT coverage rejects endpoint truncation, a missing prefix and overflowing physical extents")
    expect(!covered(desktop, available: 39) && !covered(desktop, available: desktop.count - 1),
        "FDT archive check validates supplied byte bounds before parsing records")
    print("PASS memory layout profile=\(hostArchiveEnabled ? "desktop" : "normal") pool_pages=262144 permanent_pages=1027")
}
