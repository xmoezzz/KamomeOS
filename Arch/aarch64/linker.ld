OUTPUT_FORMAT(elf64-littleaarch64)
OUTPUT_ARCH(aarch64)
ENTRY(_start)

MEMORY
{
    /* QEMU reserves a 1 MiB DTB buffer, even when its payload is smaller.
       Leave 2 MiB so ELF loading does not silently omit the device tree. */
    RAM (rwx) : ORIGIN = 0x40200000, LENGTH = 2048M - 2M
}

PHDRS
{
    text PT_LOAD FLAGS(5);
    rodata PT_LOAD FLAGS(4);
    data PT_LOAD FLAGS(6);
}

SECTIONS
{
    . = ORIGIN(RAM);
    __kernel_start = .;

    .text : ALIGN(16)
    {
        KEEP(*(.text.boot))
        KEEP(*(.text.vectors))
        *(.text .text.*)
    } > RAM :text
    __kernel_text_start = ADDR(.text);
    __kernel_text_end = ALIGN(ADDR(.text) + SIZEOF(.text), 4096);

    .rodata : ALIGN(4096)
    {
        *(.rodata .rodata.*)
        *(.swift5_* .swift_modhash .swift_ast)
    } > RAM :rodata
    __kernel_rodata_start = ADDR(.rodata);
    __kernel_rodata_end = ALIGN(ADDR(.rodata) + SIZEOF(.rodata), 4096);

    .data : ALIGN(4096)
    {
        *(.data .data.*)
        *(.got .got.*)
    } > RAM :data

    .init_array : ALIGN(8)
    {
        KEEP(*(.init_array .init_array.*))
    } > RAM :data
    ASSERT(SIZEOF(.init_array) == 0,
           "Unexpected constructors: this freestanding kernel has no init_array runtime")
    __kernel_image_end = .;

    .bss (NOLOAD) : ALIGN(4096)
    {
        __bss_start = .;
        *(.bss.page_tables)
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_data_end = .;
    } > RAM :data

    .heap (NOLOAD) : ALIGN(4096)
    {
        __heap_start = .;
        . += 256M;
        __heap_end = .;
    } > RAM :data
    /* The boot clearing loop intentionally includes BSS, alignment, and heap. */
    __bss_end = .;

    .irq_stacks (NOLOAD) : ALIGN(16)
    {
        __irq_stacks_bottom = .;
        . += 4 * 64K;
        __irq_stacks_top = .;
    } > RAM :data

    .boot_stacks (NOLOAD) : ALIGN(16)
    {
        __boot_stacks_bottom = .;
        . += 4 * 64K;
        __boot_stacks_top = .;
    } > RAM :data

    .page_pool (NOLOAD) : ALIGN(4096)
    {
        __page_pool_start = .;
        . += 1024M;
        __page_pool_end = .;
    } > RAM :data
    __kernel_end = .;

    /DISCARD/ :
    {
        *(.comment)
        *(.note.GNU-stack .note.gnu.property)
        *(.eh_frame .eh_frame_hdr .gcc_except_table .gcc_except_table.*)
        *(.swift1_autolink_entries)
    }

    ASSERT((exception_vectors & 2047) == 0, "VBAR must be 2 KiB aligned")
    ASSERT((__heap_start & 4095) == 0, "Heap must be 4 KiB aligned")
    ASSERT((__heap_end - __heap_start) == 256M, "Heap must be exactly 256 MiB")
    ASSERT((__boot_stacks_bottom & 15) == 0, "Boot stacks must be 16-byte aligned")
    ASSERT((__boot_stacks_top - __boot_stacks_bottom) == 256K, "Need four 64 KiB boot stacks")
    ASSERT((__irq_stacks_bottom & 15) == 0, "IRQ stacks must be 16-byte aligned")
    ASSERT((__irq_stacks_top - __irq_stacks_bottom) == 256K, "Need four 64 KiB IRQ stacks")
    ASSERT((__page_pool_start & 4095) == 0, "Page pool must be 4 KiB aligned")
    ASSERT((__page_pool_end - __page_pool_start) == 1024M, "Page pool must be exactly 1 GiB")
    ASSERT(__page_pool_end <= 0xC0000000, "Page pool must not overlap the desktop archive")
    ASSERT(__kernel_end <= ORIGIN(RAM) + LENGTH(RAM), "Kernel exceeds QEMU RAM")
}
