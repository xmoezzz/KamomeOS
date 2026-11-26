#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// Actual VM and proc rendering, with layouts specified independently of the
// walker. This file is an isolated candidate fixture, not a production shim.
private struct VisitMappingRecord: Equatable {
    let start: UInt64
    let end: UInt64
    let protection: Int
    let shared: Bool
    let node: Int
    let offset: UInt64

    init(_ start: UInt64, _ end: UInt64, _ protection: Int,
         _ shared: Bool = false, _ node: Int = -1, _ offset: UInt64 = 0) {
        self.start = start; self.end = end; self.protection = protection
        self.shared = shared; self.node = node; self.offset = offset
    }
}

private func visitMappingRows(_ root: UInt64) -> (Bool, [VisitMappingRecord]) {
    var rows: [VisitMappingRecord] = []
    let result = VirtualMemory.visitMappings(root: root) {
        rows.append(VisitMappingRecord($0, $1, $2, $3, $4, $5)); return true
    }
    return (result, rows)
}

private func visitMappingDigest(_ text: String) -> String {
    var hash: UInt64 = 14695981039346656037
    for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
    return String(hash, radix: 16)
}

private func visitMappingCheck(_ root: UInt64, _ expected: [VisitMappingRecord], _ label: String) {
    let pages = VirtualMemory.usedPages(), heap = Heap.currentBytes
    let result = visitMappingRows(root)
    expect(result.0 && result.1 == expected, "visit \(label): exact ordered logical tuples")
    var previous: UInt64 = 0
    for row in result.1 {
        expect(row.start >= previous && row.start < row.end, "visit \(label): non-overlapping ascending tuple")
        previous = row.end
    }
    expect(VirtualMemory.virtualBytes(root: root) == expected.reduce(0) { $0 + $1.end - $1.start },
        "visit \(label): resident pages do not double-count logical bytes")
    // Check every stopping boundary, including the last buffered tuple. A
    // subsequent full call must be independent of any earlier stop position.
    for stop in 1...max(1, expected.count) where !expected.isEmpty {
        var prefix: [VisitMappingRecord] = []
        let completed = VirtualMemory.visitMappings(root: root) {
            prefix.append(VisitMappingRecord($0, $1, $2, $3, $4, $5))
            return prefix.count < stop
        }
        expect(!completed && prefix == Array(expected.prefix(stop)),
            "visit \(label): false at tuple \(stop) returns exact prefix and stops")
    }
    expect(visitMappingRows(root).1 == expected, "visit \(label): early stop leaves no persistent cursor")
    expect(VirtualMemory.usedPages() == pages && Heap.currentBytes == heap,
        "visit \(label): callbacks and enumeration allocate no kernel resources")
    let text = expected.map {
        "\($0.start):\($0.end):\($0.protection):\($0.shared):\($0.node):\($0.offset)"
    }.joined(separator: "\n")
    print("VISIT_MAPPING_TUPLES case=\(label) rows=\(expected.count) fnv1a=\(visitMappingDigest(text))")
}

