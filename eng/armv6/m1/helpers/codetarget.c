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

// RhGetCodeTarget reads the code that a stub jumps to, which may be a linker thunk. The stubs are in
// the middle of this buffer, so that every jump lands in it, up to 32 MiB away either way.
static uint32_t space[(64u << 20) / 4 + 1024];
#define STUBS (&space[(32u << 20) / 4])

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

// The range extension thunks of position-independent ARMv6 code, which the linker puts between a
// branch and a target more than 32 MiB away. lld's __ARMv4PILongBXThunk_<symbol>:
// ldr r12, [pc, #4]; add r12, pc, r12; bx r12; .word to - (address of the .word)
static void lld_thunk(uint32_t *at, uintptr_t to)
{
    at[0] = A32_LDR_R12_PC_4;
    at[1] = A32_ADD_R12_PC_R12;
    at[2] = 0xE12FFF1Cu;
    at[3] = (uint32_t)(to - (uintptr_t)&at[3]);
}

// GNU ld's __<symbol>_veneer: ldr r12, [pc]; add pc, pc, r12; .word to - (address of the add + 8)
static void bfd_veneer(uint32_t *at, uintptr_t to)
{
    at[0] = 0xE59FC000u;
    at[1] = 0xE08FF00Cu;
    at[2] = (uint32_t)(to - ((uintptr_t)&at[1] + 8));
}

// The thunk of both linkers when the image is not position independent (-no-pie), lld's
// __ARMv5LongLdrPcThunk_<symbol> and GNU ld's __<symbol>_veneer: ldr pc, [pc, #-4]; .word to
static void absolute_thunk(uint32_t *at, uintptr_t to)
{
    at[0] = 0xE51FF004u;
    at[1] = (uint32_t)to;
}

// A code manager whose one method starts at method_start. RuntimeInstance::FindMethodStartAddress
// calls its virtual functions FindMethodInfo and GetMethodStartAddress, which are at these slots of
// ICodeManager's vtable on ARM.
#define SLOT_FIND_METHOD_INFO          1
#define SLOT_GET_METHOD_START_ADDRESS  12
#define CODE_MANAGER_SLOTS             16
void RegisterCodeManager(void *code_manager, void *start, uint32_t size);

typedef void (*virtual_function)(void);
static virtual_function code_manager_vtable[CODE_MANAGER_SLOTS];
static virtual_function *code_manager = code_manager_vtable;
static void *method_start;

static uintptr_t unexpected_virtual_call(void)
{
    fail("RhGetCodeTarget called another ICodeManager function than FindMethodInfo and GetMethodStartAddress");
    return 0;
}

static bool find_method_info(void *self, void *pc, void *info)
{
    (void)self;
    (void)pc;
    (void)info;
    return true;
}

static void *get_method_start_address(void *self, void *info)
{
    (void)self;
    (void)info;
    return method_start;
}

static void register_method(void *start, uint32_t size)
{
    for (unsigned i = 0; i < CODE_MANAGER_SLOTS; i++)
        code_manager_vtable[i] = (virtual_function)unexpected_virtual_call;
    code_manager_vtable[SLOT_FIND_METHOD_INFO] = (virtual_function)find_method_info;
    code_manager_vtable[SLOT_GET_METHOD_START_ADDRESS] = (virtual_function)get_method_start_address;
    method_start = start;
    RegisterCodeManager(&code_manager, start, size);
}

