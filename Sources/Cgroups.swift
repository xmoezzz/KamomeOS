// Bounded cgroup-v1 devices controller. Policy and membership are authoritative;
// the VFS supplies mount/inode views and invokes allowsDevice at open/mknod.
// Fixed storage, single-core IRQ guards, and no hosted Swift collections.
// Semantics: docs.kernel.org/admin-guide/cgroup-v1/devices.html.

enum CgroupFile: UInt8 {
    case devicesList = 1, devicesAllow = 2, devicesDeny = 3, tasks = 4, procs = 5
}

private struct DeviceRule {
    var major: UInt32 = 0
    var minor: UInt32 = 0
    var type: UInt8 = 0                 // ASCII b/c; a is a mode change.
    var access: UInt8 = 0               // read=1, write=2, mknod=4.
}

private struct DeviceGroup {
    var parent: Int32 = -1
    var active: Bool = false
    var allowByDefault: Bool = true
    var ruleCount: Int = 0
    var nameLength: Int = 0
}

private struct CgroupTask {
    var tid: Int32 = 0
    var tgid: Int32 = 0
    var group: Int32 = 0
}

// Streaming output handles arbitrary read offsets without a temporary text file.
private struct CgroupOutput {
    var buffer: UnsafeMutablePointer<UInt8>
    var capacity: Int
    var offset: Int64
    var position: Int64 = 0
    var written: Int = 0

    mutating func byte(_ value: UInt8) {
        if position >= offset && written < capacity {
            buffer[written] = value
            written += 1
        }
        position += 1
    }

    mutating func text(_ text: StaticString) {
        for i in 0..<text.utf8CodeUnitCount { byte(text.utf8Start[i]) }
    }

    mutating func decimal(_ value: UInt32) {
        if value >= 10 { decimal(value / 10) }
        byte(48 + UInt8(value % 10))
    }

    mutating func deviceNumber(_ value: UInt32) {
        if value == UInt32.max { byte(42) } else { decimal(value) }
    }
}

enum Cgroups {
    static let maximumGroups = 32
    static let maximumRules = 128
    static let maximumTasks = 256
    static let maximumName = 127
    static let rootGroup: Int32 = 0
    static let filesystemMagic: UInt64 = 0x27E0EB
    static let readAccess: UInt8 = 1
    static let writeAccess: UInt8 = 2
    static let mknodAccess: UInt8 = 4

    private static var groups: UnsafeMutablePointer<DeviceGroup>?
    private static var rules: UnsafeMutablePointer<DeviceRule>?
    private static var names: UnsafeMutablePointer<UInt8>?
    private static var tasks: UnsafeMutablePointer<CgroupTask>?

    static var ready: Bool { groups != nil }

