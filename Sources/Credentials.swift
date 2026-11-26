// Per-task Linux identity and capability state. Raw set-ID syscalls affect the
// caller; libc is responsible for coordinating changes among POSIX threads.
enum LinuxCapability {
    static let chown: UInt32 = 0
    static let dacOverride: UInt32 = 1
    static let dacReadSearch: UInt32 = 2
    static let fileOwner: UInt32 = 3
    static let fileSetID: UInt32 = 4
    static let kill: UInt32 = 5
    static let setGID: UInt32 = 6
    static let setUID: UInt32 = 7
    static let setPCAP: UInt32 = 8
    static let bindService: UInt32 = 10
    static let systemChroot: UInt32 = 18
    static let systemPtrace: UInt32 = 19
    static let systemAdmin: UInt32 = 21
    static let systemNice: UInt32 = 23
    static let systemResource: UInt32 = 24
    static let makeNode: UInt32 = 27
    static let last: UInt32 = 40
    static let mask: UInt64 = (UInt64(1) << 41) - 1
}

struct ProcessCredentials {
    static let maximumGroups = 32
    var realUID: UInt32 = 0
    var effectiveUID: UInt32 = 0
    var savedUID: UInt32 = 0
    var filesystemUID: UInt32 = 0
    var realGID: UInt32 = 0
    var effectiveGID: UInt32 = 0
    var savedGID: UInt32 = 0
    var filesystemGID: UInt32 = 0
    var permitted: UInt64 = LinuxCapability.mask
    var effective: UInt64 = LinuxCapability.mask
    var inheritable: UInt64 = 0
    var bounding: UInt64 = LinuxCapability.mask
    var ambient: UInt64 = 0
    var secureBits: UInt32 = 0
    var noNewPrivileges = false
    var dumpable: UInt32 = 1
    var groupCount = 0
    private var groups: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
                         UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
                         UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
                         UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
         0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

    func has(_ capability: UInt32) -> Bool {
        capability <= LinuxCapability.last && effective & (UInt64(1) << UInt64(capability)) != 0
    }

    func group(at index: Int) -> UInt32 {
        if index < 0 || index >= groupCount { return UInt32.max }
        return withUnsafeBytes(of: groups) { $0.load(fromByteOffset: index * 4, as: UInt32.self) }
    }

    func belongsToGroup(_ group: UInt32, real: Bool = false) -> Bool {
        if group == (real ? realGID : filesystemGID) { return true }
        for i in 0..<groupCount where self.group(at: i) == group { return true }
        return false
    }

    private mutating func finishIdentityChange(from old: ProcessCredentials, filesystemOnly: Bool = false) {
        if old.effectiveUID != effectiveUID || old.effectiveGID != effectiveGID
            || old.filesystemUID != filesystemUID || old.filesystemGID != filesystemGID { dumpable = 0 }
        if secureBits & 4 != 0 { return } // SECBIT_NO_SETUID_FIXUP
        if filesystemOnly {
            let filesystemMask: UInt64 = 0x1f | (1 << 9) | (1 << 27) | (1 << 32)
            if old.filesystemUID == 0 && filesystemUID != 0 { effective &= ~filesystemMask }
            if old.filesystemUID != 0 && filesystemUID == 0 { effective |= permitted & filesystemMask }
            return
        }
        if (old.realUID == 0 || old.effectiveUID == 0 || old.savedUID == 0)
            && realUID != 0 && effectiveUID != 0 && savedUID != 0 {
            if secureBits & 16 == 0 { permitted = 0 } // SECBIT_KEEP_CAPS
            ambient = 0
        }
        if old.effectiveUID == 0 && effectiveUID != 0 { effective = 0 }
        if old.effectiveUID != 0 && effectiveUID == 0 { effective = permitted }
        ambient &= permitted & inheritable
    }

    mutating func setUID(_ uid: UInt32) -> Int64 {
        if uid == UInt32.max { return -22 }
        let old = self
        if has(LinuxCapability.setUID) { realUID = uid; savedUID = uid }
        else if uid != realUID && uid != savedUID { return -1 }
        effectiveUID = uid; filesystemUID = uid
        finishIdentityChange(from: old)
        return 0
    }

    mutating func setGID(_ gid: UInt32) -> Int64 {
        if gid == UInt32.max { return -22 }
        let old = self
        if has(LinuxCapability.setGID) { realGID = gid; savedGID = gid }
        else if gid != realGID && gid != savedGID { return -1 }
        effectiveGID = gid; filesystemGID = gid
        finishIdentityChange(from: old)
        return 0
    }

