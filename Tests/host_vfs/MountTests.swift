func runMountChecks() {
    let baseline = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    func mount(_ context: Context, _ source: String?, _ target: String, flags: UInt64 = 0x1000, type: String? = nil) -> Int64 {
        path(target) { t, tl in
            let invoke: (UnsafePointer<UInt8>?, Int, UnsafePointer<UInt8>?, Int) -> Int64 = { s, sl, f, fl in
                Mounts.mount(context, source: s, sourceLength: sl, target: t, targetLength: tl,
                    filesystem: f, filesystemLength: fl, flags: flags, data: nil, dataLength: 0)
            }
            if let source { return path(source) { s, sl in
                if let type { return path(type) { invoke(s, sl, $0, $1) } }
                return invoke(s, sl, nil, 0)
            } }
            if let type { return path(type) { invoke(nil, 0, $0, $1) } }
            return invoke(nil, 0, nil, 0)
        }
    }
    func unmount(_ context: Context, _ target: String, flags: UInt32 = 0) -> Int64 {
        path(target) { Mounts.unmount(context, target: $0, length: $1, flags: flags) }
    }
    func contents(_ context: Context, _ target: String) -> String {
        let fd = Int32(vopen(context, target))
        expect(fd >= 0, "open mount fixture \(target)")
        if fd < 0 { return "" }
        let text = read(context, fd, 1024).1
        expect(POSIXVFS.close(context, fd: fd) == 0, "close mount fixture")
        return text
    }
    func create(_ context: Context, _ target: String, _ value: String) {
        let fd = Int32(vopen(context, target, 0xc2))
        expect(fd >= 0 && write(context, fd, value) == value.utf8.count, "write mount fixture")
        expect(POSIXVFS.close(context, fd: fd) == 0, "close created mount fixture")
    }
    for directory in ["/tmp/mount-source", "/tmp/mount-source/sub", "/tmp/mount-target", "/tmp/mount-other", "/tmp/mount-nested"] {
        expect(mkdir(c, directory) == 0, "mount fixture directory")
    }
    create(c, "/tmp/mount-source/file", "source")
    create(c, "/tmp/mount-target/file", "covered")
    create(c, "/tmp/mount-nested/nested", "nested")
    expect(mount(c, "/tmp/mount-source", "/tmp/mount-target", flags: 0x500f) == 0,
           "runc initial recursive bind accepts ordinary attribute bits")
    expect(contents(c, "/tmp/mount-target/file") == "source", "bind resolves source inode")
    expect(chdir(c, "/tmp/mount-target/sub") == 0 && cwd(c) == "/tmp/mount-target/sub", "cwd uses visible bind target path")
    expect(chdir(c, "..") == 0 && cwd(c) == "/tmp/mount-target", "inside bind parent")
    expect(chdir(c, "..") == 0 && cwd(c) == "/tmp", "bind root dotdot uses target parent")
    expect(unlink(c, "/tmp/mount-target", directory: true) == -16, "mounted target cannot be removed")
    expect(rename(c, "/tmp/mount-target", "/tmp/mount-new") == -16, "mounted target cannot be renamed")
    expect(link(c, "/tmp/mount-target/file", "/tmp/cross-mount-link") == -18, "hardlink cannot cross mount views")
    let writer = Int32(vopen(c, "/tmp/mount-target/file", 2))
    expect(writer >= 0 && unmount(c, "/tmp/mount-target") == -16, "open OFD pins mount")
    expect(POSIXVFS.fstatFS(c, fd: writer, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 80, as: UInt64.self) == 0
           && write(c, writer, "source", offset: 0) == 6,
           "initial bind inherits writable source flags despite requested readonly attributes")
    expect(mount(c, nil, "/tmp/mount-target", flags: 0x502f) == 0, "bind-remount accepts retained REC and applies readonly and security attributes")
    expect(POSIXVFS.fstatFS(c, fd: writer, buffer: statBuffer) == 0
           && statBuffer.load(fromByteOffset: 80, as: UInt64.self) == 15
           && path("/tmp/mount-source") { POSIXVFS.statFS(c, path: $0, length: $1, buffer: statBuffer) } == 0
           && statBuffer.load(fromByteOffset: 80, as: UInt64.self) == 0,
           "bind remount changes only alias flags and preserves original mount attributes")
    expect(vopen(c, "/tmp/mount-target/file", 1) == -30 && write(c, writer, "x") == -30, "readonly remount enforced for old and new FDs")
    expect(mkdir(c, "/tmp/mount-target/new") == -30, "readonly bind rejects namespace writes")
    let originalWriter = Int32(vopen(c, "/tmp/mount-source/file", 2))
    expect(originalWriter >= 0 && write(c, originalWriter, "Source", offset: 0) == 6
           && contents(c, "/tmp/mount-target/file") == "Source"
           && write(c, originalWriter, "source", offset: 0) == 6 && POSIXVFS.close(c, fd: originalWriter) == 0,
           "original mount stays writable while readonly bind shares actual inode data")
    expect(contents(c, "/tmp/mount-source/file") == "source", "source view unchanged by readonly bind")
    expect(POSIXVFS.close(c, fd: writer) == 0 && unmount(c, "/tmp/mount-target") == 0, "last close permits unmount")
    expect(contents(c, "/tmp/mount-target/file") == "covered", "unmount reveals covered inode")

    expect(mount(c, "/tmp/mount-nested", "/tmp/mount-source/sub") == 0, "nested source bind")
    expect(mount(c, "/tmp/mount-source", "/tmp/mount-target", flags: 0x5000) == 0, "recursive bind clones child mounts")
    expect(contents(c, "/tmp/mount-target/sub/nested") == "nested", "recursive child source visible")
    expect(unmount(c, "/tmp/mount-target") == -16, "child mount keeps parent busy")
    expect(unmount(c, "/tmp/mount-target/sub") == 0 && unmount(c, "/tmp/mount-target") == 0, "recursive bind mounts remove independently")
    expect(contents(c, "/tmp/mount-source/sub/nested") == "nested", "original nested source mount remains")
    expect(unmount(c, "/tmp/mount-source/sub") == 0, "original child unmount")

    expect(mount(c, "/tmp/mount-source", "/tmp/mount-target") == 0, "namespace fixture bind")
    let clone = POSIXVFS.cloneContext(c)!
    let oldNamespace = Mounts.namespaceIdentifier(clone)
    expect(Mounts.canUnshare(clone) == 0 && Mounts.unshare(clone) == 0, "private mount namespace copy")
    expect(Mounts.namespaceIdentifier(clone) != oldNamespace, "namespace identity changes")
    expect(unmount(clone, "/tmp/mount-target") == 0, "clone can unmount its own bind")
    expect(contents(clone, "/tmp/mount-target/file") == "covered" && contents(c, "/tmp/mount-target/file") == "source", "namespace mount changes are isolated")
    expect(mount(clone, nil, "/tmp/mount-other", flags: 0, type: "tmpfs") == 0, "real separate tmpfs tree")
    create(clone, "/tmp/mount-other/private", "private")
    expect(stat(c, "/tmp/mount-other/private") == -2, "tmpfs data absent in original namespace")
    expect(contents(clone, "/tmp/mount-other/private") == "private", "tmpfs content in owning namespace")
    let fsNode = path("/tmp/mount-other") { POSIXVFS.resolve(clone, dirfd: -100, path: $0, length: $1).node }
    expect(Mounts.filesystemMagic(node: fsNode) == 0x01021994, "tmpfs has actual filesystem identity")
    expect(chdir(clone, "/tmp/mount-other") == 0 && unmount(clone, "/tmp/mount-other") == -16, "cwd pins mounted tree")
    expect(chdir(clone, "..") == 0 && cwd(clone) == "/tmp", "tmpfs root dotdot crosses mount correctly")
    let detached = Int32(vopen(clone, "/tmp/mount-other/private", 2))
    expect(unmount(clone, "/tmp/mount-other", flags: 2) == 0, "lazy detach hides live tree")
    expect(stat(clone, "/tmp/mount-other/private") == -2 && read(clone, detached, 32, offset: 0).1 == "private", "detached OFD retains its actual backing tree")
    expect(write(clone, detached, "P", offset: 0) == 1 && POSIXVFS.close(clone, fd: detached) == 0, "detached tree reclaimed at final close")
    expect(mount(clone, nil, "/tmp/mount-other", flags: 0, type: "tmpfs") == 0, "second private tmpfs tree")
    create(clone, "/tmp/mount-other/old-fd", "retained")
    let inherited = Int32(vopen(clone, "/tmp/mount-other/old-fd", 0))
    let other = POSIXVFS.cloneContext(clone)!
    expect(Mounts.unshare(other) == 0 && unmount(other, "/tmp/mount-other") == 0, "old OFD does not pin cloned mount identity")
    POSIXVFS.destroyContext(clone)
    expect(read(other, inherited, 64).1 == "retained", "OFD retains old namespace after its last context exits")
    expect(POSIXVFS.close(other, fd: inherited) == 0, "last inherited OFD releases old mount namespace")
    POSIXVFS.destroyContext(other)
    expect(unmount(c, "/tmp/mount-target") == 0, "original namespace bind cleanup")

    let jail = POSIXVFS.cloneContext(c)!
    expect(path("/tmp/mount-source") { Mounts.changeRoot(jail, path: $0, length: $1) } == 0, "actual chroot changes path root")
    expect(chdir(jail, "/") == 0 && cwd(jail) == "/", "chroot root cwd")
    expect(contents(jail, "/file") == "source" && stat(jail, "/tmp/mount-target/file") == -2, "absolute lookup contained by chroot")
    expect(chdir(jail, "../../..") == 0 && cwd(jail) == "/", "dotdot cannot cross chroot boundary")
    let dir = Int32(vopen(jail, "/", 0x4000))
    expect(POSIXVFS.getdents64(jail, fd: dir, buffer: buffer, count: 16384) > 0, "chroot directory enumeration")
    expect(POSIXVFS.close(jail, fd: dir) == 0, "close chroot directory")
    POSIXVFS.destroyContext(jail)

    expect(mount(c, "/tmp/mount-source", "/tmp/mount-target") == 0, "propagation fixture bind")
    expect(mount(c, nil, "/tmp/mount-target", flags: 0x104000) == -95, "unsupported shared propagation fails honestly")
    expect(mount(c, nil, "/tmp/mount-target", flags: 0x44000) == 0, "private mount policy accepted")
    expect(mount(c, nil, "/tmp/mount-target", flags: 0x84000) == 0,
        "slave conversion of private mount has no peer or master and stays private")
    expect(mount(c, nil, "/tmp/mount-target", flags: 0xc0000) == -22,
        "multiple propagation types are invalid")
    let oldTID = hostCurrentTID, oldCredentials = hostCredentials
    hostCurrentTID = 909; hostCredentials.effective = 0
    expect(unmount(c, "/tmp/mount-target") == -1 && Mounts.canUnshare(c) == -1, "mount administration requires actual capability")
    expect(path("/tmp/mount-source") { Mounts.changeRoot(c, path: $0, length: $1) } == -1, "chroot requires actual capability")
    hostCurrentTID = oldTID; hostCredentials = oldCredentials
    expect(unmount(c, "/tmp/mount-target") == 0, "propagation fixture cleanup")
    expect(chdir(c, "/") == 0, "restore cwd before fixture cleanup")
    for file in ["/tmp/mount-source/file", "/tmp/mount-target/file", "/tmp/mount-nested/nested"] { expect(unlink(c, file) == 0, "remove mount fixture file") }
    for directory in ["/tmp/mount-source/sub", "/tmp/mount-source", "/tmp/mount-target", "/tmp/mount-other", "/tmp/mount-nested"] { expect(unlink(c, directory, directory: true) == 0, "remove mount fixture directory") }
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == baseline, "mount/tmpfs/namespace/OFD lifecycle reclaims exact heap baseline")
    runMappedMountLifetimeChecks()
    runPivotRootChecks()
    runTmpfsOptionsChecks()
    runDevPTSMountChecks()
}

