// Read-only process/VM snapshots. The VFS takes one snapshot per open file
// description so short reads, pread and dup observe consistent contents.
// All inputs and outputs here are kernel pointers. Callers keep IRQs masked
// while looking up a task and consuming its borrowed executable path.
struct ProcProcessSnapshot {
    var pid: Int32 = 0
    var tgid: Int32 = 0
    var parent: Int32 = 0
    var group: Int32 = 0
    var session: Int32 = 0
    var state: UInt8 = 82 // R, S, T or Z
    var threads: UInt32 = 0
    // Durations and boot-relative start time use the hardware counter unit.
    var startedTicks: UInt64 = 0
    var userTicks: UInt64 = 0
    var systemTicks: UInt64 = 0
    var childUserTicks: UInt64 = 0
    var childSystemTicks: UInt64 = 0
    var minorFaults: UInt64 = 0
    var childMinorFaults: UInt64 = 0
    var root: UInt64 = 0
    var breakBase: UInt64 = 0
    var stackTop: UInt64 = 0
    var terminalDevice: UInt64 = 0
    var foregroundGroup: Int32 = -1
    var signalPending: UInt64 = 0
    var signalBlocked: UInt64 = 0
    var signalIgnored: UInt64 = 0
    var signalCaught: UInt64 = 0
    var executable: UnsafePointer<UInt8>? = nil
    var executableLength: Int = 0
    // Borrowed from the live process's owned executable lease. Proc consumers
    // use the actual inode/mount, including after rename, unlink or chroot.
    var executableFile: ExecutableFile? = nil
    var exitCode: Int32 = 0
    var credentials = ProcessCredentials()
    var namespaces = TaskNamespaces()
    var oomScoreAdjustment: Int32 = 0
    var context: UnsafeMutablePointer<VFSContext>? = nil
}

enum ProcFileKind {
    case stat, status, maps, mountinfo, mounts, cgroup, cgroups, oomScoreAdjustment
    case cpuOnline, cpuPossible, cpuPresent, cpuInfo, memInfo
    case selfLink, threadSelfLink, executableLink
}

struct ProcFile {
    var kind: ProcFileKind
    var pid: Int32 = 0
    var tgid: Int32 = 0
    var pidNamespace: Int32 = 0
}

// A bounded writer counts the complete output even after its buffer fills.
// Rendering can therefore reject truncation instead of publishing a malformed
// snapshot. readlink deliberately returns the truncated prefix, as Linux does.
private struct ProcText {
    var bytes: UnsafeMutablePointer<UInt8>
    var capacity: Int
    var count: Int = 0

    mutating func byte(_ value: UInt8) {
        if count < capacity { bytes[count] = value }
        count += 1
    }

    mutating func text(_ value: StaticString) {
        for i in 0..<value.utf8CodeUnitCount { byte(value.utf8Start[i]) }
    }

    mutating func text(_ value: UnsafePointer<UInt8>, length: Int) {
        for i in 0..<length { byte(value[i]) }
    }

    mutating func unsigned(_ value: UInt64) {
        var divisor: UInt64 = 1
        while value / divisor >= 10 { divisor *= 10 }
        var remaining = value
        while divisor != 0 {
            byte(UInt8(remaining / divisor) + 48)
            remaining %= divisor
            divisor /= 10
        }
    }

    mutating func signed(_ value: Int64) {
        if value < 0 {
            byte(45)
            unsigned((UInt64(bitPattern: value) ^ UInt64.max) &+ 1)
        } else { unsigned(UInt64(value)) }
    }

    mutating func hex(_ value: UInt64, width: Int = 1) {
        var digits = 1
        var remaining = value >> 4
        while remaining != 0 { digits += 1; remaining >>= 4 }
        if digits < width { digits = width }
        for i in 0..<digits {
            let nibble = UInt8((value >> UInt64((digits - i - 1) * 4)) & 15)
            byte(nibble < 10 ? nibble + 48 : nibble + 87)
        }
    }

    mutating func field(_ value: UInt64) { byte(32); unsigned(value) }
    mutating func signedField(_ value: Int64) { byte(32); signed(value) }

