// BSD flock locks belong to open file descriptions. Dup/fork retain a lock;
// the final close drops it with the OFD, including descriptors passed by UNIX
// sockets. Contention returns EAGAIN for the process scheduler to wait/retry.
extension POSIXVFS {
    static func flock(_ context: UnsafeMutablePointer<VFSContext>, fd: Int32, operation: UInt32) -> Int64 {
        let irq = arch_irq_save(); defer { arch_irq_restore(irq) }
        guard let open = openIndex(context, fd: fd) else { return -9 }
        if descriptions![open].flags & pathFlag != 0 { return -9 }
        let command = operation & ~UInt32(4)
        if operation & ~UInt32(15) != 0 || (command != 1 && command != 2 && command != 8) { return -22 }
        let descriptions = descriptions!
        if command == 8 { descriptions[open].fileLock = 0; return 0 }
        if descriptions[open].fileLock == UInt8(command) { return 0 }
        // Linux conversions first release the old lock; an unsuccessful
        // nonblocking upgrade must not retain the former shared ownership.
        descriptions[open].fileLock = 0
        let node = descriptions[open].node
        for i in 0..<maximumOpenDescriptions where i != open && descriptions[i].references > 0 && descriptions[i].node == node {
            if descriptions[i].fileLock != 0 && (command == 2 || descriptions[i].fileLock == 2) { return -11 }
        }
        descriptions[open].fileLock = UInt8(command)
        return 0
    }
}
