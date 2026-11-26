// Ordinary RAM files retain a contiguous byte image for the ELF loader. Mapped
// files additionally own a physical-page cache. Shared mappings point at those
// frames; VFS reads/resize/exec synchronize dirty cached bytes to the image, and
// VFS writes update cached frames. No cache exists for an unmapped ordinary file.
private struct RegularFileCache {
    var node: Int
    var pages: UnsafeMutablePointer<UInt64>
    var capacity: Int
    var mappings: Int = 0
    var next: UnsafeMutablePointer<RegularFileCache>? = nil
    var transaction = false
    var previousPages: UnsafeMutablePointer<UInt64>? = nil
    var previousCapacity: Int = 0
}

extension POSIXVFS {
    private static var regularCaches: UnsafeMutablePointer<RegularFileCache>? = nil

    private static func regularCache(_ node: Int) -> UnsafeMutablePointer<RegularFileCache>? {
        var cursor = regularCaches
        while let cache = cursor {
            if cache.pointee.node == node { return cache }
            cursor = cache.pointee.next
        }
        return nil
    }

    static func beginRegularMapping(node: Int, pages required: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let maximum = nodes![node].borrowedData ? maximumBorrowedFileBytes : maximumFileBytes
        if nodes![node].kind != 1 || required <= 0 || required > maximum / 4096 { return -22 }
        var capacity = 8
        while capacity < required { capacity *= 2 }
        if let cache = regularCache(node) {
            if cache.pointee.transaction { return -16 }
            if capacity > cache.pointee.capacity {
                guard let allocation = Heap.allocate(byteCount: capacity * 8) else { return -12 }
                let pages = allocation.bindMemory(to: UInt64.self, capacity: capacity)
                pages.initialize(repeating: 0, count: capacity)
                for i in 0..<cache.pointee.capacity { pages[i] = cache.pointee.pages[i] }
                cache.pointee.previousPages = cache.pointee.pages
                cache.pointee.previousCapacity = cache.pointee.capacity
                cache.pointee.pages = pages; cache.pointee.capacity = capacity
            }
            cache.pointee.transaction = true
            return 0
        }
        guard let storage = Heap.allocate(byteCount: MemoryLayout<RegularFileCache>.stride) else { return -12 }
        guard let allocation = Heap.allocate(byteCount: capacity * 8) else { Heap.deallocate(storage); return -12 }
        let pages = allocation.bindMemory(to: UInt64.self, capacity: capacity)
        pages.initialize(repeating: 0, count: capacity)
        let cache = storage.bindMemory(to: RegularFileCache.self, capacity: 1)
        cache.initialize(to: RegularFileCache(node: node, pages: pages, capacity: capacity,
            next: regularCaches, transaction: true))
        regularCaches = cache
        return 0
    }

