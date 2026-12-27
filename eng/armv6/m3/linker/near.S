@ Branches to near_target in another object, within reach: BL (R_ARM_CALL), and B, BLNE and
@ BNE (R_ARM_JUMP24). near_target returns 0x5a; the conditional ones branch if their
@ argument is not 0 and return 0 otherwise.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text

.global near_bl
.type near_bl, %function
near_bl:
    push {r4, lr}
near_bl_site:
    bl near_target
    pop {r4, pc}

.global near_b
.type near_b, %function
near_b:
near_b_site:
    b near_target

.global near_blne
.type near_blne, %function
near_blne:
    push {r4, lr}
    mov r1, r0
    mov r0, #0
    cmp r1, #0
near_blne_site:
    blne near_target
    pop {r4, pc}

.global near_bne
.type near_bne, %function
near_bne:
    cmp r0, #0
    mov r0, #0
near_bne_site:
    bne near_target
    bx lr