    mutating func escaped(_ value: UnsafePointer<UInt8>, length: Int) {
        for i in 0..<length {
            let character = value[i]
            if character == 32 { text("\\040") }
            else if character == 9 { text("\\011") }
            else if character == 10 { text("\\012") }
            else if character == 92 { text("\\134") }
            else { byte(character) }
        }
    }
}

enum ProcFiles {
    private static var cpuMask: UInt64 = 0

    static func recordMount(path: StaticString, filesystem: StaticString, source: StaticString,
                            options: StaticString, superOptions: StaticString,
                            deviceMinor: UInt32, parentID: UInt32 = 1) -> Int32 {
        var flags: UInt64 = 0
        var offset = 0
        while offset < options.utf8CodeUnitCount {
            let start = offset
            while offset < options.utf8CodeUnitCount && options.utf8Start[offset] != 44 { offset += 1 }
            let part = options.utf8Start.advanced(by: start), count = offset - start
            if equal(part, count, "ro") { flags |= 1 }
            if equal(part, count, "nosuid") { flags |= 2 }
            if equal(part, count, "nodev") { flags |= 4 }
            if equal(part, count, "noexec") { flags |= 8 }
            offset += 1
        }
        return Mounts.registerPseudo(path: path, filesystem: filesystem, source: source,
            flags: flags, deviceMinor: deviceMinor)
    }

    static func setOnlineCPUs(mask: UInt64) { cpuMask = mask }

    private static func equal(_ value: UnsafePointer<UInt8>, _ length: Int, _ expected: StaticString) -> Bool {
        if length != expected.utf8CodeUnitCount { return false }
        for i in 0..<length where value[i] != expected.utf8Start[i] { return false }
        return true
    }

    static func identify(path: UnsafePointer<UInt8>, length: Int,
                         caller: UnsafeMutablePointer<UserProcess>) -> ProcFile? {
        if equal(path, length, "/proc/mounts") { return ProcFile(kind: .mounts) }
        if equal(path, length, "/proc/cgroups") { return ProcFile(kind: .cgroups) }
        if equal(path, length, "/proc/cpuinfo") { return ProcFile(kind: .cpuInfo) }
        if equal(path, length, "/proc/meminfo") { return ProcFile(kind: .memInfo) }
        if equal(path, length, "/sys/devices/system/cpu/online") { return ProcFile(kind: .cpuOnline) }
        if equal(path, length, "/sys/devices/system/cpu/possible") { return ProcFile(kind: .cpuPossible) }
        if equal(path, length, "/sys/devices/system/cpu/present") { return ProcFile(kind: .cpuPresent) }
        guard length > 6, equal(path, 6, "/proc/") else { return nil }
        var end = 6
        while end < length && path[end] != 47 { end += 1 }
        let part = path.advanced(by: 6)
        var pid: Int32 = 0
        let isSelf = equal(part, end - 6, "self")
        let isThreadSelf = equal(part, end - 6, "thread-self")
        if isSelf { pid = caller.pointee.tgid }
        else if isThreadSelf { pid = caller.pointee.pid }
        else {
            if end == 6 { return nil }
            for i in 6..<end {
                let digit = path[i]
                if digit < 48 || digit > 57 || pid > (Int32.max - Int32(digit - 48)) / 10 { return nil }
                pid = pid * 10 + Int32(digit - 48)
            }
            if pid == 0 { return nil }
        }
        if end == length {
            if isSelf { return ProcFile(kind: .selfLink, pid: pid, tgid: caller.pointee.tgid) }
            if isThreadSelf { return ProcFile(kind: .threadSelfLink, pid: pid, tgid: caller.pointee.tgid) }
            return nil
        }
        let name = path.advanced(by: end + 1)
        let count = length - end - 1
        var kind: ProcFileKind
        if equal(name, count, "stat") { kind = .stat }
        else if equal(name, count, "status") { kind = .status }
        else if equal(name, count, "maps") { kind = .maps }
        else if equal(name, count, "mountinfo") { kind = .mountinfo }
        else if equal(name, count, "mounts") { kind = .mounts }
        else if equal(name, count, "cgroup") { kind = .cgroup }
        else if equal(name, count, "exe") { kind = .executableLink }
        else if equal(name, count, "oom_score_adj") { kind = .oomScoreAdjustment }
        else { return nil }
        return ProcFile(kind: kind, pid: pid, tgid: caller.pointee.tgid)
    }

