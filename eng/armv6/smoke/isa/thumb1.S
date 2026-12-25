@ A Thumb-1 function. ARMv6 cores run it, but the runtime must be A32 only.
.syntax unified
.thumb
.text
.global thumb1
.type thumb1, %function
.thumb_func
thumb1:
    movs r0, #1
    bx lr
