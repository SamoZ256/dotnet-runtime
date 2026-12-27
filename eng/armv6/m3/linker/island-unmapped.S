@ An island whose word no $d mapping symbol marks. Its target precedes it by a few bytes,
@ so that the linked word, 0xffffffxx, is no ARMv6 instruction.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.include "island.inc"
.text

.global unmapped_target
.type unmapped_target, %function
unmapped_target:
    bx lr

.global unmapped_island
.type unmapped_island, %function
unmapped_island:
    island_unmapped r0, unmapped_target
    bx lr
