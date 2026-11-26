// A bounded, flat, volatile filesystem. Names live in a fixed metadata block;
// each file owns a separate heap allocation. No path traversal or disk I/O.
// Entire operations are IRQ-guarded so timer preemption cannot invalidate data
// between lookup, copying, publication, and release. No operation may block.
enum FileResult {
    case ok, badName, tooLarge, full, outOfMemory, notFound, unavailable
}

private struct RAMFileEntry {
    var nameLength: Int
    var byteCount: Int
    var data: UnsafeMutableRawPointer?
}

enum RAMFS {
    static let maximumFiles = 16
    static let maximumNameBytes = 31
    static let maximumFileBytes = 1024
    private static var entries: UnsafeMutablePointer<RAMFileEntry>? = nil
    private static var names: UnsafeMutablePointer<UInt8>? = nil

    static func initialize() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if entries != nil { return true }
        let metadataBytes = MemoryLayout<RAMFileEntry>.stride * maximumFiles
        let namesBytes = 32 * maximumFiles
        guard let storage = Heap.allocate(byteCount: metadataBytes + namesBytes,
                                          alignment: 16) else { return false }
        let table = storage.bindMemory(to: RAMFileEntry.self, capacity: maximumFiles)
        var index = 0
        while index < maximumFiles {
            table.advanced(by: index).initialize(to: RAMFileEntry(
                nameLength: 0, byteCount: 0, data: nil))
            index += 1
        }
        let nameStorage = storage.advanced(by: metadataBytes)
            .bindMemory(to: UInt8.self, capacity: namesBytes)
        nameStorage.initialize(repeating: 0, count: namesBytes)
        entries = table
        names = nameStorage

