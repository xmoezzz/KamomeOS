#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

typealias Context = UnsafeMutablePointer<VFSContext>
let hostArchiveEnabled = CommandLine.arguments.contains("--desktop-memory")
var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ label: String, line: UInt = #line) {
    checks += 1
    if !condition() { print("FAIL \(line): \(label)"); exit(1) }
}
func path<T>(_ value: String, _ body: (UnsafePointer<UInt8>, Int) -> T) -> T {
    Array(value.utf8).withUnsafeBufferPointer { body($0.baseAddress!, $0.count) }
}
func vopen(_ c: Context, _ p: String, _ flags: UInt32 = 0, _ mode: UInt32 = 0o666, _ dir: Int32 = -100) -> Int64 {
    path(p) { POSIXVFS.openAt(c, dirfd: dir, path: $0, length: $1, flags: flags, mode: mode) }
}
func mkdir(_ c: Context, _ p: String, _ mode: UInt32 = 0o777) -> Int64 {
    path(p) { POSIXVFS.mkdirAt(c, dirfd: -100, path: $0, length: $1, mode: mode) }
}
func unlink(_ c: Context, _ p: String, directory: Bool = false) -> Int64 {
    path(p) { POSIXVFS.unlinkAt(c, dirfd: -100, path: $0, length: $1, flags: directory ? 0x200 : 0) }
}
func chdir(_ c: Context, _ p: String) -> Int64 {
    path(p) { POSIXVFS.chdir(c, path: $0, length: $1) }
}
func rename(_ c: Context, _ old: String, _ new: String, flags: UInt32 = 0) -> Int64 {
    path(old) { a, al in path(new) { b, bl in POSIXVFS.renameAt(c, oldDirfd: -100, oldPath: a, oldLength: al, newDirfd: -100, newPath: b, newLength: bl, flags: flags) } }
}
func link(_ c: Context, _ old: String, _ new: String) -> Int64 {
    path(old) { a, al in path(new) { b, bl in POSIXVFS.linkAt(c, oldDirfd: -100, oldPath: a, oldLength: al, newDirfd: -100, newPath: b, newLength: bl) } }
}
func write(_ c: Context, _ fd: Int32, _ value: String, offset: Int64? = nil) -> Int64 {
    Array(value.utf8).withUnsafeBytes {
        if let offset { return POSIXVFS.pwrite(c, fd: fd, buffer: $0.baseAddress!, count: $0.count, offset: offset) }
        return POSIXVFS.write(c, fd: fd, buffer: $0.baseAddress!, count: $0.count)
    }
}
let buffer = UnsafeMutableRawPointer.allocate(byteCount: 16384, alignment: 16)
let statBuffer = UnsafeMutableRawPointer.allocate(byteCount: 128, alignment: 16)
let pipeBuffer = UnsafeMutablePointer<Int32>.allocate(capacity: 2)
func read(_ c: Context, _ fd: Int32, _ count: Int, offset: Int64? = nil) -> (Int64, String) {
    let result: Int64
    if let offset { result = POSIXVFS.pread(c, fd: fd, buffer: buffer, count: count, offset: offset) }
    else { result = POSIXVFS.read(c, fd: fd, buffer: buffer, count: count) }
    return (result, result > 0 ? String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(result)), as: UTF8.self) : "")
}
func stat(_ c: Context, _ p: String) -> Int64 {
    path(p) { POSIXVFS.statAt(c, dirfd: -100, path: $0, length: $1, flags: 0, buffer: statBuffer) }
}
func cwd(_ c: Context) -> String {
    let count = POSIXVFS.getcwd(c, buffer: buffer, count: 16384)
    if count < 0 { return "errno \(count)" }
    return String(decoding: UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: Int(count)-1), as: UTF8.self)
}

