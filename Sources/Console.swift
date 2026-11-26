// PL011 UART on QEMU's AArch64 virt machine.
// C functions perform volatile register accesses. A Swift pointer load alone
// would not express the device's volatile semantics to the optimizer.
// Public calls preserve the IRQ mask and finish atomically on this single core.
// Callers composing multiple calls into a message must guard that whole message.
enum Console {
    private static let uart: UInt64 = 0x0900_0000

    @inline(__always)
    private static func rawPut(_ byte: UInt8) {
        while (mmio_read32(uart + 0x18) & (1 << 5)) != 0 {}
        mmio_write32(uart, UInt32(byte))
    }

    static func put(_ byte: UInt8) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if byte == 10 { rawPut(13) }
        rawPut(byte)
    }

    static func write(_ text: StaticString) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        text.withUTF8Buffer { buffer in
            var index = 0
            while index < buffer.count {
                put(buffer[index])
                index += 1
            }
        }
    }

    static func write(_ bytes: UnsafePointer<UInt8>, count: Int) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        var index = 0
        while index < count {
            put(bytes[index])
            index += 1
        }
    }

    static func line(_ text: StaticString) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        write(text)
        put(10)
    }

    static func decimal(_ number: UInt64) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        // At most 20 frames for UInt64; no formatting allocation is needed.
        if number >= 10 { decimal(number / 10) }
        put(UInt8(number % 10) + 48)
    }

    static func hex(_ number: UInt64) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        write("0x")
        var shift = 60
        while shift >= 0 {
            let digit = UInt8((number >> UInt64(shift)) & 15)
            put(digit < 10 ? digit + 48 : digit + 87)
            shift -= 4
        }
    }

    static func read() -> UInt8? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if (mmio_read32(uart + 0x18) & (1 << 4)) != 0 { return nil }
        let value = mmio_read32(uart)
        if value & 0x0f00 != 0 {
            // Clear framing/parity/break/overrun errors and discard that byte.
            mmio_write32(uart + 0x04, 0)
            return nil
        }
        return UInt8(truncatingIfNeeded: value)
    }
}
