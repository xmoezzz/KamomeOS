// Exercises the ordinary VFS entry points and the real controller together.
func cgroupVFSTests() {
    expect(POSIXVFS.initializeCgroups(), "mount live devices controller")
    expect(POSIXVFS.initializeCgroups(), "devices mount initialization idempotent")
    expect(Cgroups.registerTask(tid: 901, tgid: 901, inheritingTID: 0), "register cgroup VFS caller")
    hostCurrentTID = 901
    let context = POSIXVFS.createContext()!
    let root = "/sys/fs/cgroup/devices"
    let parent = root + "/docker"
    let child = parent + "/" + String(repeating: "a", count: 64)
    func control(_ name: String, _ value: String) -> Int64 {
        let fd = vopen(context, name, 1)
        if fd < 0 { return fd }
        let result = write(context, Int32(fd), value)
        expect(POSIXVFS.close(context, fd: Int32(fd)) == 0, "close cgroup writer")
        return result
    }
    expect(mkdir(context, parent) == 0 && mkdir(context, child) == 0, "mkdir creates controller groups")
    expect(stat(context, child + "/devices.list") == 0, "automatic list inode")
    expect(statBuffer.load(fromByteOffset: 16, as: UInt32.self) == 0o100444, "list has real readonly mode")
    let list = Int32(vopen(context, child + "/devices.list"))
    expect(list >= 0 && read(context, list, 4).1 == "a *:", "partial devices list through VFS")
    expect(read(context, list, 20).1 == "* rwm\n", "device list shared offset")
    expect(POSIXVFS.seek(context, fd: list, offset: 0, whence: 0) == 0, "control seek")
    expect(read(context, list, 3, offset: 6).1 == "rwm", "control pread")
    expect(vopen(context, child + "/devices.list", 1) == -13, "list rejects writable open")
    expect(vopen(context, child + "/devices.allow", 0) == -13, "allow rejects readable open")
    expect(vopen(context, child + "/forged", 0x41) < 0 && stat(context, child + "/forged") == -2,
           "cannot create fake control files")
    expect(rename(context, child, "/tmp/escaped-cgroup") < 0, "cannot move a controller out of its mount")
    expect(link(context, child + "/devices.list", "/tmp/aliased-cgroup") < 0, "cannot alias control files outside mount")
    let earlierNull = Int32(vopen(context, "/dev/null", 2))
    expect(earlierNull >= 0, "open device before membership restriction")
    expect(control(child + "/cgroup.procs", "901\n") == 4, "move live caller through cgroup.procs")
    expect(control(child + "/devices.deny", "a") == 1, "deny all through VFS control")
    expect(vopen(context, "/dev/null", 0) == -1 && vopen(context, "/dev/zero", 1) == -1,
           "real device opens enforce caller membership")
    expect(write(context, earlierNull, "preopened") == 9, "prior device FD retains Linux open-time access")
    expect(control(child + "/devices.allow", "c 1:3 r") == 7, "allow only null reads")
    let permitted = Int32(vopen(context, "/dev/null", 0))
    expect(permitted >= 0 && read(context, permitted, 1).0 == 0, "whitelisted device read")
    expect(vopen(context, "/dev/null", 1) == -1 && vopen(context, "/dev/null", 2) == -1,
           "read-only rule rejects write and readwrite")
    expect(read(context, list, 64, offset: 0).1 == "c 1:3 r\n", "devices.list reflects committed live policy")
    expect(unlink(context, child + "/devices.list") == -1, "cannot unlink a controller file")
    expect(unlink(context, child, directory: true) == -16, "cannot remove active/open group")
    expect(control(root + "/cgroup.procs", "901") == 3, "move caller back to root")
    expect(unlink(context, child, directory: true) == -16, "open control pins group identity")
    expect(POSIXVFS.close(context, fd: list) == 0, "close group control")
    expect(POSIXVFS.close(context, fd: permitted) == 0 && POSIXVFS.close(context, fd: earlierNull) == 0,
           "close test devices")
    expect(unlink(context, child, directory: true) == 0, "rmdir removes live controller and controls")
    expect(stat(context, child + "/devices.list") == -2, "removed controls disappear")
    expect(unlink(context, parent, directory: true) == 0, "rmdir empty controller parent")
    expect(unlink(context, root, directory: true) == -16, "cannot unlink mounted root")
    POSIXVFS.destroyContext(context)
    Cgroups.unregisterTask(tid: 901)
    hostCurrentTID = 0
}
