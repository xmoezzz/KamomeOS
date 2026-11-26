// Runs the actual controller against a hosted allocator, with no VFS mock.
import Glibc

func arch_irq_save() -> UInt64 { 0 }
func arch_irq_restore(_ mask: UInt64) {}
enum Heap {
    static var failAfter = -1
    static var live = 0
    static func allocate(byteCount: Int, alignment: Int = 16) -> UnsafeMutableRawPointer? {
        if failAfter == 0 { return nil }
        if failAfter > 0 { failAfter -= 1 }
        live += 1
        return UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: alignment)
    }
    static func deallocate(_ pointer: UnsafeMutableRawPointer) { live -= 1; pointer.deallocate() }
}

var assertions = 0
func check(_ result: Bool, _ message: String) {
    assertions += 1
    if !result { fputs("FAIL: \(message)\n", stderr); exit(1) }
}
func group(_ name: String, parent: Int32 = 0) -> Int32 {
    let bytes = Array(name.utf8)
    let id = bytes.withUnsafeBufferPointer { Cgroups.create(parent: parent, name: $0.baseAddress!, length: $0.count) }
    check(id > 0, "create \(name): \(id)")
    return Int32(id)
}
@discardableResult
func write(_ group: Int32, _ file: CgroupFile, _ text: String, privileged: Bool = true, caller: Int32 = 1) -> Int64 {
    let bytes = Array(text.utf8)
    return bytes.withUnsafeBytes { Cgroups.write(group: group, file: file, buffer: $0.baseAddress!, count: $0.count,
                                                callerTID: caller, privileged: privileged) }
}
func okayWrite(_ group: Int32, _ file: CgroupFile, _ text: String) {
    check(write(group, file, text) == text.utf8.count, "write \(file) \(text)")
}
func read(_ group: Int32, _ file: CgroupFile, offset: Int64 = 0, limit: Int = 16384) -> String {
    var bytes = [UInt8](repeating: 0, count: max(1, limit))
    let count = bytes.withUnsafeMutableBytes {
        Cgroups.read(group: group, file: file, buffer: $0.baseAddress!, count: limit, offset: offset)
    }
    check(count >= 0 && count <= limit, "read \(file): \(count)")
    return String(decoding: bytes.prefix(Int(count)), as: UTF8.self)
}
func member(_ tid: Int32) -> String {
    var bytes = [UInt8](repeating: 0, count: 8192)
    let count = bytes.withUnsafeMutableBytes { Cgroups.readProcMembership(tid: tid, buffer: $0.baseAddress!, count: $0.count) }
    check(count >= 0, "read membership")
    return String(decoding: bytes.prefix(Int(count)), as: UTF8.self)
}
func permitted(_ tid: Int32, _ major: UInt32 = 1, _ minor: UInt32 = 3, _ access: UInt8 = 3, type: UInt8 = 99) -> Bool {
    Cgroups.allowsDevice(tid: tid, type: type, major: major, minor: minor, access: access)
}

for limit in 0..<4 {
    Heap.failAfter = limit
    check(!Cgroups.initialize(), "initialization failure \(limit)")
    check(Heap.live == 0 && !Cgroups.ready, "allocation rollback \(limit)")
}
Heap.failAfter = -1
check(Cgroups.initialize(), "initialize")
check(Heap.live == 4 && Cgroups.initialize() && Heap.live == 4, "idempotent initialize")
check(!permitted(1), "unknown task fails closed")
check(Cgroups.registerTask(tid: 1, tgid: 1, inheritingTID: 0), "bootstrap task")
check(permitted(1), "root starts allow-all")
check(member(1) == "1:devices:/\n", "root membership")
check(read(0, .devicesList) == "a *:* rwm\n", "root list")

