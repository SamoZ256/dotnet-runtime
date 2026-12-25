@ An $a mapping range that ends in the middle of an instruction.
.syntax unified
.arm
.text
.global truncated_range
.type truncated_range, %function
truncated_range:
    bx lr
    .byte 0, 0
"$a.truncated_range":
    .byte 0, 0
