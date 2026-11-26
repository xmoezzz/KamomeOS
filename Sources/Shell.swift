// Allocation-free command parsing over one reusable byte buffer. Timer IRQs can
// preempt the shell; waiting input sleeps so the idle thread can use WFI.
private struct ShellSlice {
    let bytes: UnsafePointer<UInt8>
    let count: Int

    func equals(_ literal: StaticString) -> Bool {
        if count != literal.utf8CodeUnitCount { return false }
        let other = literal.utf8Start
        var index = 0
        while index < count {
            if bytes[index] != other[index] { return false }
            index += 1
        }
        return true
    }

    func unsigned() -> UInt64? {
        if count == 0 { return nil }
        var number: UInt64 = 0
        var index = 0
        while index < count {
            let byte = bytes[index]
            if byte < 48 || byte > 57 { return nil }
            let product = number.multipliedReportingOverflow(by: 10)
            if product.overflow { return nil }
            let sum = product.partialValue.addingReportingOverflow(UInt64(byte - 48))
            if sum.overflow { return nil }
            number = sum.partialValue
            index += 1
        }
        return number
    }
}

private struct ShellParser {
    let input: ShellSlice
    var offset: Int = 0

    private mutating func skipSpaces() {
        while offset < input.count && (input.bytes[offset] == 32 || input.bytes[offset] == 9) {
            offset += 1
        }
    }

    mutating func next() -> ShellSlice? {
        skipSpaces()
        if offset == input.count { return nil }
        let start = offset
        while offset < input.count && input.bytes[offset] != 32 && input.bytes[offset] != 9 {
            offset += 1
        }
        return ShellSlice(bytes: input.bytes.advanced(by: start), count: offset - start)
    }

    mutating func remainder() -> ShellSlice {
        skipSpaces()
        return ShellSlice(bytes: input.bytes.advanced(by: offset), count: input.count - offset)
    }
}

enum Shell {
    private static let maximumLineBytes = 256

    private static func prompt() { Console.write("kamome> ") }

    private static func fileError(_ result: FileResult) {
        switch result {
        case .ok: break
        case .badName: Console.line("error: invalid filename")
        case .tooLarge: Console.line("error: file too large (max 1024 bytes)")
        case .full: Console.line("error: filesystem full (16 files)")
        case .outOfMemory: Console.line("error: out of memory")
        case .notFound: Console.line("error: file not found")
        case .unavailable: Console.line("error: filesystem unavailable")
        }
    }

    private static func noArguments(_ parser: inout ShellParser) -> Bool {
        if parser.next() == nil { return true }
        Console.line("error: command takes no arguments")
        return false
    }

    private static func help() {
        Console.line("help                 show this help")
        Console.line("sh                   start the upstream BusyBox ash shell")
        Console.line("uname                kernel and CPU information")
        Console.line("clear                clear the terminal")
        Console.line("echo TEXT            print text")
        Console.line("uptime               milliseconds since boot")
        Console.line("mem                  heap statistics")
        Console.line("vm / vmtest          page accounting / MMU self-test")
        Console.line("run PATH [ARGS...]   run an EL0 static ELF program")
        Console.line("posixtest            run EL0 POSIX and isolation tests")
        Console.line("processes            list EL0 processes")
        Console.line("vfs                  POSIX filesystem statistics")
        Console.line("ls                   list RAM files")
        Console.line("cat NAME             print a RAM file")
        Console.line("write NAME [TEXT]    create or replace a RAM file")
        Console.line("rm NAME              remove a RAM file")
        Console.line("ps / threads         list threads and timer preemptions")
        Console.line("spawn [MS [COUNT]]   start a demo task (defaults: 500 5)")
        Console.line("burn MS              CPU-bound joinable thread (no yielding)")
        Console.line("join ID              wait for a joinable thread, consume result")
        Console.line("threadtest           test preemption, registers, join, mutex")
        Console.line("kill ID              stop a demo task")
        Console.line("sleep MS             sleep this shell task")
        Console.line("selftest             run kernel checks")
        Console.line("reboot               restart (RAM files are lost)")
        Console.line("shutdown             power off QEMU")
    }

