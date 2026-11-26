// Linux FUTEX_WAKE_OP combines one atomic 32-bit operation with two wake
// queues. The one-CPU kernel keeps the entire operation IRQ-off, including
// queue selection: no user thread can run between the update and either wake.
// Encoding and legacy edge behavior follow Linux v6.14 kernel/futex/waitwake.c.
enum Futexes {
    static func wakeOperation(root: UInt64, address: UInt64, destination: UInt64,
                              flags: UInt32, wakeFirst: UInt32, wakeSecond: UInt32,
                              encoded: UInt32,
                              wake: (UInt64, UInt64, UInt64) -> Int64) -> Int64 {
        // CLOCK_REALTIME is not supported by WAKE_OP, even for bad addresses.
        if flags & ~UInt32(0x180) != 5 || flags & 0x100 != 0 { return -38 }
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let privateRoot = flags & 0x80 != 0 ? root : 0
        if address & 3 != 0 { return -22 }
        guard VirtualMemory.userAddressValid(address, length: 4) else { return -14 }
        let firstKey: UInt64
        if privateRoot != 0 {
            // get_futex_key(FUTEX_PRIVATE) uses only the address-space identity
            // and virtual address. It does not read the first word or its VMA.
            firstKey = address
        } else {
            guard VirtualMemory.validate(root: root, address: address, length: 4),
                  let physical = VirtualMemory.translate(root: root, address: address) else { return -14 }
            firstKey = physical
        }
        if destination & 3 != 0 { return -22 }
        // A write check is mandatory even for OR 0. In particular, a read-only
        // immutable private alias must never be modified through its EL1 alias.
        guard VirtualMemory.validate(root: root, address: destination, length: 4, write: true),
              let physical = VirtualMemory.translate(root: root, address: destination, write: true),
              let word = UnsafeMutablePointer<UInt32>(bitPattern: UInt(physical)) else { return -14 }
        let secondKey = privateRoot != 0 ? destination : physical
        let operation = (encoded >> 28) & 7
        let comparison = (encoded >> 24) & 15
        let signedOperand = Int32(bitPattern: encoded << 8) >> 20
        let compareOperand = Int32(bitPattern: encoded << 20) >> 20
        var operand = UInt32(bitPattern: signedOperand)
        if encoded & 0x80000000 != 0 {
            // Linux's legacy ABI masks even negative/out-of-range shift counts.
            operand = UInt32(1) << UInt32(signedOperand & 31)
        }
        if operation > 4 { return -38 }
        let previous = word.pointee
        switch operation {
        case 0: word.pointee = operand
        case 1: word.pointee = previous &+ operand
        case 2: word.pointee = previous | operand
        case 3: word.pointee = previous & ~operand
        default: word.pointee = previous ^ operand
        }
        arch_dma_barrier()
        let old = Int32(bitPattern: previous)
        let condition: Bool
        switch comparison {
        case 0: condition = old == compareOperand
        case 1: condition = old != compareOperand
        case 2: condition = old < compareOperand
        case 3: condition = old <= compareOperand
        case 4: condition = old > compareOperand
        case 5: condition = old >= compareOperand
        // Linux checks the comparison after the atomic store. ENOSYS here
        // leaves that store intact, but does not wake either queue.
        default: return -38
        }
        // These are signed int arguments in the legacy Linux syscall. Its
        // post-increment loop attempts one wake for zero/negative limits too.
        let first = Int32(bitPattern: wakeFirst), second = Int32(bitPattern: wakeSecond)
        var count = wake(firstKey, first > 0 ? UInt64(first) : 1, privateRoot)
        if condition { count += wake(secondKey, second > 0 ? UInt64(second) : 1, privateRoot) }
        return count
    }
}
