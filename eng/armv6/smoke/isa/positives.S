@ Instructions that ARM1176JZF-S implements, including the ARMv6K exclusives, hints,
@ CP14 and CP15 accesses, and data in a code section. armv6-isa-check.py must accept them.
.syntax unified
.arm
.fpu vfp
.eabi_attribute Tag_ABI_VFP_args, 1
.text
.global positives
.type positives, %function
positives:
    ldrexd r0, r1, [r2]
    strexd r3, r0, r1, [r2]
    ldrexb r0, [r2]
    strexb r3, r0, [r2]
    ldrexh r0, [r2]
    strexh r3, r0, [r2]
    clrex
    mcr p15, 0, r0, c7, c10, 5
    mcr p15, 0, r0, c7, c10, 4
    mcr p15, 0, r0, c7, c5, 4
    mrc p15, 0, r0, c13, c0, 3
    mcrr p15, 0, r1, r0, c14
    mrc p14, 0, r0, c0, c0, 0
    yield
    wfe
    sev
    nop
    smlad r0, r1, r2, r3
    umaal r0, r1, r2, r3
    rev r0, r1
    uxtb16 r0, r1
    usat16 r0, #8, r1
    pld [r0]
    ldrt r0, [r1], #4
    vadd.f64 d0, d1, d2
    vadd.f32 s0, s1, s2
    vcmp.f64 d0, #0
    vmrs APSR_nzcv, fpscr
    vcvt.s32.f64 s0, d1
    vmov.32 d0[1], r0
    vmov r0, r1, d15
    vpush {d8-d15}
    vldmia r0, {d8-d15}
    fstmiax r0, {d0-d15}
    vpop {d8-d15}
    ldr r0, =0x12345678
    bx lr
    udf #0
    .ltorg
    .size positives, . - positives

.global after_pool
.type after_pool, %function
after_pool:
    adr r0, table
    bx lr
table:
    .word 0xe3001234        @ movw r0, #0x1234 as data
    .size after_pool, . - after_pool
