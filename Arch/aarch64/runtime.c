/*
 * Minimal freestanding C ABI used by LLVM and Embedded Swift.
 * No libc, syscalls, semihosting, or host allocation is linked into the kernel.
 * Compile with -ffreestanding -fno-builtin -fno-stack-protector.
 */
#include "platform.h"

void *memcpy(void *restrict destination, const void *restrict source, size_t count) {
    volatile unsigned char *out = (volatile unsigned char *)destination;
    const volatile unsigned char *in = (const volatile unsigned char *)source;
    for (size_t index = 0; index < count; ++index) {
        out[index] = in[index];
    }
    return destination;
}

void *memmove(void *destination, const void *source, size_t count) {
    volatile unsigned char *out = (volatile unsigned char *)destination;
    const volatile unsigned char *in = (const volatile unsigned char *)source;
    if ((uintptr_t)destination <= (uintptr_t)source) {
        for (size_t index = 0; index < count; ++index) {
            out[index] = in[index];
        }
    } else {
        for (size_t index = count; index != 0; --index) {
            out[index - 1] = in[index - 1];
        }
    }
    return destination;
}

void *memset(void *destination, int value, size_t count) {
    volatile unsigned char *out = (volatile unsigned char *)destination;
    for (size_t index = 0; index < count; ++index) {
        out[index] = (unsigned char)value;
    }
    return destination;
}

int memcmp(const void *left, const void *right, size_t count) {
    const volatile unsigned char *a = (const volatile unsigned char *)left;
    const volatile unsigned char *b = (const volatile unsigned char *)right;
    for (size_t index = 0; index < count; ++index) {
        unsigned char av = a[index];
        unsigned char bv = b[index];
        if (av != bv) {
            return (int)av - (int)bv;
        }
    }
    return 0;
}

size_t strlen(const char *text) {
    const volatile unsigned char *bytes = (const volatile unsigned char *)text;
    size_t count = 0;
    while (bytes[count] != 0) {
        ++count;
    }
    return count;
}

void *malloc(size_t size) {
    return kernel_allocate((uint64_t)size, 16);
}

void *calloc(size_t count, size_t size) {
    if (size != 0 && count > SIZE_MAX / size) {
        return (void *)0;
    }
    size_t total = count * size;
    void *memory = kernel_allocate((uint64_t)total, 16);
    if (memory != (void *)0) {
        memset(memory, 0, total);
    }
    return memory;
}

int posix_memalign(void **result, size_t alignment, size_t size) {
    // POSIX requires a power-of-two alignment that is a multiple of sizeof(void *).
    // Keep *result unchanged on failure.
    if (result == (void *)0 || alignment < sizeof(void *) ||
        (alignment & (alignment - 1)) != 0) {
        return 22;                  // EINVAL
    }
    void *memory = kernel_allocate((uint64_t)size, (uint64_t)alignment);
    if (memory == (void *)0) {
        return 12;                  // ENOMEM
    }
    *result = memory;
    return 0;
}

void free(void *memory) {
    if (memory != (void *)0) {
        kernel_deallocate(memory);
    }
}

static void emergency_message(const char *text) {
    // A fail-stop path independent of Swift allocation and formatting.
    const uint64_t uart = 0x09000000;
    for (size_t index = 0; text[index] != 0; ++index) {
        while ((mmio_read32(uart + 0x18) & (1u << 5)) != 0) {
            arch_relax();
        }
        mmio_write32(uart, (unsigned char)text[index]);
    }
}

void abort(void) __attribute__((noreturn));
void abort(void) {
    emergency_message("\r\nKamome: runtime abort.\r\n");
    arch_halt();
}

// A deterministic emulator guard, not a source of cryptographic randomness.
uintptr_t __stack_chk_guard = UINT64_C(0x7e93cf5a108b6d00);
void __stack_chk_fail(void) __attribute__((noreturn));
void __stack_chk_fail(void) {
    emergency_message("\r\nKamome: stack corruption detected.\r\n");
    arch_halt();
}

void arch_dma_barrier(void) {
    __asm__ volatile("dmb osh" ::: "memory");
}

uint64_t arch_cpu_midr(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, MIDR_EL1" : "=r"(value));
    return value;
}