    mutating func setRESUID(real: UInt32, effective: UInt32, saved: UInt32) -> Int64 {
        let old = self
        if !has(LinuxCapability.setUID) {
            func allowed(_ id: UInt32) -> Bool { id == UInt32.max || id == old.realUID || id == old.effectiveUID || id == old.savedUID }
            if !allowed(real) || !allowed(effective) || !allowed(saved) { return -1 }
        }
        if real != UInt32.max { realUID = real }
        if effective != UInt32.max { effectiveUID = effective }
        if saved != UInt32.max { savedUID = saved }
        filesystemUID = effectiveUID
        finishIdentityChange(from: old)
        return 0
    }

    mutating func setRESGID(real: UInt32, effective: UInt32, saved: UInt32) -> Int64 {
        let old = self
        if !has(LinuxCapability.setGID) {
            func allowed(_ id: UInt32) -> Bool { id == UInt32.max || id == old.realGID || id == old.effectiveGID || id == old.savedGID }
            if !allowed(real) || !allowed(effective) || !allowed(saved) { return -1 }
        }
        if real != UInt32.max { realGID = real }
        if effective != UInt32.max { effectiveGID = effective }
        if saved != UInt32.max { savedGID = saved }
        filesystemGID = effectiveGID
        finishIdentityChange(from: old)
        return 0
    }

    mutating func setREUID(real: UInt32, effective: UInt32) -> Int64 {
        let old = self
        if !has(LinuxCapability.setUID) {
            if real != UInt32.max && real != realUID && real != effectiveUID { return -1 }
            if effective != UInt32.max && effective != realUID && effective != effectiveUID && effective != savedUID { return -1 }
        }
        if real != UInt32.max { realUID = real }
        if effective != UInt32.max { effectiveUID = effective }
        if real != UInt32.max || (effective != UInt32.max && effective != old.realUID) { savedUID = effectiveUID }
        filesystemUID = effectiveUID
        finishIdentityChange(from: old)
        return 0
    }

    mutating func setREGID(real: UInt32, effective: UInt32) -> Int64 {
        let old = self
        if !has(LinuxCapability.setGID) {
            if real != UInt32.max && real != realGID && real != effectiveGID { return -1 }
            if effective != UInt32.max && effective != realGID && effective != effectiveGID && effective != savedGID { return -1 }
        }
        if real != UInt32.max { realGID = real }
        if effective != UInt32.max { effectiveGID = effective }
        if real != UInt32.max || (effective != UInt32.max && effective != old.realGID) { savedGID = effectiveGID }
        filesystemGID = effectiveGID
        finishIdentityChange(from: old)
        return 0
    }

    mutating func setFilesystemUID(_ uid: UInt32) -> UInt32 {
        let old = self
        if uid != UInt32.max && (has(LinuxCapability.setUID) || uid == realUID || uid == effectiveUID
            || uid == savedUID || uid == filesystemUID) {
            filesystemUID = uid
            finishIdentityChange(from: old, filesystemOnly: true)
        }
        return old.filesystemUID
    }

    mutating func setFilesystemGID(_ gid: UInt32) -> UInt32 {
        let old = self
        if gid != UInt32.max && (has(LinuxCapability.setGID) || gid == realGID || gid == effectiveGID
            || gid == savedGID || gid == filesystemGID) {
            filesystemGID = gid
            finishIdentityChange(from: old, filesystemOnly: true)
        }
        return old.filesystemGID
    }

    mutating func setGroups(_ values: UnsafePointer<UInt32>?, count: Int) -> Int64 {
        if !has(LinuxCapability.setGID) { return -1 }
        if count < 0 || count > Self.maximumGroups { return -22 }
        if count > 0 && values == nil { return -14 }
        for i in 0..<count where values![i] == UInt32.max { return -22 }
        withUnsafeMutableBytes(of: &groups) { raw in
            let list = raw.bindMemory(to: UInt32.self)
            for i in 0..<Self.maximumGroups { list[i] = i < count ? values![i] : 0 }
            // Linux exposes a sorted supplementary list; keep duplicates.
            for i in 1..<max(1, count) {
                let value = list[i]
                var j = i
                while j > 0 && list[j - 1] > value { list[j] = list[j - 1]; j -= 1 }
                list[j] = value
            }
        }
        groupCount = count
        return 0
    }

    mutating func setCapabilities(effective proposedEffective: UInt64,
                                  permitted proposedPermitted: UInt64,
                                  inheritable proposedInheritable: UInt64) -> Int64 {
        if (proposedEffective | proposedPermitted | proposedInheritable) & ~LinuxCapability.mask != 0 { return -22 }
        if proposedPermitted & ~permitted != 0 || proposedEffective & ~proposedPermitted != 0 { return -1 }
        if proposedInheritable & ~(inheritable | bounding) != 0 { return -1 }
        if !has(LinuxCapability.setPCAP) && proposedInheritable & ~(inheritable | permitted) != 0 { return -1 }
        permitted = proposedPermitted; effective = proposedEffective; inheritable = proposedInheritable
        ambient &= permitted & inheritable
        return 0
    }

