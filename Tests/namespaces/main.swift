import Glibc
func arch_irq_save() -> UInt64 { 0 }
func arch_irq_restore(_ value: UInt64) {}
func panic(_ value: StaticString) -> Never { fatalError(String(describing: value)) }
enum Heap {
    static func allocate(byteCount: Int) -> UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
    }
}
var checks = 0
func expect(_ value: @autoclosure () -> Bool, _ label: String) {
    checks += 1
    if !value() { print("FAIL \(label)"); exit(1) }
}
func prepared(_ parent: TaskNamespaces, _ tid: Int32, tgid: Int32? = nil, thread: Bool = false,
              flags: UInt64 = 0, commit: Bool = true) -> TaskNamespaces {
    let result = Namespaces.prepareTask(parent: parent, globalTID: tid, globalTGID: tgid ?? tid, thread: thread, flags: flags)
    expect(result.1 == 0 && result.0 != nil, "prepare task \(tid): \(result.1)")
    if commit { Namespaces.commitTask(result.0!) }
    return result.0!
}
let buffer = UnsafeMutableRawPointer.allocate(byteCount: 390, alignment: 16)
func hostname(_ task: TaskNamespaces, domain: Bool = false) -> String {
    expect(Namespaces.writeUname(uts: task.uts, buffer: buffer) == 0, "uname live UTS namespace")
    let bytes = buffer.assumingMemoryBound(to: UInt8.self).advanced(by: domain ? 325 : 65)
    var count = 0
    while count < 65 && bytes[count] != 0 { count += 1 }
    return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
}
func setName(_ task: TaskNamespaces, _ name: String, domain: Bool = false, privileged: Bool = true) -> Int64 {
    Array(name.utf8).withUnsafeBufferPointer {
        Namespaces.setName(uts: task.uts, domain: domain, bytes: $0.baseAddress!, length: $0.count, privileged: privileged)
    }
}

expect(Namespaces.initialize(), "namespace tables initialize")
var root = prepared(TaskNamespaces(), 100)
expect(Namespaces.visibleID(global: 100, in: 0) == 100, "root PID numbering unchanged")
let child = prepared(root, 200, flags: Namespaces.newPID | Namespaces.newUTS)
expect(child.activePID != 0 && child.activePID == child.childrenPID, "new PID namespace selected for child")
expect(Namespaces.visibleID(global: 200, in: child.activePID) == 1, "first child is PID1")
expect(Namespaces.visibleID(global: 200, in: 0) == 200, "root sees original ID")
expect(Namespaces.visibleID(global: 100, in: child.activePID) == 0, "child cannot see parent namespace process")
expect(Namespaces.globalID(local: 1, in: child.activePID) == 200, "local PID resolves to correct task")
expect(hostname(root) == "kamome" && hostname(child) == "kamome", "new UTS starts copied")
expect(setName(child, "container") == 0 && hostname(child) == "container" && hostname(root) == "kamome", "UTS hostname isolation")
expect(setName(child, "domain", domain: true) == 0 && hostname(child, domain: true) == "domain", "UTS domain isolation")
expect(setName(child, "denied", privileged: false) == -1 && hostname(child) == "container", "UTS permission failure preserves state")
expect(setName(child, String(repeating: "x", count: 65)) == -22, "UTS name length bound")
let sibling = prepared(child, 201)
expect(Namespaces.visibleID(global: 201, in: child.activePID) == 2, "sequential local PID")
expect(hostname(sibling) == "container" && sibling.uts == child.uts, "ordinary fork shares UTS")
let nested = prepared(child, 202, flags: Namespaces.newPID)
expect(Namespaces.visibleID(global: 202, in: nested.activePID) == 1 && Namespaces.visibleID(global: 202, in: child.activePID) == 3,
       "nested task has hierarchical aliases")
