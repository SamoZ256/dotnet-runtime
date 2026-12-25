@ An A32 branch to a Thumb function, which lld routes through a thunk. If any input
@ is ARMv7, lld writes the thunk with MOVW and MOVT.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text
.global _start
.type _start, %function
_start:
    b thumb1
