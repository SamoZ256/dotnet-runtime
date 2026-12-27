// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

/*XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
XX                                                                           XX
XX                             emitarma32.cpp                                XX
XX                                                                           XX
XX  The A32 encoder of the ARMv6 JIT. The emitter selects instructions and   XX
XX  formats as for Thumb-2 (see emitarm.cpp); the formats then only describe XX
XX  the operands, and this file encodes every instruction as one A32 word.   XX
XX                                                                           XX
XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
*/

#include "jitpch.h"
#ifdef _MSC_VER
#pragma hdrstop
#endif

#if defined(TARGET_ARMV6)

#include "instr.h"
#include "emit.h"
#include "codegen.h"

// The A32 encoding classes of instrsarma32.h.
enum A32Class : uint8_t
{
    A32_NA,    // ARMv6 has no A32 encoding of the instruction
    A32_DP,    // data processing: AND, EOR, SUB, RSB, ADD, ADC, SBC, TST, TEQ, CMP, CMN, ORR, MOV, BIC, MVN
    A32_SHIFT, // LSL, LSR, ASR and ROR, which A32 encodes as MOV with a shifted register
    A32_AM2,   // word and unsigned byte loads and stores
    A32_AM3,   // halfword, signed byte and doubleword loads and stores
    A32_LDM,   // load and store multiple, including PUSH and POP
    A32_BR,    // B, BL and B<cond>
    A32_BX,    // BX and BLX with a register
    A32_EXT,   // SXTB, SXTH, UXTB and UXTH
    A32_MUL,   // MUL and MLA
    A32_MULL,  // SMULL, UMULL, SMLAL and UMLAL
    A32_SAT,   // SSAT and USAT
    A32_CLZ,   // CLZ
    A32_EXCL,  // exclusive loads and stores
    A32_CP15,  // the data memory barrier, an MCR to CP15 that takes a register
    A32_FIXED, // instructions without operands: NOP and BKPT
    A32_VFP,   // VFPv2
};

struct A32InsInfo
{
    instruction ins;
    A32Class    cls;
    uint32_t    code;
};

// clang-format off
static constexpr A32InsInfo a32InsInfo[] =
{
#define A32INST(id, cls, code) {INS_##id, A32_##cls, code},
#include "instrsarma32.h"
};
// clang-format on

static constexpr bool a32InsInfoMatchesInstructions()
{
    for (unsigned i = 0; i < ArrLen(a32InsInfo); i++)
    {
        if (a32InsInfo[i].ins != (instruction)i)
        {
            return false;
        }
    }
    return true;
}

static_assert(ArrLen(a32InsInfo) == INS_lea, "instrsarma32.h must have a row for every instruction of instrsarm.h");
static_assert(a32InsInfoMatchesInstructions(), "instrsarma32.h must list the instructions in the order of instrsarm.h");

static const A32InsInfo& a32GetInsInfo(instruction ins)
{
    assert(ins < ArrLen(a32InsInfo));
    return a32InsInfo[ins];
}

/*****************************************************************************
 *
 *  Field encoders. A32 keeps the general registers in four fixed positions.
 */

static emitter::code_t insEncodeRegA32_N(regNumber reg) // bits 19:16
{
    assert(emitter::isGeneralRegister(reg));
    return (emitter::code_t)reg << 16;
}

static emitter::code_t insEncodeRegA32_D(regNumber reg) // bits 15:12
{
    assert(emitter::isGeneralRegister(reg));
    return (emitter::code_t)reg << 12;
}

static emitter::code_t insEncodeRegA32_S(regNumber reg) // bits 11:8
{
    assert(emitter::isGeneralRegister(reg));
    return (emitter::code_t)reg << 8;
}

static emitter::code_t insEncodeRegA32_M(regNumber reg) // bits 3:0
{
    assert(emitter::isGeneralRegister(reg));
    return (emitter::code_t)reg;
}

//------------------------------------------------------------------------
// insEncodeShiftA32: Encode a shift by an immediate of a register operand (bits 11:5).
//
static emitter::code_t insEncodeShiftA32(insOpts opt, int amount)
{
    switch (opt)
    {
        case INS_OPTS_NONE:
            assert(amount == 0);
            return 0;
        case INS_OPTS_LSL:
            assert((amount >= 0) && (amount <= 31));
            return (emitter::code_t)amount << 7;
        case INS_OPTS_LSR:
            assert((amount >= 1) && (amount <= 32));
            return ((emitter::code_t)(amount & 31) << 7) | (1 << 5);
        case INS_OPTS_ASR:
            assert((amount >= 1) && (amount <= 32));
            return ((emitter::code_t)(amount & 31) << 7) | (2 << 5);
        case INS_OPTS_ROR:
            assert((amount >= 1) && (amount <= 31));
            return ((emitter::code_t)amount << 7) | (3 << 5);
        case INS_OPTS_RRX:
            // RRX is encoded as ROR #0.
            return 3 << 5;
        default:
            unreached();
    }
}

//------------------------------------------------------------------------
// a32VfpRegIndex: Return the number of a VFP register as a single (s0-s31) or double (d0-d15) register.
//
static unsigned a32VfpRegIndex(regNumber reg, emitAttr size)
{
    assert(emitter::isFloatReg(reg));
    unsigned index = reg - REG_F0;
    if (size == EA_8BYTE)
    {
        assert((index % 2) == 0);
        index /= 2;
    }
    else
    {
        assert(size == EA_4BYTE);
    }
    return index;
}

// A single register Sx is encoded as x[4:1] in the register field and x[0] in the extra bit;
// a double register Dx as x[3:0] and x[4], which is always 0 with VFPv2.

