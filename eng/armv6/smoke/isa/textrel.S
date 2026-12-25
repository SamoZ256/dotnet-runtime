@ An absolute address in a code section, which a shared library can only relocate by
@ writing to its text.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text
.global textrel
.type textrel, %function
textrel:
    ldr r0, 1f
    bx lr
1:
    .word external