expect(POSIXVFS.configureDescriptorCapacity(desktop: hostArchiveEnabled), "configure descriptor boot profile")
if hostArchiveEnabled { expect(POSIXVFS.configureNodeCapacity(8192), "configure desktop inode capacity") }
expect(POSIXVFS.initialize(), "initialize")
let baseline = Heap.currentBytes
let c = POSIXVFS.createContext()!
let contextBaseline = Heap.currentBytes
do {
    // These root names share a bucket under both supported VFS profiles.
    let first = "/index-probe-588"
    let second = "/index-probe-694"
    let a = vopen(c, first, 0xC2)
    let b = vopen(c, second, 0xC2)
    expect(a >= 0 && b >= 0, "create colliding VFS names")
    expect(write(c, Int32(a), "first") == 5 && write(c, Int32(b), "second") == 6, "write distinct payloads")
    expect(POSIXVFS.close(c, fd: Int32(a)) == 0 && POSIXVFS.close(c, fd: Int32(b)) == 0, "close collision fixtures")
    expect(unlink(c, first) == 0 && stat(c, first) == -2 && stat(c, second) == 0, "unlink keeps the other name indexed")
    expect(rename(c, second, first) == 0 && stat(c, second) == -2, "rename replaces the indexed name")
    let moved = vopen(c, first)
    expect(moved >= 0 && read(c, Int32(moved), 8).1 == "second", "resolve renamed payload after collision")
    expect(POSIXVFS.close(c, fd: Int32(moved)) == 0, "close moved payload")
    let reused = vopen(c, second, 0xC2)
    expect(reused >= 0 && stat(c, first) == 0, "reuse a name slot without losing the renamed entry")
    expect(POSIXVFS.close(c, fd: Int32(reused)) == 0 && unlink(c, first) == 0 && unlink(c, second) == 0,
           "remove both indexed names")
    expect(Heap.currentBytes == contextBaseline, "indexed name lifecycle reclaims resources")
}
expect(cwd(c) == "/", "initial cwd")
expect(POSIXVFS.fstat(c, fd: 0, buffer: statBuffer) == 0, "stdin fstat")
expect(statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o20000, "stdin character device")
expect(read(c, 0, 1).0 == -11, "tty EAGAIN")
expect(POSIXVFS.fsync(c, fd: 1) == -22, "tty fsync unsupported")
expect(mkdir(c, "/tmp/check") == 0 && chdir(c, "/tmp/check") == 0, "working directory")
expect(cwd(c) == "/tmp/check", "cwd absolute")
expect(POSIXVFS.getcwd(c, buffer: buffer, count: 2) == -34, "cwd ERANGE")
expect(mkdir(c, "sub") == 0, "mkdir sub")
let directory = Int32(vopen(c, "sub", 0x4000))
expect(directory >= 3, "open directory")
let fd = Int32(vopen(c, "../data", 0xC2, 0o600, directory))
expect(fd >= 3, "openat parent resolution")
expect(vopen(c, "./sub/../data", 0xC2) == -17, "O_EXCL")
expect(vopen(c, "sub/../data/", 0) == -20, "file trailing slash")
expect(vopen(c, "data/x", 0x42) == -20, "non-directory intermediate")
expect(vopen(c, "missing/x", 0x42) == -2, "missing intermediate")
// Use the target's literal Linux AArch64 bits even when this test runs on x86.
// musl opendir uses DIRECTORY | LARGEFILE | CLOEXEC; DIRECTORY is not O_DIRECT.
let muslDirectory = Int32(vopen(c, "sub", 0xA4000))
expect(muslDirectory >= 3, "AArch64 musl opendir flags")
expect(POSIXVFS.fcntl(c, fd: muslDirectory, command: 3, argument: 0) == 0x24000, "AArch64 directory and largefile status bits")
expect(POSIXVFS.fcntl(c, fd: muslDirectory, command: 1, argument: 0) == 1, "musl opendir CLOEXEC")
expect(POSIXVFS.fcntl(c, fd: muslDirectory, command: 4, argument: 0x24800) == 0, "F_SETFL accepts AArch64 directory bit")
expect(POSIXVFS.fcntl(c, fd: muslDirectory, command: 3, argument: 0) == 0x24800, "F_SETFL preserves directory and largefile")
expect(POSIXVFS.close(c, fd: muslDirectory) == 0, "close musl directory")
expect(vopen(c, "data", 0x4000) == -20, "AArch64 O_DIRECTORY rejects regular file")
let nofollow = Int32(vopen(c, "data", 0x28000))
expect(nofollow >= 3, "AArch64 O_NOFOLLOW and O_LARGEFILE regular open")
expect(POSIXVFS.close(c, fd: nofollow) == 0, "close nofollow file")
expect(vopen(c, "direct-created", 0x10042) == -95 && stat(c, "direct-created") == -2, "AArch64 O_DIRECT unsupported before namespace mutation")
expect(POSIXVFS.fcntl(c, fd: fd, command: 4, argument: 0x10000) == -95 && POSIXVFS.fcntl(c, fd: fd, command: 3, argument: 0) == 2, "F_SETFL O_DIRECT rejected without mutation")
expect(POSIXVFS.fcntl(c, fd: fd, command: 4, argument: 0x2000) == -95, "F_SETFL O_ASYNC unsupported")
expect(write(c, fd, "abcdef") == 6, "regular write")
expect(POSIXVFS.seek(c, fd: fd, offset: 0, whence: 0) == 0, "seek")
expect(read(c, fd, 2).1 == "ab", "read ab")
let dup = Int32(POSIXVFS.dup(c, oldFD: fd))
expect(dup >= 3 && read(c, dup, 2).1 == "cd", "dup shared offset")
expect(POSIXVFS.seek(c, fd: fd, offset: 0, whence: 1) == 4, "offset4")
expect(read(c, dup, 2, offset: 0).1 == "ab", "pread")
expect(write(c, fd, "Z", offset: 3) == 1, "pwrite")
expect(POSIXVFS.seek(c, fd: dup, offset: 0, whence: 1) == 4, "positional io preserves offset")
expect(POSIXVFS.dupTo(c, oldFD: fd, newFD: fd, allowSame: true) == Int64(fd), "dup2 same")
expect(POSIXVFS.dupTo(c, oldFD: fd, newFD: fd) == -22, "dup3 same")
expect(POSIXVFS.dupTo(c, oldFD: fd, newFD: dup, flags: 0x80000) == Int64(dup), "dup3 replaces alias")
expect(POSIXVFS.fcntl(c, fd: dup, command: 1, argument: 0) == 1, "dup3 CLOEXEC")
expect(POSIXVFS.fcntl(c, fd: fd, command: 1, argument: 0) == 0, "per fd flags")
expect(POSIXVFS.close(c, fd: dup) == 0, "close duplicate")
let appender = Int32(vopen(c, "data", 0x401))
expect(POSIXVFS.seek(c, fd: appender, offset: 0, whence: 0) == 0 && write(c, appender, "!") == 1, "append EOF")
expect(write(c, appender, "A", offset: 0) == 1, "POSIX pwrite ignores append")
expect(read(c, fd, 7, offset: 0).1 == "AbcZef!", "content")
expect(POSIXVFS.close(c, fd: appender) == 0, "close append")
expect(POSIXVFS.ftruncate(c, fd: fd, length: 12) == 0, "truncate grow")
expect(read(c, fd, 5, offset: 7).1 == String(repeating: "\0", count: 5), "zero growth")
expect(POSIXVFS.ftruncate(c, fd: fd, length: 3) == 0, "truncate shrink")
expect(POSIXVFS.ftruncate(c, fd: fd, length: 12) == 0, "regrow")
expect(read(c, fd, 9, offset: 3).1 == String(repeating: "\0", count: 9), "truncated bytes not exposed")
expect(POSIXVFS.seek(c, fd: fd, offset: 16, whence: 0) == 16 && write(c, fd, "X") == 1, "sparse seek write")
expect(read(c, fd, 5, offset: 12).1 == String(repeating: "\0", count: 4) + "X", "hole zeroed")
expect(POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0, "fstat")
expect(statBuffer.load(fromByteOffset: 48, as: Int64.self) == 17, "stat size")
expect(statBuffer.load(fromByteOffset: 16, as: UInt32.self) == 0o100600, "stat mode")
expect(statBuffer.load(fromByteOffset: 88, as: Int64.self) > 1_700_000_000, "realtime timestamps")
expect(POSIXVFS.fchmod(c, fd: fd, mode: 0o640) == 0, "fchmod")
expect(stat(c, "data") == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) == 0o100640, "chmod mode")
let oldCTime = statBuffer.load(fromByteOffset: 104, as: Int64.self) * 1000 + Int64(statBuffer.load(fromByteOffset: 112, as: UInt64.self) / 1_000_000)
expect(path("../data") { POSIXVFS.utimensAt(c, dirfd: directory, path: $0, length: $1,
    atimeMilliseconds: 1_234_567_890_123, mtimeMilliseconds: 987_654_321_987, flags: 0x100) } == 0, "utimensat relative dirfd and NOFOLLOW")
