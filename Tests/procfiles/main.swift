// Host format/bounds tests for the actual kernel ProcFiles implementation.
// These deliberately mutable fixtures model the callbacks; guest integration
// is tested independently by /bin/go-runtime-test proc.
import Glibc

func arch_irq_save() -> UInt64 { 0 }
func arch_irq_restore(_ value: UInt64) {}
func panic(_ value: StaticString) -> Never { fatalError(String(describing: value)) }
func arch_cpu_midr() -> UInt64 { 0x410FD034 }
func arch_heap_start() -> UInt64 { 0x40000000 }
func arch_heap_end() -> UInt64 { 0x41000000 }
enum Heap {
    static func freeBytes() -> UInt64 { 3 * 1024 * 1024 }
    static func allocate(byteCount: Int) -> UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
    }
}
enum Clock {
    static func ticksPerSecond() -> UInt64 { 1000 }
    static func milliseconds() -> UInt64 { 123456 }
}
enum Scheduler {
    static func measuredLoads() -> (UInt64, UInt64, UInt64) { (65536, 32768, 0) }
    static func activeTaskCount() -> Int { 9 }
}
enum Signals { static let trampolineAddress: UInt64 = 0x10FFF0000 }
struct UserProcess { var pid: Int32; var tgid: Int32; var credentials = ProcessCredentials() }
struct VFSContext {}
// These formatter-only tests never follow executable files. The VFS regression
// suite compiles and exercises the production ExecutableFile implementation.
struct ExecutableFile {}
enum ProcessManager {
    static var snapshots: [Int32: ProcProcessSnapshot] = [:]
    static func procSnapshot(pid: Int32) -> ProcProcessSnapshot? { snapshots[pid] }
    static func currentProcess() -> UnsafeMutablePointer<UserProcess>? { nil }
}
// Mounts formatting itself is covered by the real Mounts.swift VFS harness.
// This fixture verifies that ProcFiles delegates to the selected live context.
enum Mounts {
    private static var records: [Int32: String] = [:]
    private static var next: Int32 = 1
    static func registerPseudo(path: StaticString, filesystem: StaticString, source: StaticString,
                               flags: UInt64, deviceMinor: UInt32) -> Int32 {
        let id = next; next += 1
        let options = (flags & 1 != 0 ? "ro" : "rw") + (flags & 2 != 0 ? ",nosuid" : "") +
            (flags & 4 != 0 ? ",nodev" : "") + (flags & 8 != 0 ? ",noexec" : "")
        var escaped = ""
        for byte in String(describing: path).utf8 {
            if byte == 32 { escaped += "\\040" }
            else { escaped.append(Character(UnicodeScalar(byte))) }
        }
        let fs = String(describing: filesystem)
        records[id] = "\(id) 1 0:\(deviceMinor) / \(escaped) \(options) - \(fs) \(source) \(flags & 1 != 0 ? "ro" : "rw")\(fs == "cgroup" ? ",devices" : "")\n"
        return id
    }
    static func unregisterFixture(id: UInt32) -> Bool { records.removeValue(forKey: Int32(id)) != nil }
    static func renderProc(_ context: UnsafeMutablePointer<VFSContext>, mountInfo: Bool,
                           buffer: UnsafeMutableRawPointer, count: Int, offset: Int64 = 0) -> Int64 {
        let data = Array(records.keys.sorted().map { records[$0]! }.joined().utf8)
        if offset < 0 || count < 0 { return -22 }
        if offset >= data.count { return 0 }
        let copied = min(count, data.count - Int(offset))
        for i in 0..<copied { buffer.storeBytes(of: data[Int(offset) + i], toByteOffset: i, as: UInt8.self) }
        return Int64(copied)
    }
}
struct FixtureNode { var kind: UInt32 = 0; var serial: UInt64 = 0 }
enum POSIXVFS {
    static let maximumNodes = 16
    static let maximumDescriptors = 32
    static var nodes: UnsafeMutablePointer<FixtureNode>? = {
        let result = UnsafeMutablePointer<FixtureNode>.allocate(capacity: maximumNodes)
        result.initialize(repeating: FixtureNode(), count: maximumNodes)
        return result
    }()
}
enum VirtualMemory {
    static let pageSize: UInt64 = 4096
    static let pageCount = 1024
    static func usedPages() -> UInt64 { 100 }
    static func sharedMemoryPages() -> UInt64 { 17 }
    typealias Mapping = (UInt64, UInt64, Int, Bool, Int, UInt64)
    static var mappings: [Mapping] = [(0x10000, 0x12000, 5, false, -1, 0),
        (0x20000, 0x23000, 3, false, -1, 0), (0x30000, 0x31000, 1, true, 2, 0x4000),
        (0x70000, 0x80000, 3, false, -1, 0)]
    static func virtualBytes(root: UInt64) -> UInt64 { mappings.reduce(0) { $0 + $1.1 - $1.0 } }
    static func residentPages(root: UInt64) -> UInt64 { 9 }
    @discardableResult
    static func visitMappings(root: UInt64, _ visit: (UInt64, UInt64, Int, Bool, Int, UInt64) -> Bool) -> Bool {
        for mapping in mappings {
            if !visit(mapping.0, mapping.1, mapping.2, mapping.3, mapping.4, mapping.5) { return false }
        }
        return true
    }
}
enum Cgroups {
    static var membership = "1:devices:/docker/test\n"
    private static func copy(_ value: String, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: Int64) -> Int64 {
        let bytes = Array(value.utf8)
        if offset < 0 || count < 0 { return -22 }
        if offset >= bytes.count { return 0 }
        let length = min(count, bytes.count - Int(offset))
        for i in 0..<length { buffer.storeBytes(of: bytes[Int(offset) + i], toByteOffset: i, as: UInt8.self) }
        return Int64(length)
    }
    static func readProcMembership(tid: Int32, buffer: UnsafeMutableRawPointer, count: Int, offset: Int64 = 0) -> Int64 {
        copy(membership, buffer, count, offset)
    }
    static func readControllers(buffer: UnsafeMutableRawPointer, count: Int, offset: Int64 = 0) -> Int64 {
        copy("#subsys_name\thierarchy\tnum_cgroups\tenabled\ndevices\t1\t2\t1\n", buffer, count, offset)
    }
}

