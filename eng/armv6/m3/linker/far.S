@ BL (R_ARM_CALL) and B (R_ARM_JUMP24) to far_probe, and an island that loads its address,
@ across FAR_PADDING bytes (--defsym), which must exceed the 32 MiB reach of B and BL.
@ far_probe stores the registers it is entered with in probe_record; the callers enter it
@ with rN = 0xa0 + N for r0-r12, and store their sp in probe_record after it returns.
.syntax unified
.arm
.eabi_attribute Tag_ABI_VFP_args, 1
.include "island.inc"

.macro pattern
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12
    mov r\n, #(0xa0 + \n)
    .endr
.endm

.text

.global far_bl
.type far_bl, %function
far_bl:
    push {r4-r11, lr}
    pattern
far_bl_site:
    bl far_probe
.global far_bl_return
far_bl_return:
    island r0, probe_record
    str sp, [r0, #60]
    pop {r4-r11, pc}

.global far_b
.type far_b, %function
far_b:
    push {r4-r11, lr}
    pattern
    adr lr, .Lfar_b_return
far_b_site:
    b far_probe
.Lfar_b_return:
.global far_b_return
far_b_return:
    island r0, probe_record
    str sp, [r0, #60]
    pop {r4-r11, pc}

.global island_far
.type island_far, %function
island_far:
    island r0, far_probe
    bx lr

.section .text.far_padding, "ax", %progbits
    .space FAR_PADDING

.section .text.far_probe, "ax", %progbits
.global far_probe
.type far_probe, %function
far_probe:
    stmdb sp!, {r0-r12, lr}
    island r0, probe_record
    mov r1, sp
    ldmia r1!, {r2-r8}
    stmia r0!, {r2-r8}
    ldmia r1!, {r2-r8}
    stmia r0!, {r2-r8}
    add r2, sp, #56
    str r2, [r0]
    ldmia sp!, {r0-r12, lr}
    bx lr

.bss
.global probe_record
.type probe_record, %object
.size probe_record, 64
probe_record:
    .space 64