        let name: StaticString = "readme"
        let text: StaticString = "Kamome 0.5: a bare-metal Embedded Swift kernel.\nAArch64 QEMU virt, MMU-isolated user processes and preemptive threads.\nPID 1 init, BusyBox ash, Rust Yash, local IPC and a bounded Docker profile.\nThis rescue RAMFS is separate from the normal user filesystem.\nRAM files disappear on reboot. Type help, mem, vm or threadtest.\n"
        let result = write(name: name.utf8Start, nameCount: name.utf8CodeUnitCount,
                           bytes: text.utf8Start, count: text.utf8CodeUnitCount)
        if case .ok = result { return true }
        // Keep initialization retryable after an allocation failure.
        entries = nil
        names = nil
        table.deinitialize(count: maximumFiles)
        Heap.deallocate(storage)
        return false
    }

    static func validName(_ name: UnsafePointer<UInt8>, count: Int) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if count < 1 || count > maximumNameBytes { return false }
        if count == 1 && name[0] == 46 { return false }
        if count == 2 && name[0] == 46 && name[1] == 46 { return false }
        var index = 0
        while index < count {
            let byte = name[index]
            let allowed = (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
                || (byte >= 48 && byte <= 57) || byte == 46 || byte == 95 || byte == 45
            if !allowed { return false }
            index += 1
        }
        return true
    }

    private static func find(_ name: UnsafePointer<UInt8>, count: Int) -> Int? {
        guard let table = entries, let nameStorage = names else { return nil }
        var index = 0
        while index < maximumFiles {
            if table[index].data != nil && table[index].nameLength == count {
                var byte = 0
                while byte < count && nameStorage[index * 32 + byte] == name[byte] {
                    byte += 1
                }
                if byte == count { return index }
            }
            index += 1
        }
        return nil
    }

    static func write(name: UnsafePointer<UInt8>, nameCount: Int,
                      bytes: UnsafePointer<UInt8>, count: Int) -> FileResult {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !validName(name, count: nameCount) { return .badName }
        if count < 0 || count > maximumFileBytes { return .tooLarge }
        guard let table = entries, let nameStorage = names else { return .unavailable }
        var slot = find(name, count: nameCount)
        if slot == nil {
            var index = 0
            while index < maximumFiles {
                if table[index].data == nil {
                    slot = index
                    break
                }
                index += 1
            }
        }
        guard let index = slot else { return .full }

        // Allocate and populate the replacement BEFORE modifying metadata or
        // releasing the old file. Failure therefore preserves its old contents.
        guard let replacement = Heap.allocate(byteCount: count == 0 ? 1 : count,
                                               alignment: 16) else { return .outOfMemory }
        let destination = replacement.bindMemory(to: UInt8.self,
                                                  capacity: count == 0 ? 1 : count)
        var byte = 0
        while byte < count {
            destination.advanced(by: byte).initialize(to: bytes[byte])
            byte += 1
        }
        if count == 0 { destination.initialize(to: 0) }
        let previous = table[index].data
        byte = 0
        while byte < nameCount {
            nameStorage[index * 32 + byte] = name[byte]
            byte += 1
        }
        nameStorage[index * 32 + nameCount] = 0
        table[index] = RAMFileEntry(nameLength: nameCount, byteCount: count,
                                     data: replacement)
        if let previous = previous { Heap.deallocate(previous) }
        return .ok
    }

    static func list() {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let table = entries, let nameStorage = names else {
            Console.line("error: filesystem unavailable")
            return
        }
        var index = 0
        var count = 0
        while index < maximumFiles {
            if table[index].data != nil {
                Console.write(UnsafePointer(nameStorage.advanced(by: index * 32)),
                              count: table[index].nameLength)
                Console.write("  ")
                Console.decimal(UInt64(table[index].byteCount))
                Console.line(" bytes")
                count += 1
            }
            index += 1
        }
        if count == 0 { Console.line("(empty)") }
    }

    static func cat(name: UnsafePointer<UInt8>, count: Int) -> FileResult {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !validName(name, count: count) { return .badName }
        guard let table = entries else { return .unavailable }
        guard let index = find(name, count: count), let data = table[index].data else {
            return .notFound
        }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let length = table[index].byteCount
        Console.write(UnsafePointer(bytes), count: length)
        if length == 0 || bytes[length - 1] != 10 { Console.put(10) }
        return .ok
    }

    static func remove(name: UnsafePointer<UInt8>, count: Int) -> FileResult {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !validName(name, count: count) { return .badName }
        guard let table = entries, let nameStorage = names else { return .unavailable }
        guard let index = find(name, count: count), let data = table[index].data else {
            return .notFound
        }
        table[index] = RAMFileEntry(nameLength: 0, byteCount: 0, data: nil)
        nameStorage[index * 32] = 0
        Heap.deallocate(data)
        return .ok
    }

    static func selfTest() -> Bool {
        // Preserve the exact allocation baseline and temporary file ownership.
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let table = entries else { return false }
        var hasFreeSlot = false
        var index = 0
        while index < maximumFiles {
            if table[index].data == nil { hasFreeSlot = true }
            index += 1
        }
        // A full directory is a test precondition failure. Never remove a user
        // file to make room, and never assume a reserved name belongs to us.
        if !hasFreeSlot { return false }

        let before = Heap.freeBytes()
        let scratchBytes = 32 + maximumFileBytes + 1
        guard let scratch = Heap.allocate(byteCount: scratchBytes, alignment: 16) else {
            return false
        }
        let buffer = scratch.bindMemory(to: UInt8.self, capacity: scratchBytes)
        buffer.initialize(repeating: 0, count: scratchBytes)
        let prefix: StaticString = "_selftest_"
        index = 0
        while index < prefix.utf8CodeUnitCount {
            buffer[index] = prefix.utf8Start[index]
            index += 1
        }
        let nameCount = prefix.utf8CodeUnitCount + 1
        var candidate = 0
        var uniqueNameFound = false
        // Seventeen candidate names exceed the sixteen possible occupied names.
        while candidate <= maximumFiles {
            buffer[nameCount - 1] = UInt8(65 + candidate)
            if find(UnsafePointer(buffer), count: nameCount) == nil {
                uniqueNameFound = true
                break
            }
            candidate += 1
        }
        if !uniqueNameFound {
            Heap.deallocate(scratch)
            return false
        }
        let name = UnsafePointer(buffer)
        let source = buffer.advanced(by: 32)
        index = 0
        while index <= maximumFileBytes {
            source[index] = UInt8(truncatingIfNeeded: index ^ 0xa5)
            index += 1
        }

        // Empty and absent must be distinct: the former has an entry and an
        // owned allocation even though its public byte count is zero.
        let emptyResult = write(name: name, nameCount: nameCount,
                                bytes: UnsafePointer(source), count: 0)
        guard case .ok = emptyResult else {
            Heap.deallocate(scratch)
            return false
        }
        guard let slot = find(name, count: nameCount) else {
            _ = remove(name: name, count: nameCount)
            Heap.deallocate(scratch)
            return false
        }
        var okay = table[slot].byteCount == 0 && table[slot].data != nil

        let boundaryResult = write(name: name, nameCount: nameCount,
                                   bytes: UnsafePointer(source), count: maximumFileBytes)
        if case .ok = boundaryResult {
            let savedPointer = table[slot].data
            let allocatedBytes = Heap.freeBytes()
            let tooLargeResult = write(name: name, nameCount: nameCount,
                                       bytes: UnsafePointer(source), count: maximumFileBytes + 1)
            if case .tooLarge = tooLargeResult {} else { okay = false }
            okay = okay && table[slot].data == savedPointer
                && table[slot].byteCount == maximumFileBytes
                && Heap.freeBytes() == allocatedBytes
            if let contents = table[slot].data, table[slot].byteCount == maximumFileBytes {
                let bytes = contents.assumingMemoryBound(to: UInt8.self)
                index = 0
                while index < maximumFileBytes {
                    if bytes[index] != source[index] { okay = false }
                    index += 1
                }
            } else { okay = false }
        } else { okay = false }

        // Only this invocation's newly created unique file is removed.
        let removalResult = remove(name: name, count: nameCount)
        if case .ok = removalResult {} else { okay = false }
        okay = okay && find(name, count: nameCount) == nil
        Heap.deallocate(scratch)
        return okay && Heap.freeBytes() == before
    }
}
