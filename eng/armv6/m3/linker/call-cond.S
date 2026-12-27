@ A BLNE with R_ARM_CALL instead of R_ARM_JUMP24: R_ARM_CALL is for BL and BLX only, and
@ lld writes it as an unconditional BL. call_cond returns 0x5a from near_target if its
@ argument is not 0, and 0 otherwise.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text

.global call_cond
.type call_cond, %function
call_cond:
    push {r4, lr}
    mov r1, r0
    mov r0, #0
    cmp r1, #0
call_cond_site:
    .reloc ., R_ARM_CALL, near_target
    .inst 0x1bfffffe            @ blne .
    pop {r4, pc}
