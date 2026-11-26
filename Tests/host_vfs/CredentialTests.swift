func runCredentialChecks() {
    runCredentialTransitionChecks()
    runCredentialABIChecks()
    runCredentialNamespaceChecks()
    let baseline = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    let fd = Int32(vopen(c, "/tmp/owner-check", 0xc2, 0o6755))
    expect(fd >= 0, "ownership fixture create")
    expect(POSIXVFS.fchown(c, fd: fd, uid: 1000, gid: 20) == 0, "CAP_CHOWN changes both file IDs")
    expect(POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0
        && statBuffer.load(fromByteOffset: 24, as: UInt32.self) == 1000
        && statBuffer.load(fromByteOffset: 28, as: UInt32.self) == 20,
        "stat exports actual uid and gid in AArch64 ABI")
    expect(statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o6000 == 0,
        "ownership change clears executable set-ID privileges")
    var owner = ProcessCredentials()
    owner.realUID = 1000; owner.effectiveUID = 1000; owner.savedUID = 1000; owner.filesystemUID = 1000
    owner.realGID = 30; owner.effectiveGID = 30; owner.savedGID = 30; owner.filesystemGID = 30
    owner.permitted = 0; owner.effective = 0
    expect(POSIXVFS.fchown(c, fd: fd, uid: UInt32.max, gid: 30, credentials: owner) == 0,
        "unprivileged owner may choose its own group")
    expect(POSIXVFS.fchown(c, fd: fd, uid: 0, gid: UInt32.max, credentials: owner) == -1,
        "unprivileged owner cannot change owner UID")
    expect(POSIXVFS.fchown(c, fd: fd, uid: UInt32.max, gid: 77, credentials: owner) == -1,
        "unprivileged owner cannot choose unrelated group")
    var stranger = owner; stranger.filesystemUID = 1001
    expect(POSIXVFS.fchown(c, fd: fd, uid: UInt32.max, gid: 30, credentials: stranger) == -1,
        "unprivileged nonowner cannot chown even to unchanged IDs")
    expect(POSIXVFS.fchown(c, fd: fd, uid: UInt32.max, gid: UInt32.max, credentials: owner) == 0
        && POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0
        && statBuffer.load(fromByteOffset: 24, as: UInt32.self) == 1000
        && statBuffer.load(fromByteOffset: 28, as: UInt32.self) == 30,
        "independent -1 ownership sentinels preserve IDs")
    let empty: StaticString = ""
    expect(POSIXVFS.chownAt(c, dirfd: fd, path: empty.utf8Start, length: 0,
        uid: 42, gid: UInt32.max, flags: 0x1000) == 0, "fchownat AT_EMPTY_PATH targets open inode")
    expect(path("/tmp/owner-check") { POSIXVFS.chownAt(c, dirfd: -100, path: $0, length: $1,
        uid: UInt32.max, gid: 43, flags: 0x100) } == 0, "fchownat pathname and nofollow flag")
    expect(path("/tmp/owner-check") { POSIXVFS.chownAt(c, dirfd: -100, path: $0, length: $1,
        uid: 0, gid: 0, flags: 8) } == -22, "fchownat rejects invalid flags without mutation")
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(c, fd: fd)!].node)
    POSIXVFS.nodes![node].readOnly = true
    expect(POSIXVFS.fchown(c, fd: fd, uid: 0, gid: 0) == -30, "read-only inode blocks privileged ownership mutation")
    POSIXVFS.nodes![node].readOnly = false
    expect(unlink(c, "/tmp/owner-check") == 0
        && POSIXVFS.fchown(c, fd: fd, uid: 55, gid: 66) == 0
        && POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0
        && statBuffer.load(fromByteOffset: 24, as: UInt32.self) == 55,
        "fchown works after last namespace link is removed")
    expect(POSIXVFS.close(c, fd: fd) == 0 && POSIXVFS.fchown(c, fd: fd, uid: 0, gid: 0) == -9,
        "closed ownership descriptor returns EBADF")
    expect(mkdir(c, "/tmp/group-owner", 0o2775) == 0, "setgid ownership directory")
    expect(path("/tmp/group-owner") { POSIXVFS.chownAt(c, dirfd: -100, path: $0, length: $1,
        uid: 1000, gid: 77) } == 0, "directory ownership preserves setgid inheritance")
    let oldTID = hostCurrentTID, oldCredentials = hostCredentials
    hostCurrentTID = 900; hostCredentials = owner
    let owned = Int32(vopen(c, "/tmp/group-owner/child", 0xc2))
    expect(owned >= 0 && POSIXVFS.fstat(c, fd: owned, buffer: statBuffer) == 0
        && statBuffer.load(fromByteOffset: 24, as: UInt32.self) == 1000
        && statBuffer.load(fromByteOffset: 28, as: UInt32.self) == 77,
        "new file inherits caller fsuid and setgid parent group")
    expect(POSIXVFS.socketPair(c, domain: 1, type: 1, protocol: 0, owner: 900, output: pipeBuffer) == 0,
        "nonroot socketpair credential fixture")
    var peerLength = 0
    expect(POSIXVFS.socketOption(c, fd: pipeBuffer[0], level: 1, option: 17,
        value: statBuffer, capacity: 12, length: &peerLength) == 0 && peerLength == 12
        && statBuffer.load(fromByteOffset: 4, as: UInt32.self) == 1000
        && statBuffer.load(fromByteOffset: 8, as: UInt32.self) == 30,
        "SO_PEERCRED publishes actual UID/GID snapshot")
    hostCredentials.effectiveUID = 2000; hostCredentials.effectiveGID = 2000
    expect(POSIXVFS.socketOption(c, fd: pipeBuffer[1], level: 1, option: 17,
        value: statBuffer, capacity: 12, length: &peerLength) == 0
        && statBuffer.load(fromByteOffset: 4, as: UInt32.self) == 1000,
        "later identity changes do not rewrite established peer credentials")
    expect(POSIXVFS.close(c, fd: pipeBuffer[0]) == 0 && POSIXVFS.close(c, fd: pipeBuffer[1]) == 0,
        "credential socketpair cleanup")
    hostCurrentTID = oldTID; hostCredentials = oldCredentials
    expect(POSIXVFS.close(c, fd: owned) == 0 && unlink(c, "/tmp/group-owner/child") == 0
        && unlink(c, "/tmp/group-owner", directory: true) == 0, "ownership fixture cleanup")
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == baseline, "ownership metadata adds no per-inode allocation leak")
}

