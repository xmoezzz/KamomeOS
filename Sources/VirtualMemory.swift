// AArch64 stage-1 address spaces: 4 KiB pages, 39-bit VA, eager fork copies.
// Kernel identity mappings are shared but EL0-inaccessible. A user address space
// owns one L1 root, private lower-level tables, and its mapped physical pages.
// All operations run under the scheduler's SMP kernel lock and never block/yield.
// TTBR0 state is tracked per CPU because user processes can execute concurrently.
private struct PhysicalPage {
    var references: UInt32 = 0
    var fileNode: Int32 = -1
    var fileIndex: UInt32 = 0
    var backing = false
    var sharedAnonymous = false
}

// Private anonymous mappings reserve virtual space independently of resident
// frames. The per-root lists are disjoint intervals; mapped ELF/file/shared pages
// remain represented directly by their leaf descriptors.
private struct AnonymousRegion {
    var start: UInt64 = 0
    var end: UInt64 = 0
    var protection: Int32 = 0
    var next: Int32 = -1
}

// File descriptors can close while their mappings remain alive. Each interval
// owns a mount path separately from the inode references held by its leaves.
// Splitting or cloning an interval creates another path owner; the final unmap
// releases it only after dropping all corresponding page and inode references.
private struct FileMapping {
    var start: UInt64 = 0
    var end: UInt64 = 0
    var location = VFSLocation()
    var ownsNode = false // Device leaves have no file backing-page inode owner.
    var next: Int32 = -1
}

// Temporary write-detachment plans own anonymous frames until a complete
// mprotect transaction transfers them to the original file-mapping leaves.
private struct PrivateFileCopy {
    var address: UInt64 = 0
    var physical: UInt64 = 0
}

enum VirtualMemory {
    // Kept local so the VM core remains testable without importing the scheduler.
    // Must match maximumCPUs and the AArch64 per-CPU boot/IRQ stacks.
    private static let maximumCPUs = 4
    static let pageSize: UInt64 = 4096
    static let userBase: UInt64 = 0x100000000
    static let minimumUserAddress: UInt64 = 0x10000
    static let userEnd: UInt64 = 0x8000000000
    static let kernelRAMStart: UInt64 = 0x40000000
    static let kernelRAMEnd: UInt64 = 0xc0000000
    static let archiveStart: UInt64 = kernelRAMEnd
    static let archiveEnd: UInt64 = 0x100000000
    private static let firstRAMRootIndex = Int(kernelRAMStart >> 30)
    private static let endRAMRootIndex = Int(kernelRAMEnd >> 30)
    private static let archiveRootIndex = Int(archiveStart >> 30)
    private(set) static var externalArchiveEnabled = false
    private static let mmioStart: UInt64 = 0x08000000
    private static let mmioEnd: UInt64 = 0x0a200000
    private(set) static var kernelRoot: UInt64 = 0
    private static var activeRoots: UnsafeMutablePointer<UInt64>? = nil
    private static var poolStart: UInt64 = 0
    private static var poolEnd: UInt64 = 0
    private static var bitmap: UnsafeMutablePointer<UInt8>? = nil
    private static var pages: UnsafeMutablePointer<PhysicalPage>? = nil
    private static var roots: UnsafeMutablePointer<UInt64>? = nil
    private static var regionHeads: UnsafeMutablePointer<Int32>? = nil
    private static var regions: UnsafeMutablePointer<AnonymousRegion>? = nil
    private static var fileMappingHeads: UnsafeMutablePointer<Int32>? = nil
    private static var fileMappings: UnsafeMutablePointer<FileMapping>? = nil
    private static let regionCapacity = 4096
    private static let fileMappingCapacity = 4096
    private static var freeRegionHead: Int32 = -1
    private static var freeRegions = 0
    private static var freeFileMappingHead: Int32 = -1
    private static var freeFileMappings = 0
    private static let rootCapacity = 64 // Includes transactional fork/exec roots.
    private static var allocated: UInt64 = 0
    private static var hint = 0
    static let pageCount = 262144
    private static let physicalMask: UInt64 = 0x0000FFFFFFFFF000
    private static let fileBit: UInt64 = 1 << 55
    private static let mayWriteBit: UInt64 = 1 << 56
    private static let sharedBit: UInt64 = 1 << 58
    private static let mayExecuteBit: UInt64 = 1 << 59
    private static let deviceBit: UInt64 = 1 << 60
    private static let mappingBits: UInt64 = fileBit | mayWriteBit | sharedBit | mayExecuteBit | deviceBit

    private static func words(_ address: UInt64) -> UnsafeMutablePointer<UInt64> {
        UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!
    }

    private static func raw(_ address: UInt64) -> UnsafeMutableRawPointer {
        UnsafeMutableRawPointer(bitPattern: UInt(address))!
    }

    private static func allocatePage() -> UInt64? {
        guard let bitmap else { return nil }
        for offset in 0..<pageCount {
            let index = (hint + offset) % pageCount
            if bitmap[index] == 0 {
                bitmap[index] = 1
                pages![index] = PhysicalPage(references: 1)
                allocated += 1
                hint = (index + 1) % pageCount
                let address = poolStart + UInt64(index) * pageSize
                raw(address).bindMemory(to: UInt64.self, capacity: 512)
                    .initialize(repeating: 0, count: 512)
                return address
            }
        }
        MemoryPressure.allocationFailed(allocator: 2, requested: pageSize,
            available: (UInt64(pageCount) - allocated) * pageSize)
        return nil
    }

    private static func freePage(_ address: UInt64) {
        guard let bitmap, address >= poolStart, address < poolEnd,
              address & (pageSize - 1) == 0 else { panic("invalid physical page") }
        let index = Int((address - poolStart) / pageSize)
        guard bitmap[index] == 1 else { panic("physical page double free") }
        guard pages![index].references > 0 else { panic("physical reference underflow") }
        pages![index].references -= 1
        if pages![index].references != 0 { return }
        pages![index] = PhysicalPage()
        bitmap[index] = 0
        allocated -= 1
        if index < hint { hint = index }
    }

