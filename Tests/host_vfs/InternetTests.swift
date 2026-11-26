func ipv4Address(_ address: UInt32, _ port: UInt16) -> [UInt8] {
    [2, 0, UInt8(port >> 8), UInt8(truncatingIfNeeded: port),
     UInt8(address >> 24), UInt8(truncatingIfNeeded: address >> 16),
     UInt8(truncatingIfNeeded: address >> 8), UInt8(truncatingIfNeeded: address), 0, 0, 0, 0, 0, 0, 0, 0]
}

func runInternetChecks() {
    let heap = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    let oldTID = hostCurrentTID, oldNamespaces = hostNamespaces, oldCredentials = hostCredentials
    hostCurrentTID = 1902; hostNamespaces = TaskNamespaces(); hostCredentials = ProcessCredentials()
    let counters = NetworkNamespaces.snapshot(0)!
    func socket() -> Int32 { Int32(POSIXVFS.socket(c, domain: 2, type: 1 | Int32(POSIXVFS.nonblockFlag), protocol: 6, owner: 1902)) }
    func accept(_ fd: Int32) -> Int32 {
        var length = 0
        let result = POSIXVFS.acceptSocket(c, fd: fd, flags: POSIXVFS.nonblockFlag,
            address: buffer.assumingMemoryBound(to: UInt8.self), capacity: 16, addressLength: &length)
        expect(result >= 0 && length == 16 && buffer.load(as: UInt16.self) == 2, "IPv4 accept returns real sockaddr_in")
        return Int32(result)
    }
    func name(_ fd: Int32, peer: Bool = false) -> (UInt32, UInt16) {
        var length = 0
        expect(POSIXVFS.nameSocket(c, fd: fd, peer: peer, address: buffer.assumingMemoryBound(to: UInt8.self),
            capacity: 16, addressLength: &length) == 0 && length == 16, "IPv4 address query")
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        return ((UInt32(bytes[4]) << 24) | (UInt32(bytes[5]) << 16) | (UInt32(bytes[6]) << 8) | UInt32(bytes[7]),
                (UInt16(bytes[2]) << 8) | UInt16(bytes[3]))
    }
    expect(POSIXVFS.socket(c, domain: 2, type: 2, protocol: 0, owner: 1902) == -94
        && POSIXVFS.socket(c, domain: 2, type: 1, protocol: 17, owner: 1902) == -93
        && POSIXVFS.socketPair(c, domain: 2, type: 1, protocol: 0, owner: 1902, output: pipeBuffer) == -95,
        "unimplemented UDP, non-TCP protocol and Internet socketpair return explicit errors")
    let privileged = socket()
    hostCredentials.effective &= ~(UInt64(1) << LinuxCapability.bindService)
    expect(ipcBind(c, privileged, ipv4Address(0, 80)) == -13, "privileged port requires CAP_NET_BIND_SERVICE")
    hostCredentials = ProcessCredentials()
    expect(ipcBind(c, privileged, ipv4Address(0, 80)) == 0 && POSIXVFS.close(c, fd: privileged) == 0,
        "capable caller owns and releases the actual low port")
    let listener = socket(), collision = socket(), client = socket(), second = socket()
    expect(listener >= 0 && collision >= 0 && client >= 0 && second >= 0, "IPv4 stream fixture descriptors")
    expect(ipcBind(c, listener, ipv4Address(0, 0)) == 0, "wildcard bind allocates an ephemeral port")
    let port = name(listener).1
    expect(port >= 32768 && ipcBind(c, collision, ipv4Address(0x7f000001, port)) == -98,
        "wildcard reservation conflicts with a specific address in the same namespace")
    expect(ipcBind(c, collision, ipv4Address(0x08080808, 12345)) == -99,
        "nonlocal bind address returns EADDRNOTAVAIL")
    expect(POSIXVFS.listenSocket(c, fd: listener, backlog: 1) == 0
        && ipcConnect(c, client, ipv4Address(0x08080808, port)) == -101,
        "external destination has no fabricated route")
    let beforeConnect = Heap.currentBytes
    Heap.failAfter = 0
    let failedConnect = ipcConnect(c, client, ipv4Address(0x7f000001, port))
    Heap.failAfter = -1
    expect(failedConnect == -12 && Heap.currentBytes == beforeConnect && POSIXVFS.poll(c, fd: listener, events: 1) == 0,
        "failed accepted-endpoint allocation publishes no peer or backlog entry")
    expect(ipcConnect(c, client, ipv4Address(0x7f000001, port)) == 0
        && ipcConnect(c, second, ipv4Address(0x7f000001, port)) == -11,
        "local connect establishes a peer and respects the actual accept backlog")
    let accepted = accept(listener)
    expect(name(client, peer: true) == (0x7f000001, port) && name(client).1 != port,
        "local and peer endpoints expose distinct assigned ports")
    expect(ipcConnect(c, second, ipv4Address(0x7f000001, port)) == 0, "accept frees real backlog capacity")
    let secondAccepted = accept(listener)
    var length = 0
    expect(POSIXVFS.socketOption(c, fd: accepted, level: 1, option: 39, value: buffer, capacity: 4, length: &length) == 0
        && buffer.load(as: Int32.self) == 2, "accepted stream retains SO_DOMAIN=AF_INET")
    expect(POSIXVFS.socketOption(c, fd: accepted, level: 1, option: 38, value: buffer, capacity: 4, length: &length) == 0
        && buffer.load(as: Int32.self) == 6, "IPv4 stream reports IPPROTO_TCP")
    buffer.storeBytes(of: Int32(1), as: Int32.self)
    expect(POSIXVFS.setSocketOption(c, fd: client, level: 6, option: 1, value: UnsafeRawPointer(buffer), count: 4) == 0
        && POSIXVFS.socketOption(c, fd: client, level: 6, option: 1, value: buffer, capacity: 4, length: &length) == 0
        && buffer.load(as: Int32.self) == 1, "TCP_NODELAY state is retained")
    expect(write(c, client, "request") == 7 && read(c, accepted, 7).1 == "request",
        "IPv4 loopback streams exchange actual bytes")
    expect(ipcSend(c, client, "x", rights: [1]) == -95 && read(c, accepted, 1).0 == -11,
        "Internet streams reject SCM_RIGHTS without queuing bytes or references")
    for i in 0..<POSIXVFS.socketCapacity { buffer.storeBytes(of: UInt8(61), toByteOffset: i, as: UInt8.self) }
    expect(POSIXVFS.write(c, fd: client, buffer: UnsafeRawPointer(buffer), count: POSIXVFS.socketCapacity) == Int64(POSIXVFS.socketCapacity)
        && write(c, client, "x") == -11 && POSIXVFS.poll(c, fd: client, events: 4) == 0,
        "IPv4 stream uses bounded buffers and observable backpressure")
    expect(read(c, accepted, POSIXVFS.socketCapacity).0 == Int64(POSIXVFS.socketCapacity)
        && POSIXVFS.poll(c, fd: client, events: 4) & 4 != 0, "receiver consumption restores writable readiness")
    expect(POSIXVFS.shutdownSocket(c, fd: client, how: 1) == 0 && read(c, accepted, 1).0 == 0
        && write(c, accepted, "reply") == 5 && read(c, client, 5).1 == "reply",
        "IPv4 half-close preserves the other stream direction")

    let automatic = socket(), reuseA = socket(), reuseB = socket()
    expect(POSIXVFS.listenSocket(c, fd: automatic, backlog: 1) == 0 && name(automatic).1 >= 32768
        && POSIXVFS.close(c, fd: automatic) == 0, "listen without bind reserves a real ephemeral wildcard port")
    buffer.storeBytes(of: Int32(1), as: Int32.self)
    expect(POSIXVFS.setSocketOption(c, fd: reuseA, level: 1, option: 2, value: UnsafeRawPointer(buffer), count: 4) == 0
        && POSIXVFS.setSocketOption(c, fd: reuseB, level: 1, option: 2, value: UnsafeRawPointer(buffer), count: 4) == 0
        && ipcBind(c, reuseA, ipv4Address(0x7f000003, port + 100)) == 0
        && ipcBind(c, reuseB, ipv4Address(0x7f000003, port + 100)) == 0,
        "SO_REUSEADDR permits compatible inactive port reservations")
    expect(POSIXVFS.listenSocket(c, fd: reuseA, backlog: 1) == 0
        && POSIXVFS.listenSocket(c, fd: reuseB, backlog: 1) == -98
        && POSIXVFS.close(c, fd: reuseA) == 0 && POSIXVFS.close(c, fd: reuseB) == 0,
        "SO_REUSEADDR cannot create competing active listeners")

    let network = NetworkNamespaces.create()!
    hostNamespaces.network = network
    let privateListener = socket(), privateClient = socket()
    expect(ipcBind(c, privateListener, ipv4Address(0, port)) == 0
        && POSIXVFS.listenSocket(c, fd: privateListener, backlog: 1) == 0,
        "another network namespace may bind the same wildcard port")
    expect(ipcConnect(c, privateClient, ipv4Address(0x7f000002, port)) == -101,
        "fresh namespace loopback is down until explicitly enabled")
    expect(NetworkNamespaces.setLoopback(network, up: true) == 0
        && ipcConnect(c, privateClient, ipv4Address(0x7f000002, port)) == 0,
        "enabled loopback routes its actual 127/8 address range")
    let privateAccepted = accept(privateListener)
    expect(write(c, privateClient, "isolated") == 8 && read(c, privateAccepted, 8).1 == "isolated"
        && read(c, secondAccepted, 1).0 == -11, "same-port streams cannot cross network namespaces")
    expect(write(c, second, "retained") == 8 && read(c, secondAccepted, 8).1 == "retained",
        "existing descriptor remains in its creation network namespace")
    expect(NetworkNamespaces.snapshot(network)!.transmittedBytes == 8
        && NetworkNamespaces.snapshot(0)!.transmittedBytes == counters.transmittedBytes + 7 + UInt64(POSIXVFS.socketCapacity) + 5 + 8,
        "per-namespace counters measure actual delivered stream bytes")
    expect(NetworkNamespaces.setLoopback(network, up: false) == 0 && write(c, privateClient, "x") == -101
        && read(c, privateAccepted, 1).0 == -11, "down loopback stops delivery without fabricating receipt")
    NetworkNamespaces.release(network)
    expect(NetworkNamespaces.valid(network), "sockets pin the network namespace independently of a task")
    hostCurrentTID = oldTID; hostNamespaces = oldNamespaces; hostCredentials = oldCredentials
    for fd in [listener, collision, client, second, accepted, secondAccepted, privateListener, privateClient, privateAccepted] {
        expect(POSIXVFS.close(c, fd: fd) == 0, "close IPv4 fixture endpoint")
    }
    expect(!NetworkNamespaces.valid(network), "final Internet endpoint reclaims its network namespace")
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap, "IPv4 stream and port lifecycle recovers exact heap baseline")
}
