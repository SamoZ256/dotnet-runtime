@ A function that uses D16-D31, like libunwind's Registers_arm::saveVFPv3.
.syntax unified
.arm
.text
.global save_high
.type save_high, %function
save_high:
.fpu vfpv3
    vstmia r0, {d16-d31}
.fpu vfp
    bx lr
