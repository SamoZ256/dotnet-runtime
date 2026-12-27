@ Islands that load the address of a function in another section, of data in another
@ section, and of data in another object.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.include "island.inc"
.text

.global island_code
.type island_code, %function
island_code:
    island r0, code_target
    bx lr

.global island_data
.type island_data, %function
island_data:
    island r0, data_target
    bx lr

.global island_extern
.type island_extern, %function
island_extern:
    island r0, extern_data
    bx lr

.section .text.code_target, "ax", %progbits
.global code_target
.type code_target, %function
code_target:
    bx lr

.data
.global data_target
.type data_target, %object
data_target:
    .word 0
