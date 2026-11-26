// Mutable proc controls resolve their captured task on every operation. Their
// state belongs to ProcessShared, so threads agree, fork inherits it, and exec
// keeps it. No synthetic file contents stand in for the process setting.
extension POSIXVFS {
    static func procControlPermission(node: Int, pid: Int32, requested: UInt32) -> Int64? {
        if nodes![node].procCode != 20 { return nil }
        guard let target = ProcessManager.procSnapshot(pid: pid) else { return -2 }
        if requested & 1 != 0 { return -13 }
        if requested & 2 == 0 { return 0 }
        let caller = callerCredentials()
        let owner = target.credentials.dumpable == 1 ? target.credentials.effectiveUID : 0
        return caller.filesystemUID == owner || caller.has(LinuxCapability.dacOverride) ? 0 : -13
    }

    static func procControlRead(open: Int, buffer: UnsafeMutableRawPointer, count: Int, offset: Int64) -> Int64? {
        let value = descriptions![open]
        if nodes![Int(value.node)].procCode != 20 { return nil }
        if count < 0 || offset < 0 { return -22 }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16) { storage in
            let length = ProcFiles.render(ProcFile(kind: .oomScoreAdjustment, pid: value.procPID,
                pidNamespace: value.procNamespace), buffer: storage.baseAddress!, capacity: 16)
            if length < 0 { return length }
            if offset >= length { return 0 }
            let copied = min(count, Int(length - offset))
            for i in 0..<copied { buffer.storeBytes(of: storage[Int(offset) + i], toByteOffset: i, as: UInt8.self) }
            return Int64(copied)
        }
    }

    static func procControlWrite(open: Int, buffer: UnsafeRawPointer, count: Int) -> Int64? {
        let description = descriptions![open]
        if nodes![Int(description.node)].procCode != 20 { return nil }
        if count <= 0 || count > 64 { return -22 }
        if Namespaces.visibleID(global: description.procPID, in: description.procNamespace) == 0 { return -3 }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        func whitespace(_ value: UInt8) -> Bool { value == 32 || (value >= 9 && value <= 13) }
        // Linux parses the copied proc control buffer as a C string. runc's
        // bootstrap netlink attribute includes its trailing NUL in write(2).
        var start = 0, end = 0
        while end < count && bytes[end] != 0 { end += 1 }
        while start < end && whitespace(bytes[start]) { start += 1 }
        while end > start && whitespace(bytes[end - 1]) { end -= 1 }
        if start == end { return -22 }
        var negative = false
        if bytes[start] == 45 || bytes[start] == 43 { negative = bytes[start] == 45; start += 1 }
        if start == end { return -22 }
        var number: Int32 = 0
        for i in start..<end {
            if bytes[i] < 48 || bytes[i] > 57 { return -22 }
            number = number * 10 + Int32(bytes[i] - 48)
            if number > 1000 { return -22 }
        }
        let result = ProcessManager.setOOMScoreAdjustment(pid: description.procPID, value: negative ? -number : number)
        return result < 0 ? result : Int64(count)
    }
}