func runTmpfsOptionsChecks() {
    let heap = Heap.currentBytes
    let c = POSIXVFS.createContext()!
    expect(mkdir(c, "/tmp/tmpfs-options") == 0 && mkdir(c, "/tmp/tmpfs-alias") == 0, "tmpfs options fixture directories")
    func mount(_ options: String, flags: UInt64 = 0) -> Int64 {
        let type: StaticString = "tmpfs"
        return path("/tmp/tmpfs-options") { target, length in
            let invoke: (UnsafePointer<UInt8>?, Int) -> Int64 = { data, size in
                Mounts.mount(c, source: nil, sourceLength: 0, target: target, targetLength: length,
                    filesystem: type.utf8Start, filesystemLength: type.utf8CodeUnitCount,
                    flags: flags, data: data, dataLength: size)
            }
            if options.isEmpty { return invoke(nil, 0) }
            return path(options) { invoke($0, $1) }
        }
    }
    for invalid in ["mode=0999", "uid=4294967295", "size=18446744073709551615", "size=1k,", "unknown=1"] {
        expect(mount(invalid) == -22, "unsupported or malformed tmpfs option fails transactionally")
    }
    expect(mount("mode=0750,uid=123,gid=456,size=8k,nr_inodes=3") == 0, "tmpfs applies real ownership mode and quotas")
    expect(stat(c, "/tmp/tmpfs-options") == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o7777 == 0o750
        && statBuffer.load(fromByteOffset: 24, as: UInt32.self) == 123
        && statBuffer.load(fromByteOffset: 28, as: UInt32.self) == 456, "tmpfs root inode reflects requested mode uid gid")
    let first = Int32(vopen(c, "/tmp/tmpfs-options/first", 0xc2))
    let second = Int32(vopen(c, "/tmp/tmpfs-options/second", 0xc2))
    expect(first >= 0 && second >= 0 && vopen(c, "/tmp/tmpfs-options/third", 0xc2) == -28,
        "tmpfs inode quota includes its root and live created inodes")
    expect(POSIXVFS.ftruncate(c, fd: first, length: 4097) == 0 && write(c, second, "x") == -28,
        "tmpfs size quota charges every materialized data page")
    let node = path("/tmp/tmpfs-options") { POSIXVFS.resolve(c, dirfd: -100, path: $0, length: $1).node }
    let usage = Mounts.tmpfsStatistics(node: node, defaultBlocks: 100, availableBlocks: 100, availableInodes: 100)!
    expect(usage.0 == 2 && usage.1 == 0 && usage.2 == 3 && usage.3 == 0,
        "tmpfs statistics describe actual finite blocks and inodes")
    expect(POSIXVFS.ftruncate(c, fd: first, length: 4096) == 0 && write(c, second, "x") == 1,
        "truncate releases tmpfs data page quota")
    expect(unlink(c, "/tmp/tmpfs-options/first") == 0 && vopen(c, "/tmp/tmpfs-options/third", 0xc2) == -28
        && write(c, second, "x", offset: 4096) == -28, "unlinked open file retains inode and block charges")
    expect(POSIXVFS.close(c, fd: first) == 0, "last close releases unlinked quota owner")
    let third = Int32(vopen(c, "/tmp/tmpfs-options/third", 0xc2))
    expect(third >= 0 && write(c, third, "x") == 1, "last close makes inode and block quota reusable")
    expect(path("/tmp/tmpfs-options") { source, sourceLength in
        path("/tmp/tmpfs-alias") { target, targetLength in
            Mounts.mount(c, source: source, sourceLength: sourceLength, target: target, targetLength: targetLength,
                filesystem: nil, filesystemLength: 0, flags: 0x1000, data: nil, dataLength: 0)
        }
    } == 0, "bind tmpfs aliases share actual superblock")
    let alias = Int32(vopen(c, "/tmp/tmpfs-alias/second", 2))
    expect(mount("", flags: 33) == 0 && write(c, alias, "r") == -30 && write(c, second, "r") == -30,
        "filesystem readonly remount affects every alias and existing FD")
    expect(path("/tmp/tmpfs-alias") { Mounts.mount(c, source: nil, sourceLength: 0, target: $0, targetLength: $1,
        filesystem: nil, filesystemLength: 0, flags: 0x1020, data: nil, dataLength: 0) } == 0
        && write(c, alias, "r") == -30, "bind remount cannot override a readonly superblock")
    expect(mount("", flags: 32) == 0 && write(c, alias, "w", offset: 0) == 1,
        "filesystem writable remount restores allowed writes")
    for fd in [second, third, alias] { expect(POSIXVFS.close(c, fd: fd) == 0, "tmpfs quota descriptor cleanup") }
    expect(path("/tmp/tmpfs-options") { Mounts.unmount(c, target: $0, length: $1, flags: 0) } == 0
        && stat(c, "/tmp/tmpfs-alias/second") == 0, "bind alias keeps filesystem after original mount unmounts")
    expect(path("/tmp/tmpfs-alias") { Mounts.unmount(c, target: $0, length: $1, flags: 0) } == 0,
        "last bind alias releases tmpfs inodes and data")
    expect(mount("nr_blocks=1,nr_inodes=1,mode=0000") == 0 && vopen(c, "/tmp/tmpfs-options/file", 0xc2) == -28,
        "runc masking tmpfs inode quota includes its only root inode")
    expect(path("/tmp/tmpfs-options") { Mounts.unmount(c, target: $0, length: $1, flags: 0) } == 0,
        "runc masking tmpfs cleanup")
    expect(unlink(c, "/tmp/tmpfs-options", directory: true) == 0 && unlink(c, "/tmp/tmpfs-alias", directory: true) == 0,
        "tmpfs option covered directories cleanup")
    POSIXVFS.destroyContext(c)
    expect(Heap.currentBytes == heap, "tmpfs options aliases quotas and failed mounts reclaim exact heap")
}

