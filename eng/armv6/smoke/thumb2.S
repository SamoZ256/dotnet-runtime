.syntax unified
.arch armv7-a
.arm
.global _start
.text
_start:
    blx thumb
.thumb
.thumb_func
thumb:
    ldr.w r1, [sp]
    movs r0, #0
    movs r7, #1
    svc #0
.section .note.GNU-stack,"",%progbits