static emitter::code_t insEncodeVfpRegA32_D(regNumber reg, emitAttr size) // Vd at 15:12, D at 22
{
    unsigned index = a32VfpRegIndex(reg, size);
    unsigned field = (size == EA_8BYTE) ? index : (index >> 1);
    unsigned extra = (size == EA_8BYTE) ? 0 : (index & 1);
    assert(field <= 0xF);
    return (field << 12) | (extra << 22);
}

static emitter::code_t insEncodeVfpRegA32_N(regNumber reg, emitAttr size) // Vn at 19:16, N at 7
{
    unsigned index = a32VfpRegIndex(reg, size);
    unsigned field = (size == EA_8BYTE) ? index : (index >> 1);
    unsigned extra = (size == EA_8BYTE) ? 0 : (index & 1);
    assert(field <= 0xF);
    return (field << 16) | (extra << 7);
}

static emitter::code_t insEncodeVfpRegA32_M(regNumber reg, emitAttr size) // Vm at 3:0, M at 5
{
    unsigned index = a32VfpRegIndex(reg, size);
    unsigned field = (size == EA_8BYTE) ? index : (index >> 1);
    unsigned extra = (size == EA_8BYTE) ? 0 : (index & 1);
    assert(field <= 0xF);
    return field | (extra << 5);
}

/*****************************************************************************
 *
 *  Immediates. A32 data processing instructions take an 8-bit value rotated
 *  right by an even amount (a "modified immediate constant").
 */

//------------------------------------------------------------------------
// encodeA32ModImm: Encode a value as an A32 modified immediate constant.
//
// Arguments:
//    value     - the value
//    pEncoding - [out] the 12-bit rotate:imm8 encoding
//
// Return Value:
//    true if the value can be encoded.
//
// Notes:
//    Assemblers pick the smallest rotation when there are several, so this does too.
//
static bool encodeA32ModImm(unsigned value, unsigned* pEncoding)
{
    for (unsigned rotation = 0; rotation < 16; rotation++)
    {
        // The value is imm8 rotated right by 2 * rotation, so rotating it left gives back imm8.
        unsigned imm8 = BitOperations::RotateLeft(value, 2 * rotation);
        if (imm8 <= 0xFF)
        {
            *pEncoding = (rotation << 8) | imm8;
            return true;
        }
    }
    return false;
}

/*static*/ bool emitter::isModImmConst(int val32)
{
    unsigned encoding;
    return encodeA32ModImm((unsigned)val32, &encoding);
}

/*static*/ int emitter::encodeModImmConst(int val32)
{
    unsigned encoding;
    bool     encoded = encodeA32ModImm((unsigned)val32, &encoding);
    assert(encoded);
    return encoded ? (int)encoding : BAD_CODE;
}

//------------------------------------------------------------------------
// emitA32SplitImm: Split a value into modified immediate constants that add up to it.
//
// Arguments:
//    imm    - the value
//    chunks - [out] the parts, each of which is a modified immediate constant
//
// Return Value:
//    The number of parts, at most 4. The parts have no bits in common, so they can be
//    combined by ORR as well as by ADD.
//
/*static*/ unsigned emitter::emitA32SplitImm(unsigned imm, unsigned chunks[4])
{
    unsigned bestCount = UINT_MAX;

    // An 8-bit part can start at any even bit, so try every even starting bit and keep the shortest split.
    for (unsigned start = 0; start < 32; start += 2)
    {
        unsigned parts[4];
        unsigned count     = 0;
        unsigned remaining = imm;

        for (unsigned pos = start; (remaining != 0) && (pos < start + 32);)
        {
            if ((remaining & BitOperations::RotateLeft(3u, pos)) != 0)
            {
                unsigned mask = BitOperations::RotateLeft(0xFFu, pos);
                assert(count < ArrLen(parts));
                parts[count++] = remaining & mask;
                remaining &= ~mask;
                pos += 8;
            }
            else
            {
                pos += 2;
            }
        }

        assert(remaining == 0);
        if (count < bestCount)
        {
            bestCount = count;
            for (unsigned i = 0; i < count; i++)
            {
                chunks[i] = parts[i];
            }
        }
    }

    return bestCount;
}

/*static*/ bool emitter::emitIns_valid_imm_for_alu(int imm)
{
    return isModImmConst(imm);
}

/*static*/ bool emitter::emitIns_valid_imm_for_mov(int imm)
{
    return isModImmConst(imm) || isModImmConst(~imm);
}

/*static*/ bool emitter::emitIns_valid_imm_for_small_mov(regNumber reg, int imm, insFlags flags)
{
    return isLowRegister(reg) && insSetsFlags(flags) && ((imm & 0x00ff) == imm);
}

/*static*/ bool emitter::emitIns_valid_imm_for_add(int imm, insFlags flags)
{
    return isModImmConst(imm) || isModImmConst((int)(0 - (unsigned)imm));
}

/*static*/ bool emitter::emitIns_valid_imm_for_cmp(int imm, insFlags flags)
{
    return isModImmConst(imm) || isModImmConst((int)(0 - (unsigned)imm));
}

/*static*/ bool emitter::emitIns_valid_imm_for_add_sp(int imm)
{
    return isModImmConst(imm);
}

//------------------------------------------------------------------------
// emitIns_valid_imm_for_ldst_offset: Check a load/store offset for an access of the given size.
//
// Notes:
//    Word and unsigned byte accesses take offsets of up to +-4095, but halfword and signed byte ones
//    only up to +-255. The size alone does not tell a signed byte load from an unsigned one, so all
//    byte accesses get the smaller range. The ARMv6 JIT never uses LDRD/STRD, so an 8-byte access is
//    a VLDR/VSTR, which takes multiples of 4 up to +-1020.
//
/*static*/ bool emitter::emitIns_valid_imm_for_ldst_offset(int imm, emitAttr size)
{
    switch (EA_SIZE(size))
    {
        case EA_4BYTE:
            return unsigned_abs(imm) <= 0x0fffu;
        case EA_8BYTE:
            return (unsigned_abs(imm) & 0x03fcu) == unsigned_abs(imm);
        default:
            return unsigned_abs(imm) <= 0x00ffu;
    }
}