func runCredentialNamespaceChecks() {
    expect(Namespaces.initialize(), "peer credential namespace table initialized")
    let baseline = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    let oldTID = hostCurrentTID, oldCredentials = hostCredentials, oldNamespaces = hostNamespaces
    let (created, error) = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 910,
        globalTGID: 910, thread: false, flags: Namespaces.newPID)
    expect(error == 0 && created != nil, "peer credential PID namespace fixture")
    let first = created!
    Namespaces.commitTask(first)
    hostCurrentTID = 910; hostCredentials = ProcessCredentials(); hostNamespaces = first
    expect(POSIXVFS.socketPair(c, domain: 1, type: 1, protocol: 0, owner: 910, output: pipeBuffer) == 0,
        "PID namespace socketpair credential snapshot")
    var length = 0
    func peerPID(_ fd: Int32) -> Int32 {
        expect(POSIXVFS.socketOption(c, fd: fd, level: 1, option: 17,
            value: statBuffer, capacity: 12, length: &length) == 0 && length == 12,
            "PID namespace SO_PEERCRED lookup")
        return statBuffer.load(as: Int32.self)
    }
    expect(peerPID(pipeBuffer[0]) == 1, "SO_PEERCRED uses caller-visible PID namespace alias")
    hostNamespaces = TaskNamespaces()
    expect(peerPID(pipeBuffer[0]) == 910, "ancestor namespace sees the peer's global PID")
    let sibling = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 911,
        globalTGID: 911, thread: false, flags: Namespaces.newPID).0!
    Namespaces.commitTask(sibling)
    hostNamespaces = sibling
    expect(peerPID(pipeBuffer[0]) == 0, "sibling PID namespace cannot see peer identity")
    Namespaces.releaseTask(sibling)
    hostNamespaces = first
    Namespaces.releaseTask(first)
    expect(peerPID(pipeBuffer[0]) == 1, "socket identity pin preserves peer PID alias after task reap")
    expect(POSIXVFS.close(c, fd: pipeBuffer[0]) == 0 && peerPID(pipeBuffer[1]) == 1,
        "remaining endpoint keeps peer identity after remote close")
    expect(POSIXVFS.close(c, fd: pipeBuffer[1]) == 0
        && Namespaces.visibleID(global: 910, in: first.activePID) == 0
        && Namespaces.pidIdentifier(first.activePID) == 0,
        "final socket close releases PID identity and namespace lifetime")
    hostCurrentTID = oldTID; hostCredentials = oldCredentials; hostNamespaces = oldNamespaces
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == baseline, "namespace peer credential fixture reclaims its allocations")
}

