// Native ownership checks for Linux-sized ancillary vectors. The EL0 IPC
// fixture separately exercises cmsghdr alignment and syscall scratch copying.
private func scmBatchReceive(_ context: Context, _ fd: Int32, count: Int = 1,
                             capacity: Int, flags: UInt32 = 0)
    -> (bytes: Int64, text: String, rights: [Int32], flags: UInt32) {
    withUnsafeTemporaryAllocation(of: Int32.self, capacity: max(1, capacity)) { storage in
        var received = 0, returned: UInt32 = 0
        let result = POSIXVFS.receiveMessage(context, fd: fd, buffer: buffer, count: count,
            flags: flags, rights: capacity == 0 ? nil : storage.baseAddress,
            rightsCapacity: capacity, rightsCount: &received, messageFlags: &returned)
        expect(received >= 0 && received <= capacity, "SCM batch receive respects its actual allocation")
        let length = max(0, min(count, Int(result)))
        let text = String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self),
            count: length), as: UTF8.self)
        return (result, text, Array(UnsafeBufferPointer(start: storage.baseAddress, count: received)), returned)
    }
}

private func scmBatchFile(_ context: Context) -> (fd: Int32, open: Int) {
    let fd = Int32(vopen(context, "/tmp/scm-batch-file", 0xC2))
    expect(fd >= 0, "create fresh batch-passing file")
    let text = String(repeating: "abcdefghijklmnopqrstuvwxyz", count: 10)
    expect(write(context, fd, text) == 260
        && POSIXVFS.seek(context, fd: fd, offset: 0, whence: 0) == 0
        && unlink(context, "/tmp/scm-batch-file") == 0, "unlinked batch file has real shared-offset data")
    return (fd, POSIXVFS.openIndex(context, fd: fd)!)
}

private func scmBatchClose(_ context: Context, _ rights: [Int32]) {
    for fd in rights { expect(POSIXVFS.close(context, fd: fd) == 0, "close one received SCM descriptor") }
}

private func scmBatchFreeDescriptors(_ context: Context) -> Int {
    var available = 0
    for i in 0..<POSIXVFS.maximumDescriptors where context.pointee.descriptors[i].description < 0 {
        available += 1
    }
    return available
}

private func scmBatchCheckDelivered(_ context: Context, _ rights: [Int32], open: Int) {
    for (index, fd) in rights.enumerated() {
        expect(POSIXVFS.openIndex(context, fd: fd) == open
            && POSIXVFS.fcntl(context, fd: fd, command: 1, argument: 0) == 1,
            "every batch descriptor retains the real OFD and has CLOEXEC")
        let expected = String(decoding: [UInt8(97 + index % 26)], as: UTF8.self)
        expect(read(context, fd, 1).1 == expected, "batch descriptors share the original file offset in order")
    }
}