expect(POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0, "stat explicit timestamps")
expect(statBuffer.load(fromByteOffset: 72, as: Int64.self) == 1_234_567_890 && statBuffer.load(fromByteOffset: 80, as: UInt64.self) == 123_000_000, "explicit atime wire precision")
expect(statBuffer.load(fromByteOffset: 88, as: Int64.self) == 987_654_321 && statBuffer.load(fromByteOffset: 96, as: UInt64.self) == 987_000_000, "explicit mtime wire precision")
let newCTime = statBuffer.load(fromByteOffset: 104, as: Int64.self) * 1000 + Int64(statBuffer.load(fromByteOffset: 112, as: UInt64.self) / 1_000_000)
expect(newCTime > oldCTime, "utimensat updates ctime to realtime")
let readOnlyTime = Int32(vopen(c, "data"))
expect(readOnlyTime >= 3 && POSIXVFS.utimensAt(c, dirfd: readOnlyTime, path: nil, length: 0,
    atimeMilliseconds: nil, mtimeMilliseconds: 1_234_567_890_987, flags: 0) == 0, "futimens on read-only descriptor and atime OMIT")
expect(POSIXVFS.close(c, fd: readOnlyTime) == 0 && POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0, "futimens descriptor cleanup")
expect(statBuffer.load(fromByteOffset: 72, as: Int64.self) == 1_234_567_890 && statBuffer.load(fromByteOffset: 80, as: UInt64.self) == 123_000_000 && statBuffer.load(fromByteOffset: 88, as: Int64.self) == 1_234_567_890 && statBuffer.load(fromByteOffset: 96, as: UInt64.self) == 987_000_000, "OMIT preserves atime while mtime changes")
let omittedCTime = statBuffer.load(fromByteOffset: 112, as: UInt64.self)
expect(POSIXVFS.utimensAt(c, dirfd: fd, path: nil, length: 0, atimeMilliseconds: nil, mtimeMilliseconds: nil, flags: 0) == 0 && POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 112, as: UInt64.self) == omittedCTime, "both OMIT do not change ctime")
expect(POSIXVFS.utimensAt(c, dirfd: -1, path: nil, length: 0, atimeMilliseconds: nil, mtimeMilliseconds: nil, flags: UInt32.max) == 0, "both OMIT bypass path and flag validation")
expect(path("no-time-file") { POSIXVFS.utimensAt(c, dirfd: -100, path: $0, length: $1, atimeMilliseconds: 0, mtimeMilliseconds: nil, flags: 0) } == -2, "utimensat missing path")
expect(path("data") { POSIXVFS.utimensAt(c, dirfd: -100, path: $0, length: $1, atimeMilliseconds: 0, mtimeMilliseconds: nil, flags: 2) } == -22, "utimensat invalid flags")
expect(POSIXVFS.utimensAt(c, dirfd: fd, path: nil, length: 0, atimeMilliseconds: 0, mtimeMilliseconds: nil, flags: 0x100) == -22, "futimens rejects path-only flag")
expect(POSIXVFS.utimensAt(c, dirfd: -1, path: nil, length: 0, atimeMilliseconds: 0, mtimeMilliseconds: nil, flags: 0) == -9, "futimens bad descriptor")
expect(POSIXVFS.utimensAt(c, dirfd: -100, path: nil, length: 0, atimeMilliseconds: 0, mtimeMilliseconds: nil, flags: 0) == -14, "NULL pathname with AT_FDCWD is EFAULT")
expect(link(c, "data", "linked") == 0, "hard link")
expect(POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 20, as: UInt32.self) == 2, "hard link count")
expect(unlink(c, "data") == 0 && unlink(c, "linked") == 0, "unlink last names")
expect(vopen(c, "data") == -2, "name removed")
expect(POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 20, as: UInt32.self) == 0, "unlinked inode stat")
expect(read(c, fd, 3, offset: 0).1 == "Abc", "unlinked inode readable")
expect(POSIXVFS.utimensAt(c, dirfd: fd, path: nil, length: 0, atimeMilliseconds: 0, mtimeMilliseconds: 0, flags: 0) == 0 && POSIXVFS.fstat(c, fd: fd, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 72, as: Int64.self) == 0 && statBuffer.load(fromByteOffset: 88, as: Int64.self) == 0, "futimens on unlinked inode accepts epoch zero")
expect(POSIXVFS.close(c, fd: fd) == 0, "last fd close")

