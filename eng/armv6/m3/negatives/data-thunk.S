@ The thunk that ILC writes for an undefined symbol, TARGET$thunk: b TARGET, for TARGET, a
@ preprocessor definition: m3_function, a function, or m3_data, data, whose address code would then
@ load as that of the thunk.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
#define CAT(a, b) a##b
#define THUNK CAT(TARGET, $thunk)

.text
.global main
.type main, %function
main:
    mov r0, #0
    bx lr

.global m3_function
.type m3_function, %function
m3_function:
    bx lr

.section .text.thunks, "ax", %progbits
.balign 4
.global THUNK
.hidden THUNK
.type THUNK, %function
THUNK:
    b TARGET

.data
.global m3_data
.type m3_data, %object
m3_data:
    .word 42

.section .note.GNU-stack, "", %progbits