func runPivotRootChecks() {
    let heap = Heap.currentBytes
    let outside = POSIXVFS.createContext()!
    for directory in ["/tmp/pivot-root", "/tmp/pivot-root/old", "/tmp/pivot-root/child"] {
        expect(mkdir(outside, directory) == 0, "pivot fixture directory")
    }
    for file in ["/tmp/pivot-root/new-file", "/tmp/pivot-host-file"] {
        let fd = Int32(vopen(outside, file, 0xc2))
        expect(fd >= 0 && POSIXVFS.close(outside, fd: fd) == 0, "pivot fixture file")
    }
    func bindRoot(_ context: Context) -> Int64 {
        path("/tmp/pivot-root") {
            Mounts.mount(context, source: $0, sourceLength: $1, target: $0, targetLength: $1,
                filesystem: nil, filesystemLength: 0, flags: 0x5000, data: nil, dataLength: 0)
        }
    }
    func pivot(_ context: Context, _ new: String, _ old: String) -> Int64 {
        path(new) { n, nl in path(old) { o, ol in Mounts.pivotRoot(context,
            newRoot: n, newLength: nl, putOld: o, oldLength: ol) } }
    }
    let c = POSIXVFS.cloneContext(outside)!
    expect(Mounts.unshare(c) == 0, "pivot owns independent namespace")
    expect(pivot(c, "/tmp/pivot-root", "/tmp/pivot-root/old") == -16,
        "pivot rejects a new root on the current root mount")
    expect(bindRoot(c) == 0, "pivot bind establishes new root mount")
    let sibling = POSIXVFS.cloneContext(c)!
    let inside = POSIXVFS.cloneContext(c)!
    expect(chdir(inside, "/tmp/pivot-root/child") == 0, "pivot preserves an existing cwd inside new root")
    let oldFD = Int32(vopen(c, "/", 0x4000))
    expect(oldFD >= 0 && pivot(c, "/tmp/pivot-root", "/tmp/pivot-root/old") == 0,
        "pivot reparents real old and new mounts")
    expect(cwd(c) == "/" && cwd(sibling) == "/" && cwd(inside) == "/child",
        "pivot rebases all exact old-root contexts and preserves non-root cwd")
    expect(stat(c, "/new-file") == 0 && stat(sibling, "/new-file") == 0
        && stat(c, "/tmp/pivot-host-file") == -2 && stat(c, "/old/tmp/pivot-host-file") == 0,
        "new root contains only its tree and old root is reachable at put_old")
    expect(cwd(outside) == "/" && stat(outside, "/tmp/pivot-host-file") == 0 && stat(outside, "/new-file") == -2,
        "pivot does not change another namespace")
    expect(POSIXVFS.fchdir(c, fd: oldFD) == 0 && cwd(c) == "/old" && chdir(c, "/") == 0,
        "pre-pivot directory descriptor keeps stable mount identity")
    expect(path("/old") { Mounts.unmount(c, target: $0, length: $1, flags: 2) } == 0
        && stat(c, "/old/tmp/pivot-host-file") == -2, "lazy-detach old root after pivot")
    expect(POSIXVFS.close(c, fd: oldFD) == 0, "close detached pre-pivot directory")
    let copied = POSIXVFS.cloneContext(c)!
    expect(Mounts.unshare(copied) == 0 && stat(copied, "/new-file") == 0,
        "namespace copy follows nonzero root mount after pivot")
    let count = Mounts.renderProc(copied, mountInfo: true, buffer: buffer, count: 16384)
    expect(count > 0, "pivot mountinfo renders actual root tree")
    let info = String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(count)), as: UTF8.self)
    expect(info.contains(" /tmp/pivot-root / rw - ramfs ") && !info.contains(" /old "),
        "pivot mountinfo shows backing root and excludes detached old tree")
    POSIXVFS.destroyContext(copied); POSIXVFS.destroyContext(inside)
    POSIXVFS.destroyContext(sibling); POSIXVFS.destroyContext(c)

    let stacked = POSIXVFS.cloneContext(outside)!
    expect(Mounts.unshare(stacked) == 0 && bindRoot(stacked) == 0, "runc stacked pivot fixture")
    let retainedOld = Int32(vopen(stacked, "/", 0x4000))
    expect(chdir(stacked, "/tmp/pivot-root") == 0 && pivot(stacked, ".", ".") == 0,
        "runc pivot_root dot dot stacks old root on new root")
    expect(POSIXVFS.fchdir(stacked, fd: retainedOld) == 0, "runc selects old root through retained descriptor")
    expect(path(".") { Mounts.mount(stacked, source: nil, sourceLength: 0, target: $0, targetLength: $1,
        filesystem: nil, filesystemLength: 0, flags: 0x84000, data: nil, dataLength: 0) } == 0,
        "runc makes private old root recursively slave without fabricating master")
    expect(path(".") { Mounts.unmount(stacked, target: $0, length: $1, flags: 2) } == 0
        && chdir(stacked, "/") == 0 && stat(stacked, "/new-file") == 0,
        "runc detaches stacked old root and enters isolated new root")
    expect(POSIXVFS.close(stacked, fd: retainedOld) == 0, "runc old-root descriptor cleanup")
    POSIXVFS.destroyContext(stacked)
    for file in ["/tmp/pivot-root/new-file", "/tmp/pivot-host-file"] { expect(unlink(outside, file) == 0, "pivot fixture file cleanup") }
    for directory in ["/tmp/pivot-root/old", "/tmp/pivot-root/child", "/tmp/pivot-root"] {
        expect(unlink(outside, directory, directory: true) == 0, "pivot fixture directory cleanup")
    }
    POSIXVFS.destroyContext(outside)
    expect(Heap.currentBytes == heap, "pivot namespace contexts and retained paths reclaim exact heap")
}

