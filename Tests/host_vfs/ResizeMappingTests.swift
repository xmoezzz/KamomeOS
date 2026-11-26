#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

private func resizeByte(_ root: UInt64, _ address: UInt64) -> UInt8? {
    guard let physical = VirtualMemory.translate(root: root, address: address) else { return nil }
    return UnsafePointer<UInt8>(bitPattern: UInt(physical))!.pointee
}

private func resizeStore(_ root: UInt64, _ address: UInt64, _ value: UInt8) -> Bool {
    var byte = value
    return withUnsafeBytes(of: &byte) {
        VirtualMemory.copyOut(root: root, kernel: $0.baseAddress!, user: address, count: 1)
    }
}

func runResizeMappingChecks() {
    let startChecks = checks
    for memoryFile in [false, true] {
        let beforeHeap = Heap.currentBytes, beforePages = VirtualMemory.usedPages()
        let context = POSIXVFS.createContext()!
        let pathname = memoryFile ? "resize-memfd" : "/tmp/resize-ordinary"
        let fd: Int32
        if memoryFile {
            fd = Int32(path(pathname) { POSIXVFS.memoryCreate(context, name: $0, length: $1, flags: 3) })
        } else {
            fd = Int32(vopen(context, pathname, 0xc2))
        }
        let other = Int32(vopen(context, "/tmp/resize-neighbor", 0xc2))
        expect(fd >= 0 && other >= 0, "resize fixture opens two distinct inodes")
        expect(POSIXVFS.ftruncate(context, fd: fd, length: 16384) == 0
            && POSIXVFS.ftruncate(context, fd: other, length: 4096) == 0,
            "resize fixture allocates real initial file bytes")
        for index in 0..<4 {
            expect(write(context, fd, String(UnicodeScalar(65 + index)!), offset: Int64(index * 4096)) == 1,
                "resize fixture initializes each target page")
        }
        expect(write(context, other, "N", offset: 0) == 1, "neighbor has independent nonzero data")
        let parent = VirtualMemory.create()!
        let base = VirtualMemory.userBase + 0x1b000000
        let privateBase = base + 0x100000
        let independentBase = base + 0x200000
        expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: parent, address: base, length: 20480,
            protection: 3, offset: 0, shared: true) == 0,
            "target shared mapping retains one page beyond EOF")
        expect(VirtualMemory.unmap(root: parent, address: base + 8192, length: 4096),
            "middle unmap splits target interval into two independently retained ranges")
        expect(POSIXVFS.mapMemoryFile(context, fd: other, root: parent, address: base + 8192, length: 4096,
            protection: 1, offset: 0, shared: true) == 0,
            "readonly neighboring inode occupies the hole between target intervals")
        expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: parent, address: privateBase, length: 20480,
            protection: 3, offset: 0, shared: false) == 0,
            "private target snapshot retains the same EOF reservation")
        expect(resizeStore(parent, privateBase, 80) && resizeStore(parent, privateBase + 4224, 81),
            "private target pages contain independent modifications before fork")
        let child = VirtualMemory.clone(root: parent)!
        expect(resizeStore(child, privateBase, 75), "forked private copy can differ from its parent")
        let independent = VirtualMemory.create()!
        expect(POSIXVFS.mapMemoryFile(context, fd: fd, root: independent, address: independentBase, length: 16384,
            protection: 1, offset: 4096, shared: true) == 0,
            "independent root maps target with nonzero file offset and its own EOF tail")
        let sharedPhysical = VirtualMemory.translate(root: parent, address: base + 4096)!
        expect(VirtualMemory.translate(root: child, address: base + 4096) == sharedPhysical
            && VirtualMemory.translate(root: independent, address: independentBase) == sharedPhysical,
            "forked and independent shared aliases retain the same physical identity")
        let neighborPhysical = VirtualMemory.translate(root: parent, address: base + 8192)!
        expect(VirtualMemory.fileFault(root: parent, address: base + 16384)
            && VirtualMemory.fileFault(root: child, address: privateBase + 16384)
            && VirtualMemory.fileFault(root: independent, address: independentBase + 12288),
            "all target EOF reservations start invalid, including inherited private copies")

        expect(POSIXVFS.ftruncate(context, fd: fd, length: 4113) == 0,
            "target shrinks through a partially retained page")
        expect(resizeByte(parent, base + 4096) == 66
            && resizeByte(parent, privateBase + 4224) == 0
            && resizeByte(child, privateBase + 4224) == 0,
            "partial shrink preserves valid prefix and zeroes private tails in both roots")
        expect(resizeByte(parent, privateBase) == 80 && resizeByte(child, privateBase) == 75,
            "partial shrink does not repopulate or merge retained private data")
        expect(VirtualMemory.fileFault(root: parent, address: base + 12288)
            && VirtualMemory.fileFault(root: child, address: privateBase + 8192)
            && VirtualMemory.fileFault(root: independent, address: independentBase + 4096),
            "shrink revokes every matching interval, nonzero offset and private alias")
        expect(VirtualMemory.translate(root: parent, address: base + 8192) == neighborPhysical
            && resizeByte(parent, base + 8192) == 78 && resizeByte(child, base + 8192) == 78,
            "target resize leaves adjacent replacement-file mappings and bytes unchanged")
        expect(!VirtualMemory.validate(root: parent, address: base + 8192, length: 1, write: true)
            && !VirtualMemory.validate(root: child, address: base + 8192, length: 1, write: true),
            "target shrink preserves the neighboring inode's readonly permissions in both roots")
        expect(VirtualMemory.protectStatus(root: child, address: privateBase + 16384,
            length: 4096, protection: 0) == 0, "EOF private reservation can remain PROT_NONE")

        expect(POSIXVFS.ftruncate(context, fd: fd, length: 20480) == 0,
            "growth reconnects former EOF reservations across all interval lists")
        expect(VirtualMemory.translate(root: parent, address: base + 4096) == sharedPhysical
            && VirtualMemory.translate(root: child, address: base + 4096) == sharedPhysical
            && resizeByte(parent, base + 12288) == 0 && resizeByte(child, base + 16384) == 0
            && resizeByte(independent, independentBase + 12288) == 0,
            "growth preserves shared identity and zeroes data removed by truncate")
        expect(resizeByte(parent, privateBase) == 80 && resizeByte(child, privateBase) == 75
            && resizeByte(parent, privateBase + 12288) == 0,
            "growth retains unaffected private changes and refills only revoked pages")
        expect(!VirtualMemory.validate(root: child, address: privateBase + 16384, length: 1),
            "growth does not grant access to a PROT_NONE reservation")
        expect(VirtualMemory.protectStatus(root: child, address: privateBase + 16384,
            length: 4096, protection: 3) == 0 && resizeByte(child, privateBase + 16384) == 0,
            "explicit mprotect exposes the regrown zero page with original private semantics")
        expect(resizeByte(parent, base + 8192) == 78 && resizeByte(child, base + 8192) == 78,
            "neighbor remains unmodified after target growth")
        expect(!VirtualMemory.validate(root: parent, address: base + 8192, length: 1, write: true)
            && !VirtualMemory.validate(root: child, address: base + 8192, length: 1, write: true),
            "target growth cannot upgrade neighboring readonly mappings")

        if !memoryFile { expect(unlink(context, pathname) == 0, "unlink leaves real target mapping owners alive") }
        expect(POSIXVFS.ftruncate(context, fd: fd, length: 0) == 0
            && VirtualMemory.fileFault(root: parent, address: base)
            && VirtualMemory.fileFault(root: child, address: privateBase)
            && VirtualMemory.fileFault(root: independent, address: independentBase),
            "zero-length truncation invalidates all retained target aliases")
        expect(resizeByte(parent, base + 8192) == 78 && resizeByte(child, base + 8192) == 78,
            "zero-length target cannot revoke neighboring inode")
        expect(POSIXVFS.ftruncate(context, fd: fd, length: 4096) == 0
            && resizeByte(parent, privateBase) == 0 && resizeByte(child, privateBase) == 0,
            "zero-length then growth removes discarded private data in every root")
        expect(POSIXVFS.close(context, fd: fd) == 0
            && unlink(context, "/tmp/resize-neighbor") == 0 && POSIXVFS.close(context, fd: other) == 0,
            "mapping lifetime survives every visible file descriptor and directory entry")
        VirtualMemory.destroy(root: parent)
        expect(resizeByte(child, base) == 0 && resizeByte(child, base + 8192) == 78,
            "remaining fork retains target and neighbor after original root destruction")
        VirtualMemory.destroy(root: independent)
        VirtualMemory.destroy(root: child)
        POSIXVFS.destroyContext(context)
        expect(VirtualMemory.usedPages() == beforePages && Heap.currentBytes == beforeHeap,
            "resize fixture returns exact page/cache/inode/mount/context ownership")
    }
    print("PASS resize interval semantics: \(checks - startChecks) assertions; ordinary+memfd, private+shared+fork, EOF, PROT_NONE, split neighbor, exact resources")
}

