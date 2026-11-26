// Linux AArch64 signal ABI, implemented over the kernel's 800-byte EL0 frame.
// ABI references: Linux arch/arm64/include/uapi/asm/{ucontext,sigcontext}.h and
// arch/arm64/kernel/signal.c. This is a separate implementation, not copied code.
// Standard signals coalesce. Each task and process has its own pending queue.
struct SignalAction {
    var handler: UInt64 = 0
    var flags: UInt64 = 0
    var restorer: UInt64 = 0
    var mask: UInt64 = 0
}

struct SignalInformation {
    var code: Int32 = 0
    var sender: Int32 = 0
    var senderUID: UInt32 = 0
    var status: Int32 = 0
    var recipient: Int32 = 0 // Internal claim for a shared signal waking one task.
    var address: UInt64 = 0
    var value: UInt64 = 0
}

struct QueuedSignal {
    var signal: Int32 = 0
    var information = SignalInformation()
}

struct SignalActions {
    var references: Int
    var actions: UnsafeMutablePointer<SignalAction>
}

struct SignalState {
    var table: UnsafeMutablePointer<SignalActions>
    var actions: UnsafeMutablePointer<SignalAction> { table.pointee.actions }
    var information: UnsafeMutablePointer<SignalInformation>
    var realtime: UnsafeMutablePointer<QueuedSignal>
    var scratch: UnsafeMutableRawPointer
    var blocked: UInt64 = 0
    var pendingBits: UInt64 = 0
    var savedMask: UInt64 = 0
    var suspendActive = false
    var realtimeCount = 0
    var altAddress: UInt64 = 0
    var altSize: UInt64 = 0
    var altDisabled = true
}

enum SignalDelivery {
    case none, handler, terminate(Int32), stop(Int32)
}

enum Signals {
    static let timerCode: Int32 = -2
    static let trampolineAddress: UInt64 = 0x10FFF0000
    private static let signalCount = 64
    private static let realtimeCapacity = 32
    private static let frameSize = 4688
    private static let totalFrameSize = 4704
    private static let contextOffset = 304
    private static let registersOffset = 312
    private static let fpsimdOffset = 592
    private static let fpsimdMagic: UInt32 = 0x46508001
    private static let unblockable: UInt64 = (1 << 8) | (1 << 18) // SIGKILL/SIGSTOP.
    private static let stopSet: UInt64 = (1 << 18) | (1 << 19) | (1 << 20) | (1 << 21)
    private static let saNoChildStop: UInt64 = 1
    private static let saNoChildWait: UInt64 = 2
    private static let saSiginfo: UInt64 = 4
    private static let saRestorer: UInt64 = 0x04000000
    private static let saOnStack: UInt64 = 0x08000000
    private static let saRestart: UInt64 = 0x10000000
    private static let saNodefer: UInt64 = 0x40000000
    private static let saResetHand: UInt64 = 0x80000000
    private static let supportedFlags: UInt64 = 0xDC000007

    private static func align16(_ value: Int) -> Int { (value + 15) & ~15 }
    private static func bit(_ signal: Int32) -> UInt64 { UInt64(1) << UInt64(signal - 1) }
    private static func frame(_ address: UInt64) -> UnsafeMutableRawPointer {
        UnsafeMutableRawPointer(bitPattern: UInt(address))!
    }
    private static func defaultsToIgnore(_ signal: Int32) -> Bool {
        signal == 17 || signal == 18 || signal == 23 || signal == 28
    }
    private static func defaultsToStop(_ signal: Int32) -> Bool {
        signal >= 19 && signal <= 22
    }
    private static func ignored(_ action: SignalAction, _ signal: Int32) -> Bool {
        action.handler == 1 || (action.handler == 0 && defaultsToIgnore(signal))
    }

