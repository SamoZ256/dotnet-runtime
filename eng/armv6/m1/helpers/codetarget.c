// MiscHelpers.cpp: RhGetCodeTarget, which returns the address an unboxing stub or a jump stub
// jumps to. It only reads the stubs, so they are data here.
#include "harness.h"

// RuntimeInstance.cpp. RhGetCodeTarget decodes only code in the unboxing stub regions of the
// runtime instance, which are all that it and RegisterUnboxingStubs use of the instance.
extern void *g_pTheRuntimeInstance;
bool RegisterUnboxingStubs(void *start, uint32_t size);
uint8_t *RhGetCodeTarget(uint8_t *code);

static uintptr_t runtime_instance[64];
static uint32_t region[64];
static uint32_t outside[8];

// The contents of the indirection cells, which are the first and the last word of the region.
#define CELL_BEFORE 0x7A26E7C0u
#define CELL_AFTER  0x7A26E7C1u

static void expect_target(const char *what, const void *code, uintptr_t expected)
{
    check_eq((uintptr_t)RhGetCodeTarget((uint8_t *)code), expected, "%s", what);
}

#ifdef __thumb__

// The Thumb-2 stubs of linux-arm, whose addresses have the Thumb bit.

// b.w to, at the halfwords at[0] and at[1]: offset = SignExtend(S:I1:I2:imm10:imm11:'0'),
// relative to at + 4, with J1 = NOT(I1) XOR S and J2 = NOT(I2) XOR S.
static void thumb_b_w(uint16_t *at, uintptr_t to)
{
    uint32_t offset = to - ((uintptr_t)at + 4);
    uint32_t s = (offset >> 24) & 1, i1 = (offset >> 23) & 1, i2 = (offset >> 22) & 1;
    at[0] = (uint16_t)(0xF000u | (s << 10) | ((offset >> 12) & 0x3FFu));
    at[1] = (uint16_t)(0x9000u | (((~i1 ^ s) & 1) << 13) | (((~i2 ^ s) & 1) << 11) | ((offset >> 1) & 0x7FFu));
}

// movw r12, #lo16; movt r12, #hi16 at the halfwords at[0] to at[3].
static void thumb_mov32_r12(uint16_t *at, uint32_t value)
{
    for (unsigned i = 0; i < 2; i++) {
        uint32_t imm16 = (value >> (16 * i)) & 0xFFFFu;
        at[2 * i] = (uint16_t)((i == 0 ? 0xF240u : 0xF2C0u) | (((imm16 >> 11) & 1) << 10) | (imm16 >> 12));
        at[2 * i + 1] = (uint16_t)((((imm16 >> 8) & 7) << 12) | (12u << 8) | (imm16 & 0xFFu));
    }
}

#define THUMB_ADDS_R0_4   0x3004u
#define THUMB_LDR_PC_R12  0xF8DCu   // ldr.w pc, [r12], with the halfword 0xF000
#define THUMB_BX_R12      0x4760u

static void check_stubs(void)
{
    uintptr_t base = (uintptr_t)region;
    uint16_t *s = (uint16_t *)&region[8];

    s[0] = THUMB_ADDS_R0_4;
    thumb_b_w(&s[1], base + 0x1000);
    expect_target("unboxing stub", (uint8_t *)s + 1, (base + 0x1000) | 1);
    thumb_b_w(&s[1], base - 0x1000);
    expect_target("unboxing stub, jump backward", (uint8_t *)s + 1, (base - 0x1000) | 1);

    s = (uint16_t *)&region[16];
    thumb_mov32_r12(s, (uintptr_t)&region[0]);
    s[4] = THUMB_LDR_PC_R12;
    s[5] = 0xF000u;
    expect_target("indirect jump stub", (uint8_t *)s + 1, CELL_BEFORE);
    thumb_mov32_r12(s, (uintptr_t)(base + 0x3001));
    s[4] = THUMB_BX_R12;
    expect_target("jump stub", (uint8_t *)s + 1, base + 0x3001);

    s = (uint16_t *)&region[24];
    s[0] = THUMB_ADDS_R0_4;
    thumb_mov32_r12(&s[1], (uintptr_t)&region[63]);
    s[5] = THUMB_LDR_PC_R12;
    s[6] = 0xF000u;
    expect_target("unboxing stub, indirect jump", (uint8_t *)s + 1, CELL_AFTER);

    // A relative jump is a stub only after the unboxing sequence.
    s = (uint16_t *)&region[32];
    thumb_b_w(s, base + 0x1000);
    expect_target("b.w alone", (uint8_t *)s + 1, (uintptr_t)s + 1);

    s = (uint16_t *)outside;
    s[0] = THUMB_ADDS_R0_4;
    thumb_b_w(&s[1], base + 0x1000);
    expect_target("unboxing stub outside the region", (uint8_t *)s + 1, (uintptr_t)s + 1);
}