    private static func ticks(_ value: UInt64) -> UInt64 {
        let frequency = Clock.ticksPerSecond()
        return (value / frequency) * 100 + (value % frequency) * 100 / frequency
    }

    private static func command(_ process: ProcProcessSnapshot, writer: inout ProcText) {
        guard let path = process.executable, process.executableLength > 0 else { return }
        var start = 0
        for i in 0..<process.executableLength where path[i] == 47 { start = i + 1 }
        // Linux TASK_COMM_LEN includes the terminating NUL: at most 15 bytes.
        let length = process.executableLength - start
        writer.text(path.advanced(by: start), length: length < 15 ? length : 15)
    }

    private static func stat(_ process: ProcProcessSnapshot, writer: inout ProcText) {
        writer.signed(Int64(process.pid)); writer.text(" ("); command(process, writer: &writer)
        writer.text(") "); writer.byte(process.state)
        writer.signedField(Int64(process.parent)); writer.signedField(Int64(process.group))
        writer.signedField(Int64(process.session)); writer.field(process.terminalDevice)
        writer.signedField(Int64(process.foregroundGroup)); writer.field(0) // flags
        writer.field(process.minorFaults); writer.field(process.childMinorFaults)
        writer.field(0); writer.field(0) // No swap or file-backed demand I/O.
        writer.field(ticks(process.userTicks)); writer.field(ticks(process.systemTicks))
        writer.field(ticks(process.childUserTicks)); writer.field(ticks(process.childSystemTicks))
        writer.field(20); writer.field(0) // SCHED_OTHER priority, nice 0.
        writer.field(UInt64(process.threads)); writer.field(0)
        writer.field(ticks(process.startedTicks)); writer.field(VirtualMemory.virtualBytes(root: process.root))
        writer.field(VirtualMemory.residentPages(root: process.root)); writer.field(UInt64.max)
        // Executable range is obtained from the live page tables, including
        // eager ELF text. Optional legacy address fields remain unexported.
        var codeStart: UInt64 = 0
        var codeEnd: UInt64 = 0
        VirtualMemory.visitMappings(root: process.root) { start, end, protection, _, _, _ in
            if protection & 4 != 0 && start != Signals.trampolineAddress {
                if codeStart == 0 || start < codeStart { codeStart = start }
                if end > codeEnd { codeEnd = end }
            }
            return true
        }
        writer.field(codeStart); writer.field(codeEnd); writer.field(process.stackTop)
        writer.field(0); writer.field(0) // Kernel SP and IP are not disclosed.
        writer.field(process.signalPending); writer.field(process.signalBlocked)
        writer.field(process.signalIgnored); writer.field(process.signalCaught)
        writer.field(0); writer.field(0); writer.field(0) // wchan and obsolete swap counts
        writer.field(17); writer.field(0); writer.field(0); writer.field(0) // SIGCHLD, CPU, rtprio, policy
        writer.field(0); writer.field(0); writer.field(0) // No block I/O delay accounting, guests.
        writer.field(0); writer.field(0); writer.field(process.breakBase)
        writer.field(0); writer.field(0); writer.field(0); writer.field(0) // arg/env addresses unexported
        writer.signedField(Int64(process.exitCode)); writer.byte(10)
    }