    static func completeRegularMapping(node: Int, success: Bool) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let cache = regularCache(node), cache.pointee.transaction else { return }
        if !success {
            synchronizeRegularMappings(node: node)
            // New frames with no live shared alias can be dropped. Private
            // mappings have independent copies, so this cannot alter their data.
            for i in 0..<cache.pointee.capacity {
                let physical = cache.pointee.pages[i]
                if physical != 0 && VirtualMemory.pageReferences(physical) == 1 {
                    cache.pointee.pages[i] = 0
                    VirtualMemory.releaseFilePage(physical)
                }
            }
        }
        if let previous = cache.pointee.previousPages {
            if success {
                previous.deinitialize(count: cache.pointee.previousCapacity)
                Heap.deallocate(UnsafeMutableRawPointer(previous))
            } else {
                for i in 0..<cache.pointee.previousCapacity { previous[i] = cache.pointee.pages[i] }
                cache.pointee.pages.deinitialize(count: cache.pointee.capacity)
                Heap.deallocate(UnsafeMutableRawPointer(cache.pointee.pages))
                cache.pointee.pages = previous; cache.pointee.capacity = cache.pointee.previousCapacity
            }
            cache.pointee.previousPages = nil; cache.pointee.previousCapacity = 0
        }
        cache.pointee.transaction = false
        if cache.pointee.mappings == 0 { destroyRegularCache(cache) }
    }

    static func regularBackingPage(node: Int, page: Int, allocate: Bool) -> UInt64? {
        guard let cache = regularCache(node), page >= 0, page < cache.pointee.capacity else { return nil }
        if cache.pointee.pages[page] == 0 {
            if !allocate { return nil }
            guard let physical = VirtualMemory.allocateFilePage(node: node, index: page) else { return nil }
            let start = page * 4096
            let size = nodes![node].size
            if start < size, let data = nodes![node].data {
                UnsafeMutableRawPointer(bitPattern: UInt(physical))!.copyMemory(
                    from: UnsafeRawPointer(data.advanced(by: start)), byteCount: min(4096, size - start))
            }
            cache.pointee.pages[page] = physical
        }
        return cache.pointee.pages[page]
    }

    static func retainRegularMapping(node: Int) {
        guard let cache = regularCache(node) else { panic("ordinary mapping without cache") }
        cache.pointee.mappings += 1
        nodes![node].references += 1
    }

    static func releaseRegularMapping(node: Int, page: Int) {
        guard let cache = regularCache(node), cache.pointee.mappings > 0 else { panic("ordinary mapping reference underflow") }
        discardUnusedImmutableRegularPage(node: node, page: page)
        cache.pointee.mappings -= 1
        if cache.pointee.mappings == 0 && !cache.pointee.transaction { destroyRegularCache(cache) }
        nodes![node].references -= 1
        freeNodeIfUnreferenced(node)
    }

    // Immutable archive bytes remain available without a RAM cache copy. Once
    // no leaf aliases this cache frame, release just its cache-owner reference;
    // private copies still retain the inode and cache metadata independently.
    static func discardUnusedImmutableRegularPage(node: Int, page: Int) {
        guard nodes![node].kind == 1, nodes![node].borrowedData, nodes![node].readOnly,
              let cache = regularCache(node), page >= 0, page < cache.pointee.capacity else { return }
        let physical = cache.pointee.pages[page]
        if physical != 0 && VirtualMemory.unaliasedFileBacking(physical, node: node, index: page) {
            cache.pointee.pages[page] = 0
            VirtualMemory.releaseFilePage(physical)
        }
    }

    private static func destroyRegularCache(_ cache: UnsafeMutablePointer<RegularFileCache>) {
        let node = cache.pointee.node
        synchronizeRegularMappings(node: node)
        var previous: UnsafeMutablePointer<RegularFileCache>? = nil
        var cursor = regularCaches
        while let current = cursor {
            if current == cache {
                if let previous { previous.pointee.next = current.pointee.next }
                else { regularCaches = current.pointee.next }
                break
            }
            previous = current; cursor = current.pointee.next
        }
        for i in 0..<cache.pointee.capacity where cache.pointee.pages[i] != 0 {
            VirtualMemory.releaseFilePage(cache.pointee.pages[i])
        }
        cache.pointee.pages.deinitialize(count: cache.pointee.capacity)
        Heap.deallocate(UnsafeMutableRawPointer(cache.pointee.pages))
        cache.deinitialize(count: 1)
        Heap.deallocate(UnsafeMutableRawPointer(cache))
    }

    // Call before reading ordinary bytes, exposing an ELF pointer, or resizing
    // its contiguous image. Copies only the requested existing file range.
    static func synchronizeRegularMappings(node: Int, offset: Int = 0, count: Int? = nil) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard nodes![node].kind == 1, !nodes![node].borrowedData, let cache = regularCache(node), let data = nodes![node].data,
              offset >= 0, offset < nodes![node].size else { return }
        let amount = min(count ?? nodes![node].size, nodes![node].size - offset)
        if amount <= 0 { return }
        var at = offset
        let end = offset + amount
        while at < end {
            let page = at / 4096
            let inside = at & 4095
            let chunk = min(4096 - inside, end - at)
            if page < cache.pointee.capacity, cache.pointee.pages[page] != 0 {
                let source = UnsafeRawPointer(bitPattern: UInt(cache.pointee.pages[page]) + UInt(inside))!
                UnsafeMutableRawPointer(data.advanced(by: at)).copyMemory(from: source, byteCount: chunk)
            }
            at += chunk
        }
    }

    // Call after a successful ordinary write. All MAP_SHARED aliases see these
    // exact frames; MAP_PRIVATE copies retain their independent snapshots.
    static func regularMappingWritten(node: Int, offset: Int, count: Int) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard nodes![node].kind == 1, let cache = regularCache(node), let data = nodes![node].data,
              offset >= 0, offset < nodes![node].size, count > 0 else { return }
        var at = offset
        let end = offset + min(count, nodes![node].size - offset)
        while at < end {
            let page = at / 4096, inside = at & 4095
            let chunk = min(4096 - inside, end - at)
            if page < cache.pointee.capacity, cache.pointee.pages[page] != 0 {
                let physical = cache.pointee.pages[page]
                UnsafeMutableRawPointer(bitPattern: UInt(physical) + UInt(inside))!
                    .copyMemory(from: UnsafeRawPointer(data.advanced(by: at)), byteCount: chunk)
                arch_sync_icache(physical, 4096)
            }
            at += chunk
        }
    }

    static func regularMappingResized(node: Int, oldLength: Int) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard nodes![node].kind == 1, let cache = regularCache(node) else { return }
        let length = nodes![node].size
        for i in 0..<cache.pointee.capacity where cache.pointee.pages[i] != 0 {
            let physical = cache.pointee.pages[i]
            let raw = UnsafeMutableRawPointer(bitPattern: UInt(physical))!
            let start = i * 4096
            let size = start < length ? min(4096, length - start) : 0
            if size > 0, let data = nodes![node].data {
                raw.copyMemory(from: UnsafeRawPointer(data.advanced(by: start)), byteCount: size)
            }
            if size < 4096 { raw.advanced(by: size).initializeMemory(as: UInt8.self, repeating: 0, count: 4096 - size) }
            arch_sync_icache(physical, 4096)
        }
        VirtualMemory.resizeFileMappings(node: node, oldLength: oldLength, length: length)
        discardUnusedRegularPages(node: node)
    }

    static func discardUnusedRegularPages(node: Int) {
        guard let cache = regularCache(node) else { return }
        let first = min(cache.pointee.capacity, (nodes![node].size + 4095) / 4096)
        for i in first..<cache.pointee.capacity {
            let physical = cache.pointee.pages[i]
            if physical != 0 && VirtualMemory.pageReferences(physical) == 1 {
                cache.pointee.pages[i] = 0
                VirtualMemory.releaseFilePage(physical)
            }
        }
    }
}