func runCredentialABIChecks() {
    let before = VirtualMemory.usedPages()
    let root = VirtualMemory.create()!
    let address: UInt64 = 0x350000
    expect(VirtualMemory.map(root: root, address: address, length: 4096, protection: 3), "credential ABI user page")
    let user = UnsafeMutableRawPointer(bitPattern: UInt(VirtualMemory.translate(root: root, address: address, write: true)!))!
    let process = UnsafeMutablePointer<UserProcess>.allocate(capacity: 1)
    process.initialize(to: UserProcess(pid: 701, tgid: 701, root: root, parentDeathSignal: 12))
    user.storeBytes(of: UInt32(0), as: UInt32.self)
    user.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
    expect(Credentials.syscall(process, number: 90, a: address, b: address + 16) == -22
        && user.load(as: UInt32.self) == 0x20080522, "capget negotiates unknown ABI version through checked usercopy")
    expect(Credentials.syscall(process, number: 90, a: address, b: address + 16) == 0
        && user.load(fromByteOffset: 16, as: UInt32.self) == UInt32.max
        && user.load(fromByteOffset: 28, as: UInt32.self) == 0x1ff,
        "capget writes two Linux v3 capability words")
    expect(Credentials.syscall(process, number: 90, a: 0, b: address + 16) == -14,
        "capget rejects inaccessible user header")
    expect(Credentials.syscall(process, number: 90, a: address + 4092, b: 0) == 0
        && user.load(fromByteOffset: 4092, as: UInt32.self) == 0x20080522,
        "libcap version probe needs only the readable version word")
    user.storeBytes(of: UInt32.max, toByteOffset: 16, as: UInt32.self)
    user.storeBytes(of: UInt32.max, toByteOffset: 20, as: UInt32.self)
    user.storeBytes(of: UInt32.max, toByteOffset: 28, as: UInt32.self)
    user.storeBytes(of: UInt32.max, toByteOffset: 32, as: UInt32.self)
    expect(Credentials.syscall(process, number: 91, a: address, b: address + 16) == 0
        && process.pointee.credentials.permitted == LinuxCapability.mask,
        "Linux capset ABI masks nonexistent high capability bits")
    for i in 0..<6 { user.storeBytes(of: UInt32(i < 3 ? 1 : 0), toByteOffset: 16 + i * 4, as: UInt32.self) }
    expect(Credentials.syscall(process, number: 91, a: address, b: address + 16) == 0
        && process.pointee.credentials.permitted == 1 && process.pointee.credentials.effective == 1,
        "capset mutates actual per-task state from Linux wire layout")
    user.storeBytes(of: UInt32(129), toByteOffset: 20, as: UInt32.self)
    expect(Credentials.syscall(process, number: 91, a: address, b: address + 16) == -1
        && process.pointee.credentials.permitted == 1, "capset ABI rejects re-adding discarded permitted bit")
    expect(Credentials.syscall(process, number: 146, a: 1000) == -1 && process.pointee.parentDeathSignal == 12,
        "denied setuid leaves both credentials and parent-death signal intact")
    process.pointee.credentials = ProcessCredentials()
    user.storeBytes(of: UInt32(30), toByteOffset: 64, as: UInt32.self)
    user.storeBytes(of: UInt32(20), toByteOffset: 68, as: UInt32.self)
    expect(Credentials.syscall(process, number: 159, a: 2, b: address + 64) == 0,
        "setgroups consumes copied uint32 Linux ABI list")
    expect(Credentials.syscall(process, number: 158, a: 65536, b: address + 64) == 2
        && user.load(fromByteOffset: 64, as: UInt32.self) == 20,
        "getgroups allows large caller capacity and writes only actual sorted list")
    expect(Credentials.syscall(process, number: 158, a: 2, b: address + 4092) == -14,
        "getgroups validates entire cross-page output before writing")
    expect(Credentials.syscall(process, number: 146, a: 1000) == 0
        && process.pointee.parentDeathSignal == 0 && process.pointee.credentials.effectiveUID == 1000,
        "setuid commits IDs and clears parent-death signal")
    expect(Credentials.syscall(process, number: 148, a: address + 128, b: address + 132, c: address + 136) == 0
        && user.load(fromByteOffset: 128, as: UInt32.self) == 1000
        && user.load(fromByteOffset: 136, as: UInt32.self) == 1000, "getresuid exposes current real/effective/saved IDs")
    process.deinitialize(count: 1); process.deallocate()
    VirtualMemory.destroy(root: root)
    expect(VirtualMemory.usedPages() == before, "credential ABI user pages fully reclaimed")
}

