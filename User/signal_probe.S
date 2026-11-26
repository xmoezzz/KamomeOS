/* Preserve all SIMD lanes and callee-saved GPRs across real signal delivery. */
.text
.global signal_smash_handler
signal_smash_handler:
    str x30,[sp,#-16]!
    msr fpcr,xzr
    msr fpsr,xzr
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
      movi v\n\().16b,#0xa5
    .endr
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29
      mov x\n,#0xab
    .endr
    ldr x30,[sp],#16
    ret
.global signal_register_probe
signal_register_probe:
    sub sp,sp,#256
    str x0,[sp,#224]
    mrs x2,fpcr
    str x2,[sp,#232]
    mrs x2,fpsr
    str x2,[sp,#240]
    stp x19,x20,[sp]
    stp x21,x22,[sp,#16]
    stp x23,x24,[sp,#32]
    stp x25,x26,[sp,#48]
    stp x27,x28,[sp,#64]
    stp x29,x30,[sp,#80]
    stp q8,q9,[sp,#96]
    stp q10,q11,[sp,#128]
    stp q12,q13,[sp,#160]
    stp q14,q15,[sp,#192]
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
      movi v\n\().16b,#0x5a
    .endr
    mov x2,#0x400000
    msr fpcr,x2
    mov x2,#0x8000000
    msr fpsr,x2
    .irp n,2,3,4,5,6,7,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30
      mov x\n,#\n
    .endr
    ldr x0,[sp,#224]
    mov x1,#10
    mov x8,#129
    svc #0
    cbnz x0,.Lbad
    cmp x1,#10
    b.ne .Lbad
    cmp x8,#129
    b.ne .Lbad
    .irp n,2,3,4,5,6,7,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30
      cmp x\n,#\n
      b.ne .Lbad
    .endr
    mrs x2,fpcr
    mov x3,#0x400000
    cmp x2,x3
    b.ne .Lbad
    mrs x2,fpsr
    mov x3,#0x8000000
    cmp x2,x3
    b.ne .Lbad
    ldr x3,=0x5a5a5a5a5a5a5a5a
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
      umov x2,v\n\().d[0]
      cmp x2,x3
      b.ne .Lbad
      umov x2,v\n\().d[1]
      cmp x2,x3
      b.ne .Lbad
    .endr
    mov x0,#0
    b .Ldone
.Lbad:
    mov x0,#1
.Ldone:
    ldr x2,[sp,#232]
    msr fpcr,x2
    ldr x2,[sp,#240]
    msr fpsr,x2
    ldp q8,q9,[sp,#96]
    ldp q10,q11,[sp,#128]
    ldp q12,q13,[sp,#160]
    ldp q14,q15,[sp,#192]
    ldp x19,x20,[sp]
    ldp x21,x22,[sp,#16]
    ldp x23,x24,[sp,#32]
    ldp x25,x26,[sp,#48]
    ldp x27,x28,[sp,#64]
    ldp x29,x30,[sp,#80]
    add sp,sp,#256
    ret
.global signal_test_restorer
signal_test_restorer:
    mov x8,#139
    svc #0
    brk #0
.section .note.GNU-stack,"",%progbits