    private static func status(_ process: ProcProcessSnapshot, writer: inout ProcText) {
        writer.text("Name:\t"); command(process, writer: &writer)
        writer.text("\nState:\t"); writer.byte(process.state)
        if process.state == 90 { writer.text(" (zombie)") }
        else if process.state == 84 { writer.text(" (stopped)") }
        else if process.state == 83 { writer.text(" (sleeping)") }
        else { writer.text(" (running)") }
        writer.text("\nTgid:\t"); writer.signed(Int64(process.tgid))
        writer.text("\nPid:\t"); writer.signed(Int64(process.pid))
        writer.text("\nPPid:\t"); writer.signed(Int64(process.parent))
        let credentials = process.credentials
        writer.text("\nTracerPid:\t0\nUid:\t"); writer.unsigned(UInt64(credentials.realUID))
        writer.byte(9); writer.unsigned(UInt64(credentials.effectiveUID))
        writer.byte(9); writer.unsigned(UInt64(credentials.savedUID))
        writer.byte(9); writer.unsigned(UInt64(credentials.filesystemUID))
        writer.text("\nGid:\t"); writer.unsigned(UInt64(credentials.realGID))
        writer.byte(9); writer.unsigned(UInt64(credentials.effectiveGID))
        writer.byte(9); writer.unsigned(UInt64(credentials.savedGID))
        writer.byte(9); writer.unsigned(UInt64(credentials.filesystemGID))
        writer.text("\nGroups:\t")
        for i in 0..<credentials.groupCount {
            if i != 0 { writer.byte(32) }
            writer.unsigned(UInt64(credentials.group(at: i)))
        }
        writer.text("\nFDSize:\t")
        writer.unsigned(UInt64(POSIXVFS.maximumDescriptors))
        writer.text("\nVmSize:\t"); writer.unsigned(VirtualMemory.virtualBytes(root: process.root) / 1024)
        writer.text(" kB\nVmRSS:\t"); writer.unsigned(VirtualMemory.residentPages(root: process.root) * 4)
        writer.text(" kB\nVmSwap:\t0 kB\nThreads:\t"); writer.unsigned(UInt64(process.threads))
        writer.text("\nSigPnd:\t"); writer.hex(process.signalPending, width: 16)
        writer.text("\nSigBlk:\t"); writer.hex(process.signalBlocked, width: 16)
        writer.text("\nSigIgn:\t"); writer.hex(process.signalIgnored, width: 16)
        writer.text("\nSigCgt:\t"); writer.hex(process.signalCaught, width: 16)
        writer.text("\nCapInh:\t"); writer.hex(credentials.inheritable, width: 16)
        writer.text("\nCapPrm:\t"); writer.hex(credentials.permitted, width: 16)
        writer.text("\nCapEff:\t"); writer.hex(credentials.effective, width: 16)
        writer.text("\nCapBnd:\t"); writer.hex(credentials.bounding, width: 16)
        writer.text("\nCapAmb:\t"); writer.hex(credentials.ambient, width: 16)
        writer.text("\nNoNewPrivs:\t"); writer.byte(credentials.noNewPrivileges ? 49 : 48)
        writer.text("\nCpus_allowed:\t"); writer.hex(cpuMask, width: 8)
        writer.text("\nCpus_allowed_list:\t"); cpuList(writer: &writer)
        writer.byte(10)
    }

    private static func memoryMaps(_ process: ProcProcessSnapshot, writer: inout ProcText) {
        VirtualMemory.visitMappings(root: process.root) { start, end, protection, shared, node, offset in
            writer.hex(start, width: 8); writer.byte(45); writer.hex(end, width: 8); writer.byte(32)
            writer.byte(protection & 1 != 0 ? 114 : 45)
            writer.byte(protection & 2 != 0 ? 119 : 45)
            writer.byte(protection & 4 != 0 ? 120 : 45)
            writer.byte(shared ? 115 : 112); writer.byte(32); writer.hex(offset, width: 8)
            if node >= 0, node < POSIXVFS.maximumNodes, let nodes = POSIXVFS.nodes, nodes[node].kind != 0 {
                writer.text(" 00:01 "); writer.unsigned(nodes[node].serial)
            } else { writer.text(" 00:00 0") }
            if process.stackTop != 0 && start <= process.stackTop &- 1 && end >= process.stackTop { writer.text(" [stack]") }
            else if start <= process.breakBase && process.breakBase < end { writer.text(" [heap]") }
            writer.byte(10)
            return true
        }
    }

