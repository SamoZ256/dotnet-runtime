@ main calls CALLEE across FAR_PADDING bytes, more than BL reaches, so the linker adds a thunk,
@ which overwrites r12. Both are preprocessor definitions.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1

.text
.global main
.type main, %function
main:
    push {r4, lr}
    bl CALLEE
    mov r0, #0
    pop {r4, pc}

.section .text.far_padding, "ax", %progbits
    .space FAR_PADDING

.section .text.callee, "ax", %progbits
.global CALLEE
.type CALLEE, %function
CALLEE:
    bx lr

.section .note.GNU-stack, "", %progbits