expect(Namespaces.globalID(local: 3, in: child.activePID) == 202, "ancestor alias lookup")
expect(Namespaces.visibleID(global: 200, in: nested.activePID) == 0, "nested namespace hides ancestor")
expect(Namespaces.isDescendant(nested.activePID, of: child.activePID), "namespace ancestry")
let unrelated = prepared(root, 203, flags: Namespaces.newPID)
expect(Namespaces.visibleID(global: 203, in: child.activePID) == 0, "sibling namespace invisible")
var thread = prepared(child, 204, tgid: 200, thread: true)
expect(Namespaces.visibleID(global: 204, in: child.activePID) == 4, "thread receives independent local TID")
expect(Namespaces.prepareTask(parent: child, globalTID: 205, globalTGID: 200, thread: true, flags: Namespaces.newPID).1 == -22,
       "NEWPID with CLONE_THREAD rejected")
Namespaces.retainIdentity(global: 200)
Namespaces.retainIdentity(global: 200)
Namespaces.releaseTask(child)
expect(Namespaces.visibleID(global: 200, in: thread.activePID) == 1, "TGID/group/session identities survive leader task exit")
Namespaces.becomeGroupLeader(&thread)
expect(thread.globalTID == 200 && Namespaces.visibleID(global: 204, in: thread.activePID) == 0,
       "exec transfers retained leader identity without renumbering")
expect(Namespaces.markInitExited(global: 200, namespace: thread.activePID), "namespace init exit marks dead")
expect(Namespaces.prepareTask(parent: sibling, globalTID: 206, globalTGID: 206, thread: false).1 == -12,
       "fork after namespace init death fails ENOMEM")
expect(Namespaces.prepareTask(parent: nested, globalTID: 207, globalTGID: 207, thread: false).1 == -12,
       "dead ancestor forbids nested descendants")
let deadNamespace = thread.activePID
Namespaces.releaseTask(thread); Namespaces.releaseTask(sibling); Namespaces.releaseTask(nested)
Namespaces.releaseIdentity(global: 200); Namespaces.releaseIdentity(global: 200)
expect(Namespaces.pidIdentifier(deadNamespace) == 0, "unreferenced PID namespace reclaimed")
Namespaces.releaseTask(unrelated)

expect(Namespaces.unshare(&root, flags: Namespaces.newPID | Namespaces.newUTS, multithreaded: false) == 0, "unshare future PID and current UTS")
expect(root.activePID == 0 && root.childrenPID != 0 && Namespaces.visibleID(global: 100, in: root.activePID) == 100,
       "unshare does not move caller's PID namespace")
expect(Namespaces.unshare(&root, flags: Namespaces.newPID, multithreaded: false) == -22, "second unshare PID rejected")
expect(Namespaces.prepareTask(parent: root, globalTID: 301, globalTGID: 100, thread: true).1 == -22,
       "thread cannot join caller's different future namespace")
let cancelled = prepared(root, 300, commit: false)
Namespaces.releaseTask(cancelled)
let first = prepared(root, 301)
expect(Namespaces.visibleID(global: 301, in: first.activePID) == 1, "failed fork does not consume PID1")
_ = Namespaces.markInitExited(global: 301, namespace: first.activePID)
Namespaces.releaseTask(first)
expect(Namespaces.prepareTask(parent: root, globalTID: 302, globalTGID: 302, thread: false).1 == -12,
       "future namespace stays dead while parent retains it")
Namespaces.releaseTask(root)

let initial = prepared(TaskNamespaces(), 1000)
var chain: [TaskNamespaces] = []
var ancestor = initial
for level in 1...Namespaces.maximumDepth {
    let task = prepared(ancestor, Int32(1000 + level), flags: Namespaces.newPID)
    chain.append(task); ancestor = task
}
expect(Namespaces.prepareTask(parent: ancestor, globalTID: 2000, globalTGID: 2000, thread: false, flags: Namespaces.newPID).1 == -28,
       "maximum nesting depth rejects excess namespace")
for task in chain.reversed() { Namespaces.releaseTask(task) }
for i in 0..<200 {
    let task = prepared(initial, Int32(3000 + i), flags: Namespaces.newPID | Namespaces.newUTS)
    let namespace = task.activePID, uts = task.uts
    Namespaces.releaseTask(task)
    expect(Namespaces.pidIdentifier(namespace) == 0 && Namespaces.utsIdentifier(uts) == 0, "namespace slots repeatedly reclaim")
}
Namespaces.releaseTask(initial)
expect(Namespaces.pidIdentifier(0) == 1 && Namespaces.utsIdentifier(0) == 2, "root namespaces persist")
var networkParent = prepared(TaskNamespaces(), 5000)
let networkChild = prepared(networkParent, 5001, flags: Namespaces.newNetwork)
let networkSibling = prepared(networkChild, 5002)
let networkThread = prepared(networkChild, 5003, tgid: 5001, thread: true, flags: Namespaces.newNetwork)
expect(networkChild.network != 0 && networkSibling.network == networkChild.network && networkThread.network != networkChild.network,
       "fork shares network domain and explicit new network thread receives another domain")