    // Returns nil for prctl operations belonging to process/scheduler code.
    mutating func control(operation: UInt64, argument: UInt64, third: UInt64 = 0,
                           fourth: UInt64 = 0, fifth: UInt64 = 0) -> Int64? {
        switch operation {
        case 3: return Int64(dumpable) // PR_GET_DUMPABLE
        case 4:
            if argument > 1 { return -22 }
            dumpable = UInt32(argument); return 0
        case 7: return secureBits & 16 != 0 ? 1 : 0 // PR_GET_KEEPCAPS
        case 8:
            if argument > 1 { return -22 }
            if secureBits & 32 != 0 { return -1 }
            secureBits = (secureBits & ~UInt32(16)) | (argument == 1 ? 16 : 0)
            return 0
        case 23, 24: // PR_CAPBSET_READ / DROP
            if argument > UInt64(LinuxCapability.last) { return -22 }
            let bit = UInt64(1) << argument
            if operation == 23 { return bounding & bit != 0 ? 1 : 0 }
            if !has(LinuxCapability.setPCAP) { return -1 }
            bounding &= ~bit; return 0
        case 27: return Int64(secureBits)
        case 28:
            if argument > 255 { return -22 }
            let next = UInt32(argument)
            if !has(LinuxCapability.setPCAP) || (secureBits & 0xaa & ~next) != 0
                || (((secureBits & 0xaa) >> 1) & (secureBits ^ next)) != 0 { return -1 }
            secureBits = next; return 0
        case 38: // PR_SET_NO_NEW_PRIVS is irreversible and inherited.
            if argument != 1 || third != 0 || fourth != 0 || fifth != 0 { return -22 }
            noNewPrivileges = true; return 0
        case 39:
            if argument != 0 || third != 0 || fourth != 0 || fifth != 0 { return -22 }
            return noNewPrivileges ? 1 : 0
        case 47: // PR_CAP_AMBIENT
            if fourth != 0 || fifth != 0 { return -22 }
            if argument == 4 {
                if third != 0 { return -22 }
                ambient = 0; return 0
            }
            if third > UInt64(LinuxCapability.last) { return -22 }
            let bit = UInt64(1) << third
            if argument == 1 { return ambient & bit != 0 ? 1 : 0 }
            if argument == 3 { ambient &= ~bit; return 0 }
            if argument != 2 { return -22 }
            if secureBits & 64 != 0 || permitted & inheritable & bit == 0 { return -1 }
            ambient |= bit; return 0
        default: return nil
        }
    }

    // This filesystem has no file-capability xattrs. Exec still enforces set-ID,
    // no_new_privs, root semantics, bounding and ambient sets on normal files.
    func executing(mode: UInt32, uid: UInt32, gid: UInt32, suppressSetID: Bool = false) -> ProcessCredentials {
        var result = self
        if !noNewPrivileges && !suppressSetID {
            if mode & 0o4000 != 0 { result.effectiveUID = uid }
            if mode & 0o2010 == 0o2010 { result.effectiveGID = gid }
        }
        result.savedUID = result.effectiveUID; result.filesystemUID = result.effectiveUID
        result.savedGID = result.effectiveGID; result.filesystemGID = result.effectiveGID
        if result.effectiveUID != effectiveUID || result.effectiveGID != effectiveGID {
            result.ambient = 0; result.dumpable = 0
        } else { result.dumpable = 1 }
        if secureBits & 1 == 0 && (result.realUID == 0 || result.effectiveUID == 0) {
            result.permitted = bounding | inheritable
            result.effective = result.effectiveUID == 0 ? result.permitted : result.ambient
        } else {
            result.permitted = result.ambient
            result.effective = result.ambient
        }
        if noNewPrivileges {
            result.permitted &= permitted
            result.effective &= result.permitted
        }
        result.ambient &= result.permitted & result.inheritable
        result.secureBits &= ~UInt32(16)
        return result
    }
}

enum Credentials {
    static func mayInspect(caller: ProcessCredentials, target: ProcessCredentials) -> Bool {
        if caller.has(LinuxCapability.systemPtrace) { return true }
        return target.dumpable != 0 && caller.filesystemUID == target.realUID
            && caller.filesystemUID == target.effectiveUID && caller.filesystemUID == target.savedUID
            && caller.filesystemGID == target.realGID && caller.filesystemGID == target.effectiveGID
            && caller.filesystemGID == target.savedGID && target.permitted & ~caller.effective == 0
    }

    static func maySignal(caller: ProcessCredentials, target: ProcessCredentials) -> Bool {
        caller.has(LinuxCapability.kill) || caller.realUID == target.realUID || caller.realUID == target.savedUID
            || caller.effectiveUID == target.realUID || caller.effectiveUID == target.savedUID
    }
}