// Namespace replacement keeps both open descriptions alive and rejects cycles.
let a = Int32(vopen(c, "old", 0x42)); let b = Int32(vopen(c, "new", 0x42))
expect(write(c, a, "source") == 6 && write(c, b, "target") == 6, "rename inputs")
expect(rename(c, "old", "new", flags: 1) == -17, "RENAME_NOREPLACE")
expect(rename(c, "old", "new") == 0 && stat(c, "old") == -2, "rename replacement")
expect(read(c, b, 6, offset: 0).1 == "target", "old destination OFD preserved")
expect(POSIXVFS.fstat(c, fd: b, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 20, as: UInt32.self) == 0, "replaced inode unlinked")
expect(POSIXVFS.close(c, fd: a) == 0 && POSIXVFS.close(c, fd: b) == 0, "rename closes")
expect(mkdir(c, "sub/child") == 0, "nested mkdir")
expect(rename(c, "sub", "sub/child/cycle") == -22, "directory cycle rejected")
expect(unlink(c, "sub", directory: true) == -39, "rmdir nonempty")
expect(link(c, "sub", "hard-dir") == -1, "directory hardlinks rejected")
expect(rename(c, "sub/child", "moved") == 0, "directory parent move")
expect(chdir(c, "moved/..") == 0 && cwd(c) == "/tmp/check", "directory dotdot updated")
expect(unlink(c, "moved", directory: true) == 0, "remove moved")

