func runDescriptorProfileChecks() {
    let expectedFDs = hostArchiveEnabled ? 256 : 64
    let expectedOFDs = hostArchiveEnabled ? 1024 : 256
    expect(POSIXVFS.maximumDescriptors == expectedFDs
        && POSIXVFS.maximumOpenDescriptions == expectedOFDs
        && POSIXVFS.maximumEpollWatches == expectedFDs,
        "FD, OFD and epoll limits use the selected boot profile")
    expect(!POSIXVFS.configureDescriptorCapacity(desktop: !hostArchiveEnabled)
        && POSIXVFS.maximumDescriptors == expectedFDs
        && POSIXVFS.maximumOpenDescriptions == expectedOFDs,
        "an initialized descriptor profile cannot change under existing tables")

    // Distinct bits in every 64-bit word expose both word-order and boundary
    // errors; the assertions do not depend on an encode/decode round trip.
    let words: [UInt64] = [0x8000_0000_0000_0021, 0x8000_0000_0000_2001,
                          0x8000_0000_0040_0001, 0x8000_0040_0000_0001]
    buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 256)
    for (index, word) in words.enumerated() { buffer.storeBytes(of: word, toByteOffset: index * 8, as: UInt64.self) }
    let selected = SelectFDSet.decode(UnsafeRawPointer(buffer), count: 256, maximum: 256)!
    expect(MemoryLayout<SelectFDSet>.size == 32 && MemoryLayout<SelectFDSet>.stride == 32,
        "pselect interests occupy four inline words without owned allocations")
    let expectedBits: Set<Int> = [0, 5, 63, 64, 77, 127, 128, 150, 191, 192, 230, 255]
    for descriptor in 0..<256 {
        expect(selected.contains(descriptor) == expectedBits.contains(descriptor),
            "pselect decodes the exact descriptor in each of its four words")
    }
    expect(!selected.contains(-1) && !selected.contains(256), "pselect value access stays within its fixed capacity")
    expect(SelectFDSet.decode(UnsafeRawPointer(buffer), count: 256, maximum: 64) == nil,
        "ordinary profile rejects selected descriptors above 63")
    let oneWord = SelectFDSet.decode(UnsafeRawPointer(buffer), count: 64, maximum: 64)!
    expect(oneWord.word(0) == words[0] && oneWord.word(1) == 0,
        "nfds64 does not inspect later user fd-set words")
    let partial = SelectFDSet.decode(UnsafeRawPointer(buffer), count: 65, maximum: 256)!
    expect(partial.word(0) == words[0] && partial.word(1) == 1 && partial.word(2) == 0,
        "bits above nfds in the final input word are ignored as padding")
    expect(SelectFDSet.decode(UnsafeRawPointer(buffer), count: 63, maximum: 64)!.word(0) == 0x21,
        "nfds63 masks bit63 without a shift-by64 boundary error")

    // A blocked continuation owns a value copy even if the caller later
    // changes its memory, or another interest set is independently modified.
    var changed = selected
    changed.insert(42)
    buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 128)
    expect(changed.contains(42) && !selected.contains(42) && selected.contains(255),
        "saved pselect interests are independent of user storage and later value mutations")
    buffer.initializeMemory(as: UInt8.self, repeating: 0xa5, count: 256)
    selected.encode(buffer, count: 65)
    expect(buffer.load(as: UInt64.self) == words[0]
        && buffer.load(fromByteOffset: 8, as: UInt64.self) == 1
        && buffer.load(fromByteOffset: 16, as: UInt64.self) == 0xa5a5_a5a5_a5a5_a5a5,
        "partial pselect output writes exactly the requested fd-set words")
    selected.encode(buffer, count: 1024)
    for index in 0..<16 {
        expect(buffer.load(fromByteOffset: index * 8, as: UInt64.self) == (index < 4 ? words[index] : 0),
            "nfds1024 output clears every unsupported high word")
    }
    expect(buffer.load(fromByteOffset: 128, as: UInt64.self) == 0xa5a5_a5a5_a5a5_a5a5,
        "nfds1024 output never writes past its 128-byte ABI range")
    expect(SelectFDSet.decode(UnsafeRawPointer(buffer), count: 1024, maximum: 256) != nil,
        "nfds can exceed the profile when no out-of-range descriptor is selected")
    buffer.storeBytes(of: UInt64(1), toByteOffset: 32, as: UInt64.self)
    expect(SelectFDSet.decode(UnsafeRawPointer(buffer), count: 257, maximum: 256) == nil
        && SelectFDSet.decode(UnsafeRawPointer(buffer), count: 256, maximum: 256) != nil,
        "descriptor256 is rejected when selected and ignored only when outside nfds")
    buffer.storeBytes(of: UInt64(0), toByteOffset: 32, as: UInt64.self)
    buffer.storeBytes(of: UInt64(1) << 63, toByteOffset: 120, as: UInt64.self)
    expect(SelectFDSet.decode(UnsafeRawPointer(buffer), count: 1024, maximum: 256) == nil
        && SelectFDSet.decode(UnsafeRawPointer(buffer), count: 1023, maximum: 256) != nil,
        "the last ABI word is validated without mistaking its padding for a selected FD")
    expect(SelectFDSet.decode(UnsafeRawPointer(buffer), count: 1025, maximum: 256) == nil
        && SelectFDSet.decode(UnsafeRawPointer(buffer), count: -1, maximum: 256) == nil,
        "fd-set decoding enforces the declared ABI bounds")

    // Existing epoll-capacity tests fill every watch and every global OFD.
    // Here the highest-numbered descriptor also crosses clone and exec-close
    // paths, and /proc reports the same live profile used by allocation.
    let heap = Heap.currentBytes
    let context = POSIXVFS.createContext()!
    let event = Int32(POSIXVFS.eventFD(context, initial: 1, flags: 0x800))
    let epoll = Int32(POSIXVFS.epollCreate(context, flags: 0))
    let high = Int32(expectedFDs - 1)
    expect(event >= 0 && epoll >= 0
        && POSIXVFS.dupTo(context, oldFD: event, newFD: high, flags: POSIXVFS.closeExecFlag) == Int64(high)
        && POSIXVFS.poll(context, fd: high, events: 1) == 1,
        "highest profile descriptor is a real readable OFD alias")
    expect(POSIXVFS.epollControl(context, epfd: epoll, operation: 1, fd: high, events: 1, data: UInt64(high)) == 0
        && POSIXVFS.epollWait(context, epfd: epoll, maxEvents: expectedFDs, buffer: buffer) == 1
        && buffer.load(fromByteOffset: 8, as: UInt64.self) == UInt64(high),
        "epoll returns the highest descriptor with the actual AArch64 event layout")
    let clone = POSIXVFS.cloneContext(context)!
    expect(POSIXVFS.openIndex(clone, fd: high) == POSIXVFS.openIndex(context, fd: high)
        && POSIXVFS.fcntl(clone, fd: high, command: 1, argument: 0) == 1
        && read(clone, high, 8).0 == 8 && buffer.load(as: UInt64.self) == 1
        && POSIXVFS.poll(context, fd: high, events: 1) == 0,
        "fork-style descriptor copying retains high aliases and shared readiness")
    POSIXVFS.closeOnExec(clone)
    expect(POSIXVFS.openIndex(clone, fd: high) == nil
        && POSIXVFS.openIndex(context, fd: high) != nil,
        "exec closes the high CLOEXEC descriptor only in its copied table")
    POSIXVFS.destroyContext(clone)
    expect(POSIXVFS.dupTo(context, oldFD: event, newFD: Int32(expectedFDs)) == -9
        && POSIXVFS.dup(context, oldFD: event, minimum: Int32(expectedFDs)) == -22,
        "dup bounds agree with the configured descriptor capacity")
    let previous = hostProcSnapshots[30000]
    var snapshot = ProcProcessSnapshot()
    snapshot.pid = 30000; snapshot.tgid = 30000; snapshot.context = context
    hostProcSnapshots[30000] = snapshot
    let status = Int32(vopen(context, "/proc/30000/status"))
    expect(status >= 0 && read(context, status, 4096).1.contains("FDSize:\t\(expectedFDs)\n"),
        "real proc status reports the active descriptor profile")
    expect(POSIXVFS.close(context, fd: status) == 0, "close profile status descriptor")
    hostProcSnapshots[30000] = previous
    POSIXVFS.destroyContext(context)
    expect(Heap.currentBytes == heap, "high descriptors, cloned tables and epoll restore exact heap ownership")
}
