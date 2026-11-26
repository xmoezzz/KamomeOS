.section .text.start, "ax"
.balign 16
.global _start
.type _start, %function
_start:
    mov x29, xzr
    ldr x0, [sp]                  // argc
    add x1, sp, #8                // argv
    add x2, x1, x0, lsl #3
    add x2, x2, #8                // envp after argv[argc] == NULL
    bl __posix_start
    brk #0
.size _start, . - _start
.section .note.GNU-stack, "", %progbits
