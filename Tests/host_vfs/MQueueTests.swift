func mqOpen(_ context: Context, _ namespace: Int32, _ name: String, flags: UInt32 = 0xc2,
            maximum: Int64 = 3, size: Int64 = 32) -> Int64 {
    path(name) { MessageQueues.open(context, namespace: namespace, name: $0, length: $1,
        flags: flags, mode: 0o600, maxMessages: maximum, messageSize: size) }
}
func mqUnlink(_ namespace: Int32, _ name: String) -> Int64 {
    path(name) { MessageQueues.unlink(namespace: namespace, name: $0, length: $1) }
}
func mqSend(_ context: Context, _ descriptor: Int32, _ value: String, _ priority: UInt32 = 0,
            sender: Int32 = 7710) -> Int64 {
    let bytes = Array(value.utf8)
    return bytes.withUnsafeBytes { MessageQueues.send(context, fd: descriptor,
        buffer: $0.baseAddress ?? UnsafeRawPointer(buffer), count: $0.count,
        priority: priority, senderPID: sender, senderUID: 1001) }
}
func mqReceive(_ context: Context, _ descriptor: Int32, count: Int = 32) -> (Int64, String, UInt32) {
    var priority: UInt32 = 0
    let length = MessageQueues.receive(context, fd: descriptor, buffer: buffer, count: count, priority: &priority)
    return (length, length > 0 ? String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self),
        count: Int(length)), as: UTF8.self) : "", priority)
}