var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !condition() { print("FAIL \(message)"); exit(1) }
}
let buffer = UnsafeMutableRawPointer.allocate(byteCount: 32768, alignment: 16)
func output(_ file: ProcFile) -> String {
    let length = ProcFiles.render(file, buffer: buffer, capacity: 32768)
    check(length >= 0, "render returned \(length)")
    return String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(length)), as: UTF8.self)
}
var caller = UserProcess(pid: 19, tgid: 17)
func identify(_ value: String) -> ProcFile? {
    value.utf8CString.withUnsafeBufferPointer { path in
        withUnsafeMutablePointer(to: &caller) { task in
            ProcFiles.identify(path: UnsafeRawPointer(path.baseAddress!).assumingMemoryBound(to: UInt8.self),
                length: path.count - 1, caller: task)
        }
    }
}
func readlink(_ path: String, capacity: Int = 256) -> String {
    guard let file = identify(path) else { fatalError("unknown link \(path)") }
    let length = ProcFiles.readlink(file, buffer: buffer, capacity: capacity)
    check(length >= 0, "readlink returned \(length)")
    return String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(length)), as: UTF8.self)
}

let executable = Array("/bin/probe (v1)".utf8)
let pathStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: executable.count)
pathStorage.initialize(from: executable, count: executable.count)
ProcessManager.snapshots[17] = ProcProcessSnapshot(pid: 17, tgid: 17, parent: 3, group: 17, session: 3,
    state: 83, threads: 4, startedTicks: 12340, userTicks: 456, systemTicks: 123,
    childUserTicks: 90, childSystemTicks: 80, minorFaults: 7, childMinorFaults: 2,
    root: 1, breakBase: 0x20000, stackTop: 0x80000, terminalDevice: 0x500, foregroundGroup: 17,
    signalPending: 0x100, signalBlocked: 0x200, signalIgnored: 0x400, signalCaught: 0x800,
    executable: UnsafePointer(pathStorage), executableLength: executable.count, exitCode: 0)
ProcessManager.snapshots[19] = ProcessManager.snapshots[17]
ProcessManager.snapshots[19]!.pid = 19
let processContext = UnsafeMutablePointer<VFSContext>.allocate(capacity: 1)
processContext.initialize(to: VFSContext())
ProcessManager.snapshots[17]!.context = processContext
ProcessManager.snapshots[19]!.context = processContext
POSIXVFS.nodes![2] = FixtureNode(kind: 10, serial: 91)