    private static func execute(_ bytes: UnsafePointer<UInt8>, count: Int) {
        var parser = ShellParser(input: ShellSlice(bytes: bytes, count: count))
        guard let command = parser.next() else { return }

        if command.equals("help") {
            if noArguments(&parser) { help() }
        } else if command.equals("sh") {
            if !noArguments(&parser) { return }
            let text: StaticString = "/bin/sh -i"
            _ = ProcessManager.run(command: text.utf8Start, count: text.utf8CodeUnitCount, interactive: true)
        } else if command.equals("uname") {
            if !noArguments(&parser) { return }
            Console.line("Kamome 0.5 / Embedded Swift / aarch64 / QEMU virt")
            let irq = arch_irq_save()
            Console.write("Exception level: EL")
            Console.decimal(arch_exception_level())
            Console.put(10)
            arch_irq_restore(irq)
        } else if command.equals("clear") {
            if noArguments(&parser) { Console.write("\u{1b}[2J\u{1b}[H") }
        } else if command.equals("echo") {
            let text = parser.remainder()
            Console.write(text.bytes, count: text.count)
            Console.put(10)
        } else if command.equals("uptime") {
            if !noArguments(&parser) { return }
            let irq = arch_irq_save()
            Console.write("uptime: ")
            Console.decimal(Clock.milliseconds())
            Console.line(" ms")
            arch_irq_restore(irq)
        } else if command.equals("mem") {
            if noArguments(&parser) { Heap.report() }
        } else if command.equals("vm") {
            if noArguments(&parser) { VirtualMemory.report() }
        } else if command.equals("vmtest") {
            if !noArguments(&parser) { return }
            Console.line(VirtualMemory.selfTest() ? "VMTEST PASS" : "VMTEST FAIL")
            VirtualMemory.report()
        } else if command.equals("processes") {
            if noArguments(&parser) { ProcessManager.report() }
        } else if command.equals("vfs") {
            if noArguments(&parser) { POSIXVFS.report() }
        } else if command.equals("run") {
            let commandLine = parser.remainder()
            if commandLine.count == 0 { Console.line("usage: run PATH [ARGS...]"); return }
            let status = ProcessManager.run(command: commandLine.bytes, count: commandLine.count)
            if status < 0 {
                Console.write("run: errno="); Console.decimal(UInt64(-Int64(status))); Console.put(10)
            }
        } else if command.equals("posixtest") {
            if !noArguments(&parser) { return }
            let path: StaticString = "/bin/posix-test"
            let status = ProcessManager.run(command: path.utf8Start, count: path.utf8CodeUnitCount)
            Console.line(status == 0 ? "POSIXTEST PASS" : "POSIXTEST FAIL")
        } else if command.equals("ls") {
            if noArguments(&parser) { RAMFS.list() }
        } else if command.equals("cat") {
            guard let name = parser.next(), parser.next() == nil else {
                Console.line("usage: cat NAME")
                return
            }
            fileError(RAMFS.cat(name: name.bytes, count: name.count))
        } else if command.equals("write") {
            guard let name = parser.next() else {
                Console.line("usage: write NAME [TEXT]")
                return
            }
            let text = parser.remainder()
            let result = RAMFS.write(name: name.bytes, nameCount: name.count,
                                     bytes: text.bytes, count: text.count)
            if case .ok = result {
                let irq = arch_irq_save()
                Console.write("wrote ")
                Console.decimal(UInt64(text.count))
                Console.line(" bytes")
                arch_irq_restore(irq)
            } else { fileError(result) }
        } else if command.equals("rm") {
            guard let name = parser.next(), parser.next() == nil else {
                Console.line("usage: rm NAME")
                return
            }
            let result = RAMFS.remove(name: name.bytes, count: name.count)
            if case .ok = result { Console.line("removed") }
            else { fileError(result) }
        } else if command.equals("ps") || command.equals("threads") {
            if noArguments(&parser) { Scheduler.report() }
        } else if command.equals("burn") {
            guard let argument = parser.next(), let duration = argument.unsigned(),
                  duration >= 1, duration <= 60000, parser.next() == nil else {
                Console.line("usage: burn MS (1...60000)")
                return
            }
            if let id = Scheduler.spawnBurn(milliseconds: duration) {
                let irq = arch_irq_save()
                Console.write("spawned thread "); Console.decimal(UInt64(id)); Console.put(10)
                arch_irq_restore(irq)
            } else { Console.line("error: cannot create thread (join completed threads)") }
        } else if command.equals("join") {
            guard let argument = parser.next(), let id = argument.unsigned(), id <= UInt64(Int.max),
                  parser.next() == nil else { Console.line("usage: join ID"); return }
            if let code = Thread.join(Int(id)) {
                let irq = arch_irq_save()
                Console.write("joined thread "); Console.decimal(id); Console.write(" exit=")
                if code < 0 { Console.put(45); Console.decimal(UInt64(-Int64(code))) }
                else { Console.decimal(UInt64(code)) }
                Console.put(10)
                arch_irq_restore(irq)
            } else { Console.line("error: thread not joinable, already joined, or invalid join") }
        } else if command.equals("threadtest") {
            if !noArguments(&parser) { return }
            Console.line(ThreadChecks.run() ? "THREADTEST PASS" : "THREADTEST FAIL")
        } else if command.equals("spawn") {
            var milliseconds: UInt64 = 500
            var repetitions: UInt64 = 5
            if let argument = parser.next() {
                guard let value = argument.unsigned() else {
                    Console.line("usage: spawn [MS [COUNT]]")
                    return
                }
                milliseconds = value
                if let argument = parser.next() {
                    guard let value = argument.unsigned() else {
                        Console.line("usage: spawn [MS [COUNT]]")
                        return
                    }
                    repetitions = value
                }
            }
            if parser.next() != nil || milliseconds < 1 || milliseconds > 60_000
                || repetitions < 1 || repetitions > 1_000 {
                Console.line("error: MS must be 1...60000 and COUNT 1...1000")
                return
            }
            if let id = Scheduler.spawnDemo(periodMilliseconds: milliseconds, count: repetitions) {
                let irq = arch_irq_save()
                Console.write("spawned task ")
                Console.decimal(UInt64(id))
                Console.put(10)
                arch_irq_restore(irq)
            } else { Console.line("error: cannot create task (task limit or out of memory)") }
        } else if command.equals("kill") {
            guard let argument = parser.next(), let id = argument.unsigned(),
                  id <= UInt64(Int.max), parser.next() == nil else {
                Console.line("usage: kill ID")
                return
            }
            if Scheduler.kill(id: Int(id)) {
                let irq = arch_irq_save()
                Console.write("killed task ")
                Console.decimal(id)
                Console.put(10)
                arch_irq_restore(irq)
            } else { Console.line("error: task not found or protected") }
        } else if command.equals("sleep") {
            guard let argument = parser.next(), let milliseconds = argument.unsigned(),
                  milliseconds <= 86_400_000, parser.next() == nil else {
                Console.line("usage: sleep MS (0...86400000)")
                return
            }
            Scheduler.sleep(milliseconds: milliseconds)
        } else if command.equals("selftest") {
            if !noArguments(&parser) { return }
            Console.line(kernelSelfTest() ? "selftest: PASS" : "selftest: FAIL")
        } else if command.equals("reboot") {
            if !noArguments(&parser) { return }
            Console.line("rebooting")
            arch_reboot()
        } else if command.equals("shutdown") {
            if !noArguments(&parser) { return }
            Console.line("shutting down")
            arch_poweroff()
        } else {
            Console.line("error: unknown command. Type help.")
        }
    }

