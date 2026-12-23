.syntax unified
.arch armv6zk
.arm
.global _start
.text
_start:
    mov r0, #0
    mov r7, #1
    svc #0
.section .note.GNU-stack,"",%progbits