// Directory records follow Linux AArch64 dirent64 layout.
let top = Int32(vopen(c, ".", 0x4000))
expect(POSIXVFS.getdents64(c, fd: top, buffer: buffer, count: 23) == -22, "short dirent buffer")
let directoryBytes = POSIXVFS.getdents64(c, fd: top, buffer: buffer, count: 16384)
expect(directoryBytes > 0, "getdents64")
var at = 0; var returnedNames: [String] = []
while at < Int(directoryBytes) {
    let length = Int(buffer.load(fromByteOffset: at + 16, as: UInt16.self))
    expect(length >= 24 && length % 8 == 0 && at + length <= directoryBytes, "dirent alignment")
    returnedNames.append(String(cString: buffer.advanced(by: at + 19).assumingMemoryBound(to: CChar.self)))
    at += length
}
expect(returnedNames.contains(".") && returnedNames.contains("..") && returnedNames.contains("sub") && returnedNames.contains("new"), "dirent names")
expect(POSIXVFS.getdents64(c, fd: top, buffer: buffer, count: 16384) == 0, "getdents EOF")
expect(POSIXVFS.close(c, fd: top) == 0 && POSIXVFS.close(c, fd: directory) == 0, "directory closes")
expect(unlink(c, "new") == 0 && unlink(c, "sub", directory: true) == 0, "namespace cleanup")

