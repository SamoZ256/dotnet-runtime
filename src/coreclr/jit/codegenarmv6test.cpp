// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

/*XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
XX                                                                           XX
XX                       ARMv6 (A32) Code Generator Tests                    XX
XX                                                                           XX
XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
*/
#include "jitpch.h"
#ifdef _MSC_VER
#pragma hdrstop
#endif

#if defined(TARGET_ARMV6) && defined(DEBUG)

#include "emit.h"
#include "codegen.h"

// The tests emit instructions through the emitter interface that codegen uses and print what they expect
// to the JIT's stdout, one line per instruction, for an external checker (eng/armv6/m2/emitter/check.py)
// to compare with the code the JIT produced:
//
//   A32SECTION <name>                     the records that follow belong to section <name>
//   A32TEST <index> <instruction>         <index> counts the words after the start marker; <instruction>
//                                         is in unified assembler syntax and is built from the operands
//   A32PRED <kind> <value> <name>=<0|1>   the answers of the immediate and offset predicates for <value>
//   A32NEG <name>                         a negative section, which must fail the compilation, starts
//   A32ERROR <index> <message>            the emitter did not produce what the test expects
//
// Branch targets are written as ".+<bytes>" or ".-<bytes>" relative to the branch.

// The general registers the tests use as operands. PC is only used where a test says so.
static const regNumber a32Regs[] = {REG_R0, REG_R1, REG_R2,  REG_R3,  REG_R4,  REG_R5, REG_R6, REG_R7,
                                    REG_R8, REG_R9, REG_R10, REG_R11, REG_R12, REG_SP, REG_LR};

static const instruction a32Branches[] = {INS_b,   INS_beq, INS_bne, INS_bhs, INS_blo, INS_bmi, INS_bpl, INS_bvs,
                                          INS_bvc, INS_bhi, INS_bls, INS_bge, INS_blt, INS_bgt, INS_ble, INS_bl};

static const char* a32RegName(regNumber reg)
{
    static const char* const names[] = {"r0", "r1", "r2",  "r3",  "r4",  "r5", "r6", "r7",
                                        "r8", "r9", "r10", "r11", "r12", "sp", "lr", "pc"};
    assert(emitter::isGeneralRegister(reg));
    return names[reg - REG_R0];
}

static const char* a32VfpRegName(regNumber reg, emitAttr size)
{
    static const char* const singles[] = {"s0",  "s1",  "s2",  "s3",  "s4",  "s5",  "s6",  "s7",  "s8",  "s9",  "s10",
                                          "s11", "s12", "s13", "s14", "s15", "s16", "s17", "s18", "s19", "s20", "s21",
                                          "s22", "s23", "s24", "s25", "s26", "s27", "s28", "s29", "s30", "s31"};
    static const char* const doubles[] = {"d0", "d1", "d2",  "d3",  "d4",  "d5",  "d6",  "d7",
                                          "d8", "d9", "d10", "d11", "d12", "d13", "d14", "d15"};
    assert(emitter::isFloatReg(reg));
    unsigned index = reg - REG_F0;
    if (size == EA_8BYTE)
    {
        assert((index % 2) == 0);
        return doubles[index / 2];
    }
    assert(size == EA_4BYTE);
    return singles[index];
}

static const char* a32Mnemonic(instruction ins)
{
    switch (ins)
    {
        case INS_add:
            return "add";
        case INS_sub:
            return "sub";
        case INS_rsb:
            return "rsb";
        case INS_adc:
            return "adc";
        case INS_sbc:
            return "sbc";
        case INS_and:
            return "and";
        case INS_orr:
            return "orr";
        case INS_eor:
            return "eor";
        case INS_bic:
            return "bic";
        case INS_mov:
            return "mov";
        case INS_mvn:
            return "mvn";
        case INS_cmp:
            return "cmp";
        case INS_cmn:
            return "cmn";
        case INS_tst:
            return "tst";
        case INS_teq:
            return "teq";
        case INS_lsl:
            return "lsl";
        case INS_lsr:
            return "lsr";
        case INS_asr:
            return "asr";
        case INS_ror:
            return "ror";
        case INS_mul:
            return "mul";
        case INS_mla:
            return "mla";
        case INS_smull:
            return "smull";
        case INS_umull:
            return "umull";
        case INS_smlal:
            return "smlal";
        case INS_umlal:
            return "umlal";
        case INS_sxtb:
            return "sxtb";
        case INS_sxth:
            return "sxth";
        case INS_uxtb:
            return "uxtb";
        case INS_uxth:
            return "uxth";
        case INS_ldr:
            return "ldr";
        case INS_str:
            return "str";
        case INS_ldrb:
            return "ldrb";
        case INS_strb:
            return "strb";
        case INS_ldrh:
            return "ldrh";
        case INS_strh:
            return "strh";
        case INS_ldrsb:
            return "ldrsb";
        case INS_ldrsh:
            return "ldrsh";
        case INS_push:
            return "push";
        case INS_pop:
            return "pop";
        case INS_b:
            return "b";
        case INS_bl:
            return "bl";
        case INS_beq:
            return "beq";
        case INS_bne:
            return "bne";
        case INS_bhs:
            return "bhs";
        case INS_blo:
            return "blo";
        case INS_bmi:
            return "bmi";
        case INS_bpl:
            return "bpl";
        case INS_bvs:
            return "bvs";
        case INS_bvc:
            return "bvc";
        case INS_bhi:
            return "bhi";
        case INS_bls:
            return "bls";
        case INS_bge:
            return "bge";
        case INS_blt:
            return "blt";
        case INS_bgt:
            return "bgt";
        case INS_ble:
            return "ble";
        case INS_vadd:
            return "vadd";
        case INS_vsub:
            return "vsub";
        case INS_vmul:
            return "vmul";
        case INS_vdiv:
            return "vdiv";
        case INS_vmov:
            return "vmov";
        case INS_vabs:
            return "vabs";
        case INS_vneg:
            return "vneg";
        case INS_vsqrt:
            return "vsqrt";
        case INS_vcmp:
            return "vcmp";
        case INS_vldr:
            return "vldr";
        case INS_vstr:
            return "vstr";
        case INS_vldm:
            return "vldmia";
        case INS_vstm:
            return "vstmia";
        case INS_vpush:
            return "vpush";
        case INS_vpop:
            return "vpop";
        default:
            unreached();
    }
}

static const char* a32ShiftName(insOpts opt)
{
    switch (opt)
    {
        case INS_OPTS_LSL:
            return "lsl";
        case INS_OPTS_LSR:
            return "lsr";
        case INS_OPTS_ASR:
            return "asr";
        case INS_OPTS_ROR:
            return "ror";
        default:
            unreached();
    }
}

static const char* a32S(insFlags flags)
{
    assert((flags == INS_FLAGS_SET) || (flags == INS_FLAGS_NOT_SET));
    return (flags == INS_FLAGS_SET) ? "s" : "";
}

// Formats the shift operand of a register, ", lsl #3" or ", rrx", or nothing for INS_OPTS_NONE.
static void a32FormatShift(char* buffer, size_t size, insOpts opt, int amount)
{
    if (opt == INS_OPTS_NONE)
    {
        assert(amount == 0);
        buffer[0] = '\0';
    }
    else if (opt == INS_OPTS_RRX)
    {
        sprintf_s(buffer, size, ", rrx");
    }
    else
    {
        sprintf_s(buffer, size, ", %s #%d", a32ShiftName(opt), amount);
    }
}

// Formats a list of general registers, "{r4, r5, lr}".
static void a32FormatRegList(char* buffer, size_t size, unsigned mask)
{
    size_t length = 0;
    length += sprintf_s(buffer + length, size - length, "{");
    for (unsigned reg = 0; reg < 16; reg++)
    {
        if ((mask & (1u << reg)) != 0)
        {
            bool first = (mask & ((1u << reg) - 1)) == 0;
            length += sprintf_s(buffer + length, size - length, "%s%s", first ? "" : ", ", a32RegName((regNumber)reg));
        }
    }
    sprintf_s(buffer + length, size - length, "}");
}

// Formats a list of consecutive VFP registers, "{d8-d15}".
static void a32FormatVfpRegList(char* buffer, size_t size, regNumber first, unsigned count, emitAttr attr)
{
    assert(count > 0);
    regNumber last = (regNumber)(first + (count - 1) * ((attr == EA_8BYTE) ? 2 : 1));
    if (count == 1)
    {
        sprintf_s(buffer, size, "{%s}", a32VfpRegName(first, attr));
    }
    else
    {
        sprintf_s(buffer, size, "{%s-%s}", a32VfpRegName(first, attr), a32VfpRegName(last, attr));
    }
}

//------------------------------------------------------------------------
// A32TestLog: Prints the records of the emitted instructions.
//
// The index of an instruction is its offset from the start marker, in words. The emitter knows the offsets
// of the instructions during code generation because A32 instructions have a single size, so each record
// can also check that the emitter produced exactly the instructions the test expects.
//
class A32TestLog
{
public:
    A32TestLog(emitter* emit, unsigned start)
        : m_emit(emit)
        , m_start(start)
        , m_last(CodeOffset(emit))
    {
    }

    // emitLocation::CodeOffset only works after code generation, but the estimated offset of the location is
    // exact for A32 code.
    static unsigned CodeOffset(emitter* emit)
    {
        emitLocation location(emit);
        return location.GetIG()->igOffs + location.GetInsOffset();
    }

    // The index of the next instruction, which is also that of a label defined here.
    unsigned Next()
    {
        return (CodeOffset(m_emit) - m_start) / 4;
    }

    // Returns the index of the first of the 'count' instructions that were just emitted.
    unsigned Emitted(unsigned count = 1)
    {
        unsigned offset = CodeOffset(m_emit);
        unsigned first  = (m_last - m_start) / 4;
        if (offset != m_last + 4 * count)
        {
            jitprintf("A32ERROR %u the emitter produced %u bytes of code, the test expects %u instructions\n", first,
                      offset - m_last, count);
        }
        m_last = offset;
        return first;
    }

    void Record(unsigned index, const char* format, ...) MINIPAL_ATTR_FORMAT_PRINTF(3, 4)
    {
        va_list args;
        va_start(args, format);
        RecordV(index, format, args);
        va_end(args);
    }

    // Records the single instruction that was just emitted.
    void Expect(const char* format, ...) MINIPAL_ATTR_FORMAT_PRINTF(2, 3)
    {
        unsigned index = Emitted();
        va_list  args;
        va_start(args, format);
        RecordV(index, format, args);
        va_end(args);
    }

    void RecordBranch(unsigned index, instruction ins, unsigned target)
    {
        int distance = 4 * ((int)target - (int)index);
        Record(index, "%s .%c%d", a32Mnemonic(ins), (distance < 0) ? '-' : '+', abs(distance));
    }

private:
    void RecordV(unsigned index, const char* format, va_list args)
    {
        char text[256];
        vsprintf_s(text, sizeof(text), format, args);
        jitprintf("A32TEST %u %s\n", index, text);
    }

    emitter* m_emit;
    unsigned m_start;
    unsigned m_last;
};

//------------------------------------------------------------------------
// A32Random: A deterministic generator of pseudo-random numbers (xorshift32), so that every run of the
// fuzz section emits the same instructions.
//
class A32Random
{
public:
    explicit A32Random(uint32_t seed)
        : m_state(seed)
    {
        assert(seed != 0);
    }

    uint32_t Next()
    {
        m_state ^= m_state << 13;
        m_state ^= m_state >> 17;
        m_state ^= m_state << 5;
        return m_state;
    }

    unsigned Below(unsigned limit)
    {
        return Next() % limit;
    }

    bool Coin()
    {
        return (Next() & 0x100) != 0;
    }

    regNumber Reg()
    {
        return a32Regs[Below(ArrLen(a32Regs))];
    }

    insFlags Flags()
    {
        return Coin() ? INS_FLAGS_SET : INS_FLAGS_NOT_SET;
    }

private:
    uint32_t m_state;
};

/*****************************************************************************
 *
 *  Emitters of the instruction forms, each followed by the record of what the
 *  instruction must be.
 */

// Some emitter paths for "op rd, rn, rm" end in the two-operand form "op rd, rm" of the Thumb encodings,
// which the A32 encoder writes as "op rd, rd, rm": when rd is rm, they swap the source operands of the
// commutative operations.
static bool a32EmitterSwapsSources(instruction ins, regNumber rd, regNumber rn, regNumber rm, insFlags flags)
{
    if ((rd != rm) || (rd == rn))
    {
        return false;
    }

    if (ins == INS_add)
    {
        return flags == INS_FLAGS_NOT_SET;
    }

    bool commutes = (ins == INS_and) || (ins == INS_orr) || (ins == INS_eor) || (ins == INS_adc);
    return commutes && (flags == INS_FLAGS_SET) && emitter::isLowRegister(rd) && emitter::isLowRegister(rn);
}

// LLVM decodes a shifted SP operand as a potentially undefined encoding, ARMv7 deprecates it and the ISA gate
// rejects it, so the tests only shift other registers. Codegen never shifts SP.
static regNumber a32UnshiftedSp(regNumber rm, insOpts opt)
{
    return ((rm == REG_SP) && (opt != INS_OPTS_NONE)) ? REG_LR : rm;
}

// "op{s} rd, rn, #imm"
static void a32DpImm(
    emitter* emit, A32TestLog& log, instruction ins, regNumber rd, regNumber rn, int imm, insFlags flags)
{
    // "add rd, rn, #0" is a move, which the emitter writes as one, or drops when rd is rn.
    assert((imm != 0) || (flags == INS_FLAGS_SET) || ((ins != INS_add) && (ins != INS_sub)));

    emit->emitIns_R_R_I(ins, EA_4BYTE, rd, rn, imm, flags);
    log.Expect("%s%s %s, %s, #%d", a32Mnemonic(ins), a32S(flags), a32RegName(rd), a32RegName(rn), imm);
}

// "op{s} rd, rd, #imm", from the two-operand form of the emitter
static void a32DpImm2(emitter* emit, A32TestLog& log, instruction ins, regNumber rd, int imm, insFlags flags)
{
    assert((imm != 0) || (flags == INS_FLAGS_SET) || ((ins != INS_add) && (ins != INS_sub)));

    emit->emitIns_R_I(ins, EA_4BYTE, rd, imm, flags);
    log.Expect("%s%s %s, %s, #%d", a32Mnemonic(ins), a32S(flags), a32RegName(rd), a32RegName(rd), imm);
}

// "mov{s} rd, #imm" and "mvn{s} rd, #imm"
static void a32MovImm(emitter* emit, A32TestLog& log, instruction ins, regNumber rd, int imm, insFlags flags)
{
    emit->emitIns_R_I(ins, EA_4BYTE, rd, imm, flags);
    log.Expect("%s%s %s, #%d", a32Mnemonic(ins), a32S(flags), a32RegName(rd), imm);
}

