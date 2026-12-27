@ A function that no fixture calls, in an object assembled for ARMv7-A: an input tagged
@ Tag_CPU_arch v7.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text

.global v7_tagged
.type v7_tagged, %function
v7_tagged:
    bx lr
