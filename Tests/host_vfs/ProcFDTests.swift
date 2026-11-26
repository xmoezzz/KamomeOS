func procFDTests(_ context: Context) {
    let baseline = Heap.currentBytes
    func linkText(_ value: String, dir: Int32 = -100, count: Int = 8192) -> (Int64, String) {
        path(value) {
            let result = POSIXVFS.readlinkAt(context, dirfd: dir, path: $0, length: $1, buffer: buffer, count: count)
            return (result, result > 0 ? String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(result)), as: UTF8.self) : "")
        }
    }
    func entries(_ fd: Int32, chunk: Int = 8192) -> [(String, UInt8)] {
        var found: [(String, UInt8)] = []
        for _ in 0..<(POSIXVFS.maximumDescriptors + 4) {
            let bytes = POSIXVFS.getdents64(context, fd: fd, buffer: buffer, count: chunk)
            expect(bytes >= 0, "proc fd readdir succeeds")
            if bytes <= 0 { break }
            var offset = 0
            while offset < bytes {
                let record = buffer.advanced(by: offset)
                let length = Int(record.loadUnaligned(fromByteOffset: 16, as: UInt16.self))
                expect(length >= 24 && length <= Int(bytes) - offset, "fd dirent bounded record")
                var end = 19
                while end < length && record.load(fromByteOffset: end, as: UInt8.self) != 0 { end += 1 }
                let name = String(decoding: UnsafeBufferPointer(start: record.advanced(by: 19).assumingMemoryBound(to: UInt8.self), count: end - 19), as: UTF8.self)
                found.append((name, record.load(fromByteOffset: 18, as: UInt8.self)))
                offset += length
            }
        }
        return found
    }
    let regular = Int32(vopen(context, "/tmp/proc-fd-data", 0xc2))
    expect(regular >= 0 && write(context, regular, "abcdef") == 6, "fd-view real file fixture")
    expect(POSIXVFS.seek(context, fd: regular, offset: 2, whence: 0) == 2, "set original descriptor offset")
    let directory = Int32(vopen(context, "/proc/self/fd", 0x84000))
    expect(directory >= 0, "open live captured fd directory")
    let listing = entries(directory, chunk: 24)
    expect(listing.map { $0.0 }.sorted() == [".", "..", "0", "1", "2", String(regular), String(directory)].sorted(), "enumeration lists exactly actual open slots")
    expect(listing.filter { $0.0 != "." && $0.0 != ".." }.allSatisfy { $0.1 == 10 }, "numeric fd entries are symlinks")
    expect(linkText("/proc/self/fd/\(regular)").1 == "/tmp/proc-fd-data", "fd readlink resolves actual inode path")
    expect(linkText("\(regular)", dir: directory, count: 4).1 == "/tmp", "relative readlink has Linux truncation")
    let reopened = Int32(vopen(context, String(regular), 0, 0, directory))
    expect(reopened >= 0 && read(context, reopened, 2).1 == "ab", "proc reopen starts independent offset")
    expect(POSIXVFS.seek(context, fd: regular, offset: 0, whence: 1) == 2, "proc reopen does not share original OFD")
    let duplicate = Int32(POSIXVFS.dup(context, oldFD: reopened))
    expect(read(context, duplicate, 2).1 == "cd" && POSIXVFS.seek(context, fd: reopened, offset: 0, whence: 1) == 4, "ordinary dup still shares reopened OFD")
    expect(vopen(context, "/proc/self/fd/\(regular)", 0x8000) == -40, "O_NOFOLLOW rejects proc magic link")
    let linkFD = Int32(vopen(context, "/proc/self/fd/\(regular)", 0x288000))
    expect(linkFD >= 0 && POSIXVFS.fstat(context, fd: linkFD, buffer: statBuffer) == 0, "O_PATH NOFOLLOW holds magic link inode")
    expect(statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o120000, "path-only magic descriptor has symlink mode")
    expect(linkText("", dir: linkFD).1 == "/tmp/proc-fd-data", "readlinkat empty path operates on held magic link")
    let objectFD = Int32(vopen(context, "/proc/self/fd/\(regular)", 0x280000))
    expect(objectFD >= 0 && POSIXVFS.fstat(context, fd: objectFD, buffer: statBuffer) == 0, "O_PATH follows magic link to target inode")
    expect(statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o100000, "followed path descriptor targets regular file")
    expect(read(context, objectFD, 1).0 == -9 && write(context, objectFD, "x") == -9, "O_PATH cannot perform data I/O")
    expect(POSIXVFS.seek(context, fd: objectFD, offset: 0, whence: 0) == -9 && POSIXVFS.fsync(context, fd: objectFD) == -9, "O_PATH cannot seek or sync")
    expect(POSIXVFS.fchmod(context, fd: objectFD, mode: 0o600) == -9 && POSIXVFS.ftruncate(context, fd: objectFD, length: 0) == -9, "O_PATH cannot mutate through ordinary fd syscalls")
    expect(POSIXVFS.poll(context, fd: objectFD, events: 5) == 0x20, "O_PATH poll reports invalid descriptor")
    expect(POSIXVFS.fcntl(context, fd: objectFD, command: 3, argument: 0) == 0x200000 && POSIXVFS.fcntl(context, fd: objectFD, command: 4, argument: 0x800) == -9, "O_PATH restricted fcntl status")
    expect(vopen(context, "/proc/self/fd/31") == -2 && vopen(context, "/proc/self/fd/01") == -2, "absent and noncanonical fd names fail")
    let fromPath = Int32(vopen(context, "/proc/thread-self/fd/\(objectFD)"))
    expect(fromPath >= 0 && read(context, fromPath, 6).1 == "abcdef", "thread-self opens path-held inode")

    // The archive helper retains this directory before unshare/chroot, then
    // resolves decimal target descriptors through it for its chmod fallback.
    expect(mkdir(context, "/tmp/proc-fd-root") == 0, "fd import root fixture")
    let isolated = POSIXVFS.cloneContext(context, shareDescriptors: true)!
    expect(Mounts.unshare(isolated) == 0, "fd import private mount namespace")
    expect(path("/tmp/proc-fd-root") { Mounts.changeRoot(isolated, path: $0, length: $1) } == 0, "fd import chroot")
    hostProcSnapshots[101]!.context = isolated
    expect(path(String(objectFD)) { POSIXVFS.chmodAt(isolated, dirfd: directory, path: $0, length: $1, mode: 0o640) } == 0, "saved pre-chroot proc fd directory resolves actual inode")
    expect(POSIXVFS.fstat(isolated, fd: regular, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o777 == 0o640, "archive chmod fallback changed real target")
    let afterRoot = Int32(vopen(isolated, String(objectFD), 0, 0, directory))
    expect(afterRoot >= 0 && read(isolated, afterRoot, 6).1 == "abcdef", "saved fd root escape intentionally follows pinned magic target")
    expect(POSIXVFS.close(isolated, fd: afterRoot) == 0, "close post-chroot reopen")
    hostProcSnapshots[101]!.context = context
    POSIXVFS.destroyContext(isolated)
    expect(unlink(context, "/tmp/proc-fd-root", directory: true) == 0, "remove fd import root")

    expect(unlink(context, "/tmp/proc-fd-data") == 0, "unlink held real target")
    let unlinked = Int32(vopen(context, String(objectFD), 0, 0, directory))
    expect(unlinked >= 0 && read(context, unlinked, 6).1 == "abcdef", "magic link reopens unlinked inode without pathname lookup")
    for fd in [unlinked, fromPath, objectFD, linkFD, duplicate, reopened, regular] { expect(POSIXVFS.close(context, fd: fd) == 0, "close fd-view fixture") }
    expect(POSIXVFS.seek(context, fd: directory, offset: 0, whence: 0) == 0, "rewind live descriptor directory")
    expect(entries(directory).map { $0.0 }.sorted() == [".", "..", "0", "1", "2", String(directory)].sorted(), "readdir observes descriptor closes")
    expect(POSIXVFS.close(context, fd: directory) == 0, "close captured proc fd directory")
    let memory = path("original-name") { Int32(POSIXVFS.memoryCreate(context, name: $0, length: $1, flags: 1)) }
    expect(memory >= 0 && linkText("/proc/self/fd/\(memory)").1 == "/memfd:original-name (deleted)", "memfd symlink preserves supplied name")
    expect(POSIXVFS.close(context, fd: memory) == 0, "close named memfd")
    expect(POSIXVFS.pipe2(context, flags: 0, output: pipeBuffer) == 0, "anonymous pipe fd fixture")
    expect(linkText("/proc/self/fd/\(pipeBuffer[0])").1.hasPrefix("pipe:["), "pipe readlink uses actual inode identifier")
    let pipePath = Int32(vopen(context, "/proc/self/fd/\(pipeBuffer[0])", 0x200000))
    expect(pipePath >= 0 && POSIXVFS.close(context, fd: pipeBuffer[0]) == 0, "O_PATH pipe metadata handle survives endpoint close")
    expect(write(context, pipeBuffer[1], "x") == -32, "O_PATH does not count as a pipe reader")
    expect(POSIXVFS.close(context, fd: pipeBuffer[1]) == 0 && POSIXVFS.close(context, fd: pipePath) == 0, "close pipe view handles")
    expect(Heap.currentBytes == baseline, "proc fd paths, mount pins and buffers are reclaimed")
}