// Fork duplicates slots, shares OFDs, preserves independent cwd and FD flags.
let shared = Int32(vopen(c, "shared", 0x42))
expect(write(c, shared, "abcdef") == 6 && POSIXVFS.seek(c, fd: shared, offset: 0, whence: 0) == 0, "fork initial")
let child = POSIXVFS.cloneContext(c)!
expect(read(child, shared, 2).1 == "ab" && read(c, shared, 2).1 == "cd", "fork shared offset")
expect(POSIXVFS.fcntl(child, fd: shared, command: 2, argument: 1) == 0, "child set CLOEXEC")
expect(POSIXVFS.fcntl(c, fd: shared, command: 1, argument: 0) == 0, "fork independent FD flags")
expect(POSIXVFS.fcntl(child, fd: shared, command: 4, argument: 0x800) == 0 && POSIXVFS.isNonBlocking(c, fd: shared), "fork shared status flags")
expect(chdir(child, "/") == 0 && cwd(c) == "/tmp/check", "fork independent cwd")
POSIXVFS.closeOnExec(child)
expect(POSIXVFS.fcntl(child, fd: shared, command: 1, argument: 0) == -9 && read(c, shared, 2).1 == "ef", "CLOEXEC child only")
POSIXVFS.destroyContext(child)
expect(POSIXVFS.close(c, fd: shared) == 0 && unlink(c, "shared") == 0, "fork cleanup")

// Deleted cwd and its deleted parent remain valid until their last reference.
expect(mkdir(c, "parent") == 0 && mkdir(c, "parent/leaf") == 0, "deleted cwd setup")
let deleted = POSIXVFS.cloneContext(c)!
expect(chdir(deleted, "parent/leaf") == 0, "deleted cwd enter")
expect(unlink(c, "parent/leaf", directory: true) == 0 && unlink(c, "parent", directory: true) == 0, "remove live cwd and parent")
expect(cwd(deleted) == "errno -2", "unlinked cwd ENOENT")
expect(vopen(deleted, "new", 0x42) == -2, "cannot create in dead directory")
expect(chdir(deleted, "..") == 0 && chdir(deleted, "..") == 0 && cwd(deleted) == "/tmp/check", "retained parent traversal")
POSIXVFS.destroyContext(deleted)

// Pipes preserve atomic small writes, true EOF, shared endpoint lifetime.
expect(POSIXVFS.pipe2(c, flags: 0x80800, output: pipeBuffer) == 0, "pipe2")
let r = pipeBuffer[0], w = pipeBuffer[1]
expect(POSIXVFS.fcntl(c, fd: r, command: 1, argument: 0) == 1 && POSIXVFS.isNonBlocking(c, fd: r), "pipe flags")
expect(read(c, r, 1).0 == -11 && POSIXVFS.poll(c, fd: r, events: 1) == 0, "empty live pipe")
expect(POSIXVFS.poll(c, fd: w, events: 4) == 4, "pipe writable")
for i in 0..<8192 { buffer.storeBytes(of: UInt8(i % 251), toByteOffset: i, as: UInt8.self) }
expect(POSIXVFS.write(c, fd: w, buffer: UnsafeRawPointer(buffer), count: 4095) == 4095, "fill pipe")
expect(write(c, w, "xx") == -11, "atomic write does not partially fit")
expect(POSIXVFS.read(c, fd: r, buffer: buffer, count: 4094) == 4094, "drain pipe")
expect(POSIXVFS.write(c, fd: w, buffer: UnsafeRawPointer(buffer), count: 8192) == 4095, "large write partial allowed")
expect(POSIXVFS.poll(c, fd: w, events: 4) == 0, "full pipe not writable")
expect(POSIXVFS.seek(c, fd: r, offset: 0, whence: 0) == -29, "pipe ESPIPE")
expect(POSIXVFS.pread(c, fd: r, buffer: buffer, count: 1, offset: 0) == -29, "pipe pread ESPIPE")
let writerCopy = Int32(POSIXVFS.dup(c, oldFD: w))
expect(POSIXVFS.close(c, fd: w) == 0, "close original pipe writer")
expect(POSIXVFS.read(c, fd: r, buffer: buffer, count: 4096) == 4096 && read(c, r, 1).0 == -11, "dup writer keeps pipe alive")
expect(POSIXVFS.close(c, fd: writerCopy) == 0, "close final pipe writer")
expect(read(c, r, 1).0 == 0 && POSIXVFS.poll(c, fd: r, events: 0) == 0x10, "EOF and HUP after final writer")
expect(POSIXVFS.close(c, fd: r) == 0, "close reader")
expect(POSIXVFS.pipe2(c, flags: 0, output: pipeBuffer) == 0, "EPIPE setup")
expect(POSIXVFS.close(c, fd: pipeBuffer[0]) == 0 && write(c, pipeBuffer[1], "x") == -32, "EPIPE no readers")
expect(POSIXVFS.poll(c, fd: pipeBuffer[1], events: 0) == 8, "writer POLLERR")
expect(POSIXVFS.close(c, fd: pipeBuffer[1]) == 0, "EPIPE cleanup")