let parent = group("docker")
let child = group(String(repeating: "a", count: 64), parent: parent)
okayWrite(child, .devicesDeny, "a")
check(Cgroups.registerTask(tid: 20, tgid: 20, inheritingTID: 1), "fork task")
okayWrite(child, .procs, "20\n")
check(!permitted(20), "deny-all enforced")
check(member(20) == "1:devices:/docker/" + String(repeating: "a", count: 64) + "\n", "64-character container path")
check(write(child, .devicesAllow, "c 1:3 rwm", privileged: false) == -1, "unprivileged allow denied")
okayWrite(child, .devicesAllow, "c 1:3 r")
check(permitted(20, 1, 3, 1) && !permitted(20, 1, 3, 2), "read-only device rule")
okayWrite(child, .devicesAllow, "c 1:3 wm\n")
okayWrite(child, .devicesAllow, "c 5:* rwm")
check(read(child, .devicesList) == "c 1:3 rwm\nc 5:* rwm\n", "exact whitelist after merges")
check(permitted(20) && permitted(20, 5, 999) && !permitted(20, 1, 3, 1, type: 98), "type and wildcard enforcement")
check(read(child, .devicesList, offset: 4, limit: 8) == "3 rwm\nc ", "partial whitelist read")
check(read(child, .devicesList, offset: 999) == "", "EOF")

let grandchild = group("nested", parent: child)
check(Cgroups.registerTask(tid: 21, tgid: 20, inheritingTID: 20), "clone inherits membership")
check(Cgroups.groupOfTask(tid: 21) == child, "clone group")
okayWrite(grandchild, .tasks, "21")
check(read(child, .procs) == "20\n" && read(grandchild, .procs) == "20\n", "split threadgroup proc membership")
check(read(child, .tasks) == "20\n" && read(grandchild, .tasks) == "21\n", "per-thread membership")
check(write(child, .devicesAllow, "a") == -22 && write(child, .devicesDeny, "a") == -22, "mode reset forbidden with children")
okayWrite(grandchild, .procs, "21")
check(read(grandchild, .tasks) == "20\n21\n" && read(grandchild, .procs) == "20\n", "procs moves complete threadgroup")
check(read(child, .tasks) == "", "old group emptied")
check(write(child, .tasks, "0", caller: 21) == 1, "zero denotes writing thread")
check(Cgroups.groupOfTask(tid: 21) == child && Cgroups.groupOfTask(tid: 20) == grandchild, "zero moves one thread")

okayWrite(parent, .devicesDeny, "c 1:3 w")
check(!permitted(20, 1, 3, 2) && permitted(20, 1, 3, 1), "ancestor deny propagates and preserves read")
check(!permitted(21, 1, 3, 2), "sibling task constrained")
check(write(child, .devicesAllow, "c 1:3 w") == -1, "child cannot override parent deny")
okayWrite(parent, .devicesAllow, "c 1:3 w")
check(!permitted(20, 1, 3, 2), "parent relax does not regrant descendants")
okayWrite(child, .devicesAllow, "c 1:3 w")
check(!permitted(20, 1, 3, 2) && permitted(21), "child relax does not regrant grandchild")
okayWrite(grandchild, .devicesAllow, "c 1:3 w")
check(permitted(20), "explicit child grant works")
okayWrite(parent, .devicesDeny, "c 5:7 r")
check(!permitted(20, 5, 6, 1), "wildcard whitelist invalidated by parent partial deny")

check(Cgroups.remove(group: child) == -39, "cannot remove group with child")
check(Cgroups.remove(group: grandchild) == -16, "cannot remove populated group")
okayWrite(0, .procs, "20")
check(Cgroups.remove(group: grandchild) == 0 && Cgroups.remove(group: child) == 0, "remove empty hierarchy")
check(Cgroups.renameTask(oldTID: 21, newTID: 22, newTGID: 22), "exec de-thread rename")
check(Cgroups.groupOfTask(tid: 21) == nil && Cgroups.groupOfTask(tid: 22) == 0, "rename preserves group")
check(!Cgroups.renameTask(oldTID: 22, newTID: 20, newTGID: 20), "duplicate TID rejected")
Cgroups.unregisterTask(tid: 20); Cgroups.unregisterTask(tid: 22)
check(Cgroups.remove(group: parent) == 0, "remove parent")