func runMappedMountLifetimeChecks() {
    let heap = Heap.currentBytes, pages = VirtualMemory.usedPages()
    let c = POSIXVFS.createContext()!
    let root = VirtualMemory.create()!
    let address = VirtualMemory.userBase + 0x900000
    func mount(_ context: Context) -> Int64 {
        let type: StaticString = "tmpfs"
        return path("/tmp/mapped-mount") {
            Mounts.mount(context, source: nil, sourceLength: 0, target: $0, targetLength: $1,
                filesystem: type.utf8Start, filesystemLength: type.utf8CodeUnitCount,
                flags: 0, data: nil, dataLength: 0)
        }
    }
    func unmount(_ context: Context, _ flags: UInt32 = 0) -> Int64 {
        path("/tmp/mapped-mount") { Mounts.unmount(context, target: $0, length: $1, flags: flags) }
    }
    expect(Mounts.unshare(c) == 0 && mkdir(c, "/tmp/mapped-mount") == 0,
        "mapped tmpfs owns independent mount namespace")
    expect(mount(c) == 0, "mapped tmpfs separate filesystem")
    let fd = Int32(vopen(c, "/tmp/mapped-mount/image", 0xc2))
    expect(fd >= 0 && POSIXVFS.ftruncate(c, fd: fd, length: 12288) == 0
        && write(c, fd, "last", offset: 8192) == 4, "mapped tmpfs three-page fixture")
    expect(POSIXVFS.mapMemoryFile(c, fd: fd, root: root, address: address, length: 12288,
        protection: 3, offset: 0, shared: true) == 0 && POSIXVFS.close(c, fd: fd) == 0,
        "mapping retains file after closing its only descriptor")
    expect(unmount(c) == -16, "file mapping pins mount without an open descriptor")
    let child = VirtualMemory.clone(root: root)!
    expect(VirtualMemory.unmap(root: root, address: address + 4096, length: 4096),
        "partial unmap splits mount-owned mapping interval")
    expect(VirtualMemory.translate(root: root, address: address + 4096) == nil
        && VirtualMemory.translate(root: child, address: address + 4096) != nil,
        "fork mapping survives parent's middle-page unmap")
    VirtualMemory.destroy(root: child)
    expect(unmount(c) == -16, "surviving split mappings retain mount after fork teardown")
    expect(VirtualMemory.unmap(root: root, address: address, length: 4096) && unmount(c) == -16,
        "final split interval retains mount independently")
    expect(unmount(c, 2) == 0 && stat(c, "/tmp/mapped-mount/image") == -2,
        "lazy detach hides mounted file while mapping remains alive")
    let physical = VirtualMemory.translate(root: root, address: address + 8192, write: true)!
    expect(UnsafePointer<UInt8>(bitPattern: UInt(physical))!.pointee == 108,
        "detached mapping retains original filesystem bytes")
    UnsafeMutablePointer<UInt8>(bitPattern: UInt(physical))!.pointee = 76
    POSIXVFS.destroyContext(c)

    let replacement = POSIXVFS.createContext()!
    expect(mount(replacement) == 0, "new mount reuses covered directory without reusing live filesystem")
    let replacementFD = Int32(vopen(replacement, "/tmp/mapped-mount/image", 0xc2))
    expect(replacementFD >= 0 && write(replacement, replacementFD, "new") == 3
        && POSIXVFS.close(replacement, fd: replacementFD) == 0, "replacement mount has independent inode contents")
    expect(UnsafePointer<UInt8>(bitPattern: UInt(physical))!.pointee == 76,
        "old mapping and namespace survive last context and unrelated replacement mount")
    expect(unmount(replacement) == 0, "unrelated replacement mount cleans up independently")
    VirtualMemory.destroy(root: root)
    expect(unlink(replacement, "/tmp/mapped-mount", directory: true) == 0, "mapped mount fixture directory cleanup")
    POSIXVFS.destroyContext(replacement)
    expect(Heap.currentBytes == heap && VirtualMemory.usedPages() == pages,
        "fork split unmap lazy detach and namespace teardown reclaim exact heap and pages")
}

