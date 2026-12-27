@ A Thumb-2 B.W to an A32 function (R_ARM_THM_JUMP24), as the .text.thunks section of
@ the linux-arm ILC has for every external symbol. Assembled for ARMv6KZ, so that no input
@ of the link enables ARMv6T2 or later.
.syntax unified
.eabi_attribute Tag_ABI_VFP_args, 1
.thumb
.text

.global thumb_jump
.type thumb_jump, %function
.thumb_func
thumb_jump:
    .reloc ., R_ARM_THM_JUMP24, near_target
    .inst.w 0xf7ffbffe          @ b.w .