/*static*/ bool emitter::emitIns_valid_imm_for_vldst_offset(int imm)
{
    return (imm & 0x3fc) == imm;
}

//------------------------------------------------------------------------
// emitInsIsA32ExtraLoadStore: Return true for the loads and stores that use the A32 "extra"
// addressing mode, which has a +-255 offset and no scaled index register.
//
/*static*/ bool emitter::emitInsIsA32ExtraLoadStore(instruction ins)
{
    return a32GetInsInfo(ins).cls == A32_AM3;
}

//------------------------------------------------------------------------
// isValidA32LdStOffset: Check that 'imm' can be the immediate offset of the load or store 'ins'.
//
/*static*/ bool emitter::isValidA32LdStOffset(instruction ins, int imm)
{
    switch (a32GetInsInfo(ins).cls)
    {
        case A32_AM2:
            return unsigned_abs(imm) <= 0x0fff;
        case A32_AM3:
            return unsigned_abs(imm) <= 0x00ff;
        case A32_VFP:
            assert((ins == INS_vldr) || (ins == INS_vstr));
            return (unsigned_abs(imm) & 0x03fc) == unsigned_abs(imm);
        case A32_EXCL:
            return imm == 0;
        default:
            return false;
    }
}

/*****************************************************************************
 *
 *  Instruction selection checks.
 */

//------------------------------------------------------------------------
// emitA32CheckSelection: Fail the compilation if an instruction that is being added has no A32
// encoding, before any code is laid out.
//
void emitter::emitA32CheckSelection(instrDesc* id)
{
    instruction ins = id->idIns();

    // ADR of a label is a sequence of ADD or SUB instructions (see emitOutputA32LabelAddress).
    if ((ins == INS_adr) && (id->idInsFmt() == IF_T2_N1))
    {
        return;
    }

    if (a32GetInsInfo(ins).cls == A32_NA)
    {
        JITDUMP("'%s' has no A32 encoding\n", codeGen->genInsName(ins));
        NYI_ARMV6("Thumb-only instruction");
    }

    switch (id->idInsFmt())
    {
        case IF_T1_J3:
        case IF_T2_K4:
            NYI_ARMV6("PC-relative load");
            break;

        case IF_T2_VLDST:
            if (id->idReg2() == REG_PC)
            {
                NYI_ARMV6("PC-relative load");
            }
            break;

        case IF_T2_B:
            // The Thumb-2 DMB takes a barrier option; the A32 barrier takes a register instead (see emitIns_R).
            NYI_ARMV6("dmb with a barrier option");
            break;

        default:
            break;
    }
}

/*****************************************************************************
 *
 *  Instruction output.
 */

//------------------------------------------------------------------------
// emitOutputA32Instr: Write an A32 instruction, which is a little-endian word.
//
unsigned emitter::emitOutputA32Instr(BYTE* dst, code_t code)
{
    assert((emitCurCodeOffs(dst) % 4) == 0);

    BYTE* dstRW = dst + writeableOffset;
    dstRW[0]    = (BYTE)code;
    dstRW[1]    = (BYTE)(code >> 8);
    dstRW[2]    = (BYTE)(code >> 16);
    dstRW[3]    = (BYTE)(code >> 24);

    return 4;
}

//------------------------------------------------------------------------
// emitA32EncodeDataProcessing: Encode the operands of a data processing instruction.
//
// Arguments:
//    id   - the instruction
//    code - the base encoding of the instruction
//
// Return Value:
//    The encoded instruction.
//
emitter::code_t emitter::emitA32EncodeDataProcessing(instrDesc* id, code_t code)
{
    instruction ins = id->idIns();
    insFormat   fmt = id->idInsFmt();

    // Comparisons have no destination and always set the flags (the S bit is part of their base
    // encoding); moves have no first operand.
    bool isCompare = (ins == INS_cmp) || (ins == INS_cmn) || (ins == INS_tst) || (ins == INS_teq);
    bool isMove    = (ins == INS_mov) || (ins == INS_mvn);

    regNumber rd     = REG_NA;
    regNumber rn     = REG_NA;
    regNumber rm     = REG_NA;
    bool      hasImm = false;
    int       imm    = 0;
    insOpts   opt    = INS_OPTS_NONE;
    int       shift  = 0;

    switch (fmt)
    {
        // "op Rdn, Rm", "mov Rd, Rm" and "cmp Rn, Rm"
        case IF_T1_D0:
        case IF_T1_E:
        case IF_T2_C3:
            rd = id->idReg1();
            rn = id->idReg1();
            rm = id->idReg2();
            break;

        // "mvn Rd, Rm{, shift}" and "cmp Rn, Rm{, shift}"
        case IF_T2_C1:
        case IF_T2_C8:
            rd    = id->idReg1();
            rn    = id->idReg1();
            rm    = id->idReg2();
            opt   = id->idInsOpt();
            shift = (int)emitGetInsSC(id);
            break;

        // "op Rdn, #imm", "mov Rd, #imm" and "cmp Rn, #imm"
        case IF_T1_J0:
        case IF_T2_L1:
        case IF_T2_L2:
            rd     = id->idReg1();
            rn     = id->idReg1();
            hasImm = true;
            imm    = (int)emitGetInsSC(id);
            break;

        // "add sp, sp, #imm"
        case IF_T1_F:
            rd     = REG_SP;
            rn     = REG_SP;
            hasImm = true;
            imm    = (int)emitGetInsSC(id);
            break;

        // "op Rd, Rn, #imm"
        case IF_T1_G:
        case IF_T2_L0:
            rd     = id->idReg1();
            rn     = id->idReg2();
            hasImm = true;
            imm    = (int)emitGetInsSC(id);
            break;

        // "add Rd, sp, #imm"
        case IF_T1_J2:
            rd     = id->idReg1();
            rn     = REG_SP;
            hasImm = true;
            imm    = (int)emitGetInsSC(id);
            break;

        // "op Rd, Rn, Rm{, shift}"
        case IF_T1_H:
        case IF_T2_C0:
            rd = id->idReg1();
            rn = id->idReg2();
            rm = id->idReg3();
            if (fmt == IF_T2_C0)
            {
                opt   = id->idInsOpt();
                shift = (int)emitGetInsSC(id);
            }
            break;

        default:
            NO_WAY("Unexpected format for an A32 data processing instruction");
    }

    if ((ins == INS_rsb) && (fmt == IF_T1_E))
    {
        // This is "rsbs Rd, Rm, #0".
        rn     = rm;
        rm     = REG_NA;
        hasImm = true;
        imm    = 0;
    }

    // A32 reads the PC as the instruction address + 8, not + 4 as Thumb does.
    if ((rd == REG_PC) || (rn == REG_PC) || (rm == REG_PC))
    {
        NO_WAY("PC operand in an A32 data processing instruction");
    }

    if (isCompare)
    {
        code |= insEncodeRegA32_N(rn);
    }
    else if (isMove)
    {
        code |= insEncodeRegA32_D(rd) | insEncodeSetFlags(id->idInsFlags());
    }
    else
    {
        code |= insEncodeRegA32_D(rd) | insEncodeRegA32_N(rn) | insEncodeSetFlags(id->idInsFlags());
    }

    if (hasImm)
    {
        unsigned encoding;
        if (!encodeA32ModImm((unsigned)imm, &encoding))
        {
            NO_WAY("A32 immediate cannot be encoded");
        }
        code |= (1 << 25) | encoding;
    }
    else
    {
        code |= insEncodeRegA32_M(rm) | insEncodeShiftA32(opt, shift);
    }

    return code;
}

