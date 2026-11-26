// Linux fbdev and evdev ABIs over real virtio hardware. Device nodes are only
// installed when their driver initialized successfully; absent hardware leaves
// the serial-only system unchanged. Existing DAC, nodev and device-cgroup checks
// run before any driver open.
enum GraphicsDevices {
    private static var initialized = false

    static func framebuffer(node: Int) -> Bool {
        guard let info = POSIXVFS.deviceInformation(node: node) else { return false }
        return info.type == 99 && info.major == 29 && info.minor == 0
    }
    static func inputIndex(node: Int) -> Int? {
        guard let info = POSIXVFS.deviceInformation(node: node), info.type == 99,
              info.major == 13, info.minor >= 64, info.minor < 64 + UInt32(VirtioInput.maximumDevices) else { return nil }
        return Int(info.minor - 64)
    }
    private static func install(_ path: StaticString, directory: Bool = false, major: UInt32 = 0, minor: UInt32 = 0) -> Bool {
        let lookup = POSIXVFS.resolve(nil, dirfd: -100, path: path.utf8Start, length: path.utf8CodeUnitCount, followFinalLink: false)
        if lookup.error != 0 || lookup.node >= 0 || lookup.parent < 0 { return false }
        let created = lookup.withFinalName { name in
            POSIXVFS.createNode(parent: lookup.parent, path: name, start: 0, count: lookup.lastLength,
                kind: directory ? 2 : POSIXVFS.deviceKind, permissions: directory ? 0o755 : 0o600)
        }
        if created < 0 { return false }
        if !directory {
            POSIXVFS.nodes![Int(created)].mode = 0o20600
            POSIXVFS.nodes![Int(created)].rdev = DeviceNumbers.encode(major: major, minor: minor)
        }
        return true
    }
    static func initialize() -> Bool {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        if initialized { return true }
        if VirtioGPU.initialize() {
            guard install("/dev/fb0", major: 29) else { return false }
            Console.line("Graphics: virtio-gpu 2D 1024x768 XRGB8888")
        } else if VirtioGPU.detected {
            Console.write("Graphics: virtio-gpu initialization failed "); Console.hex(UInt64(VirtioGPU.failure)); Console.put(10)
        }
        VirtioInput.initialize()
        if VirtioInput.count > 0 {
            guard install("/dev/input", directory: true) else { return false }
            for index in 0..<VirtioInput.count where VirtioInput.available(index) {
                let path: StaticString
                switch index {
                case 0: path = "/dev/input/event0"
                case 1: path = "/dev/input/event1"
                case 2: path = "/dev/input/event2"
                default: path = "/dev/input/event3"
                }
                guard install(path, major: 13, minor: UInt32(64 + index)) else { return false }
            }
            Console.write("Input: virtio event devices="); Console.decimal(UInt64(VirtioInput.count)); Console.put(10)
        }
        initialized = true
        return true
    }
    static func service() {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        VirtioInput.service(); VirtioGPU.service()
    }
    // nil is not this driver's device, zero permits ordinary OFD allocation.
    static func openDevice(node: Int) -> Int64? {
        if framebuffer(node: node) { return VirtioGPU.present ? 0 : -19 }
        if let index = inputIndex(node: node) { return VirtioInput.available(index) ? 0 : -19 }
        return nil
    }
    static func opened(_ open: Int) {
        if POSIXVFS.descriptions![open].flags & POSIXVFS.pathFlag != 0 { return }
        if let index = inputIndex(node: Int(POSIXVFS.descriptions![open].node)) { VirtioInput.opened(index, open: open) }
    }
    static func closed(_ open: Int) {
        if POSIXVFS.descriptions![open].flags & POSIXVFS.pathFlag != 0 { return }
        if let index = inputIndex(node: Int(POSIXVFS.descriptions![open].node)) { VirtioInput.closed(index, open: open) }
    }
    static func read(open: Int, buffer: UnsafeMutableRawPointer, count: Int, offset: Int64?) -> Int64? {
        let node = Int(POSIXVFS.descriptions![open].node)
        if let index = inputIndex(node: node) {
            if offset != nil { return -29 }
            return VirtioInput.read(index, open: open, buffer: buffer, count: count)
        }
        if !framebuffer(node: node) { return nil }
        if !VirtioGPU.present { return -19 }
        let position = offset ?? POSIXVFS.descriptions![open].offset
        if position < 0 { return -22 }
        if position >= Int64(VirtioGPU.byteCount) { return 0 }
        let amount = min(count, VirtioGPU.byteCount - Int(position))
        VirtioGPU.transfer(buffer: buffer, offset: Int(position), count: amount, write: false)
        if offset == nil { POSIXVFS.descriptions![open].offset += Int64(amount) }
        return Int64(amount)
    }
    static func write(open: Int, buffer: UnsafeRawPointer, count: Int, offset: Int64?) -> Int64? {
        let node = Int(POSIXVFS.descriptions![open].node)
        if let index = inputIndex(node: node) {
            if offset != nil { return -29 }
            return VirtioInput.write(index, buffer: buffer, count: count)
        }
        if !framebuffer(node: node) { return nil }
        if !VirtioGPU.present { return -19 }
        let position = offset ?? POSIXVFS.descriptions![open].offset
        if position < 0 { return -22 }
        if position >= Int64(VirtioGPU.byteCount) { return -28 }
        let amount = min(count, VirtioGPU.byteCount - Int(position))
        VirtioGPU.transfer(buffer: UnsafeMutableRawPointer(mutating: buffer), offset: Int(position), count: amount, write: true)
        if offset == nil { POSIXVFS.descriptions![open].offset += Int64(amount) }
        return Int64(amount)
    }
    static func seek(open: Int, offset: Int64, whence: Int32) -> Int64? {
        let node = Int(POSIXVFS.descriptions![open].node)
        if inputIndex(node: node) != nil { return -29 }
        if !framebuffer(node: node) { return nil }
        let base: Int64
        switch whence {
        case 0: base = 0
        case 1: base = POSIXVFS.descriptions![open].offset
        case 2: base = Int64(VirtioGPU.byteCount)
        default: return -22
        }
        let result = base.addingReportingOverflow(offset)
        if result.overflow || result.partialValue < 0 || result.partialValue > Int64(VirtioGPU.byteCount) { return -22 }
        POSIXVFS.descriptions![open].offset = result.partialValue
        return result.partialValue
    }
    static func poll(open: Int) -> UInt32? {
        let node = Int(POSIXVFS.descriptions![open].node)
        if framebuffer(node: node) { return VirtioGPU.present ? 5 : 0x18 }
        if let index = inputIndex(node: node) { VirtioInput.service(); return VirtioInput.poll(index, open: open) }
        return nil
    }
    static func mapFramebuffer(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, root: UInt64,
                               address: UInt64, length: UInt64, protection: Int, offset: UInt64,
                               shared: Bool, fixed: Bool = false, noReplace: Bool = false) -> Int64? {
        guard let open = POSIXVFS.openIndex(context, fd: fd) else { return nil }
        if !framebuffer(node: Int(POSIXVFS.descriptions![open].node)) { return nil }
        if fixed || noReplace { return -95 }
        if !VirtioGPU.present { return -19 }
        let flags = POSIXVFS.descriptions![open].flags
        if flags & POSIXVFS.pathFlag != 0 { return -9 }
        if !shared || offset & 4095 != 0 || length == 0 || length & 4095 != 0
            || offset > UInt64(VirtioGPU.byteCount) || length > UInt64(VirtioGPU.byteCount) - offset { return -22 }
        if protection != 1 && protection != 3 { return -13 }
        let access = flags & POSIXVFS.readWriteMask
        if access == 1 || (protection & 2 != 0 && access != 2) { return -13 }
        return VirtualMemory.mapSharedPages(root: root, address: address,
            pages: UnsafePointer(VirtioGPU.pages!.advanced(by: Int(offset / 4096))), count: Int(length / 4096),
            protection: protection, mayWrite: access == 2, location: Mounts.description(open))
    }
    static func ioctlLayout(_ request: UInt64) -> (input: Int, output: Int)? {
        switch request {
        case 0x4600: return (0, 160)
        case 0x4602: return (0, 80)
        case 0x4601, 0x4606: return (160, 160)
        case 0x4611, 0x40044590: return (0, 0)
        case 0x400445a0: return (4, 0)
        default: break
        }
        if request >> 30 == 2 && (request >> 8) & 255 == 0x45 {
            let nr = request & 255, size = Int((request >> 16) & 0x3fff)
            if size <= 4096 && (nr == 1 || nr == 2 || (nr >= 6 && nr <= 9)
                || nr == 0x18 || nr == 0x19 || nr == 0x1b || (nr >= 0x20 && nr < 0x80)) { return (0, size) }
        }
        return nil
    }
    private static func variable(_ buffer: UnsafeMutableRawPointer) {
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 160)
        for offset in [0, 8] { buffer.storeBytes(of: UInt32(VirtioGPU.width), toByteOffset: offset, as: UInt32.self) }
        for offset in [4, 12] { buffer.storeBytes(of: UInt32(VirtioGPU.height), toByteOffset: offset, as: UInt32.self) }
        buffer.storeBytes(of: UInt32(32), toByteOffset: 24, as: UInt32.self)
        buffer.storeBytes(of: UInt32(16), toByteOffset: 32, as: UInt32.self)
        buffer.storeBytes(of: UInt32(8), toByteOffset: 44, as: UInt32.self)
        for offset in [36, 48, 60] { buffer.storeBytes(of: UInt32(8), toByteOffset: offset, as: UInt32.self) }
        buffer.storeBytes(of: UInt32.max, toByteOffset: 88, as: UInt32.self)
        buffer.storeBytes(of: UInt32.max, toByteOffset: 92, as: UInt32.self)
    }
    static func ioctl(open: Int, request: UInt64, argument: UInt64, buffer: UnsafeMutableRawPointer) -> Int64? {
        let node = Int(POSIXVFS.descriptions![open].node)
        if let index = inputIndex(node: node) { return VirtioInput.ioctl(index, open: open, request: request, argument: argument, buffer: buffer) }
        if !framebuffer(node: node) { return nil }
        if !VirtioGPU.present { return -19 }
        switch request {
        case 0x4600: variable(buffer); return 0
        case 0x4602:
            buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 80)
            let id: StaticString = "Kamome virtio"
            for i in 0..<id.utf8CodeUnitCount { buffer.storeBytes(of: id.utf8Start[i], toByteOffset: i, as: UInt8.self) }
            // Scatter-backed virtual framebuffer: no user-addressable physical
            // aperture. mmap offset zero addresses the first owned RAM page.
            buffer.storeBytes(of: UInt32(VirtioGPU.byteCount), toByteOffset: 24, as: UInt32.self)
            buffer.storeBytes(of: UInt32(2), toByteOffset: 36, as: UInt32.self) // TRUECOLOR
            buffer.storeBytes(of: UInt32(VirtioGPU.stride), toByteOffset: 48, as: UInt32.self)
            return 0
        case 0x4601, 0x4606:
            if POSIXVFS.descriptions![open].flags & POSIXVFS.readWriteMask == 0 { return -13 }
            if buffer.loadUnaligned(as: UInt32.self) != UInt32(VirtioGPU.width)
                || buffer.loadUnaligned(fromByteOffset: 4, as: UInt32.self) != UInt32(VirtioGPU.height)
                || buffer.loadUnaligned(fromByteOffset: 8, as: UInt32.self) != UInt32(VirtioGPU.width)
                || buffer.loadUnaligned(fromByteOffset: 12, as: UInt32.self) != UInt32(VirtioGPU.height)
                || buffer.loadUnaligned(fromByteOffset: 16, as: UInt32.self) != 0
                || buffer.loadUnaligned(fromByteOffset: 20, as: UInt32.self) != 0
                || buffer.loadUnaligned(fromByteOffset: 24, as: UInt32.self) != 32 { return -22 }
            if request == 0x4601 {
                if buffer.loadUnaligned(fromByteOffset: 32, as: UInt32.self) != 16
                    || buffer.loadUnaligned(fromByteOffset: 44, as: UInt32.self) != 8
                    || buffer.loadUnaligned(fromByteOffset: 56, as: UInt32.self) != 0 { return -22 }
                for offset in [36, 48, 60] where buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self) != 8 { return -22 }
                for offset in [28, 40, 52, 64, 68, 72, 76, 80, 132, 136, 140]
                    where buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self) != 0 { return -22 }
            }
            variable(buffer); VirtioGPU.refreshSoon(); return 0
        case 0x4611:
            // The fixed scanout is already enabled. Power blanking is not part
            // of this initial framebuffer backend and is rejected explicitly.
            return argument == 0 ? 0 : -95
        default: return -25
        }
    }
}
