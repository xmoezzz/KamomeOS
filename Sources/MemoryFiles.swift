// Anonymous RAM files and Linux sealing. A file owns its backing pages; every
// mapped leaf separately holds an inode reference, including reservations past
// EOF. SCM_RIGHTS owns ordinary OFDs, so queued transfers preserve these files.
private struct MemoryFile {
    var seals: UInt32
    var pages: UnsafeMutablePointer<UInt64>
    var name: UnsafeMutablePointer<UInt8>
    var nameLength: Int
}

extension POSIXVFS {
    private static let memoryPages = maximumMemoryFileBytes / 4096
    private static let sealSeal: UInt32 = 1
    private static let sealShrink: UInt32 = 2
    private static let sealGrow: UInt32 = 4
    private static let sealWrite: UInt32 = 8
    private static let sealFutureWrite: UInt32 = 16

    private static func memoryFile(_ node: Int) -> UnsafeMutablePointer<MemoryFile> {
        UnsafeMutableRawPointer(nodes![node].data!).assumingMemoryBound(to: MemoryFile.self)
    }

    static func memoryCreate(_ context: UnsafeMutablePointer<VFSContext>, name: UnsafePointer<UInt8>,
                             length: Int, flags: UInt32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if length < 0 || length > 249 || flags & ~UInt32(3) != 0 { return -22 }
        guard let fd = freeDescriptor(context) else { return -24 }
        let header = (MemoryLayout<MemoryFile>.stride + 15) & ~15
        guard let storage = Heap.allocate(byteCount: header + memoryPages * 8 + length + 1) else { return -12 }
        guard let node = allocateNode(kind: 10, mode: 0o100777, parent: 0) else { Heap.deallocate(storage); return -28 }
        let pages = storage.advanced(by: header).bindMemory(to: UInt64.self, capacity: memoryPages)
        pages.initialize(repeating: 0, count: memoryPages)
        let savedName = storage.advanced(by: header + memoryPages * 8).bindMemory(to: UInt8.self, capacity: length + 1)
        for i in 0..<length { savedName[i] = name[i] }
        savedName[length] = 0
        storage.bindMemory(to: MemoryFile.self, capacity: 1)
            .initialize(to: MemoryFile(seals: flags & 2 != 0 ? 0 : sealSeal, pages: pages,
                name: savedName, nameLength: length))
        nodes![node].data = storage.assumingMemoryBound(to: UInt8.self)
        nodes![node].links = 0
        guard let open = allocateDescription(node: node, flags: 2) else { freeNodeIfUnreferenced(node); return -23 }
        context.pointee.descriptors[fd] = VFSDescriptor(description: Int32(open), flags: flags & 1)
        return Int64(fd)
    }

    static func memoryName(node: Int) -> (UnsafePointer<UInt8>, Int)? {
        guard node >= 0, node < maximumNodes, nodes![node].kind == 10 else { return nil }
        let value = memoryFile(node).pointee
        return (UnsafePointer(value.name), value.nameLength)
    }

    static func destroyMemoryFile(node: Int) {
        let file = memoryFile(node)
        for i in 0..<memoryPages where file.pointee.pages[i] != 0 {
            VirtualMemory.releaseFilePage(file.pointee.pages[i])
        }
        file.pointee.pages.deinitialize(count: memoryPages)
        file.deinitialize(count: 1)
        // The VFS releases the header/page-vector allocation after this hook.
    }

    static func memoryBackingPage(node: Int, page: Int, allocate: Bool) -> UInt64? {
        if nodes![node].kind == 1 { return regularBackingPage(node: node, page: page, allocate: allocate) }
        guard page >= 0, page < memoryPages, nodes![node].kind == 10 else { return nil }
        let file = memoryFile(node)
        if file.pointee.pages[page] == 0 {
            guard allocate, let physical = VirtualMemory.allocateFilePage(node: node, index: page) else { return nil }
            file.pointee.pages[page] = physical
        }
        return file.pointee.pages[page]
    }