let denyParent = group("whitelist")
okayWrite(denyParent, .devicesDeny, "a *:* rwm")
okayWrite(denyParent, .devicesAllow, "c 1:* rwm")
let denyChild = group("child", parent: denyParent)
check(write(denyChild, .devicesAllow, "a") == -1, "whitelist child cannot switch to allow-all")
check(write(denyChild, .devicesAllow, "c *:* rwm") == -1, "overbroad grant forbidden")
okayWrite(denyChild, .devicesDeny, "a")
okayWrite(denyChild, .devicesAllow, "c 1:3 rw")
okayWrite(denyParent, .devicesDeny, "c 1:* w")
check(read(denyChild, .devicesList) == "", "parent whitelist shrink invalidates whole excessive child rule")
check(Cgroups.remove(group: denyChild) == 0 && Cgroups.remove(group: denyParent) == 0, "whitelist cleanup")

let atomicParent = group("atomic")
let atomicChild = group("full", parent: atomicParent)
for minor in 0..<Cgroups.maximumRules { okayWrite(atomicChild, .devicesDeny, "c 9:\(minor) r") }
check(Cgroups.registerTask(tid: 30, tgid: 30, inheritingTID: 1), "atomic probe task")
okayWrite(atomicParent, .tasks, "30")
check(write(atomicParent, .devicesDeny, "c 8:1 r") == -28, "descendant capacity preflight")
check(permitted(30, 8, 1, 1), "failed propagation leaves source unchanged")
okayWrite(atomicChild, .devicesDeny, "c 9:0 w")
check(write(atomicChild, .devicesDeny, "c 9:999 r") == -28, "new rule fails at capacity")
check(write(atomicChild, .devicesAllow, "invalid") == -22, "invalid grammar rejected")
check(write(atomicChild, .devicesAllow, "c 4294967296:0 r") == -22, "numeric overflow rejected")
check(write(atomicChild, .devicesAllow, "c 1:3 rwmm") == -22, "invalid access length rejected")
check(write(atomicChild, .tasks, "2147483648") == -22 && write(atomicChild, .tasks, "99999") == -3, "invalid/dead tasks rejected")
okayWrite(0, .tasks, "30")
Cgroups.unregisterTask(tid: 30)
check(Cgroups.remove(group: atomicChild) == 0 && Cgroups.remove(group: atomicParent) == 0, "atomic cleanup")

var fullGroups: [Int32] = []
for i in 1..<Cgroups.maximumGroups { fullGroups.append(group("group\(i)")) }
let extraName = Array("full".utf8)
check(extraName.withUnsafeBufferPointer { Cgroups.create(parent: 0, name: $0.baseAddress!, length: $0.count) } == -28, "bounded groups")
for g in fullGroups { check(Cgroups.remove(group: g) == 0, "group slot reclaimed") }
for tid in 2...Cgroups.maximumTasks { check(Cgroups.registerTask(tid: Int32(tid), tgid: Int32(tid), inheritingTID: 1), "task capacity") }
check(!Cgroups.registerTask(tid: 10000, tgid: 10000, inheritingTID: 1), "task capacity fails closed")
Cgroups.unregisterTask(tid: 2)
check(Cgroups.registerTask(tid: 10000, tgid: 10000, inheritingTID: 1), "task slot reclaimed")
for tid in 3...Cgroups.maximumTasks { Cgroups.unregisterTask(tid: Int32(tid)) }
Cgroups.unregisterTask(tid: 10000)
var controllerBytes = [UInt8](repeating: 0, count: 256)
let controllerCount = controllerBytes.withUnsafeMutableBytes { Cgroups.readControllers(buffer: $0.baseAddress!, count: $0.count) }
check(String(decoding: controllerBytes.prefix(Int(controllerCount)), as: UTF8.self)
    == "#subsys_name\thierarchy\tnum_cgroups\tenabled\ndevices\t1\t1\t1\n", "live controller group count")
print("cgroup devices regression: \(assertions) assertions passed")