func runCredentialTransitionChecks() {
    var credentials = ProcessCredentials()
    expect(credentials.setGID(20) == 0 && credentials.realGID == 20 && credentials.savedGID == 20,
        "privileged setgid updates real effective saved and filesystem IDs")
    let groups: [UInt32] = [40, 30, 40]
    expect(groups.withUnsafeBufferPointer { credentials.setGroups($0.baseAddress, count: $0.count) } == 0
        && credentials.groupCount == 3 && credentials.group(at: 0) == 30 && credentials.group(at: 2) == 40,
        "supplementary groups are real sorted per-task state")
    expect(credentials.belongsToGroup(30) && credentials.belongsToGroup(20) && !credentials.belongsToGroup(99),
        "group membership combines filesystem group and supplementary groups")
    expect(credentials.setUID(1000) == 0 && credentials.realUID == 1000 && credentials.savedUID == 1000
        && credentials.filesystemUID == 1000 && credentials.permitted == 0 && credentials.effective == 0,
        "leaving all root UIDs irreversibly drops permitted and effective caps")
    expect(credentials.setUID(0) == -1 && credentials.setGID(0) == -1
        && credentials.setGroups(nil, count: 0) == -1, "dropped SETUID and SETGID prevent elevation")
    expect(credentials.setCapabilities(effective: 1, permitted: 1, inheritable: 0) == -1
        && credentials.permitted == 0, "capset cannot restore a dropped permitted capability")
    expect(credentials.setFilesystemUID(77) == 1000 && credentials.filesystemUID == 1000,
        "unauthorized setfsuid returns old UID without mutation")
    expect(credentials.setRESUID(real: 1000, effective: 1000, saved: UInt32.max) == 0,
        "unprivileged setresuid accepts its existing IDs")
    var saved = ProcessCredentials()
    expect(saved.setRESUID(real: 10, effective: 20, saved: 30) == 0,
        "privileged setresuid establishes distinct saved credentials")
    expect(saved.setREUID(real: 30, effective: UInt32.max) == -1 && saved.realUID == 10,
        "setreuid cannot select an unrelated saved ID as real UID")
    expect(saved.setRESUID(real: 30, effective: 10, saved: 20) == 0 && saved.filesystemUID == 10,
        "setresuid may rearrange all three existing identities")
    var keep = ProcessCredentials()
    expect(keep.control(operation: 8, argument: 1) == 0 && keep.setUID(1001) == 0
        && keep.permitted == LinuxCapability.mask && keep.effective == 0,
        "KEEP_CAPS retains permitted while clearing effective at UID drop")
    expect(keep.setCapabilities(effective: 1, permitted: 1, inheritable: 1) == 0
        && keep.has(LinuxCapability.chown) && !keep.has(LinuxCapability.setUID),
        "capset selects an enforceable effective subset after root drop")
    expect(keep.control(operation: 47, argument: 2, third: 0) == 0 && keep.ambient == 1,
        "ambient raise requires both permitted and inheritable capability")
    let ambientExec = keep.executing(mode: 0o100755, uid: 0, gid: 0)
    expect(ambientExec.realUID == 1001 && ambientExec.permitted == 1 && ambientExec.effective == 1
        && ambientExec.secureBits & 16 == 0, "ordinary nonroot exec carries ambient caps and clears KEEP_CAPS")
    expect(keep.setCapabilities(effective: 0, permitted: 0, inheritable: 0) == 0 && keep.ambient == 0,
        "dropping permitted or inheritable clears corresponding ambient bits")
    var bounded = ProcessCredentials()
    expect(bounded.control(operation: 24, argument: 0) == 0 && bounded.has(LinuxCapability.chown),
        "bounding drop does not revoke the current effective set")
    expect(bounded.setCapabilities(effective: bounded.effective, permitted: bounded.permitted, inheritable: 1) == -1,
        "capset cannot add inheritable capabilities outside bounding set")
    expect(!bounded.executing(mode: 0o100755, uid: 0, gid: 0).has(LinuxCapability.chown),
        "exec honors the reduced capability bounding set")
    var secure = ProcessCredentials()
    expect(secure.control(operation: 28, argument: 12) == 0 && secure.setUID(80) == 0
        && secure.effective == LinuxCapability.mask, "locked NO_SETUID_FIXUP preserves capability state")
    expect(secure.control(operation: 28, argument: 0) == -1 && secure.secureBits == 12,
        "securebits cannot be unlocked or modified after locking")
    var noNew = credentials
    expect(noNew.control(operation: 38, argument: 1) == 0 && noNew.control(operation: 38, argument: 0) == -22,
        "no_new_privs is real irreversible inherited state")
    let blockedExec = noNew.executing(mode: 0o104755, uid: 0, gid: 0)
    expect(blockedExec.effectiveUID == 1000 && blockedExec.effective == 0 && blockedExec.noNewPrivileges,
        "no_new_privs suppresses setuid exec privilege gains")
    let setIDExec = credentials.executing(mode: 0o104755, uid: 0, gid: 0)
    expect(setIDExec.realUID == 1000 && setIDExec.effectiveUID == 0 && setIDExec.savedUID == 0
        && setIDExec.has(LinuxCapability.setUID), "setuid executable applies owner and bounded root capabilities")
    expect(credentials.executing(mode: 0o104755, uid: 0, gid: 0, suppressSetID: true).effectiveUID == 1000,
        "nosuid mount suppresses setuid exec")
    var filesystem = ProcessCredentials()
    expect(filesystem.setFilesystemUID(1000) == 0 && !filesystem.has(LinuxCapability.chown)
        && filesystem.has(LinuxCapability.setUID), "setfsuid drops filesystem capabilities only")
    expect(filesystem.setFilesystemUID(0) == 1000 && filesystem.has(LinuxCapability.chown),
        "restoring root fsuid restores only permitted filesystem capabilities")
    var target = credentials
    target.dumpable = 0
    expect(!Credentials.mayInspect(caller: credentials, target: target), "nondumpable task denies unprivileged proc inspection")
    target.dumpable = 1
    expect(Credentials.mayInspect(caller: credentials, target: target), "matching dumpable task permits proc inspection")
    target.realUID = 2000; target.savedUID = 2000
    expect(!Credentials.maySignal(caller: credentials, target: target)
        && Credentials.maySignal(caller: ProcessCredentials(), target: target), "CAP_KILL or UID relationship governs signal permission")
}