    static func retainMemoryMapping(node: Int) {
        if nodes![node].kind == 1 { retainRegularMapping(node: node) }
        else { nodes![node].references += 1 }
    }

    static func releaseMemoryMapping(node: Int, page: Int) {
        if nodes![node].kind == 1 { releaseRegularMapping(node: node, page: page); return }
        let file = memoryFile(node)
        if page * 4096 >= nodes![node].size {
            let physical = file.pointee.pages[page]
            if physical != 0 && VirtualMemory.pageReferences(physical) == 1 {
                file.pointee.pages[page] = 0
                VirtualMemory.releaseFilePage(physical)
            }
        }
        nodes![node].references -= 1
        freeNodeIfUnreferenced(node)
    }

    static func discardUnusedMemoryPages(node: Int) {
        if nodes![node].kind == 1 { discardUnusedRegularPages(node: node); return }
        let file = memoryFile(node)
        let first = (nodes![node].size + 4095) / 4096
        for i in first..<memoryPages {
            let physical = file.pointee.pages[i]
            if physical != 0 && VirtualMemory.pageReferences(physical) == 1 {
                file.pointee.pages[i] = 0
                VirtualMemory.releaseFilePage(physical)
            }
        }
    }

    private static func zeroMemoryRange(node: Int, from: Int, to: Int) {
        if from >= to { return }
        var offset = from
        while offset < to {
            let index = offset / 4096
            let inside = offset & 4095
            let amount = min(to - offset, 4096 - inside)
            if let physical = memoryBackingPage(node: node, page: index, allocate: false) {
                UnsafeMutablePointer<UInt8>(bitPattern: UInt(physical))!.advanced(by: inside)
                    .initialize(repeating: 0, count: amount)
            }
            offset += amount
        }
    }

    static func resizeMemoryFile(node: Int, length: Int) -> Int64 {
        if length < 0 { return -22 }
        if length > maximumMemoryFileBytes { return -27 }
        let file = memoryFile(node)
        let old = nodes![node].size
        if length < old && file.pointee.seals & sealShrink != 0 { return -1 }
        if length > old && file.pointee.seals & sealGrow != 0 { return -1 }
        if length == old { return 0 }
        if length > old {
            // Allocate the complete growth before changing size or visible data.
            for i in 0..<((length + 4095) / 4096) {
                if memoryBackingPage(node: node, page: i, allocate: true) == nil {
                    discardUnusedMemoryPages(node: node)
                    return -12
                }
            }
            zeroMemoryRange(node: node, from: old, to: length)
        } else {
            // Clear stale tail bytes even when an alias keeps a truncated page.
            zeroMemoryRange(node: node, from: length, to: maximumMemoryFileBytes)
        }
        nodes![node].size = length
        VirtualMemory.resizeFileMappings(node: node, oldLength: old, length: length)
        discardUnusedMemoryPages(node: node)
        nodes![node].modified = Clock.realtimeMilliseconds()
        nodes![node].changed = nodes![node].modified
        return 0
    }

    static func readMemoryFile(node: Int, buffer: UnsafeMutableRawPointer, count: Int, offset: Int64) -> Int64 {
        if offset < 0 { return -22 }
        if offset >= Int64(nodes![node].size) { return 0 }
        let amount = min(count, nodes![node].size - Int(offset))
        var copied = 0
        while copied < amount {
            let at = Int(offset) + copied
            let chunk = min(amount - copied, 4096 - (at & 4095))
            guard let physical = memoryBackingPage(node: node, page: at / 4096, allocate: false) else { panic("missing memfd backing page") }
            buffer.advanced(by: copied).copyMemory(from: UnsafeRawPointer(bitPattern: UInt(physical) + UInt(at & 4095))!, byteCount: chunk)
            copied += chunk
        }
        nodes![node].accessed = Clock.realtimeMilliseconds()
        return Int64(amount)
    }

