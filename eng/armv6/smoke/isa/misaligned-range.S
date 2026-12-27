@ An $a mapping range that starts two bytes into a word, after data.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text
.global misaligned_range
.type misaligned_range, %function
misaligned_range:
    bx lr
    .byte 0, 0
"$a.misaligned_range":
    .byte 0x1e, 0xff, 0x2f, 0xe1    @ bx lr
