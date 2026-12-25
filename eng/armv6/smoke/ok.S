.syntax unified
.arch armv6zk
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.global _start
.text
_start:
    mov r0, #0
    mov r7, #1
    svc #0
.section .note.GNU-stack,"",%progbits