// "cmp rn, #imm", and cmn, tst and teq
static void a32CmpImm(emitter* emit, A32TestLog& log, instruction ins, regNumber rn, int imm)
{
    emit->emitIns_R_I(ins, EA_4BYTE, rn, imm, INS_FLAGS_SET);
    log.Expect("%s %s, #%d", a32Mnemonic(ins), a32RegName(rn), imm);
}

// "op{s} rd, rn, rm{, shift}"
static void a32DpReg(emitter*    emit,
                     A32TestLog& log,
                     instruction ins,
                     regNumber   rd,
                     regNumber   rn,
                     regNumber   rm,
                     insOpts     opt,
                     int         amount,
                     insFlags    flags)
{
    char shift[32];
    a32FormatShift(shift, sizeof(shift), opt, amount);

    emit->emitIns_R_R_R_I(ins, EA_4BYTE, rd, rn, rm, amount, flags, opt);
    if ((opt == INS_OPTS_NONE) && a32EmitterSwapsSources(ins, rd, rn, rm, flags))
    {
        std::swap(rn, rm);
    }
    log.Expect("%s%s %s, %s, %s%s", a32Mnemonic(ins), a32S(flags), a32RegName(rd), a32RegName(rn), a32RegName(rm),
               shift);
}

// "op{s} rd, rn, rm" through the three-register form of the emitter
static void a32DpReg3(
    emitter* emit, A32TestLog& log, instruction ins, regNumber rd, regNumber rn, regNumber rm, insFlags flags)
{
    emit->emitIns_R_R_R(ins, EA_4BYTE, rd, rn, rm, flags);
    if ((ins == INS_add) && (rm == REG_SP))
    {
        // A32 can add SP as the second operand, but the Thumb encodings only as the first one.
        std::swap(rn, rm);
    }
    if (a32EmitterSwapsSources(ins, rd, rn, rm, flags))
    {
        std::swap(rn, rm);
    }
    log.Expect("%s%s %s, %s, %s", a32Mnemonic(ins), a32S(flags), a32RegName(rd), a32RegName(rn), a32RegName(rm));
}

// "op{s} rd, rd, rm" through the two-register form of the emitter
static void a32DpReg2(emitter* emit, A32TestLog& log, instruction ins, regNumber rd, regNumber rm, insFlags flags)
{
    emit->emitIns_R_R(ins, EA_4BYTE, rd, rm, flags);
    log.Expect("%s%s %s, %s, %s", a32Mnemonic(ins), a32S(flags), a32RegName(rd), a32RegName(rd), a32RegName(rm));
}

// "mov{s} rd, rm"
static void a32Mov(emitter* emit, A32TestLog& log, regNumber rd, regNumber rm, insFlags flags)
{
    emit->emitIns_Mov(INS_mov, EA_4BYTE, rd, rm, /* canSkip */ false, flags);
    log.Expect("mov%s %s, %s", a32S(flags), a32RegName(rd), a32RegName(rm));
}

// "mvn{s} rd, rm{, shift}"
static void a32MvnReg(
    emitter* emit, A32TestLog& log, regNumber rd, regNumber rm, insOpts opt, int amount, insFlags flags)
{
    char shift[32];
    a32FormatShift(shift, sizeof(shift), opt, amount);

    emit->emitIns_R_R_I(INS_mvn, EA_4BYTE, rd, rm, amount, flags, opt);
    log.Expect("mvn%s %s, %s%s", a32S(flags), a32RegName(rd), a32RegName(rm), shift);
}

// "cmp rn, rm{, shift}", and cmn, tst and teq
static void a32CmpReg(
    emitter* emit, A32TestLog& log, instruction ins, regNumber rn, regNumber rm, insOpts opt, int amount)
{
    char shift[32];
    a32FormatShift(shift, sizeof(shift), opt, amount);

    emit->emitIns_R_R_I(ins, EA_4BYTE, rn, rm, amount, INS_FLAGS_SET, opt);
    log.Expect("%s %s, %s%s", a32Mnemonic(ins), a32RegName(rn), a32RegName(rm), shift);
}

// "lsl{s} rd, rm, #amount", and lsr, asr and ror
static void a32ShiftImm(
    emitter* emit, A32TestLog& log, instruction ins, regNumber rd, regNumber rm, int amount, insFlags flags)
{
    emit->emitIns_R_R_I(ins, EA_4BYTE, rd, rm, amount, flags);

    // Like the IL shifts, the emitter only uses the low 5 bits of the amount, and a shift by 0 is a move.
    if ((amount & 31) == 0)
    {
        log.Expect("mov%s %s, %s", a32S(flags), a32RegName(rd), a32RegName(rm));
    }
    else
    {
        log.Expect("%s%s %s, %s, #%d", a32Mnemonic(ins), a32S(flags), a32RegName(rd), a32RegName(rm), amount & 31);
    }
}

// "lsl{s} rd, rm, rs", and lsr, asr and ror
static void a32ShiftReg(
    emitter* emit, A32TestLog& log, instruction ins, regNumber rd, regNumber rm, regNumber rs, insFlags flags)
{
    emit->emitIns_R_R_R(ins, EA_4BYTE, rd, rm, rs, flags);
    log.Expect("%s%s %s, %s, %s", a32Mnemonic(ins), a32S(flags), a32RegName(rd), a32RegName(rm), a32RegName(rs));
}

// "mul{s} rd, rn, rm"
static void a32Mul(emitter* emit, A32TestLog& log, regNumber rd, regNumber rn, regNumber rm, insFlags flags)
{
    emit->emitIns_R_R_R(INS_mul, EA_4BYTE, rd, rn, rm, flags);
    log.Expect("mul%s %s, %s, %s", a32S(flags), a32RegName(rd), a32RegName(rn), a32RegName(rm));
}

// "mla rd, rn, rm, ra"
static void a32Mla(emitter* emit, A32TestLog& log, regNumber rd, regNumber rn, regNumber rm, regNumber ra)
{
    emit->emitIns_R_R_R_R(INS_mla, EA_4BYTE, rd, rn, rm, ra);
    log.Expect("mla %s, %s, %s, %s", a32RegName(rd), a32RegName(rn), a32RegName(rm), a32RegName(ra));
}

// "smull rdlo, rdhi, rn, rm", and umull, smlal and umlal
static void a32Mull(
    emitter* emit, A32TestLog& log, instruction ins, regNumber rdLo, regNumber rdHi, regNumber rn, regNumber rm)
{
    emit->emitIns_R_R_R_R(ins, EA_4BYTE, rdLo, rdHi, rn, rm);
    log.Expect("%s %s, %s, %s, %s", a32Mnemonic(ins), a32RegName(rdLo), a32RegName(rdHi), a32RegName(rn),
               a32RegName(rm));
}

// "sxtb rd, rm", and sxth, uxtb and uxth. Codegen only extends through emitIns_Mov; the rotated forms of
// emitIns_R_R_I fail emitInsSanityCheck, which takes their rotation for a 2-bit immediate.
static void a32Ext(emitter* emit, A32TestLog& log, instruction ins, regNumber rd, regNumber rm)
{
    emit->emitIns_Mov(ins, EA_4BYTE, rd, rm, /* canSkip */ false);
    log.Expect("%s %s, %s", a32Mnemonic(ins), a32RegName(rd), a32RegName(rm));
}

// "clz rd, rm"
static void a32Clz(emitter* emit, A32TestLog& log, regNumber rd, regNumber rm)
{
    emit->emitIns_R_R(INS_clz, EA_4BYTE, rd, rm, INS_FLAGS_NOT_SET);
    log.Expect("clz %s, %s", a32RegName(rd), a32RegName(rm));
}

// "ssat rd, #bits, rn" and "usat rd, #bits, rn"
static void a32Sat(emitter* emit, A32TestLog& log, instruction ins, regNumber rd, regNumber rn, int bits)
{
    emit->emitIns_R_R_I_I(ins, EA_4BYTE, rd, rn, 0, bits, INS_FLAGS_NOT_SET);
    log.Expect("%s %s, #%d, %s", (ins == INS_ssat) ? "ssat" : "usat", a32RegName(rd), bits, a32RegName(rn));
}

// "ldr rt, [rn, #offset]", "ldr rt, [rn, #offset]!" and "ldr rt, [rn], #offset", and the other single
// register loads and stores
static void a32LdSt(
    emitter* emit, A32TestLog& log, instruction ins, regNumber rt, regNumber rn, int offset, insOpts opt)
{
    emit->emitIns_R_R_I(ins, EA_4BYTE, rt, rn, offset, INS_FLAGS_NOT_SET, opt);
    switch (opt)
    {
        case INS_OPTS_NONE:
            log.Expect("%s %s, [%s, #%d]", a32Mnemonic(ins), a32RegName(rt), a32RegName(rn), offset);
            break;
        case INS_OPTS_LDST_PRE_DEC:
            log.Expect("%s %s, [%s, #%d]!", a32Mnemonic(ins), a32RegName(rt), a32RegName(rn), offset);
            break;
        case INS_OPTS_LDST_POST_INC:
            log.Expect("%s %s, [%s], #%d", a32Mnemonic(ins), a32RegName(rt), a32RegName(rn), offset);
            break;
        default:
            unreached();
    }
}

// "ldr rt, [rn, rm{, lsl #shift}]", and the other single register loads and stores
static void a32LdStReg(
    emitter* emit, A32TestLog& log, instruction ins, regNumber rt, regNumber rn, regNumber rm, int shift)
{
    if (shift == 0)
    {
        emit->emitIns_R_R_R(ins, EA_4BYTE, rt, rn, rm, INS_FLAGS_NOT_SET);
        log.Expect("%s %s, [%s, %s]", a32Mnemonic(ins), a32RegName(rt), a32RegName(rn), a32RegName(rm));
    }
    else
    {
        emit->emitIns_R_R_R_I(ins, EA_4BYTE, rt, rn, rm, shift, INS_FLAGS_NOT_SET, INS_OPTS_LSL);
        log.Expect("%s %s, [%s, %s, lsl #%d]", a32Mnemonic(ins), a32RegName(rt), a32RegName(rn), a32RegName(rm), shift);
    }
}

// "push {list}" and "pop {list}"
static void a32PushPop(emitter* emit, A32TestLog& log, instruction ins, unsigned mask)
{
    char list[128];
    a32FormatRegList(list, sizeof(list), mask);

    emit->emitIns_I(ins, EA_PTRSIZE, mask);
    log.Expect("%s %s", a32Mnemonic(ins), list);
}

// "push {reg}" and "pop {reg}"
static void a32PushPopReg(emitter* emit, A32TestLog& log, instruction ins, regNumber reg)
{
    emit->emitIns_R(ins, EA_PTRSIZE, reg);
    log.Expect("%s {%s}", a32Mnemonic(ins), a32RegName(reg));
}

// "stm rn!, {list}"
static void a32Stm(emitter* emit, A32TestLog& log, regNumber rn, unsigned mask)
{
    char list[128];
    a32FormatRegList(list, sizeof(list), mask);

    emit->emitIns_R_I(INS_stm, EA_4BYTE, rn, mask);
    log.Expect("stm %s!, %s", a32RegName(rn), list);
}

// "ldrex rt, [rn]", "ldrexb rt, [rn]" and "ldrexh rt, [rn]"
static void a32Ldrex(emitter* emit, A32TestLog& log, instruction ins, regNumber rt, regNumber rn)
{
    const char* name;
    if (ins == INS_ldrex)
    {
        name = "ldrex";
        emit->emitIns_R_R_I(INS_ldrex, EA_4BYTE, rt, rn, 0);
    }
    else
    {
        name = (ins == INS_ldrexb) ? "ldrexb" : "ldrexh";
        emit->emitIns_R_R(ins, EA_4BYTE, rt, rn);
    }
    log.Expect("%s %s, [%s]", name, a32RegName(rt), a32RegName(rn));
}

// "ldrexd rt, rt2, [rn]"
static void a32Ldrexd(emitter* emit, A32TestLog& log, regNumber rt, regNumber rn)
{
    regNumber rt2 = REG_NEXT(rt);
    emit->emitIns_R_R_R(INS_ldrexd, EA_8BYTE, rt, rt2, rn);
    log.Expect("ldrexd %s, %s, [%s]", a32RegName(rt), a32RegName(rt2), a32RegName(rn));
}

static const char* a32VfpType(emitAttr size)
{
    return (size == EA_8BYTE) ? "f64" : "f32";
}

// "vadd.f32 sd, sn, sm", and vsub, vmul and vdiv on single or double registers
static void a32Vfp3(
    emitter* emit, A32TestLog& log, instruction ins, emitAttr size, regNumber d, regNumber n, regNumber m)
{
    emit->emitIns_R_R_R(ins, size, d, n, m);
    log.Expect("%s.%s %s, %s, %s", a32Mnemonic(ins), a32VfpType(size), a32VfpRegName(d, size), a32VfpRegName(n, size),
               a32VfpRegName(m, size));
}

// "vabs.f32 sd, sm", and vneg, vsqrt, vcmp and vmov on single or double registers
static void a32Vfp2(emitter* emit, A32TestLog& log, instruction ins, emitAttr size, regNumber d, regNumber m)
{
    if (ins == INS_vmov)
    {
        emit->emitIns_Mov(INS_vmov, size, d, m, /* canSkip */ false);
    }
    else
    {
        emit->emitIns_R_R(ins, size, d, m);
    }
    log.Expect("%s.%s %s, %s", a32Mnemonic(ins), a32VfpType(size), a32VfpRegName(d, size), a32VfpRegName(m, size));
}

// The conversions of the JIT: "vcvt.<to>.<from> d, m", which round towards zero when they convert to an
// integer.
static void a32Vcvt(emitter* emit, A32TestLog& log, instruction ins, regNumber d, regNumber m)
{
    const char* types;
    emitAttr    dSize = EA_4BYTE;
    emitAttr    mSize = EA_4BYTE;

    switch (ins)
    {
        case INS_vcvt_d2i:
            types = "s32.f64";
            mSize = EA_8BYTE;
            break;
        case INS_vcvt_d2u:
            types = "u32.f64";
            mSize = EA_8BYTE;
            break;
        case INS_vcvt_d2f:
            types = "f32.f64";
            mSize = EA_8BYTE;
            break;
        case INS_vcvt_f2i:
            types = "s32.f32";
            break;
        case INS_vcvt_f2u:
            types = "u32.f32";
            break;
        case INS_vcvt_i2f:
            types = "f32.s32";
            break;
        case INS_vcvt_u2f:
            types = "f32.u32";
            break;
        case INS_vcvt_i2d:
            types = "f64.s32";
            dSize = EA_8BYTE;
            break;
        case INS_vcvt_u2d:
            types = "f64.u32";
            dSize = EA_8BYTE;
            break;
        case INS_vcvt_f2d:
            types = "f64.f32";
            dSize = EA_8BYTE;
            break;
        default:
            unreached();
    }

    emit->emitIns_R_R(ins, ((dSize == EA_8BYTE) || (mSize == EA_8BYTE)) ? EA_8BYTE : EA_4BYTE, d, m);
    log.Expect("vcvt.%s %s, %s", types, a32VfpRegName(d, dSize), a32VfpRegName(m, mSize));
}