func runVisitMappingsChecks() {
    let beforePages = VirtualMemory.usedPages(), beforeHeap = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    let root = VirtualMemory.create()!
    let p = VirtualMemory.pageSize
    let low: UInt64 = 0x20000
    let b = VirtualMemory.userBase + 0x1ff000 // Straddles an L2 boundary.
    let far = VirtualMemory.userBase + 0x3ffff000 // Straddles an L1 boundary.
    let tail: UInt64 = 0x7000000000
    let fd = Int32(vopen(c, "/tmp/visit-mappings-fixture", 0xc2))
    expect(fd >= 3 && POSIXVFS.ftruncate(c, fd: fd, length: Int64(3 * p)) == 0,
        "visit setup: real ordinary file")
    let node = Int(POSIXVFS.descriptions![POSIXVFS.openIndex(c, fd: fd)!].node)

    visitMappingCheck(root, [], "empty")
    var invalidCalls = 0
    let invalidResult = VirtualMemory.visitMappings(root: VirtualMemory.kernelRoot) { _, _, _, _, _, _ in
        invalidCalls += 1; return true
    }
    expect(!invalidResult && invalidCalls == 0, "visit kernel root is rejected without a callback")

    // Create reservations in descending order. There are untouched intervals
    // before, between, and after resident leaves; the last one has no page table.
    expect(VirtualMemory.mapAnonymous(root: root, address: tail, length: 2 * p, protection: 0) == 0,
        "visit setup: sparse trailing interval")
    expect(VirtualMemory.mapAnonymous(root: root, address: b + 25 * p, length: p, protection: 3) == 0
        && VirtualMemory.mapAnonymous(root: root, address: b + 24 * p, length: p, protection: 1) == 0
        && VirtualMemory.mapAnonymous(root: root, address: b + 20 * p, length: 2 * p, protection: 0) == 0
        && VirtualMemory.mapAnonymous(root: root, address: b + 10 * p, length: 2 * p, protection: 3) == 0
        && VirtualMemory.mapAnonymous(root: root, address: b + 2 * p, length: 4 * p, protection: 1) == 0,
        "visit setup: sorted region insertion from descending requests")
    expect(VirtualMemory.map(root: root, address: far, length: 3 * p, protection: 1, shared: true)
        && VirtualMemory.map(root: root, address: b + 23 * p, length: p, protection: 5)
        && VirtualMemory.map(root: root, address: b + 12 * p, length: p, protection: 3)
        && VirtualMemory.map(root: root, address: b + 8 * p, length: 2 * p, protection: 3, shared: true)
        && VirtualMemory.map(root: root, address: b + 6 * p, length: p, protection: 1)
        && VirtualMemory.map(root: root, address: b, length: 2 * p, protection: 1)
        && VirtualMemory.map(root: root, address: low, length: p, protection: 5),
        "visit setup: eager leaves in different tables and exact region-end boundaries")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: b + 13 * p,
        length: 3 * p, protection: 1, offset: p, shared: true) == 0
        && POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: b + 16 * p,
        length: p, protection: 1, offset: 0, shared: true) == 0
        && POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: b + 17 * p,
        length: 2 * p, protection: 1, offset: 0, shared: false) == 0,
        "visit setup: shared/private ordinary file and discontinuous file offsets")
    expect(VirtualMemory.fileFault(root: root, address: b + 15 * p),
        "visit setup: non-present beyond-EOF descriptor remains a logical mapping")
    for offset in [UInt64(2), 4, 5, 11, 25] {
        expect(VirtualMemory.translate(root: root, address: b + offset * p) != nil,
            "visit setup: demand-populate sparse interval leaf \(offset)")
    }
    let expected = [
        VisitMappingRecord(low, low + p, 5),
        VisitMappingRecord(b, b + 7 * p, 1),
        VisitMappingRecord(b + 8 * p, b + 10 * p, 3, true),
        VisitMappingRecord(b + 10 * p, b + 13 * p, 3),
        VisitMappingRecord(b + 13 * p, b + 16 * p, 1, true, node, p),
        VisitMappingRecord(b + 16 * p, b + 17 * p, 1, true, node, 0),
        VisitMappingRecord(b + 17 * p, b + 19 * p, 1, false, node, 0),
        VisitMappingRecord(b + 20 * p, b + 22 * p, 0),
        VisitMappingRecord(b + 23 * p, b + 24 * p, 5),
        VisitMappingRecord(b + 24 * p, b + 25 * p, 1),
        VisitMappingRecord(b + 25 * p, b + 26 * p, 3),
        VisitMappingRecord(far, far + 3 * p, 1, true),
        VisitMappingRecord(tail, tail + 2 * p, 0),
    ]
    visitMappingCheck(root, expected, "mixed")

    // Exercise actual production proc text, including file serials, EOF tuple,
    // offset discontinuity, sharing, permissions, and heap/stack labels.
    let pid: Int32 = 30901
    let oldSnapshot = hostProcSnapshots[pid], oldTID = hostCurrentTID
    hostCurrentTID = 0
    hostProcSnapshots[pid] = ProcProcessSnapshot(pid: pid, tgid: pid, root: root,
        breakBase: b + 2 * p, stackTop: b + 13 * p, context: c)
    func hex(_ n: UInt64) -> String {
        let digits = String(n, radix: 16)
        return String(repeating: "0", count: max(0, 8 - digits.count)) + digits
    }
    let serial = POSIXVFS.nodes![node].serial
    let expectedText = """
    \(hex(low))-\(hex(low + p)) r-xp 00000000 00:00 0
    \(hex(b))-\(hex(b + 7 * p)) r--p 00000000 00:00 0 [heap]
    \(hex(b + 8 * p))-\(hex(b + 10 * p)) rw-s 00000000 00:00 0
    \(hex(b + 10 * p))-\(hex(b + 13 * p)) rw-p 00000000 00:00 0 [stack]
    \(hex(b + 13 * p))-\(hex(b + 16 * p)) r--s \(hex(p)) 00:01 \(serial)
    \(hex(b + 16 * p))-\(hex(b + 17 * p)) r--s 00000000 00:01 \(serial)
    \(hex(b + 17 * p))-\(hex(b + 19 * p)) r--p 00000000 00:01 \(serial)
    \(hex(b + 20 * p))-\(hex(b + 22 * p)) ---p 00000000 00:00 0
    \(hex(b + 23 * p))-\(hex(b + 24 * p)) r-xp 00000000 00:00 0
    \(hex(b + 24 * p))-\(hex(b + 25 * p)) r--p 00000000 00:00 0
    \(hex(b + 25 * p))-\(hex(b + 26 * p)) rw-p 00000000 00:00 0
    \(hex(far))-\(hex(far + 3 * p)) r--s 00000000 00:00 0
    \(hex(tail))-\(hex(tail + 2 * p)) ---p 00000000 00:00 0
    """ + "\n"
    let rendered = ProcFiles.render(ProcFile(kind: .maps, pid: pid), buffer: buffer, capacity: 16384)
    let actualText = rendered > 0 ? String(decoding: UnsafeBufferPointer(
        start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(rendered)), as: UTF8.self) : ""
    expect(rendered == Int64(expectedText.utf8.count) && actualText == expectedText,
        "visit maps rendering matches complete expected public text")
    expect(ProcFiles.render(ProcFile(kind: .maps, pid: pid), buffer: buffer, capacity: 17) == -28,
        "visit maps refuses an undersized output buffer")
    print("VISIT_MAPPING_TEXT bytes=\(rendered) fnv1a=\(visitMappingDigest(actualText))")
    hostProcSnapshots[pid] = oldSnapshot; hostCurrentTID = oldTID

    let child = VirtualMemory.clone(root: root)!
    visitMappingCheck(child, expected, "fork")
    expect(VirtualMemory.protectStatus(root: root, address: b + 3 * p, length: 2 * p, protection: 3) == 0
        && VirtualMemory.unmap(root: root, address: b + 4 * p, length: p),
        "visit mutate: split anonymous permissions and unmap a suffix")
    var changed = expected
    changed.replaceSubrange(1...1, with: [VisitMappingRecord(b, b + 3 * p, 1),
        VisitMappingRecord(b + 3 * p, b + 4 * p, 3), VisitMappingRecord(b + 5 * p, b + 7 * p, 1)])
    visitMappingCheck(root, changed, "split-hole")
    visitMappingCheck(child, expected, "fork-unchanged")
    expect(VirtualMemory.mapAnonymous(root: root, address: b + 14 * p, length: p,
        protection: 0, fixed: true) == 0, "visit mutate: replace middle file page with lazy anonymous interval")
    let fileRecord = changed.firstIndex { $0.start == b + 13 * p }!
    changed.replaceSubrange(fileRecord...fileRecord, with: [
        VisitMappingRecord(b + 13 * p, b + 14 * p, 1, true, node, p),
        VisitMappingRecord(b + 14 * p, b + 15 * p, 0),
        VisitMappingRecord(b + 15 * p, b + 16 * p, 1, true, node, 3 * p)])
    visitMappingCheck(root, changed, "file-replaced")
    expect(POSIXVFS.ftruncate(c, fd: fd, length: Int64(p)) == 0,
        "visit mutate: invalidate file translations without losing logical reservations")
    visitMappingCheck(root, changed, "file-truncated")
    visitMappingCheck(child, expected, "fork-file-truncated")

    VirtualMemory.destroy(root: child)
    VirtualMemory.destroy(root: root)
    expect(POSIXVFS.close(c, fd: fd) == 0 && unlink(c, "/tmp/visit-mappings-fixture") == 0,
        "visit cleanup: ordinary inode and data")
    POSIXVFS.destroyContext(c)

    let sparse = VirtualMemory.create()!
    expect(VirtualMemory.mapAnonymous(root: sparse, address: tail, length: 64 * 1024 * 1024, protection: 0) == 0
        && VirtualMemory.mapAnonymous(root: sparse, address: low, length: p, protection: 1) == 0,
        "visit setup: no resident descriptors anywhere")
    visitMappingCheck(sparse, [VisitMappingRecord(low, low + p, 1),
        VisitMappingRecord(tail, tail + 64 * 1024 * 1024, 0)], "only-reservations")
    VirtualMemory.destroy(root: sparse)
    let eager = VirtualMemory.create()!
    expect(VirtualMemory.map(root: eager, address: tail, length: p, protection: 3, shared: true)
        && VirtualMemory.map(root: eager, address: low, length: p, protection: 1),
        "visit setup: no anonymous intervals anywhere")
    visitMappingCheck(eager, [VisitMappingRecord(low, low + p, 1),
        VisitMappingRecord(tail, tail + p, 3, true)], "only-leaves")
    VirtualMemory.destroy(root: eager)
    expect(VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap,
        "visit all roots, physical pages, mapping leases and file storage return exact baseline")
}

