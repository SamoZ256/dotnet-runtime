@ The targets in another object than their references.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1

.text
.global near_target
.type near_target, %function
near_target:
    mov r0, #0x5a
    bx lr

.data
.global extern_data
.type extern_data, %object
extern_data:
    .word 0