    static func initialize(externalArchive: Bool = false) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if kernelRoot != 0 { return true }
        externalArchiveEnabled = externalArchive
        poolStart = arch_page_pool_start()
        poolEnd = arch_page_pool_end()
        guard poolEnd - poolStart == UInt64(pageCount) * pageSize else { return false }
        bitmap = UnsafeMutablePointer<UInt8>(bitPattern: UInt(arch_page_bitmap()))!
        bitmap!.initialize(repeating: 0, count: pageCount)
        guard let pageStorage = Heap.allocate(byteCount: MemoryLayout<PhysicalPage>.stride * pageCount) else { return false }
        guard let rootStorage = Heap.allocate(byteCount: MemoryLayout<UInt64>.stride * (rootCapacity + maximumCPUs)) else {
            Heap.deallocate(pageStorage)
            return false
        }
        guard let regionStorage = Heap.allocate(byteCount: MemoryLayout<AnonymousRegion>.stride * regionCapacity) else {
            Heap.deallocate(rootStorage); Heap.deallocate(pageStorage); return false
        }
        guard let headStorage = Heap.allocate(byteCount: MemoryLayout<Int32>.stride * rootCapacity * 2) else {
            Heap.deallocate(regionStorage); Heap.deallocate(rootStorage); Heap.deallocate(pageStorage); return false
        }
        guard let mappingStorage = Heap.allocate(byteCount: MemoryLayout<FileMapping>.stride * fileMappingCapacity) else {
            Heap.deallocate(headStorage); Heap.deallocate(regionStorage)
            Heap.deallocate(rootStorage); Heap.deallocate(pageStorage); return false
        }
        pages = pageStorage.bindMemory(to: PhysicalPage.self, capacity: pageCount)
        pages!.initialize(repeating: PhysicalPage(), count: pageCount)
        roots = rootStorage.bindMemory(to: UInt64.self, capacity: rootCapacity + maximumCPUs)
        roots!.initialize(repeating: 0, count: rootCapacity + maximumCPUs)
        activeRoots = roots!.advanced(by: rootCapacity)
        regionHeads = headStorage.bindMemory(to: Int32.self, capacity: rootCapacity * 2)
        regionHeads!.initialize(repeating: -1, count: rootCapacity * 2)
        fileMappingHeads = regionHeads!.advanced(by: rootCapacity)
        regions = regionStorage.bindMemory(to: AnonymousRegion.self, capacity: regionCapacity)
        regions!.initialize(repeating: AnonymousRegion(), count: regionCapacity)
        for i in 0..<regionCapacity { regions![i].next = i + 1 == regionCapacity ? -1 : Int32(i + 1) }
        freeRegionHead = 0; freeRegions = regionCapacity
        fileMappings = mappingStorage.bindMemory(to: FileMapping.self, capacity: fileMappingCapacity)
        fileMappings!.initialize(repeating: FileMapping(), count: fileMappingCapacity)
        for i in 0..<fileMappingCapacity { fileMappings![i].next = i + 1 == fileMappingCapacity ? -1 : Int32(i + 1) }
        freeFileMappingHead = 0; freeFileMappings = fileMappingCapacity
        guard let root = allocatePage() else { return false }
        let top = words(root)
        // The low MMIO region is Device-nGnRnE, privileged RW and execute-never.
        top[0] = 0x0060000000000601
        if externalArchiveEnabled {
            // Optional desktop-only RAM loaded by the machine loader. Keep it
            // kernel-readable, read-only and execute-never in every root. It
            // is outside the allocator and is never counted or freed as pages.
            top[archiveRootIndex] = archiveStart | 0x0060000000000785
        }
        let textStart = arch_kernel_text_start()
        let textEnd = arch_kernel_text_end()
        let rodataStart = arch_kernel_rodata_start()
        let rodataEnd = arch_kernel_rodata_end()
        // Both GiB of base RAM retain individual 4 KiB permissions. These L2/L3
        // tables are permanent kernel owners, shared into every process root.
        for index in firstRAMRootIndex..<endRAMRootIndex {
            guard let level2 = allocatePage() else { return false }
            top[index] = level2 | 3
            let ram = words(level2)
            for block in 0..<512 {
                guard let level3 = allocatePage() else { return false }
                ram[block] = level3 | 3
                let leaves = words(level3)
                for page in 0..<512 {
                    let address = (UInt64(index) << 30) + UInt64(block) * 0x200000 + UInt64(page) * pageSize
                    var descriptor = address | 0x707 | (UInt64(1) << 54) // Normal WB, AF, inner-shareable, EL0 XN.
                    if address >= textStart && address < textEnd {
                        descriptor |= 0x80 // EL1 RO, privileged execution permitted.
                    } else {
                        descriptor |= UInt64(1) << 53 // PXN for all non-code RAM.
                        if address >= rodataStart && address < rodataEnd { descriptor |= 0x80 }
                    }
                    leaves[page] = descriptor
                }
            }
        }
        kernelRoot = root
        let cpu = Int(arch_cpu_id())
        guard cpu >= 0 && cpu < maximumCPUs, let activeRoots else { return false }
        activeRoots[cpu] = root
        arch_vm_switch(root)
        return true
    }

    static func activate(root: UInt64) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard root != 0, let activeRoots else { panic("empty address space root") }
        let cpu = Int(arch_cpu_id())
        guard cpu >= 0 && cpu < maximumCPUs else { panic("invalid CPU address-space state") }
        if activeRoots[cpu] != root {
            activeRoots[cpu] = root
            arch_vm_switch(root)
        }
    }

    static func usedPages() -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        return allocated
    }

    static func create() -> UInt64? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard kernelRoot != 0, let roots else { return nil }
        var slot = -1
        for i in 0..<rootCapacity where roots[i] == 0 { slot = i; break }
        guard slot >= 0, let root = allocatePage() else { return nil }
        guard let low = allocatePage() else { freePage(root); return nil }
        // Preserve the devices required while executing in this user root. All
        // other low addresses can contain ordinary Linux static executables.
        for block in Int(mmioStart >> 21)..<Int(mmioEnd >> 21) {
            words(low)[block] = UInt64(block) * 0x200000 | 0x0060000000000601
        }
        words(root)[0] = low | 3
        for index in firstRAMRootIndex..<endRAMRootIndex { words(root)[index] = words(kernelRoot)[index] }
        if externalArchiveEnabled { words(root)[archiveRootIndex] = words(kernelRoot)[archiveRootIndex] }
        roots[slot] = root
        regionHeads![slot] = -1
        fileMappingHeads![slot] = -1
        return root
    }

    private static func allocateFileMapping(_ value: FileMapping) -> Int32? {
        let index = freeFileMappingHead
        if index < 0 { return nil }
        freeFileMappingHead = fileMappings![Int(index)].next
        fileMappings![Int(index)] = value
        freeFileMappings -= 1
        Mounts.retainPath(value.location)
        if value.ownsNode { POSIXVFS.nodes![Int(value.location.node)].references += 1 }
        return index
    }

    private static func releaseFileMapping(_ index: Int32) {
        let value = fileMappings![Int(index)]
        fileMappings![Int(index)] = FileMapping(next: freeFileMappingHead)
        freeFileMappingHead = index
        freeFileMappings += 1
        if value.ownsNode { POSIXVFS.nodes![Int(value.location.node)].references -= 1 }
        Mounts.releasePath(value.location)
        if value.ownsNode { POSIXVFS.freeNodeIfUnreferenced(Int(value.location.node)) }
    }

    private static func insertFileMapping(_ slot: Int, _ index: Int32) {
        var previous: Int32 = -1
        var cursor = fileMappingHeads![slot]
        while cursor >= 0 && fileMappings![Int(cursor)].start < fileMappings![Int(index)].start {
            previous = cursor; cursor = fileMappings![Int(cursor)].next
        }
        fileMappings![Int(index)].next = cursor
        if previous < 0 { fileMappingHeads![slot] = index }
        else { fileMappings![Int(previous)].next = index }
    }

    private static func fileMappingSplits(_ slot: Int, _ start: UInt64, _ end: UInt64) -> Int {
        var cursor = fileMappingHeads![slot]
        while cursor >= 0 {
            let value = fileMappings![Int(cursor)]
            if value.start >= end { break }
            if value.start < start && value.end > end { return 1 }
            cursor = value.next
        }
        return 0
    }

    private static func unmapFileMappings(_ slot: Int, _ start: UInt64, _ end: UInt64) {
        var previous: Int32 = -1
        var cursor = fileMappingHeads![slot]
        while cursor >= 0 {
            let value = fileMappings![Int(cursor)]
            let next = value.next
            if value.start >= end { break }
            if value.end > start {
                if value.start >= start && value.end <= end {
                    if previous < 0 { fileMappingHeads![slot] = next }
                    else { fileMappings![Int(previous)].next = next }
                    releaseFileMapping(cursor); cursor = next; continue
                }
                if value.start < start && value.end > end {
                    guard let right = allocateFileMapping(FileMapping(start: end, end: value.end,
                        location: value.location, ownsNode: value.ownsNode, next: next)) else { panic("missing file mapping split") }
                    fileMappings![Int(cursor)].end = start
                    fileMappings![Int(cursor)].next = right
                    previous = right; cursor = next; continue
                }
                if value.start < start { fileMappings![Int(cursor)].end = start }
                else { fileMappings![Int(cursor)].start = end }
            }
            previous = cursor; cursor = next
        }
    }

    private static func rootSlot(_ root: UInt64) -> Int? {
        guard let roots else { return nil }
        for i in 0..<rootCapacity where roots[i] == root && root != 0 { return i }
        return nil
    }

    private static func privateRoot(_ root: UInt64) -> Bool {
        guard root != kernelRoot, root >= poolStart, root < poolEnd,
              root & (pageSize - 1) == 0, let bitmap else { return false }
        guard bitmap[Int((root - poolStart) / pageSize)] == 1, rootSlot(root) != nil else { return false }
        for index in firstRAMRootIndex..<endRAMRootIndex where words(root)[index] != words(kernelRoot)[index] { return false }
        return !externalArchiveEnabled || words(root)[archiveRootIndex] == words(kernelRoot)[archiveRootIndex]
    }

    static func userAddressValid(_ address: UInt64, length: UInt64) -> Bool {
        guard address >= minimumUserAddress, address < userEnd, length <= userEnd - address else { return false }
        let end = address + length
        if address < mmioEnd && end > mmioStart { return false }
        // EL1 code, data, heap and physical frames retain privileged identity
        // aliases in L1[1] and L1[2]. No user mapping may replace either slot.
        if address < kernelRAMEnd && end > kernelRAMStart { return false }
        if externalArchiveEnabled && address < archiveEnd && end > archiveStart { return false }
        return true
    }

    private static func reservedRootIndex(_ index: Int) -> Bool {
        (index >= firstRAMRootIndex && index < endRAMRootIndex)
            || (externalArchiveEnabled && index == archiveRootIndex)
    }

    private static func rangeValid(_ address: UInt64, _ length: UInt64, aligned: Bool) -> Bool {
        if !userAddressValid(address, length: length) { return false }
        return !aligned || ((address | length) & (pageSize - 1)) == 0
    }

    private static func normalizedProtection(_ protection: Int) -> Int? {
        // AArch64 user AP bits imply read access whenever write/execute is used.
        // Writable executable pages are deliberately rejected by this kernel.
        guard protection >= 0, protection <= 7, protection & 6 != 6 else { return nil }
        return protection & 6 != 0 ? protection | 1 : protection
    }

    private static func descriptor(_ physical: UInt64, protection: Int) -> UInt64 {
        var result = physical | 0xF07 | (UInt64(1) << 53) // Normal, AF, SH, nG, PXN.
        if protection != 0 {
            result |= 0x40 // EL0 access.
            if protection & 2 == 0 { result |= 0x80 } // Read-only.
        }
        if protection & 4 == 0 { result |= UInt64(1) << 54 }
        return result
    }

    private static func permissions(_ descriptor: UInt64) -> Int {
        if descriptor & 0x40 == 0 { return 0 }
        return 1 | (descriptor & 0x80 == 0 ? 2 : 0) | (descriptor & (1 << 54) == 0 ? 4 : 0)
    }

    private static func leaf(_ root: UInt64, _ address: UInt64, create: Bool = false) -> UnsafeMutablePointer<UInt64>? {
        guard userAddressValid(address, length: 1) else { return nil }
        let top = words(root)
        let userIndex = Int(address >> 30)
        if top[userIndex] & 1 == 0 {
            guard create, let table = allocatePage() else { return nil }
            top[userIndex] = table | 3
        }
        if top[userIndex] & 3 != 3 { return nil }
        let level2 = words(top[userIndex] & physicalMask)
        let index = Int((address >> 21) & 511)
        if level2[index] & 1 == 0 {
            guard create, let table = allocatePage() else { return nil }
            level2[index] = table | 3
        }
        if level2[index] & 3 != 3 { return nil }
        return words(level2[index] & physicalMask).advanced(by: Int((address >> 12) & 511))
    }

    // Visit resident descriptors only, never every page of a sparse reservation.
    private static func walkLeaves(_ root: UInt64, from: UInt64 = 0, to: UInt64 = userEnd,
                                   _ visit: (UInt64, UnsafeMutablePointer<UInt64>) -> Bool) -> Bool {
        if from >= to { return true }
        let top = words(root)
        for h in Int(from >> 30)...Int((to - 1) >> 30) where !reservedRootIndex(h) && top[h] & 3 == 3 {
            let second = words(top[h] & physicalMask)
            let base = UInt64(h) << 30
            for i in 0..<512 where second[i] & 3 == 3 {
                let block = base + UInt64(i) * 0x200000
                if block >= to || block + 0x200000 <= from { continue }
                let third = words(second[i] & physicalMask)
                for j in 0..<512 where third[j] != 0 {
                    let address = block + UInt64(j) * pageSize
                    if address >= from && address < to && !visit(address, third.advanced(by: j)) { return false }
                }
            }
        }
        return true
    }

    private static func allocateRegion(_ value: AnonymousRegion) -> Int32? {
        guard freeRegionHead >= 0 else { return nil }
        let index = freeRegionHead
        freeRegionHead = regions![Int(index)].next
        regions![Int(index)] = value
        freeRegions -= 1
        return index
    }

    private static func releaseRegion(_ index: Int32) {
        regions![Int(index)] = AnonymousRegion(next: freeRegionHead)
        freeRegionHead = index; freeRegions += 1
    }

    private static func insertRegion(_ slot: Int, _ index: Int32) {
        var previous: Int32 = -1, cursor = regionHeads![slot]
        while cursor >= 0 && regions![Int(cursor)].start < regions![Int(index)].start {
            previous = cursor; cursor = regions![Int(cursor)].next
        }
        regions![Int(index)].next = cursor
        if previous < 0 { regionHeads![slot] = index }
        else { regions![Int(previous)].next = index }
    }

    private static func coalesceRegions(_ slot: Int) {
        var cursor = regionHeads![slot]
        while cursor >= 0 {
            let value = regions![Int(cursor)]
            let next = value.next
            if next >= 0 && value.end == regions![Int(next)].start
                && value.protection == regions![Int(next)].protection {
                regions![Int(cursor)].end = regions![Int(next)].end
                regions![Int(cursor)].next = regions![Int(next)].next
                releaseRegion(next)
            } else { cursor = next }
        }
    }

    private static func containingRegion(_ root: UInt64, _ address: UInt64) -> Int32? {
        guard let slot = rootSlot(root) else { return nil }
        var index = regionHeads![slot]
        while index >= 0 {
            let value = regions![Int(index)]
            if address >= value.start && address < value.end { return index }
            index = value.next
        }
        return nil
    }

    private static func splitRegion(_ index: Int32, at: UInt64) {
        let old = regions![Int(index)]
        if at <= old.start || at >= old.end { return }
        guard let right = allocateRegion(AnonymousRegion(start: at, end: old.end,
            protection: old.protection, next: old.next)) else { panic("missing preflight region slot") }
        regions![Int(index)].end = at; regions![Int(index)].next = right
    }

    static func isRangeFree(root: UInt64, address: UInt64, length: UInt64) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), length > 0, rangeValid(address, length, aligned: true), let slot = rootSlot(root) else { return false }
        var index = regionHeads![slot]
        let end = address + length
        while index >= 0 {
            let value = regions![Int(index)]
            if value.start < end && value.end > address { return false }
            index = value.next
        }
        return walkLeaves(root, from: address, to: end) { _, _ in false }
    }

    static func findFreeRange(root: UInt64, hint: UInt64, length: UInt64) -> UInt64? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), let slot = rootSlot(root), length > 0,
              length & 4095 == 0, length < userEnd - 0x110000000 else { return nil }
        var candidate = hint & ~UInt64(4095)
        if !userAddressValid(candidate, length: length) { candidate = 0x110000000 }
        var wrapped = false
        while true {
            if candidate >= userEnd || length > userEnd - candidate {
                if wrapped { return nil }
                candidate = 0x110000000; wrapped = true
            }
            let end = candidate + length
            if candidate < mmioEnd && end > mmioStart { candidate = mmioEnd; continue }
            if candidate < kernelRAMEnd && end > kernelRAMStart { candidate = kernelRAMEnd; continue }
            if externalArchiveEnabled && candidate < archiveEnd && end > archiveStart { candidate = archiveEnd; continue }
            var after = candidate
            var index = regionHeads![slot]
            while index >= 0 {
                let value = regions![Int(index)]
                if value.start < end && value.end > candidate { after = max(after, value.end) }
                index = value.next
            }
            if after == candidate {
                _ = walkLeaves(root, from: candidate, to: end) { address, _ in
                    after = address + pageSize
                    return false
                }
            }
            if after == candidate { return candidate }
            candidate = after
        }
    }

    private static func pruneTables(_ root: UInt64) {
        let top = words(root)
        for h in 0..<512 where !reservedRootIndex(h) && top[h] & 3 == 3 {
            let level2PA = top[h] & physicalMask
            let level2 = words(level2PA)
            var tablesRemain = false
            for i in 0..<512 where level2[i] != 0 {
                if level2[i] & 3 != 3 { tablesRemain = true; continue }
                let level3PA = level2[i] & physicalMask
                let level3 = words(level3PA)
                var leavesRemain = false
                for j in 0..<512 where level3[j] != 0 { leavesRemain = true; break }
                if leavesRemain { tablesRemain = true }
                else { level2[i] = 0; freePage(level3PA) }
            }
            if !tablesRemain { top[h] = 0; freePage(level2PA) }
        }
    }

    static func map(root: UInt64, address: UInt64, length: UInt64, protection: Int, shared: Bool = false) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), length > 0, rangeValid(address, length, aligned: true),
              let protection = normalizedProtection(protection) else { return false }
        // No existing mapping is modified if the requested range overlaps one.
        guard isRangeFree(root: root, address: address, length: length) else { return false }
        var offset: UInt64 = 0
        while offset < length {
            guard let entry = leaf(root, address + offset, create: true), let page = allocatePage() else {
                if offset > 0 { _ = unmap(root: root, address: address, length: offset) }
                pruneTables(root)
                arch_vm_flush()
                return false
            }
            entry.pointee = descriptor(page, protection: protection) | (shared ? sharedBit : 0)
            if shared { pages![Int((page - poolStart) / pageSize)].sharedAnonymous = true }
            offset += pageSize
        }
        arch_vm_flush()
        return true
    }

    static func mapAnonymous(root: UInt64, address: UInt64, length: UInt64, protection: Int,
                             fixed: Bool = false, noReplace: Bool = false, populate: Bool = false) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), length > 0, rangeValid(address, length, aligned: true),
              let protection = normalizedProtection(protection), let slot = rootSlot(root) else { return -22 }
        if populate && fixed { return -95 }
        let free = isRangeFree(root: root, address: address, length: length)
        if !free && (!fixed || noReplace) { return -17 }
        // Reserve metadata before replacing any prior map. unmap needs at most
        // one additional interval when a cut lies strictly inside a mapping.
        var extra = 1
        if fixed {
            var index = regionHeads![slot]
            while index >= 0 {
                let value = regions![Int(index)]
                if value.start < address && value.end > address + length { extra += 1 }
                index = value.next
            }
        }
        if freeRegions < extra { return -12 }
        guard let index = allocateRegion(AnonymousRegion(start: address, end: address + length,
            protection: Int32(protection))) else { return -12 }
        if fixed && !unmap(root: root, address: address, length: length) { releaseRegion(index); return -12 }
        if populate && !map(root: root, address: address, length: length, protection: protection) {
            releaseRegion(index); return -12
        }
        insertRegion(slot, index)
        coalesceRegions(slot)
        return 0
    }

    private static func dropLeaf(_ entry: UnsafeMutablePointer<UInt64>) {
        let physical = entry.pointee & physicalMask
        let file = pages![Int((physical - poolStart) / pageSize)]
        entry.pointee = 0
        arch_vm_flush() // Retire stale translations before a physical frame is reused.
        freePage(physical)
        if file.fileNode >= 0 { POSIXVFS.releaseMemoryMapping(node: Int(file.fileNode), page: Int(file.fileIndex)) }
    }

    static func unmap(root: UInt64, address: UInt64, length: UInt64, preserveTables: Bool = false) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), length > 0, rangeValid(address, length, aligned: true),
              let slot = rootSlot(root) else { return false }
        let end = address + length
        var extra = 0, cursor = regionHeads![slot]
        while cursor >= 0 {
            let value = regions![Int(cursor)]
            if value.start < address && value.end > end { extra += 1 }
            cursor = value.next
        }
        if freeRegions < extra || freeFileMappings < fileMappingSplits(slot, address, end) { return false }
        var previous: Int32 = -1
        cursor = regionHeads![slot]
        while cursor >= 0 {
            let value = regions![Int(cursor)]
            let next = value.next
            if value.start < end && value.end > address {
                if value.start >= address && value.end <= end {
                    if previous < 0 { regionHeads![slot] = next }
                    else { regions![Int(previous)].next = next }
                    releaseRegion(cursor); cursor = next; continue
                }
                if value.start < address && value.end > end {
                    guard let right = allocateRegion(AnonymousRegion(start: end, end: value.end,
                        protection: value.protection, next: next)) else { panic("missing unmap split") }
                    regions![Int(cursor)].end = address
                    regions![Int(cursor)].next = right
                    previous = right; cursor = next; continue
                }
                if value.start < address { regions![Int(cursor)].end = address }
                else { regions![Int(cursor)].start = end }
            }
            previous = cursor; cursor = next
        }
        _ = walkLeaves(root, from: address, to: end) { _, entry in dropLeaf(entry); return true }
        unmapFileMappings(slot, address, end)
        coalesceRegions(slot)
        if !preserveTables { pruneTables(root) }
        arch_vm_flush()
        return true
    }

    private static func mappedRange(_ root: UInt64, _ address: UInt64, _ length: UInt64,
                                     access: Int = 0) -> Bool {
        var at = address
        let end = address + length
        while at < end {
            if let region = containingRegion(root, at) {
                let value = regions![Int(region)]
                if access != 0 && Int(value.protection) & access == 0 { return false }
                at = min(end, value.end)
            } else {
                guard let entry = leaf(root, at), entry.pointee != 0 else { return false }
                if access != 0 && (entry.pointee & 1 == 0 || permissions(entry.pointee) & access == 0) { return false }
                at = (at & ~UInt64(4095)) + pageSize
            }
        }
        return true
    }

    private static func immutablePrivateAlias(_ value: UInt64) -> Bool {
        if value & (fileBit | sharedBit) != fileBit || permissions(value) & 2 != 0 { return false }
        let page = pages![Int(((value & physicalMask) - poolStart) / pageSize)]
        if !page.backing || page.fileNode < 0 { return false }
        let node = POSIXVFS.nodes![Int(page.fileNode)]
        return node.kind == 1 && node.borrowedData && node.readOnly
    }

    static func protect(root: UInt64, address: UInt64, length: UInt64, protection: Int) -> Bool {
        protectStatus(root: root, address: address, length: length, protection: protection) == 0
    }

    static func protectStatus(root: UInt64, address: UInt64, length: UInt64, protection: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), length > 0, rangeValid(address, length, aligned: true),
              let protection = normalizedProtection(protection), let slot = rootSlot(root) else { return -22 }
        guard mappedRange(root, address, length) else { return -12 }
        let end = address + length
        var writable = true, copyCount = 0
        _ = walkLeaves(root, from: address, to: end) { _, entry in
            if entry.pointee & deviceBit != 0 && (protection & 4 != 0
                || (protection & 2 != 0 && entry.pointee & mayWriteBit == 0)) {
                writable = false; return false
            }
            if protection & 2 != 0 && entry.pointee & (fileBit | sharedBit) == (fileBit | sharedBit)
                && entry.pointee & mayWriteBit == 0 { writable = false; return false }
            if protection & 4 != 0 && entry.pointee & fileBit != 0 && entry.pointee & mayExecuteBit == 0 {
                writable = false; return false
            }
            if protection & 2 != 0 && immutablePrivateAlias(entry.pointee) { copyCount += 1 }
            return true
        }
        if !writable { return -13 }
        var extra = 0, cursor = regionHeads![slot]
        while cursor >= 0 {
            let value = regions![Int(cursor)]
            if value.start < address && value.end > address { extra += 1 }
            if value.start < end && value.end > end { extra += 1 }
            cursor = value.next
        }
        if freeRegions < extra { return -12 }

        // A private immutable alias can gain WRITE only after every affected
        // page has its own copy. Prepare the entire operation before touching
        // VMA splits, page permissions, inode references or existing data.
        var copies: UnsafeMutablePointer<PrivateFileCopy>? = nil
        var preparedCopies = 0, copiesCommitted = false
        if copyCount != 0 {
            guard let storage = Heap.allocate(byteCount: MemoryLayout<PrivateFileCopy>.stride * copyCount) else { return -12 }
            copies = storage.bindMemory(to: PrivateFileCopy.self, capacity: copyCount)
            copies!.initialize(repeating: PrivateFileCopy(), count: copyCount)
        }
        defer {
            if let copies {
                if !copiesCommitted {
                    for index in 0..<preparedCopies { freePage(copies[index].physical) }
                }
                copies.deinitialize(count: copyCount)
                Heap.deallocate(UnsafeMutableRawPointer(copies))
            }
        }
        if copyCount != 0 {
            let prepared = walkLeaves(root, from: address, to: end) { at, entry in
                if !immutablePrivateAlias(entry.pointee) { return true }
                guard let physical = allocatePage() else { return false }
                raw(physical).copyMemory(from: UnsafeRawPointer(raw(entry.pointee & physicalMask)), byteCount: Int(pageSize))
                copies![preparedCopies] = PrivateFileCopy(address: at, physical: physical)
                preparedCopies += 1
                return true
            }
            if !prepared { return -12 }
            if preparedCopies != copyCount { panic("private protection plan changed") }
        }
        cursor = regionHeads![slot]
        while cursor >= 0 {
            splitRegion(cursor, at: address)
            splitRegion(cursor, at: end)
            let value = regions![Int(cursor)]
            if value.start >= address && value.end <= end { regions![Int(cursor)].protection = Int32(protection) }
            cursor = value.next
        }
        coalesceRegions(slot)
        // Break-before-make retains PA in invalid entries while changing access.
        _ = walkLeaves(root, from: address, to: end) { _, entry in
            if entry.pointee & 1 != 0 { entry.pointee |= 1 << 57 }
            entry.pointee &= ~UInt64(1)
            return true
        }
        arch_vm_flush()
        var appliedCopies = 0
        _ = walkLeaves(root, from: address, to: end) { at, entry in
            var physical = entry.pointee & physicalMask
            let valid = entry.pointee & (1 << 57) != 0
            if let copies, appliedCopies < preparedCopies, copies[appliedCopies].address == at {
                let original = pages![Int((physical - poolStart) / pageSize)]
                let copied = copies[appliedCopies].physical
                let index = Int((copied - poolStart) / pageSize)
                pages![index].fileNode = original.fileNode
                pages![index].fileIndex = original.fileIndex
                // The leaf keeps its existing inode/cache mapping reference.
                // Only its physical alias moves to the new private frame.
                freePage(physical)
                physical = copied
                appliedCopies += 1
            }
            if protection & 2 != 0 && entry.pointee & (fileBit | sharedBit) == (fileBit | sharedBit) {
                POSIXVFS.clearPrivilegesAfterWrite(node: Int(pages![Int((physical - poolStart) / pageSize)].fileNode))
            }
            entry.pointee = descriptor(physical, protection: protection) | (entry.pointee & mappingBits)
            if !valid { entry.pointee &= ~UInt64(1) }
            if protection & 4 != 0 { arch_sync_icache(physical, pageSize) }
            return true
        }
        arch_vm_flush()
        if appliedCopies != preparedCopies { panic("private protection commit changed") }
        copiesCommitted = true
        if let copies {
            for index in 0..<preparedCopies {
                let page = pages![Int((copies[index].physical - poolStart) / pageSize)]
                POSIXVFS.discardUnusedImmutableRegularPage(node: Int(page.fileNode), page: Int(page.fileIndex))
            }
        }
        return 0
    }

    static func handleDemandFault(root: UInt64, address: UInt64, access: Int) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), let region = containingRegion(root, address),
              access == 1 || access == 2 || access == 4,
              Int(regions![Int(region)].protection) & access != 0 else { return false }
        if let entry = leaf(root, address), entry.pointee != 0 { return false }
        guard let entry = leaf(root, address, create: true), let physical = allocatePage() else {
            pruneTables(root); arch_vm_flush(); return false
        }
        let protection = Int(regions![Int(region)].protection)
        entry.pointee = descriptor(physical, protection: protection)
        if protection & 4 != 0 { arch_sync_icache(physical, pageSize) }
        arch_vm_flush()
        return true
    }

    static func advise(root: UInt64, address: UInt64, length: UInt64, advice: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), rangeValid(address, length, aligned: true) else { return -22 }
        if length == 0 { return 0 }
        if !mappedRange(root, address, length) { return -12 }
        // These are access-pattern hints. This kernel has no read-ahead or swap
        // policy to change; the mapped-range validation is still observable.
        if advice == 0 || advice == 1 || advice == 2 { return 0 }
        if advice != 4 && advice != 8 { return -22 }
        var cursor = address
        let end = address + length
        while cursor < end {
            guard let region = containingRegion(root, cursor) else { return -22 }
            cursor = min(end, regions![Int(region)].end)
        }
        // Immediate reclamation is permitted by MADV_FREE. DONTNEED also makes
        // subsequent accesses observe zero, while retaining virtual ownership.
        _ = walkLeaves(root, from: address, to: end) { _, entry in dropLeaf(entry); return true }
        pruneTables(root); arch_vm_flush()
        return 0
    }

    static func mincore(root: UInt64, address: UInt64, length: UInt64,
                        buffer: UnsafeMutableRawPointer, capacity: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), rangeValid(address, length, aligned: true) else { return -22 }
        if capacity < 0 || UInt64(capacity) < length / pageSize { return -14 }
        if !mappedRange(root, address, length) { return -12 }
        var at = address, index = 0
        while at < address + length {
            let present = leaf(root, at).map { $0.pointee & 1 != 0 } ?? false
            buffer.storeBytes(of: UInt8(present ? 1 : 0), toByteOffset: index, as: UInt8.self)
            at += pageSize; index += 1
        }
        return 0
    }

    // RAM-backed files have no device writeback queue. Synchronous and async
    // requests both publish their shared cached bytes to the ordinary file
    // image before returning; anonymous and private mappings need no writeback.
    static func synchronize(root: UInt64, address: UInt64, length: UInt64, flags: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), address & (pageSize - 1) == 0,
              flags & ~7 == 0, flags & 5 != 5, length <= userEnd - (pageSize - 1) else { return -22 }
        if length == 0 { return 0 }
        let amount = (length + pageSize - 1) & ~(pageSize - 1)
        guard rangeValid(address, amount, aligned: true) else { return -22 }
        guard mappedRange(root, address, amount) else { return -12 }
        _ = walkLeaves(root, from: address, to: address + amount) { _, entry in
            let value = entry.pointee
            if value & (fileBit | sharedBit) == (fileBit | sharedBit) {
                let page = pages![Int(((value & physicalMask) - poolStart) / pageSize)]
                POSIXVFS.synchronizeRegularMappings(node: Int(page.fileNode),
                    offset: Int(page.fileIndex) * Int(pageSize), count: Int(pageSize))
            }
            return true
        }
        return 0
    }

    static func residentPages(root: UInt64) -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root) else { return 0 }
        var count: UInt64 = 0
        _ = walkLeaves(root) { _, entry in
            if entry.pointee & 1 != 0 { count += 1 }
            return true
        }
        return count
    }

    static func sharedMemoryPages() -> UInt64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let pages else { return 0 }
        var count: UInt64 = 0
        for i in 0..<pageCount where pages[i].references != 0 {
            let page = pages[i]
            if page.sharedAnonymous || (page.backing && page.fileNode >= 0
                && POSIXVFS.nodes?[Int(page.fileNode)].kind == 10) { count += 1 }
        }
        return count
    }

    // Ordered logical mappings for /proc views. Lazy anonymous reservations are
    // represented once; their present frames are not emitted a second time.
    @discardableResult
    static func visitMappings(root: UInt64,
        _ visit: (UInt64, UInt64, Int, Bool, Int, UInt64) -> Bool) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), let slot = rootSlot(root) else { return false }
        var cursor = regionHeads![slot]
        var lastAnonymousEnd: UInt64 = 0
        var first: UInt64 = 0, last: UInt64 = 0, offset: UInt64 = 0
        var protection = 0, node = -1
        var shared = false, pending = false
        func append(_ start: UInt64, _ end: UInt64, _ prot: Int, _ share: Bool, _ inode: Int, _ fileOffset: UInt64) -> Bool {
            if pending && start == last && protection == prot && shared == share && node == inode
                && (inode < 0 || fileOffset == offset + start - first) { last = end; return true }
            if pending && !visit(first, last, protection, shared, node, offset) { return false }
            first = start; last = end; protection = prot; shared = share; node = inode; offset = fileOffset; pending = true
            return true
        }
        let okay = walkLeaves(root) { address, entry in
            while cursor >= 0 && regions![Int(cursor)].start <= address {
                let value = regions![Int(cursor)]; cursor = value.next
                lastAnonymousEnd = value.end
                if !append(value.start, value.end, Int(value.protection), false, -1, 0) { return false }
            }
            // Leaves and the disjoint anonymous intervals are both ordered.
            // The cursor consumed every interval beginning at/before address;
            // only the last consumed interval can contain this resident leaf.
            if address < lastAnonymousEnd { return true }
            let value = entry.pointee
            let page = pages![Int(((value & physicalMask) - poolStart) / pageSize)]
            return append(address, address + pageSize, permissions(value), value & sharedBit != 0,
                Int(page.fileNode), page.fileNode >= 0 ? UInt64(page.fileIndex) * pageSize : 0)
        }
        if !okay { return false }
        while cursor >= 0 {
            let value = regions![Int(cursor)]; cursor = value.next
            if !append(value.start, value.end, Int(value.protection), false, -1, 0) { return false }
        }
        return !pending || visit(first, last, protection, shared, node, offset)
    }

    static func virtualBytes(root: UInt64) -> UInt64 {
        var total: UInt64 = 0
        visitMappings(root: root) { start, end, _, _, _, _ in total += end - start; return true }
        return total
    }

    static func isMapped(root: UInt64, address: UInt64) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root) else { return false }
        if containingRegion(root, address) != nil { return true }
        return leaf(root, address).map { $0.pointee != 0 } ?? false
    }

    static func validate(root: UInt64, address: UInt64, length: UInt64, write: Bool = false) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if length == 0 { return true }
        guard privateRoot(root), rangeValid(address, length, aligned: false) else { return false }
        let access = write ? 2 : 1
        // Check all permissions before committing any missing frame or copying
        // bytes. Invalid cross-page arguments cannot partially modify output.
        guard mappedRange(root, address, length, access: access) else { return false }
        var at = address
        let end = address + length
        while at < end {
            if leaf(root, at).map({ $0.pointee == 0 }) ?? true {
                if !handleDemandFault(root: root, address: at, access: access) { return false }
            }
            guard let entry = leaf(root, at), entry.pointee & 1 != 0 else { return false }
            let protection = permissions(entry.pointee)
            if protection & (write ? 2 : 1) == 0 { return false }
            at = (at & ~(pageSize - 1)) + pageSize
        }
        return true
    }

    static func validateExecutable(root: UInt64, address: UInt64) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root) else { return false }
        if leaf(root, address).map({ $0.pointee == 0 }) ?? true {
            if !handleDemandFault(root: root, address: address, access: 4) { return false }
        }
        guard let entry = leaf(root, address), entry.pointee & 1 != 0 else { return false }
        return permissions(entry.pointee) & 4 != 0
    }

    static func translate(root: UInt64, address: UInt64, write: Bool = false) -> UInt64? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard validate(root: root, address: address, length: 1, write: write), let entry = leaf(root, address) else { return nil }
        return (entry.pointee & physicalMask) + (address & (pageSize - 1))
    }

    static func copyIn(root: UInt64, user: UInt64, kernel: UnsafeMutableRawPointer, count: Int) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard count >= 0, validate(root: root, address: user, length: UInt64(count)) else { return false }
        var copied = 0
        while copied < count {
            let address = user + UInt64(copied)
            let amount = min(count - copied, Int(pageSize - (address & (pageSize - 1))))
            let physical = (leaf(root, address)!.pointee & physicalMask) + (address & (pageSize - 1))
            kernel.advanced(by: copied).copyMemory(from: UnsafeRawPointer(raw(physical)), byteCount: amount)
            copied += amount
        }
        return true
    }

    static func copyOut(root: UInt64, kernel: UnsafeRawPointer, user: UInt64, count: Int) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard count >= 0, validate(root: root, address: user, length: UInt64(count), write: true) else { return false }
        return load(root: root, kernel: kernel, user: user, count: count)
    }

    // Trusted ELF-loading primitive: requires mapped user pages, but can fill RX
    // pages via their privileged identity aliases before execution begins.
    static func load(root: UInt64, kernel: UnsafeRawPointer, user: UInt64, count: Int) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard count >= 0 else { return false }
        if count == 0 { return true }
        guard privateRoot(root), rangeValid(user, UInt64(count), aligned: false) else { return false }
        var check = user
        while check < user + UInt64(count) {
            guard let entry = leaf(root, check), entry.pointee & 1 != 0 else { return false }
            check = (check & ~(pageSize - 1)) + pageSize
        }
        var copied = 0
        while copied < count {
            let address = user + UInt64(copied)
            let amount = min(count - copied, Int(pageSize - (address & (pageSize - 1))))
            let entry = leaf(root, address)!.pointee
            let physical = (entry & physicalMask) + (address & (pageSize - 1))
            raw(physical).copyMemory(from: kernel.advanced(by: copied), byteCount: amount)
            if permissions(entry) & 4 != 0 { arch_sync_icache(physical, UInt64(amount)) }
            copied += amount
        }
        return true
    }

    private static func retainPage(_ physical: UInt64) {
        let index = Int((physical - poolStart) / pageSize)
        guard physical >= poolStart, physical < poolEnd, bitmap![index] == 1,
              pages![index].references > 0, pages![index].references < UInt32.max else { panic("invalid page retain") }
        pages![index].references += 1
    }

    static func allocateFilePage(node: Int, index: Int) -> UInt64? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let physical = allocatePage() else { return nil }
        let slot = Int((physical - poolStart) / pageSize)
        pages![slot].fileNode = Int32(node)
        pages![slot].fileIndex = UInt32(index)
        pages![slot].backing = true
        return physical
    }

    static func releaseFilePage(_ physical: UInt64) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        freePage(physical)
    }

    static func pageReferences(_ physical: UInt64) -> UInt32 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        return pages![Int((physical - poolStart) / pageSize)].references
    }

    static func unaliasedFileBacking(_ physical: UInt64, node: Int, index: Int) -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard physical >= poolStart, physical < poolEnd, physical & (pageSize - 1) == 0,
              index >= 0, UInt64(index) <= UInt64(UInt32.max) else { return false }
        let page = pages![Int((physical - poolStart) / pageSize)]
        return page.references == 1 && page.backing && page.fileNode == Int32(node)
            && page.fileIndex == UInt32(index)
    }

    // Drivers keep one owner reference; every user mapping and forked alias
    // holds another. These are real pool pages, never arbitrary physical RAM.
    static func allocateSharedPage() -> UInt64? {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let physical = allocatePage() else { return nil }
        pages![Int((physical - poolStart) / pageSize)].sharedAnonymous = true
        return physical
    }

    static func releaseSharedPage(_ physical: UInt64) {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        freePage(physical)
    }

    static func mapSharedPages(root: UInt64, address: UInt64,
                               pages physicalPages: UnsafePointer<UInt64>, count: Int,
                               protection: Int, mayWrite: Bool, location: VFSLocation? = nil) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard privateRoot(root), count > 0, count <= pageCount,
              let protection = normalizedProtection(protection),
              rangeValid(address, UInt64(count) * pageSize, aligned: true) else { return -22 }
        if protection & 4 != 0 || (protection & 2 != 0 && !mayWrite) { return -13 }
        let length = UInt64(count) * pageSize
        if !isRangeFree(root: root, address: address, length: length) { return -17 }
        for index in 0..<count {
            let physical = physicalPages[index]
            guard physical >= poolStart, physical < poolEnd, physical & (pageSize - 1) == 0 else { return -22 }
            let page = pages![Int((physical - poolStart) / pageSize)]
            if page.references == 0 || page.fileNode >= 0 || !page.sharedAnonymous { return -22 }
        }
        if let location {
            guard location.node >= 0, location.node < Int32(POSIXVFS.maximumNodes),
                  POSIXVFS.nodes![Int(location.node)].kind != 0,
                  let slot = rootSlot(root) else { return -22 }
            guard let mapping = allocateFileMapping(FileMapping(start: address, end: address + length,
                location: location, ownsNode: true)) else { return -12 }
            insertFileMapping(slot, mapping)
        }
        for index in 0..<count {
            guard let entry = leaf(root, address + UInt64(index) * pageSize, create: true) else {
                _ = unmap(root: root, address: address, length: length)
                pruneTables(root); arch_vm_flush(); return -12
            }
            let physical = physicalPages[index]
            retainPage(physical)
            entry.pointee = descriptor(physical, protection: protection) | sharedBit | deviceBit
                | (mayWrite ? mayWriteBit : 0)
        }
        arch_vm_flush()
        return 0
    }

    // Build replacement leaves in a temporary root, then allocate every target
    // page table before removing old mappings. Commit performs no allocations.
    // Invalid input or ENOMEM leaves the old bytes, permissions and leases live.
    private static func replaceFile(root: UInt64, address: UInt64, length: UInt64, protection: Int,
                                    node: Int, offset: UInt64, shared: Bool, mayWrite: Bool,
                                    mayExecute: Bool, location: VFSLocation) -> Int64 {
        guard let destinationSlot = rootSlot(root), let staging = create(),
              let stagingSlot = rootSlot(staging) else { return -12 }
        var committed = false
        defer {
            destroy(root: staging)
            if !committed {
                pruneTables(root)
                POSIXVFS.discardUnusedMemoryPages(node: node)
            }
        }
        let prepared = mapFile(root: staging, address: address, length: length, protection: protection,
            node: node, offset: offset, shared: shared, mayWrite: mayWrite, mayExecute: mayExecute,
            location: location)
        if prepared < 0 { return prepared }
        var cursor: UInt64 = 0
        while cursor < length {
            if leaf(root, address + cursor, create: true) == nil { return -12 }
            cursor += pageSize
        }
        if !unmap(root: root, address: address, length: length, preserveTables: true) { return -12 }
        cursor = 0
        while cursor < length {
            guard let source = leaf(staging, address + cursor), let target = leaf(root, address + cursor),
                  source.pointee != 0, target.pointee == 0 else { panic("file replacement lost preflight page table") }
            target.pointee = source.pointee; source.pointee = 0
            cursor += pageSize
        }
        let mapping = fileMappingHeads![stagingSlot]
        if mapping < 0 || fileMappings![Int(mapping)].next >= 0 { panic("file replacement lost mapping lease") }
        fileMappingHeads![stagingSlot] = -1
        insertFileMapping(destinationSlot, mapping)
        committed = true
        arch_vm_flush()
        return 0
    }

    // Immutable boot archives already have a permanent read-only byte image.
    // A private mapping needs only its own user frame: constructing a second
    // physical cache frame would double residency without adding coherence.
    // Keep the regular mapping's inode/cache metadata and mount lease, so EOF,
    // mprotect, fork, fixed-map rollback and final teardown retain one policy.
    private static func populatePrivateFilePage(_ physical: UInt64, node: Int, index: Int) -> Bool {
        let regular = POSIXVFS.nodes![node].kind == 1
        if regular && POSIXVFS.nodes![node].borrowedData && POSIXVFS.nodes![node].readOnly {
            let start = index * Int(pageSize)
            let size = POSIXVFS.nodes![node].size
            var copied = 0
            if start < size {
                guard let data = POSIXVFS.nodes![node].data else { return false }
                copied = min(Int(pageSize), size - start)
                raw(physical).copyMemory(from: UnsafeRawPointer(data.advanced(by: start)), byteCount: copied)
            }
            if copied < Int(pageSize) {
                raw(physical).advanced(by: copied).initializeMemory(as: UInt8.self,
                    repeating: 0, count: Int(pageSize) - copied)
            }
            return true
        }
        let backing = POSIXVFS.memoryBackingPage(node: node, page: index, allocate: regular)
        if regular && backing == nil { return false }
        if let backing {
            raw(physical).copyMemory(from: UnsafeRawPointer(raw(backing)), byteCount: Int(pageSize))
        }
        return true
    }

    static func mapFile(root: UInt64, address: UInt64, length: UInt64, protection: Int,
                        node: Int, offset fileOffset: UInt64, shared: Bool, mayWrite: Bool,
                        mayExecute: Bool = true, location: VFSLocation,
                        fixed: Bool = false, noReplace: Bool = false) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), length > 0, rangeValid(address, length, aligned: true),
              fileOffset & (pageSize - 1) == 0, let protection = normalizedProtection(protection),
              let slot = rootSlot(root), location.node == Int32(node) else { return -22 }
        if !isRangeFree(root: root, address: address, length: length) {
            if !fixed || noReplace { return -17 }
            return replaceFile(root: root, address: address, length: length, protection: protection,
                node: node, offset: fileOffset, shared: shared, mayWrite: mayWrite,
                mayExecute: mayExecute, location: location)
        }
        guard let mapping = allocateFileMapping(FileMapping(start: address, end: address + length,
            location: location)) else { return -12 }
        insertFileMapping(slot, mapping)
        var offset: UInt64 = 0
        while offset < length {
            guard let entry = leaf(root, address + offset, create: true) else { break }
            let index = Int((fileOffset + offset) / pageSize)
            let physical: UInt64
            let immutablePrivate = !shared && protection & 2 == 0 && POSIXVFS.nodes![node].kind == 1
                && POSIXVFS.nodes![node].borrowedData && POSIXVFS.nodes![node].readOnly
            if shared || immutablePrivate {
                guard let backing = POSIXVFS.memoryBackingPage(node: node, page: index, allocate: true) else { break }
                physical = backing
                retainPage(physical)
            } else {
                guard let copied = allocatePage() else { break }
                physical = copied
                let slot = Int((physical - poolStart) / pageSize)
                pages![slot].fileNode = Int32(node)
                pages![slot].fileIndex = UInt32(index)
                if !populatePrivateFilePage(physical, node: node, index: index) { freePage(physical); break }
            }
            var value = descriptor(physical, protection: protection) | fileBit
            if shared { value |= sharedBit }
            if mayWrite { value |= mayWriteBit }
            if mayExecute { value |= mayExecuteBit }
            if fileOffset + offset >= UInt64(POSIXVFS.nodes![node].size) { value &= ~UInt64(1) }
            entry.pointee = value
            POSIXVFS.retainMemoryMapping(node: node)
            if protection & 4 != 0 { arch_sync_icache(physical, pageSize) }
            offset += pageSize
        }
        if offset != length {
            _ = unmap(root: root, address: address, length: length)
            pruneTables(root)
            POSIXVFS.discardUnusedMemoryPages(node: node)
            arch_vm_flush()
            return -12
        }
        arch_vm_flush()
        return 0
    }

    // mremap preserves an existing shared file mapping, including its original
    // inode, offset, rights and mount lease after every descriptor has closed.
    // This bounded implementation accepts one complete homogeneous interval;
    // private/anonymous/device mappings and destructive flag modes are explicit
    // unsupported cases. Preparing new aliases never removes the old mapping.
    static func remap(root: UInt64, address: UInt64, oldLength: UInt64,
                      newLength: UInt64, flags: UInt64, newAddress: UInt64 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if flags & ~UInt64(7) != 0 { return -22 }
        if flags & 6 != 0 && flags & 1 == 0 { return -22 }
        if flags & 6 != 0 { return -95 } // FIXED and DONTUNMAP have no transaction yet.
        // Linux ignores the fifth argument unless FIXED is requested.
        _ = newAddress
        guard privateRoot(root), address & (pageSize - 1) == 0,
              newLength > 0, newLength <= userEnd - minimumUserAddress,
              oldLength <= userEnd - minimumUserAddress,
              let slot = rootSlot(root) else { return -22 }
        if oldLength == 0 { return flags & 1 == 0 ? -22 : -95 }
        let oldSize = (oldLength + pageSize - 1) & ~(pageSize - 1)
        let newSize = (newLength + pageSize - 1) & ~(pageSize - 1)
        guard rangeValid(address, oldSize, aligned: true) else { return -22 }
        let oldEnd = address + oldSize

        var mappingIndex = fileMappingHeads![slot]
        while mappingIndex >= 0 {
            let value = fileMappings![Int(mappingIndex)]
            if value.end > address { break }
            mappingIndex = value.next
        }
        guard mappingIndex >= 0, fileMappings![Int(mappingIndex)].start <= address else {
            return isMapped(root: root, address: address) ? -95 : -14
        }
        let mapping = fileMappings![Int(mappingIndex)]
        if mapping.start != address || mapping.end != oldEnd || mapping.ownsNode { return -95 }
        let node = Int(mapping.location.node)
        guard node >= 0, node < POSIXVFS.maximumNodes else { return -14 }
        let regular = POSIXVFS.nodes![node].kind == 1
        if !regular && POSIXVFS.nodes![node].kind != 10 { return -95 }
        guard let first = leaf(root, address), first.pointee != 0 else { return -14 }
        let firstValue = first.pointee
        if firstValue & (fileBit | sharedBit) != (fileBit | sharedBit)
            || firstValue & deviceBit != 0 { return -95 }
        let firstPhysical = firstValue & physicalMask
        guard firstPhysical >= poolStart, firstPhysical < poolEnd else { return -14 }
        let firstPage = pages![Int((firstPhysical - poolStart) / pageSize)]
        guard firstPage.backing, firstPage.fileNode == Int32(node) else { return -14 }
        let fileOffset = UInt64(firstPage.fileIndex) * pageSize
        let maximum = UInt64(regular
            ? (POSIXVFS.nodes![node].borrowedData ? POSIXVFS.maximumBorrowedFileBytes : POSIXVFS.maximumFileBytes)
            : POSIXVFS.maximumMemoryFileBytes)
        if fileOffset > maximum || newSize > maximum - fileOffset { return -22 }
        let protection = permissions(firstValue)
        let rights = firstValue & mappingBits
        var offset: UInt64 = 0
        while offset < oldSize {
            guard let entry = leaf(root, address + offset), entry.pointee != 0 else { return -14 }
            let value = entry.pointee
            if value & mappingBits != rights || permissions(value) != protection { return -95 }
            let physical = value & physicalMask
            guard physical >= poolStart, physical < poolEnd else { return -14 }
            let page = pages![Int((physical - poolStart) / pageSize)]
            guard page.backing, page.fileNode == Int32(node),
                  UInt64(page.fileIndex) * pageSize == fileOffset + offset else { return -14 }
            offset += pageSize
        }

        if newSize == oldSize { return Int64(address) }
        if newSize < oldSize {
            // A suffix of this complete interval needs no metadata split.
            return unmap(root: root, address: address + newSize, length: oldSize - newSize)
                ? Int64(address) : -12
        }

        let inPlace = rangeValid(address, newSize, aligned: true)
            && isRangeFree(root: root, address: oldEnd, length: newSize - oldSize)
        let destination: UInt64
        if inPlace { destination = oldEnd }
        else {
            if flags & 1 == 0 { return -12 }
            guard let available = findFreeRange(root: root, hint: oldEnd, length: newSize) else { return -12 }
            destination = available
        }

        // Existing mapping rights survive FD closure, remounts and a later
        // FUTURE_WRITE seal. mremap does not reopen the file or grant new rights.
        if regular {
            let prepared = POSIXVFS.beginRegularMapping(node: node,
                pages: Int((fileOffset + newSize) / pageSize))
            if prepared < 0 { return prepared }
        }
        var committed = false
        defer { if regular { POSIXVFS.completeRegularMapping(node: node, success: committed) } }
        let result = mapFile(root: root, address: destination,
            length: inPlace ? newSize - oldSize : newSize, protection: protection,
            node: node, offset: inPlace ? fileOffset + oldSize : fileOffset,
            shared: true, mayWrite: rights & mayWriteBit != 0,
            mayExecute: rights & mayExecuteBit != 0, location: mapping.location)
        if result < 0 { return result }

        if inPlace {
            // mapFile temporarily owns the extension's path lease. Merge it
            // into the original record so another growth still sees one VMA.
            let extensionIndex = fileMappings![Int(mappingIndex)].next
            guard extensionIndex >= 0 else { panic("mremap extension lost interval") }
            let extensionMapping = fileMappings![Int(extensionIndex)]
            guard extensionMapping.start == oldEnd, extensionMapping.end == address + newSize,
                  extensionMapping.location == mapping.location else { panic("mremap extension changed interval") }
            fileMappings![Int(mappingIndex)].end = address + newSize
            fileMappings![Int(mappingIndex)].next = extensionMapping.next
            releaseFileMapping(extensionIndex)
            committed = true
            return Int64(address)
        }

        // Every destination leaf now owns the same backing frame and inode.
        // Removing this exact original interval cannot require an allocation.
        guard unmap(root: root, address: address, length: oldSize) else {
            _ = unmap(root: root, address: destination, length: newSize)
            return -12
        }
        committed = true
        return Int64(destination)
    }

    static func fileFault(root: UInt64, address: UInt64, access: Int = 1) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), let entry = leaf(root, address) else { return false }
        return entry.pointee & fileBit != 0 && entry.pointee & 1 == 0 && permissions(entry.pointee) & access != 0
    }

    static func permissionFault(root: UInt64, address: UInt64, access: Int) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root) else { return false }
        if let region = containingRegion(root, address) { return Int(regions![Int(region)].protection) & access == 0 }
        guard let entry = leaf(root, address) else { return false }
        return entry.pointee != 0 && permissions(entry.pointee) & access == 0
    }

    static func fileHasWritableMappings(node: Int) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let roots else { return false }
        var found = false
        for slot in 0..<rootCapacity where roots[slot] != 0 {
            _ = walkLeaves(roots[slot]) { _, entry in
                let value = entry.pointee
                if value & (fileBit | sharedBit | mayWriteBit) == (fileBit | sharedBit | mayWriteBit) {
                    let page = pages![Int(((value & physicalMask) - poolStart) / pageSize)]
                    if page.fileNode == Int32(node) { found = true; return false }
                }
                return true
            }
            if found { return true }
        }
        return false
    }

    // Preserve the virtual reservation beyond EOF, but revoke EL0 translations.
    // Retained backing frames permit growth to reconnect every alias coherently.
    static func resizeFileMappings(node: Int, oldLength: Int, length: Int) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let roots else { return }
        var changed = false
        for slot in 0..<rootCapacity where roots[slot] != 0 {
            var cursor = fileMappingHeads![slot]
            while cursor >= 0 {
                let mapping = fileMappings![Int(cursor)]
                cursor = mapping.next
                if mapping.location.node != Int32(node) { continue }
                // Intervals also retain beyond-EOF descriptors and private
                // copies. Visit only this inode's aliases, including forked
                // and split mappings; an unmapped file needs no page walk.
                _ = walkLeaves(roots[slot], from: mapping.start, to: mapping.end) { _, entry in
                    if entry.pointee & fileBit == 0 { return true }
                    let physical = entry.pointee & physicalMask
                    let page = pages![Int((physical - poolStart) / pageSize)]
                    if page.fileNode != Int32(node) { return true }
                    changed = true
                    let start = Int(page.fileIndex) * Int(pageSize)
                    if !page.backing && length < oldLength && start + Int(pageSize) > length {
                        let from = length > start ? length - start : 0
                        raw(physical).advanced(by: from).assumingMemoryBound(to: UInt8.self)
                            .initialize(repeating: 0, count: Int(pageSize) - from)
                    }
                    if start >= length { entry.pointee &= ~UInt64(1) }
                    else {
                        if !page.backing && entry.pointee & 1 == 0 {
                            _ = populatePrivateFilePage(physical, node: node, index: Int(page.fileIndex))
                        }
                        entry.pointee |= 1
                    }
                    if permissions(entry.pointee) & 4 != 0 { arch_sync_icache(physical, pageSize) }
                    return true
                }
            }
        }
        if changed { arch_vm_flush() }
    }

    static func clone(root: UInt64) -> UInt64? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), let sourceSlot = rootSlot(root), let destination = create(),
              let destinationSlot = rootSlot(destination) else { return nil }
        var cursor = regionHeads![sourceSlot]
        while cursor >= 0 {
            var value = regions![Int(cursor)]
            cursor = value.next
            value.next = -1
            guard let copy = allocateRegion(value) else { destroy(root: destination); return nil }
            insertRegion(destinationSlot, copy)
        }
        cursor = fileMappingHeads![sourceSlot]
        while cursor >= 0 {
            var value = fileMappings![Int(cursor)]
            cursor = value.next
            value.next = -1
            guard let copy = allocateFileMapping(value) else { destroy(root: destination); return nil }
            insertFileMapping(destinationSlot, copy)
        }
        let okay = walkLeaves(root) { address, sourceEntry in
            let source = sourceEntry.pointee
            guard let entry = leaf(destination, address, create: true) else { return false }
            let original = source & physicalMask
            let originalPage = pages![Int((original - poolStart) / pageSize)]
            let physical: UInt64
            if source & sharedBit != 0 || immutablePrivateAlias(source) { physical = original; retainPage(physical) }
            else {
                guard let copy = allocatePage() else { return false }
                physical = copy
                raw(physical).copyMemory(from: UnsafeRawPointer(raw(original)), byteCount: Int(pageSize))
                if originalPage.fileNode >= 0 {
                    let index = Int((physical - poolStart) / pageSize)
                    pages![index].fileNode = originalPage.fileNode
                    pages![index].fileIndex = originalPage.fileIndex
                }
            }
            entry.pointee = (source & ~physicalMask) | physical
            if originalPage.fileNode >= 0 { POSIXVFS.retainMemoryMapping(node: Int(originalPage.fileNode)) }
            if permissions(source) & 4 != 0 { arch_sync_icache(physical, pageSize) }
            return true
        }
        if !okay { destroy(root: destination); return nil }
        arch_vm_flush()
        return destination
    }

    static func destroy(root: UInt64) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard privateRoot(root), let slot = rootSlot(root), let activeRoots else { panic("invalid address space destruction") }
        let cpu = Int(arch_cpu_id())
        if cpu >= 0 && cpu < maximumCPUs && activeRoots[cpu] == root { activate(root: kernelRoot) }
        // A root must not be reclaimed while another CPU still has it installed.
        // The scheduler's address-space affinity guarantees this for process exit.
        for other in 0..<maximumCPUs where other != cpu && activeRoots[other] == root {
            panic("destroying address space active on another CPU")
        }
        _ = walkLeaves(root) { _, entry in dropLeaf(entry); return true }
        unmapFileMappings(slot, minimumUserAddress, userEnd)
        let top = words(root)
        for h in 0..<512 where !reservedRootIndex(h) && top[h] & 3 == 3 {
            let level2PA = top[h] & physicalMask
            let level2 = words(level2PA)
            for i in 0..<512 where level2[i] & 3 == 3 { freePage(level2[i] & physicalMask) }
            freePage(level2PA)
        }
        var cursor = regionHeads![slot]
        while cursor >= 0 {
            let next = regions![Int(cursor)].next
            releaseRegion(cursor); cursor = next
        }
        regionHeads![slot] = -1; roots![slot] = 0
        freePage(root)
        arch_vm_flush()
    }

    static func report() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        Console.write("mmu: page_size=4096 pool_pages="); Console.decimal(UInt64(pageCount)); Console.write(" used_pages="); Console.decimal(allocated)
        Console.write(" free_pages="); Console.decimal(UInt64(pageCount) - allocated); Console.put(10)
        Console.line("Kernel W^X / privileged mappings; low Linux ELF and 39-bit user VA; lazy anonymous maps, private fork copies / shared pages.")
    }

    static func selfTest() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let before = allocated
        guard let first = create() else { return false }
        let address = userBase + 0x200000
        var okay = map(root: first, address: address, length: pageSize * 2, protection: 3)
        for index in firstRAMRootIndex..<endRAMRootIndex {
            let start = UInt64(index) << 30
            let lastPage = start + 0x40000000 - pageSize
            okay = okay && words(first)[index] == words(kernelRoot)[index]
                && !userAddressValid(start, length: pageSize)
                && !userAddressValid(lastPage, length: pageSize)
                && !validate(root: first, address: lastPage, length: 1)
                && mapAnonymous(root: first, address: start, length: pageSize,
                    protection: 3, fixed: true) == -22
        }
        if externalArchiveEnabled {
            let archive = words(first)[archiveRootIndex]
            okay = okay && archive == words(kernelRoot)[archiveRootIndex]
                && archive == archiveStart | 0x0060000000000785
                && !userAddressValid(archiveStart, length: pageSize)
                && !userAddressValid(archiveEnd - pageSize, length: pageSize)
                && !validate(root: first, address: archiveStart, length: 1)
                && mapAnonymous(root: first, address: archiveStart, length: pageSize,
                    protection: 3, fixed: true) == -22
        }
        if let physical = translate(root: first, address: address, write: true) {
            raw(physical).storeBytes(of: UInt64(0x1122334455667788), as: UInt64.self)
        } else { okay = false }
        okay = okay && !map(root: first, address: address, length: pageSize, protection: 3)
        if let second = clone(root: first) {
            if let a = translate(root: first, address: address), let b = translate(root: second, address: address, write: true) {
                okay = okay && a != b && raw(b).load(as: UInt64.self) == 0x1122334455667788
                raw(b).storeBytes(of: UInt64(99), as: UInt64.self)
                okay = okay && raw(a).load(as: UInt64.self) == 0x1122334455667788
            } else { okay = false }
            destroy(root: second)
        } else { okay = false }
        okay = protect(root: first, address: address, length: pageSize, protection: 1) && okay
        okay = okay && validate(root: first, address: address, length: 8)
            && !validate(root: first, address: address, length: 8, write: true)
            && !validate(root: first, address: 0x40080000, length: 8)
        okay = protect(root: first, address: address, length: pageSize, protection: 0) && okay
        okay = okay && isMapped(root: first, address: address)
            && !validate(root: first, address: address, length: 1)
            && !protect(root: first, address: address, length: pageSize, protection: 7)
            && !validate(root: first, address: UInt64.max - 3, length: 8)
        okay = unmap(root: first, address: address, length: pageSize * 3) && okay
        destroy(root: first)
        return okay && allocated == before
    }
}