//------------------------------------------------------------------------
// emitA32EncodeShift: Encode the operands of a shift, which A32 encodes as a MOV with a shifted register:
// "lsl Rd, Rm, #n" is "mov Rd, Rm, lsl #n" and "lsl Rd, Rn, Rs" is "mov Rd, Rn, lsl Rs".
//
emitter::code_t emitter::emitA32EncodeShift(instrDesc* id, code_t code)
{
    regNumber rd = id->idReg1();
    regNumber rm;

    code |= insEncodeRegA32_D(rd) | insEncodeSetFlags(id->idInsFlags());

    switch (id->idInsFmt())
    {
        case IF_T1_C:
        case IF_T2_C2:
        {
            int amount = (int)emitGetInsSC(id);
            assert((amount >= 1) && (amount <= 31));
            rm = id->idReg2();
            code |= insEncodeRegA32_M(rm) | ((code_t)amount << 7);
            break;
        }

        case IF_T1_E:
            rm = rd;
            code |= insEncodeRegA32_M(rm) | insEncodeRegA32_S(id->idReg2()) | (1 << 4);
            break;

        case IF_T2_C4:
            rm = id->idReg2();
            code |= insEncodeRegA32_M(rm) | insEncodeRegA32_S(id->idReg3()) | (1 << 4);
            break;

        default:
            NO_WAY("Unexpected format for an A32 shift");
    }

    if ((rd == REG_PC) || (rm == REG_PC))
    {
        NO_WAY("PC operand in an A32 shift");
    }

    return code;
}

//------------------------------------------------------------------------
// emitA32EncodeLoadStore: Encode the operands of a single register load or store.
//
emitter::code_t emitter::emitA32EncodeLoadStore(instrDesc* id, code_t code)
{
    insFormat fmt   = id->idInsFmt();
    bool      isAM3 = emitInsIsA32ExtraLoadStore(id->idIns());
    regNumber rt    = id->idReg1();
    regNumber rn    = (fmt == IF_T1_J2) ? REG_SP : id->idReg2();
    insOpts   opt   = INS_OPTS_NONE;

    switch (fmt)
    {
        // "ldr Rt, [Rn, #imm]", with writeback for IF_T2_H0
        case IF_T1_C:
        case IF_T1_J2:
        case IF_T2_K1:
        case IF_T2_H0:
        {
            int      imm    = (int)emitGetInsSC(id);
            unsigned offset = unsigned_abs(imm);

            if (offset > (isAM3 ? 0x00ffu : 0x0fffu))
            {
                NO_WAY("A32 load/store offset out of range");
            }

            if (fmt == IF_T2_H0)
            {
                opt = id->idInsOpt();
            }

            if (imm >= 0)
            {
                code |= (1 << 23); // U
            }

            if (isAM3)
            {
                code |= (1 << 22) | ((offset & 0xF0) << 4) | (offset & 0x0F);
            }
            else
            {
                code |= offset;
            }
            break;
        }

        // "ldr Rt, [Rn, Rm{, lsl #imm}]"
        case IF_T1_H:
        case IF_T2_E0:
        {
            regNumber rm;
            int       shift = 0;

            if (id->idIsLclVar())
            {
                // The offset of the local was loaded into the reserved register.
                assert(fmt == IF_T2_E0);
                rm = codeGen->rsGetRsvdReg();
            }
            else
            {
                rm = id->idReg3();
                if (fmt == IF_T2_E0)
                {
                    shift = (int)emitGetInsSC(id);
                }
            }

            assert((shift >= 0) && (shift <= 3));
            if (isAM3 && (shift != 0))
            {
                NO_WAY("A32 halfword and signed byte accesses cannot scale the index");
            }

            if (rm == REG_PC)
            {
                NO_WAY("PC index register in an A32 load/store");
            }

            code |= (1 << 23) | insEncodeRegA32_M(rm);
            if (!isAM3)
            {
                code |= (1 << 25) | ((code_t)shift << 7);
            }
            break;
        }

        default:
            NO_WAY("Unexpected format for an A32 load/store");
    }

    if (rn == REG_PC)
    {
        NO_WAY("PC-relative A32 load/store");
    }

    // P is set for offset and pre-indexed addressing and W for pre-indexed addressing. Post-indexed
    // addressing has neither: P == 0 with W == 1 would make it an unprivileged access.
    if (opt != INS_OPTS_LDST_POST_INC)
    {
        code |= (1 << 24);
    }
    if (opt == INS_OPTS_LDST_PRE_DEC)
    {
        code |= (1 << 21);
    }
    if (!insOptsNone(opt) && (rt == rn))
    {
        NO_WAY("A32 load/store with writeback of the transferred register");
    }

    return code | insEncodeRegA32_N(rn) | insEncodeRegA32_D(rt);
}