func runSCMRightsBatchChecks() {
    let heap = Heap.currentBytes
    let context = POSIXVFS.createContext()!
    expect(POSIXVFS.maximumSCMRights == 253, "SCM ancillary vector uses Linux SCM_MAX_FD")

    // 17 is the former rejection boundary; 28 is libwayland 1.24's full batch.
    // PEEK must duplicate each right without stealing the queued ownership.
    for count in [16, 17, 28] {
        let before = Heap.currentBytes
        let (sender, receiver) = ipcPair(context)
        let file = scmBatchFile(context)
        let rights = Array(repeating: file.fd, count: count)
        var invalid = rights
        invalid[count - 1] = -1
        expect(ipcSend(context, sender, "pq", rights: invalid) == -9
            && read(context, receiver, 1).0 == -11
            && POSIXVFS.descriptions![file.open].references == 1
            && POSIXVFS.descriptions![file.open].inflight == 0,
            "bad final batch descriptor publishes neither bytes nor ownership")
        expect(ipcSend(context, sender, "pq", rights: rights) == 2
            && POSIXVFS.close(context, fd: file.fd) == 0,
            "complete batch survives closing its unlinked sender file")
        expect(POSIXVFS.descriptions![file.open].references == UInt32(count)
            && POSIXVFS.descriptions![file.open].inflight == UInt32(count),
            "each queued duplicate owns exactly one inflight OFD reference")
        let peeked = scmBatchReceive(context, receiver, capacity: count, flags: 2 | 0x40000000)
        expect(peeked.bytes == 1 && peeked.text == "p" && peeked.rights.count == count
            && peeked.flags & 8 == 0
            && POSIXVFS.descriptions![file.open].references == UInt32(count * 2)
            && POSIXVFS.descriptions![file.open].inflight == UInt32(count),
            "batch PEEK duplicates every right without consuming the record")
        for fd in peeked.rights {
            expect(POSIXVFS.fcntl(context, fd: fd, command: 1, argument: 0) == 1,
                "every peeked descriptor receives CLOEXEC")
        }
        scmBatchClose(context, peeked.rights)
        let received = scmBatchReceive(context, receiver, capacity: count, flags: 0x40000000)
        expect(received.bytes == 1 && received.text == "p" && received.rights.count == count
            && received.flags & 8 == 0
            && POSIXVFS.descriptions![file.open].references == UInt32(count)
            && POSIXVFS.descriptions![file.open].inflight == 0,
            "partial stream receive transfers the whole ancillary batch once")
        scmBatchCheckDelivered(context, received.rights, open: file.open)
        let tail = scmBatchReceive(context, receiver, capacity: count)
        expect(tail.text == "q" && tail.rights.isEmpty, "remaining stream bytes do not repeat the batch")
        scmBatchClose(context, received.rights)
        expect(POSIXVFS.close(context, fd: sender) == 0 && POSIXVFS.close(context, fd: receiver) == 0
            && Heap.currentBytes == before, "small and Wayland-sized batches reclaim exact heap ownership")
    }

    do {
        let before = Heap.currentBytes
        let (sender, receiver) = ipcPair(context)
        let file = scmBatchFile(context)
        expect(ipcSend(context, sender, "u", rights: Array(repeating: file.fd, count: 254)) == -22
            && read(context, receiver, 1).0 == -11
            && POSIXVFS.descriptions![file.open].references == 1
            && POSIXVFS.descriptions![file.open].inflight == 0,
            "254 rights reject atomically at the Linux upper boundary")
        var rights = Array(repeating: file.fd, count: 253)
        rights[252] = -1
        expect(ipcSend(context, sender, "u", rights: rights) == -9
            && read(context, receiver, 1).0 == -11
            && POSIXVFS.descriptions![file.open].references == 1,
            "invalid descriptor 253 does not leave 252 retained references")
        rights[252] = file.fd
        expect(ipcSend(context, sender, "u", rights: rights) == 1
            && POSIXVFS.close(context, fd: file.fd) == 0, "253 real repeated rights are accepted")
        let available = scmBatchFreeDescriptors(context)
        expect(available > 28 && available < 253, "receiver retains the real bounded descriptor table")
        let peeked = scmBatchReceive(context, receiver, capacity: 253, flags: 2 | 0x40000000)
        expect(peeked.text == "u" && peeked.rights.count == available && peeked.flags & 8 != 0
            && POSIXVFS.descriptions![file.open].references == UInt32(253 + available)
            && POSIXVFS.descriptions![file.open].inflight == 253,
            "descriptor-exhausted PEEK reports CTRUNC and preserves all 253 queued references")
        for fd in peeked.rights {
            expect(POSIXVFS.fcntl(context, fd: fd, command: 1, argument: 0) == 1,
                "large truncated PEEK still applies CLOEXEC to every delivered descriptor")
        }
        scmBatchClose(context, peeked.rights)
        let received = scmBatchReceive(context, receiver, capacity: 253, flags: 0x40000000)
        expect(received.text == "u" && received.rights.count == available && received.flags & 8 != 0
            && POSIXVFS.descriptions![file.open].references == UInt32(available)
            && POSIXVFS.descriptions![file.open].inflight == 0,
            "consuming 253 rights transfers available descriptors and releases every truncated remainder")
        scmBatchCheckDelivered(context, received.rights, open: file.open)
        scmBatchClose(context, received.rights)
        expect(read(context, receiver, 1).0 == -11 && POSIXVFS.close(context, fd: sender) == 0
            && POSIXVFS.close(context, fd: receiver) == 0 && Heap.currentBytes == before,
            "253/254 boundary and descriptor exhaustion recover exact heap ownership")
    }

    do {
        let before = Heap.currentBytes
        let (sender, receiver) = ipcPair(context)
        let file = scmBatchFile(context)
        expect(ipcSend(context, sender, "c", rights: Array(repeating: file.fd, count: 28)) == 1
            && POSIXVFS.close(context, fd: file.fd) == 0, "queue full Wayland batch for small control buffer")
        let received = scmBatchReceive(context, receiver, capacity: 16, flags: 0x40000000)
        expect(received.text == "c" && received.rights.count == 16 && received.flags & 8 != 0
            && POSIXVFS.descriptions![file.open].references == 16
            && POSIXVFS.descriptions![file.open].inflight == 0,
            "short ancillary buffer releases exactly the twelve undelivered rights")
        scmBatchCheckDelivered(context, received.rights, open: file.open)
        scmBatchClose(context, received.rights)
        expect(POSIXVFS.close(context, fd: sender) == 0 && POSIXVFS.close(context, fd: receiver) == 0
            && Heap.currentBytes == before, "control-buffer truncation leaves no file or socket allocation")
    }

    do {
        let before = Heap.currentBytes
        let (sender, receiver) = ipcPair(context)
        let file = scmBatchFile(context)
        let rights = Array(repeating: file.fd, count: 253)
        for _ in 0..<POSIXVFS.socketQueueCapacity {
            expect(ipcSend(context, sender, "q", rights: rights) == 1, "fill distinct full-width ancillary record")
        }
        let queued = UInt32(POSIXVFS.socketQueueCapacity * 253)
        expect(POSIXVFS.descriptions![file.open].references == queued + 1
            && POSIXVFS.descriptions![file.open].inflight == queued
            && ipcSend(context, sender, "x", rights: rights) == -11
            && POSIXVFS.descriptions![file.open].references == queued + 1
            && POSIXVFS.descriptions![file.open].inflight == queued,
            "full record queue returns EAGAIN before retaining any part of another 253-FD batch")
        expect(POSIXVFS.close(context, fd: file.fd) == 0, "queue is sole owner of all full-width references")
        for _ in 0..<POSIXVFS.socketQueueCapacity {
            let received = scmBatchReceive(context, receiver, capacity: 0)
            expect(received.text == "q" && received.rights.isEmpty && received.flags & 8 != 0,
                "each record has disjoint 253-right storage and discards all rights without a control buffer")
        }
        expect(read(context, receiver, 1).0 == -11 && POSIXVFS.close(context, fd: sender) == 0
            && POSIXVFS.close(context, fd: receiver) == 0 && Heap.currentBytes == before,
            "32 full-width records and rejected retry recover exact heap ownership")
    }

    for mutual in [false, true] {
        let before = Heap.currentBytes
        let (a, b) = ipcPair(context)
        expect(ipcSend(context, a, "a", rights: Array(repeating: mutual ? a : b, count: 253)) == 1,
            "queue full-width socket-reference cycle")
        if mutual {
            expect(ipcSend(context, b, "b", rights: Array(repeating: b, count: 253)) == 1,
                "complete two-socket cycle with 253 edges in each direction")
        }
        expect(POSIXVFS.close(context, fd: a) == 0 && POSIXVFS.close(context, fd: b) == 0
            && Heap.currentBytes == before, "SCM garbage collector releases every full-width cyclic edge")
    }
    POSIXVFS.destroyContext(context)
    expect(Heap.currentBytes == heap, "all SCM batch fixtures recover exact context, inode, OFD and queue ownership")
}
