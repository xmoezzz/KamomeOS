#ifndef KAMOME_AARCH64_PLATFORM_H
#define KAMOME_AARCH64_PLATFORM_H

#include <stddef.h>
#include <stdint.h>
#include "../../User/images.h"
#include "../../User/upstream/images.h"
#include "../../User/system/images.h"
#include "../../User/wayland/images.h"
#include "../../User/go/images.h"
#include "../../User/docker/images.h"

#ifdef __cplusplus
extern "C" {
#endif

uint32_t mmio_read32(uint64_t address);
void mmio_write32(uint64_t address, uint32_t value);
uint64_t arch_counter(void);
uint64_t arch_frequency(void);
uint64_t arch_exception_level(void);
uint64_t arch_cpu_id(void);
uint64_t arch_online_cpu_count(void);
uint64_t arch_smp_start(uint64_t maximum_cpus);
void arch_relax(void);
void arch_dma_barrier(void);
void arch_halt(void) __attribute__((noreturn));
void arch_poweroff(void) __attribute__((noreturn));
void arch_reboot(void) __attribute__((noreturn));
uint64_t arch_heap_start(void);
uint64_t arch_heap_end(void);
uint64_t arch_page_pool_start(void);
uint64_t arch_page_pool_end(void);
uint64_t arch_page_bitmap(void);
uint64_t arch_kernel_text_start(void);
uint64_t arch_kernel_text_end(void);
uint64_t arch_kernel_rodata_start(void);
uint64_t arch_kernel_rodata_end(void);
void arch_vm_switch(uint64_t root);
void arch_vm_flush(void);
void arch_sync_icache(uint64_t address, uint64_t length);
uint64_t arch_read_tpidr_el0(void);
void arch_write_tpidr_el0(uint64_t value);

/* Nested SMP-safe critical sections: restore the EXACT saved DAIF value. */
uint64_t arch_irq_save(void);
void arch_irq_restore(uint64_t saved_daif);
/* SVC #0x53 works with IRQs masked; caller restores its flags after resuming. */
void arch_reschedule(void);
void arch_wait_for_interrupt(void);
/* Configure GICv2 PPI30 and CNTP; does not unmask CPU IRQs. */
void arch_timer_init(uint64_t period_ticks);
/*
 * Restore an 800-byte exception frame and ERET into a thread. Frame layout:
 *   +0..240 x0..x30, +248 ELR, +256 SPSR, +264 FPCR, +272 FPSR,
 *   +280 SP_EL0, +288..799 q0..q31. EL1 SP = frame + 800.
 * Kernel threads use SPSR=0x345; user threads use 0x340 (EL0t).
 */
void arch_start_first(uint64_t frame) __attribute__((noreturn));
/* Interrupt-only preservation test. No cooperative calls in the busy loop. */
uint64_t arch_register_probe(uint64_t duration_ticks);
/* Hardware identification used by the read-only proc CPU view. */
uint64_t arch_cpu_midr(void);

/* C ABI entry points supplied by the Swift kernel. */
void kernel_main(void) __attribute__((noreturn));
void kernel_secondary_main(void) __attribute__((noreturn));
void kernel_exception(uint64_t esr, uint64_t elr, uint64_t far,
                      uint64_t kind) __attribute__((noreturn));
/* Runs IRQ-off on a dedicated stack; reason0=timer, reason1=SVC. */
uint64_t kernel_schedule(uint64_t frame, uint64_t reason);
uint64_t kernel_syscall(uint64_t frame);
uint64_t kernel_user_fault(uint64_t frame, uint64_t esr, uint64_t far);
void *kernel_allocate(uint64_t size, uint64_t alignment);
void kernel_deallocate(void *pointer);

#ifdef __cplusplus
}
#endif

#endif