//------------------------------------------------------------------------
// emitA32EncodeLoadStoreMultiple: Encode PUSH, POP, LDM and STM.
//
emitter::code_t emitter::emitA32EncodeLoadStoreMultiple(instrDesc* id, code_t code)
{
    instruction ins = id->idIns();
    unsigned    regList;

    switch (id->idInsFmt())
    {
        // "stm Rn!, {reglist8}"
        case IF_T1_J1:
            regList = (unsigned)emitGetInsSC(id);
            break;

        // The emitter keeps PC and LR in the two low bits of these register lists.
        case IF_T1_L1:
        case IF_T2_I0:
        case IF_T2_I1:
        {
            unsigned imm = (unsigned)emitGetInsSC(id);
            regList      = imm >> 2;
            if ((imm & 2) != 0)
            {
                regList |= 1u << REG_PC;
            }
            if ((imm & 1) != 0)
            {
                regList |= 1u << REG_LR;
            }
            break;
        }

        // "push Rt" and "pop Rt"
        case IF_T2_E2:
            regList = 1u << id->idReg1();
            break;

        default:
            NO_WAY("Unexpected format for an A32 load/store multiple");
    }

    assert((regList != 0) && ((regList & 0xFFFF) == regList));

    if ((ins == INS_push) || (ins == INS_pop))
    {
        // Pushing or popping SP transfers the base register that is written back, which is UNPREDICTABLE.
        if ((regList & (1u << REG_SP)) != 0)
        {
            NO_WAY("A32 push/pop with SP in the register list");
        }

        if (BitOperations::PopCount(regList) == 1)
        {
            // Assemblers write PUSH and POP of a single register as "str Rt, [sp, #-4]!" and
            // "ldr Rt, [sp], #4", and so does the JIT.
            regNumber reg = (regNumber)BitOperations::BitScanForward(regList);
            return ((ins == INS_push) ? 0xE52D0004 : 0xE49D0004) | insEncodeRegA32_D(reg);
        }

        return code | regList;
    }

    // The emitter uses LDM and STM to step through memory, so the base register is written back.
    // Thumb encodes that implicitly in the 16-bit STM; A32 needs the W bit.
    regNumber rn = id->idReg1();
    if ((regList & (1u << rn)) != 0)
    {
        NO_WAY("A32 load/store multiple with writeback of a listed base register");
    }

    return code | (1 << 21) | insEncodeRegA32_N(rn) | regList;
}

//------------------------------------------------------------------------
// emitA32EncodeVfp: Encode the operands of a VFP instruction. These encodings are the
// Thumb-2 ones; only the order in which the halfwords are written differs.
//
emitter::code_t emitter::emitA32EncodeVfp(instrDesc* id, code_t code)
{
    instruction ins  = id->idIns();
    emitAttr    size = id->idOpSize();

    switch (id->idInsFmt())
    {
        // d = n op m
        case IF_T2_VFP3:
            code |= insEncodeVfpRegA32_N(id->idReg2(), size);
            code |= insEncodeVfpRegA32_M(id->idReg3(), size);
            code |= insEncodeVfpRegA32_D(id->idReg1(), size);
            if (size == EA_8BYTE)
            {
                code |= (1 << 8);
            }
            break;

        case IF_T2_VFP2:
        {
            emitAttr srcSize;
            emitAttr dstSize;

            switch (ins)
            {
                case INS_vcvt_i2d:
                case INS_vcvt_u2d:
                case INS_vcvt_f2d:
                    srcSize = EA_4BYTE;
                    dstSize = EA_8BYTE;
                    break;

                case INS_vcvt_d2i:
                case INS_vcvt_d2u:
                case INS_vcvt_d2f:
                    srcSize = EA_8BYTE;
                    dstSize = EA_4BYTE;
                    break;

                case INS_vmov:
                case INS_vabs:
                case INS_vsqrt:
                case INS_vcmp:
                case INS_vneg:
                    if (size == EA_8BYTE)
                    {
                        code |= (1 << 8);
                    }
                    FALLTHROUGH;

                default:
                    srcSize = size;
                    dstSize = size;
                    break;
            }

            code |= insEncodeVfpRegA32_D(id->idReg1(), dstSize);
            code |= insEncodeVfpRegA32_M(id->idReg2(), srcSize);
            break;
        }

        // "vldr Dd, [Rn, #imm]", and VLDM/VSTM/VPUSH/VPOP with a register count
        case IF_T2_VLDST:
        {
            int imm = (int)emitGetInsSC(id);
            if (imm < 0)
            {
                imm = -imm;
            }
            else
            {
                code |= (1 << 23); // U
            }

            if ((imm & 0x3FC) != imm)
            {
                NO_WAY("A32 VFP load/store offset out of range");
            }

            code |= insEncodeRegA32_N(id->idReg2()) | insEncodeVfpRegA32_D(id->idReg1(), size) | (imm >> 2);
            if (size == EA_8BYTE)
            {
                code |= (1 << 8);
            }
            break;
        }

        case IF_T2_VMOVD:
            if (ins == INS_vmov_i2d)
            {
                code |= insEncodeVfpRegA32_M(id->idReg1(), EA_8BYTE);
                code |= insEncodeRegA32_D(id->idReg2()) | insEncodeRegA32_N(id->idReg3());
            }
            else
            {
                assert(ins == INS_vmov_d2i);
                code |= insEncodeRegA32_D(id->idReg1()) | insEncodeRegA32_N(id->idReg2());
                code |= insEncodeVfpRegA32_M(id->idReg3(), EA_8BYTE);
            }
            break;

        case IF_T2_VMOVS:
            if (ins == INS_vmov_f2i)
            {
                code |= insEncodeVfpRegA32_N(id->idReg2(), EA_4BYTE) | insEncodeRegA32_D(id->idReg1());
            }
            else
            {
                assert(ins == INS_vmov_i2f);
                code |= insEncodeVfpRegA32_N(id->idReg1(), EA_4BYTE) | insEncodeRegA32_D(id->idReg2());
            }
            break;

        // "vmrs Rt, fpscr"; Rt == PC means "vmrs APSR_nzcv, fpscr"
        case IF_T2_E2:
            assert(ins == INS_vmrs);
            code |= insEncodeRegA32_D(id->idReg1());
            break;

        default:
            NO_WAY("Unexpected format for an A32 VFP instruction");
    }

    return code;
}

