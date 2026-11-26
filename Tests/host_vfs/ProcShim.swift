// Process callbacks for the actual ProcFiles + ProcVFS code. The VFS,
// mappings, offsets, snapshot lifetime and controllers are kernel sources.
var hostCurrentTID: Int32 = 0
var hostProcSnapshots: [Int32: ProcProcessSnapshot] = [:]
var hostCredentials = ProcessCredentials()
var hostNamespaces = TaskNamespaces()
struct UserProcess {
    var pid: Int32 = 0
    var tgid: Int32 = 0
    var credentials = ProcessCredentials()
    var root: UInt64 = 0
    var parentDeathSignal: Int32 = 0
    var context: UnsafeMutablePointer<VFSContext>? = nil
    var namespaces = TaskNamespaces()
}
private let hostCurrentTask: UnsafeMutablePointer<UserProcess> = {
    let task = UnsafeMutablePointer<UserProcess>.allocate(capacity: 1)
    task.initialize(to: UserProcess())
    return task
}()
extension ProcessManager {
    static func currentProcess() -> UnsafeMutablePointer<UserProcess>? {
        if hostCurrentTID == 0 { return nil }
        hostCurrentTask.pointee = UserProcess(pid: hostCurrentTID,
            tgid: hostProcSnapshots[hostCurrentTID]?.tgid ?? hostCurrentTID, credentials: hostCredentials,
            context: hostProcSnapshots[hostCurrentTID]?.context, namespaces: hostNamespaces)
        return hostCurrentTask
    }
    static func procSnapshot(pid: Int32) -> ProcProcessSnapshot? {
        if let snapshot = hostProcSnapshots[pid] { return snapshot }
        guard var snapshot = hostProcSnapshots.values.filter({ $0.tgid == pid }).min(by: { $0.pid < $1.pid }) else { return nil }
        snapshot.pid = pid
        return snapshot
    }
    static func procThreadExists(pid: Int32) -> Bool { hostProcSnapshots[pid] != nil }
    static func procThreadID(after: Int32, tgid: Int32) -> Int32? {
        hostProcSnapshots.values.filter { $0.pid > after && $0.tgid == tgid }.map { $0.pid }.min()
    }
    static func procProcessExists(pid: Int32) -> Bool { hostProcSnapshots.values.contains { $0.tgid == pid } }
    static func procProcessID(after: Int32) -> Int32? {
        hostProcSnapshots.values.filter { $0.tgid > after }.map { $0.tgid }.min()
    }
    static func setOOMScoreAdjustment(pid: Int32, value: Int32) -> Int64 {
        guard var target = hostProcSnapshots[pid] else { return -3 }
        if value < -1000 || value > 1000 { return -22 }
        if value < target.oomScoreAdjustment && !hostCredentials.has(LinuxCapability.systemResource) { return -13 }
        target.oomScoreAdjustment = value; hostProcSnapshots[pid] = target
        return 0
    }
    static func lookup(_ pid: Int32) -> UnsafeMutablePointer<UserProcess>? {
        pid != 0 && pid == hostCurrentTID ? currentProcess() : nil
    }
    static func currentPIDNamespace() -> Int32 { hostNamespaces.activePID }
    static func visibleID(_ caller: UnsafeMutablePointer<UserProcess>, global: Int32) -> Int32 {
        Namespaces.visibleID(global: global, in: caller.pointee.namespaces.activePID)
    }
    static func lookupVisibleTask(_ caller: UnsafeMutablePointer<UserProcess>, pid: Int32) -> UnsafeMutablePointer<UserProcess>? {
        guard let global = Namespaces.globalID(local: pid, in: caller.pointee.namespaces.activePID) else { return nil }
        return lookup(global)
    }
}
extension Clock { static func ticksPerSecond() -> UInt64 { 1000 } }
enum Signals { static let trampolineAddress: UInt64 = 0x10FFF0000 }
func arch_cpu_midr() -> UInt64 { 0x410FD034 }
// The native fixture uses a bounded advertised heap and actual live allocation
// totals; production obtains its physical heap span from the linker symbols.
func arch_heap_start() -> UInt64 { 0x40000000 }
func arch_heap_end() -> UInt64 { 0x50000000 }
extension Heap { static func freeBytes() -> UInt64 { 256 * 1024 * 1024 - UInt64(currentBytes) } }
