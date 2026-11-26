// Linux AArch64 credential ABI. Every pointer is copied through the caller's
// page tables; denied operations leave the complete credential value intact.
extension Credentials {
    private static func capabilities(_ process: UnsafeMutablePointer<UserProcess>, set: Bool,
                                      headerAddress: UInt64, dataAddress: UInt64) -> Int64 {
        var header: (UInt32, Int32) = (0, 0)
        guard withUnsafeMutableBytes(of: &header, { VirtualMemory.copyIn(root: process.pointee.root,
            user: headerAddress, kernel: $0.baseAddress!, count: 4) }) else { return -14 }
        let bytes: Int
        switch header.0 {
        case 0x19980330: bytes = 12
        case 0x20071026, 0x20080522: bytes = 24
        default:
            header.0 = 0x20080522
            guard withUnsafeBytes(of: header, { VirtualMemory.copyOut(root: process.pointee.root,
                kernel: $0.baseAddress!, user: headerAddress, count: 4) }) else { return -14 }
            return !set && dataAddress == 0 ? 0 : -22
        }
        // libcap discovers the kernel ABI with data=NULL; it need not supply
        // a readable pid word when only negotiating the version.
        if !set && dataAddress == 0 { return 0 }
        guard withUnsafeMutableBytes(of: &header, { VirtualMemory.copyIn(root: process.pointee.root,
            user: headerAddress + 4, kernel: $0.baseAddress!.advanced(by: 4), count: 4) }) else { return -14 }
        if set && header.1 != 0 && header.1 != ProcessManager.visibleID(process, global: process.pointee.pid) { return -1 }
        if header.1 < 0 { return -22 }
        let target: UnsafeMutablePointer<UserProcess>
        if header.1 == 0 || header.1 == ProcessManager.visibleID(process, global: process.pointee.pid) { target = process }
        else {
            guard let found = ProcessManager.lookupVisibleTask(process, pid: header.1) else { return -3 }
            target = found
        }
        var data: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0, 0)
        if set {
            guard withUnsafeMutableBytes(of: &data, { VirtualMemory.copyIn(root: process.pointee.root,
                user: dataAddress, kernel: $0.baseAddress!, count: bytes) }) else { return -14 }
            return process.pointee.credentials.setCapabilities(
                effective: (UInt64(data.0) | (UInt64(data.3) << 32)) & LinuxCapability.mask,
                permitted: (UInt64(data.1) | (UInt64(data.4) << 32)) & LinuxCapability.mask,
                inheritable: (UInt64(data.2) | (UInt64(data.5) << 32)) & LinuxCapability.mask)
        }
        let credentials = target.pointee.credentials
        data = (UInt32(truncatingIfNeeded: credentials.effective), UInt32(truncatingIfNeeded: credentials.permitted),
                UInt32(truncatingIfNeeded: credentials.inheritable), UInt32(credentials.effective >> 32),
                UInt32(credentials.permitted >> 32), UInt32(credentials.inheritable >> 32))
        return withUnsafeBytes(of: data, { VirtualMemory.copyOut(root: process.pointee.root,
            kernel: $0.baseAddress!, user: dataAddress, count: bytes) }) ? 0 : -14
    }

    private static func writeID(_ process: UnsafeMutablePointer<UserProcess>, address: UInt64, value: UInt32) -> Bool {
        withUnsafeBytes(of: value) { VirtualMemory.copyOut(root: process.pointee.root,
            kernel: $0.baseAddress!, user: address, count: 4) }
    }

    static func syscall(_ process: UnsafeMutablePointer<UserProcess>, number: UInt64,
                        a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0, d: UInt64 = 0, e: UInt64 = 0) -> Int64? {
        if number == 90 || number == 91 {
            return capabilities(process, set: number == 91, headerAddress: a, dataAddress: b)
        }
        let old = process.pointee.credentials
        var credentials = old
        let first = UInt32(truncatingIfNeeded: a), second = UInt32(truncatingIfNeeded: b), third = UInt32(truncatingIfNeeded: c)
        let result: Int64
        switch number {
        case 143: result = credentials.setREGID(real: first, effective: second)
        case 144: result = credentials.setGID(first)
        case 145: result = credentials.setREUID(real: first, effective: second)
        case 146: result = credentials.setUID(first)
        case 147: result = credentials.setRESUID(real: first, effective: second, saved: third)
        case 149: result = credentials.setRESGID(real: first, effective: second, saved: third)
        case 148, 150:
            guard VirtualMemory.validate(root: process.pointee.root, address: a, length: 4, write: true),
                  VirtualMemory.validate(root: process.pointee.root, address: b, length: 4, write: true),
                  VirtualMemory.validate(root: process.pointee.root, address: c, length: 4, write: true) else { return -14 }
            let user = number == 148
            return writeID(process, address: a, value: user ? credentials.realUID : credentials.realGID)
                && writeID(process, address: b, value: user ? credentials.effectiveUID : credentials.effectiveGID)
                && writeID(process, address: c, value: user ? credentials.savedUID : credentials.savedGID) ? 0 : -14
        case 151: result = Int64(credentials.setFilesystemUID(first))
        case 152: result = Int64(credentials.setFilesystemGID(first))
        case 158, 159:
            if a > UInt64(Int32.max) || (number == 159 && a > UInt64(ProcessCredentials.maximumGroups)) { return -22 }
            if number == 158 {
                if a == 0 { return Int64(credentials.groupCount) }
                if a < UInt64(credentials.groupCount) { return -22 }
                if credentials.groupCount == 0 { return 0 }
                guard VirtualMemory.validate(root: process.pointee.root, address: b,
                    length: UInt64(credentials.groupCount * 4), write: true) else { return -14 }
                for i in 0..<credentials.groupCount {
                    if !writeID(process, address: b + UInt64(i * 4), value: credentials.group(at: i)) { return -14 }
                }
                return Int64(credentials.groupCount)
            }
            if !credentials.has(LinuxCapability.setGID) { return -1 }
            var groupBytes: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                             UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
                (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            result = withUnsafeMutableBytes(of: &groupBytes) {
                if a != 0 && !VirtualMemory.copyIn(root: process.pointee.root,
                    user: b, kernel: $0.baseAddress!, count: Int(a) * 4) { return -14 }
                return credentials.setGroups($0.baseAddress!.assumingMemoryBound(to: UInt32.self), count: Int(a))
            }
        case 167:
            guard let handled = credentials.control(operation: a, argument: b, third: c, fourth: d, fifth: e) else { return nil }
            result = handled
        case 174: return Int64(credentials.realUID)
        case 175: return Int64(credentials.effectiveUID)
        case 176: return Int64(credentials.realGID)
        case 177: return Int64(credentials.effectiveGID)
        default: return nil
        }
        if result < 0 { return result }
        process.pointee.credentials = credentials
        if old.effectiveUID != credentials.effectiveUID || old.effectiveGID != credentials.effectiveGID
            || old.filesystemUID != credentials.filesystemUID || old.filesystemGID != credentials.filesystemGID {
            process.pointee.parentDeathSignal = 0
        }
        return result
    }
}
