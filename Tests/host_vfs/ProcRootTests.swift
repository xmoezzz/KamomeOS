func procRootEnumerationChecks(_ context: Context) {
    let baseline = Heap.currentBytes
    let original = hostProcSnapshots[101]!, other = hostProcSnapshots[202]!
    let savedTID = hostCurrentTID, savedNamespaces = hostNamespaces
    typealias Entry = (inode: UInt64, type: UInt8, cookie: Int64)
    func listing(_ fd: Int32, rewind: Bool = true) -> [String: Entry] {
        if rewind { expect(POSIXVFS.seek(context, fd: fd, offset: 0, whence: 0) == 0, "rewind proc root enumeration") }
        var result: [String: Entry] = [:]
        for _ in 0..<256 {
            let size = POSIXVFS.getdents64(context, fd: fd, buffer: buffer, count: 32)
            expect(size >= 0, "proc root supports bounded partial directory reads")
            if size == 0 { return result }
            var offset = 0
            while offset < Int(size) {
                let record = buffer.advanced(by: offset)
                let length = Int(record.load(fromByteOffset: 16, as: UInt16.self))
                expect(length >= 24 && length % 8 == 0 && offset + length <= Int(size), "proc root dirent has valid record bounds")
                var end = 19
                while end < length && record.load(fromByteOffset: end, as: UInt8.self) != 0 { end += 1 }
                expect(end < length, "proc root dirent name is terminated")
                let name = String(decoding: UnsafeBufferPointer(start: record.advanced(by: 19).assumingMemoryBound(to: UInt8.self), count: end - 19), as: UTF8.self)
                expect(result[name] == nil, "proc root does not duplicate names across partial reads")
                result[name] = (record.load(as: UInt64.self), record.load(fromByteOffset: 18, as: UInt8.self), record.load(fromByteOffset: 8, as: Int64.self))
                offset += length
            }
        }
        expect(false, "proc root reaches EOF within its actual bounded process capacity")
        return result
    }
    func numeric(_ entries: [String: Entry]) -> Set<Int32> { Set(entries.keys.compactMap { Int32($0) }) }
    let root = Int32(vopen(context, "/proc", 0x4000))
    expect(root >= 0, "open live proc root")
    let shared = Int32(POSIXVFS.dup(context, oldFD: root))
    expect(shared >= 0 && POSIXVFS.getdents64(context, fd: root, buffer: buffer, count: 23) == -22
           && POSIXVFS.seek(context, fd: shared, offset: 0, whence: 1) == 0,
           "too-small proc root buffer leaves shared directory cookie unchanged")
    expect(POSIXVFS.getdents64(context, fd: root, buffer: buffer, count: 24) == 24
           && buffer.load(fromByteOffset: 19, as: UInt8.self) == 46
           && buffer.load(fromByteOffset: 20, as: UInt8.self) == 0
           && buffer.load(as: UInt64.self) == 1,
           "first proc root record is its actual inode-one dot entry")
    expect(POSIXVFS.getdents64(context, fd: shared, buffer: buffer, count: 24) == 24
           && buffer.load(fromByteOffset: 19, as: UInt8.self) == 46
           && buffer.load(fromByteOffset: 20, as: UInt8.self) == 46
           && POSIXVFS.seek(context, fd: root, offset: 0, whence: 1) >= 2
           && POSIXVFS.seek(context, fd: root, offset: 0, whence: 1)
                == POSIXVFS.seek(context, fd: shared, offset: 0, whence: 1),
           "dup advances the same proc root directory cursor")
    let initial = listing(root)
    expect(numeric(initial) == Set([101, 202]), "proc root enumerates all and only real TGIDs")
    expect(Set(initial.keys) == Set([".", "..", "self", "thread-self", "mounts", "cgroups", "cpuinfo", "meminfo", "101", "202"]),
           "proc root combines static entries and live groups without internal template names")
    for pid in [101, 202] {
        expect(stat(context, "/proc/\(pid)") == 0
               && initial[String(pid)]?.inode == statBuffer.load(fromByteOffset: 8, as: UInt64.self)
               && initial[String(pid)]?.type == 4,
               "numeric proc root dirent agrees with actual process-directory stat")
    }
    expect(initial["101"]!.inode != initial["202"]!.inode, "distinct process directories have distinct public inode identities")
    expect(POSIXVFS.seek(context, fd: shared, offset: initial["101"]!.cookie, whence: 0) == initial["101"]!.cookie
           && numeric(listing(root, rewind: false)) == Set([202]),
           "a saved dynamic cookie resumes after its process without duplicating earlier entries")

    hostProcSnapshots[111] = original; hostProcSnapshots[111]!.pid = 111
    expect(numeric(listing(root)) == Set([101, 202]) && stat(context, "/proc/111") == 0,
           "root enumeration omits a nonleader TID while its direct proc path remains real")
    hostCurrentTID = 202
    hostProcSnapshots.removeValue(forKey: 101)
    expect(numeric(listing(root)) == Set([101, 202]) && stat(context, "/proc/101") == 0
           && statBuffer.load(fromByteOffset: 8, as: UInt64.self) == initial["101"]!.inode,
           "a group remains enumerable and keeps its inode when the leader exits before its worker")
    hostProcSnapshots.removeValue(forKey: 111)
    expect(numeric(listing(root)) == Set([202]) && stat(context, "/proc/101") == -2,
           "the final task removal removes its root process entry and direct path")
    hostProcSnapshots[101] = original; hostCurrentTID = savedTID
    hostProcSnapshots[303] = original
    hostProcSnapshots[303]!.pid = 303; hostProcSnapshots[303]!.tgid = 303; hostProcSnapshots[303]!.state = 90
    expect(numeric(listing(root)) == Set([101, 202, 303]), "an unreaped zombie remains a real proc root process")
    hostProcSnapshots.removeValue(forKey: 303)
    expect(numeric(listing(root)) == Set([101, 202]), "reaping a zombie removes its proc root directory")
    for pid: Int32 in 10000..<10062 {
        hostProcSnapshots[pid] = original; hostProcSnapshots[pid]!.pid = pid; hostProcSnapshots[pid]!.tgid = pid
    }
    let full = listing(root)
    expect(numeric(full).count == 64 && Set(full.filter { Int32($0.key) != nil }.map { $0.value.inode }).count == 64,
           "all 64 process groups are enumerated uniquely without a descriptor-sized truncation")
    for pid: Int32 in 10000..<10062 { hostProcSnapshots.removeValue(forKey: pid) }

    let leaderResult = Namespaces.prepareTask(parent: TaskNamespaces(), globalTID: 5001, globalTGID: 5001,
                                             thread: false, flags: Namespaces.newPID)
    expect(leaderResult.1 == 0 && leaderResult.0 != nil, "private proc root has a real PID namespace init")
    let leader = leaderResult.0!; Namespaces.commitTask(leader)
    let workerResult = Namespaces.prepareTask(parent: leader, globalTID: 5002, globalTGID: 5001, thread: true)
    expect(workerResult.1 == 0 && workerResult.0 != nil, "private proc root has a real nonleader task")
    let worker = workerResult.0!; Namespaces.commitTask(worker)
    let childResult = Namespaces.prepareTask(parent: leader, globalTID: 5003, globalTGID: 5003, thread: false)
    expect(childResult.1 == 0 && childResult.0 != nil, "private proc root has a second real process")
    let child = childResult.0!; Namespaces.commitTask(child)
    for task in [leader, worker, child] {
        hostProcSnapshots[task.globalTID] = original
        hostProcSnapshots[task.globalTID]!.pid = task.globalTID
        hostProcSnapshots[task.globalTID]!.tgid = task.globalTGID
        hostProcSnapshots[task.globalTID]!.namespaces = task
    }
    hostCurrentTID = 5001; hostNamespaces = leader
    expect(mkdir(context, "/tmp/proc-root-local") == 0, "create private proc root mountpoint")
    expect(path("/tmp/proc-root-local") { target, length in
        path("proc") { type, typeLength in
            Mounts.mount(context, source: nil, sourceLength: 0, target: target, targetLength: length,
                filesystem: type, filesystemLength: typeLength, flags: 0, data: nil, dataLength: 0)
        }
    } == 0, "mount proc bound to the creator's actual PID namespace")
    let local = Int32(vopen(context, "/tmp/proc-root-local", 0x4000))
    expect(local >= 0, "hold private proc root descriptor")
    hostCurrentTID = savedTID; hostNamespaces = savedNamespaces
    let translated = listing(local)
    expect(numeric(translated) == Set([1, 3]) && stat(context, "/tmp/proc-root-local/2") == 0,
           "held proc root lists namespace-local TGIDs only and retains direct local TID access")
    expect(stat(context, "/tmp/proc-root-local/1") == 0
           && translated["1"]!.inode == statBuffer.load(fromByteOffset: 8, as: UInt64.self)
           && stat(context, "/tmp/proc-root-local/101") == -2,
           "private proc root stat agrees with readdir and rejects an ancestor-only PID")
    hostProcSnapshots.removeValue(forKey: 5001); Namespaces.releaseTask(leader)
    expect(numeric(listing(local)) == Set([1, 3]) && stat(context, "/tmp/proc-root-local/1") == 0,
           "a namespace-local group identity survives its original leader through a real worker reference")
    hostProcSnapshots.removeValue(forKey: 5002); Namespaces.releaseTask(worker)
    expect(numeric(listing(local)) == Set([3]) && stat(context, "/tmp/proc-root-local/1") == -2,
           "last worker removal withdraws the namespace-local process identity")
    hostProcSnapshots.removeValue(forKey: 5003); Namespaces.releaseTask(child)
    expect(numeric(listing(local)).isEmpty, "an empty retained PID namespace exposes no invented process")
    expect(POSIXVFS.close(context, fd: local) == 0 && path("/tmp/proc-root-local") {
        Mounts.unmount(context, target: $0, length: $1, flags: 0)
    } == 0 && unlink(context, "/tmp/proc-root-local", directory: true) == 0,
           "close and remove private proc namespace mount")
    expect(POSIXVFS.close(context, fd: shared) == 0 && POSIXVFS.close(context, fd: root) == 0,
           "close both descriptions of the shared proc root cursor")
    hostProcSnapshots[101] = original; hostProcSnapshots[202] = other
    hostCurrentTID = savedTID; hostNamespaces = savedNamespaces
    expect(Heap.currentBytes == baseline, "proc root enumeration and namespace lifetime recover exact kernel heap ownership")
}
