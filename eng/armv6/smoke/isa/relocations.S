@ Each relocation that --relocations armv6 allows, in its place: calls and branches in $a
@ ranges, a PC-relative address in a $d range, an absolute address in data, and the
@ exception index entry of the function.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text
.global relocations
.type relocations, %function
relocations:
    .fnstart
    push {r4, lr}
    .save {r4, lr}
    bl external
    cmp r0, #0
    blne external
    ldr r0, [pc, #4]
    add r0, pc, r0
    b .+8
    .word external - .
    pop {r4, lr}
    b external
    .fnend

.data
    .word external
