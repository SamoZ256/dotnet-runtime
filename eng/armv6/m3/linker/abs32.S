@ An absolute address in a code section (R_ARM_ABS32), which a PIE can only relocate by
@ writing to its text.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text

.global abs32_load
.type abs32_load, %function
abs32_load:
    ldr r0, 1f
    bx lr
1:
    .word extern_data
