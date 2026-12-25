.syntax unified
.arch armv7-a
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.global _start
.text
_start:
    movw r0, #0x1234
    mov r0, #0
    mov r7, #1
    svc #0
.section .note.GNU-stack,"",%progbits
