// Install upstream static executables once, then use hard links for applets.
// The shell parser and utilities are supplied by BusyBox, not by this kernel.
enum Userland {
    private static func installInitConfiguration() -> Bool {
        let config: UnsafePointer<UInt8> = system_init_config_image()
        let count = Int(system_init_config_size())
        guard BootConfiguration.desktopMode, BootConfiguration.plasmaAutostart, !BootConfiguration.rescueMode else {
            return POSIXVFS.installFile(path: "/etc/init.conf", bytes: config, count: count, mode: 0o644)
        }

        let service: StaticString = "\ndesktop once startup /bin/sh /share/kamome/start-kde.sh --plasma > /tmp/kamome-plasma-session.log 2>&1\n"
        let length = count + service.utf8CodeUnitCount
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: length) { buffer in
            let bytes = buffer.baseAddress!
            bytes.initialize(from: config, count: count)
            bytes.advanced(by: count).initialize(from: service.utf8Start, count: service.utf8CodeUnitCount)
            return POSIXVFS.installFile(path: "/etc/init.conf", bytes: bytes, count: length, mode: 0o644)
        }
    }

    static func install() -> Bool {
        guard let files = POSIXVFS.createContext() else { return false }
        defer { POSIXVFS.destroyContext(files) }
        func directory(_ name: StaticString) -> Bool {
            let result = POSIXVFS.mkdirAt(files, dirfd: -100, path: name.utf8Start,
                length: name.utf8CodeUnitCount, mode: 0o755)
            return result == 0 || result == -17
        }
        guard directory("/etc"), directory("/root"), directory("/sbin"), directory("/run"),
              directory("/usr"), directory("/usr/bin"), directory("/usr/sbin"),
              directory("/share"), directory("/share/docker") else { return false }
        guard POSIXVFS.installFile(path: "/bin/busybox", bytes: upstream_busybox_image(), count: Int(upstream_busybox_size())),
              POSIXVFS.installFile(path: "/bin/libc-test", bytes: upstream_libc_test_image(), count: Int(upstream_libc_test_size())) else { return false }
        guard POSIXVFS.installFile(path: "/bin/yash3", bytes: upstream_yash_image(), count: Int(upstream_yash_size())),
              POSIXVFS.installFile(path: "/bin/pthread-test", bytes: upstream_pthread_test_image(), count: Int(upstream_pthread_test_size())) else { return false }
        guard POSIXVFS.installFile(path: "/bin/go-hello", bytes: go_hello_image(), count: Int(go_hello_size())),
              POSIXVFS.installFile(path: "/bin/go-runtime-test", bytes: go_runtime_test_image(), count: Int(go_runtime_test_size())) else { return false }
        func optionalImage(_ path: StaticString, _ bytes: UnsafePointer<UInt8>?, _ count: Int) -> Bool {
            if count == 0 { return true }
            guard let bytes else { return false }
            return POSIXVFS.installFile(path: path, bytes: bytes, count: count)
        }
        guard optionalImage("/bin/docker", docker_cli_image(), Int(docker_cli_size())),
              optionalImage("/sbin/dockerd", docker_daemon_image(), Int(docker_daemon_size())),
              optionalImage("/bin/containerd", docker_containerd_image(), Int(docker_containerd_size())),
              optionalImage("/bin/containerd-shim-runc-v2", docker_shim_image(), Int(docker_shim_size())),
              optionalImage("/sbin/runc", docker_runc_image(), Int(docker_runc_size())),
              optionalImage("/sbin/docker-init", docker_init_image(), Int(docker_init_size())),
              optionalImage("/sbin/docker-proxy", docker_proxy_image(), Int(docker_proxy_size())),
              optionalImage("/bin/ctr", docker_ctr_image(), Int(docker_ctr_size())) else { return false }
        guard POSIXVFS.installFile(path: "/share/docker/daemon.json", bytes: docker_config_image(), count: Int(docker_config_size()), mode: 0o644),
              POSIXVFS.installFile(path: "/share/docker/kamome-busybox-rootfs.tar", bytes: docker_rootfs_image(), count: Int(docker_rootfs_size()), mode: 0o644),
              POSIXVFS.installFile(path: "/share/docker/start.sh", bytes: docker_start_image(), count: Int(docker_start_size()), mode: 0o755),
              POSIXVFS.installFile(path: "/share/docker/smoke.sh", bytes: docker_smoke_image(), count: Int(docker_smoke_size()), mode: 0o755) else { return false }
        let yashPath: StaticString = "/bin/yash3", yashAlias: StaticString = "/bin/yash"
        guard POSIXVFS.linkAt(files, oldDirfd: -100, oldPath: yashPath.utf8Start, oldLength: yashPath.utf8CodeUnitCount,
            newDirfd: -100, newPath: yashAlias.utf8Start, newLength: yashAlias.utf8CodeUnitCount) == 0 else { return false }
        guard POSIXVFS.installFile(path: "/sbin/init", bytes: system_init_image(), count: Int(system_init_size())),
              POSIXVFS.installFile(path: "/bin/initctl", bytes: system_initctl_image(), count: Int(system_initctl_size())),
              POSIXVFS.installFile(path: "/bin/mmap-test", bytes: system_mmap_test_image(), count: Int(system_mmap_test_size())),
              POSIXVFS.installFile(path: "/bin/linux-memory-test", bytes: system_linux_memory_test_image(), count: Int(system_linux_memory_test_size())),
              POSIXVFS.installFile(path: "/bin/process-control-test", bytes: system_process_control_test_image(), count: Int(system_process_control_test_size())),
              POSIXVFS.installFile(path: "/bin/netlink-test", bytes: system_netlink_test_image(), count: Int(system_netlink_test_size())),
              POSIXVFS.installFile(path: "/bin/namespace-test", bytes: system_namespace_test_image(), count: Int(system_namespace_test_size())),
              POSIXVFS.installFile(path: "/bin/filesystem-test", bytes: system_filesystem_test_image(), count: Int(system_filesystem_test_size())),
              POSIXVFS.installFile(path: "/bin/device-test", bytes: system_device_test_image(), count: Int(system_device_test_size())),
              POSIXVFS.installFile(path: "/bin/nsfs-test", bytes: system_nsfs_test_image(), count: Int(system_nsfs_test_size())),
              POSIXVFS.installFile(path: "/bin/mqueue-test", bytes: system_mqueue_test_image(), count: Int(system_mqueue_test_size())),
              POSIXVFS.installFile(path: "/bin/exec-test", bytes: system_exec_test_image(), count: Int(system_exec_test_size())),
              POSIXVFS.installFile(path: "/bin/seqpacket-test", bytes: system_seqpacket_test_image(), count: Int(system_seqpacket_test_size())),
              POSIXVFS.installFile(path: "/bin/devpts-test", bytes: system_devpts_test_image(), count: Int(system_devpts_test_size())),
              POSIXVFS.installFile(path: "/bin/proc-task-test", bytes: system_proc_task_test_image(), count: Int(system_proc_task_test_size())),
              POSIXVFS.installFile(path: "/bin/timer-test", bytes: system_timer_test_image(), count: Int(system_timer_test_size())),
              POSIXVFS.installFile(path: "/bin/init-test", bytes: system_init_test_image(), count: Int(system_init_test_size())),
              installInitConfiguration(),
              POSIXVFS.installFile(path: "/etc/rc", bytes: system_rc_image(), count: Int(system_rc_size()), mode: 0o755) else { return false }
        guard let memory = Heap.allocate(byteCount: 256) else { return false }
        defer { Heap.deallocate(memory) }
        let path = memory.assumingMemoryBound(to: UInt8.self)
        let prefix: StaticString = "/bin/"
        let binary: StaticString = "/bin/busybox"
        for i in 0..<Int(upstream_applet_count()) {
            guard let name = upstream_applet_name(i) else { return false }
            for j in 0..<prefix.utf8CodeUnitCount { path[j] = prefix.utf8Start[j] }
            var count = 0
            while count < 63 && name[count] != 0 { path[5 + count] = name[count]; count += 1 }
            if count == 0 || name[count] != 0 { return false }
            path[5 + count] = 0
            let result = POSIXVFS.linkAt(files, oldDirfd: -100, oldPath: binary.utf8Start,
                oldLength: binary.utf8CodeUnitCount, newDirfd: -100,
                newPath: UnsafePointer(path), newLength: 5 + count)
            if result != 0 { return false }
        }
        func text(_ name: StaticString, _ contents: StaticString, mode: UInt32 = 0o644) -> Bool {
            POSIXVFS.installFile(path: name, bytes: contents.utf8Start, count: contents.utf8CodeUnitCount, mode: mode)
        }
        return text("/etc/passwd", "root:x:0:0:root:/root:/bin/sh\n") &&
            text("/etc/group", "root:x:0:\n") &&
            text("/etc/hostname", "kamome\n") &&
            text("/etc/os-release", "NAME=Kamome\nID=kamome\nPRETTY_NAME=\"Kamome 0.5\"\nVERSION_ID=0.5\n") &&
            text("/etc/profile", "export PATH=/bin:/sbin:/usr/bin:/usr/sbin\nexport HOME=/root\n")
    }
}