// "vldr sd, [rn, #offset]" and "vstr sd, [rn, #offset]", on single or double registers
static void a32VldrVstr(
    emitter* emit, A32TestLog& log, instruction ins, emitAttr size, regNumber reg, regNumber rn, int offset)
{
    emit->emitIns_R_R_I(ins, size, reg, rn, offset);
    log.Expect("%s %s, [%s, #%d]", a32Mnemonic(ins), a32VfpRegName(reg, size), a32RegName(rn), offset);
}

// "vldmia rn, {list}" and "vstmia rn, {list}"
static void a32VldmVstm(
    emitter* emit, A32TestLog& log, instruction ins, emitAttr size, regNumber first, unsigned count, regNumber rn)
{
    char list[32];
    a32FormatVfpRegList(list, sizeof(list), first, count, size);

    emit->emitIns_R_R_I(ins, size, first, rn, count * EA_SIZE_IN_BYTES(size));
    log.Expect("%s %s, %s", a32Mnemonic(ins), a32RegName(rn), list);
}

// "vpush {list}" and "vpop {list}"
static void a32VpushVpop(
    emitter* emit, A32TestLog& log, instruction ins, emitAttr size, regNumber first, unsigned count)
{
    char list[32];
    a32FormatVfpRegList(list, sizeof(list), first, count, size);

    emit->emitIns_R_I(ins, size, first, count);
    log.Expect("%s %s", a32Mnemonic(ins), list);
}

// "vmov sn, rt", "vmov rt, sn", "vmov dm, rt, rt2" and "vmov rt, rt2, dm"
static void a32VmovSingle(emitter* emit, A32TestLog& log, bool toCore, regNumber s, regNumber r)
{
    if (toCore)
    {
        emit->emitIns_Mov(INS_vmov_f2i, EA_4BYTE, r, s, /* canSkip */ false);
        log.Expect("vmov %s, %s", a32RegName(r), a32VfpRegName(s, EA_4BYTE));
    }
    else
    {
        emit->emitIns_Mov(INS_vmov_i2f, EA_4BYTE, s, r, /* canSkip */ false);
        log.Expect("vmov %s, %s", a32VfpRegName(s, EA_4BYTE), a32RegName(r));
    }
}

static void a32VmovDouble(emitter* emit, A32TestLog& log, bool toCore, regNumber d, regNumber r1, regNumber r2)
{
    if (toCore)
    {
        // Moving to the same core register twice is UNPREDICTABLE.
        assert(r1 != r2);
        emit->emitIns_R_R_R(INS_vmov_d2i, EA_8BYTE, r1, r2, d);
        log.Expect("vmov %s, %s, %s", a32RegName(r1), a32RegName(r2), a32VfpRegName(d, EA_8BYTE));
    }
    else
    {
        emit->emitIns_R_R_R(INS_vmov_i2d, EA_8BYTE, d, r1, r2);
        log.Expect("vmov %s, %s, %s", a32VfpRegName(d, EA_8BYTE), a32RegName(r1), a32RegName(r2));
    }
}

// "vmrs rt, fpscr", or "vmrs APSR_nzcv, fpscr" for PC
static void a32Vmrs(emitter* emit, A32TestLog& log, regNumber rt)
{
    emit->emitIns_R(INS_vmrs, EA_4BYTE, rt);
    log.Expect("vmrs %s, fpscr", (rt == REG_PC) ? "APSR_nzcv" : a32RegName(rt));
}

// "sub sp, sp, #imm" or "add sp, sp, #imm" for a few frame sizes, one modified immediate constant at a time, as
// genAllocLclFrame, genFreeLclFrame and genLclHeap adjust SP
static void a32StackAdjustments(emitter* emit, A32TestLog& log, instruction ins)
{
    struct Adjustment
    {
        unsigned size;
        unsigned count;
        unsigned parts[4];
    };
    static const Adjustment adjustments[] = {
        {12, 1, {12}},
        {0x3FC, 1, {0x3FC}},
        {0x404, 2, {0x4, 0x400}},
        {0x7F8, 2, {0x3F8, 0x400}},
        {0xFFC, 2, {0x3FC, 0xC00}},
    };
    for (const Adjustment& adjustment : adjustments)
    {
        unsigned chunks[4];
        unsigned count = emitter::emitA32SplitImm(adjustment.size, chunks);
        for (unsigned i = 0; i < count; i++)
        {
            emit->emitIns_R_I(ins, EA_PTRSIZE, REG_SPBASE, (int)chunks[i], INS_FLAGS_DONT_CARE);
        }

        unsigned first = log.Emitted(adjustment.count);
        for (unsigned i = 0; i < adjustment.count; i++)
        {
            log.Record(first + i, "%s sp, sp, #%u", a32Mnemonic(ins), adjustment.parts[i]);
        }
    }
}

//------------------------------------------------------------------------
// a32SectionSelected: Return true if 'sections' names the section 'name'. Names are matched whole, since some
// are prefixes of others.
//
static bool a32SectionSelected(const char* sections, const char* name)
{
    const char* separators = ", ;";
    size_t      length     = strlen(name);

    for (const char* token = sections + strspn(sections, separators); *token != '\0';)
    {
        size_t tokenLength = strcspn(token, separators);
        if ((tokenLength == length) && (strncmp(token, name, length) == 0))
        {
            return true;
        }
        token += tokenLength;
        token += strspn(token, separators);
    }

    return false;
}

/*****************************************************************************
 *
 *  The sections.
 */

