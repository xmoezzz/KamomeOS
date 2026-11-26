// QEMU's bare-metal DTB is at the reserved start of RAM. Parse only the
// /chosen bootargs property, with bounds checks on every FDT access.
enum BootConfiguration {
    private(set) static var rescueMode = false
    private(set) static var desktopMode = false
    private(set) static var plasmaAutostart = false
    private(set) static var traceSyscalls = false
    private(set) static var traceOCI = false

    static func initialize() {
        let bytes = UnsafePointer<UInt8>(bitPattern: 0x40000000)!
        func word(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 |
                UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
        }
        if word(0) != 0xD00DFEED { return }
        let size = Int(word(4))
        if size < 40 || size > 2 * 1024 * 1024 { return }
        let structure = Int(word(8)), strings = Int(word(12))
        let stringBytes = Int(word(32)), structureBytes = Int(word(36))
        if structure < 40 || structure > size || structureBytes > size - structure ||
            strings < 40 || strings > size || stringBytes > size - strings { return }
        func matches(_ offset: Int, count: Int, _ value: StaticString) -> Bool {
            if count != value.utf8CodeUnitCount { return false }
            for i in 0..<count where bytes[offset + i] != value.utf8Start[i] { return false }
            return true
        }
        var at = structure, depth = 0, chosen = -1
        let end = structure + structureBytes
        while at <= end - 4 {
            let token = word(at)
            at += 4
            if token == 1 {
                let start = at
                while at < end && bytes[at] != 0 { at += 1 }
                if at == end { return }
                depth += 1
                if depth == 2 && matches(start, count: at - start, "chosen") { chosen = depth }
                at = (at + 4) & ~3
            } else if token == 2 {
                if depth == chosen { chosen = -1 }
                depth -= 1
                if depth < 0 { return }
            } else if token == 3 {
                if at > end - 8 { return }
                let length = Int(word(at)), name = Int(word(at + 4))
                at += 8
                if length > end - at || name >= stringBytes { return }
                var nameEnd = strings + name
                while nameEnd < strings + stringBytes && bytes[nameEnd] != 0 { nameEnd += 1 }
                if nameEnd == strings + stringBytes { return }
                if depth == chosen && matches(strings + name, count: nameEnd - strings - name, "bootargs") {
                    var position = at
                    while position < at + length && bytes[position] != 0 {
                        while position < at + length && bytes[position] == 32 { position += 1 }
                        let start = position
                        while position < at + length && bytes[position] != 0 && bytes[position] != 32 { position += 1 }
                        if matches(start, count: position - start, "kamome.desktop=1") { desktopMode = true }
                        if matches(start, count: position - start, "kamome.session=plasma") { plasmaAutostart = true }
                        // Keep earlier boot argument spellings as aliases.
                        if matches(start, count: position - start, "kamome.rescue=1") ||
                           matches(start, count: position - start, "swiftos.rescue=1") { rescueMode = true }
                        if matches(start, count: position - start, "kamome.trace=1") ||
                           matches(start, count: position - start, "swiftos.trace=1") { traceSyscalls = true }
                        if matches(start, count: position - start, "kamome.trace=oci") ||
                           matches(start, count: position - start, "swiftos.trace=oci") { traceSyscalls = true; traceOCI = true }
                    }
                }
                at = (at + length + 3) & ~3
            } else if token == 4 { continue }
            else { return }
        }
    }
}
