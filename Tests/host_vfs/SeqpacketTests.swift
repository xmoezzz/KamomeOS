func seqReceive(_ c: Context, _ fd: Int32, count: Int, flags: UInt32 = 0,
                capacity: Int = 16) -> (Int64, String, [Int32], UInt32) {
    withUnsafeTemporaryAllocation(of: Int32.self, capacity: 16) { rights in
        var received = 0, returned: UInt32 = 0
        let result = POSIXVFS.receiveMessage(c, fd: fd, buffer: buffer, count: count, flags: flags,
            rights: rights.baseAddress!, rightsCapacity: capacity, rightsCount: &received, messageFlags: &returned)
        let bytes = max(0, min(count, Int(result)))
        let text = String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: bytes), as: UTF8.self)
        return (result, text, Array(UnsafeBufferPointer(start: rights.baseAddress!, count: received)), returned)
    }
}

func runSeqpacketChecks() {
    let heap = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    Heap.failAfter = 1
    expect(POSIXVFS.socketPair(c, domain: 1, type: 5, protocol: 0, owner: 1, output: pipeBuffer) == -12,
        "second sequenced-packet endpoint allocation fails transactionally")
    Heap.failAfter = -1
    expect(POSIXVFS.socketPair(c, domain: 1, type: 0x80805, protocol: 0, owner: 1, output: pipeBuffer) == 0,
        "create actual SOCK_SEQPACKET pair with CLOEXEC/nonblocking")
    let a = pipeBuffer[0], b = pipeBuffer[1]
    var length = 0
    expect(POSIXVFS.socketOption(c, fd: a, level: 1, option: 3, value: buffer, capacity: 4, length: &length) == 0
        && buffer.load(as: Int32.self) == 5 && POSIXVFS.isSequencedPacket(c, fd: a), "SO_TYPE reports actual packet transport")
    expect(ipcSend(c, a, "abcdef") == 6 && ipcSend(c, a, "next") == 4, "queue independent records")
    let short = seqReceive(c, b, count: 2)
    expect(short.0 == 2 && short.1 == "ab" && short.3 == 0x20 && read(c, b, 16).1 == "next",
        "short packet receive discards its remainder while preserving next record")
    expect(ipcSend(c, a, "peeked") == 6, "queue packet for non-consuming inspection")
    let peek = seqReceive(c, b, count: 2, flags: 2 | 0x20)
    expect(peek.0 == 6 && peek.1 == "pe" && peek.3 == 0x20 && seqReceive(c, b, count: 6).1 == "peeked",
        "MSG_PEEK|MSG_TRUNC returns full length, copies bounded prefix, leaves record")
    expect(POSIXVFS.sendMessage(c, fd: a, buffer: UnsafeRawPointer(buffer), count: 0,
        flags: 0, rights: nil, rightsCount: 0) == 0 && POSIXVFS.poll(c, fd: b, events: 1) == 1,
        "zero-byte packet occupies a record and makes receiver readable")
    expect(read(c, b, 0).0 == 0 && POSIXVFS.poll(c, fd: b, events: 1) == 1,
        "zero-count read preserves queued packet")
    expect(seqReceive(c, b, count: 4).0 == 0 && POSIXVFS.poll(c, fd: b, events: 1) == 0
        && seqReceive(c, b, count: 4).0 == -11, "empty packet is consumed independently of EOF")
    expect(ipcSend(c, a, "discard") == 7 && seqReceive(c, b, count: 0, flags: 0x20).0 == 7
        && read(c, b, 1).0 == -11, "zero-capacity MSG_TRUNC receives and consumes whole record")
    for i in 0..<POSIXVFS.socketCapacity { buffer.storeBytes(of: UInt8(i % 251), toByteOffset: i, as: UInt8.self) }
    expect(POSIXVFS.write(c, fd: a, buffer: UnsafeRawPointer(buffer), count: POSIXVFS.socketCapacity + 1) == -90,
        "oversized sequenced packet returns EMSGSIZE without publishing prefix")
    expect(POSIXVFS.write(c, fd: a, buffer: UnsafeRawPointer(buffer), count: 16000) == 16000
        && POSIXVFS.write(c, fd: a, buffer: UnsafeRawPointer(buffer), count: 400) == -11,
        "insufficient ring space cannot partially send a record")
    expect(read(c, b, 16000).0 == 16000 && read(c, b, 1).0 == -11
        && POSIXVFS.write(c, fd: a, buffer: UnsafeRawPointer(buffer), count: 400) == 400
        && read(c, b, 400).0 == 400, "drain frees space and failed atomic send left no record")
    let file = Int32(vopen(c, "/tmp/seqpacket-rights", 0x42))
    expect(file >= 0 && write(c, file, "shared-data") == 11 && POSIXVFS.seek(c, fd: file, offset: 0, whence: 0) == 0
        && unlink(c, "/tmp/seqpacket-rights") == 0, "prepare unlinked OFD for packet rights")
    expect(ipcSend(c, a, "rights", rights: [file, -1]) == -9 && read(c, b, 1).0 == -11,
        "bad rights descriptor leaves packet queue untouched")
    expect(ipcSend(c, a, "rights", rights: [file]) == 6 && POSIXVFS.close(c, fd: file) == 0,
        "packet retains actual sender-closed OFD")
    let inspection = seqReceive(c, b, count: 2, flags: 2 | 0x40000000)
    let received = seqReceive(c, b, count: 1, flags: 0x40000000)
    expect(inspection.1 == "ri" && inspection.2.count == 1 && inspection.3 & 0x20 != 0
        && received.1 == "r" && received.2.count == 1 && received.3 & 0x20 != 0,
        "truncated peeking duplicates rights; truncated consumption transfers rights once")
    expect(read(c, inspection.2[0], 6).1 == "shared" && read(c, received.2[0], 5).1 == "-data"
        && POSIXVFS.fcntl(c, fd: received.2[0], command: 1, argument: 0) == 1,
        "packet SCM_RIGHTS retains OFD offsets and applies CMSG_CLOEXEC")
    expect(POSIXVFS.close(c, fd: inspection.2[0]) == 0 && POSIXVFS.close(c, fd: received.2[0]) == 0
        && read(c, b, 1).0 == -11, "short consumed packet has no tail or repeated rights")
    let event = Int32(POSIXVFS.eventFD(c, initial: 9, flags: 0))
    var right = event
    expect(withUnsafePointer(to: &right) { POSIXVFS.sendMessage(c, fd: a, buffer: UnsafeRawPointer(buffer), count: 0,
        flags: 0, rights: $0, rightsCount: 1) } == 0 && POSIXVFS.close(c, fd: event) == 0,
        "zero-byte packet can own a descriptor")
    let emptyRight = seqReceive(c, b, count: 0, flags: 0x40000000)
    expect(emptyRight.0 == 0 && emptyRight.2.count == 1 && read(c, emptyRight.2[0], 8).0 == 8
        && buffer.load(as: UInt64.self) == 9 && POSIXVFS.close(c, fd: emptyRight.2[0]) == 0,
        "zero-byte packet transfers its actual descriptor with no data iovec")
    let dropped = Int32(POSIXVFS.eventFD(c, initial: 0, flags: 0))
    right = dropped
    expect(withUnsafePointer(to: &right) { POSIXVFS.sendMessage(c, fd: a, buffer: UnsafeRawPointer(buffer), count: 0,
        flags: 0, rights: $0, rightsCount: 1) } == 0 && POSIXVFS.close(c, fd: dropped) == 0,
        "queue empty packet with final OFD reference")
    let noControl = seqReceive(c, b, count: 0, capacity: 0)
    expect(noControl.0 == 0 && noControl.2.isEmpty && noControl.3 == 8,
        "missing ancillary capacity discards empty-packet rights and reports CTRUNC")
    for _ in 0..<POSIXVFS.socketQueueCapacity {
        expect(POSIXVFS.sendMessage(c, fd: a, buffer: UnsafeRawPointer(buffer), count: 0,
            flags: 0, rights: nil, rightsCount: 0) == 0, "queue bounded empty packet")
    }
    expect(POSIXVFS.sendMessage(c, fd: a, buffer: UnsafeRawPointer(buffer), count: 0,
        flags: 0, rights: nil, rightsCount: 0) == -11 && POSIXVFS.poll(c, fd: a, events: 4) == 0,
        "empty packets exert real record queue backpressure")
    for _ in 0..<POSIXVFS.socketQueueCapacity { expect(seqReceive(c, b, count: 1).0 == 0, "drain empty packet") }
    expect(ipcSend(c, a, "final") == 5 && POSIXVFS.shutdownSocket(c, fd: a, how: 1) == 0
        && seqReceive(c, b, count: 16).1 == "final" && seqReceive(c, b, count: 16).0 == 0
        && ipcSend(c, b, "reply") == 5 && seqReceive(c, a, count: 5).1 == "reply",
        "packet shutdown drains queued records then EOF and preserves reverse direction")
    expect(POSIXVFS.close(c, fd: a) == 0 && POSIXVFS.close(c, fd: b) == 0, "close sequenced packet pair")
    let name = ipcAddress("seqpacket-type", abstract: true)
    let stream = ipcSocket(c)
    let listener = Int32(POSIXVFS.socket(c, domain: 1, type: 5, protocol: 0, owner: 1))
    let client = Int32(POSIXVFS.socket(c, domain: 1, type: 5, protocol: 0, owner: 1))
    expect(ipcBind(c, stream, name) == 0 && ipcBind(c, listener, name) == 0
        && POSIXVFS.listenSocket(c, fd: listener, backlog: 1) == 0 && ipcConnect(c, client, name) == 0,
        "abstract namespace distinguishes stream/packet types and connects correct listener")
    let accepted = Int32(POSIXVFS.acceptSocket(c, fd: listener, flags: 0, address: nil, capacity: 0, addressLength: &length))
    expect(accepted >= 0 && POSIXVFS.isSequencedPacket(c, fd: accepted)
        && ipcSend(c, client, "accepted") == 8 && read(c, accepted, 3).1 == "acc" && read(c, accepted, 1).0 == -11,
        "accepted endpoint retains actual record transport")
    for fd in [stream, listener, client, accepted] { expect(POSIXVFS.close(c, fd: fd) == 0, "close packet listen/connect fixture") }
    let beforeCycle = Heap.currentBytes
    expect(POSIXVFS.socketPair(c, domain: 1, type: 5, protocol: 0, owner: 1, output: pipeBuffer) == 0,
        "create packet cycle fixture")
    right = pipeBuffer[1]
    expect(withUnsafePointer(to: &right) { POSIXVFS.sendMessage(c, fd: pipeBuffer[0], buffer: UnsafeRawPointer(buffer),
        count: 0, flags: 0, rights: $0, rightsCount: 1) } == 0
        && POSIXVFS.close(c, fd: pipeBuffer[0]) == 0 && POSIXVFS.close(c, fd: pipeBuffer[1]) == 0
        && Heap.currentBytes == beforeCycle, "empty packet self-reference participates in actual SCM cycle collection")
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap, "packet queues, pending accepts and SCM_RIGHTS reclaim exact heap baseline")
}