func runMQueueChecks() {
    expect(Namespaces.initialize(), "message queue namespace initialization")
    let baseline = Heap.currentBytes
    let oldTID = hostCurrentTID, oldNamespaces = hostNamespaces, oldCredentials = hostCredentials
    let prepared = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 7710, globalTGID: 7710,
        thread: false, flags: Namespaces.newIPC)
    expect(prepared.1 == 0 && prepared.0 != nil, "message queue private IPC owner")
    let task = prepared.0!; Namespaces.commitTask(task)
    hostCurrentTID = 7710; hostNamespaces = task; hostCredentials = ProcessCredentials()
    let c = POSIXVFS.createContext()!
    hostProcSnapshots[7710] = ProcProcessSnapshot(pid: 7710, tgid: 7710, namespaces: task, context: c)
    let domain = task.ipc
    expect(mkdir(c, "/tmp/mq-native") == 0, "message queue mountpoint")
    let mounted = path("/tmp/mq-native") { target, length in path("mqueue") { filesystem, fsLength in
        Mounts.mount(c, source: nil, sourceLength: 0, target: target, targetLength: length,
            filesystem: filesystem, filesystemLength: fsLength, flags: 0, data: nil, dataLength: 0)
    } }
    expect(mounted == 0, "mount real IPC-domain queue filesystem")
    let fs = Mounts.messageQueueFilesystem(namespace: domain)!
    expect(Mounts.filesystemMagic(node: fs.0) == MessageQueues.filesystemMagic, "mqueue filesystem identity")
    let fd = Int32(mqOpen(c, domain, "priority", flags: 0x8c2))
    expect(fd >= 0 && POSIXVFS.fcntl(c, fd: fd, command: 1, argument: 0) == 1, "mq_open creates close-on-exec descriptor")
    expect(mqOpen(c, domain, "priority") == -17 && mqOpen(c, domain, "missing", flags: 2) == -2,
        "exclusive and absent queue names")
    expect(mqOpen(c, domain, "slash/name") == -13 && mqOpen(c, domain, ".") == -13,
        "queue names cannot traverse directories")
    expect(mqOpen(c, domain, "bad", maximum: 0) == -22 && mqOpen(c, domain, "bad", size: 8193) == -22,
        "queue attributes validated before creation")
    expect(MessageQueues.attributes(c, fd: fd, newFlags: nil, buffer: buffer) == 0
        && buffer.load(as: Int64.self) == 0x800 && buffer.load(fromByteOffset: 8, as: Int64.self) == 3
        && buffer.load(fromByteOffset: 16, as: Int64.self) == 32 && buffer.load(fromByteOffset: 24, as: Int64.self) == 0,
        "mq_attr ABI reflects real capacity and current state")
    expect(mqSend(c, fd, "bad", 32768) == -22 && mqSend(c, fd, String(repeating: "x", count: 33)) == -90,
        "send priority and payload size limits")
    expect(mqReceive(c, fd, count: 31).0 == -90 && mqReceive(c, fd).0 == -11,
        "receive validates buffer size and reports an empty queue")
    expect(POSIXVFS.poll(c, fd: fd, events: 5) == 4 && mqSend(c, fd, "low", 1) == 0
        && mqSend(c, fd, "high-a", 9) == 0 && mqSend(c, fd, "high-b", 9) == 0,
        "actual queue enqueue and initially writable readiness")
    expect(POSIXVFS.poll(c, fd: fd, events: 5) == 1 && mqSend(c, fd, "full") == -11,
        "full queue has readable-only readiness and backpressure")
    let first = mqReceive(c, fd), second = mqReceive(c, fd), third = mqReceive(c, fd)
    expect(first.1 == "high-a" && second.1 == "high-b" && third.1 == "low"
        && first.2 == 9 && second.2 == 9 && third.2 == 1, "priority ordering preserves FIFO within one priority")
    expect(mqSend(c, fd, "", 32767) == 0 && mqReceive(c, fd).0 == 0, "zero-byte message remains a real queued item")
    let duplicate = Int32(POSIXVFS.dup(c, oldFD: fd))
    expect(duplicate >= 0 && MessageQueues.attributes(c, fd: duplicate, newFlags: 0, buffer: nil) == 0
        && !POSIXVFS.isNonBlocking(c, fd: fd), "mq_setattr flags belong to shared open description")
    expect(MessageQueues.attributes(c, fd: fd, newFlags: 1, buffer: nil) == -22
        && POSIXVFS.close(c, fd: duplicate) == 0, "invalid queue flag update is rejected")

    let metadata = Int32(vopen(c, "/tmp/mq-native/priority"))
    expect(metadata >= 0 && mqSend(c, fd, "stored") == 0, "mounted name reaches same queue inode")
    let status = read(c, metadata, 256)
    expect(status.0 > 0 && status.1.hasPrefix("QSIZE:6 ") && mqReceive(c, metadata).1 == "stored",
        "read exposes actual queue status while mq_receive removes payload")
    expect(POSIXVFS.seek(c, fd: metadata, offset: 0, whence: 0) == 0
        && read(c, metadata, 8, offset: 0).1 == "QSIZE:0 " && read(c, metadata, 8).1 == "QSIZE:0 ",
        "queue status supports independent pread and seek offsets")
    expect(mqSend(c, metadata, "denied") == -9 && write(c, fd, "not-a-message") == -22,
        "descriptor access mode and write syscall remain distinct from message send")
    let pathOnly = Int32(vopen(c, "/tmp/mq-native/priority", POSIXVFS.pathFlag))
    expect(pathOnly >= 0 && mqReceive(c, pathOnly).0 == -9 && MessageQueues.notify(c, fd: pathOnly,
        type: 0, signal: 10, value: 0, ownerPID: 7710) == -9, "O_PATH cannot operate a message queue")
    expect(POSIXVFS.close(c, fd: pathOnly) == 0 && POSIXVFS.close(c, fd: metadata) == 0,
        "close queue metadata descriptors")
    expect(mkdir(c, "/tmp/mq-native/subdir") == -1
        && makeSpecial(c, "/tmp/mq-native/fifo", 0o10600) == -1
        && makeSpecial(c, "/tmp/mq-native/device", 0o20600, 1, 3) == -1
        && makeSpecial(c, "/tmp/mq-native/regular", 0o100600) == -1,
        "mqueue directory rejects directories and all mknod inode types")
    expect(link(c, "/tmp/mq-native/priority", "/tmp/mq-hardlink") == -1
        && rename(c, "/tmp/mq-native/priority", "/tmp/mq-native/renamed") == -1,
        "message queue hardlink and rename are unsupported without mutation")
    let symbolic = path("priority") { target, targetLength in path("/tmp/mq-native/symlink") { name, nameLength in
        POSIXVFS.symbolicLinkAt(c, target: target, targetLength: targetLength,
            dirfd: -100, path: name, length: nameLength)
    } }
    expect(symbolic == -1, "mqueue directory cannot contain symbolic links")
    let ordinary = Int32(vopen(c, "/tmp/mq-native/ordinary", 0xc2))
    expect(ordinary >= 0 && POSIXVFS.fcntl(c, fd: ordinary, command: 1, argument: 0) == 0
        && MessageQueues.attributes(c, fd: ordinary, newFlags: nil, buffer: buffer) == 0
        && buffer.load(fromByteOffset: 16, as: Int64.self) == 8192,
        "ordinary open creates a real default queue with ordinary CLOEXEC rules")
    expect(POSIXVFS.close(c, fd: ordinary) == 0 && unlink(c, "/tmp/mq-native/ordinary") == 0,
        "ordinary unlink removes actual queue name")

    hostCredentials.effectiveUID = 1001; hostCredentials.filesystemUID = 1001
    hostCredentials.effective = 0
    expect(mqOpen(c, domain, "priority", flags: 2) == -13 && mqUnlink(domain, "priority") == -1,
        "queue DAC and sticky directory ownership enforced")
    let savedMode = POSIXVFS.nodes![fs.0].mode
    POSIXVFS.nodes![fs.0].mode = 0o40000
    expect(mqOpen(c, domain, "priority", flags: 0) == -13 && mqUnlink(domain, "priority") == -13,
        "mq syscalls honor IPC directory search and write permission")
    POSIXVFS.nodes![fs.0].mode = savedMode; hostCredentials = ProcessCredentials()

    let isolated = IPCNamespaces.create()!
    let other = Int32(mqOpen(c, isolated, "priority"))
    expect(other >= 0 && mqSend(c, other, "private") == 0 && mqReceive(c, fd).0 == -11
        && mqReceive(c, other).1 == "private", "identical queue names are isolated by IPC domain")
    IPCNamespaces.release(isolated)
    expect(IPCNamespaces.valid(isolated) && mqSend(c, other, "held") == 0,
        "open descriptor retains an IPC domain after its creating task exits")
    expect(POSIXVFS.close(c, fd: other) == 0 && !IPCNamespaces.valid(isolated),
        "last descriptor releases isolated queue filesystem and namespace")

    runMQueueWaitChecks(c, domain: domain, descriptor: fd)
    runMQueueNotificationChecks(c, task: task, descriptor: fd)

    let beforeFailure = Heap.currentBytes
    Heap.failAfter = 0
    expect(mqOpen(c, domain, "allocation-failure") == -12, "queue payload allocation failure")
    Heap.failAfter = -1
    expect(mqOpen(c, domain, "allocation-failure", flags: 2) == -2 && Heap.currentBytes == beforeFailure,
        "queue allocation failure leaves neither name nor heap charge")
    var full: [Int32] = []
    while let slot = POSIXVFS.freeDescriptor(c) {
        let duplicated = Int32(POSIXVFS.dup(c, oldFD: 0)); expect(duplicated == Int32(slot), "fill queue descriptor table")
        full.append(duplicated)
    }
    expect(mqOpen(c, domain, "fd-failure") == -24, "queue EMFILE before creating name")
    for descriptor in full { expect(POSIXVFS.close(c, fd: descriptor) == 0, "release queue descriptor exhaustion") }
    expect(mqOpen(c, domain, "fd-failure", flags: 2) == -2, "EMFILE did not create queue")

    expect(mqUnlink(domain, "priority") == 0 && mqOpen(c, domain, "priority", flags: 2) == -2
        && mqSend(c, fd, "unlinked") == 0 && mqReceive(c, fd).1 == "unlinked",
        "unlinked queue remains fully functional through existing descriptors")
    expect(POSIXVFS.close(c, fd: fd) == 0, "release final unlinked queue descriptor")
    expect(path("/tmp/mq-native") { Mounts.unmount(c, target: $0, length: $1, flags: 0) } == 0
        && unlink(c, "/tmp/mq-native", directory: true) == 0, "release queue mount")
    MessageQueues.processExited(7710)
    POSIXVFS.destroyContext(c); Namespaces.releaseTask(task); hostProcSnapshots.removeValue(forKey: 7710)
    hostCurrentTID = oldTID; hostNamespaces = oldNamespaces; hostCredentials = oldCredentials
    expect(!IPCNamespaces.valid(domain) && Heap.currentBytes == baseline,
        "message queues, IPC mounts, blocked leases and notification identities reclaim exact baseline")
}