//------------------------------------------------------------------------
// a32CheckNotPC: Fail the compile if PC is an operand of an instruction for which A32 makes that
// UNPREDICTABLE: the multiplies, extends, saturations, CLZ and the exclusive loads.
//
static void a32CheckNotPC(regNumber reg1, regNumber reg2, regNumber reg3 = REG_NA, regNumber reg4 = REG_NA)
{
    if ((reg1 == REG_PC) || (reg2 == REG_PC) || (reg3 == REG_PC) || (reg4 == REG_PC))
    {
        NO_WAY("PC operand in an A32 instruction that does not allow it");
    }
}

//------------------------------------------------------------------------
// emitOutputInstrA32: Write the A32 encoding of an instruction.
//
// Arguments:
//    ig   - the instruction group that contains the instruction
//    id   - the instruction
//    pDst - [in, out] where to write the instruction; updated to point past it
//
// Return Value:
//    The size of the instruction descriptor.
//
size_t emitter::emitOutputInstrA32(insGroup* ig, instrDesc* id, BYTE** pDst)
{
    BYTE*             dst  = *pDst;
    instruction       ins  = id->idIns();
    insFormat         fmt  = id->idInsFmt();
    const A32InsInfo& info = a32GetInsInfo(ins);
    code_t            code = info.code;
    size_t            sz   = emitSizeOfInsDsc(id);

    if ((fmt == IF_T2_N2) || (fmt == IF_T2_N3))
    {
        *pDst = emitOutputA32Literal(dst, id);
        return sz;
    }

    if (fmt == IF_T2_N1)
    {
        // The register stops holding its previous value with the first instruction.
        *pDst = emitOutputLJ(ig, dst, id);
        emitGCregDeadUpd(id->idReg1(), dst + 4);
        return sz;
    }

    switch (info.cls)
    {
        case A32_DP:
            code = emitA32EncodeDataProcessing(id, code);
            break;

        case A32_SHIFT:
            code = emitA32EncodeShift(id, code);
            break;

        case A32_AM2:
        case A32_AM3:
            code = emitA32EncodeLoadStore(id, code);
            break;

        case A32_LDM:
            code = emitA32EncodeLoadStoreMultiple(id, code);
            break;

        case A32_BR:
            if (fmt == IF_T2_J3)
            {
                dst += emitOutputA32DirectCall(dst, id, code);
                sz    = emitOutputCallGCUpdate(id, *pDst, dst);
                *pDst = dst;
                return sz;
            }
            assert(id->idGCref() == GCT_NONE);
            if (((fmt != IF_T2_J1) && (fmt != IF_T2_J2)) || !id->idIsBound())
            {
                NO_WAY("A32 branch that is not to a bound label");
            }
            *pDst = emitOutputLJ(ig, dst, id);
            return sz;

        case A32_BX:
            if (fmt == IF_T1_D2)
            {
                // "blx Rm" is a call, and "bx Rm" a tail call.
                code |= insEncodeRegA32_M(id->idReg3());
                dst += emitOutputA32Instr(dst, code);
                sz    = emitOutputCallGCUpdate(id, *pDst, dst);
                *pDst = dst;
                return sz;
            }
            assert(fmt == IF_T1_D1);
            code |= insEncodeRegA32_M(id->idReg1());
            break;

        case A32_EXT:
        {
            // "sxtb Rd, Rm{, ror #imm}"
            int rotation = (fmt == IF_T2_C6) ? (int)emitGetInsSC(id) : 0;
            assert((fmt == IF_T1_E) || (fmt == IF_T2_C6));
            assert((rotation & 0x18) == rotation);
            a32CheckNotPC(id->idReg1(), id->idReg2());
            code |= insEncodeRegA32_D(id->idReg1()) | insEncodeRegA32_M(id->idReg2()) | ((code_t)(rotation >> 3) << 10);
            break;
        }

        case A32_MUL:
            if (ins == INS_mul)
            {
                // A32 MUL computes Rd = Rm * Rs; "muls Rdm, Rn" is the Thumb-1 form of the same.
                assert((fmt == IF_T1_E) || (fmt == IF_T2_C5));
                regNumber rs = (fmt == IF_T1_E) ? id->idReg1() : id->idReg3();
                a32CheckNotPC(id->idReg1(), id->idReg2(), rs);
                code |= insEncodeRegA32_N(id->idReg1()) | insEncodeRegA32_M(id->idReg2()) | insEncodeRegA32_S(rs);
                code |= insEncodeSetFlags(id->idInsFlags());
            }
            else
            {
                // "mla Rd, Rn, Rm, Ra"
                assert((ins == INS_mla) && (fmt == IF_T2_F2));
                a32CheckNotPC(id->idReg1(), id->idReg2(), id->idReg3(), id->idReg4());
                code |= insEncodeRegA32_N(id->idReg1()) | insEncodeRegA32_M(id->idReg2());
                code |= insEncodeRegA32_S(id->idReg3()) | insEncodeRegA32_D(id->idReg4());
            }
            break;

        case A32_MULL:
            // "smull RdLo, RdHi, Rn, Rm"
            assert(fmt == IF_T2_F1);
            a32CheckNotPC(id->idReg1(), id->idReg2(), id->idReg3(), id->idReg4());
            if (id->idReg1() == id->idReg2())
            {
                NO_WAY("A32 long multiply with the same register for both halves");
            }
            code |= insEncodeRegA32_D(id->idReg1()) | insEncodeRegA32_N(id->idReg2());
            code |= insEncodeRegA32_M(id->idReg3()) | insEncodeRegA32_S(id->idReg4());
            break;

        case A32_SAT:
        {
            // "ssat Rd, #n, Rn": the emitter keeps the saturation field in the low 5 bits and the shift above them.
            int imm = (int)emitGetInsSC(id);
            assert(fmt == IF_T2_D0);
            assert((imm >> 5) == 0);
            a32CheckNotPC(id->idReg1(), id->idReg2());
            code |= ((code_t)(imm & 0x1F) << 16) | insEncodeRegA32_D(id->idReg1()) | insEncodeRegA32_M(id->idReg2());
            break;
        }

        case A32_CLZ:
            assert(fmt == IF_T2_C10);
            a32CheckNotPC(id->idReg1(), id->idReg2());
            code |= insEncodeRegA32_D(id->idReg1()) | insEncodeRegA32_M(id->idReg2());
            break;

        case A32_EXCL:
            switch (ins)
            {
                case INS_ldrex:
                    // emitIns_R_R_I gives ldrex the format of a load with an offset, which A32 requires to be 0.
                    assert((fmt == IF_T2_H0) && (emitGetInsSC(id) == 0));
                    a32CheckNotPC(id->idReg1(), id->idReg2());
                    code |= insEncodeRegA32_N(id->idReg2()) | insEncodeRegA32_D(id->idReg1());
                    break;

                case INS_ldrexb:
                case INS_ldrexh:
                    assert(fmt == IF_T2_E1);
                    a32CheckNotPC(id->idReg1(), id->idReg2());
                    code |= insEncodeRegA32_N(id->idReg2()) | insEncodeRegA32_D(id->idReg1());
                    break;

                case INS_ldrexd:
                    assert(fmt == IF_T2_G1);
                    if (((id->idReg1() % 2) != 0) || (id->idReg1() == REG_LR) ||
                        (id->idReg2() != REG_NEXT(id->idReg1())))
                    {
                        NO_WAY("A32 LDREXD needs an even/odd register pair");
                    }
                    code |= insEncodeRegA32_N(id->idReg3()) | insEncodeRegA32_D(id->idReg1());
                    break;

                default:
                    NO_WAY("Store exclusive has no status register operand");
            }
            break;

        case A32_CP15:
            // "mcr p15, 0, Rt, c7, c10, 5"
            assert((ins == INS_dmb) && (fmt == IF_T2_E2));
            a32CheckNotPC(id->idReg1(), REG_NA);
            code |= insEncodeRegA32_D(id->idReg1());
            break;

        case A32_FIXED:
            assert(fmt == IF_T1_A);
            break;

        case A32_VFP:
            code = emitA32EncodeVfp(id, code);
            break;

        default:
            NO_WAY("Instruction has no A32 encoding");
    }

    *pDst = dst + emitOutputA32Instr(dst, code);
    return sz;
}