static void check_stubs(void)
{
    uintptr_t base = (uintptr_t)STUBS;
    uint32_t *s = &STUBS[8];

    if (!RegisterUnboxingStubs(STUBS, 64 * sizeof(uint32_t))) {
        fail("RegisterUnboxingStubs");
        return;
    }

    s[0] = A32_ADD_R0_R0_4;
    s[1] = a32_b(&s[1], base + 0x1000);
    expect_target("unboxing stub", s, base + 0x1000);
    s[1] = a32_b(&s[1], base - 0x1000);
    expect_target("unboxing stub, jump backward", s, base - 0x1000);

    s = &STUBS[16];
    s[0] = a32_b(&s[0], base + 0x2000);
    expect_target("jump stub", s, base + 0x2000);
    s[0] = 0xEA7FFFFFu;
    expect_target("jump stub, farthest forward", s, (uintptr_t)s + 8 + 0x1FFFFFCu);
    s[0] = 0xEA800000u;
    expect_target("jump stub, farthest backward", s, (uintptr_t)s + 8 - 0x2000000u);

    s = &STUBS[24];
    a32_indirect_jump(s, &region[0]);
    expect_target("indirect jump stub, cell before it", s, CELL_BEFORE);
    a32_indirect_jump(s, &region[63]);
    expect_target("indirect jump stub, cell after it", s, CELL_AFTER);

    s = &STUBS[32];
    s[0] = A32_ADD_R0_R0_4;
    a32_indirect_jump(&s[1], &region[0]);
    expect_target("unboxing stub, indirect jump", s, CELL_BEFORE);

    // A jump to a linker thunk returns the target of the thunk.
    uint32_t *thunk = &STUBS[0x1000];
    uintptr_t far = base + 0x6000000u;
    uint32_t *unboxing = &STUBS[48];
    unboxing[0] = A32_ADD_R0_R0_4;
    unboxing[1] = a32_b(&unboxing[1], (uintptr_t)thunk);
    uint32_t *jump = &STUBS[56];
    jump[0] = a32_b(&jump[0], (uintptr_t)thunk);
    lld_thunk(thunk, far);
    expect_target("unboxing stub, lld thunk", unboxing, far);
    expect_target("jump stub, lld thunk", jump, far);
    lld_thunk(thunk, base - 0x6000000u);
    expect_target("jump stub, lld thunk backward", jump, base - 0x6000000u);
    bfd_veneer(thunk, far);
    expect_target("unboxing stub, GNU ld veneer", unboxing, far);
    expect_target("jump stub, GNU ld veneer", jump, far);
    bfd_veneer(thunk, base - 0x6000000u);
    expect_target("jump stub, GNU ld veneer backward", jump, base - 0x6000000u);
    absolute_thunk(thunk, far);
    expect_target("unboxing stub, thunk of a non-PIE link", unboxing, far);
    expect_target("jump stub, thunk of a non-PIE link", jump, far);
    absolute_thunk(thunk, base - 0x6000000u);
    expect_target("jump stub, thunk of a non-PIE link backward", jump, base - 0x6000000u);
    thunk[0] = a32_b(&thunk[0], base + 0x3000);
    expect_target("unboxing stub, lld thunk in branch range", unboxing, base + 0x3000);
    expect_target("jump stub, lld thunk in branch range", jump, base + 0x3000);

    // Code like a thunk that is not one.
    lld_thunk(thunk, far);
    thunk[2] = 0xE12FFF13u;
    expect_target("jump to ldr r12, [pc, #4]; add r12, pc, r12; bx r3", jump, (uintptr_t)thunk);
    bfd_veneer(thunk, far);
    thunk[1] = A32_ADD_R12_PC_R12;
    expect_target("jump to ldr r12, [pc]; add r12, pc, r12", jump, (uintptr_t)thunk);
    thunk[0] = 0xEB000000u | (a32_b(&thunk[0], base + 0x3000) & 0xFFFFFFu);
    expect_target("jump to bl", jump, (uintptr_t)thunk);
    absolute_thunk(thunk, far);
    thunk[0] = 0xE51FF008u;
    expect_target("jump to ldr pc, [pc, #-8]", jump, (uintptr_t)thunk);

    // Anything else is returned as it is.
    s = &STUBS[40];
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

    // An .ARM.exidx entry has no length, so the method before a thunk covers it, and the thunk is still
    // followed. A method can also start like a thunk, which is not. The code manager stays registered, so
    // this comes last.
    register_method(&thunk[-8], 12 * sizeof(uint32_t));
    lld_thunk(thunk, far);
    expect_target("jump to an lld thunk that a method covers", jump, far);
    bfd_veneer(thunk, far);
    expect_target("jump to a GNU ld veneer that a method covers", jump, far);
    absolute_thunk(thunk, far);
    expect_target("jump to a thunk of a non-PIE link that a method covers", jump, far);
    thunk[0] = a32_b(&thunk[0], base + 0x3000);
    expect_target("jump to an lld thunk in branch range that a method covers", jump, base + 0x3000);

    method_start = thunk;
    lld_thunk(thunk, far);
    expect_target("jump to a method that starts like an lld thunk", jump, (uintptr_t)thunk);
    bfd_veneer(thunk, far);
    expect_target("jump to a method that starts like a GNU ld veneer", jump, (uintptr_t)thunk);
    absolute_thunk(thunk, far);
    expect_target("jump to a method that starts like a thunk of a non-PIE link", jump, (uintptr_t)thunk);
    thunk[0] = a32_b(&thunk[0], base + 0x3000);
    expect_target("jump to a method that starts with b", jump, (uintptr_t)thunk);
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
