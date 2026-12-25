.syntax unified
.arch armv6zk
.fpu vfp
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.global _start
.text
_start:
    mov r0, #0x3f800000
    vmov s0, r0
    vadd.f32 s1, s0, s0
    vmov r1, s1
    cmp r1, #0x40000000
    moveq r0, #0
    movne r0, #1
    mov r7, #1
    svc #0
.section .note.GNU-stack,"",%progbits