func runPseudoMountChecks() {
    let baseline = Heap.currentBytes
    let original = POSIXVFS.createContext()!
    let copy = POSIXVFS.cloneContext(original)!
    expect(Mounts.unshare(copy) == 0, "copy pseudo mount namespace")
    expect(path("/proc") { Mounts.unmount(copy, target: $0, length: $1, flags: 0) } == 0, "unmount copied proc tree")
    expect(stat(copy, "/proc/cpuinfo") == -2 && stat(original, "/proc/cpuinfo") == 0,
           "unmount reveals distinct empty covered directory and preserves other namespace")
    let rendered = Mounts.renderProc(copy, mountInfo: true, buffer: buffer, count: 16384)
    expect(rendered > 0, "render copied namespace actual mountinfo")
    let mounts = String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(rendered)), as: UTF8.self)
    expect(!mounts.contains(" - proc proc ") && mounts.contains(" - sysfs sysfs "), "mountinfo reflects actual detached proc mount")
    expect(mkdir(copy, "/tmp/new-proc") == 0, "dynamic proc mountpoint")
    let proc: StaticString = "proc"
    expect(path("/tmp/new-proc") {
        Mounts.mount(copy, source: proc.utf8Start, sourceLength: proc.utf8CodeUnitCount,
            target: $0, targetLength: $1, filesystem: proc.utf8Start, filesystemLength: proc.utf8CodeUnitCount,
            flags: 14, data: nil, dataLength: 0)
    } == 0, "mount newly populated proc superblock")
    expect(stat(copy, "/tmp/new-proc/cpuinfo") == 0 && stat(original, "/tmp/new-proc/cpuinfo") == -2,
           "new proc content confined to owning mount namespace")
    let cpu = Int32(vopen(copy, "/tmp/new-proc/cpuinfo"))
    expect(cpu >= 0 && read(copy, cpu, 4096).1.contains("CPU implementer"), "new proc mount reads actual processor metadata")
    expect(path("/tmp/new-proc") { Mounts.unmount(copy, target: $0, length: $1, flags: 0) } == -16,
           "proc snapshot OFD pins its mount")
    expect(POSIXVFS.close(copy, fd: cpu) == 0, "close dynamic proc snapshot")
    expect(path("/tmp/new-proc") { Mounts.unmount(copy, target: $0, length: $1, flags: 0) } == 0,
           "new proc superblock reclaimed at unmount")
    expect(stat(copy, "/tmp/new-proc/cpuinfo") == -2 && unlink(copy, "/tmp/new-proc", directory: true) == 0,
           "dynamic proc covered directory remains empty")
    expect(mkdir(copy, "/tmp/new-sys") == 0, "dynamic sysfs mountpoint")
    let sysfs: StaticString = "sysfs"
    expect(path("/tmp/new-sys") { Mounts.mount(copy, source: nil, sourceLength: 0, target: $0, targetLength: $1,
        filesystem: sysfs.utf8Start, filesystemLength: sysfs.utf8CodeUnitCount,
        flags: 15, data: nil, dataLength: 0) } == 0, "new sysfs mount references actual device metadata")
    let online = Int32(vopen(copy, "/tmp/new-sys/devices/system/cpu/online"))
    expect(online >= 0 && read(copy, online, 64).1 == "0\n" && POSIXVFS.close(copy, fd: online) == 0,
        "new sysfs view reads actual CPU inventory")
    expect(stat(original, "/tmp/new-sys/devices") == -2 && mkdir(copy, "/tmp/new-sys/extra") == -30,
        "new sysfs is namespace isolated and readonly")
    expect(path("/tmp/new-sys") { Mounts.unmount(copy, target: $0, length: $1, flags: 0) } == 0
        && unlink(copy, "/tmp/new-sys", directory: true) == 0, "dynamic sysfs mount cleanup")
    POSIXVFS.destroyContext(copy); POSIXVFS.destroyContext(original)
    expect(Heap.currentBytes == baseline, "dynamic proc and mount namespace reclaim exact heap baseline")
}