check(identify("/proc/self/stat")?.pid == 17, "self uses thread group")
check(identify("/proc/thread-self/status")?.pid == 19, "thread-self uses TID")
check(identify("/proc/19/status")?.pid == 19, "numeric task")
check(identify("/proc/2147483648/status") == nil, "PID overflow rejected")
check(identify("/proc/0/status") == nil, "PID zero rejected")
check(identify("/proc/self/ns/cgroup") == nil, "unsupported namespace not advertised")
check(identify("/sys/devices/system/cpu/online") != nil, "CPU path identified")
check(ProcFiles.render(ProcFile(kind: .cpuOnline), buffer: buffer, capacity: 32768) == -2, "CPU absent until configured")
ProcFiles.setOnlineCPUs(mask: 1)
let cpuInfo = output(ProcFile(kind: .cpuInfo))
check(cpuInfo.contains("processor\t: 0\n") && cpuInfo.contains("CPU implementer\t: 0x41\n"), "CPU identity from MIDR")
check(cpuInfo.contains("CPU architecture: 8\nCPU variant\t: 0x0\nCPU part\t: 0xd03\nCPU revision\t: 4"), "MIDR fields decoded")
check(!cpuInfo.lowercased().contains("bogomips"), "unmeasured bogomips absent")
check(output(ProcFile(kind: .cpuOnline)) == "0\n", "actual one CPU")
ProcFiles.setOnlineCPUs(mask: 0b110111)
check(output(ProcFile(kind: .cpuOnline)) == "0-2,4-5\n", "CPU range formatting")
ProcFiles.setOnlineCPUs(mask: 1)

check(output(ProcFile(kind: .mountinfo, pid: 17)).isEmpty, "no invented mounts")
check(ProcFiles.recordMount(path: "/", filesystem: "tmpfs", source: "tmpfs", options: "rw",
    superOptions: "rw", deviceMinor: 1) == 1, "root mount registration")
check(ProcFiles.recordMount(path: "/proc", filesystem: "proc", source: "proc", options: "rw,nosuid,nodev,noexec",
    superOptions: "rw", deviceMinor: 2) == 2, "proc mount registration")
check(ProcFiles.recordMount(path: "/sys/fs/cgroup/devices", filesystem: "cgroup", source: "cgroup", options: "rw",
    superOptions: "rw,devices", deviceMinor: 4) == 3, "devices mount registration")
let spaceMount = ProcFiles.recordMount(path: "/mnt/demo space", filesystem: "tmpfs", source: "tmpfs", options: "rw",
    superOptions: "rw", deviceMinor: 5)
check(spaceMount == 4, "escaped mount registration")
let mountInfo = output(ProcFile(kind: .mountinfo, pid: 17))
check(mountInfo.contains("1 1 0:1 / / rw - tmpfs tmpfs rw\n"), "root mount format")
check(mountInfo.contains("/sys/fs/cgroup/devices rw - cgroup cgroup rw,devices\n"), "real controller discovery")
check(mountInfo.contains("/mnt/demo\\040space"), "mount path escape")
check(Mounts.unregisterFixture(id: UInt32(spaceMount)), "unmount registered entry")
check(!output(ProcFile(kind: .mountinfo, pid: 17)).contains("demo"), "unmount changes next snapshot")

let stat = output(ProcFile(kind: .stat, pid: 17))
check(stat.hasPrefix("17 (probe (v1)) S 3 17 3 "), "stat comm and IDs")
let close = stat.lastIndex(of: ")")!
let fields = stat[stat.index(after: close)...].split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
check(fields.count == 50, "stat has all 52 fields")
check(fields[11] == "45" && fields[12] == "12", "CPU ticks converted to USER_HZ")
check(fields[19] == "1234", "boot-relative start time converted")
check(fields[20] == "90112" && fields[21] == "9", "actual virtual and resident accounting")
check(fields[23] == "65536" && fields[24] == "73728", "actual code range")
check(fields[44] == "131072", "actual break base")
let status = output(ProcFile(kind: .status, pid: 17))
check(status.contains("Tgid:\t17\nPid:\t17\nPPid:\t3"), "status IDs")
check(status.contains("VmSize:\t88 kB\nVmRSS:\t36 kB"), "status memory")
check(status.contains("Threads:\t4\n"), "status thread count")
ProcessManager.snapshots[17]!.threads = 7
check(output(ProcFile(kind: .status, pid: 17)).contains("Threads:\t7\n"), "status updates from task state")
check(status.contains("CapEff:\t000001ffffffffff\n"), "actual capability state exported")
ProcessManager.snapshots[17]!.credentials.effectiveUID = 1000
ProcessManager.snapshots[17]!.credentials.effective = 0
let changedCredentials = output(ProcFile(kind: .status, pid: 17))
check(changedCredentials.contains("Uid:\t0\t1000\t0\t0\n"), "current effective UID exported")
check(changedCredentials.contains("CapEff:\t0000000000000000\n"), "current effective capabilities exported")
let maps = output(ProcFile(kind: .maps, pid: 17))
check(maps.contains("00010000-00012000 r-xp 00000000 00:00 0\n"), "actual executable mapping")
check(maps.contains("00020000-00023000 rw-p 00000000 00:00 0 [heap]\n"), "actual heap mapping")
check(maps.contains("00030000-00031000 r--s 00004000 00:01 91\n"), "actual shared file mapping and inode")
check(maps.contains("00070000-00080000 rw-p 00000000 00:00 0 [stack]\n"), "actual stack mapping")
check(output(ProcFile(kind: .cgroup, pid: 17)) == Cgroups.membership, "actual cgroup membership callback")
Cgroups.membership = "1:devices:/\n"
check(output(ProcFile(kind: .cgroup, pid: 17)) == "1:devices:/\n", "membership updates")
check(output(ProcFile(kind: .cgroups)).contains("devices\t1\t2\t1\n"), "actual controllers callback")

