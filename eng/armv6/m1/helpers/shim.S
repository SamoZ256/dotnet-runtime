#include "harness.h"

.syntax unified
// clang assembles .S files in ARM state even with -mthumb.
#ifdef __thumb__
.thumb
#else
.arm
#endif
.text

// void harness_invoke(struct call *c)
//
// Loads r0-r3, r12 and r4-r11 from c, optionally switches to c->sp, calls c->fn and
// stores r0, r1, r4-r11 and sp as the helper returned them. c itself is kept on the
// stack the helper runs on, so a helper that does not balance the stack crashes here.
.global harness_invoke
.type harness_invoke, %function
.p2align 2
harness_invoke:
    push    {r4-r11, lr}
    sub     sp, sp, #4
    mov     r1, sp
    str     r1, [r0, #CALL_SAVED_SP]
    ldr     r1, [r0, #CALL_SP]
    cmp     r1, #0
    beq     1f
    mov     sp, r1
1:
    push    {r0, r1}
    add     r1, r0, #CALL_CALLEE_IN
    ldm     r1, {r4-r11}
    mov     r1, sp
    str     r1, [r0, #CALL_SP_AT_CALL]
    ldr     r12, [r0, #CALL_R12]
    ldr     lr, [r0, #CALL_FN]
    ldr     r3, [r0, #(CALL_R0 + 12)]
    ldr     r2, [r0, #(CALL_R0 + 8)]
    ldr     r1, [r0, #(CALL_R0 + 4)]
    ldr     r0, [r0, #CALL_R0]
    blx     lr
.global harness_invoke_return
harness_invoke_return:
    mov     r3, sp
    pop     {r2, r12}
    str     r3, [r2, #CALL_SP_AFTER]
    str     r0, [r2, #CALL_RESULT]
    str     r1, [r2, #(CALL_RESULT + 4)]
    add     r3, r2, #CALL_CALLEE_OUT
    stm     r3, {r4-r11}
    ldr     r3, [r2, #CALL_SAVED_SP]
    mov     sp, r3
    add     sp, sp, #4
    pop     {r4-r11, pc}
.size harness_invoke, .-harness_invoke

.section .note.GNU-stack,"",%progbits