//------------------------------------------------------------------------
// emitOutputA32Literal: Write the load of an address from an inline literal:
//
//    ldr  Rd, [pc, #4]     ; the literal, which is the address relative to the literal
//    add  Rd, pc, Rd       ; PC reads as the address of the literal
//    b    .+8              ; over the literal
//    .word addr - .
//
// Arguments:
//    dst - where to write the sequence
//    id  - the instruction: IF_T2_N3 with the address in its relocation, or IF_T2_N2 with an offset into the
//          data section
//
// Return Value:
//    The address following the sequence.
//
// Notes:
//    The literal gets a RELATIVE32 relocation with an additional delta of 4, since it is relative to itself
//    rather than to the end of the word. ILC writes it as R_ARM_REL32 with an addend of 0, and marks the
//    literal as data ($d) because of that relocation.
//
//    The register stops holding its previous value with the first instruction, so its GC state ends there,
//    and the GC type of the address only applies after the sequence.
//
BYTE* emitter::emitOutputA32Literal(BYTE* dst, instrDesc* id)
{
    regNumber reg = id->idReg1();
    assert(isGeneralRegister(reg) && (reg != REG_SP) && (reg != REG_PC));

    BYTE* addr =
        (id->idInsFmt() == IF_T2_N3) ? emitGetInsRelocValue(id) : emitDataOffsetToPtr((UNATIVE_OFFSET)emitGetInsSC(id));

    dst += emitOutputA32Instr(dst, 0xE59F0004 | insEncodeRegA32_D(reg));
    emitGCregDeadUpd(reg, dst);
    dst += emitOutputA32Instr(dst, 0xE08F0000 | insEncodeRegA32_D(reg) | insEncodeRegA32_M(reg));
    dst += emitOutputA32Instr(dst, 0xEA000000);

    BYTE* literal = dst;
    if (id->idIsReloc())
    {
        dst += emitOutputA32Instr(dst, 0);
        emitRecordRelocationWithAddlDelta(literal, addr, CorInfoReloc::RELATIVE32, 4);
    }
    else
    {
        dst += emitOutputA32Instr(dst, (code_t)(addr - literal));
    }

    return dst;
}

