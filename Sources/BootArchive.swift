// Optional immutable desktop files supplied by QEMU's generic loader.
// The archive occupies dedicated guest RAM outside the allocator's page pool.
// VirtualMemory maps that window privileged read-only in every address space;
// VFS nodes borrow those permanent bytes instead of duplicating libraries into
// the kernel heap. This is a boot input, not a persistent writable disk.
enum BootArchive {
    static let physicalStart: UInt64 = VirtualMemory.archiveStart
    static let physicalEnd: UInt64 = VirtualMemory.archiveEnd
    private static let headerBytes = 32
    private static let recordBytes = 32

    private static func little32(_ bytes: UnsafePointer<UInt8>, _ at: Int) -> UInt32 {
        UnsafeRawPointer(bytes.advanced(by: at)).loadUnaligned(as: UInt32.self)
    }

    private static func little64(_ bytes: UnsafePointer<UInt8>, _ at: Int) -> UInt64 {
        UnsafeRawPointer(bytes.advanced(by: at)).loadUnaligned(as: UInt64.self)
    }

    private static func matches(_ bytes: UnsafePointer<UInt8>, _ length: Int,
                                _ expected: StaticString) -> Bool {
        if length != expected.utf8CodeUnitCount { return false }
        for i in 0..<length where bytes[i] != expected.utf8Start[i] { return false }
        return true
    }

    // Do not trust the desktop boot flag as proof that the external physical
    // memory exists. QEMU's FDT must describe the entire reserved RAM window.
    static func hasArchiveRAM(bytes: UnsafePointer<UInt8>, count available: Int) -> Bool {
        if available < 40 { return false }
        func word(_ at: Int) -> UInt32 {
            UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 |
                UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
        }
        func doubleWord(_ at: Int) -> UInt64 {
            UInt64(word(at)) << 32 | UInt64(word(at + 4))
        }
        if word(0) != 0xD00DFEED { return false }
        let size = Int(word(4))
        if size < 40 || size > 2 * 1024 * 1024 || size > available { return false }
        let structure = Int(word(8)), strings = Int(word(12))
        let stringBytes = Int(word(32)), structureBytes = Int(word(36))
        if structure < 40 || structure > size || structureBytes > size - structure ||
            strings < 40 || strings > size || stringBytes > size - strings { return false }
        var at = structure, depth = 0, memoryDepth = -1
        let end = structure + structureBytes
        while at <= end - 4 {
            let token = word(at); at += 4
            if token == 1 {
                let start = at
                while at < end && bytes[at] != 0 { at += 1 }
                if at == end { return false }
                depth += 1
                if depth == 2 && at - start >= 7 &&
                    matches(bytes.advanced(by: start), 7, "memory@") { memoryDepth = depth }
                at = (at + 4) & ~3
            } else if token == 2 {
                if depth == memoryDepth { memoryDepth = -1 }
                depth -= 1
                if depth < 0 { return false }
            } else if token == 3 {
                if at > end - 8 { return false }
                let length = Int(word(at)), name = Int(word(at + 4)); at += 8
                if length > end - at || name >= stringBytes { return false }
                var nameEnd = strings + name
                while nameEnd < strings + stringBytes && bytes[nameEnd] != 0 { nameEnd += 1 }
                if nameEnd == strings + stringBytes { return false }
                if depth == memoryDepth && length >= 16 && length % 16 == 0 &&
                    matches(bytes.advanced(by: strings + name), nameEnd - strings - name, "reg") {
                    for offset in stride(from: 0, to: length, by: 16) {
                        let base = doubleWord(at + offset), count = doubleWord(at + offset + 8)
                        if base <= physicalStart && count <= UInt64.max - base
                            && count >= physicalEnd - base { return true }
                    }
                }
                at = (at + length + 3) & ~3
            } else if token == 4 { continue }
            else { return false }
        }
        return false
    }

    private static func validPath(_ path: UnsafePointer<UInt8>, _ length: Int) -> Bool {
        if length < 2 || length > POSIXVFS.maximumPathBytes || path[0] != 47 { return false }
        var start = 1
        for i in 1...length {
            if i < length && path[i] == 0 { return false }
            if i == length || path[i] == 47 {
                let count = i - start
                if count == 0 || count > POSIXVFS.maximumNameBytes { return false }
                if count == 1 && path[start] == 46 { return false }
                if count == 2 && path[start] == 46 && path[start + 1] == 46 { return false }
                start = i + 1
            }
        }
        return true
    }