    private static func mountedFilesystems(_ file: ProcFile, buffer: UnsafeMutableRawPointer, capacity: Int) -> Int64 {
        let pid = file.pid != 0 ? file.pid : (ProcessManager.currentProcess()?.pointee.tgid ?? 0)
        if Namespaces.visibleID(global: pid, in: file.pidNamespace) == 0 { return -2 }
        guard let context = ProcessManager.procSnapshot(pid: pid)?.context else { return -2 }
        let result = Mounts.renderProc(context, mountInfo: file.kind == .mountinfo,
            buffer: buffer, count: capacity)
        if result < 0 || result < Int64(capacity) { return result }
        var tail: UInt8 = 0
        let more = withUnsafeMutablePointer(to: &tail) {
            Mounts.renderProc(context, mountInfo: file.kind == .mountinfo, buffer: $0, count: 1, offset: result)
        }
        return more == 0 ? result : (more < 0 ? more : -28)
    }

    static func mayInspect(pid: Int32) -> Bool {
        guard let target = ProcessManager.procSnapshot(pid: pid) else { return false }
        guard let caller = ProcessManager.currentProcess() else { return true }
        if caller.pointee.tgid == target.tgid { return true }
        return Credentials.mayInspect(caller: caller.pointee.credentials, target: target.credentials)
    }

    private static func cpuList(writer: inout ProcText) {
        var first = true
        var cpu = 0
        while cpu < 64 {
            if cpuMask & (UInt64(1) << UInt64(cpu)) == 0 { cpu += 1; continue }
            let start = cpu
            while cpu + 1 < 64 && cpuMask & (UInt64(1) << UInt64(cpu + 1)) != 0 { cpu += 1 }
            if !first { writer.byte(44) }; first = false
            writer.unsigned(UInt64(start))
            if cpu != start { writer.byte(45); writer.unsigned(UInt64(cpu)) }
            cpu += 1
        }
    }

    private static func cpuInformation(writer: inout ProcText) {
        let midr = arch_cpu_midr()
        for cpu in 0..<64 where cpuMask & (UInt64(1) << UInt64(cpu)) != 0 {
            writer.text("processor\t: "); writer.unsigned(UInt64(cpu))
            // This kernel runs AArch64 ARMv8 with FP/ASIMD enabled and saves
            // their register state. Other optional ISA extensions are omitted.
            writer.text("\nFeatures\t: fp asimd\nCPU implementer\t: 0x")
            writer.hex((midr >> 24) & 255, width: 2)
            writer.text("\nCPU architecture: 8\nCPU variant\t: 0x")
            writer.hex((midr >> 20) & 15)
            writer.text("\nCPU part\t: 0x"); writer.hex((midr >> 4) & 4095, width: 3)
            writer.text("\nCPU revision\t: "); writer.unsigned(midr & 15)
            writer.text("\n\n")
        }
    }