expect(NetworkNamespaces.snapshot(0)!.loopbackUp && !NetworkNamespaces.snapshot(networkChild.network)!.loopbackUp,
       "new network namespace loopback starts down independently")
expect(NetworkNamespaces.setLoopback(networkChild.network, up: true, mtu: 4096) == 0 && NetworkNamespaces.snapshot(networkChild.network)!.mtu == 4096,
       "network namespace owns its interface state")
expect(NetworkNamespaces.snapshot(0)!.mtu == 65536 && NetworkNamespaces.snapshot(networkThread.network)!.mtu == 65536,
       "sibling and root loopback configuration remain isolated")
expect(Namespaces.joinNetwork(&networkParent, namespace: networkChild.network, privileged: false) == -1 && networkParent.network == 0,
       "joining a network namespace requires capability without changing state")
expect(Namespaces.joinNetwork(&networkParent, namespace: networkChild.network, privileged: true) == 0,
       "joining retains the selected live network domain")
let selectedNetwork = networkChild.network
Namespaces.releaseTask(networkChild); Namespaces.releaseTask(networkSibling)
expect(NetworkNamespaces.valid(selectedNetwork), "joined task retains namespace after creator exits")
Namespaces.releaseTask(networkThread)
expect(!NetworkNamespaces.valid(networkThread.network), "unreferenced network thread domain reclaims")
expect(Namespaces.joinNetwork(&networkParent, namespace: 0, privileged: true) == 0 && !NetworkNamespaces.valid(selectedNetwork),
       "leaving final network reference reclaims domain")
let priorPID = networkParent.childrenPID, priorUTS = networkParent.uts
var domains: [Int32] = []
while let domain = NetworkNamespaces.create() { domains.append(domain) }
expect(domains.count == NetworkNamespaces.capacity - 1, "network namespace capacity is bounded")
expect(Namespaces.unshare(&networkParent, flags: Namespaces.newPID | Namespaces.newUTS | Namespaces.newNetwork, multithreaded: false) == -28,
       "combined unshare preflights network exhaustion")
expect(networkParent.childrenPID == priorPID && networkParent.uts == priorUTS && networkParent.network == 0,
       "failed combined unshare preserves every namespace")
for domain in domains { NetworkNamespaces.release(domain) }
for _ in 0..<200 {
    let old = networkParent.network
    expect(Namespaces.unshare(&networkParent, flags: Namespaces.newNetwork, multithreaded: true) == 0, "per-thread network unshare")
    expect(networkParent.network != old && (old == 0 || !NetworkNamespaces.valid(old)), "network slots repeatedly reclaim")
}
Namespaces.releaseTask(networkParent)
expect(NetworkNamespaces.snapshot(0)!.references == 1, "root network keeps only its permanent reference")
var ipcParent = prepared(TaskNamespaces(), 6000)
let ipcChild = prepared(ipcParent, 6001, flags: Namespaces.newIPC)
let ipcSibling = prepared(ipcChild, 6002)
expect(ipcChild.ipc != 0 && ipcSibling.ipc == ipcChild.ipc, "fork retains actual IPC domain")
expect(Namespaces.joinIPC(&ipcParent, namespace: ipcChild.ipc, privileged: false) == -1 && ipcParent.ipc == 0,
       "IPC namespace join capability check")
expect(Namespaces.joinIPC(&ipcParent, namespace: ipcChild.ipc, privileged: true) == 0, "IPC namespace join retains actual object")
let ipcDomain = ipcChild.ipc
Namespaces.releaseTask(ipcChild); Namespaces.releaseTask(ipcSibling)
expect(IPCNamespaces.valid(ipcDomain), "IPC domain survives while joined task retains it")
expect(Namespaces.joinIPC(&ipcParent, namespace: 0, privileged: true) == 0 && !IPCNamespaces.valid(ipcDomain),
       "IPC namespace final owner release reclaims slot")