    static func create(sharingActions: UnsafeMutablePointer<SignalActions>? = nil) -> UnsafeMutablePointer<SignalState>? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let informationStart = align16(MemoryLayout<SignalState>.stride)
        let queueStart = align16(informationStart + signalCount * MemoryLayout<SignalInformation>.stride)
        let scratchStart = align16(queueStart + realtimeCapacity * MemoryLayout<QueuedSignal>.stride)
        guard let storage = Heap.allocate(byteCount: scratchStart + totalFrameSize, alignment: 16) else { return nil }
        let table: UnsafeMutablePointer<SignalActions>
        if let sharingActions {
            table = sharingActions
            table.pointee.references += 1
        } else {
            let actionStart = align16(MemoryLayout<SignalActions>.stride)
            guard let allocation = Heap.allocate(byteCount: actionStart + signalCount * MemoryLayout<SignalAction>.stride, alignment: 16) else {
                Heap.deallocate(storage)
                return nil
            }
            let actions = allocation.advanced(by: actionStart).bindMemory(to: SignalAction.self, capacity: signalCount)
            actions.initialize(repeating: SignalAction(), count: signalCount)
            table = allocation.bindMemory(to: SignalActions.self, capacity: 1)
            table.initialize(to: SignalActions(references: 1, actions: actions))
        }
        let information = storage.advanced(by: informationStart).bindMemory(to: SignalInformation.self, capacity: signalCount)
        information.initialize(repeating: SignalInformation(), count: signalCount)
        let realtime = storage.advanced(by: queueStart).bindMemory(to: QueuedSignal.self, capacity: realtimeCapacity)
        realtime.initialize(repeating: QueuedSignal(), count: realtimeCapacity)
        let state = storage.bindMemory(to: SignalState.self, capacity: 1)
        state.initialize(to: SignalState(table: table, information: information,
            realtime: realtime, scratch: storage.advanced(by: scratchStart)))
        return state
    }

    static func clone(_ source: UnsafeMutablePointer<SignalState>) -> UnsafeMutablePointer<SignalState>? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let result = create() else { return nil }
        for i in 0..<signalCount { result.pointee.actions[i] = source.pointee.actions[i] }
        result.pointee.blocked = source.pointee.blocked
        result.pointee.altAddress = source.pointee.altAddress
        result.pointee.altSize = source.pointee.altSize
        result.pointee.altDisabled = source.pointee.altDisabled
        // Pending signals and an in-progress sigsuspend are not inherited.
        return result
    }

    static func cloneThread(_ source: UnsafeMutablePointer<SignalState>) -> UnsafeMutablePointer<SignalState>? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let result = create(sharingActions: source.pointee.table) else { return nil }
        result.pointee.blocked = source.pointee.blocked
        // CLONE_VM threads inherit the mask, but not pending signals or altstack.
        return result
    }

    static func resetExec(_ state: UnsafeMutablePointer<SignalState>) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        for i in 0..<signalCount {
            state.pointee.actions[i] = SignalAction(handler: state.pointee.actions[i].handler == 1 ? 1 : 0)
        }
        state.pointee.suspendActive = false
        state.pointee.altAddress = 0
        state.pointee.altSize = 0
        state.pointee.altDisabled = true
        // exec preserves the blocked mask and pending signals.
    }

    static func destroy(_ state: UnsafeMutablePointer<SignalState>) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        let table = state.pointee.table
        table.pointee.references -= 1
        if table.pointee.references == 0 {
            table.pointee.actions.deinitialize(count: signalCount)
            table.deinitialize(count: 1)
            Heap.deallocate(UnsafeMutableRawPointer(table))
        }
        state.pointee.information.deinitialize(count: signalCount)
        state.pointee.realtime.deinitialize(count: realtimeCapacity)
        state.deinitialize(count: 1)
        Heap.deallocate(UnsafeMutableRawPointer(state))
    }

    static func prepareImage(root: UInt64) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard VirtualMemory.map(root: root, address: trampolineAddress, length: 4096, protection: 5) else { return false }
        // mov x8,#139; svc #0; brk #0. The trampoline is RX, never on the stack.
        var instructions: (UInt32, UInt32, UInt32) = (0xD2801168, 0xD4000001, 0xD4200000)
        let result = withUnsafeBytes(of: &instructions) {
            VirtualMemory.load(root: root, kernel: $0.baseAddress!, user: trampolineAddress, count: 12)
        }
        if !result { _ = VirtualMemory.unmap(root: root, address: trampolineAddress, length: 4096) }
        return result
    }

    static func discard(_ state: UnsafeMutablePointer<SignalState>, _ signal: Int32) {
        if state.pointee.pendingBits & bit(signal) == 0 { return }
        state.pointee.pendingBits &= ~bit(signal)
        if signal < 32 {
            let information = state.pointee.information[Int(signal - 1)]
            if information.code == timerCode { _ = POSIXTimers.consume(id: information.sender, delivery: false) }
            return
        }
        var destination = 0
        for i in 0..<state.pointee.realtimeCount {
            let entry = state.pointee.realtime[i]
            if entry.signal != signal {
                state.pointee.realtime[destination] = entry
                destination += 1
            } else if entry.information.code == timerCode {
                _ = POSIXTimers.consume(id: entry.information.sender, delivery: false)
            }
        }
        state.pointee.realtimeCount = destination
    }

    static func removeTimer(_ state: UnsafeMutablePointer<SignalState>, signal: Int32, id: Int32) {
        if state.pointee.pendingBits & bit(signal) == 0 { return }
        if signal < 32 {
            let information = state.pointee.information[Int(signal - 1)]
            if information.code == timerCode && information.sender == id {
                state.pointee.pendingBits &= ~bit(signal)
            }
            return
        }
        var destination = 0
        var stillPending = false
        for i in 0..<state.pointee.realtimeCount {
            let entry = state.pointee.realtime[i]
            if entry.signal == signal && entry.information.code == timerCode && entry.information.sender == id { continue }
            stillPending = stillPending || entry.signal == signal
            state.pointee.realtime[destination] = entry
            destination += 1
        }
        state.pointee.realtimeCount = destination
        if !stillPending { state.pointee.pendingBits &= ~bit(signal) }
    }

    static func action(_ process: UnsafeMutablePointer<UserProcess>, signal: Int32,
                       actionAddress: UInt64, oldAddress: UInt64, size: UInt64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard signal >= 1, signal <= 64, size == 8, let state = process.pointee.signals else { return -22 }
        if actionAddress != 0 && (signal == 9 || signal == 19) { return -22 }
        var replacement = SignalAction()
        if actionAddress != 0 {
            let okay = withUnsafeMutableBytes(of: &replacement) {
                VirtualMemory.copyIn(root: process.pointee.root, user: actionAddress, kernel: $0.baseAddress!, count: 32)
            }
            if !okay { return -14 }
            replacement.flags &= supportedFlags
            replacement.mask &= ~unblockable
        }
        if oldAddress != 0 {
            var old = state.pointee.actions[Int(signal - 1)]
            let okay = withUnsafeBytes(of: &old) {
                VirtualMemory.copyOut(root: process.pointee.root, kernel: $0.baseAddress!, user: oldAddress, count: 32)
            }
            if !okay { return -14 }
        }
        if actionAddress != 0 {
            state.pointee.actions[Int(signal - 1)] = replacement
            if ignored(replacement, signal) { ProcessManager.discardPending(tgid: process.pointee.tgid, signal: signal) }
        }
        return 0
    }

    static func mask(_ process: UnsafeMutablePointer<UserProcess>, how: Int32,
                     setAddress: UInt64, oldAddress: UInt64, size: UInt64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard size == 8, let state = process.pointee.signals else { return -22 }
        var replacement = state.pointee.blocked
        if setAddress != 0 {
            guard how >= 0, how <= 2 else { return -22 }
            guard let requested = UserMemory.readWord(root: process.pointee.root, address: setAddress) else { return -14 }
            if how == 0 { replacement |= requested }
            else if how == 1 { replacement &= ~requested }
            else { replacement = requested }
            replacement &= ~unblockable
        }
        if oldAddress != 0 && !UserMemory.writeWord(root: process.pointee.root, address: oldAddress, value: state.pointee.blocked) { return -14 }
        if setAddress != 0 { state.pointee.blocked = replacement }
        return 0
    }

    static func pending(_ process: UnsafeMutablePointer<UserProcess>, address: UInt64, size: UInt64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard size == 8, let state = process.pointee.signals else { return -22 }
        let pending = (state.pointee.pendingBits | (process.pointee.shared?.pointee.signals?.pointee.pendingBits ?? 0)) & state.pointee.blocked
        return UserMemory.writeWord(root: process.pointee.root, address: address, value: pending) ? 0 : -14
    }

    static func suspend(_ process: UnsafeMutablePointer<UserProcess>, maskAddress: UInt64, size: UInt64) -> Int64? {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if maskAddress == 0 { return size == 8 ? -14 : -22 }
        let result = beginWaitMask(process, address: maskAddress, size: size)
        if result < 0 { return result }
        ProcessManager.block(process, kind: .signalSuspend)
        return nil
    }

    // ppoll/sigsuspend retain this scope until normal completion or signal-frame
    // creation. A caught handler sees the temporary mask; its ucontext contains
    // savedMask so sigreturn restores the mask preceding the blocking operation.
    static func beginWaitMask(_ process: UnsafeMutablePointer<UserProcess>, address: UInt64, size: UInt64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        if address == 0 { return 0 }
        guard size == 8, let state = process.pointee.signals else { return -22 }
        if state.pointee.suspendActive { return -16 }
        guard let requested = UserMemory.readWord(root: process.pointee.root, address: address) else { return -14 }
        state.pointee.savedMask = state.pointee.blocked
        state.pointee.blocked = requested & ~unblockable
        state.pointee.suspendActive = true
        return 0
    }

    static func endWaitMask(_ process: UnsafeMutablePointer<UserProcess>) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let state = process.pointee.signals, state.pointee.suspendActive else { return }
        state.pointee.blocked = state.pointee.savedMask & ~unblockable
        state.pointee.suspendActive = false
    }

    static func queue(_ process: UnsafeMutablePointer<UserProcess>, signal: Int32,
                      sender: Int32 = 0, code: Int32 = 0, status: Int32 = 0,
                      faultAddress: UInt64 = 0, value: UInt64 = 0) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard signal >= 1, signal <= 64 else { return -22 }
        guard process.pointee.state == 1 || process.pointee.state == 3,
              let state = process.pointee.signals else { return -3 }
        ProcessManager.signalGenerated(process, signal: signal)
        return enqueue(state, signal: signal, sender: sender, code: code, status: status,
            faultAddress: faultAddress, value: value, recipientNamespace: process.pointee.namespaces.activePID)
    }

    static func queueProcess(_ process: UnsafeMutablePointer<UserProcess>, signal: Int32,
                             sender: Int32 = 0, code: Int32 = 0, status: Int32 = 0,
                             faultAddress: UInt64 = 0, value: UInt64 = 0, senderUID: UInt32? = nil) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard signal >= 1, signal <= 64 else { return -22 }
        guard process.pointee.state == 1 || process.pointee.state == 3,
              let state = process.pointee.shared?.pointee.signals else { return -3 }
        ProcessManager.signalGenerated(process, signal: signal)
        return enqueue(state, signal: signal, sender: sender, code: code, status: status,
            faultAddress: faultAddress, value: value, recipientNamespace: process.pointee.namespaces.activePID, senderUID: senderUID)
    }

    private static func enqueue(_ state: UnsafeMutablePointer<SignalState>, signal: Int32,
                                sender: Int32, code: Int32, status: Int32,
                                faultAddress: UInt64, value: UInt64, recipientNamespace: Int32, senderUID: UInt32? = nil) -> Int64 {
        if ignored(state.pointee.actions[Int(signal - 1)], signal) { return 0 }
        let senderUID = senderUID ?? (sender == 0 ? 0 : (ProcessManager.lookupProcess(sender)?.pointee.credentials.realUID
            ?? ProcessManager.lookup(sender)?.pointee.credentials.realUID ?? 0))
        let visibleSender = Namespaces.visibleID(global: sender, in: recipientNamespace)
        let information = SignalInformation(code: code, sender: visibleSender, senderUID: senderUID,
            status: status, address: faultAddress, value: value)
        return enqueueInformation(state, signal: signal, information: information)
    }

    static func queueTimer(_ process: UnsafeMutablePointer<UserProcess>, state: UnsafeMutablePointer<SignalState>,
                           signal: Int32, id: Int32, value: UInt64) -> Int64 {
        ProcessManager.signalGenerated(process, signal: signal)
        if ignored(state.pointee.actions[Int(signal - 1)], signal) { return 1 }
        if signal < 32 && state.pointee.pendingBits & bit(signal) != 0 { return -11 }
        return enqueueInformation(state, signal: signal, information: SignalInformation(code: timerCode, sender: id, value: value))
    }

    private static func enqueueInformation(_ state: UnsafeMutablePointer<SignalState>, signal: Int32,
                                           information: SignalInformation) -> Int64 {
        if signal >= 32 {
            if state.pointee.realtimeCount == realtimeCapacity { return -11 }
            state.pointee.realtime[state.pointee.realtimeCount] = QueuedSignal(signal: signal, information: information)
            state.pointee.realtimeCount += 1
        } else if state.pointee.pendingBits & bit(signal) == 0 {
            state.pointee.information[Int(signal - 1)] = information
        }
        state.pointee.pendingBits |= bit(signal)
        return 0
    }

    static func queueFault(_ process: UnsafeMutablePointer<UserProcess>, signal: Int32,
                           faultAddress: UInt64, code: Int32 = 1) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard signal >= 1, signal <= 64, let state = process.pointee.signals,
              state.pointee.blocked & bit(signal) == 0,
              state.pointee.actions[Int(signal - 1)].handler > 1 else { return false }
        return queue(process, signal: signal, code: code, faultAddress: faultAddress) == 0
    }

    static func discardsChildren(_ process: UnsafeMutablePointer<UserProcess>) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let state = process.pointee.signals else { return false }
        let action = state.pointee.actions[16]
        return action.handler == 1 || action.flags & saNoChildWait != 0
    }

    static func childEvent(_ process: UnsafeMutablePointer<UserProcess>, pid: Int32, status: Int32, code: Int32) {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let state = process.pointee.signals else { return }
        if (code == 5 || code == 6) && state.pointee.actions[16].flags & saNoChildStop != 0 { return }
        _ = queueProcess(process, signal: 17, sender: pid, code: code, status: status)
    }

    private static func next(_ process: UnsafeMutablePointer<UserProcess>) -> (Int32, UnsafeMutablePointer<SignalState>)? {
        guard let state = process.pointee.signals else { return nil }
        let shared = process.pointee.shared?.pointee.signals
        var sharedBits = shared?.pointee.pendingBits ?? 0
        if let shared, sharedBits != 0 {
            for signal: Int32 in 1...64 where sharedBits & bit(signal) != 0 {
                let recipient = claimedRecipient(shared, signal: signal)
                if recipient != 0 && recipient != process.pointee.pid { sharedBits &= ~bit(signal) }
            }
        }
        let available = (state.pointee.pendingBits | sharedBits) & ~state.pointee.blocked
        if available == 0 { return nil }
        // A stream of caught SA_NODEFER signals must not defer forced actions.
        let forced: Int32 = available & bit(9) != 0 ? 9 : (available & bit(19) != 0 ? 19 : 0)
        for signal: Int32 in 1...64 where (forced == 0 || forced == signal) && available & bit(signal) != 0 {
            return (signal, state.pointee.pendingBits & bit(signal) != 0 ? state : shared!)
        }
        return nil
    }

    private static func claimedRecipient(_ state: UnsafeMutablePointer<SignalState>, signal: Int32) -> Int32 {
        if signal < 32 { return state.pointee.information[Int(signal - 1)].recipient }
        for i in 0..<state.pointee.realtimeCount where state.pointee.realtime[i].signal == signal {
            return state.pointee.realtime[i].information.recipient
        }
        return 0
    }

    private static func claim(_ state: UnsafeMutablePointer<SignalState>, signal: Int32, tid: Int32) {
        if signal < 32 { state.pointee.information[Int(signal - 1)].recipient = tid; return }
        for i in 0..<state.pointee.realtimeCount where state.pointee.realtime[i].signal == signal {
            state.pointee.realtime[i].information.recipient = tid
            return
        }
    }

    static func releaseClaims(_ process: UnsafeMutablePointer<UserProcess>) {
        guard let state = process.pointee.shared?.pointee.signals else { return }
        let tid = process.pointee.pid
        for i in 0..<signalCount where state.pointee.information[i].recipient == tid {
            state.pointee.information[i].recipient = 0
        }
        for i in 0..<state.pointee.realtimeCount where state.pointee.realtime[i].information.recipient == tid {
            state.pointee.realtime[i].information.recipient = 0
        }
    }

    // A zero-time pselect/ppoll/epoll wait must still deliver a signal made
    // eligible by its temporary mask. Do this before restoring the old mask or
    // consuming ready events; the normal continuation path builds the handler
    // frame with savedMask and returns EINTR.
    static func hasDeliverable(_ process: UnsafeMutablePointer<UserProcess>) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let state = process.pointee.signals else { return false }
        while let (signal, pendingState) = next(process) {
            if ignored(state.pointee.actions[Int(signal - 1)], signal) { discard(pendingState, signal); continue }
            return true
        }
        return false
    }

    private static func take(_ state: UnsafeMutablePointer<SignalState>, _ signal: Int32) -> SignalInformation {
        if signal < 32 {
            state.pointee.pendingBits &= ~bit(signal)
            var information = state.pointee.information[Int(signal - 1)]
            if information.code == timerCode { information.status = POSIXTimers.consume(id: information.sender, delivery: true) }
            return information
        }
        var result = SignalInformation()
        var found = false
        var again = false
        var destination = 0
        for i in 0..<state.pointee.realtimeCount {
            let entry = state.pointee.realtime[i]
            if entry.signal == signal && !found { result = entry.information; found = true }
            else {
                if entry.signal == signal { again = true }
                state.pointee.realtime[destination] = entry
                destination += 1
            }
        }
        state.pointee.realtimeCount = destination
        if !again { state.pointee.pendingBits &= ~bit(signal) }
        if result.code == timerCode { result.status = POSIXTimers.consume(id: result.sender, delivery: true) }
        return result
    }

    // The caller skips further pending-I/O polling when this returns true.
    static func interruptBlocked(_ process: UnsafeMutablePointer<UserProcess>) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard process.pointee.state == 1, process.pointee.pending != .none,
              process.pointee.pending != .vfork, let state = process.pointee.signals else { return false }
        while let (signal, pendingState) = next(process) {
            let action = state.pointee.actions[Int(signal - 1)]
            if ignored(action, signal) { discard(pendingState, signal); continue }
            if action.handler == 0 {
                // Default stop preserves the blocked operation for SIGCONT.
                // Fatal defaults will dispose of it when the process is ended.
                Scheduler.wakeUser(thread: process.pointee.thread)
                return true
            }
            if pendingState == process.pointee.shared?.pointee.signals {
                // poll visits every blocked task before choosing a runnable
                // one. Reserve this shared signal now so only one syscall is
                // interrupted; delivery still consumes it in prepareReturn.
                claim(pendingState, signal: signal, tid: process.pointee.pid)
            }
            let saved = frame(process.pointee.frame)
            let kind = process.pointee.pending
            let restartable = kind == .read || kind == .write || kind == .readVector || kind == .writeVector || kind == .wait || kind == .waitId || kind == .flock || kind == .open || kind == .mqSend || kind == .mqReceive || kind == .recordLock
            let pc = saved.load(fromByteOffset: 248, as: UInt64.self)
            if restartable && action.flags & saRestart != 0 && pc >= 4 {
                // x0..x5/x8 still hold the blocked syscall's original arguments.
                saved.storeBytes(of: pc - 4, toByteOffset: 248, as: UInt64.self)
            } else {
                ProcessManager.setResult(process, -4)
                if kind == .sleep && process.pointee.argument0 != 0 {
                    let now = Clock.milliseconds()
                    let remaining = process.pointee.deadline > now ? process.pointee.deadline - now : 0
                    var time: (UInt64, UInt64) = (remaining / 1000, remaining % 1000 * 1000000)
                    let copied = withUnsafeBytes(of: &time) {
                        VirtualMemory.copyOut(root: process.pointee.root, kernel: $0.baseAddress!, user: process.pointee.argument0, count: 16)
                    }
                    if !copied { ProcessManager.setResult(process, -14) }
                }
            }
            ProcessManager.cancelPendingResources(process)
            process.pointee.pending = .none
            Scheduler.wakeUser(thread: process.pointee.thread)
            return true
        }
        // SIGCONT may cancel a queued default stop after it woke this task but
        // before it was selected. Keep its unfinished syscall blocked until
        // normal poll completes it or a catchable signal interrupts it.
        Scheduler.blockUser(thread: process.pointee.thread)
        return false
    }

    private static func onAltStack(_ state: UnsafeMutablePointer<SignalState>, _ stack: UInt64) -> Bool {
        !state.pointee.altDisabled && stack >= state.pointee.altAddress
            && stack - state.pointee.altAddress < state.pointee.altSize
    }

    private static func validAlt(root: UInt64, address: UInt64, size: UInt64, flags: UInt32,
                                 restoring: Bool) -> Bool {
        if flags & ~(restoring ? UInt32(3) : UInt32(2)) != 0 { return false }
        if flags & 2 != 0 { return true }
        return size >= 5120 && VirtualMemory.validate(root: root, address: address, length: size, write: true)
    }

    static func altstack(_ process: UnsafeMutablePointer<UserProcess>, newAddress: UInt64, oldAddress: UInt64) -> Int64 {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let state = process.pointee.signals else { return -22 }
        let stack = frame(process.pointee.frame).load(fromByteOffset: 280, as: UInt64.self)
        var replacement: (UInt64, UInt64, UInt64) = (0, 0, 0)
        if newAddress != 0 {
            if onAltStack(state, stack) { return -1 }
            let copied = withUnsafeMutableBytes(of: &replacement) {
                VirtualMemory.copyIn(root: process.pointee.root, user: newAddress, kernel: $0.baseAddress!, count: 24)
            }
            if !copied { return -14 }
            let flags = UInt32(truncatingIfNeeded: replacement.1)
            if flags & ~UInt32(2) != 0 { return -22 }
            if flags & 2 == 0 && replacement.2 < 5120 { return -12 }
            if !validAlt(root: process.pointee.root, address: replacement.0, size: replacement.2, flags: flags, restoring: false) { return -14 }
        }
        if oldAddress != 0 {
            var old: (UInt64, UInt64, UInt64) = (state.pointee.altAddress,
                state.pointee.altDisabled ? 2 : (onAltStack(state, stack) ? 1 : 0), state.pointee.altSize)
            let copied = withUnsafeBytes(of: &old) {
                VirtualMemory.copyOut(root: process.pointee.root, kernel: $0.baseAddress!, user: oldAddress, count: 24)
            }
            if !copied { return -14 }
        }
        if newAddress != 0 {
            state.pointee.altDisabled = replacement.1 & 2 != 0
            state.pointee.altAddress = state.pointee.altDisabled ? 0 : replacement.0
            state.pointee.altSize = state.pointee.altDisabled ? 0 : replacement.2
        }
        return 0
    }

    static func prepareReturn(_ process: UnsafeMutablePointer<UserProcess>, frame address: UInt64) -> SignalDelivery {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard process.pointee.state == 1, let state = process.pointee.signals else { return .none }
        while let (signal, pendingState) = next(process) {
            let action = state.pointee.actions[Int(signal - 1)]
            let information = take(pendingState, signal)
            if ignored(action, signal) { continue }
            if action.handler == 0 { return defaultsToStop(signal) ? .stop(signal) : .terminate(signal) }
            let saved = frame(address)
            let restorer = action.flags & saRestorer != 0 ? action.restorer : trampolineAddress
            guard action.handler & 3 == 0, restorer & 3 == 0,
                  VirtualMemory.validateExecutable(root: process.pointee.root, address: action.handler),
                  VirtualMemory.validateExecutable(root: process.pointee.root, address: restorer) else { return .terminate(11) }
            let oldStack = saved.load(fromByteOffset: 280, as: UInt64.self)
            var top = oldStack
            let useAlt = action.flags & saOnStack != 0 && !state.pointee.altDisabled
            if useAlt && !onAltStack(state, oldStack) { top = state.pointee.altAddress + state.pointee.altSize }
            guard top >= UInt64(totalFrameSize) else { return .terminate(11) }
            let frameRecord = (top - 16) & ~UInt64(15)
            let userFrame = frameRecord - UInt64(frameSize)
            if (useAlt || onAltStack(state, oldStack)) && userFrame < state.pointee.altAddress { return .terminate(11) }
            guard VirtualMemory.validate(root: process.pointee.root, address: userFrame, length: UInt64(totalFrameSize), write: true) else { return .terminate(11) }
            let scratch = state.pointee.scratch
            scratch.assumingMemoryBound(to: UInt8.self).initialize(repeating: 0, count: totalFrameSize)
            scratch.storeBytes(of: signal, as: Int32.self)
            scratch.storeBytes(of: information.code, toByteOffset: 8, as: Int32.self)
            if information.code == timerCode {
                scratch.storeBytes(of: information.sender, toByteOffset: 16, as: Int32.self)
                scratch.storeBytes(of: information.status, toByteOffset: 20, as: Int32.self)
                scratch.storeBytes(of: information.value, toByteOffset: 24, as: UInt64.self)
            } else if (signal == 4 || signal == 5 || signal == 7 || signal == 8 || signal == 11) && information.code > 0 {
                scratch.storeBytes(of: information.address, toByteOffset: 16, as: UInt64.self)
            } else {
                scratch.storeBytes(of: information.sender, toByteOffset: 16, as: Int32.self)
                scratch.storeBytes(of: information.senderUID, toByteOffset: 20, as: UInt32.self)
                if signal == 17 { scratch.storeBytes(of: information.status, toByteOffset: 24, as: Int32.self) }
                else { scratch.storeBytes(of: information.value, toByteOffset: 24, as: UInt64.self) }
            }
            scratch.storeBytes(of: state.pointee.altAddress, toByteOffset: 144, as: UInt64.self)
            let altFlags: UInt32 = state.pointee.altDisabled ? 2 : (onAltStack(state, oldStack) ? 1 : 0)
            scratch.storeBytes(of: altFlags, toByteOffset: 152, as: UInt32.self)
            scratch.storeBytes(of: state.pointee.altSize, toByteOffset: 160, as: UInt64.self)
            let restoreMask = state.pointee.suspendActive ? state.pointee.savedMask : state.pointee.blocked
            scratch.storeBytes(of: restoreMask, toByteOffset: 168, as: UInt64.self)
            scratch.storeBytes(of: information.address, toByteOffset: contextOffset, as: UInt64.self)
            scratch.advanced(by: registersOffset).copyMemory(from: UnsafeRawPointer(saved), byteCount: 248)
            scratch.storeBytes(of: oldStack, toByteOffset: 560, as: UInt64.self)
            scratch.storeBytes(of: saved.load(fromByteOffset: 248, as: UInt64.self), toByteOffset: 568, as: UInt64.self)
            scratch.storeBytes(of: saved.load(fromByteOffset: 256, as: UInt64.self), toByteOffset: 576, as: UInt64.self)
            scratch.storeBytes(of: fpsimdMagic, toByteOffset: fpsimdOffset, as: UInt32.self)
            scratch.storeBytes(of: UInt32(528), toByteOffset: fpsimdOffset + 4, as: UInt32.self)
            scratch.storeBytes(of: UInt32(truncatingIfNeeded: saved.load(fromByteOffset: 272, as: UInt64.self)), toByteOffset: fpsimdOffset + 8, as: UInt32.self)
            scratch.storeBytes(of: UInt32(truncatingIfNeeded: saved.load(fromByteOffset: 264, as: UInt64.self)), toByteOffset: fpsimdOffset + 12, as: UInt32.self)
            scratch.advanced(by: fpsimdOffset + 16).copyMemory(from: UnsafeRawPointer(saved.advanced(by: 288)), byteCount: 512)
            scratch.storeBytes(of: saved.load(fromByteOffset: 232, as: UInt64.self), toByteOffset: frameSize, as: UInt64.self)
            scratch.storeBytes(of: saved.load(fromByteOffset: 240, as: UInt64.self), toByteOffset: frameSize + 8, as: UInt64.self)
            guard VirtualMemory.copyOut(root: process.pointee.root, kernel: UnsafeRawPointer(scratch), user: userFrame, count: totalFrameSize) else { return .terminate(11) }
            state.pointee.suspendActive = false
            state.pointee.blocked |= action.mask
            if action.flags & saNodefer == 0 { state.pointee.blocked |= bit(signal) }
            state.pointee.blocked &= ~unblockable
            if action.flags & saResetHand != 0 { state.pointee.actions[Int(signal - 1)] = SignalAction() }
            saved.storeBytes(of: UInt64(signal), as: UInt64.self)
            if action.flags & saSiginfo != 0 {
                saved.storeBytes(of: userFrame, toByteOffset: 8, as: UInt64.self)
                saved.storeBytes(of: userFrame + 128, toByteOffset: 16, as: UInt64.self)
            }
            saved.storeBytes(of: frameRecord, toByteOffset: 232, as: UInt64.self)
            saved.storeBytes(of: restorer, toByteOffset: 240, as: UInt64.self)
            saved.storeBytes(of: action.handler, toByteOffset: 248, as: UInt64.self)
            let pstate = saved.load(fromByteOffset: 256, as: UInt64.self)
            saved.storeBytes(of: (pstate & 0xF0000000) | 0x340, toByteOffset: 256, as: UInt64.self)
            saved.storeBytes(of: userFrame, toByteOffset: 280, as: UInt64.self)
            return .handler
        }
        // Another task may change a claimed signal to SIG_IGN before delivery.
        // An interrupted temporary-mask wait must still restore its old mask.
        if process.pointee.pending == .none { endWaitMask(process) }
        return .none
    }

    static func sigreturn(_ process: UnsafeMutablePointer<UserProcess>, frame address: UInt64) -> Bool {
        let irq = arch_irq_save()
        defer { arch_irq_restore(irq) }
        guard let state = process.pointee.signals else { return false }
        let saved = frame(address)
        let userFrame = saved.load(fromByteOffset: 280, as: UInt64.self)
        let scratch = state.pointee.scratch
        guard userFrame & 15 == 0,
              VirtualMemory.copyIn(root: process.pointee.root, user: userFrame, kernel: scratch, count: frameSize) else { return false }
        let stack = scratch.load(fromByteOffset: 560, as: UInt64.self)
        let pc = scratch.load(fromByteOffset: 568, as: UInt64.self)
        let pstate = scratch.load(fromByteOffset: 576, as: UInt64.self)
        guard pc & 3 == 0, stack & 15 == 0, stack >= 16, pstate & 31 == 0,
              VirtualMemory.validateExecutable(root: process.pointee.root, address: pc),
              VirtualMemory.validate(root: process.pointee.root, address: stack - 16, length: 16, write: true) else { return false }
        let altAddress = scratch.load(fromByteOffset: 144, as: UInt64.self)
        let altFlags = scratch.load(fromByteOffset: 152, as: UInt32.self)
        let altSize = scratch.load(fromByteOffset: 160, as: UInt64.self)
        guard validAlt(root: process.pointee.root, address: altAddress, size: altSize, flags: altFlags, restoring: true) else { return false }
        var extensionOffset = fpsimdOffset
        var fpOffset = -1
        var terminated = false
        while extensionOffset + 8 <= frameSize {
            let magic = scratch.load(fromByteOffset: extensionOffset, as: UInt32.self)
            let size = Int(scratch.load(fromByteOffset: extensionOffset + 4, as: UInt32.self))
            if magic == 0 && size == 0 { terminated = true; break }
            guard size >= 16, size & 15 == 0, size <= frameSize - extensionOffset else { return false }
            if magic == fpsimdMagic {
                if fpOffset != -1 || size != 528 { return false }
                fpOffset = extensionOffset
            } else if magic != 0x45535201 || size != 16 { return false } // Optional ESR record.
            extensionOffset += size
        }
        guard terminated, fpOffset >= 0 else { return false }
        // All user data was validated before mutating the privileged frame.
        saved.copyMemory(from: UnsafeRawPointer(scratch.advanced(by: registersOffset)), byteCount: 248)
        saved.storeBytes(of: pc, toByteOffset: 248, as: UInt64.self)
        saved.storeBytes(of: (pstate & 0xF0000000) | 0x340, toByteOffset: 256, as: UInt64.self)
        saved.storeBytes(of: UInt64(scratch.load(fromByteOffset: fpOffset + 12, as: UInt32.self)), toByteOffset: 264, as: UInt64.self)
        saved.storeBytes(of: UInt64(scratch.load(fromByteOffset: fpOffset + 8, as: UInt32.self)), toByteOffset: 272, as: UInt64.self)
        saved.storeBytes(of: stack, toByteOffset: 280, as: UInt64.self)
        saved.advanced(by: 288).copyMemory(from: UnsafeRawPointer(scratch.advanced(by: fpOffset + 16)), byteCount: 512)
        state.pointee.blocked = scratch.load(fromByteOffset: 168, as: UInt64.self) & ~unblockable
        state.pointee.suspendActive = false
        state.pointee.altDisabled = altFlags & 2 != 0
        state.pointee.altAddress = state.pointee.altDisabled ? 0 : altAddress
        state.pointee.altSize = state.pointee.altDisabled ? 0 : altSize
        return true
    }
}