    static func render(_ file: ProcFile, buffer: UnsafeMutableRawPointer, capacity: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if capacity < 0 { return -22 }
        var writer = ProcText(bytes: buffer.assumingMemoryBound(to: UInt8.self), capacity: capacity)
        switch file.kind {
        case .oomScoreAdjustment:
            guard let process = ProcessManager.procSnapshot(pid: file.pid),
                  Namespaces.visibleID(global: file.pid, in: file.pidNamespace) != 0 else { return -2 }
            writer.signed(Int64(process.oomScoreAdjustment)); writer.byte(10)
        case .cpuOnline, .cpuPossible, .cpuPresent:
            if cpuMask == 0 { return -2 }
            cpuList(writer: &writer); writer.byte(10)
        case .cpuInfo:
            if cpuMask == 0 { return -2 }
            cpuInformation(writer: &writer)
        case .memInfo:
            let total = UInt64(VirtualMemory.pageCount) * VirtualMemory.pageSize + arch_heap_end() - arch_heap_start()
            let free = (UInt64(VirtualMemory.pageCount) - VirtualMemory.usedPages()) * VirtualMemory.pageSize + Heap.freeBytes()
            writer.text("MemTotal:       "); writer.unsigned(total / 1024); writer.text(" kB\nMemFree:        ")
            writer.unsigned(free / 1024); writer.text(" kB\nMemAvailable:   "); writer.unsigned(free / 1024)
            writer.text(" kB\nBuffers:        0 kB\nSwapCached:     0 kB\nSwapTotal:      0 kB\nSwapFree:       0 kB\nShmem:          ")
            writer.unsigned(VirtualMemory.sharedMemoryPages() * VirtualMemory.pageSize / 1024); writer.text(" kB\n")
        case .mounts, .mountinfo:
            return mountedFilesystems(file, buffer: buffer, capacity: capacity)
        case .cgroups, .cgroup:
            if file.kind == .cgroup && ProcessManager.procSnapshot(pid: file.pid) == nil { return -2 }
            let result = file.kind == .cgroup
                ? Cgroups.readProcMembership(tid: file.pid, buffer: buffer, count: capacity)
                : Cgroups.readControllers(buffer: buffer, count: capacity)
            if result < 0 || result < Int64(capacity) { return result }
            var next: UInt8 = 0
            let more = withUnsafeMutablePointer(to: &next) { tail in
                file.kind == .cgroup
                    ? Cgroups.readProcMembership(tid: file.pid, buffer: tail, count: 1, offset: result)
                    : Cgroups.readControllers(buffer: tail, count: 1, offset: result)
            }
            return more == 0 ? result : (more < 0 ? more : -28)
        case .stat, .status, .maps:
            guard var process = ProcessManager.procSnapshot(pid: file.pid) else { return -2 }
            process.pid = Namespaces.visibleID(global: process.pid, in: file.pidNamespace)
            if process.pid == 0 { return -2 }
            process.tgid = Namespaces.visibleID(global: process.tgid, in: file.pidNamespace)
            process.parent = Namespaces.visibleID(global: process.parent, in: file.pidNamespace)
            process.group = Namespaces.visibleID(global: process.group, in: file.pidNamespace)
            process.session = Namespaces.visibleID(global: process.session, in: file.pidNamespace)
            if process.foregroundGroup >= 0 { process.foregroundGroup = Namespaces.visibleID(global: process.foregroundGroup, in: file.pidNamespace) }
            if file.kind == .stat { stat(process, writer: &writer) }
            else if file.kind == .status { status(process, writer: &writer) }
            else {
                if !mayInspect(pid: file.pid) { return -13 }
                memoryMaps(process, writer: &writer)
            }
        case .selfLink, .threadSelfLink, .executableLink: return -22
        }
        return writer.count <= capacity ? Int64(writer.count) : -28
    }

    static func readlink(_ file: ProcFile, buffer: UnsafeMutableRawPointer, capacity: Int) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if capacity <= 0 { return -22 }
        var writer = ProcText(bytes: buffer.assumingMemoryBound(to: UInt8.self), capacity: capacity)
        switch file.kind {
        case .selfLink:
            let visible = Namespaces.visibleID(global: file.pid, in: file.pidNamespace)
            if visible == 0 { return -2 }
            writer.signed(Int64(visible))
        case .threadSelfLink:
            let visible = Namespaces.visibleID(global: file.pid, in: file.pidNamespace)
            if visible == 0 { return -2 }
            writer.signed(Int64(Namespaces.visibleID(global: file.tgid, in: file.pidNamespace)))
            writer.text("/task/"); writer.signed(Int64(visible))
        case .executableLink:
            if Namespaces.visibleID(global: file.pid, in: file.pidNamespace) == 0 { return -2 }
            if !mayInspect(pid: file.pid) { return -13 }
            guard let process = ProcessManager.procSnapshot(pid: file.pid),
                  let executable = process.executable, process.executableLength > 0 else { return -2 }
            writer.text(executable, length: process.executableLength)
        default: return -22
        }
        return Int64(writer.count < capacity ? writer.count : capacity)
    }
}