    static func writeMemoryFile(node: Int, buffer: UnsafeRawPointer, count: Int, offset: Int64) -> Int64 {
        if offset < 0 { return -22 }
        if offset > Int64(maximumMemoryFileBytes) || count > maximumMemoryFileBytes - Int(offset) { return -27 }
        if memoryFile(node).pointee.seals & (sealWrite | sealFutureWrite) != 0 { return -1 }
        let end = Int(offset) + count
        if end > nodes![node].size {
            let result = resizeMemoryFile(node: node, length: end)
            if result < 0 { return result }
        }
        var copied = 0
        while copied < count {
            let at = Int(offset) + copied
            let chunk = min(count - copied, 4096 - (at & 4095))
            guard let physical = memoryBackingPage(node: node, page: at / 4096, allocate: false) else { panic("missing memfd backing page") }
            UnsafeMutableRawPointer(bitPattern: UInt(physical) + UInt(at & 4095))!
                .copyMemory(from: buffer.advanced(by: copied), byteCount: chunk)
            arch_sync_icache(physical, 4096)
            copied += chunk
        }
        nodes![node].modified = Clock.realtimeMilliseconds()
        nodes![node].changed = nodes![node].modified
        return Int64(count)
    }

    static func memorySeals(node: Int, command: Int32, argument: UInt64) -> Int64 {
        if nodes![node].kind != 10 { return -22 }
        let file = memoryFile(node)
        if command == 1034 { return Int64(file.pointee.seals) }
        if argument & ~UInt64(31) != 0 { return -22 }
        if file.pointee.seals & sealSeal != 0 { return -1 }
        if argument & UInt64(sealWrite) != 0 && file.pointee.seals & sealWrite == 0
            && VirtualMemory.fileHasWritableMappings(node: node) { return -16 }
        file.pointee.seals |= UInt32(argument)
        nodes![node].changed = Clock.realtimeMilliseconds()
        return 0
    }

    static func mapMemoryFile(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32,
                              root: UInt64, address: UInt64, length: UInt64, protection: Int,
                              offset: UInt64, shared: Bool, fixed: Bool = false, noReplace: Bool = false) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let node = Int(descriptions![open].node)
        let regular = nodes![node].kind == 1
        if !regular && nodes![node].kind != 10 { return -19 }
        if regular && shared && protection & 2 != 0 && nodes![node].executions != 0 { return -26 }
        if descriptions![open].flags & readWriteMask == 1 { return -13 }
        if shared && protection & 2 != 0 && descriptions![open].flags & readWriteMask != 2 { return -13 }
        if regular && shared && protection & 2 != 0
            && (nodes![node].readOnly || !Mounts.writable(Mounts.description(open))) { return -30 }
        if regular && protection & 4 != 0 && Mounts.flags(Mounts.description(open)) & Mounts.noExec != 0 { return -1 }
        let maximum = regular
            ? (nodes![node].borrowedData ? maximumBorrowedFileBytes : maximumFileBytes)
            : maximumMemoryFileBytes
        if offset & 4095 != 0 || offset > UInt64(maximum) || length > UInt64(maximum) - offset { return -22 }
        let sealed = !regular && memoryFile(node).pointee.seals & (sealWrite | sealFutureWrite) != 0
        if shared && protection & 2 != 0 && sealed { return -1 }
        let mayWrite = !shared || (!sealed && descriptions![open].flags & readWriteMask == 2
            && (!regular || (!nodes![node].readOnly && Mounts.writable(Mounts.description(open)))))
        if regular {
            let prepared = beginRegularMapping(node: node, pages: Int((offset + length) / 4096))
            if prepared < 0 { return prepared }
        }
        let result = VirtualMemory.mapFile(root: root, address: address, length: length,
            protection: protection, node: node, offset: offset, shared: shared, mayWrite: mayWrite,
            mayExecute: !regular || Mounts.flags(Mounts.description(open)) & Mounts.noExec == 0,
            location: Mounts.description(open), fixed: fixed, noReplace: noReplace)
        if regular { completeRegularMapping(node: node, success: result == 0) }
        if result == 0 && shared && protection & 2 != 0 { clearPrivilegesAfterWrite(node: node) }
        if result == 0 { nodes![node].accessed = Clock.realtimeMilliseconds() }
        return result
    }
}
