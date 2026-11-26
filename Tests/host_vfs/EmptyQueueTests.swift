func runEmptyQueueNotificationChecks() {
    let startChecks = checks, beforeHeap = Heap.currentBytes
    let oldTID = hostCurrentTID, oldNamespaces = hostNamespaces
    expect(MessageQueues.peekNotification() == nil, "zero allocated queues has no notification")
    let prepared = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 8121,
        globalTGID: 8121, thread: false, flags: Namespaces.newIPC)
    expect(prepared.1 == 0 && prepared.0 != nil, "empty-queue regression owns a real IPC namespace")
    let task = prepared.0!; Namespaces.commitTask(task)
    hostCurrentTID = 8121; hostNamespaces = task
    let context = POSIXVFS.createContext()!
    hostProcSnapshots[8121] = ProcProcessSnapshot(pid: 8121, tgid: 8121, namespaces: task, context: context)
    for pass in 0..<2 {
        let name = "notification-recreated-\(pass)"
        let fd = Int32(mqOpen(context, task.ipc, name))
        expect(fd >= 0 && MessageQueues.peekNotification() == nil,
            "queue creation after zero count does not fabricate pending work")
        expect(MessageQueues.notify(context, fd: fd, type: 0, signal: 10,
            value: UInt64(0x500 + pass), ownerPID: 8121) == 0,
            "notification registration resumes after prior queue destruction")
        expect(mqUnlink(task.ipc, name) == 0, "unlinked-open queue remains a live notification source")
        expect(mqSend(context, fd, "message", sender: 8121) == 0, "real send triggers registered notification")
        let first = MessageQueues.peekNotification(), second = MessageQueues.peekNotification()
        expect(first?.targetPID == 8121 && first?.senderPID == 8121
            && first?.value == UInt64(0x500 + pass) && second?.value == first?.value,
            "peek observes notification held by an unlinked queue without consuming it")
        guard let taken = MessageQueues.takeNotification() else { expect(false, "pending notification must exist"); return }
        expect(taken.value == first?.value && MessageQueues.peekNotification() == nil,
            "notification is removed exactly once")
        MessageQueues.releaseNotification(taken)
        expect(mqReceive(context, fd).1 == "message" && POSIXVFS.close(context, fd: fd) == 0
            && MessageQueues.peekNotification() == nil,
            "destroyed unlinked queue returns to an empty notification set")
    }
    let named = Int32(mqOpen(context, task.ipc, "named-empty"))
    expect(named >= 0 && POSIXVFS.close(context, fd: named) == 0
        && MessageQueues.peekNotification() == nil,
        "named queue with no OFD remains allocated but has no pending notification")
    let reopened = Int32(mqOpen(context, task.ipc, "named-empty", flags: 2))
    expect(reopened >= 0 && MessageQueues.notify(context, fd: reopened, type: 0,
        signal: 10, value: 0x600, ownerPID: 8121) == 0
        && mqSend(context, reopened, "again", sender: 8121) == 0
        && MessageQueues.peekNotification()?.value == 0x600,
        "reopened named queue still registers and delivers normally")
    expect(mqUnlink(task.ipc, "named-empty") == 0 && POSIXVFS.close(context, fd: reopened) == 0
        && MessageQueues.peekNotification() == nil,
        "final queue destruction releases a still-pending notification and resets empty state")
    hostProcSnapshots.removeValue(forKey: 8121)
    POSIXVFS.destroyContext(context)
    Namespaces.releaseTask(task)
    hostCurrentTID = oldTID; hostNamespaces = oldNamespaces
    expect(Heap.currentBytes == beforeHeap, "queue/IPC/notification identities restore exact heap ownership")
    print("PASS empty queue notification: \(checks - startChecks) assertions; zero/create/destroy/recreate, unlinked-open, named-no-OFD, pending cleanup")
}
