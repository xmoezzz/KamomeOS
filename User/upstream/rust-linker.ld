/* Rust std retains unwind/backtrace metadata even with panic=abort. */
OUTPUT_FORMAT(elf64-littleaarch64)
OUTPUT_ARCH(aarch64)
ENTRY(_start)

PHDRS {
    phdr PT_PHDR PHDRS FLAGS(4);
    headers PT_LOAD FILEHDR PHDRS FLAGS(4);
    text PT_LOAD FLAGS(5);
    rodata PT_LOAD FLAGS(4);
    data PT_LOAD FLAGS(6);
    tls PT_TLS FLAGS(4);
    unwind PT_GNU_EH_FRAME FLAGS(4);
    stack PT_GNU_STACK FLAGS(6);
}

SECTIONS {
    . = 0x100000000 + SIZEOF_HEADERS;
    .headers_pad : { BYTE(0) } :headers
    .text : ALIGN(4096) {
        *(.text .text.*)
        KEEP(*(.init))
        KEEP(*(.fini))
    } :text
    .rodata : ALIGN(4096) {
        *(.rodata .rodata.*)
        *(.gcc_except_table .gcc_except_table.*)
        . = ALIGN(8);
        /* musl's shared crt_arch.h takes the address of weak _DYNAMIC even
           for static crt1. Address zero is beyond ADRP range above 4 GiB.
           Give it an empty DT_NULL table; there is no PT_DYNAMIC segment. */
        PROVIDE_HIDDEN(_DYNAMIC = .);
        QUAD(0) QUAD(0)
    } :rodata
    .eh_frame_hdr : ALIGN(8) { *(.eh_frame_hdr) } :rodata :unwind
    .eh_frame : ALIGN(8) { KEEP(*(.eh_frame)) } :rodata
    .data : ALIGN(4096) {
        *(.data .data.*)
        *(.got .got.*)
        . = ALIGN(8);
        PROVIDE_HIDDEN(__preinit_array_start = .);
        KEEP(*(.preinit_array .preinit_array.*))
        PROVIDE_HIDDEN(__preinit_array_end = .);
        PROVIDE_HIDDEN(__init_array_start = .);
        KEEP(*(SORT_BY_INIT_PRIORITY(.init_array.*))) KEEP(*(.init_array))
        PROVIDE_HIDDEN(__init_array_end = .);
        PROVIDE_HIDDEN(__fini_array_start = .);
        KEEP(*(SORT_BY_INIT_PRIORITY(.fini_array.*))) KEEP(*(.fini_array))
        PROVIDE_HIDDEN(__fini_array_end = .);
    } :data
    .tdata : ALIGN(16) { *(.tdata .tdata.*) } :data :tls
    .tbss (NOLOAD) : ALIGN(16) { *(.tbss .tbss.*) *(.tcommon) } :data :tls
    .bss (NOLOAD) : ALIGN(4096) {
        __bss_start = .;
        *(.bss .bss.*) *(COMMON)
    } :data
    . = ALIGN(4096);
    _end = .;
    PROVIDE(end = .);
    PROVIDE(__ehdr_start = 0x100000000);
    /DISCARD/ : { *(.comment) *(.note*) }
}