    @discardableResult
    static func initialize() -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if groups != nil { return true }
        let groupBytes = maximumGroups * MemoryLayout<DeviceGroup>.stride
        let ruleBytes = maximumGroups * maximumRules * MemoryLayout<DeviceRule>.stride
        let nameBytes = maximumGroups * (maximumName + 1)
        let taskBytes = maximumTasks * MemoryLayout<CgroupTask>.stride
        guard let groupMemory = Heap.allocate(byteCount: groupBytes) else { return false }
        guard let ruleMemory = Heap.allocate(byteCount: ruleBytes) else {
            Heap.deallocate(groupMemory); return false
        }
        guard let nameMemory = Heap.allocate(byteCount: nameBytes) else {
            Heap.deallocate(ruleMemory); Heap.deallocate(groupMemory); return false
        }
        guard let taskMemory = Heap.allocate(byteCount: taskBytes) else {
            Heap.deallocate(nameMemory); Heap.deallocate(ruleMemory)
            Heap.deallocate(groupMemory); return false
        }
        let g = groupMemory.bindMemory(to: DeviceGroup.self, capacity: maximumGroups)
        let r = ruleMemory.bindMemory(to: DeviceRule.self, capacity: maximumGroups * maximumRules)
        let n = nameMemory.bindMemory(to: UInt8.self, capacity: nameBytes)
        let t = taskMemory.bindMemory(to: CgroupTask.self, capacity: maximumTasks)
        g.initialize(repeating: DeviceGroup(), count: maximumGroups)
        r.initialize(repeating: DeviceRule(), count: maximumGroups * maximumRules)
        n.initialize(repeating: 0, count: nameBytes)
        t.initialize(repeating: CgroupTask(), count: maximumTasks)
        g[0].active = true
        rules = r; names = n; tasks = t; groups = g
        return true
    }

    private static func valid(_ group: Int32) -> Bool {
        groups != nil && group >= 0 && group < Int32(maximumGroups) && groups![Int(group)].active
    }

    private static func rule(_ group: Int32, _ index: Int) -> UnsafeMutablePointer<DeviceRule> {
        rules!.advanced(by: Int(group) * maximumRules + index)
    }

    private static func name(_ group: Int32) -> UnsafeMutablePointer<UInt8> {
        names!.advanced(by: Int(group) * (maximumName + 1))
    }

    private static func taskIndex(_ tid: Int32) -> Int? {
        if tasks == nil || tid <= 0 { return nil }
        for i in 0..<maximumTasks where tasks![i].tid == tid { return i }
        return nil
    }

    private static func sameKey(_ a: DeviceRule, _ b: DeviceRule) -> Bool {
        a.type == b.type && a.major == b.major && a.minor == b.minor
    }

    private static func canAdd(_ group: Int32, _ value: DeviceRule) -> Bool {
        if groups![Int(group)].ruleCount < maximumRules { return true }
        for i in 0..<groups![Int(group)].ruleCount where sameKey(rule(group, i).pointee, value) { return true }
        return false
    }

    private static func addRule(_ group: Int32, _ value: DeviceRule) {
        for i in 0..<groups![Int(group)].ruleCount where sameKey(rule(group, i).pointee, value) {
            rule(group, i).pointee.access |= value.access
            return
        }
        rule(group, groups![Int(group)].ruleCount).pointee = value
        groups![Int(group)].ruleCount += 1
    }

    private static func removeRuleAt(_ group: Int32, _ index: Int) {
        let count = groups![Int(group)].ruleCount
        var i = index
        while i + 1 < count { rule(group, i).pointee = rule(group, i + 1).pointee; i += 1 }
        groups![Int(group)].ruleCount -= 1
    }

    private static func subtractRule(_ group: Int32, _ value: DeviceRule) {
        for i in 0..<groups![Int(group)].ruleCount where sameKey(rule(group, i).pointee, value) {
            rule(group, i).pointee.access &= ~value.access
            if rule(group, i).pointee.access == 0 { removeRuleAt(group, i) }
            return
        }
    }

    // A complete match must contain the entire requested device/access range.
    private static func contains(_ group: Int32, _ value: DeviceRule) -> Bool {
        for i in 0..<groups![Int(group)].ruleCount {
            let r = rule(group, i).pointee
            if r.type == value.type && (r.major == UInt32.max || r.major == value.major)
                && (r.minor == UInt32.max || r.minor == value.minor)
                && value.access & ~r.access == 0 { return true }
        }
        return false
    }

    private static func intersects(_ group: Int32, _ value: DeviceRule) -> Bool {
        for i in 0..<groups![Int(group)].ruleCount {
            let r = rule(group, i).pointee
            if r.type == value.type && (r.major == UInt32.max || value.major == UInt32.max || r.major == value.major)
                && (r.minor == UInt32.max || value.minor == UInt32.max || r.minor == value.minor)
                && value.access & r.access != 0 { return true }
        }
        return false
    }

    private static func parentAllows(_ group: Int32, _ value: DeviceRule) -> Bool {
        let parent = groups![Int(group)].parent
        if parent < 0 { return true }
        if groups![Int(parent)].allowByDefault {
            return groups![Int(group)].allowByDefault || !intersects(parent, value)
        }
        return !groups![Int(group)].allowByDefault && contains(parent, value)
    }

    private static func depth(_ group: Int32, below ancestor: Int32) -> Int {
        var current = group
        var distance = 0
        while current >= 0 && distance < maximumGroups {
            if current == ancestor { return distance }
            current = groups![Int(current)].parent
            distance += 1
        }
        return -1
    }

    private static func hasChildren(_ group: Int32) -> Bool {
        for i in 1..<maximumGroups where groups![i].active && groups![i].parent == group { return true }
        return false
    }

    static func lookupChild(parent: Int32, name bytes: UnsafePointer<UInt8>, length: Int) -> Int32? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !valid(parent) || length < 1 || length > maximumName { return nil }
        for i in 1..<maximumGroups where groups![i].active && groups![i].parent == parent
            && groups![i].nameLength == length {
            var same = true
            for j in 0..<length where name(Int32(i))[j] != bytes[j] { same = false; break }
            if same { return Int32(i) }
        }
        return nil
    }

    static func create(parent: Int32, name bytes: UnsafePointer<UInt8>, length: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !valid(parent) { return -2 }
        if length < 1 || length > maximumName { return -36 }
        if (length == 1 && bytes[0] == 46) || (length == 2 && bytes[0] == 46 && bytes[1] == 46) { return -22 }
        for i in 0..<length where bytes[i] < 32 || bytes[i] == 47 || bytes[i] == 127 { return -22 }
        if lookupChild(parent: parent, name: bytes, length: length) != nil { return -17 }
        for i in 1..<maximumGroups where !groups![i].active {
            let group = Int32(i)
            groups![i] = groups![Int(parent)]
            groups![i].parent = parent
            groups![i].nameLength = length
            for j in 0..<length { name(group)[j] = bytes[j] }
            name(group)[length] = 0
            for j in 0..<groups![i].ruleCount { rule(group, j).pointee = rule(parent, j).pointee }
            return Int64(i)
        }
        return -28
    }

    static func remove(group: Int32) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !valid(group) { return -2 }
        if group == rootGroup { return -16 }
        if hasChildren(group) { return -39 }
        for i in 0..<maximumTasks where tasks![i].tid != 0 && tasks![i].group == group { return -16 }
        groups![Int(group)] = DeviceGroup()
        return 0
    }

    // inheritingTID=0 is reserved for initial process creation in the root group.
    @discardableResult
    static func registerTask(tid: Int32, tgid: Int32, inheritingTID: Int32) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard initialize(), tid > 0, tgid > 0, taskIndex(tid) == nil else { return false }
        var group = rootGroup
        if inheritingTID != 0 {
            guard let parent = taskIndex(inheritingTID) else { return false }
            group = tasks![parent].group
        }
        for i in 0..<maximumTasks where tasks![i].tid == 0 {
            tasks![i] = CgroupTask(tid: tid, tgid: tgid, group: group)
            return true
        }
        return false
    }

    static func unregisterTask(tid: Int32) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if let index = taskIndex(tid) { tasks![index] = CgroupTask() }
    }

    @discardableResult
    static func renameTask(oldTID: Int32, newTID: Int32, newTGID: Int32) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard newTID > 0, newTGID > 0, let index = taskIndex(oldTID),
              newTID == oldTID || taskIndex(newTID) == nil else { return false }
        tasks![index].tid = newTID
        tasks![index].tgid = newTGID
        return true
    }

    static func groupOfTask(tid: Int32) -> Int32? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let index = taskIndex(tid) else { return nil }
        return tasks![index].group
    }

    static func allowsDevice(tid: Int32, type: UInt8, major: UInt32, minor: UInt32, access: UInt8) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard type == 98 || type == 99, access != 0, access & ~UInt8(7) == 0,
              major != UInt32.max, minor != UInt32.max, let index = taskIndex(tid) else { return false }
        let group = tasks![index].group
        let request = DeviceRule(major: major, minor: minor, type: type, access: access)
        return groups![Int(group)].allowByDefault ? !intersects(group, request) : contains(group, request)
    }

    private static func whitespace(_ b: UInt8) -> Bool { b == 32 || (b >= 9 && b <= 13) }

    private static func parseNumber(_ bytes: UnsafePointer<UInt8>, _ end: Int, _ cursor: inout Int,
                                    wildcard: Bool) -> UInt32? {
        if cursor >= end { return nil }
        if wildcard && bytes[cursor] == 42 { cursor += 1; return UInt32.max }
        let first = cursor
        var value: UInt32 = 0
        while cursor < end && bytes[cursor] >= 48 && bytes[cursor] <= 57 {
            let digit = UInt32(bytes[cursor] - 48)
            if value > (UInt32.max - digit) / 10 { return nil }
            value = value * 10 + digit
            cursor += 1
        }
        return cursor == first ? nil : value
    }

    private static func parseRule(_ bytes: UnsafePointer<UInt8>, count: Int) -> DeviceRule? {
        var start = 0
        var end = count
        while start < end && whitespace(bytes[start]) { start += 1 }
        while end > start && whitespace(bytes[end - 1]) { end -= 1 }
        if start == end { return nil }
        let type = bytes[start]
        // Linux interprets 'a' as a policy reset regardless of the suffix.
        if type == 97 { return DeviceRule(major: UInt32.max, minor: UInt32.max, type: type, access: 7) }
        if type != 98 && type != 99 { return nil }
        var cursor = start + 1
        if cursor >= end || !whitespace(bytes[cursor]) { return nil }
        while cursor < end && whitespace(bytes[cursor]) { cursor += 1 }
        guard let major = parseNumber(bytes, end, &cursor, wildcard: true), cursor < end, bytes[cursor] == 58 else { return nil }
        cursor += 1
        guard let minor = parseNumber(bytes, end, &cursor, wildcard: true), cursor < end, whitespace(bytes[cursor]) else { return nil }
        while cursor < end && whitespace(bytes[cursor]) { cursor += 1 }
        var access: UInt8 = 0
        var accessCount = 0
        while cursor < end {
            switch bytes[cursor] {
            case 114: access |= readAccess
            case 119: access |= writeAccess
            case 109: access |= mknodAccess
            default: return nil
            }
            accessCount += 1
            if accessCount > 3 { return nil }
            cursor += 1
        }
        if access == 0 { return nil }
        return DeviceRule(major: major, minor: minor, type: type, access: access)
    }

    private static func updatePolicy(_ group: Int32, allow: Bool, value: DeviceRule) -> Int64 {
        let parent = groups![Int(group)].parent
        if value.type == 97 {
            if hasChildren(group) { return -22 }
            if allow && parent >= 0 && !groups![Int(parent)].allowByDefault { return -1 }
            groups![Int(group)].allowByDefault = allow
            groups![Int(group)].ruleCount = allow && parent >= 0 ? groups![Int(parent)].ruleCount : 0
            for i in 0..<groups![Int(group)].ruleCount { rule(group, i).pointee = rule(parent, i).pointee }
            return 0
        }
        if allow {
            if groups![Int(group)].allowByDefault {
                if parent >= 0 && intersects(parent, value) { return -1 }
                subtractRule(group, value)
            } else {
                if !parentAllows(group, value) { return -1 }
                if !canAdd(group, value) { return -28 }
                addRule(group, value)
            }
            return 0
        }
        let sourceAllows = groups![Int(group)].allowByDefault
        // Reserve every needed slot before changing any policy. Resource limits
        // never cause partial restriction propagation or silently dropped rules.
        if sourceAllows {
            for i in 0..<maximumGroups where groups![i].active && groups![i].allowByDefault
                && depth(Int32(i), below: group) >= 0 {
                if !canAdd(Int32(i), value) { return -28 }
            }
            addRule(group, value)
        } else { subtractRule(group, value) }
        // Parent-first traversal remains correct when a removed slot is reused.
        for level in 1..<maximumGroups {
            for i in 1..<maximumGroups where groups![i].active && depth(Int32(i), below: group) == level {
                let child = Int32(i)
                if sourceAllows && groups![i].allowByDefault { addRule(child, value) }
                else { subtractRule(child, value) }
                var index = 0
                while index < groups![i].ruleCount {
                    if parentAllows(child, rule(child, index).pointee) { index += 1 }
                    else { removeRuleAt(child, index) }
                }
            }
        }
        return 0
    }

    // The VFS must check file ownership/mode and supply the caller's effective
    // controller-management privilege. The default deliberately denies writes.
    static func write(group: Int32, file: CgroupFile, buffer: UnsafeRawPointer, count: Int,
                      callerTID: Int32, privileged: Bool = false) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !valid(group) { return -2 }
        if count < 0 || count > 4096 { return -22 }
        if file == .devicesList { return -13 }
        if !privileged { return -1 }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        if file == .devicesAllow || file == .devicesDeny {
            guard let value = parseRule(bytes, count: count) else { return -22 }
            let result = updatePolicy(group, allow: file == .devicesAllow, value: value)
            return result < 0 ? result : Int64(count)
        }
        var cursor = 0
        var end = count
        while cursor < end && whitespace(bytes[cursor]) { cursor += 1 }
        while end > cursor && whitespace(bytes[end - 1]) { end -= 1 }
        guard let value = parseNumber(bytes, end, &cursor, wildcard: false), cursor == end,
              value <= UInt32(Int32.max) else { return -22 }
        let tid = value == 0 ? callerTID : Int32(value)
        guard let index = taskIndex(tid) else { return -3 }
        if file == .tasks { tasks![index].group = group }
        else {
            let tgid = tasks![index].tgid
            for i in 0..<maximumTasks where tasks![i].tid != 0 && tasks![i].tgid == tgid { tasks![i].group = group }
        }
        return Int64(count)
    }

    static func read(group: Int32, file: CgroupFile, buffer: UnsafeMutableRawPointer,
                     count: Int, offset: Int64 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if !valid(group) { return -2 }
        if count < 0 || offset < 0 { return -22 }
        var output = CgroupOutput(buffer: buffer.assumingMemoryBound(to: UInt8.self), capacity: count, offset: offset)
        switch file {
        case .devicesAllow, .devicesDeny: return -13
        case .devicesList:
            if groups![Int(group)].allowByDefault { output.text("a *:* rwm\n") }
            else {
                for i in 0..<groups![Int(group)].ruleCount {
                    let r = rule(group, i).pointee
                    output.byte(r.type); output.byte(32); output.deviceNumber(r.major)
                    output.byte(58); output.deviceNumber(r.minor); output.byte(32)
                    if r.access & readAccess != 0 { output.byte(114) }
                    if r.access & writeAccess != 0 { output.byte(119) }
                    if r.access & mknodAccess != 0 { output.byte(109) }
                    output.byte(10)
                }
            }
        case .tasks, .procs:
            var previous: Int32 = 0
            while true {
                var next = Int32.max
                var found = false
                for i in 0..<maximumTasks where tasks![i].tid != 0 && tasks![i].group == group {
                    let id = file == .tasks ? tasks![i].tid : tasks![i].tgid
                    if id > previous && (!found || id < next) { next = id; found = true }
                }
                if !found { break }
                output.decimal(UInt32(next)); output.byte(10); previous = next
            }
        }
        return Int64(output.written)
    }

    private static func writePath(_ group: Int32, output: inout CgroupOutput) {
        if group == rootGroup { return }
        writePath(groups![Int(group)].parent, output: &output)
        output.byte(47)
        for i in 0..<groups![Int(group)].nameLength { output.byte(name(group)[i]) }
    }

    static func readProcMembership(tid: Int32, buffer: UnsafeMutableRawPointer,
                                   count: Int, offset: Int64 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if count < 0 || offset < 0 { return -22 }
        guard let index = taskIndex(tid) else { return -3 }
        var output = CgroupOutput(buffer: buffer.assumingMemoryBound(to: UInt8.self), capacity: count, offset: offset)
        output.text("1:devices:")
        let group = tasks![index].group
        if group == rootGroup { output.byte(47) } else { writePath(group, output: &output) }
        output.byte(10)
        return Int64(output.written)
    }

    static func readControllers(buffer: UnsafeMutableRawPointer, count: Int, offset: Int64 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if groups == nil { return -19 }
        if count < 0 || offset < 0 { return -22 }
        var total: UInt32 = 0
        for i in 0..<maximumGroups where groups![i].active { total += 1 }
        var output = CgroupOutput(buffer: buffer.assumingMemoryBound(to: UInt8.self), capacity: count, offset: offset)
        output.text("#subsys_name\thierarchy\tnum_cgroups\tenabled\ndevices\t1\t")
        output.decimal(total); output.text("\t1\n")
        return Int64(output.written)
    }
}