#else

// The A32 stubs of ARMv6, whose addresses do not have the Thumb bit.

// b to, at at: offset = SignExtend(imm24:'00'), relative to at + 8.
static uint32_t a32_b(const uint32_t *at, uintptr_t to)
{
    return 0xEA000000u | (((to - ((uintptr_t)at + 8)) >> 2) & 0xFFFFFFu);
}

#define A32_ADD_R0_R0_4     0xE2800004u
#define A32_LDR_R12_PC_4    0xE59FC004u
#define A32_ADD_R12_PC_R12  0xE08FC00Cu
#define A32_LDR_PC_R12      0xE59CF000u

// ldr r12, [pc, #4]; add r12, pc, r12; ldr pc, [r12]; .word cell - (address of the .word)
static void a32_indirect_jump(uint32_t *at, const void *cell)
{
    at[0] = A32_LDR_R12_PC_4;
    at[1] = A32_ADD_R12_PC_R12;
    at[2] = A32_LDR_PC_R12;
    at[3] = (uint32_t)((uintptr_t)cell - (uintptr_t)&at[3]);
}

static void check_stubs(void)
{
    uintptr_t base = (uintptr_t)region;
    uint32_t *s = &region[8];

    s[0] = A32_ADD_R0_R0_4;
    s[1] = a32_b(&s[1], base + 0x1000);
    expect_target("unboxing stub", s, base + 0x1000);
    s[1] = a32_b(&s[1], base - 0x1000);
    expect_target("unboxing stub, jump backward", s, base - 0x1000);

    s = &region[16];
    s[0] = a32_b(&s[0], base + 0x2000);
    expect_target("jump stub", s, base + 0x2000);
    s[0] = 0xEA7FFFFFu;
    expect_target("jump stub, farthest forward", s, (uintptr_t)s + 8 + 0x1FFFFFCu);
    s[0] = 0xEA800000u;
    expect_target("jump stub, farthest backward", s, (uintptr_t)s + 8 - 0x2000000u);

    s = &region[24];
    a32_indirect_jump(s, &region[0]);
    expect_target("indirect jump stub, cell before it", s, CELL_BEFORE);
    a32_indirect_jump(s, &region[63]);
    expect_target("indirect jump stub, cell after it", s, CELL_AFTER);

    s = &region[32];
    s[0] = A32_ADD_R0_R0_4;
    a32_indirect_jump(&s[1], &region[0]);
    expect_target("unboxing stub, indirect jump", s, CELL_BEFORE);

    // Anything else is returned as it is.
    s = &region[40];
    s[0] = 0xEB000000u | (a32_b(&s[0], base + 0x1000) & 0xFFFFFFu);
    expect_target("bl", s, (uintptr_t)s);
    s[0] = 0x1A000000u | (a32_b(&s[0], base + 0x1000) & 0xFFFFFFu);
    expect_target("bne", s, (uintptr_t)s);
    s[0] = 0xE2800008u;
    s[1] = a32_b(&s[1], base + 0x1000);
    expect_target("add r0, r0, #8; b", s, (uintptr_t)s);
    a32_indirect_jump(s, &region[0]);
    s[0] = 0xE59F3004u;
    expect_target("indirect jump through r3", s, (uintptr_t)s);
    a32_indirect_jump(s, &region[0]);
    s[2] = 0xE59CF004u;
    expect_target("indirect jump through the cell + 4", s, (uintptr_t)s);
    // adds r0, #4; b.w
    s[0] = 0xF0003004u;
    s[1] = 0x0000B800u;
    expect_target("Thumb-2 unboxing stub", s, (uintptr_t)s);

    outside[0] = A32_ADD_R0_R0_4;
    outside[1] = a32_b(&outside[1], base + 0x1000);
    expect_target("unboxing stub outside the region", outside, (uintptr_t)outside);
}

#endif

// Stubs in the unboxing stub region are decoded in the instruction set of managed code.
void test_code_target(void)
{
    g_pTheRuntimeInstance = runtime_instance;
    if (!RegisterUnboxingStubs(region, sizeof(region))) {
        fail("RegisterUnboxingStubs");
        return;
    }
    region[0] = CELL_BEFORE;
    region[63] = CELL_AFTER;
    check_stubs();
}