func runMQueueWaitChecks(_ c: Context, domain: Int32, descriptor: Int32) {
    let wait = MessageQueues.beginWait(c, fd: descriptor, receiving: true)
    expect(wait >= 0 && MessageQueues.notify(c, fd: descriptor, type: 0, signal: 10, value: 44, ownerPID: 7710) == 0,
        "blocked receiver owns description and notification can register")
    expect(mqSend(c, descriptor, "waiting") == 0 && MessageQueues.peekNotification() == nil,
        "waiting receiver takes precedence over empty-to-nonempty notification")
    var priority: UInt32 = 0
    expect(MessageQueues.receive(open: Int(wait), buffer: buffer, count: 32, priority: &priority) == 7,
        "retained blocked receiver consumes actual payload")
    MessageQueues.endWait(open: Int(wait), receiving: true)
    expect(mqSend(c, descriptor, "notify") == 0 && MessageQueues.peekNotification()?.value == 44,
        "receiver completion leaves notification armed for the next arrival")
    if let notification = MessageQueues.takeNotification() { MessageQueues.releaseNotification(notification) }
    expect(mqReceive(c, descriptor).1 == "notify", "drain notified payload")

    let held = Int32(mqOpen(c, domain, "lease", maximum: 1, size: 16))
    let token = MessageQueues.beginWait(c, fd: held, receiving: true)
    let writer = Int32(mqOpen(c, domain, "lease", flags: 1))
    expect(held >= 0 && token >= 0 && writer >= 0 && POSIXVFS.close(c, fd: held) == 0,
        "blocked receiver pins OFD after descriptor close")
    let replacement = Int32(POSIXVFS.dup(c, oldFD: 0))
    expect(replacement == held, "reuse blocked queue descriptor with a terminal OFD")
    expect(mqUnlink(domain, "lease") == 0, "unlink queue while blocked descriptor is held")
    expect(mqSend(c, writer, "lease") == 0, "send into unlinked held queue")
    expect(MessageQueues.receive(open: Int(token), buffer: buffer, count: 16, priority: &priority) == 5,
        "FD reuse does not redirect blocked queue operation")
    expect(POSIXVFS.close(c, fd: writer) == 0 && POSIXVFS.close(c, fd: replacement) == 0, "release blocked queue peers")
    MessageQueues.endWait(open: Int(token), receiving: true)
}