    static func run() -> Never {
        guard let storage = Heap.allocate(byteCount: maximumLineBytes, alignment: 16) else {
            Console.line("fatal: cannot allocate shell input buffer")
            while true { Scheduler.sleep(milliseconds: 1000) }
        }
        let buffer = storage.bindMemory(to: UInt8.self, capacity: maximumLineBytes)
        buffer.initialize(repeating: 0, count: maximumLineBytes)
        var length = 0
        var overflow = false
        var suppressLF = false
        var escapeState = 0
        var consumedBytes = 0
        prompt()
        while true {
            // A continuously readable UART must not monopolize this task.
            // This boundary is outside command execution and Console output.
            if consumedBytes >= 32 {
                consumedBytes = 0
                Scheduler.yield()
            }
            guard let byte = Console.read() else {
                consumedBytes = 0
                Scheduler.sleep(milliseconds: 1)
                continue
            }
            consumedBytes += 1
            if suppressLF {
                suppressLF = false
                if byte == 10 { continue }
            }
            if byte == 3 {
                length = 0
                overflow = false
                escapeState = 0
                Console.line("^C")
                consumedBytes = 0
                Scheduler.yield()
                prompt()
                continue
            }
            if byte == 13 || byte == 10 {
                suppressLF = byte == 13
                escapeState = 0
                Console.put(10)
                if overflow { Console.line("error: line too long (max 256 bytes)") }
                else { execute(UnsafePointer(buffer), count: length) }
                length = 0
                overflow = false
                // Let other contexts run and reap stopped tasks before another
                // command can allocate a task stack. Responses stay contiguous.
                consumedBytes = 0
                Scheduler.yield()
                prompt()
                continue
            }
            // Ignore terminal arrow-key and other CSI/SS3 sequences so they
            // cannot accidentally become part of a command name.
            if escapeState == 1 {
                escapeState = (byte == 91 || byte == 79) ? 2 : 0
                continue
            }
            if escapeState == 2 {
                if byte >= 64 && byte <= 126 { escapeState = 0 }
                continue
            }
            if byte == 27 {
                escapeState = 1
                continue
            }
            if overflow { continue }
            if byte == 8 || byte == 127 {
                if length > 0 {
                    length -= 1
                    Console.write("\u{8} \u{8}")
                }
                continue
            }
            if byte < 32 && byte != 9 { continue }
            if length == maximumLineBytes {
                overflow = true
                Console.put(7)
                continue
            }
            let accepted = byte == 9 ? UInt8(32) : byte
            buffer[length] = accepted
            length += 1
            Console.put(accepted)
        }
    }
}