var ipcDomains: [Int32] = []
while let domain = IPCNamespaces.create() { ipcDomains.append(domain) }
expect(ipcDomains.count == IPCNamespaces.maximumNamespaces - 1, "IPC namespace pool bounded")
let ipcPrior = ipcParent
expect(Namespaces.unshare(&ipcParent, flags: Namespaces.newPID | Namespaces.newUTS | Namespaces.newNetwork | Namespaces.newIPC, multithreaded: false) == -28,
       "combined namespace transaction rejects IPC exhaustion")
expect(ipcParent.childrenPID == ipcPrior.childrenPID && ipcParent.uts == ipcPrior.uts && ipcParent.network == ipcPrior.network && ipcParent.ipc == ipcPrior.ipc,
       "IPC preflight failure preserves every namespace")
for domain in ipcDomains { IPCNamespaces.release(domain) }
for i in 0..<100 {
    let temporary = prepared(ipcParent, Int32(7000 + i), flags: Namespaces.newIPC | Namespaces.newNetwork)
    let ipc = temporary.ipc, network = temporary.network
    Namespaces.releaseTask(temporary)
    expect(!IPCNamespaces.valid(ipc) && !NetworkNamespaces.valid(network), "combined IPC/network namespaces repeatedly reclaim")
}
Namespaces.releaseTask(ipcParent)
expect(IPCNamespaces.identifier(0) == 0x60000000, "IPC nsfs identities occupy a distinct type range")

var utsVisitor = prepared(TaskNamespaces(), 8000)
let utsCreator = prepared(utsVisitor, 8001, flags: Namespaces.newUTS)
let utsPeer = prepared(utsCreator, 8002)
let utsUnchangedThread = prepared(utsVisitor, 8003, tgid: 8000, thread: true)
let joinedUTS = utsCreator.uts
expect(setName(utsCreator, "joined-host") == 0 && setName(utsCreator, "joined-domain", domain: true) == 0,
       "joined UTS test configures an actual independent name domain")
expect(Namespaces.joinUTS(&utsVisitor, namespace: joinedUTS, privileged: false) == -1 && utsVisitor.uts == 0,
       "UTS join requires capability and preserves caller on failure")
expect(Namespaces.joinUTS(&utsVisitor, namespace: Int32(Namespaces.maximumNamespaces), privileged: true) == -22 && utsVisitor.uts == 0,
       "UTS join rejects a nonexistent namespace")
expect(Namespaces.joinUTS(&utsVisitor, namespace: joinedUTS, privileged: true) == 0
       && hostname(utsVisitor) == "joined-host" && hostname(utsVisitor, domain: true) == "joined-domain",
       "UTS join selects both actual hostname and domain")
expect(hostname(utsUnchangedThread) == "kamome" && utsUnchangedThread.uts == 0,
       "UTS setns affects only the calling task, including within a thread group")
expect(setName(utsVisitor, "shared-joined-host") == 0 && hostname(utsPeer) == "shared-joined-host",
       "joined UTS mutations are observed by other members")
expect(Namespaces.joinUTS(&utsVisitor, namespace: joinedUTS, privileged: true) == 0,
       "joining current UTS domain retains it before release")
Namespaces.releaseTask(utsCreator); Namespaces.releaseTask(utsPeer)
expect(Namespaces.utsIdentifier(joinedUTS) != 0 && hostname(utsVisitor) == "shared-joined-host",
       "joined UTS remains alive after its creating tasks exit")
expect(Namespaces.joinUTS(&utsVisitor, namespace: 0, privileged: true) == 0 && Namespaces.utsIdentifier(joinedUTS) == 0,
       "leaving final joined UTS reference reclaims namespace")
Namespaces.releaseTask(utsUnchangedThread); Namespaces.releaseTask(utsVisitor)

