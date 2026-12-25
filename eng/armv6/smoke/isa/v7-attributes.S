@ Code that ARM1176 runs. isa-selftest.sh assembles it for ARMv7, so that the build
@ attributes ask for more than ARM1176 implements.
.syntax unified
.arm
.text
.global v7_attributes
.type v7_attributes, %function
v7_attributes:
    bx lr