// Capacity and allocation failures must not mutate or leak existing resources.
let bounded = Int32(vopen(c, "bounded", 0x42))
expect(POSIXVFS.ftruncate(c, fd: bounded, length: Int64(POSIXVFS.maximumFileBytes)) == 0, "file limit accepted")
expect(POSIXVFS.ftruncate(c, fd: bounded, length: Int64(POSIXVFS.maximumFileBytes) + 1) == -27, "file over limit EFBIG")
expect(POSIXVFS.seek(c, fd: bounded, offset: Int64.max, whence: 0) == Int64.max, "huge seek")
expect(write(c, bounded, "x") == -27 && POSIXVFS.seek(c, fd: bounded, offset: 1, whence: 1) == -22, "huge write and overflow checked")
expect(POSIXVFS.close(c, fd: bounded) == 0 && unlink(c, "bounded") == 0, "file limit cleanup")
let failure = Int32(vopen(c, "failure", 0x42))
Heap.failAfter = 0
expect(write(c, failure, "abc") == -28, "allocation failure returned")
expect(POSIXVFS.pipe2(c, flags: 0, output: pipeBuffer) == -12, "pipe allocation failure")
expect(POSIXVFS.cloneContext(c) == nil, "fork allocation failure")
Heap.failAfter = -1
expect(POSIXVFS.fstat(c, fd: failure, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 48, as: Int64.self) == 0, "allocation failure leaves empty file")
expect(POSIXVFS.close(c, fd: failure) == 0 && unlink(c, "failure") == 0, "failure cleanup")
var fullDescriptors: [Int32] = []
while true {
    let result = POSIXVFS.dup(c, oldFD: 0)
    if result < 0 { expect(result == -24, "EMFILE"); break }
    fullDescriptors.append(Int32(result))
}
expect(fullDescriptors.count == POSIXVFS.maximumDescriptors - 3,
    "descriptor table admits every slot after standard input/output/error")
expect(fullDescriptors.last == Int32(POSIXVFS.maximumDescriptors - 1),
    "descriptor allocation reaches the final valid slot")
expect(vopen(c, "must-not-exist", 0x42) == -24, "full FD create fails")
for descriptor in fullDescriptors { expect(POSIXVFS.close(c, fd: descriptor) == 0, "close full table") }
expect(stat(c, "must-not-exist") == -2, "EMFILE does not create file")
expect(vopen(c, "invalid-trunc", 0x240) == -22 && stat(c, "invalid-trunc") == -2, "invalid open validated before mutation")
expect(vopen(c, "/tmp", 0x404002) == -95, "valid AArch64 O_TMPFILE reports unsupported for libc fallback")
expect(vopen(c, "/tmp", 0x400002) == -22, "O_TMPFILE without O_DIRECTORY remains invalid")
expect(vopen(c, String(repeating: "a", count: POSIXVFS.maximumNameBytes + 1), 0x42) == -36, "NAME_MAX")
expect(vopen(c, String(repeating: "/", count: 257)) == -36, "PATH_MAX")
expect(POSIXVFS.poll(c, fd: Int32(POSIXVFS.maximumDescriptors - 1), events: 1) == 0x20,
    "closed final descriptor slot reports POLLNVAL")