var pidVisitor = prepared(TaskNamespaces(), 9000)
let pidInit = prepared(pidVisitor, 9001, flags: Namespaces.newPID)
let pidNestedInit = prepared(pidInit, 9002, flags: Namespaces.newPID)
let pidSiblingInit = prepared(pidVisitor, 9003, flags: Namespaces.newPID)
var pidMember = prepared(pidInit, 9004)
let joinedPID = pidInit.activePID
let nestedPID = pidNestedInit.activePID
expect(Namespaces.joinPID(&pidVisitor, namespace: joinedPID, privileged: false) == -1 && pidVisitor.childrenPID == 0,
       "PID join requires capability without changing future children")
expect(Namespaces.joinPID(&pidVisitor, namespace: Int32(Namespaces.maximumNamespaces), privileged: true) == -22,
       "PID join rejects a nonexistent namespace")
expect(Namespaces.joinPID(&pidMember, namespace: 0, privileged: true) == -22 && pidMember.childrenPID == joinedPID,
       "PID member cannot escape into an ancestor namespace")
expect(Namespaces.joinPID(&pidMember, namespace: pidSiblingInit.activePID, privileged: true) == -22 && pidMember.childrenPID == joinedPID,
       "PID member cannot select an unrelated sibling namespace")
expect(Namespaces.joinPID(&pidMember, namespace: nestedPID, privileged: true) == 0
       && pidMember.activePID == joinedPID && pidMember.childrenPID == nestedPID
       && Namespaces.visibleID(global: 9004, in: joinedPID) == 3,
       "PID join selects a descendant for children while preserving caller aliases")
let nestedVisitorChild = prepared(pidMember, 9005)
expect(nestedVisitorChild.activePID == nestedPID && Namespaces.visibleID(global: 9005, in: nestedPID) == 2,
       "fork after descendant PID setns enters the selected live namespace")
expect(Namespaces.prepareTask(parent: pidMember, globalTID: 9006, globalTGID: 9004, thread: true).1 == -22,
       "new thread cannot join a different future PID namespace")
expect(Namespaces.joinPID(&pidMember, namespace: joinedPID, privileged: true) == 0 && pidMember.childrenPID == joinedPID,
       "PID member may restore its own active namespace for children")
expect(Namespaces.joinPID(&pidVisitor, namespace: joinedPID, privileged: true) == 0
       && pidVisitor.activePID == 0 && pidVisitor.globalTID == 9000 && pidVisitor.globalTGID == 9000
       && Namespaces.visibleID(global: 9000, in: joinedPID) == 0,
       "PID setns does not move or renumber the caller")
let visitorChild = prepared(pidVisitor, 9007)
expect(visitorChild.activePID == joinedPID && Namespaces.visibleID(global: 9007, in: joinedPID) > 1,
       "future child joins the existing PID namespace without becoming a second init")
expect(Namespaces.joinPID(&pidVisitor, namespace: 0, privileged: true) == 0,
       "ancestor visitor restores root future-child namespace")
Namespaces.releaseTask(visitorChild); Namespaces.releaseTask(nestedVisitorChild)
Namespaces.releaseTask(pidNestedInit); Namespaces.releaseTask(pidSiblingInit); Namespaces.releaseTask(pidMember)
Namespaces.retainPID(joinedPID)
expect(Namespaces.markInitExited(global: 9001, namespace: joinedPID), "joined PID namespace init exits")
Namespaces.releaseTask(pidInit)
expect(Namespaces.pidIdentifier(joinedPID) != 0, "namespace descriptor reference survives PID init exit")
expect(Namespaces.joinPID(&pidVisitor, namespace: joinedPID, privileged: true) == 0 && pidVisitor.activePID == 0,
       "held dead PID namespace remains selectable without changing caller identity")
expect(Namespaces.prepareTask(parent: pidVisitor, globalTID: 9008, globalTGID: 9008, thread: false).1 == -12,
       "fork into namespace whose init exited fails ENOMEM")
expect(Namespaces.joinPID(&pidVisitor, namespace: 0, privileged: true) == 0,
       "visitor can restore children namespace after failed dead-namespace fork")
Namespaces.releasePID(joinedPID)
expect(Namespaces.pidIdentifier(joinedPID) == 0, "final held PID namespace reference reclaims dead namespace")
Namespaces.releaseTask(pidVisitor)
print("PASS \(checks) PID/UTS/network/IPC hierarchy, identities, transactional creation, joined domains and reclamation checks")
