@ An A32 function symbol in the middle of an instruction.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text
.global aligned_code
.type aligned_code, %function
aligned_code:
    nop
    bx lr
.global misaligned_function
.type misaligned_function, %function
.set misaligned_function, aligned_code + 2
