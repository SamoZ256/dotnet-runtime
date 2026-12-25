.syntax unified
.arch armv6kz
.fpu vfp
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.global _start
.text
_start:
    sub sp, sp, #16
    mov r1, #0
    mov r2, #1
    mov r3, #0
    ldrexd r4, r5, [sp]
    strexd r1, r2, r3, [sp]
    clrex
    mov r0, #0
    mcr p15, 0, r0, c7, c10, 5      @ data memory barrier
    mcr p15, 0, r0, c7, c10, 4      @ data synchronization barrier
    mcr p15, 0, r0, c7, c5, 4       @ flush prefetch buffer
    mrc p15, 0, r0, c13, c0, 3      @ TPIDRURO (thread pointer)
    ldr ip, =0xffff0fa0             @ __kuser_memory_barrier
    blx ip
    adr r0, one
    vldr d0, [r0]
    vadd.f64 d1, d0, d0
    vsqrt.f64 d2, d1
    vcvt.s32.f64 s6, d2
    vmov r0, s6
    vcmp.f64 d2, d0
    vmrs APSR_nzcv, fpscr
    movle r0, #2
    cmp r0, #1
    moveq r0, #0
    movne r0, #1
    mov r7, #1
    svc #0
    .ltorg
    .align 3
one:
    .double 1.0
.section .note.GNU-stack,"",%progbits
