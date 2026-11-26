// IPv4 SOCK_STREAM between endpoints of this kernel's software loopback.
// Only 127/8 routes exist. Local byte delivery and peer closure are synchronous;
// there is no NIC, host forwarding, external route or fabricated remote peer.
extension POSIXVFS {
    private static func internetAddress(_ bytes: UnsafePointer<UInt8>, count: Int) -> (UInt32, UInt16)? {
        if count < 16 || bytes[0] != 2 || bytes[1] != 0 { return nil }
        let port = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        let address = (UInt32(bytes[4]) << 24) | (UInt32(bytes[5]) << 16) | (UInt32(bytes[6]) << 8) | UInt32(bytes[7])
        return (address, port)
    }

    private static func writeInternetAddress(node: Int, address: UInt32, port: UInt16) {
        let state = socketState(node)
        let bytes = socketAddress(node)
        for i in 0..<16 { bytes[i] = 0 }
        bytes[0] = 2
        bytes[2] = UInt8(port >> 8); bytes[3] = UInt8(truncatingIfNeeded: port)
        for i in 0..<4 { bytes[4 + i] = UInt8(truncatingIfNeeded: address >> UInt32((3 - i) * 8)) }
        state.pointee.internetAddress = address
        state.pointee.internetPort = port
        state.pointee.addressLength = 16
    }

    private static func portAvailable(node: Int, address: UInt32, port: UInt16, reuse: Bool) -> Bool {
        let current = socketState(node).pointee
        for i in 1..<maximumNodes where i != node && nodes![i].kind == 7 {
            let other = socketState(i).pointee
            if other.domain != 2 || other.network != current.network || other.closed || !other.internetReserved
                || other.internetPort != port { continue }
            if address != 0 && other.internetAddress != 0 && address != other.internetAddress { continue }
            if reuse && current.reuseAddress && other.reuseAddress && !current.listening && !other.listening { continue }
            return false
        }
        return true
    }

    private static func reserveInternetPort(node: Int, address: UInt32, requested: UInt16) -> Int64 {
        var port = requested
        if port != 0 {
            if port < 1024 && !callerCredentials().has(LinuxCapability.bindService) { return -13 }
            if !portAvailable(node: node, address: address, port: port, reuse: true) { return -98 }
        } else {
            var found = false
            for candidate in 32768...60999 {
                if portAvailable(node: node, address: address, port: UInt16(candidate), reuse: false) {
                    port = UInt16(candidate); found = true; break
                }
            }
            if !found { return -98 }
        }
        writeInternetAddress(node: node, address: address, port: port)
        socketState(node).pointee.internetReserved = true
        socketState(node).pointee.boundKind = 3
        return 0
    }

    static func bindInternetSocket(node: Int, address bytes: UnsafePointer<UInt8>, count: Int) -> Int64 {
        let state = socketState(node)
        if state.pointee.boundKind != 0 || state.pointee.connected || state.pointee.listening { return -22 }
        guard let (address, port) = internetAddress(bytes, count: count) else { return -22 }
        if address != 0 && address >> 24 != 127 { return -99 }
        return reserveInternetPort(node: node, address: address, requested: port)
    }

    static func listenInternetSocket(node: Int) -> Int64 {
        let state = socketState(node)
        if state.pointee.boundKind == 0 {
            let result = reserveInternetPort(node: node, address: 0, requested: 0)
            if result != 0 { return result }
        }
        for i in 1..<maximumNodes where i != node && nodes![i].kind == 7 {
            let other = socketState(i).pointee
            if other.domain == 2 && other.network == state.pointee.network && other.listening && !other.closed
                && other.internetPort == state.pointee.internetPort
                && (other.internetAddress == 0 || state.pointee.internetAddress == 0
                    || other.internetAddress == state.pointee.internetAddress) { return -98 }
        }
        return 0
    }

    static func connectInternetSocket(node: Int, address bytes: UnsafePointer<UInt8>, count: Int, owner: Int32) -> Int64 {
        let state = socketState(node)
        if state.pointee.connected { return -106 }
        if state.pointee.listening { return -22 }
        guard let (requestedAddress, port) = internetAddress(bytes, count: count) else { return -22 }
        let destination = requestedAddress == 0 ? UInt32(0x7f000001) : requestedAddress
        if destination >> 24 != 127 || !(NetworkNamespaces.snapshot(state.pointee.network)?.loopbackUp ?? false) { return -101 }
        if state.pointee.boundKind == 0 {
            let result = reserveInternetPort(node: node, address: 0x7f000001, requested: 0)
            if result != 0 { return result }
        }
        var listener = -1
        for i in 1..<maximumNodes where i != node && nodes![i].kind == 7 {
            let other = socketState(i).pointee
            if other.domain == 2 && other.network == state.pointee.network && other.listening && !other.closed
                && other.internetPort == port && (other.internetAddress == 0 || other.internetAddress == destination) {
                listener = i; break
            }
        }
        if listener < 0 { return -111 }
        let server = socketState(listener)
        if server.pointee.acceptCount >= server.pointee.backlog { return -11 }
        let acceptedOpen = allocateSocket(owner: server.pointee.owner, flags: 0, network: server.pointee.network, domain: 2)
        if acceptedOpen < 0 { return acceptedOpen }
        let accepted = Int(descriptions![Int(acceptedOpen)].node)
        let acceptedState = socketState(accepted)
        acceptedState.pointee.ownerUID = server.pointee.ownerUID
        acceptedState.pointee.ownerGID = server.pointee.ownerGID
        acceptedState.pointee.keepAlive = server.pointee.keepAlive
        acceptedState.pointee.noDelay = server.pointee.noDelay
        acceptedState.pointee.boundKind = 3
        writeInternetAddress(node: accepted, address: destination, port: port)
        if state.pointee.internetAddress == 0 {
            writeInternetAddress(node: node, address: 0x7f000001, port: state.pointee.internetPort)
        }
        socketOwner(state, owner)
        let credentials = callerCredentials()
        state.pointee.ownerUID = credentials.effectiveUID
        state.pointee.ownerGID = credentials.effectiveGID
        pairSockets(node, accepted)
        let tail = (server.pointee.acceptHead + server.pointee.acceptCount) % socketQueueCapacity
        socketAccepts(listener)[tail] = Int32(acceptedOpen)
        server.pointee.acceptCount += 1
        descriptions![Int(acceptedOpen)].inflight = 1
        return 0
    }
}