expect(POSIXVFS.poll(c, fd: Int32(POSIXVFS.maximumDescriptors), events: 1) == 0x20,
    "descriptor beyond table reports POLLNVAL")
let image = UnsafeMutablePointer<UInt8>.allocate(capacity: 100003)
image.initialize(repeating: 7, count: 100003)
expect(POSIXVFS.installFile(path: "/bin/host-check", bytes: image, count: 100003), "install ELF bytes")
let imageFD = Int32(vopen(c, "/bin/host-check", 1))
expect(write(c, imageFD, "x", offset: 100003) == 1, "non-power-of-two file growth")
expect(Heap.largestAllocation <= POSIXVFS.maximumFileBytes, "allocation bound after file install")
expect(POSIXVFS.close(c, fd: imageFD) == 0 && unlink(c, "/bin/host-check") == 0, "image cleanup")
image.deallocate()

// Fill/free the bounded inode table twice to catch lost or reused namespace slots.
for cycle in 0..<2 {
    var created = 0
    for i in 0..<(POSIXVFS.maximumNodes + 1) {
        let name = "node-\(i)"
        let result = vopen(c, name, 0x42)
        if result < 0 { expect(result == -28, "inode ENOSPC"); break }
        expect(POSIXVFS.close(c, fd: Int32(result)) == 0, "close inode test file")
        created += 1
    }
    expect(created == POSIXVFS.maximumNodes - 8, "inode cap cycle \(cycle), got \(created)")
    for i in 0..<created { expect(unlink(c, "node-\(i)") == 0, "remove inode test file") }
}

expect(chdir(c, "/") == 0 && unlink(c, "/tmp/check", directory: true) == 0, "cleanup working directory")
runTTYChecks(c)
runIPCChecks(c)
expect(Heap.currentBytes == contextBaseline, "no file/pipe/directory allocation leaks")
expect(unlink(c, "/dev/tty") == 0, "unlink tty namespace")
POSIXVFS.destroyContext(c)
let future = POSIXVFS.createContext()!
expect(POSIXVFS.fstat(future, fd: 1, buffer: statBuffer) == 0 && statBuffer.load(fromByteOffset: 16, as: UInt32.self) & 0o170000 == 0o20000, "future stdio survives tty unlink")
POSIXVFS.destroyContext(future)
expect(Heap.currentBytes == baseline, "context lifetime leak check")
runFilesystemSharingChecks()
runMemoryChecks()
runMemoryLayoutChecks()
runLinuxMemoryChecks()
runRegularMemoryChecks()
runMRemapChecks()
runCredentialChecks()
runMountChecks()
procVFSTests()
runPseudoMountChecks()
cgroupVFSTests()
runDeviceChecks()
runUnixNetworkChecks()
runInternetChecks()
runMQueueChecks()
runExecutableFileChecks()
runELFLoaderChecks()
runFixedMappingChecks()
runBorrowedFileChecks()
runFallocateChecks()
runFutexChecks()
runSeqpacketChecks()
runSCMRightsBatchChecks()
runDescriptorProfileChecks()
runDevPTSChecks()
runSupportedEpollChecks()
runRefreshLifetimeChecks()
runEmptyQueueNotificationChecks()
runResizeMappingChecks()
let visitChecksStart = checks
runVisitMappingsChecks()
print("PASS visit interval semantics: \(checks - visitChecksStart) assertions; exact tuples/proc text, early stop, fork, split, EOF, exact resources")
buffer.deallocate(); statBuffer.deallocate(); pipeBuffer.deallocate()
print("PASS VFS/TTY/IPC native: \(checks) assertions; shared OFDs, namespace lifetime, pipes, terminal discipline, UNIX streams, SCM_RIGHTS cycles, eventfd, epoll, ABI layout, bounds, allocation rollback; \(Heap.currentBytes) persistent metadata bytes")