//------------------------------------------------------------------------
// genArmV6EmitterUnitTests: Emit the A32 emitter tests of the given sections.
//
// Arguments:
//    sections - the names of the sections, separated by commas or spaces; "all" names every section that
//               does not fail the compilation
//
void CodeGen::genArmV6EmitterUnitTests(const char* sections)
{
    struct Section
    {
        const char* name;
        void (CodeGen::*generate)(unsigned start);
    };

    static const Section positiveSections[] = {
        {"dp-imm", &CodeGen::genArmV6EmitterUnitTestsDpImm},
        {"dp-reg-shift", &CodeGen::genArmV6EmitterUnitTestsDpRegShift},
        {"dp-reg-shiftreg", &CodeGen::genArmV6EmitterUnitTestsDpRegShiftReg},
        {"mul", &CodeGen::genArmV6EmitterUnitTestsMul},
        {"ext", &CodeGen::genArmV6EmitterUnitTestsExt},
        {"mem-am2", &CodeGen::genArmV6EmitterUnitTestsMemAm2},
        {"mem-am3", &CodeGen::genArmV6EmitterUnitTestsMemAm3},
        {"ldm", &CodeGen::genArmV6EmitterUnitTestsLdm},
        {"branch", &CodeGen::genArmV6EmitterUnitTestsBranch},
        {"address", &CodeGen::genArmV6EmitterUnitTestsAddress},
        {"label", &CodeGen::genArmV6EmitterUnitTestsLabel},
        {"call", &CodeGen::genArmV6EmitterUnitTestsCall},
        {"excl", &CodeGen::genArmV6EmitterUnitTestsExcl},
        {"barrier", &CodeGen::genArmV6EmitterUnitTestsBarrier},
        {"funclet", &CodeGen::genArmV6EmitterUnitTestsFunclet},
        {"localloc", &CodeGen::genArmV6EmitterUnitTestsLocalloc},
        {"vfp", &CodeGen::genArmV6EmitterUnitTestsVfp},
        {"fuzz", &CodeGen::genArmV6EmitterUnitTestsFuzz},
    };

    emitter* theEmitter = GetEmitter();
    bool     all        = a32SectionSelected(sections, "all");

    // The tested instructions follow a start marker, INS_bkpt twice and "mov r12, #'S'", and precede an end
    // marker, "mov r12, #'E'" and INS_bkpt twice. A32 encodes INS_bkpt as 0xE7F001F0 ("udf #16") and the moves
    // as 0xE3A0C053 and 0xE3A0C045. No test emits INS_bkpt, so each marker occurs exactly once.
    instGen(INS_bkpt);
    instGen(INS_bkpt);
    theEmitter->emitIns_R_I(INS_mov, EA_4BYTE, REG_R12, 'S', INS_FLAGS_NOT_SET);

    unsigned start = A32TestLog::CodeOffset(theEmitter);

    for (const Section& section : positiveSections)
    {
        if (all || a32SectionSelected(sections, section.name))
        {
            jitprintf("A32SECTION %s\n", section.name);
            (this->*section.generate)(start);
        }
    }

    if (all || a32SectionSelected(sections, "predicates"))
    {
        jitprintf("A32SECTION predicates\n");
        genArmV6EmitterUnitTestsPredicates();
    }

    genArmV6EmitterUnitTestsNegative(sections);

    theEmitter->emitIns_R_I(INS_mov, EA_4BYTE, REG_R12, 'E', INS_FLAGS_NOT_SET);
    instGen(INS_bkpt);
    instGen(INS_bkpt);
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsDpImm: Data processing instructions with a modified immediate constant.
//
void CodeGen::genArmV6EmitterUnitTestsDpImm(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    static const instruction ops[] = {INS_add, INS_sub, INS_rsb, INS_adc, INS_sbc, INS_and, INS_orr, INS_eor, INS_bic};

    // Modified immediate constants: 8-bit values rotated right by an even amount, including the ones that
    // wrap around bit 0.
    static const int imms[] = {1,
                               4,
                               7,
                               8,
                               0xFF,
                               0x100,
                               0x104,
                               0x3F0,
                               0x3FC,
                               0xFF0,
                               0x1000,
                               0xFF00,
                               0x00FF0000,
                               0x0003FC00,
                               0x40000000,
                               (int)0x80000000,
                               (int)0xC0000003,
                               (int)0xF000000F,
                               (int)0xFF000000};

    unsigned n = 0;
    for (instruction ins : ops)
    {
        for (int imm : imms)
        {
            for (insFlags flags : {INS_FLAGS_NOT_SET, INS_FLAGS_SET})
            {
                regNumber rd = a32Regs[n % ArrLen(a32Regs)];
                regNumber rn = a32Regs[(n * 7 + 3) % ArrLen(a32Regs)];
                a32DpImm(theEmitter, log, ins, rd, rn, imm, flags);
                n++;
            }
        }
    }

    // The Thumb-1 shapes the emitter selects first: "adds rd, rn, #imm3", "adds rdn, #imm8",
    // "add rd, sp, #imm" and "add sp, sp, #imm".
    a32DpImm(theEmitter, log, INS_add, REG_R0, REG_R1, 0, INS_FLAGS_SET);
    a32DpImm(theEmitter, log, INS_add, REG_R2, REG_R3, 7, INS_FLAGS_SET);
    a32DpImm(theEmitter, log, INS_sub, REG_R4, REG_R5, 7, INS_FLAGS_SET);
    a32DpImm(theEmitter, log, INS_add, REG_R6, REG_R6, 255, INS_FLAGS_SET);
    a32DpImm(theEmitter, log, INS_sub, REG_R7, REG_R7, 255, INS_FLAGS_SET);
    a32DpImm(theEmitter, log, INS_add, REG_R0, REG_SP, 4, INS_FLAGS_NOT_SET);
    a32DpImm(theEmitter, log, INS_add, REG_R7, REG_SP, 1020, INS_FLAGS_NOT_SET);
    a32DpImm(theEmitter, log, INS_add, REG_R8, REG_SP, 1020, INS_FLAGS_NOT_SET);
    a32DpImm(theEmitter, log, INS_add, REG_SP, REG_SP, 508, INS_FLAGS_NOT_SET);
    a32DpImm(theEmitter, log, INS_sub, REG_SP, REG_SP, 508, INS_FLAGS_NOT_SET);
    a32DpImm(theEmitter, log, INS_sub, REG_SP, REG_SP, 0x10000, INS_FLAGS_NOT_SET);
    a32DpImm(theEmitter, log, INS_rsb, REG_R0, REG_R1, 0, INS_FLAGS_SET);
    a32DpImm(theEmitter, log, INS_rsb, REG_R8, REG_R9, 0, INS_FLAGS_NOT_SET);
    a32DpImm2(theEmitter, log, INS_add, REG_R0, 1, INS_FLAGS_SET);
    a32DpImm2(theEmitter, log, INS_sub, REG_R7, 255, INS_FLAGS_SET);
    a32DpImm2(theEmitter, log, INS_add, REG_R8, 255, INS_FLAGS_SET);
    a32DpImm2(theEmitter, log, INS_add, REG_SP, 8, INS_FLAGS_NOT_SET);
    a32DpImm2(theEmitter, log, INS_sub, REG_SP, 0x1FC, INS_FLAGS_NOT_SET);
    a32DpImm2(theEmitter, log, INS_add, REG_LR, 0x3FC00, INS_FLAGS_NOT_SET);
    a32DpImm2(theEmitter, log, INS_adc, REG_R3, 0x100, INS_FLAGS_SET);
    a32DpImm2(theEmitter, log, INS_eor, REG_R9, (int)0xFF000000, INS_FLAGS_NOT_SET);
    a32DpImm2(theEmitter, log, INS_rsb, REG_R10, 0x40, INS_FLAGS_SET);

    // Immediates that only their negation or complement can encode: the emitter swaps add and sub, and and
    // bic, mov and mvn, cmp and cmn, as assemblers do.
    for (int imm : {-1, -4, -255, -256, -0x3FC, -0x10000, (int)-0xFF000000})
    {
        a32DpImm(theEmitter, log, INS_add, REG_R0, REG_R1, imm, INS_FLAGS_NOT_SET);
        a32DpImm(theEmitter, log, INS_sub, REG_R2, REG_R3, imm, INS_FLAGS_SET);
        a32DpImm2(theEmitter, log, INS_add, REG_R4, imm, INS_FLAGS_SET);
        a32CmpImm(theEmitter, log, INS_cmp, REG_R5, imm);
        a32CmpImm(theEmitter, log, INS_cmp, REG_R10, imm);
    }
    for (int imm : {-2, -256, -0x10001, (int)0x00FFFFFF, (int)0xFFFFFF0F, (int)0x7FFFFFFF})
    {
        a32DpImm(theEmitter, log, INS_and, REG_R0, REG_R1, imm, INS_FLAGS_NOT_SET);
        a32DpImm(theEmitter, log, INS_bic, REG_R2, REG_R3, imm, INS_FLAGS_SET);
        a32MovImm(theEmitter, log, INS_mov, REG_R4, imm, INS_FLAGS_NOT_SET);
        a32MovImm(theEmitter, log, INS_mov, REG_R11, imm, INS_FLAGS_SET);
    }

    // "movs rd, #imm8" is the Thumb-1 shape.
    for (int imm : {0, 1, 0x7F, 0xFF, 0x100, 0x3FC, (int)0xFF000000, (int)0xF000000F})
    {
        a32MovImm(theEmitter, log, INS_mov, REG_R0, imm, INS_FLAGS_SET);
        a32MovImm(theEmitter, log, INS_mov, REG_R7, imm, INS_FLAGS_NOT_SET);
        a32MovImm(theEmitter, log, INS_mov, REG_R12, imm, INS_FLAGS_SET);
        a32MovImm(theEmitter, log, INS_mov, REG_LR, imm, INS_FLAGS_NOT_SET);
        a32MovImm(theEmitter, log, INS_mvn, REG_R1, imm, INS_FLAGS_SET);
        a32MovImm(theEmitter, log, INS_mvn, REG_R9, imm, INS_FLAGS_NOT_SET);
        a32CmpImm(theEmitter, log, INS_cmp, REG_R2, imm);
        a32CmpImm(theEmitter, log, INS_cmp, REG_R8, imm);
        a32CmpImm(theEmitter, log, INS_cmn, REG_R3, imm);
        a32CmpImm(theEmitter, log, INS_tst, REG_R4, imm);
        a32CmpImm(theEmitter, log, INS_teq, REG_LR, imm);
    }

    // Values that are not modified immediate constants take a chain of mov or mvn and orr or bic, with the GC
    // type only on the last instruction.
    struct Chain
    {
        int         value;
        unsigned    count;
        const char* first;
        const char* next;
        int         parts[4];
    };
    static const Chain chains[] = {
        {0x12345678, 4, "mov", "orr", {0x278, 0x5400, 0x2340000, 0x10000000}},
        {0x00012345, 3, "mov", "orr", {0x45, 0x2300, 0x10000}},
        {0x0000FFFF, 2, "mov", "orr", {0xFF, 0xFF00}},
        {(int)0xFFFF1234, 2, "mvn", "bic", {0xCB, 0xED00}},
        {0x55555555, 4, "mov", "orr", {0x55, 0x5500, 0x550000, 0x55000000}},
    };
    for (const Chain& chain : chains)
    {
        for (regNumber reg : {REG_R0, REG_R12})
        {
            instGen_Set_Reg_To_Imm(EA_4BYTE, reg, chain.value, INS_FLAGS_NOT_SET);
            unsigned first = log.Emitted(chain.count);
            log.Record(first, "%s %s, #%d", chain.first, a32RegName(reg), chain.parts[0]);
            for (unsigned i = 1; i < chain.count; i++)
            {
                log.Record(first + i, "%s %s, %s, #%d", chain.next, a32RegName(reg), a32RegName(reg), chain.parts[i]);
            }
        }
    }

    // Additions of other values add or subtract one chunk at a time, which is correct when rd is rn.
    struct Split
    {
        instruction ins;
        regNumber   rd;
        regNumber   rn;
        int         value;
        const char* op;
        unsigned    count;
        int         parts[4];
    };
    static const Split splits[] = {
        {INS_add, REG_R0, REG_R1, 0x1234, "add", 2, {0x234, 0x1000}},
        {INS_add, REG_R2, REG_R2, 0xFFF, "add", 2, {0xFF, 0xF00}},
        {INS_sub, REG_R3, REG_R4, 0x101, "sub", 2, {0x1, 0x100}},
        {INS_add, REG_R5, REG_SP, -0x10001, "sub", 2, {0x1, 0x10000}},
        {INS_sub, REG_R8, REG_R8, -0x12345678, "add", 4, {0x278, 0x5400, 0x2340000, 0x10000000}},
    };
    for (const Split& split : splits)
    {
        theEmitter->emitIns_R_R_I(split.ins, EA_4BYTE, split.rd, split.rn, split.value, INS_FLAGS_NOT_SET);
        unsigned first = log.Emitted(split.count);
        for (unsigned i = 0; i < split.count; i++)
        {
            log.Record(first + i, "%s %s, %s, #%d", split.op, a32RegName(split.rd),
                       a32RegName((i == 0) ? split.rn : split.rd), split.parts[i]);
        }
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsDpRegShift: Data processing instructions with a register shifted by an immediate,
// moves and the shifts by an immediate.
//
void CodeGen::genArmV6EmitterUnitTestsDpRegShift(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    static const instruction ops[] = {INS_add, INS_sub, INS_adc, INS_sbc, INS_and, INS_orr, INS_eor, INS_bic};

    struct Shift
    {
        insOpts opt;
        int     amount;
    };
    static const Shift shifts[] = {{INS_OPTS_NONE, 0}, {INS_OPTS_LSL, 1}, {INS_OPTS_LSL, 31}, {INS_OPTS_LSR, 1},
                                   {INS_OPTS_LSR, 31}, {INS_OPTS_ASR, 1}, {INS_OPTS_ASR, 31}, {INS_OPTS_ROR, 1},
                                   {INS_OPTS_ROR, 31}, {INS_OPTS_RRX, 1}};

    unsigned n = 0;
    for (instruction ins : ops)
    {
        for (const Shift& shift : shifts)
        {
            for (insFlags flags : {INS_FLAGS_NOT_SET, INS_FLAGS_SET})
            {
                regNumber rd = a32Regs[n % ArrLen(a32Regs)];
                regNumber rn = a32Regs[(n * 5 + 1) % ArrLen(a32Regs)];
                regNumber rm = a32UnshiftedSp(a32Regs[(n * 11 + 2) % ArrLen(a32Regs)], shift.opt);
                a32DpReg(theEmitter, log, ins, rd, rn, rm, shift.opt, shift.amount, flags);
                n++;
            }
        }

        // The register forms that select the Thumb-1 and two-operand shapes.
        for (insFlags flags : {INS_FLAGS_NOT_SET, INS_FLAGS_SET})
        {
            a32DpReg(theEmitter, log, ins, REG_R0, REG_R1, REG_R2, INS_OPTS_NONE, 0, flags);
            a32DpReg(theEmitter, log, ins, REG_R3, REG_R3, REG_R4, INS_OPTS_NONE, 0, flags);
            a32DpReg(theEmitter, log, ins, REG_R5, REG_R6, REG_R5, INS_OPTS_NONE, 0, flags);
            a32DpReg(theEmitter, log, ins, REG_R8, REG_R8, REG_R9, INS_OPTS_NONE, 0, flags);
            a32DpReg(theEmitter, log, ins, REG_R10, REG_R11, REG_R10, INS_OPTS_NONE, 0, flags);
            a32DpReg3(theEmitter, log, ins, REG_R0, REG_R1, REG_R2, flags);
            a32DpReg3(theEmitter, log, ins, REG_R7, REG_R7, REG_R6, flags);
            a32DpReg3(theEmitter, log, ins, REG_R5, REG_R4, REG_R5, flags);
            a32DpReg3(theEmitter, log, ins, REG_R12, REG_LR, REG_R11, flags);
            a32DpReg2(theEmitter, log, ins, REG_R1, REG_R2, flags);
            a32DpReg2(theEmitter, log, ins, REG_R9, REG_R1, flags);
        }
    }

    // SP as an operand of add.
    a32DpReg3(theEmitter, log, INS_add, REG_R0, REG_SP, REG_R1, INS_FLAGS_NOT_SET);
    a32DpReg3(theEmitter, log, INS_add, REG_R0, REG_R1, REG_SP, INS_FLAGS_NOT_SET);
    a32DpReg3(theEmitter, log, INS_add, REG_SP, REG_SP, REG_R4, INS_FLAGS_NOT_SET);
    a32DpReg(theEmitter, log, INS_sub, REG_SP, REG_SP, REG_R4, INS_OPTS_NONE, 0, INS_FLAGS_NOT_SET);

    for (const Shift& shift : shifts)
    {
        a32MvnReg(theEmitter, log, REG_R0, REG_R1, shift.opt, shift.amount, INS_FLAGS_SET);
        a32MvnReg(theEmitter, log, REG_R8, REG_LR, shift.opt, shift.amount, INS_FLAGS_NOT_SET);
        a32CmpReg(theEmitter, log, INS_cmp, REG_R2, REG_R3, shift.opt, shift.amount);
        a32CmpReg(theEmitter, log, INS_cmp, REG_R12, a32UnshiftedSp(REG_SP, shift.opt), shift.opt, shift.amount);
        a32CmpReg(theEmitter, log, INS_cmn, REG_R4, REG_R5, shift.opt, shift.amount);
        a32CmpReg(theEmitter, log, INS_cmn, REG_R9, REG_R10, shift.opt, shift.amount);
        a32CmpReg(theEmitter, log, INS_tst, REG_R6, REG_R7, shift.opt, shift.amount);
        a32CmpReg(theEmitter, log, INS_tst, REG_LR, REG_R0, shift.opt, shift.amount);
        a32CmpReg(theEmitter, log, INS_teq, REG_R1, REG_R11, shift.opt, shift.amount);
    }
    a32CmpReg(theEmitter, log, INS_cmp, REG_R8, REG_R1, INS_OPTS_NONE, 0);
    a32CmpReg(theEmitter, log, INS_cmp, REG_SP, REG_LR, INS_OPTS_NONE, 0);
    a32CmpReg(theEmitter, log, INS_tst, REG_R2, REG_SP, INS_OPTS_NONE, 0);
    a32MvnReg(theEmitter, log, REG_R3, REG_SP, INS_OPTS_NONE, 0, INS_FLAGS_NOT_SET);

    for (insFlags flags : {INS_FLAGS_NOT_SET, INS_FLAGS_SET})
    {
        a32Mov(theEmitter, log, REG_R0, REG_R1, flags);
        a32Mov(theEmitter, log, REG_R2, REG_R2, flags);
        a32Mov(theEmitter, log, REG_R8, REG_R3, flags);
        a32Mov(theEmitter, log, REG_R4, REG_LR, flags);
        a32Mov(theEmitter, log, REG_SP, REG_R11, flags);
        a32Mov(theEmitter, log, REG_R11, REG_SP, flags);
    }

    // Shifts by 1 and 31; the emitter takes shifts by 0 and 32 as moves.
    static const instruction shiftOps[] = {INS_lsl, INS_lsr, INS_asr, INS_ror};
    for (instruction ins : shiftOps)
    {
        for (insFlags flags : {INS_FLAGS_NOT_SET, INS_FLAGS_SET})
        {
            for (int amount : {1, 16, 31})
            {
                a32ShiftImm(theEmitter, log, ins, REG_R0, REG_R1, amount, flags);
                a32ShiftImm(theEmitter, log, ins, REG_R2, REG_R2, amount, flags);
                a32ShiftImm(theEmitter, log, ins, REG_R9, REG_R3, amount, flags);
                a32ShiftImm(theEmitter, log, ins, REG_SP, REG_LR, amount, flags);
            }
            a32ShiftImm(theEmitter, log, ins, REG_R4, REG_R5, 0, flags);
            a32ShiftImm(theEmitter, log, ins, REG_R10, REG_R6, 32, flags);
        }
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsDpRegShiftReg: Shifts by a register.
//
void CodeGen::genArmV6EmitterUnitTestsDpRegShiftReg(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    static const instruction shiftOps[] = {INS_lsl, INS_lsr, INS_asr, INS_ror};

    unsigned n = 0;
    for (instruction ins : shiftOps)
    {
        for (insFlags flags : {INS_FLAGS_NOT_SET, INS_FLAGS_SET})
        {
            for (regNumber reg : a32Regs)
            {
                a32ShiftReg(theEmitter, log, ins, reg, a32Regs[(n + 3) % ArrLen(a32Regs)],
                            a32Regs[(n + 7) % ArrLen(a32Regs)], flags);
                a32ShiftReg(theEmitter, log, ins, a32Regs[(n + 5) % ArrLen(a32Regs)], reg,
                            a32Regs[(n + 9) % ArrLen(a32Regs)], flags);
                a32ShiftReg(theEmitter, log, ins, a32Regs[(n + 11) % ArrLen(a32Regs)],
                            a32Regs[(n + 13) % ArrLen(a32Regs)], reg, flags);
                n++;
            }

            // "lsls rdn, rs" is the Thumb-1 shape.
            a32ShiftReg(theEmitter, log, ins, REG_R0, REG_R0, REG_R1, flags);
            a32ShiftReg(theEmitter, log, ins, REG_R7, REG_R7, REG_R6, flags);
            theEmitter->emitIns_R_R(ins, EA_4BYTE, REG_R2, REG_R3, flags);
            log.Expect("%s%s r2, r2, r3", a32Mnemonic(ins), a32S(flags));
            theEmitter->emitIns_R_R(ins, EA_4BYTE, REG_R8, REG_R3, flags);
            log.Expect("%s%s r8, r8, r3", a32Mnemonic(ins), a32S(flags));
        }
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsMul: Multiplications.
//
void CodeGen::genArmV6EmitterUnitTestsMul(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    unsigned n = 0;
    for (regNumber reg : a32Regs)
    {
        regNumber a = a32Regs[(n + 4) % ArrLen(a32Regs)];
        regNumber b = a32Regs[(n + 9) % ArrLen(a32Regs)];
        regNumber c = a32Regs[(n + 13) % ArrLen(a32Regs)];

        for (insFlags flags : {INS_FLAGS_NOT_SET, INS_FLAGS_SET})
        {
            a32Mul(theEmitter, log, reg, a, b, flags);
            a32Mul(theEmitter, log, a, reg, b, flags);
            a32Mul(theEmitter, log, a, b, reg, flags);
        }

        a32Mla(theEmitter, log, reg, a, b, c);
        a32Mla(theEmitter, log, a, reg, b, c);
        a32Mla(theEmitter, log, a, b, reg, c);
        a32Mla(theEmitter, log, a, b, c, reg);

        for (instruction ins : {INS_smull, INS_umull, INS_smlal, INS_umlal})
        {
            a32Mull(theEmitter, log, ins, reg, a, b, c);
            a32Mull(theEmitter, log, ins, a, reg, b, c);
            a32Mull(theEmitter, log, ins, a, b, reg, c);
            a32Mull(theEmitter, log, ins, a, b, c, reg);
        }
        n++;
    }

    // ARMv6 allows the destination of mul to be a source.
    a32Mul(theEmitter, log, REG_R0, REG_R0, REG_R1, INS_FLAGS_NOT_SET);
    a32Mul(theEmitter, log, REG_R2, REG_R3, REG_R2, INS_FLAGS_SET);
    a32Mull(theEmitter, log, INS_umull, REG_R0, REG_R1, REG_R0, REG_R1);

    // The two-operand form "muls rdm, rn" computes rdm * rn.
    for (insFlags flags : {INS_FLAGS_NOT_SET, INS_FLAGS_SET})
    {
        theEmitter->emitIns_R_R(INS_mul, EA_4BYTE, REG_R0, REG_R1, flags);
        log.Expect("mul%s r0, r1, r0", a32S(flags));
        theEmitter->emitIns_R_R(INS_mul, EA_4BYTE, REG_R8, REG_R1, flags);
        log.Expect("mul%s r8, r1, r8", a32S(flags));
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsExt: Extensions, saturation and count leading zeros.
//
void CodeGen::genArmV6EmitterUnitTestsExt(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    unsigned n = 0;
    for (instruction ins : {INS_sxtb, INS_sxth, INS_uxtb, INS_uxth})
    {
        for (regNumber reg : a32Regs)
        {
            a32Ext(theEmitter, log, ins, reg, a32Regs[(n + 3) % ArrLen(a32Regs)]);
            a32Ext(theEmitter, log, ins, a32Regs[(n + 6) % ArrLen(a32Regs)], reg);
            n++;
        }
        a32Ext(theEmitter, log, ins, REG_R0, REG_R0);
        a32Ext(theEmitter, log, ins, REG_R0, REG_R7);
    }

    for (regNumber reg : a32Regs)
    {
        a32Clz(theEmitter, log, reg, a32Regs[(n + 2) % ArrLen(a32Regs)]);
        a32Clz(theEmitter, log, a32Regs[(n + 5) % ArrLen(a32Regs)], reg);
        n++;
    }

    for (int bits = 1; bits <= 32; bits++)
    {
        a32Sat(theEmitter, log, INS_ssat, a32Regs[bits % ArrLen(a32Regs)], a32Regs[(bits * 7) % ArrLen(a32Regs)], bits);
    }
    for (int bits = 0; bits <= 31; bits++)
    {
        a32Sat(theEmitter, log, INS_usat, a32Regs[(bits * 3) % ArrLen(a32Regs)], a32Regs[(bits + 4) % ArrLen(a32Regs)],
               bits);
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsMemAm2: Word and unsigned byte loads and stores.
//
void CodeGen::genArmV6EmitterUnitTestsMemAm2(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    static const int offsets[] = {0, 1, 4, 31, 124, 128, 255, 256, 1020, 1024, 4092, 4095, -1, -4, -255, -256, -4095};

    unsigned n = 0;
    for (instruction ins : {INS_ldr, INS_str, INS_ldrb, INS_strb})
    {
        for (int offset : offsets)
        {
            regNumber rt = a32Regs[n % ArrLen(a32Regs)];
            regNumber rn = a32Regs[(n * 7 + 2) % ArrLen(a32Regs)];
            a32LdSt(theEmitter, log, ins, rt, rn, offset, INS_OPTS_NONE);

            // The Thumb-1 shapes for low registers and SP.
            a32LdSt(theEmitter, log, ins, REG_R1, REG_R2, offset, INS_OPTS_NONE);
            a32LdSt(theEmitter, log, ins, REG_R3, REG_SP, offset, INS_OPTS_NONE);
            n++;
        }

        // Writeback, which the emitter offers as a decrement before the access and an increment after it.
        for (int offset : {1, 4, 255})
        {
            a32LdSt(theEmitter, log, ins, REG_R0, REG_R1, -offset, INS_OPTS_LDST_PRE_DEC);
            a32LdSt(theEmitter, log, ins, REG_R8, REG_SP, -offset, INS_OPTS_LDST_PRE_DEC);
            a32LdSt(theEmitter, log, ins, REG_R2, REG_R3, offset, INS_OPTS_LDST_POST_INC);
            a32LdSt(theEmitter, log, ins, REG_LR, REG_SP, offset, INS_OPTS_LDST_POST_INC);
        }

        for (int shift = 0; shift <= 3; shift++)
        {
            for (regNumber reg : a32Regs)
            {
                a32LdStReg(theEmitter, log, ins, reg, a32Regs[(n + 4) % ArrLen(a32Regs)],
                           a32Regs[(n + 8) % ArrLen(a32Regs)], shift);
                a32LdStReg(theEmitter, log, ins, a32Regs[(n + 1) % ArrLen(a32Regs)], reg,
                           a32Regs[(n + 10) % ArrLen(a32Regs)], shift);
                a32LdStReg(theEmitter, log, ins, a32Regs[(n + 3) % ArrLen(a32Regs)],
                           a32Regs[(n + 12) % ArrLen(a32Regs)], reg, shift);
                n++;
            }
        }

        // The emitter's two-register form has no offset.
        theEmitter->emitIns_R_R(ins, EA_4BYTE, REG_R4, REG_R5);
        log.Expect("%s r4, [r5, #0]", a32Mnemonic(ins));
    }

    // A load into PC is a branch.
    a32LdSt(theEmitter, log, INS_ldr, REG_PC, REG_R0, 4, INS_OPTS_NONE);
    a32LdSt(theEmitter, log, INS_ldr, REG_PC, REG_SP, -4095, INS_OPTS_NONE);
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsMemAm3: Halfword and signed byte loads and stores.
//
void CodeGen::genArmV6EmitterUnitTestsMemAm3(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    static const int offsets[] = {0, 1, 2, 15, 16, 62, 64, 128, 254, 255, -1, -2, -16, -254, -255};

    unsigned n = 0;
    for (instruction ins : {INS_ldrh, INS_strh, INS_ldrsb, INS_ldrsh})
    {
        for (int offset : offsets)
        {
            regNumber rt = a32Regs[n % ArrLen(a32Regs)];
            regNumber rn = a32Regs[(n * 7 + 2) % ArrLen(a32Regs)];
            a32LdSt(theEmitter, log, ins, rt, rn, offset, INS_OPTS_NONE);
            a32LdSt(theEmitter, log, ins, REG_R1, REG_R2, offset, INS_OPTS_NONE);
            a32LdSt(theEmitter, log, ins, REG_R3, REG_SP, offset, INS_OPTS_NONE);
            n++;
        }

        for (int offset : {1, 2, 255})
        {
            a32LdSt(theEmitter, log, ins, REG_R0, REG_R1, -offset, INS_OPTS_LDST_PRE_DEC);
            a32LdSt(theEmitter, log, ins, REG_R8, REG_SP, -offset, INS_OPTS_LDST_PRE_DEC);
            a32LdSt(theEmitter, log, ins, REG_R2, REG_R3, offset, INS_OPTS_LDST_POST_INC);
            a32LdSt(theEmitter, log, ins, REG_LR, REG_R12, offset, INS_OPTS_LDST_POST_INC);
        }

        // A32 halfword and signed byte accesses cannot scale the index register.
        for (regNumber reg : a32Regs)
        {
            a32LdStReg(theEmitter, log, ins, reg, a32Regs[(n + 4) % ArrLen(a32Regs)],
                       a32Regs[(n + 8) % ArrLen(a32Regs)], 0);
            a32LdStReg(theEmitter, log, ins, a32Regs[(n + 1) % ArrLen(a32Regs)], reg,
                       a32Regs[(n + 10) % ArrLen(a32Regs)], 0);
            a32LdStReg(theEmitter, log, ins, a32Regs[(n + 3) % ArrLen(a32Regs)], a32Regs[(n + 12) % ArrLen(a32Regs)],
                       reg, 0);
            n++;
        }

        theEmitter->emitIns_R_R(ins, EA_4BYTE, REG_R4, REG_R5);
        log.Expect("%s r4, [r5, #0]", a32Mnemonic(ins));
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsLdm: Push, pop and store multiple.
//
void CodeGen::genArmV6EmitterUnitTestsLdm(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    // Each single register, which A32 pushes with a pre-indexed str and pops with a post-indexed ldr.
    for (regNumber reg : a32Regs)
    {
        if (reg != REG_SP)
        {
            a32PushPopReg(theEmitter, log, INS_push, reg);
            a32PushPopReg(theEmitter, log, INS_pop, reg);
            a32PushPop(theEmitter, log, INS_push, 1u << reg);
        }
    }
    a32PushPopReg(theEmitter, log, INS_pop, REG_PC);

    static const unsigned pushMasks[] = {0x4010, 0x4FF0, 0x000F, 0x5FFF, 0x0003, 0x0180, 0x4100, 0x1001, 0x0AAA};
    for (unsigned mask : pushMasks)
    {
        a32PushPop(theEmitter, log, INS_push, mask);
    }

    static const unsigned popMasks[] = {0x8010, 0x8FF0, 0x000F, 0x9FFF, 0x0003, 0x0180, 0x8000, 0x4FF0, 0x0555};
    for (unsigned mask : popMasks)
    {
        a32PushPop(theEmitter, log, INS_pop, mask);
    }

    // The emitter's stm writes the base register back; the base is not in the list.
    static const unsigned stmMasks[] = {0x0002, 0x0006, 0x00F0, 0x00FE, 0x4000, 0x4006, 0x1F00, 0x5FFE};
    for (unsigned mask : stmMasks)
    {
        a32Stm(theEmitter, log, REG_R0, mask);
    }
    a32Stm(theEmitter, log, REG_R7, 0x007F);
    a32Stm(theEmitter, log, REG_R12, 0x0FFF);
    a32Stm(theEmitter, log, REG_LR, 0x1001);
    a32Stm(theEmitter, log, REG_R10, 0x0001);
    a32Stm(theEmitter, log, REG_R3, 0x0100);
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsBranch: Branches to labels, near and far in both directions, with every condition,
// and branches to a register.
//
void CodeGen::genArmV6EmitterUnitTestsBranch(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    // To the branch itself and to the instruction before it.
    for (instruction ins : a32Branches)
    {
        BasicBlock* label = genCreateTempLabel();
        genDefineTempLabel(label);
        unsigned target = log.Next();
        theEmitter->emitIns_J(ins, label);
        log.RecordBranch(log.Emitted(), ins, target);

        theEmitter->emitIns_J(ins, label);
        log.RecordBranch(log.Emitted(), ins, target);
    }

    // To the next instruction and over a few.
    for (instruction ins : a32Branches)
    {
        for (unsigned skip : {0u, 1u, 7u})
        {
            BasicBlock* label = genCreateTempLabel();
            theEmitter->emitIns_J(ins, label);
            unsigned branch = log.Emitted();
            for (unsigned i = 0; i < skip; i++)
            {
                instGen(INS_nop);
                log.Expect("nop");
            }
            genDefineTempLabel(label);
            log.RecordBranch(branch, ins, log.Next());
        }
    }

    // Over more than 2^16 words, beyond the range of any Thumb-2 conditional branch, in both directions.
    BasicBlock* back = genCreateTempLabel();
    genDefineTempLabel(back);
    unsigned backTarget = log.Next();

    BasicBlock* forward = genCreateTempLabel();
    unsigned    forwardBranches[ArrLen(a32Branches)];
    for (unsigned i = 0; i < ArrLen(a32Branches); i++)
    {
        theEmitter->emitIns_J(a32Branches[i], forward);
        forwardBranches[i] = log.Emitted();
    }

    for (unsigned i = 0; i < 0x10100; i++)
    {
        instGen(INS_nop);
        log.Expect("nop");
    }

    for (instruction ins : a32Branches)
    {
        theEmitter->emitIns_J(ins, back);
        log.RecordBranch(log.Emitted(), ins, backTarget);
    }

    genDefineTempLabel(forward);
    unsigned forwardTarget = log.Next();
    for (unsigned i = 0; i < ArrLen(a32Branches); i++)
    {
        log.RecordBranch(forwardBranches[i], a32Branches[i], forwardTarget);
    }

    for (regNumber reg : a32Regs)
    {
        theEmitter->emitIns_R(INS_bx, EA_PTRSIZE, reg);
        log.Expect("bx %s", a32RegName(reg));
    }
}

//------------------------------------------------------------------------
// a32RecordLiteral: Record the load of an address from an inline literal that starts at 'first'. ILC relocates
// the literal with R_ARM_REL32 against the target.
//
static void a32RecordLiteral(A32TestLog& log, unsigned first, regNumber reg)
{
    log.Record(first, "ldr %s, [pc, #4]", a32RegName(reg));
    log.Record(first + 1, "add %s, pc, %s", a32RegName(reg), a32RegName(reg));
    log.Record(first + 2, "b .+8");
    log.Record(first + 3, ".word target - .");
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsAddress: The loads of an address from an inline literal, into every register but SP:
// a relocatable immediate (the address of a helper), the address of a data label, and a load through an
// indirection cell.
//
void CodeGen::genArmV6EmitterUnitTestsAddress(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    CORINFO_CONST_LOOKUP helper = m_compiler->compGetHelperFtn(CORINFO_HELP_NEWSFAST);
    assert(helper.accessType == IAT_VALUE);

    // The only data of the method, so the literals of its address need no addend.
    int            value = 0x12345678;
    UNATIVE_OFFSET data  = theEmitter->emitDataConst(&value, sizeof(value), sizeof(value), TYP_INT);
    assert(data == 0);

    for (regNumber reg : a32Regs)
    {
        if (reg == REG_SP)
        {
            continue;
        }

        theEmitter->emitIns_MovRelocatableImmediate(INS_ldr, EA_HANDLE_CNS_RELOC, reg, (BYTE*)helper.addr);
        a32RecordLiteral(log, log.Emitted(4), reg);

        theEmitter->emitIns_R_D(INS_ldr, EA_HANDLE_CNS_RELOC, data, reg);
        a32RecordLiteral(log, log.Emitted(4), reg);
    }

    // emitIns_R_AI loads the address through codegen, which may only use the registers that calls trash once
    // the frame is laid out.
    for (regNumber reg : {REG_R0, REG_R1, REG_R2, REG_R3, REG_R12, REG_LR})
    {
        theEmitter->emitIns_R_AI(INS_ldr, EA_PTR_DSP_RELOC, reg, (ssize_t)helper.addr);
        unsigned first = log.Emitted(5);
        a32RecordLiteral(log, first, reg);
        log.Record(first + 4, "ldr %s, [%s]", a32RegName(reg), a32RegName(reg));
    }
}

//------------------------------------------------------------------------
// a32RecordLabelAddress: Record the computation of the address of the instruction at index 'target' into 'reg',
// from the PC of the instruction at index 'first'.
//
static void a32RecordLabelAddress(A32TestLog& log, unsigned first, regNumber reg, unsigned target)
{
    // The distance from the first instruction + 8, as up to three modified immediate constants.
    int      distance = 4 * ((int)target - (int)first) - 8;
    unsigned chunks[4];
    unsigned count = emitter::emitA32SplitImm((unsigned)abs(distance), chunks);
    if (count > 3)
    {
        jitprintf("A32ERROR %u the distance %d does not split into three constants\n", first, distance);
    }

    for (unsigned i = 0; i < 3; i++)
    {
        log.Record(first + i, "%s %s, %s, #%u", (distance < 0) ? "sub" : "add", a32RegName(reg),
                   (i == 0) ? "pc" : a32RegName(reg), (i < count) ? chunks[i] : 0);
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsLabel: The addresses of labels in the method, computed from the PC, into every register
// but SP: backward and forward, near, and beyond 2^16 words.
//
void CodeGen::genArmV6EmitterUnitTestsLabel(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    BasicBlock* back = genCreateTempLabel();
    genDefineTempLabel(back);
    unsigned backTarget = log.Next();
    instGen(INS_nop);
    log.Expect("nop");

    unsigned n = 0;
    for (regNumber reg : a32Regs)
    {
        if (reg == REG_SP)
        {
            continue;
        }

        genMov32RelocatableDisplacement(back, reg);
        a32RecordLabelAddress(log, log.Emitted(3), reg, backTarget);

        BasicBlock* forward = genCreateTempLabel();
        genMov32RelocatableDisplacement(forward, reg);
        unsigned first = log.Emitted(3);
        for (unsigned i = 0; i < (n % 4) * 3; i++)
        {
            instGen(INS_nop);
            log.Expect("nop");
        }
        genDefineTempLabel(forward);
        a32RecordLabelAddress(log, first, reg, log.Next());
        n++;
    }

    BasicBlock* far = genCreateTempLabel();
    genMov32RelocatableDisplacement(far, REG_R0);
    unsigned farFirst = log.Emitted(3);
    for (unsigned i = 0; i < 0x10101; i++)
    {
        instGen(INS_nop);
        log.Expect("nop");
    }
    genDefineTempLabel(far);
    a32RecordLabelAddress(log, farFirst, REG_R0, log.Next());

    genMov32RelocatableDisplacement(back, REG_R1);
    a32RecordLabelAddress(log, log.Emitted(3), REG_R1, backTarget);
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsCall: Direct calls and jumps to a helper, which ILC relocates with R_ARM_CALL and
// R_ARM_JUMP24, a helper call of genEmitHelperCall, and indirect calls and jumps through every register.
//
void CodeGen::genArmV6EmitterUnitTestsCall(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    CORINFO_CONST_LOOKUP helper = m_compiler->compGetHelperFtn(CORINFO_HELP_NEWSFAST);
    assert(helper.accessType == IAT_VALUE);

    EmitCallParams params;
    params.callType = EC_FUNC_TOKEN;
    params.methHnd  = m_compiler->eeFindHelper(CORINFO_HELP_NEWSFAST);
    params.addr     = helper.addr;
    params.retSize  = EA_UNKNOWN;
    genEmitCallWithCurrentGC(params);
    log.Expect("bl target");

    params.isJump = true;
    genEmitCallWithCurrentGC(params);
    log.Expect("b target");

    genEmitHelperCall(CORINFO_HELP_NEWSFAST, 0, EA_UNKNOWN);
    log.Expect("bl target");

    for (regNumber reg : a32Regs)
    {
        EmitCallParams indirect;
        indirect.callType = EC_INDIR_R;
        indirect.methHnd  = params.methHnd;
        indirect.ireg     = reg;
        indirect.retSize  = EA_UNKNOWN;
        genEmitCallWithCurrentGC(indirect);
        log.Expect("blx %s", a32RegName(reg));

        indirect.isJump = true;
        genEmitCallWithCurrentGC(indirect);
        log.Expect("bx %s", a32RegName(reg));
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsExcl: Exclusive loads. The emitter has no status register operand for the
// exclusive stores, which are therefore a negative section, and no clrex.
//
void CodeGen::genArmV6EmitterUnitTestsExcl(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    unsigned n = 0;
    for (instruction ins : {INS_ldrex, INS_ldrexb, INS_ldrexh})
    {
        for (regNumber reg : a32Regs)
        {
            a32Ldrex(theEmitter, log, ins, reg, a32Regs[(n + 5) % ArrLen(a32Regs)]);
            a32Ldrex(theEmitter, log, ins, a32Regs[(n + 9) % ArrLen(a32Regs)], reg);
            n++;
        }
    }

    // ldrexd takes an even register that is not r14, and the one after it.
    for (regNumber reg : a32Regs)
    {
        a32Ldrexd(theEmitter, log, (regNumber)(REG_R0 + 2 * (n % 7)), reg);
        n++;
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsBarrier: The data memory barrier, which ARMv6 has as a CP15 operation on a register
// that holds zero. The test method is compiled with MinOpts, which reserves that register and keeps consecutive
// barriers.
//
void CodeGen::genArmV6EmitterUnitTestsBarrier(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    for (int i = 0; i < 2; i++)
    {
        instGen_MemoryBarrier();
        unsigned first = log.Emitted(2);
        log.Record(first, "mov r10, #0");
        log.Record(first + 1, "mcr p15, 0, r10, c7, c10, 5");
    }

    for (regNumber reg : a32Regs)
    {
        theEmitter->emitIns_R(INS_dmb, EA_4BYTE, reg);
        log.Expect("mcr p15, 0, %s, c7, c10, 5", a32RegName(reg));
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsFunclet: Calls to finally funclets (genCallFinally) and the funclet prologs and
// epilogs (genFuncletProlog, genFuncletEpilog), through the emitter calls that they make.
//
void CodeGen::genArmV6EmitterUnitTestsFunclet(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    // A call that returns to a branch to the continuation, and one that returns to a nop before it.
    BasicBlock* finallyLabel      = genCreateTempLabel();
    BasicBlock* continuationLabel = genCreateTempLabel();
    theEmitter->emitIns_J(INS_bl, finallyLabel);
    unsigned firstCall = log.Emitted();
    theEmitter->emitIns_J(INS_b, continuationLabel);
    unsigned branch = log.Emitted();
    theEmitter->emitIns_J(INS_bl, finallyLabel);
    unsigned secondCall = log.Emitted();
    instGen(INS_nop);
    log.Expect("nop");
    genDefineTempLabel(continuationLabel);
    log.RecordBranch(branch, INS_b, log.Next());

    genDefineTempLabel(finallyLabel);
    log.RecordBranch(firstCall, INS_bl, log.Next());
    log.RecordBranch(secondCall, INS_bl, log.Next());

    // The frame holds LR and the outgoing argument space, padded to 8 bytes. The prolog allocates one or two
    // words by pushing r3, or r2 and r3, with LR, and more by subtracting from SP one modified immediate at a time.
    for (unsigned mask : {0x4000u, 0x4008u, 0x400Cu})
    {
        a32PushPop(theEmitter, log, INS_push, mask);
    }
    for (unsigned mask : {0x8000u, 0x8008u, 0x800Cu})
    {
        a32PushPop(theEmitter, log, INS_pop, mask);
    }

    a32StackAdjustments(theEmitter, log, INS_sub);
    a32StackAdjustments(theEmitter, log, INS_add);
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsLocalloc: The instructions of localloc (genLclHeap), through the emitter calls that it
// makes, with its count and temporary registers in low and high registers. Codegen may only set callee-saved
// registers that the prolog saves, so the test uses the others.
//
void CodeGen::genArmV6EmitterUnitTestsLocalloc(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    struct Regs
    {
        regNumber count;
        regNumber temp;
    };
    for (const Regs& regs : {Regs{REG_R0, REG_R1}, Regs{REG_R3, REG_R12}, Regs{REG_LR, REG_R2}})
    {
        const char* cnt = a32RegName(regs.count);
        const char* tmp = a32RegName(regs.temp);

        // Where the flags do not matter, the emitter sets them for low registers, as the Thumb-1 forms do.
        const char* cntS = emitter::isLowRegister(regs.count) ? "s" : "";
        const char* tmpS = emitter::isLowRegister(regs.temp) ? "s" : "";

        // A size of zero gives null.
        theEmitter->emitIns_R_R(INS_TEST, EA_4BYTE, regs.count, regs.count);
        log.Expect("tst %s, %s", cnt, cnt);

        // Up to four words are pushed.
        inst_IV(INS_push, (unsigned)genRegMask(regs.count));
        log.Expect("push {%s}", cnt);

        // Less than a page is subtracted from SP after touching it, unless it must be zeroed.
        theEmitter->emitIns_R_R_I(INS_ldr, EA_4BYTE, regs.count, REG_SPBASE, 0);
        log.Expect("ldr %s, [sp, #0]", cnt);
        a32StackAdjustments(theEmitter, log, INS_sub);

        // A variable size is rounded up to 8 bytes.
        inst_RV_IV(INS_add, regs.count, STACK_ALIGN - 1, EA_4BYTE);
        log.Expect("add%s %s, %s, #7", cntS, cnt, cnt);
        inst_RV_IV(INS_AND, regs.count, ~(STACK_ALIGN - 1), EA_4BYTE);
        log.Expect("bic %s, %s, #7", cnt, cnt);

        // Zeroing pushes two words at a time.
        instGen_Set_Reg_To_Zero(EA_PTRSIZE, regs.temp);
        log.Expect("mov%s %s, #0", tmpS, tmp);
        inst_IV(INS_push, (unsigned)genRegMask(regs.temp));
        log.Expect("push {%s}", tmp);
        theEmitter->emitIns_R_I(INS_sub, EA_PTRSIZE, regs.count, STACK_ALIGN, INS_FLAGS_SET);
        log.Expect("subs %s, %s, #8", cnt, cnt);

        // Otherwise SP moves down a page at a time, touching each page.
        theEmitter->emitIns_R_R_R(INS_sub, EA_PTRSIZE, regs.count, REG_SPBASE, regs.count, INS_FLAGS_SET);
        log.Expect("subs %s, sp, %s", cnt, cnt);
        theEmitter->emitIns_R_R_I(INS_sub, EA_PTRSIZE, regs.temp, REG_SPBASE, 0x1000);
        log.Expect("sub %s, sp, #4096", tmp);
        theEmitter->emitIns_R_R(INS_cmp, EA_PTRSIZE, regs.temp, regs.count);
        log.Expect("cmp %s, %s", tmp, cnt);
        theEmitter->emitIns_Mov(INS_mov, EA_PTRSIZE, REG_SPBASE, regs.temp, /* canSkip */ false);
        log.Expect("mov sp, %s", tmp);

        // The outgoing argument space moves below the allocation, which starts above it.
        genStackPointerAdjustment(8, regs.temp);
        log.Expect("add sp, sp, #8");
        genStackPointerAdjustment(0x1234, regs.temp);
        unsigned first = log.Emitted(3);
        log.Record(first, "mov %s, #564", tmp);
        log.Record(first + 1, "orr %s, %s, #4096", tmp, tmp);
        log.Record(first + 2, "add sp, sp, %s", tmp);
        genInstrWithConstant(INS_add, EA_PTRSIZE, regs.count, REG_SPBASE, 8, INS_FLAGS_DONT_CARE, regs.temp);
        log.Expect("add %s, sp, #8", cnt);
        inst_Mov(TYP_I_IMPL, regs.count, REG_SPBASE, /* canSkip */ false);
        log.Expect("mov %s, sp", cnt);
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsVfp: VFPv2 instructions on s0-s31 and d0-d15.
//
void CodeGen::genArmV6EmitterUnitTestsVfp(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);

    unsigned n = 0;
    for (emitAttr size : {EA_4BYTE, EA_8BYTE})
    {
        unsigned  step  = (size == EA_8BYTE) ? 2 : 1;
        unsigned  count = 32 / step;
        regNumber first = REG_F0;

        for (unsigned i = 0; i < count; i++)
        {
            regNumber reg = (regNumber)(first + i * step);
            regNumber a   = (regNumber)(first + ((i + 5) % count) * step);
            regNumber b   = (regNumber)(first + ((i * 3 + 11) % count) * step);

            for (instruction ins : {INS_vadd, INS_vsub, INS_vmul, INS_vdiv})
            {
                a32Vfp3(theEmitter, log, ins, size, reg, a, b);
                a32Vfp3(theEmitter, log, ins, size, a, reg, b);
                a32Vfp3(theEmitter, log, ins, size, a, b, reg);
            }
            for (instruction ins : {INS_vmov, INS_vabs, INS_vneg, INS_vsqrt, INS_vcmp})
            {
                a32Vfp2(theEmitter, log, ins, size, reg, b);
                a32Vfp2(theEmitter, log, ins, size, a, reg);
            }
        }

        // The offsets of vldr and vstr: words up to 1020 bytes in both directions.
        for (int offset : {0, 4, 8, 252, 256, 1016, 1020, -4, -256, -1020})
        {
            for (instruction ins : {INS_vldr, INS_vstr})
            {
                a32VldrVstr(theEmitter, log, ins, size, (regNumber)(first + (n % count) * step),
                            a32Regs[n % ArrLen(a32Regs)], offset);
                n++;
            }
        }
        for (unsigned i = 0; i < count; i++)
        {
            a32VldrVstr(theEmitter, log, INS_vldr, size, (regNumber)(first + i * step), a32Regs[i % ArrLen(a32Regs)],
                        4 * (int)i);
            a32VldrVstr(theEmitter, log, INS_vstr, size, (regNumber)(first + i * step),
                        a32Regs[(i + 7) % ArrLen(a32Regs)], -4 * (int)i);
        }

        for (unsigned length : {1u, 2u, 4u, count / 2, count})
        {
            regNumber low = (regNumber)(first + ((count - length) / 2) * step);
            a32VldmVstm(theEmitter, log, INS_vldm, size, low, length, a32Regs[length % ArrLen(a32Regs)]);
            a32VldmVstm(theEmitter, log, INS_vstm, size, low, length, a32Regs[(length + 6) % ArrLen(a32Regs)]);
        }

        // vpush and vpop take at most 16 registers.
        for (unsigned length : {1u, 2u, 8u, 16u})
        {
            regNumber low = (regNumber)(first + (count - length) * step);
            a32VpushVpop(theEmitter, log, INS_vpush, size, low, length);
            a32VpushVpop(theEmitter, log, INS_vpop, size, low, length);
            a32VpushVpop(theEmitter, log, INS_vpush, size, first, length);
            a32VpushVpop(theEmitter, log, INS_vpop, size, first, length);
        }
    }

    for (unsigned i = 0; i < 32; i++)
    {
        regNumber s = (regNumber)(REG_F0 + i);
        regNumber d = (regNumber)(REG_F0 + 2 * (i % 16));
        regNumber r = a32Regs[i % ArrLen(a32Regs)];

        a32Vcvt(theEmitter, log, INS_vcvt_d2i, s, d);
        a32Vcvt(theEmitter, log, INS_vcvt_d2u, (regNumber)(REG_F31 - i), d);
        a32Vcvt(theEmitter, log, INS_vcvt_d2f, s, (regNumber)(REG_F30 - 2 * (i % 16)));
        a32Vcvt(theEmitter, log, INS_vcvt_f2i, s, (regNumber)(REG_F31 - i));
        a32Vcvt(theEmitter, log, INS_vcvt_f2u, (regNumber)(REG_F31 - i), s);
        a32Vcvt(theEmitter, log, INS_vcvt_i2f, s, (regNumber)(REG_F0 + (i + 7) % 32));
        a32Vcvt(theEmitter, log, INS_vcvt_u2f, (regNumber)(REG_F0 + (i + 13) % 32), s);
        a32Vcvt(theEmitter, log, INS_vcvt_i2d, d, s);
        a32Vcvt(theEmitter, log, INS_vcvt_u2d, d, (regNumber)(REG_F31 - i));
        a32Vcvt(theEmitter, log, INS_vcvt_f2d, (regNumber)(REG_F30 - 2 * (i % 16)), s);

        a32VmovSingle(theEmitter, log, false, s, r);
        a32VmovSingle(theEmitter, log, true, s, r);
        a32VmovDouble(theEmitter, log, false, d, r, a32Regs[(i + 1) % ArrLen(a32Regs)]);
        a32VmovDouble(theEmitter, log, false, d, r, r);
        a32VmovDouble(theEmitter, log, true, d, a32Regs[(i + 3) % ArrLen(a32Regs)], r);
    }

    for (regNumber reg : a32Regs)
    {
        a32Vmrs(theEmitter, log, reg);
    }
    a32Vmrs(theEmitter, log, REG_PC);
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsFuzz: Seeded random instructions: every modified immediate constant, every
// general register in every operand slot of each form, with the other operands, the flags, the shifts and
// the offsets drawn at random, and random branches with every condition.
//
void CodeGen::genArmV6EmitterUnitTestsFuzz(unsigned start)
{
    emitter*   theEmitter = GetEmitter();
    A32TestLog log(theEmitter, start);
    A32Random  random(0x41333236);

    static const instruction dpOps[]     = {INS_add, INS_sub, INS_rsb, INS_adc, INS_sbc,
                                            INS_and, INS_orr, INS_eor, INS_bic};
    static const instruction regOps[]    = {INS_add, INS_sub, INS_adc, INS_sbc, INS_and, INS_orr, INS_eor, INS_bic};
    static const instruction cmpOps[]    = {INS_cmp, INS_cmn, INS_tst, INS_teq};
    static const instruction shiftOps[]  = {INS_lsl, INS_lsr, INS_asr, INS_ror};
    static const instruction extOps[]    = {INS_sxtb, INS_sxth, INS_uxtb, INS_uxth};
    static const instruction mullOps[]   = {INS_smull, INS_umull, INS_smlal, INS_umlal};
    static const instruction am2Ops[]    = {INS_ldr, INS_str, INS_ldrb, INS_strb};
    static const instruction am3Ops[]    = {INS_ldrh, INS_strh, INS_ldrsb, INS_ldrsh};
    static const instruction vfp3Ops[]   = {INS_vadd, INS_vsub, INS_vmul, INS_vdiv};
    static const instruction vfp2Ops[]   = {INS_vmov, INS_vabs, INS_vneg, INS_vsqrt, INS_vcmp};
    static const insOpts     shiftOpts[] = {INS_OPTS_NONE, INS_OPTS_LSL, INS_OPTS_LSR,
                                            INS_OPTS_ASR,  INS_OPTS_ROR, INS_OPTS_RRX};

    // A random shift of the register rm, which leaves SP unshifted (see a32UnshiftedSp).
    auto randomShift = [&random](regNumber rm, insOpts* opt, int* amount) {
        *opt = (rm == REG_SP) ? INS_OPTS_NONE : shiftOpts[random.Below(ArrLen(shiftOpts))];
        switch (*opt)
        {
            case INS_OPTS_NONE:
                *amount = 0;
                break;
            case INS_OPTS_RRX:
                *amount = 1;
                break;
            default:
                // The emitter takes shifts by 1 to 31; it never asks for LSR or ASR by 32.
                *amount = 1 + random.Below(31);
                break;
        }
    };

    // Every modified immediate constant once, at the smallest rotation that encodes it, as assemblers and
    // the encoder pick it.
    for (unsigned rotation = 0; rotation < 16; rotation++)
    {
        for (unsigned imm8 = 0; imm8 < 256; imm8++)
        {
            uint32_t value    = BitOperations::RotateRight(imm8, 2 * rotation);
            bool     smallest = true;
            for (unsigned smaller = 0; smaller < rotation; smaller++)
            {
                smallest &= BitOperations::RotateLeft(value, 2 * smaller) > 0xFF;
            }
            if (!smallest)
            {
                continue;
            }

            int       imm   = (int)value;
            regNumber rd    = random.Reg();
            regNumber rn    = random.Reg();
            insFlags  flags = random.Flags();
            unsigned  kind  = random.Below(ArrLen(dpOps) + 6);

            if (kind < ArrLen(dpOps))
            {
                instruction ins = dpOps[kind];
                if ((imm == 0) && ((ins == INS_add) || (ins == INS_sub)))
                {
                    flags = INS_FLAGS_SET;
                }
                a32DpImm(theEmitter, log, ins, rd, rn, imm, flags);
            }
            else if (kind < ArrLen(dpOps) + 2)
            {
                a32MovImm(theEmitter, log, (kind == ArrLen(dpOps)) ? INS_mov : INS_mvn, rd, imm, flags);
            }
            else
            {
                a32CmpImm(theEmitter, log, cmpOps[kind - ArrLen(dpOps) - 2], rn, imm);
            }
        }
    }

    // Every register in every slot.
    for (regNumber reg : a32Regs)
    {
        for (instruction ins : regOps)
        {
            for (unsigned slot = 0; slot < 3; slot++)
            {
                regNumber regs[3] = {random.Reg(), random.Reg(), random.Reg()};
                regs[slot]        = reg;
                insOpts opt;
                int     amount;
                randomShift(regs[2], &opt, &amount);
                a32DpReg(theEmitter, log, ins, regs[0], regs[1], regs[2], opt, amount, random.Flags());
            }
        }

        for (instruction ins : cmpOps)
        {
            insOpts   opt;
            int       amount;
            regNumber rm = random.Reg();
            randomShift(rm, &opt, &amount);
            a32CmpReg(theEmitter, log, ins, reg, rm, opt, amount);
            randomShift(reg, &opt, &amount);
            a32CmpReg(theEmitter, log, ins, random.Reg(), reg, opt, amount);
        }

        insOpts   opt;
        int       amount;
        regNumber rm = random.Reg();
        randomShift(rm, &opt, &amount);
        a32MvnReg(theEmitter, log, reg, rm, opt, amount, random.Flags());
        randomShift(reg, &opt, &amount);
        a32MvnReg(theEmitter, log, random.Reg(), reg, opt, amount, random.Flags());

        for (instruction ins : shiftOps)
        {
            rm = random.Reg();
            a32ShiftImm(theEmitter, log, ins, reg, a32UnshiftedSp(rm, INS_OPTS_LSL), 1 + random.Below(31),
                        random.Flags());
            if (reg != REG_SP)
            {
                a32ShiftImm(theEmitter, log, ins, random.Reg(), reg, 1 + random.Below(31), random.Flags());
            }
            a32ShiftReg(theEmitter, log, ins, reg, random.Reg(), random.Reg(), random.Flags());
            a32ShiftReg(theEmitter, log, ins, random.Reg(), reg, random.Reg(), random.Flags());
            a32ShiftReg(theEmitter, log, ins, random.Reg(), random.Reg(), reg, random.Flags());
        }

        a32Mul(theEmitter, log, reg, random.Reg(), random.Reg(), random.Flags());
        a32Mul(theEmitter, log, random.Reg(), reg, random.Reg(), random.Flags());
        a32Mul(theEmitter, log, random.Reg(), random.Reg(), reg, random.Flags());
        for (unsigned slot = 0; slot < 4; slot++)
        {
            regNumber regs[4] = {random.Reg(), random.Reg(), random.Reg(), random.Reg()};
            regs[slot]        = reg;
            a32Mla(theEmitter, log, regs[0], regs[1], regs[2], regs[3]);

            // RdLo and RdHi must differ.
            regs[0]    = random.Reg();
            regs[1]    = random.Reg();
            regs[2]    = random.Reg();
            regs[3]    = random.Reg();
            regs[slot] = reg;
            while (regs[0] == regs[1])
            {
                regs[(slot == 1) ? 0 : 1] = random.Reg();
            }
            a32Mull(theEmitter, log, mullOps[random.Below(ArrLen(mullOps))], regs[0], regs[1], regs[2], regs[3]);
        }

        for (instruction ins : extOps)
        {
            a32Ext(theEmitter, log, ins, reg, random.Reg());
            a32Ext(theEmitter, log, ins, random.Reg(), reg);
        }
        a32Clz(theEmitter, log, reg, random.Reg());
        a32Clz(theEmitter, log, random.Reg(), reg);
        a32Sat(theEmitter, log, INS_ssat, reg, random.Reg(), 1 + random.Below(32));
        a32Sat(theEmitter, log, INS_ssat, random.Reg(), reg, 1 + random.Below(32));
        a32Sat(theEmitter, log, INS_usat, reg, random.Reg(), random.Below(32));
        a32Sat(theEmitter, log, INS_usat, random.Reg(), reg, random.Below(32));

        for (instruction ins : am2Ops)
        {
            int offset = (int)random.Below(4096) * (random.Coin() ? 1 : -1);
            a32LdSt(theEmitter, log, ins, reg, random.Reg(), offset, INS_OPTS_NONE);
            a32LdSt(theEmitter, log, ins, random.Reg(), reg, offset, INS_OPTS_NONE);
            a32LdStReg(theEmitter, log, ins, reg, random.Reg(), random.Reg(), random.Below(4));
            a32LdStReg(theEmitter, log, ins, random.Reg(), reg, random.Reg(), random.Below(4));
            a32LdStReg(theEmitter, log, ins, random.Reg(), random.Reg(), reg, random.Below(4));
        }
        for (instruction ins : am3Ops)
        {
            int offset = (int)random.Below(256) * (random.Coin() ? 1 : -1);
            a32LdSt(theEmitter, log, ins, reg, random.Reg(), offset, INS_OPTS_NONE);
            a32LdSt(theEmitter, log, ins, random.Reg(), reg, offset, INS_OPTS_NONE);
            a32LdStReg(theEmitter, log, ins, reg, random.Reg(), random.Reg(), 0);
            a32LdStReg(theEmitter, log, ins, random.Reg(), reg, random.Reg(), 0);
            a32LdStReg(theEmitter, log, ins, random.Reg(), random.Reg(), reg, 0);
        }

        // Writeback is UNPREDICTABLE when the base register is also the one loaded or stored.
        for (instruction ins : {INS_ldr, INS_strb, INS_ldrh, INS_ldrsb})
        {
            regNumber other = random.Reg();
            while (other == reg)
            {
                other = random.Reg();
            }
            int  offset = 1 + (int)random.Below(255);
            bool post   = random.Coin();
            a32LdSt(theEmitter, log, ins, reg, other, post ? offset : -offset,
                    post ? INS_OPTS_LDST_POST_INC : INS_OPTS_LDST_PRE_DEC);
            post = random.Coin();
            a32LdSt(theEmitter, log, ins, other, reg, post ? offset : -offset,
                    post ? INS_OPTS_LDST_POST_INC : INS_OPTS_LDST_PRE_DEC);
        }

        a32Ldrex(theEmitter, log, INS_ldrex, reg, random.Reg());
        a32Ldrex(theEmitter, log, INS_ldrexb, random.Reg(), reg);
        a32Ldrex(theEmitter, log, INS_ldrexh, reg, random.Reg());
        a32Ldrexd(theEmitter, log, (regNumber)(REG_R0 + 2 * random.Below(7)), reg);

        if (reg != REG_SP)
        {
            a32PushPopReg(theEmitter, log, random.Coin() ? INS_push : INS_pop, reg);
            unsigned  mask = (random.Next() & 0x5FFF) | (1u << reg);
            regNumber base = random.Reg();
            while ((base == REG_SP) || ((mask & (1u << base)) != 0))
            {
                base = random.Reg();
            }
            a32Stm(theEmitter, log, base, mask);
        }

        regNumber s = (regNumber)(REG_F0 + random.Below(32));
        a32VldrVstr(theEmitter, log, random.Coin() ? INS_vldr : INS_vstr, EA_4BYTE, s, reg,
                    4 * ((int)random.Below(511) - 255));
        a32VmovSingle(theEmitter, log, random.Coin(), s, reg);
        regNumber d     = (regNumber)(REG_F0 + 2 * random.Below(16));
        regNumber other = random.Reg();
        while (other == reg)
        {
            other = random.Reg();
        }
        a32VmovDouble(theEmitter, log, random.Coin(), d, reg, other);
        a32VmovDouble(theEmitter, log, random.Coin(), d, other, reg);
        a32Vmrs(theEmitter, log, reg);
    }

    // Every VFP register in every slot.
    for (emitAttr size : {EA_4BYTE, EA_8BYTE})
    {
        unsigned step  = (size == EA_8BYTE) ? 2 : 1;
        unsigned count = 32 / step;
        for (unsigned i = 0; i < count; i++)
        {
            regNumber reg = (regNumber)(REG_F0 + i * step);
            auto      any = [&]() {
                return (regNumber)(REG_F0 + random.Below(count) * step);
            };

            for (instruction ins : vfp3Ops)
            {
                a32Vfp3(theEmitter, log, ins, size, reg, any(), any());
                a32Vfp3(theEmitter, log, ins, size, any(), reg, any());
                a32Vfp3(theEmitter, log, ins, size, any(), any(), reg);
            }
            for (instruction ins : vfp2Ops)
            {
                a32Vfp2(theEmitter, log, ins, size, reg, any());
                a32Vfp2(theEmitter, log, ins, size, any(), reg);
            }
            a32VldrVstr(theEmitter, log, random.Coin() ? INS_vldr : INS_vstr, size, reg, random.Reg(),
                        4 * ((int)random.Below(511) - 255));

            unsigned length = 1 + random.Below(count - i);
            a32VldmVstm(theEmitter, log, random.Coin() ? INS_vldm : INS_vstm, size, reg, length, random.Reg());
            length = 1 + random.Below(min(count - i, 16u));
            a32VpushVpop(theEmitter, log, random.Coin() ? INS_vpush : INS_vpop, size, reg, length);
        }
    }
    for (unsigned i = 0; i < 32; i++)
    {
        regNumber s    = (regNumber)(REG_F0 + i);
        regNumber d    = (regNumber)(REG_F0 + 2 * (i / 2));
        auto      anyS = [&]() {
            return (regNumber)(REG_F0 + random.Below(32));
        };
        auto anyD = [&]() {
            return (regNumber)(REG_F0 + 2 * random.Below(16));
        };

        a32Vcvt(theEmitter, log, INS_vcvt_d2i, s, anyD());
        a32Vcvt(theEmitter, log, INS_vcvt_d2u, anyS(), d);
        a32Vcvt(theEmitter, log, INS_vcvt_d2f, s, anyD());
        a32Vcvt(theEmitter, log, INS_vcvt_f2i, s, anyS());
        a32Vcvt(theEmitter, log, INS_vcvt_f2u, anyS(), s);
        a32Vcvt(theEmitter, log, INS_vcvt_i2f, s, anyS());
        a32Vcvt(theEmitter, log, INS_vcvt_u2f, anyS(), s);
        a32Vcvt(theEmitter, log, INS_vcvt_i2d, anyD(), s);
        a32Vcvt(theEmitter, log, INS_vcvt_u2d, d, anyS());
        a32Vcvt(theEmitter, log, INS_vcvt_f2d, anyD(), s);
    }

    // Random branches with every condition to labels before and after them.
    const unsigned labelCount = 32;
    BasicBlock*    labels[labelCount];
    unsigned       targets[labelCount];
    unsigned       defined = 0;

    struct Pending
    {
        unsigned    index;
        instruction ins;
        unsigned    label;
    };
    const unsigned pendingCapacity = 1024;
    Pending        pending[pendingCapacity];
    unsigned       pendingCount = 0;

    for (unsigned i = 0; i < labelCount; i++)
    {
        labels[i] = genCreateTempLabel();
    }

    for (unsigned step = 0; step < 64 * labelCount; step++)
    {
        if ((step % 64) == 63)
        {
            genDefineTempLabel(labels[defined]);
            targets[defined] = log.Next();
            defined++;
        }
        else if (random.Coin() && (pendingCount < pendingCapacity))
        {
            instruction ins   = a32Branches[random.Below(ArrLen(a32Branches))];
            unsigned    label = random.Below(labelCount);
            theEmitter->emitIns_J(ins, labels[label]);
            unsigned index = log.Emitted();
            if (label < defined)
            {
                log.RecordBranch(index, ins, targets[label]);
            }
            else
            {
                pending[pendingCount++] = {index, ins, label};
            }
        }
        else
        {
            a32DpReg(theEmitter, log, regOps[random.Below(ArrLen(regOps))], random.Reg(), random.Reg(), random.Reg(),
                     INS_OPTS_NONE, 0, INS_FLAGS_SET);
        }
    }

    for (unsigned i = 0; i < pendingCount; i++)
    {
        log.RecordBranch(pending[i].index, pending[i].ins, targets[pending[i].label]);
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsPredicates: Print the answers of the A32 immediate and offset predicates for
// candidate values: every modified immediate constant with its neighbours, negation and complement, and the
// offsets around the limits of every addressing mode.
//
void CodeGen::genArmV6EmitterUnitTestsPredicates()
{
    auto printImm = [this](int imm) {
        jitprintf("A32PRED imm %d modimm=%d alu=%d mov=%d add=%d add.s=%d cmp=%d addsp=%d vi.add=%d vi.sub=%d "
                  "vi.cmp=%d vi.cmn=%d vi.and=%d vi.bic=%d vi.orr=%d vi.orn=%d vi.mvn=%d vi.mov=%d vi.eor=%d "
                  "vi.tst=%d vi.teq=%d vi.adc=%d vi.sbc=%d vi.rsb=%d vi.addw=%d vi.subw=%d\n",
                  imm, emitter::isModImmConst(imm), emitter::emitIns_valid_imm_for_alu(imm),
                  emitter::emitIns_valid_imm_for_mov(imm), emitter::emitIns_valid_imm_for_add(imm, INS_FLAGS_DONT_CARE),
                  emitter::emitIns_valid_imm_for_add(imm, INS_FLAGS_SET),
                  emitter::emitIns_valid_imm_for_cmp(imm, INS_FLAGS_SET), emitter::emitIns_valid_imm_for_add_sp(imm),
                  validImmForInstr(INS_add, imm), validImmForInstr(INS_sub, imm), validImmForInstr(INS_cmp, imm),
                  validImmForInstr(INS_cmn, imm), validImmForInstr(INS_and, imm), validImmForInstr(INS_bic, imm),
                  validImmForInstr(INS_orr, imm), validImmForInstr(INS_orn, imm), validImmForInstr(INS_mvn, imm),
                  validImmForInstr(INS_mov, imm), validImmForInstr(INS_eor, imm), validImmForInstr(INS_tst, imm),
                  validImmForInstr(INS_teq, imm), validImmForInstr(INS_adc, imm), validImmForInstr(INS_sbc, imm),
                  validImmForInstr(INS_rsb, imm), validImmForInstr(INS_addw, imm), validImmForInstr(INS_subw, imm));
    };

    for (unsigned rotation = 0; rotation < 16; rotation++)
    {
        for (unsigned imm8 = 0; imm8 < 256; imm8++)
        {
            uint32_t value    = BitOperations::RotateRight(imm8, 2 * rotation);
            bool     smallest = true;
            for (unsigned smaller = 0; smaller < rotation; smaller++)
            {
                smallest &= BitOperations::RotateLeft(value, 2 * smaller) > 0xFF;
            }
            if (smallest)
            {
                printImm((int)value);
                printImm((int)(value + 1));
                printImm((int)(value - 1));
                printImm((int)(0 - value));
                printImm((int)~value);
            }
        }
    }

    auto printOffset = [this](int offset) {
        jitprintf("A32PRED off %d ldst4=%d ldst2=%d ldst1=%d vldst=%d ldr=%d str=%d ldrb=%d strb=%d ldrh=%d "
                  "strh=%d ldrsb=%d ldrsh=%d ldrd=%d strd=%d vldr=%d vstr=%d ldrex=%d vi.ldr=%d vi.strh=%d "
                  "vi.ldrsb=%d vi.vldr=%d vi.vstr=%d disp.int=%d disp.ubyte=%d disp.byte=%d disp.short=%d "
                  "disp.ushort=%d disp.float=%d disp.double=%d\n",
                  offset, emitter::emitIns_valid_imm_for_ldst_offset(offset, EA_4BYTE),
                  emitter::emitIns_valid_imm_for_ldst_offset(offset, EA_2BYTE),
                  emitter::emitIns_valid_imm_for_ldst_offset(offset, EA_1BYTE),
                  emitter::emitIns_valid_imm_for_vldst_offset(offset), emitter::isValidA32LdStOffset(INS_ldr, offset),
                  emitter::isValidA32LdStOffset(INS_str, offset), emitter::isValidA32LdStOffset(INS_ldrb, offset),
                  emitter::isValidA32LdStOffset(INS_strb, offset), emitter::isValidA32LdStOffset(INS_ldrh, offset),
                  emitter::isValidA32LdStOffset(INS_strh, offset), emitter::isValidA32LdStOffset(INS_ldrsb, offset),
                  emitter::isValidA32LdStOffset(INS_ldrsh, offset), emitter::isValidA32LdStOffset(INS_ldrd, offset),
                  emitter::isValidA32LdStOffset(INS_strd, offset), emitter::isValidA32LdStOffset(INS_vldr, offset),
                  emitter::isValidA32LdStOffset(INS_vstr, offset), emitter::isValidA32LdStOffset(INS_ldrex, offset),
                  validImmForInstr(INS_ldr, offset), validImmForInstr(INS_strh, offset),
                  validImmForInstr(INS_ldrsb, offset), validImmForInstr(INS_vldr, offset),
                  validImmForInstr(INS_vstr, offset), validDispForLdSt(offset, TYP_INT),
                  validDispForLdSt(offset, TYP_UBYTE), validDispForLdSt(offset, TYP_BYTE),
                  validDispForLdSt(offset, TYP_SHORT), validDispForLdSt(offset, TYP_USHORT),
                  validDispForLdSt(offset, TYP_FLOAT), validDispForLdSt(offset, TYP_DOUBLE));
    };

    for (int offset = -1030; offset <= 1030; offset++)
    {
        printOffset(offset);
    }
    for (int offset : {2047, 2048, 4080, 4091, 4092, 4093, 4094, 4095, 4096, 4097, 4100, 8192, 65536})
    {
        printOffset(offset);
        printOffset(-offset);
    }
}

//------------------------------------------------------------------------
// genArmV6EmitterUnitTestsNegative: Emit the instruction of a negative section. Each one is a form that
// ARMv6 does not have or an operand combination that A32 makes UNPREDICTABLE, and must fail the compilation
// through NYI_ARMV6 or a check that also stops a Release JIT. A run can only check one of them.
//
void CodeGen::genArmV6EmitterUnitTestsNegative(const char* sections)
{
    using Emit = void (*)(CodeGen* codeGen, emitter* emit);

    struct Negative
    {
        const char* name;
        Emit        emit;
    };

    // clang-format off
    static const Negative negatives[] = {
        {"neg-movw", [](CodeGen*, emitter* emit) { emit->emitIns_R_I(INS_movw, EA_4BYTE, REG_R0, 0x1234); }},
        {"neg-movt", [](CodeGen*, emitter* emit) { emit->emitIns_R_I(INS_movt, EA_4BYTE, REG_R0, 0x1234); }},
        {"neg-mov-imm16", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_I(INS_mov, EA_4BYTE, REG_R0, 0x1234, INS_FLAGS_NOT_SET); }},
        {"neg-sdiv", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_R(INS_sdiv, EA_4BYTE, REG_R0, REG_R1, REG_R2); }},
        {"neg-udiv", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_R(INS_udiv, EA_4BYTE, REG_R0, REG_R1, REG_R2); }},
        {"neg-ubfx", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_I_I(INS_ubfx, EA_4BYTE, REG_R0, REG_R1, 4, 8); }},
        {"neg-sbfx", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_I_I(INS_sbfx, EA_4BYTE, REG_R0, REG_R1, 4, 8); }},
        {"neg-bfi", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_I_I(INS_bfi, EA_4BYTE, REG_R0, REG_R1, 4, 8); }},
        {"neg-bfc", [](CodeGen*, emitter* emit) { emit->emitIns_R_I_I(INS_bfc, EA_4BYTE, REG_R0, 4, 8); }},
        {"neg-mls", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_R_R(INS_mls, EA_4BYTE, REG_R0, REG_R1, REG_R2, REG_R3); }},
        {"neg-dmb", [](CodeGen*, emitter* emit) { emit->emitIns_I(INS_dmb, EA_4BYTE, INS_BARRIER_SY); }},
        {"neg-barrier-unreserved", [](CodeGen* codeGen, emitter*) {
            codeGen->regSet.rsMaskResvd &= ~RBM_OPT_RSVD;
            codeGen->instGen_MemoryBarrier(); }},
        {"neg-cbz", [](CodeGen* codeGen, emitter* emit) {
            emit->emitIns_J_R(INS_cbz, EA_4BYTE, codeGen->genCreateTempLabel(), REG_R0); }},
        {"neg-cbnz", [](CodeGen* codeGen, emitter* emit) {
            emit->emitIns_J_R(INS_cbnz, EA_4BYTE, codeGen->genCreateTempLabel(), REG_R0); }},
        {"neg-tbb", [](CodeGen*, emitter* emit) { emit->emitIns_R_R(INS_tbb, EA_4BYTE, REG_R0, REG_R1); }},
        {"neg-tbh", [](CodeGen*, emitter* emit) { emit->emitIns_R_R(INS_tbh, EA_4BYTE, REG_R0, REG_R1); }},
        {"neg-nopw", [](CodeGen*, emitter* emit) { emit->emitIns(INS_nopw); }},
        {"neg-pld", [](CodeGen*, emitter* emit) { emit->emitIns_R_I(INS_pld, EA_4BYTE, REG_R0, 0); }},
        {"neg-adr", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_I(INS_adr, EA_4BYTE, REG_R0, REG_PC, 8); }},
        {"neg-orn", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_R(INS_orn, EA_4BYTE, REG_R0, REG_R1, REG_R2); }},
        {"neg-orn-imm", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_I(INS_orr, EA_4BYTE, REG_R0, REG_R1, -256, INS_FLAGS_NOT_SET); }},
        {"neg-addw", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_I(INS_add, EA_4BYTE, REG_SP, REG_SP, 0xFFF, INS_FLAGS_NOT_SET); }},
        {"neg-subw", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_I(INS_sub, EA_4BYTE, REG_R0, REG_R1, 0xFFF, INS_FLAGS_SET); }},
        {"neg-cmp-imm", [](CodeGen*, emitter* emit) { emit->emitIns_R_I(INS_cmp, EA_4BYTE, REG_R0, 0x1234); }},
        {"neg-tst-imm", [](CodeGen*, emitter* emit) { emit->emitIns_R_I(INS_tst, EA_4BYTE, REG_R0, 0x1234); }},
        {"neg-mvn-imm", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_I(INS_mvn, EA_4BYTE, REG_R0, 0x1234, INS_FLAGS_NOT_SET); }},
        {"neg-eor-imm", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_I(INS_eor, EA_4BYTE, REG_R0, REG_R1, 0x1234, INS_FLAGS_NOT_SET); }},
        {"neg-ldrex-offset", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_I(INS_ldrex, EA_4BYTE, REG_R0, REG_R1, 4); }},
        {"neg-ldrexd-odd", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_R(INS_ldrexd, EA_8BYTE, REG_R1, REG_R2, REG_R3); }},
        {"neg-ldrd", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_R_I(INS_ldrd, EA_8BYTE, REG_R1, REG_R2, REG_R3, 0); }},
        {"neg-strd", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_R_I(INS_strd, EA_8BYTE, REG_R1, REG_R2, REG_R3, 0); }},
        {"neg-strex", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_I(INS_strex, EA_4BYTE, REG_R0, REG_R1, 0); }},
        {"neg-strexb", [](CodeGen*, emitter* emit) { emit->emitIns_R_R(INS_strexb, EA_4BYTE, REG_R0, REG_R1); }},
        {"neg-strexh", [](CodeGen*, emitter* emit) { emit->emitIns_R_R(INS_strexh, EA_4BYTE, REG_R0, REG_R1); }},
        {"neg-strexd", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_R(INS_strexd, EA_8BYTE, REG_R0, REG_R1, REG_R2); }},
        {"neg-ldrh-scaled", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_R_I(INS_ldrh, EA_4BYTE, REG_R0, REG_R1, REG_R2, 1, INS_FLAGS_NOT_SET, INS_OPTS_LSL); }},
        {"neg-pc-operand", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R(INS_add, EA_4BYTE, REG_R0, REG_PC, INS_FLAGS_NOT_SET); }},
        {"neg-pc-dest", [](CodeGen*, emitter* emit) {
            emit->emitIns_Mov(INS_mov, EA_4BYTE, REG_PC, REG_LR, /* canSkip */ false); }},
        {"neg-pc-index", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_R(INS_ldr, EA_4BYTE, REG_R0, REG_R1, REG_PC); }},
        {"neg-pc-base", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_I(INS_ldrh, EA_4BYTE, REG_R0, REG_PC, 4); }},
        {"neg-pc-literal", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_I(INS_ldr, EA_4BYTE, REG_R0, REG_PC, 8); }},
        {"neg-pc-vldr", [](CodeGen*, emitter* emit) { emit->emitIns_R_R_I(INS_vldr, EA_8BYTE, REG_F0, REG_PC, 8); }},
        {"neg-writeback-base", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_R_I(INS_ldr, EA_4BYTE, REG_R1, REG_R1, 4, INS_FLAGS_NOT_SET, INS_OPTS_LDST_POST_INC); }},
        {"neg-stm-base", [](CodeGen*, emitter* emit) { emit->emitIns_R_I(INS_stm, EA_4BYTE, REG_R1, 0x0006); }},
        {"neg-push-sp", [](CodeGen*, emitter* emit) { emit->emitIns_R(INS_push, EA_PTRSIZE, REG_SP); }},
        {"neg-pop-sp", [](CodeGen*, emitter* emit) { emit->emitIns_R(INS_pop, EA_PTRSIZE, REG_SP); }},
        {"neg-static-field-address", [](CodeGen*, emitter* emit) {
            emit->emitIns_R_C(INS_ldr, EA_4BYTE, REG_R0, nullptr, 0); }},
    };
    // clang-format on

    for (const Negative& negative : negatives)
    {
        if (a32SectionSelected(sections, negative.name))
        {
            jitprintf("A32NEG %s\n", negative.name);
            negative.emit(this, GetEmitter());
        }
    }
}

#endif // defined(TARGET_ARMV6) && defined(DEBUG)