//------------------------------------------------------------------------
// emitOutputA32DirectCall: Write a call to a method or helper, "bl <target>", or a jump to it for a tail call,
// "b <target>".
//
// Arguments:
//    dst  - where to write the instruction
//    id   - the call (IF_T2_J3)
//    code - the base encoding of the instruction
//
// Return Value:
//    The size of the instruction.
//
// Notes:
//    The target gets an ARM32_A32_BRANCH24 relocation, for which ILC writes R_ARM_CALL or R_ARM_JUMP24 or which it
//    resolves in place. The target is an ILC handle, not an address that the call could be encoded with.
//
unsigned emitter::emitOutputA32DirectCall(BYTE* dst, instrDesc* id, code_t code)
{
    assert((id->idIns() == INS_bl) || (id->idIns() == INS_b));

    BYTE* addr = id->idAddr()->iiaAddr;
    noway_assert(addr != nullptr);

    if (!id->idIsDspReloc())
    {
        NO_WAY("A32 direct call without a relocation");
    }

    unsigned size = emitOutputA32Instr(dst, code);
    emitRecordRelocation(dst, addr, CorInfoReloc::ARM32_A32_BRANCH24);
    return size;
}

//------------------------------------------------------------------------
// emitOutputA32LabelAddress: Write the computation of the address of a label in the method:
//
//    add  Rd, pc, #c0      ; or sub, for a label before the first instruction + 8
//    add  Rd, Rd, #c1
//    add  Rd, Rd, #c2
//
// Arguments:
//    dst      - where to write the sequence
//    reg      - the destination register
//    distance - the distance from the first instruction + 8 to the label
//
// Return Value:
//    The address following the sequence.
//
// Notes:
//    The parts are modified immediate constants that add up to the distance, padded with zeros. The code
//    never moves after it is generated, so the sequence needs no relocation. Bit 0 of the address is clear,
//    as an A32 code address requires.
//
BYTE* emitter::emitOutputA32LabelAddress(BYTE* dst, regNumber reg, ssize_t distance)
{
    assert(isGeneralRegister(reg) && (reg != REG_SP) && (reg != REG_PC));

    unsigned chunks[4];
    unsigned count = emitA32SplitImm((unsigned)abs((int)distance), chunks);
    if (count > 3)
    {
        IMPL_LIMITATION("Method is too large");
    }

    code_t base = (distance < 0) ? a32GetInsInfo(INS_sub).code : a32GetInsInfo(INS_add).code;
    for (unsigned i = 0; i < 3; i++)
    {
        unsigned encoding;
        bool     encoded = encodeA32ModImm((i < count) ? chunks[i] : 0, &encoding);
        assert(encoded);

        regNumber rn = (i == 0) ? REG_PC : reg;
        dst += emitOutputA32Instr(dst, base | (1 << 25) | insEncodeRegA32_N(rn) | insEncodeRegA32_D(reg) | encoding);
    }

    return dst;
}

//------------------------------------------------------------------------
// emitOutputLJ: Write a branch to a label, or patch the one at 'dst' when its target has moved.
//
// Arguments:
//    ig  - the instruction group that contains the branch
//    dst - where to write the branch
//    i   - the branch
//
// Return Value:
//    The address following the branch.
//
// Notes:
//    A32 has a single form of branch, "b<cond> <label>" (and "bl <label>"), with a 24-bit word offset
//    relative to the branch address + 8. The address of a label (IF_T2_N1) is computed from the same
//    distance.
//
BYTE* emitter::emitOutputLJ(insGroup* ig, BYTE* dst, instrDesc* i)
{
    instrDescJmp* id  = (instrDescJmp*)i;
    instruction   ins = id->idIns();

    if (id->idInsFmt() == IF_T2_N1)
    {
        assert(ins == INS_adr);
    }
    else
    {
        assert(a32GetInsInfo(ins).cls == A32_BR);
        assert((id->idInsFmt() == IF_T2_J1) || (id->idInsFmt() == IF_T2_J2));
    }

    UNATIVE_OFFSET srcOffs = emitCurCodeOffs(dst);
    UNATIVE_OFFSET dstOffs = id->idAddr()->iiaIGlabel->igOffs;

    if (emitJumpCrossHotColdBoundary(srcOffs, dstOffs))
    {
        NO_WAY("A32 branch between the hot and cold code");
    }

    if (dstOffs > srcOffs)
    {
        // Record where the target is expected, so that emitEndCodeGen can patch the branch if it moves.
        emitFwdJumps = true;
        dstOffs -= emitOffsAdj;

        id->idjOffs = dstOffs;
        if (id->idjOffs != dstOffs)
        {
            IMPL_LIMITATION("Method is too large");
        }

        id->idjTemp.idjAddr = dst;
    }
    else
    {
        id->idjTemp.idjAddr = nullptr;
    }

    ssize_t distVal = (ssize_t)(emitOffsetToPtr(dstOffs) - emitOffsetToPtr(srcOffs)) - 8;
    assert((distVal % 4) == 0);

    if (id->idInsFmt() == IF_T2_N1)
    {
        return emitOutputA32LabelAddress(dst, id->idReg1(), distVal);
    }

    if ((distVal < JMP_DIST_SMALL_MAX_NEG) || (distVal > JMP_DIST_SMALL_MAX_POS))
    {
        IMPL_LIMITATION("Method is too large");
    }

    code_t code = a32GetInsInfo(ins).code | ((code_t)(distVal >> 2) & 0x00FFFFFF);
    return dst + emitOutputA32Instr(dst, code);
}

#endif // TARGET_ARMV6
