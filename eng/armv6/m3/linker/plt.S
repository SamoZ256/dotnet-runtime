@ BL (R_ARM_CALL) and B (R_ARM_JUMP24) to strlen in libc, through the PLT.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.text

.global plt_bl
.type plt_bl, %function
plt_bl:
    push {r4, lr}
    adr r0, message
plt_bl_site:
    bl strlen
    pop {r4, pc}

.global plt_b
.type plt_b, %function
plt_b:
    adr r0, message
plt_b_site:
    b strlen

message:
    .asciz "0123456789abcdefghijklmnopqrstuvwxyz"
