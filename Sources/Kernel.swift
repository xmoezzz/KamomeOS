// The first Swift code entered after assembly has set up EL1, RAM and the MMU.
@_cdecl("kernel_main")
public func kernelMain() -> Never {
    initializeUART()
    Console.line("")
    Console.line("Kamome 0.5")
    Console.line("Embedded Swift / freestanding ARM64 kernel")
    BootConfiguration.initialize()
    Console.write("CPU: AArch64 EL"); Console.decimal(arch_exception_level())
    Console.line(BootConfiguration.desktopMode
        ? " | RAM: 3072 MiB | scheduler: SMP preemptive"
        : " | RAM: 2048 MiB | scheduler: SMP preemptive")
    Console.line("MMU: 4 KiB pages, per-process address spaces, kernel W^X")
    Console.line("UART: PL011 | heap: 256 MiB | physical page pool: 1024 MiB")
    Heap.initialize()
    Clock.initialize()
    guard VirtualMemory.initialize(externalArchive: BootConfiguration.desktopMode) else {
        panic("cannot initialize virtual memory")
    }
    Console.line(Entropy.initialize() ? "Entropy: virtio-rng ready" : "Entropy: no virtio-rng device")
    guard Scheduler.initialize() else { panic("cannot initialize scheduler") }
    guard RAMFS.initialize() else { panic("cannot initialize RAM filesystem") }
    if BootConfiguration.desktopMode {
        guard POSIXVFS.configureNodeCapacity(8192), POSIXVFS.configureDescriptorCapacity(desktop: true) else {
            panic("cannot configure desktop filesystem capacity")
        }
    }
    guard TTY.initialize(), POSIXVFS.initialize(), Cgroups.initialize(), ProcessManager.initialize() else { panic("cannot initialize processes and VFS") }
    guard POSIXVFS.initializeProcFiles(), POSIXVFS.initializeCgroups() else { panic("cannot initialize process and cgroup filesystems") }
    guard GraphicsDevices.initialize() else { panic("cannot initialize graphics devices") }
    guard POSIXVFS.installFile(path: "/bin/wayland-test", bytes: wayland_test_image(), count: Int(wayland_test_size())),
          POSIXVFS.installFile(path: "/bin/ipc-test", bytes: user_ipc_test_image(), count: Int(user_ipc_test_size())),
          POSIXVFS.installFile(path: "/bin/posix-test", bytes: user_posix_test_image(), count: Int(user_posix_test_size())),
          POSIXVFS.installFile(path: "/bin/exec-child", bytes: user_exec_child_image(), count: Int(user_exec_child_size())),
          POSIXVFS.installFile(path: "/bin/fault-test", bytes: user_fault_test_image(), count: Int(user_fault_test_size())),
          POSIXVFS.installFile(path: "/bin/signal-test", bytes: user_signal_test_image(), count: Int(user_signal_test_size())) else {
        panic("cannot install user programs")
    }
    guard Userland.install() else { panic("cannot install upstream userland") }
    if BootConfiguration.desktopMode {
        guard BootArchive.install() else { panic("cannot install desktop archive") }
    }
    guard Scheduler.startShell() else { panic("cannot create shell task") }
    // Bring up secondary CPUs only after every shared kernel subsystem has been
    // initialized.  PSCI failures simply leave Kamome running with fewer CPUs.
    let online = arch_smp_start(UInt64(Scheduler.maximumCPUs))
    ProcFiles.setOnlineCPUs(mask: online >= 64 ? UInt64.max : ((UInt64(1) << online) - 1))
    let smpIRQ = arch_irq_save()
    Console.write("SMP: "); Console.decimal(online); Console.line(" CPU(s) online")
    arch_irq_restore(smpIRQ)
    // Blocking thread tests run from the shell bootstrap after timer IRQs start.
    Scheduler.run()
}

// Secondary CPUs enter here only after CPU0 has completed global initialization.
// Each CPU installs the shared kernel root before joining the per-CPU scheduler.
@_cdecl("kernel_secondary_main")
public func kernelSecondaryMain() -> Never {
    VirtualMemory.activate(root: VirtualMemory.kernelRoot)
    Scheduler.runSecondary()
}

private func initializeUART() {
    let uart: UInt64 = 0x09000000
    mmio_write32(uart + 0x30, 0)       // Disable while programming.
    mmio_write32(uart + 0x38, 0)       // Polling, no UART interrupts.
    mmio_write32(uart + 0x44, 0x7FF)   // Clear pending status.
    mmio_write32(uart + 0x24, 13)      // 24 MHz / (16 * 115200).
    mmio_write32(uart + 0x28, 1)
    mmio_write32(uart + 0x2C, 0x70)    // 8-bit words, FIFO enabled.
    mmio_write32(uart + 0x30, 0x301)   // UARTEN | TXE | RXE.
}

func kernelSelfTest() -> Bool {
    let heap = Heap.selfTest()
    Console.line(heap ? "PASS heap: alignment, reuse, coalescing, OOM" : "FAIL heap")
    let vm = VirtualMemory.selfTest()
    Console.line(vm ? "PASS vm: page permissions, private clone, copy validation, reclaim" : "FAIL vm")
    let scheduler = ThreadChecks.run()
    let filesystem = RAMFS.selfTest()
    Console.line(filesystem ? "PASS ramfs: empty file, 1024-byte limit, atomic rejection, reclaim" : "FAIL ramfs (requires one free file slot)")
    let okay = heap && vm && scheduler && filesystem
    Console.line(okay ? "SELFTEST PASS" : "SELFTEST FAIL")
    return okay
}

func panic(_ message: StaticString) -> Never {
    _ = arch_irq_save()
    Console.write("\nKERNEL PANIC: "); Console.line(message)
    arch_halt()
}

@_cdecl("kernel_exception")
public func kernelException(_ esr: UInt64, _ elr: UInt64, _ far: UInt64, _ kind: UInt64) -> Never {
    _ = arch_irq_save()
    Console.line("\nKERNEL EXCEPTION")
    Console.write("kind="); Console.decimal(kind)
    Console.write(" ESR="); Console.hex(esr)
    Console.write(" ELR="); Console.hex(elr)
    Console.write(" FAR="); Console.hex(far); Console.put(10)
    arch_halt()
}
