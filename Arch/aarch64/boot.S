/*
 * Kamome boot contract:
 * QEMU virt, secure=off, virtualization=off, up to four AArch64 CPUs.
 * The base kernel fits the default 2048 MiB RAM profile.
 * QEMU loads this ELF at its link addresses and enters _start at EL1.
 * Its bare-metal DTB occupies the beginning of RAM (0x40000000).
 */

.section .text.boot, "ax"
.balign 16
.global _start
.type _start, %function
_start:
    msr     daifset, #0xf
    mrs     x0, mpidr_el1
    and     x0, x0, #0xff
    cbnz    x0, .Lsecondary_wait_for_release

    mrs     x0, CurrentEL
    cmp     x0, #4                  // The supported machine starts at EL1.
    b.ne    .Lbad_el
    msr     spsel, #1
    bl      arch_boot_stack_top
    mov     sp, x0
    mov     x29, xzr

    // __bss_start..__bss_end also includes the bounded 256 MiB heap.
    // Neither the stack nor initialized data is in this cleared interval.
    ldr     x0, =__bss_start
    ldr     x1, =__bss_end
.Lclear_bss:
    cmp     x0, x1
    b.hs    .Lbss_ready
    stp     xzr, xzr, [x0], #16
    b       .Lclear_bss
.Lbss_ready:
    // LLVM may use SIMD for copies even when Swift does not use Float.
    mrs     x0, cpacr_el1
    orr     x0, x0, #(3 << 20)
    msr     cpacr_el1, x0
    mov     x0, #(1 << 1)
    msr     cntkctl_el1, x0        // EL0VCTEN: allow the read-only virtual counter and frequency.
    msr     tpidr_el0, xzr         // Each EL0 thread owns its writable TLS value.
    msr     tpidrro_el0, xzr       // No inherited boot-firmware value visible to EL0.
    isb

    adr     x0, exception_vectors
    msr     vbar_el1, x0
    isb

    // 39-bit VA, 4 KiB granules, L1 table with 1 GiB identity blocks.
    // Attribute 0 = Device-nGnRnE; attribute 1 = Normal WB/WA cacheable.
    ldr     x0, =boot_translation_table
    ldr     x1, =0x0060000000000601
    str     x1, [x0, #0]            // 0..1 GiB Device, EL1 RW, PXN/UXN.
    ldr     x1, =0x0040000040000705
    str     x1, [x0, #8]            // 1..2 GiB RAM, EL1 RWX, EL0 denied.
    ldr     x1, =0x0060000080000705
    str     x1, [x0, #16]           // 2..3 GiB RAM, EL1 RW, PXN/UXN, EL0 denied.
    // All remaining entries were zeroed with BSS and are invalid.
    dsb     sy
    msr     ttbr0_el1, x0
    msr     ttbr1_el1, xzr
    mov     x0, #0xff00
    msr     mair_el1, x0
    // T0SZ=T1SZ=25, IRGN0=ORGN0=WBWA, SH0=Inner, EPD1=1, IPS=32.
    ldr     x0, =0x00993519
    msr     tcr_el1, x0
    isb
    tlbi    vmalle1
    dsb     sy
    isb
    ic      iallu
    dsb     sy
    isb
    mrs     x0, sctlr_el1
    bic     x0, x0, #2             // Permit unaligned accesses to Normal RAM.
    orr     x0, x0, #1             // M: stage-1 translation.
    orr     x0, x0, #4             // C: data caching.
    orr     x0, x0, #0x1000        // I: instruction caching.
    orr     x0, x0, #0x8000        // UCT: EL0 can read the readonly CTR_EL0.
    orr     x0, x0, #0x4000000     // UCI: permit VA cache maintenance; MMU permissions still apply.
    msr     sctlr_el1, x0
    isb

    bl      kernel_main
    b       arch_halt              // kernel_main is not allowed to return.

/*
 * Some machine/accelerator combinations leave secondaries powered off for
 * PSCI, while others can enter the direct-kernel entry point and wait.  In
 * either case secondary CPUs do not touch BSS or page tables until CPU0 has
 * finished all boot-time initialization and explicitly opens this gate.
 */
.Lsecondary_wait_for_release:
    cmp     x0, #4
    b.hs    .Lpark
    ldr     x1, =smp_boot_entry_ready
.Lsecondary_wait_entry:
    ldar    w2, [x1]
    cbnz    w2, _secondary_start
    wfe
    b       .Lsecondary_wait_entry

.global _secondary_start
.type _secondary_start, %function
_secondary_start:
    msr     daifset, #0xf
    mrs     x0, mpidr_el1
    and     x0, x0, #0xff
    cmp     x0, #4
    b.hs    .Lpark
    mrs     x1, CurrentEL
    cmp     x1, #4
    b.ne    .Lbad_el
    msr     spsel, #1
    bl      arch_boot_stack_top
    mov     sp, x0
    mov     x29, xzr

    mrs     x0, cpacr_el1
    orr     x0, x0, #(3 << 20)
    msr     cpacr_el1, x0
    mov     x0, #(1 << 1)
    msr     cntkctl_el1, x0        // EL0VCTEN must be initialized on every CPU.
    msr     tpidr_el0, xzr
    msr     tpidrro_el0, xzr
    adr     x0, exception_vectors
    msr     vbar_el1, x0
    isb

    // CPU0 has already populated this bootstrap root before secondaries run.
    ldr     x0, =boot_translation_table
    msr     ttbr0_el1, x0
    msr     ttbr1_el1, xzr
    mov     x0, #0xff00
    msr     mair_el1, x0
    ldr     x0, =0x00993519
    msr     tcr_el1, x0
    isb
    tlbi    vmalle1
    dsb     sy
    isb
    ic      iallu
    dsb     sy
    isb
    mrs     x0, sctlr_el1
    bic     x0, x0, #2
    orr     x0, x0, #1
    orr     x0, x0, #4
    orr     x0, x0, #0x1000
    orr     x0, x0, #0x8000
    orr     x0, x0, #0x4000000
    msr     sctlr_el1, x0
    isb

    bl      arch_smp_secondary_online_wait
    bl      kernel_secondary_main
    b       arch_halt
.size _secondary_start, . - _secondary_start

.Lbad_el:
    // This path needs no stack and does not assume Swift is initialized.
    adr     x1, .Lbad_el_message
    mov     x2, #0x09000000
.Lbad_el_next:
    ldrb    w3, [x1], #1
    cbz     w3, .Lpark
.Lbad_el_wait:
    ldr     w4, [x2, #0x18]
    tbnz    w4, #5, .Lbad_el_wait
    str     w3, [x2]
    b       .Lbad_el_next
.Lpark:
    wfe
    b       .Lpark
.Lbad_el_message:
    .asciz  "Kamome: unsupported boot EL; use secure=off,virtualization=off.\r\n"
.balign 8
.ltorg
.size _start, . - _start

/* Each architectural slot is exactly 128 bytes; the table is 2 KiB. */
.section .text.vectors, "ax"
.balign 2048
.global exception_vectors
.type exception_vectors, %object
exception_vectors:
.macro vector target
    b       \target
    .space  124
.endm
    vector  .Lexception_0           // Current EL, SP0: synchronous
    vector  .Lexception_1           // Current EL, SP0: IRQ
    vector  .Lexception_2           // Current EL, SP0: FIQ
    vector  .Lexception_3           // Current EL, SP0: SError
    vector  .Lsync_el1              // Current EL, SPx: SVC or fatal fault
    vector  .Lirq_el1               // Current EL, SPx: virtual timer IRQ
    vector  .Lexception_6           // Current EL, SPx: FIQ
    vector  .Lexception_7           // Current EL, SPx: SError
    vector  .Lsync_el0              // Lower EL, AArch64: syscall or user fault
    vector  .Lirq_el1               // Lower EL, AArch64: same timer save format
    vector  .Lexception_10          // Lower EL, AArch64: FIQ
    vector  .Lexception_11          // Lower EL, AArch64: SError
    vector  .Lexception_12          // Lower EL, AArch32: synchronous
    vector  .Lexception_13          // Lower EL, AArch32: IRQ
    vector  .Lexception_14          // Lower EL, AArch32: FIQ
    vector  .Lexception_15          // Lower EL, AArch32: SError
.size exception_vectors, . - exception_vectors

.macro exception_handler number
.Lexception_\number:
    mov     x3, #\number
    b       .Lexception_common
.endm
    exception_handler 0
    exception_handler 1
    exception_handler 2
    exception_handler 3
    exception_handler 4
    exception_handler 5
    exception_handler 6
    exception_handler 7
    exception_handler 8
    exception_handler 9
    exception_handler 10
    exception_handler 11
    exception_handler 12
    exception_handler 13
    exception_handler 14
    exception_handler 15

/*
 * Save an arbitrary interrupted instruction, not merely a C call boundary.
 * This 800-byte frame includes caller-saved registers and all 128-bit SIMD
 * registers. It is also the initial context format for a newly created thread.
 *   0..240 x0..x30, 248 ELR, 256 SPSR, 264 FPCR, 272 FPSR, 280 SP_EL0,
 *   288..799 q0..q31. The EL1 stack pointer is frame address + 800;
 *   an EL0 thread's user stack pointer is saved separately at offset 280.
 */
.macro save_full_context
    sub     sp, sp, #800
    stp     x0, x1, [sp, #0]
    stp     x2, x3, [sp, #16]
    stp     x4, x5, [sp, #32]
    stp     x6, x7, [sp, #48]
    stp     x8, x9, [sp, #64]
    stp     x10, x11, [sp, #80]
    stp     x12, x13, [sp, #96]
    stp     x14, x15, [sp, #112]
    stp     x16, x17, [sp, #128]
    stp     x18, x19, [sp, #144]
    stp     x20, x21, [sp, #160]
    stp     x22, x23, [sp, #176]
    stp     x24, x25, [sp, #192]
    stp     x26, x27, [sp, #208]
    stp     x28, x29, [sp, #224]
    str     x30, [sp, #240]
    mrs     x9, elr_el1
    str     x9, [sp, #248]
    mrs     x9, spsr_el1
    str     x9, [sp, #256]
    mrs     x9, fpcr
    str     x9, [sp, #264]
    mrs     x9, fpsr
    str     x9, [sp, #272]
    mrs     x9, sp_el0
    str     x9, [sp, #280]
    stp     q0, q1, [sp, #288]
    stp     q2, q3, [sp, #320]
    stp     q4, q5, [sp, #352]
    stp     q6, q7, [sp, #384]
    stp     q8, q9, [sp, #416]
    stp     q10, q11, [sp, #448]
    stp     q12, q13, [sp, #480]
    stp     q14, q15, [sp, #512]
    stp     q16, q17, [sp, #544]
    stp     q18, q19, [sp, #576]
    stp     q20, q21, [sp, #608]
    stp     q22, q23, [sp, #640]
    stp     q24, q25, [sp, #672]
    stp     q26, q27, [sp, #704]
    stp     q28, q29, [sp, #736]
    stp     q30, q31, [sp, #768]
.endm

.Lsync_el1:
    save_full_context
    mrs     x1, esr_el1
    ubfx    x2, x1, #26, #6
    cmp     x2, #0x15              // AArch64 SVC exception class.
    b.ne    .Lexception_4
    and     x2, x1, #0xffff
    cmp     x2, #0x53              // Private in-kernel scheduling trap.
    b.ne    .Lexception_4
    mov     x19, sp
    bl      arch_irq_stack_top
    mov     sp, x0
    mov     x29, xzr
    bl      arch_kernel_lock
    mov     x0, x19
    mov     x1, #1                 // reason = voluntary scheduling trap.
    bl      kernel_schedule
    b       .Lunlock_and_restore

.Lsync_el0:
    save_full_context
    mrs     x1, esr_el1
    ubfx    x2, x1, #26, #6
    cmp     x2, #0x15              // AArch64 SVC from EL0.
    b.ne    .Luser_fault
    and     x2, x1, #0xffff
    cbnz    x2, .Luser_fault       // User ABI accepts SVC #0 only.
    mov     x19, sp
    bl      arch_irq_stack_top
    mov     sp, x0
    mov     x29, xzr
    bl      arch_kernel_lock
    mov     x0, x19
    bl      kernel_syscall
    b       .Lunlock_and_restore
.Luser_fault:
    mov     x19, sp
    mrs     x20, esr_el1
    mrs     x21, far_el1
    bl      arch_irq_stack_top
    mov     sp, x0
    mov     x29, xzr
    bl      arch_kernel_lock
    mov     x0, x19
    mov     x1, x20
    mov     x2, x21
    bl      kernel_user_fault
    b       .Lunlock_and_restore

.Lirq_el1:
    save_full_context
    mov     x19, sp
    mov     x1, #0x08010000        // QEMU virt GICv2 CPU interface.
    ldr     w20, [x1, #0x0c]       // GICC_IAR acknowledges this interrupt.
    and     w2, w20, #0x3ff
    cmp     w2, #1020              // Reserved/spurious IDs require no EOI.
    b.hs    .Lspurious_irq
    cmp     w2, #27                // EL1 virtual timer PPI.
    b.ne    .Lunexpected_irq
    ldr     x3, =timer_period_ticks
    ldr     x3, [x3]
    msr     cntv_tval_el0, x3      // Deassert the level source BEFORE EOI.
    isb
    dsb     sy
    str     w20, [x1, #0x10]       // GICC_EOIR, full acknowledged value.
    dsb     sy
    mov     x0, x19
    mov     x1, #0                 // reason = hardware timer tick.
.Lcall_scheduler:
    // The interrupted thread may finish and be freed by Swift. Its stack is
    // never used for scheduler calls or their return addresses.
    bl      arch_irq_stack_top
    mov     sp, x0
    mov     x29, xzr
    bl      arch_kernel_lock
    mov     x0, x19
    mov     x1, #0
    bl      kernel_schedule
    b       .Lunlock_and_restore
.Lspurious_irq:
    mov     x0, x19
    b       .Lrestore_full_context
.Lunexpected_irq:
    mov     x3, #0x1000
    orr     x3, x3, x2             // Distinguish an unexpected INTID in panic.
    b       .Lexception_common

.Lunlock_and_restore:
    mov     x19, x0
    bl      arch_kernel_unlock
    mov     x0, x19
    b       .Lrestore_full_context

.Lrestore_full_context:
    msr     daifset, #0xf
    mov     sp, x0
    ldr     x9, [sp, #248]
    msr     elr_el1, x9
    ldr     x9, [sp, #256]
    msr     spsr_el1, x9
    ldr     x9, [sp, #264]
    msr     fpcr, x9
    ldr     x9, [sp, #272]
    msr     fpsr, x9
    ldr     x9, [sp, #280]
    msr     sp_el0, x9
    isb
    ldp     q0, q1, [sp, #288]
    ldp     q2, q3, [sp, #320]
    ldp     q4, q5, [sp, #352]
    ldp     q6, q7, [sp, #384]
    ldp     q8, q9, [sp, #416]
    ldp     q10, q11, [sp, #448]
    ldp     q12, q13, [sp, #480]
    ldp     q14, q15, [sp, #512]
    ldp     q16, q17, [sp, #544]
    ldp     q18, q19, [sp, #576]
    ldp     q20, q21, [sp, #608]
    ldp     q22, q23, [sp, #640]
    ldp     q24, q25, [sp, #672]
    ldp     q26, q27, [sp, #704]
    ldp     q28, q29, [sp, #736]
    ldp     q30, q31, [sp, #768]
    ldp     x0, x1, [sp, #0]
    ldp     x2, x3, [sp, #16]
    ldp     x4, x5, [sp, #32]
    ldp     x6, x7, [sp, #48]
    ldp     x8, x9, [sp, #64]
    ldp     x10, x11, [sp, #80]
    ldp     x12, x13, [sp, #96]
    ldp     x14, x15, [sp, #112]
    ldp     x16, x17, [sp, #128]
    ldp     x18, x19, [sp, #144]
    ldp     x20, x21, [sp, #160]
    ldp     x22, x23, [sp, #176]
    ldp     x24, x25, [sp, #192]
    ldp     x26, x27, [sp, #208]
    ldp     x28, x29, [sp, #224]
    ldr     x30, [sp, #240]
    add     sp, sp, #800
    eret

.Lexception_common:
    msr     daifset, #0xf
    // Fatal exceptions never return. Recover a known stack for diagnostics,
    // including faults caused by a task exhausting or corrupting its stack.
    msr     spsel, #1
    bl      arch_boot_stack_top
    mov     sp, x0
    mov     x29, xzr
    mrs     x0, esr_el1
    mrs     x1, elr_el1
    mrs     x2, far_el1
    bl      kernel_exception
    b       arch_halt
.ltorg

.section .text.platform, "ax"
.balign 16
.global mmio_read32
.type mmio_read32, %function
mmio_read32:
    dmb     sy
    ldr     w0, [x0]
    dmb     sy
    ret
.size mmio_read32, . - mmio_read32

.global mmio_write32
.type mmio_write32, %function
mmio_write32:
    dmb     sy
    str     w1, [x0]
    dsb     sy
    ret
.size mmio_write32, . - mmio_write32

.global arch_counter
.type arch_counter, %function
arch_counter:
    isb
    mrs     x0, cntvct_el0
    ret
.size arch_counter, . - arch_counter

.global arch_frequency
.type arch_frequency, %function
arch_frequency:
    mrs     x0, cntfrq_el0
    ret
.size arch_frequency, . - arch_frequency

.global arch_exception_level
.type arch_exception_level, %function
arch_exception_level:
    mrs     x0, CurrentEL
    lsr     x0, x0, #2
    ret
.size arch_exception_level, . - arch_exception_level

.global arch_cpu_id
.type arch_cpu_id, %function
arch_cpu_id:
    mrs     x0, mpidr_el1
    and     x0, x0, #0xff
    ret
.size arch_cpu_id, . - arch_cpu_id

.global arch_boot_stack_top
.type arch_boot_stack_top, %function
arch_boot_stack_top:
    mrs     x0, mpidr_el1
    and     x0, x0, #0xff
    cmp     x0, #4
    b.hs    .Lpark
    add     x0, x0, #1
    lsl     x0, x0, #16
    ldr     x1, =__boot_stacks_bottom
    add     x0, x1, x0
    ret
.size arch_boot_stack_top, . - arch_boot_stack_top

.global arch_irq_stack_top
.type arch_irq_stack_top, %function
arch_irq_stack_top:
    mrs     x0, mpidr_el1
    and     x0, x0, #0xff
    cmp     x0, #4
    b.hs    .Lpark
    add     x0, x0, #1
    lsl     x0, x0, #16
    ldr     x1, =__irq_stacks_bottom
    add     x0, x1, x0
    ret
.size arch_irq_stack_top, . - arch_irq_stack_top

/*
 * A coarse recursive big-kernel lock makes the existing IRQ-guarded Swift
 * kernel SMP-safe without weakening its nested critical-section semantics.
 * User code still executes concurrently on all CPUs; only kernel execution is
 * serialized.  The recursion counter is per physical CPU (AFF0 0..3).
 */
.global arch_kernel_lock
.type arch_kernel_lock, %function
arch_kernel_lock:
    msr     daifset, #2
    mrs     x9, mpidr_el1
    and     x9, x9, #0xff
    ldr     x10, =smp_kernel_lock_depth
    add     x10, x10, x9, lsl #2
    ldr     w11, [x10]
    cbz     w11, .Lkernel_lock_outer
    add     w11, w11, #1
    str     w11, [x10]
    ret
.Lkernel_lock_outer:
    ldr     x12, =smp_kernel_lock_word
    sevl
.Lkernel_lock_spin:
    wfe
    ldaxr   w11, [x12]
    cbnz    w11, .Lkernel_lock_spin
    mov     w11, #1
    stxr    w13, w11, [x12]
    cbnz    w13, .Lkernel_lock_spin
    str     w11, [x10]
    ret
.size arch_kernel_lock, . - arch_kernel_lock

.global arch_kernel_unlock
.type arch_kernel_unlock, %function
arch_kernel_unlock:
    mrs     x9, mpidr_el1
    and     x9, x9, #0xff
    ldr     x10, =smp_kernel_lock_depth
    add     x10, x10, x9, lsl #2
    ldr     w11, [x10]
    cbz     w11, .Lkernel_unlock_bad
    subs    w11, w11, #1
    str     w11, [x10]
    b.ne    .Lkernel_unlock_done
    ldr     x12, =smp_kernel_lock_word
    stlr    wzr, [x12]
    sev
.Lkernel_unlock_done:
    ret
.Lkernel_unlock_bad:
    b       arch_halt
.size arch_kernel_unlock, . - arch_kernel_unlock

// Temporarily drop every recursive level while a scheduling SVC switches away.
.global arch_kernel_suspend
.type arch_kernel_suspend, %function
arch_kernel_suspend:
    mrs     x9, mpidr_el1
    and     x9, x9, #0xff
    ldr     x10, =smp_kernel_lock_depth
    add     x10, x10, x9, lsl #2
    ldr     w0, [x10]
    cbz     w0, .Lkernel_suspend_done
    str     wzr, [x10]
    ldr     x11, =smp_kernel_lock_word
    stlr    wzr, [x11]
    sev
.Lkernel_suspend_done:
    ret
.size arch_kernel_suspend, . - arch_kernel_suspend

.global arch_kernel_resume
.type arch_kernel_resume, %function
arch_kernel_resume:
    cbz     w0, .Lkernel_resume_done
    mov     w8, w0
    mrs     x9, mpidr_el1
    and     x9, x9, #0xff
    ldr     x10, =smp_kernel_lock_depth
    add     x10, x10, x9, lsl #2
    ldr     x11, =smp_kernel_lock_word
    sevl
.Lkernel_resume_spin:
    wfe
    ldaxr   w12, [x11]
    cbnz    w12, .Lkernel_resume_spin
    mov     w12, #1
    stxr    w13, w12, [x11]
    cbnz    w13, .Lkernel_resume_spin
    str     w8, [x10]
.Lkernel_resume_done:
    ret
.size arch_kernel_resume, . - arch_kernel_resume

.global arch_relax
.type arch_relax, %function
arch_relax:
    yield
    ret
.size arch_relax, . - arch_relax

.global arch_halt
.type arch_halt, %function
arch_halt:
    msr     daifset, #0xf
.Lhalt_loop:
    wfi
    b       .Lhalt_loop
.size arch_halt, . - arch_halt

.global arch_poweroff
.type arch_poweroff, %function
arch_poweroff:
    // QEMU virt supplies PSCI over HVC when virtualization=off.
    // PSCI SYSTEM_OFF (32-bit calling convention) must not return.
    movz    x0, #0x0008
    movk    x0, #0x8400, lsl #16
    hvc     #0
    b       arch_halt              // Unsupported firmware: remain stopped.
.size arch_poweroff, . - arch_poweroff

.global arch_reboot
.type arch_reboot, %function
arch_reboot:
    // PSCI SYSTEM_RESET, using the same QEMU HVC conduit.
    movz    x0, #0x0009
    movk    x0, #0x8400, lsl #16
    hvc     #0
    b       arch_halt
.size arch_reboot, . - arch_reboot

.global arch_heap_start
.type arch_heap_start, %function
arch_heap_start:
    ldr     x0, =__heap_start
    ret
.size arch_heap_start, . - arch_heap_start

.global arch_heap_end
.type arch_heap_end, %function
arch_heap_end:
    ldr     x0, =__heap_end
    ret
.size arch_heap_end, . - arch_heap_end

.macro layout_accessor name, symbol
.global \name
.type \name, %function
\name:
    ldr     x0, =\symbol
    ret
.size \name, . - \name
.endm
    layout_accessor arch_page_pool_start, __page_pool_start
    layout_accessor arch_page_pool_end, __page_pool_end
    layout_accessor arch_page_bitmap, page_allocation_bitmap
    layout_accessor arch_kernel_text_start, __kernel_text_start
    layout_accessor arch_kernel_text_end, __kernel_text_end
    layout_accessor arch_kernel_rodata_start, __kernel_rodata_start
    layout_accessor arch_kernel_rodata_end, __kernel_rodata_end

.global arch_read_tpidr_el0
.type arch_read_tpidr_el0, %function
arch_read_tpidr_el0:
    mrs     x0, tpidr_el0
    ret
.size arch_read_tpidr_el0, . - arch_read_tpidr_el0

.global arch_write_tpidr_el0
.type arch_write_tpidr_el0, %function
arch_write_tpidr_el0:
    msr     tpidr_el0, x0
    ret
.size arch_write_tpidr_el0, . - arch_write_tpidr_el0

.global arch_vm_switch
.type arch_vm_switch, %function
arch_vm_switch:
    // No ASID reuse optimization yet: all roots use ASID zero and are flushed.
    dsb     ishst
    msr     ttbr0_el1, x0
    isb
    tlbi    vmalle1
    dsb     ish
    isb
    ret
.size arch_vm_switch, . - arch_vm_switch

.global arch_vm_flush
.type arch_vm_flush, %function
arch_vm_flush:
    dsb     ishst
    // Inner-shareable broadcast is required when another CPU can currently
    // execute the same address space (pthread/fork/mmap on SMP).
    tlbi    vmalle1is
    dsb     ish
    isb
    ret
.size arch_vm_flush, . - arch_vm_flush

.global arch_sync_icache
.type arch_sync_icache, %function
arch_sync_icache:
    // Clean the physical identity alias before invalidating instruction aliases.
    cbz     x1, .Lsync_icache_done
    add     x2, x0, x1
    and     x0, x0, #-64           // Cortex-A53 cache line size is 64 bytes.
.Lsync_icache_line:
    dc      cvau, x0
    add     x0, x0, #64
    cmp     x0, x2
    b.lo    .Lsync_icache_line
    dsb     ish
    // JIT/exec pages may migrate to another CPU after this call.  Invalidate
    // every instruction cache in the inner-shareable domain, not only the
    // CPU which performed the write.
    ic      ialluis
    dsb     ish
    isb
.Lsync_icache_done:
    ret
.size arch_sync_icache, . - arch_sync_icache

.global arch_irq_save
.type arch_irq_save, %function
arch_irq_save:
    mrs     x8, daif
    msr     daifset, #2
    isb
    stp     x8, x30, [sp, #-16]!
    bl      arch_kernel_lock
    ldp     x0, x30, [sp], #16
    ret
.size arch_irq_save, . - arch_irq_save

.global arch_irq_restore
.type arch_irq_restore, %function
arch_irq_restore:
    stp     x0, x30, [sp, #-16]!
    bl      arch_kernel_unlock
    ldp     x0, x30, [sp], #16
    msr     daif, x0
    isb
    ret
.size arch_irq_restore, . - arch_irq_restore

.global arch_reschedule
.type arch_reschedule, %function
arch_reschedule:
    // Swift callers update scheduler state while holding an IRQ guard.  Drop
    // the global lock before SVC so another CPU can enter the kernel while this
    // thread is switched out, then reacquire the same recursion depth when the
    // original caller is eventually resumed.
    stp     x19, x30, [sp, #-16]!
    bl      arch_kernel_suspend
    mov     x19, x0
    svc     #0x53
    mov     x0, x19
    bl      arch_kernel_resume
    ldp     x19, x30, [sp], #16
    ret
.size arch_reschedule, . - arch_reschedule

.global arch_start_first
.type arch_start_first, %function
arch_start_first:
    b       .Lrestore_full_context
.size arch_start_first, . - arch_start_first

.global arch_wait_for_interrupt
.type arch_wait_for_interrupt, %function
arch_wait_for_interrupt:
    dsb     sy
    wfi
    ret
.size arch_wait_for_interrupt, . - arch_wait_for_interrupt

/* Start up to four CPUs through PSCI CPU_ON.  Direct-boot secondaries parked
 * in _start are counted too: CPU_ON then returns ALREADY_ON (-4). */
.global arch_smp_start
.type arch_smp_start, %function
arch_smp_start:
    stp     x19, x20, [sp, #-32]!
    stp     x21, x30, [sp, #16]
    cmp     x0, #1
    csel    x0, x0, xzr, hs
    cbnz    x0, .Lsmp_have_min
    mov     x0, #1
.Lsmp_have_min:
    cmp     x0, #4
    mov     x19, #4
    csel    x19, x0, x19, ls       // requested CPU limit, 1...4

    ldr     x1, =smp_online_count
    mov     w2, #1
    stlr    w2, [x1]
    ldr     x1, =smp_release_scheduler
    stlr    wzr, [x1]
    ldr     x1, =smp_boot_entry_ready
    stlr    w2, [x1]
    sev

    mov     x20, #1                // expected online CPU count
    mov     x21, #1                // next target AFF0
.Lsmp_issue:
    cmp     x21, x19
    b.hs    .Lsmp_wait_online
    movz    x0, #0x0003
    movk    x0, #0xc400, lsl #16   // PSCI CPU_ON, 64-bit convention.
    mov     x1, x21
    ldr     x2, =_secondary_start
    mov     x3, x21
    hvc     #0
    cbz     x0, .Lsmp_expected
    cmn     x0, #4                  // PSCI_ALREADY_ON == -4
    b.ne    .Lsmp_next
.Lsmp_expected:
    add     x20, x20, #1
.Lsmp_next:
    add     x21, x21, #1
    b       .Lsmp_issue

.Lsmp_wait_online:
    ldr     x1, =smp_online_count
.Lsmp_wait_loop:
    ldar    w2, [x1]
    cmp     x2, x20
    b.hs    .Lsmp_release
    wfe
    b       .Lsmp_wait_loop
.Lsmp_release:
    ldr     x1, =smp_release_scheduler
    mov     w2, #1
    stlr    w2, [x1]
    sev
    mov     x0, x20
    ldp     x21, x30, [sp, #16]
    ldp     x19, x20, [sp], #32
    ret
.size arch_smp_start, . - arch_smp_start

.global arch_smp_secondary_online_wait
.type arch_smp_secondary_online_wait, %function
arch_smp_secondary_online_wait:
    ldr     x9, =smp_online_count
.Lsmp_online_retry:
    ldaxr   w10, [x9]
    add     w11, w10, #1
    stxr    w12, w11, [x9]
    cbnz    w12, .Lsmp_online_retry
    sev
    ldr     x9, =smp_release_scheduler
.Lsmp_secondary_wait:
    ldar    w10, [x9]
    cbnz    w10, .Lsmp_secondary_ready
    wfe
    b       .Lsmp_secondary_wait
.Lsmp_secondary_ready:
    ret
.size arch_smp_secondary_online_wait, . - arch_smp_secondary_online_wait

.global arch_online_cpu_count
.type arch_online_cpu_count, %function
arch_online_cpu_count:
    ldr     x1, =smp_online_count
    ldar    w0, [x1]
    ret
.size arch_online_cpu_count, . - arch_online_cpu_count

.global arch_timer_init
.type arch_timer_init, %function
arch_timer_init:
    // Called with IRQs masked. Caller supplies CNTFRQ / 200 for a 5 ms tick.
    // CNTV_TVAL is a signed 32-bit interval; root passes a positive small value.
    ldr     x1, =timer_period_ticks
    str     x0, [x1]
    msr     cntv_ctl_el0, xzr
    mrs     x4, mpidr_el1
    and     x4, x4, #0xff
    cbnz    x4, .Ltimer_wait_distributor
    mov     x1, #0x08010000
    str     wzr, [x1, #0]          // Disable CPU interface during setup.
    mov     x1, #0x08000000
    str     wzr, [x1, #0]          // Disable distributor during setup.
.Ltimer_configure_ppi:
    mov     w2, #0x08000000
    str     w2, [x1, #0x180]       // Disable PPI27 while configuring it.
    str     w2, [x1, #0x280]       // Clear its old pending state.
    ldr     w3, [x1, #0x80]
    bic     w3, w3, #0x08000000    // Group0 with GIC security extensions off.
    str     w3, [x1, #0x80]
    ldr     w3, [x1, #0x418]
    bic     w3, w3, #0xff000000
    orr     w3, w3, #0x80000000    // PPI27 priority 0x80.
    str     w3, [x1, #0x418]
    ldr     w3, [x1, #0xc04]
    bic     w3, w3, #0x00800000    // Level-sensitive PPI27.
    str     w3, [x1, #0xc04]
    str     w2, [x1, #0x100]       // GICD_ISENABLER0: enable timer only.
    cbnz    x4, .Ltimer_cpu_interface
    mov     w2, #1
    str     w2, [x1, #0]
    ldr     x5, =gic_distributor_ready
    stlr    w2, [x5]
    sev
.Ltimer_cpu_interface:
    mov     x1, #0x08010000
    mov     w2, #0xff
    str     w2, [x1, #4]           // GICC_PMR: allow all configured priorities.
    str     wzr, [x1, #8]          // GICC_BPR.
    mov     w2, #1
    str     w2, [x1, #0]           // GICC_CTLR: enable IRQ signaling.
    dsb     sy
    isb
    msr     cntv_tval_el0, x0
    mov     x1, #1
    msr     cntv_ctl_el0, x1       // ENABLE=1, IMASK=0.
    isb
    ret
.Ltimer_wait_distributor:
    ldr     x5, =gic_distributor_ready
.Ltimer_wait_distributor_loop:
    ldar    w6, [x5]
    cbnz    w6, .Ltimer_secondary_ppi
    wfe
    b       .Ltimer_wait_distributor_loop
.Ltimer_secondary_ppi:
    mov     x1, #0x08000000
    b       .Ltimer_configure_ppi
.size arch_timer_init, . - arch_timer_init

/*
 * A real preemption probe: no BL, SVC, yield, or sleep in its timed loop.
 * It keeps distinctive live values in x2..x17/x19..x30 and both 64-bit halves
 * of every q register. It also exercises FPCR and FPSR preservation.
 */
.global arch_register_probe
.type arch_register_probe, %function
arch_register_probe:
    sub     sp, sp, #256
    stp     x19, x20, [sp, #0]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]
    mrs     x1, fpcr
    str     x1, [sp, #96]
    mrs     x1, fpsr
    str     x1, [sp, #104]
    stp     q8, q9, [sp, #112]
    stp     q10, q11, [sp, #144]
    stp     q12, q13, [sp, #176]
    stp     q14, q15, [sp, #208]
    mrs     x1, cntvct_el0
    add     x1, x1, x0
    str     x1, [sp, #240]
    mov     x0, #0x01000000
    msr     fpcr, x0
    mov     x0, #0x08000000
    msr     fpsr, x0
.irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    mov     x0, #(0x200 + \n)
    dup     v\n\().2d, x0
.endr
.irp n,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,19,20,21,22,23,24,25,26,27,28,29,30
    mov     x\n, #(0x100 + \n)
.endr
.Lprobe_busy:
    mrs     x0, cntvct_el0
    cmp     x0, x1
    b.lo    .Lprobe_busy
.irp n,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,19,20,21,22,23,24,25,26,27,28,29,30
    cmp     x\n, #(0x100 + \n)
    b.ne    .Lprobe_failed
.endr
    ldr     x0, [sp, #240]
    cmp     x1, x0
    b.ne    .Lprobe_failed
.irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    umov    x0, v\n\().d[0]
    cmp     x0, #(0x200 + \n)
    b.ne    .Lprobe_failed
    umov    x0, v\n\().d[1]
    cmp     x0, #(0x200 + \n)
    b.ne    .Lprobe_failed
.endr
    mrs     x0, fpcr
    mov     x1, #0x01000000
    cmp     x0, x1
    b.ne    .Lprobe_failed
    mrs     x0, fpsr
    mov     x1, #0x08000000
    cmp     x0, x1
    b.ne    .Lprobe_failed
    mov     x0, #1
    b       .Lprobe_return
.Lprobe_failed:
    mov     x0, #0
.Lprobe_return:
    ldr     x1, [sp, #96]
    msr     fpcr, x1
    ldr     x1, [sp, #104]
    msr     fpsr, x1
    ldp     q8, q9, [sp, #112]
    ldp     q10, q11, [sp, #144]
    ldp     q12, q13, [sp, #176]
    ldp     q14, q15, [sp, #208]
    ldp     x19, x20, [sp, #0]
    ldp     x21, x22, [sp, #16]
    ldp     x23, x24, [sp, #32]
    ldp     x25, x26, [sp, #48]
    ldp     x27, x28, [sp, #64]
    ldp     x29, x30, [sp, #80]
    add     sp, sp, #256
    ret
.size arch_register_probe, . - arch_register_probe
.ltorg

.section .bss.page_tables, "aw", %nobits
.balign 4096
.type boot_translation_table, %object
boot_translation_table:
    .skip 4096
.size boot_translation_table, . - boot_translation_table

.section .bss.timer, "aw", %nobits
.balign 8
timer_period_ticks:
    .skip 8

.section .bss.smp, "aw", %nobits
.balign 64
smp_kernel_lock_word:
    .skip 4
smp_kernel_lock_depth:
    .skip 16                     // UInt32 recursion depth for CPUs 0...3.
smp_boot_entry_ready:
    .skip 4
smp_online_count:
    .skip 4
smp_release_scheduler:
    .skip 4
gic_distributor_ready:
    .skip 4
.balign 64

.section .bss.page_metadata, "aw", %nobits
.balign 16
page_allocation_bitmap:
    .skip 262144                  // One byte per page in the 1 GiB pool.

.section .note.GNU-stack, "", %progbits