    static func install() -> Bool {
        let fdt = UnsafePointer<UInt8>(bitPattern: UInt(VirtualMemory.kernelRAMStart))!
        guard BootConfiguration.desktopMode, hasArchiveRAM(bytes: fdt, count: 2 * 1024 * 1024) else {
            Console.line("Desktop archive: requires the 3072 MiB boot profile")
            return false
        }
        let bytes = UnsafePointer<UInt8>(bitPattern: UInt(physicalStart))!
        guard matches(bytes, 8, "KAMOMEAR"), little32(bytes, 8) == 1,
              little32(bytes, 12) == UInt32(headerBytes), little32(bytes, 28) == 0 else {
            Console.line("Desktop archive: invalid header")
            return false
        }
        let total = little64(bytes, 16), count = Int(little32(bytes, 24))
        guard total >= UInt64(headerBytes), total <= physicalEnd - physicalStart,
              count > 0, count < POSIXVFS.maximumNodes else { return false }
        let limit = Int(total)
        // Validate every boundary before making any filesystem changes. A
        // malformed boot archive cannot reinterpret payload bytes as records.
        var at = headerBytes
        for _ in 0..<count {
            if at > limit - recordBytes { return false }
            let kind = little32(bytes, at), mode = little32(bytes, at + 4)
            let pathCount = Int(little32(bytes, at + 8))
            let dataCount = little64(bytes, at + 16), span = little64(bytes, at + 24)
            if kind < 1 || kind > 3 || mode & ~UInt32(0o777) != 0 ||
                little32(bytes, at + 12) != 0 || pathCount > POSIXVFS.maximumPathBytes ||
                span < UInt64(recordBytes + pathCount) || span & 15 != 0 ||
                span > UInt64(limit - at) { return false }
            let dataAt = (recordBytes + pathCount + 15) & ~15
            if UInt64(dataAt) > span || dataCount > span - UInt64(dataAt) ||
                dataCount > UInt64(POSIXVFS.maximumBorrowedFileBytes) ||
                !validPath(bytes.advanced(by: at + recordBytes), pathCount) { return false }
            if kind == 2 && dataCount != 0 { return false }
            if kind == 3 {
                if dataCount == 0 || dataCount > UInt64(POSIXVFS.maximumPathBytes) { return false }
                for i in 0..<Int(dataCount) where bytes[at + dataAt + i] == 0 { return false }
            }
            at += Int(span)
        }
        guard at == limit, let files = POSIXVFS.createContext() else { return false }
        defer { POSIXVFS.destroyContext(files) }
        at = headerBytes
        for _ in 0..<count {
            let kind = little32(bytes, at), mode = little32(bytes, at + 4)
            let pathCount = Int(little32(bytes, at + 8))
            let dataCount = Int(little64(bytes, at + 16)), span = Int(little64(bytes, at + 24))
            let path = bytes.advanced(by: at + recordBytes)
            let data = bytes.advanced(by: at + ((recordBytes + pathCount + 15) & ~15))
            var okay = false
            if kind == 1 {
                okay = POSIXVFS.installBorrowedFile(path: path, length: pathCount,
                    bytes: data, count: dataCount, mode: mode)
            } else if kind == 2 {
                let result = POSIXVFS.mkdirAt(files, dirfd: -100, path: path, length: pathCount, mode: mode)
                if result == 0 { okay = true }
                else if result == -17 {
                    let existing = POSIXVFS.resolve(files, dirfd: -100, path: path,
                        length: pathCount, followFinalLink: false)
                    okay = existing.error == 0 && existing.node >= 0 && POSIXVFS.nodes![existing.node].kind == 2
                }
            } else {
                okay = POSIXVFS.symbolicLinkAt(files, target: data, targetLength: dataCount,
                    dirfd: -100, path: path, length: pathCount) == 0
            }
            if !okay {
                Console.write("Desktop archive: cannot install ")
                for i in 0..<pathCount { Console.put(path[i]) }
                Console.put(10)
                return false
            }
            at += span
        }
        Console.write("Desktop archive: installed "); Console.decimal(UInt64(count))
        Console.write(" entries, "); Console.decimal(total)
        Console.line(" bytes of immutable guest data")
        return true
    }
}