buffer.initializeMemory(as: UInt8.self, repeating: 0xA5, count: 32768)
check(ProcFiles.render(ProcFile(kind: .status, pid: 17), buffer: buffer, capacity: 5) == -28, "snapshot truncation fails")
check(buffer.load(fromByteOffset: 5, as: UInt8.self) == 0xA5, "snapshot stays inside buffer")
check(ProcFiles.render(ProcFile(kind: .cgroup, pid: 17), buffer: buffer, capacity: 2) == -28, "callback truncation fails")
check(ProcFiles.render(ProcFile(kind: .cgroup, pid: 17), buffer: buffer, capacity: 0) == -28, "zero-capacity callback truncation fails")
check(ProcFiles.render(ProcFile(kind: .status, pid: 999), buffer: buffer, capacity: 32768) == -2, "missing task not fabricated")
check(readlink("/proc/self") == "17", "self symlink")
check(readlink("/proc/thread-self") == "17/task/19", "thread-self symlink")
check(readlink("/proc/self/exe") == "/bin/probe (v1)", "live executable path")
check(readlink("/proc/self/exe", capacity: 4) == "/bin", "readlink truncates without NUL")
buffer.initializeMemory(as: UInt8.self, repeating: 0xA5, count: 256)
check(SystemInfo.write(buffer: buffer) == 0, "sysinfo formatter result")
check(buffer.load(as: Int64.self) == 123, "sysinfo uptime seconds")
check(buffer.load(fromByteOffset: 8, as: UInt64.self) == 65536 && buffer.load(fromByteOffset: 16, as: UInt64.self) == 32768,
      "sysinfo measured load fixed-point units")
check(buffer.load(fromByteOffset: 32, as: UInt64.self) == 20_971_520, "sysinfo actual heap plus frame pool")
check(buffer.load(fromByteOffset: 40, as: UInt64.self) == 6_930_432, "sysinfo actual free heap plus free frames")
check(buffer.load(fromByteOffset: 48, as: UInt64.self) == 69_632, "sysinfo actual shared memory")
check(buffer.load(fromByteOffset: 80, as: UInt16.self) == 9 && buffer.load(fromByteOffset: 104, as: UInt32.self) == 1,
      "sysinfo task count and bytes unit at ABI offsets")
check(buffer.load(fromByteOffset: 56, as: UInt64.self) == 0 && buffer.load(fromByteOffset: 64, as: UInt64.self) == 0 &&
      buffer.load(fromByteOffset: 88, as: UInt64.self) == 0, "sysinfo has no fabricated buffers/swap/highmem")
check(buffer.load(fromByteOffset: 112, as: UInt8.self) == 0xA5, "sysinfo is exactly 112 bytes")
let memoryInfo = output(ProcFile(kind: .memInfo))
check(memoryInfo.contains("MemTotal:       20480 kB\n") && memoryInfo.contains("MemFree:        6768 kB\n"),
      "meminfo uses actual allocator and frame pool totals")
check(memoryInfo.contains("MemAvailable:   6768 kB\n") && memoryInfo.contains("Shmem:          68 kB\n"),
      "meminfo conservative availability and actual shared frames")
ProcessManager.snapshots[17]!.oomScoreAdjustment = -123
check(output(ProcFile(kind: .oomScoreAdjustment, pid: 17)) == "-123\n", "OOM score adjustment comes from current process state")
print("PASS \(checks) dynamic proc/sysinfo format, bounds, maps, clocks, mounts and membership checks")