func runMQueueNotificationChecks(_ c: Context, task: TaskNamespaces, descriptor: Int32) {
    expect(MessageQueues.notify(c, fd: descriptor, type: 2, signal: 10, value: 0, ownerPID: 7710) == -95,
        "unsupported SIGEV_THREAD is explicit")
    expect(MessageQueues.notify(c, fd: descriptor, type: 1, signal: 0, value: 0, ownerPID: 7710) == 0
        && MessageQueues.notify(c, fd: descriptor, type: 0, signal: 10, value: 0, ownerPID: 7710) == -16,
        "single queue notification registration includes SIGEV_NONE")
    expect(mqSend(c, descriptor, "none") == 0 && MessageQueues.peekNotification() == nil
        && mqReceive(c, descriptor).1 == "none", "SIGEV_NONE is consumed without manufacturing a signal")
    expect(MessageQueues.notify(c, fd: descriptor, type: 0, signal: 12, value: 0x1234, ownerPID: 7710) == 0
        && mqSend(c, descriptor, "signal") == 0, "register and trigger one-shot signal")
    let pending = MessageQueues.peekNotification()
    expect(pending?.targetPID == 7710 && pending?.signal == 12 && pending?.value == 0x1234
        && pending?.senderPID == 7710 && pending?.senderUID == 1001
        && MessageQueues.peekNotification()?.value == 0x1234, "pending notification retains sender identity and is not consumed by peek")
    if let notification = MessageQueues.takeNotification() { MessageQueues.releaseNotification(notification) }
    expect(MessageQueues.takeNotification() == nil && mqReceive(c, descriptor).1 == "signal", "notification is consumed exactly once")
    let pathOnly = Int32(vopen(c, "/tmp/mq-native/priority", POSIXVFS.pathFlag))
    expect(pathOnly >= 0 && MessageQueues.notify(c, fd: descriptor, type: 0, signal: 10, value: 3, ownerPID: 7710) == 0
        && POSIXVFS.close(c, fd: pathOnly) == 0 && mqSend(c, descriptor, "path") == 0
        && MessageQueues.peekNotification()?.value == 3, "closing O_PATH does not cancel an actual queue registration")
    if let notification = MessageQueues.takeNotification() { MessageQueues.releaseNotification(notification) }
    expect(mqReceive(c, descriptor).1 == "path", "drain O_PATH notification fixture")
    expect(MessageQueues.notify(c, fd: descriptor, type: 0, signal: 10, value: 1, ownerPID: 7710) == 0,
        "rearm queue after signal delivery")
    let duplicate = Int32(POSIXVFS.dup(c, oldFD: descriptor))
    expect(duplicate >= 0 && POSIXVFS.close(c, fd: duplicate) == 0 && mqSend(c, descriptor, "closed") == 0
        && MessageQueues.peekNotification() == nil && mqReceive(c, descriptor).1 == "closed",
        "closing any owner queue descriptor cancels its notification registration")

    let prepared = Namespaces.prepareTask(parent: task, globalTID: 7711, globalTGID: 7711,
        thread: false, flags: Namespaces.newPID)
    expect(prepared.1 == 0 && prepared.0 != nil, "notification target PID namespace fixture")
    let target = prepared.0!; Namespaces.commitTask(target)
    expect(MessageQueues.notify(c, fd: descriptor, type: 0, signal: 10, value: 2, ownerPID: 7711) == 0
        && mqSend(c, descriptor, "exit", sender: 7711) == 0, "queue holds pending target and sender identities")
    Namespaces.releaseTask(target)
    expect(Namespaces.pidIdentifier(target.activePID) != 0, "pending signal pins former sender namespace")
    MessageQueues.processExited(7711)
    expect(MessageQueues.peekNotification() == nil && Namespaces.pidIdentifier(target.activePID) == 0
        && mqReceive(c, descriptor).1 == "exit", "target exit discards undeliverable pending event and releases both identities")
}
