#include "harness.h"

.syntax unified
// clang assembles .S files in ARM state even with -mthumb.
#ifdef __thumb__
.thumb
#define PC_BIAS 4
#else
.arm
#define PC_BIAS 8
#endif
.text

// void harness_invoke(struct call *c)
//
// The M1 helpers shim (m1/helpers/shim.S) extended to the managed calling convention:
// loads FPSCR, d0-d15, r4-r11 and r0-r3 from c, switches to c->sp, calls c->fn and stores
// r0, r1, d0, r4-r11, d8-d15, FPSCR and sp as the method returned them.
.global harness_invoke
.type harness_invoke, %function
.p2align 2
harness_invoke:
    push    {r4-r11, lr}
    vpush   {d8-d15}
    sub     sp, sp, #4
    mov     r1, sp
    str     r1, [r0, #CALL_SAVED_SP]
    ldr     r1, [r0, #CALL_FPSCR_IN]
    vmsr    fpscr, r1
    add     r1, r0, #CALL_D0
    vldm    r1, {d0-d7}
    add     r1, r0, #CALL_D8_IN
    vldm    r1, {d8-d15}
    add     r1, r0, #CALL_CALLEE_IN
    ldm     r1, {r4-r11}
    ldr     r1, [r0, #CALL_SP]
    mov     sp, r1
    ldr     lr, [r0, #CALL_FN]
    ldr     r3, [r0, #(CALL_R0 + 12)]
    ldr     r2, [r0, #(CALL_R0 + 8)]
    ldr     r1, [r0, #(CALL_R0 + 4)]
    ldr     r0, [r0, #CALL_R0]
    blx     lr
    ldr     r12, .Lcurrent
.Lbase:
    add     r12, pc
    ldr     r12, [r12]
    str     r0, [r12, #CALL_RESULT]
    str     r1, [r12, #(CALL_RESULT + 4)]
    mov     r0, sp
    str     r0, [r12, #CALL_SP_AFTER]
    add     r0, r12, #CALL_D0_OUT
    vstr    d0, [r0]
    add     r0, r12, #CALL_CALLEE_OUT
    stm     r0, {r4-r11}
    add     r0, r12, #CALL_D8_OUT
    vstm    r0, {d8-d15}
    vmrs    r0, fpscr
    str     r0, [r12, #CALL_FPSCR_OUT]
    ldr     r0, [r12, #CALL_SAVED_SP]
    mov     sp, r0
    add     sp, sp, #4
    vpop    {d8-d15}
    pop     {r4-r11, pc}
.p2align 2
.Lcurrent:
    .word   harness_current - (.Lbase + PC_BIAS)
.size harness_invoke, .-harness_invoke

.section .note.GNU-stack,"",%progbits
