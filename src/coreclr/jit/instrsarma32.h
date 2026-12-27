// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

/*****************************************************************************
 *  A32 encodings of the ARM instructions, used by the ARMv6 JIT.
 *
 *  Every instruction of instrsarm.h has one row here, in the same order.
 *  The emitter keeps using the instructions and formats of instrsarm.h;
 *  this table only describes how to encode them in the A32 instruction set.
 *
 *          id      -- the instruction, as in instrsarm.h
 *          cls     -- the A32 encoding class, or NA when ARMv6 has no
 *                     A32 encoding of the instruction
 *          code    -- the base encoding, with the condition set to AL
 *                     (except for conditional branches)
 *
 ******************************************************************************/

#if !defined(TARGET_ARMV6)
#error Unexpected target type
#endif

#ifndef A32INST
#error A32INST must be defined before including this file.
#endif

// clang-format off
//      id         cls     code
A32INST(invalid,   NA,     0x00000000)

A32INST(add,       DP,     0xE0800000)
A32INST(sub,       DP,     0xE0400000)

A32INST(ldr,       AM2,    0xE4100000)
A32INST(str,       AM2,    0xE4000000)
A32INST(ldrb,      AM2,    0xE4500000)
A32INST(strb,      AM2,    0xE4400000)
A32INST(ldrh,      AM3,    0xE01000B0)
A32INST(strh,      AM3,    0xE00000B0)
A32INST(ldrsb,     AM3,    0xE01000D0)
A32INST(ldrsh,     AM3,    0xE01000F0)

A32INST(mov,       DP,     0xE1A00000)
A32INST(cmp,       DP,     0xE1500000)

A32INST(lsl,       SHIFT,  0xE1A00000)
A32INST(lsr,       SHIFT,  0xE1A00020)
A32INST(asr,       SHIFT,  0xE1A00040)
A32INST(ror,       SHIFT,  0xE1A00060)

A32INST(pld,       NA,     0x00000000)
A32INST(pldw,      NA,     0x00000000)
#ifdef FEATURE_PLI_INSTRUCTION
A32INST(pli,       NA,     0x00000000)
#endif // FEATURE_PLI_INSTRUCTION
A32INST(movt,      NA,     0x00000000)
A32INST(movw,      NA,     0x00000000)

A32INST(and,       DP,     0xE0000000)
A32INST(eor,       DP,     0xE0200000)
A32INST(orr,       DP,     0xE1800000)
A32INST(orn,       NA,     0x00000000)
A32INST(bic,       DP,     0xE1C00000)
A32INST(adc,       DP,     0xE0A00000)
A32INST(sbc,       DP,     0xE0C00000)
A32INST(rsb,       DP,     0xE0600000)
A32INST(tst,       DP,     0xE1100000)
A32INST(teq,       DP,     0xE1300000)
A32INST(cmn,       DP,     0xE1700000)
A32INST(mvn,       DP,     0xE1E00000)

A32INST(push,      LDM,    0xE92D0000)
A32INST(pop,       LDM,    0xE8BD0000)

A32INST(b,         BR,     0xEA000000)
A32INST(beq,       BR,     0x0A000000)
A32INST(bne,       BR,     0x1A000000)
A32INST(bhs,       BR,     0x2A000000)
A32INST(blo,       BR,     0x3A000000)
A32INST(bmi,       BR,     0x4A000000)
A32INST(bpl,       BR,     0x5A000000)
A32INST(bvs,       BR,     0x6A000000)
A32INST(bvc,       BR,     0x7A000000)
A32INST(bhi,       BR,     0x8A000000)
A32INST(bls,       BR,     0x9A000000)
A32INST(bge,       BR,     0xAA000000)
A32INST(blt,       BR,     0xBA000000)
A32INST(bgt,       BR,     0xCA000000)
A32INST(ble,       BR,     0xDA000000)

A32INST(bx,        BX,     0xE12FFF10)
A32INST(blx,       BX,     0xE12FFF30)
A32INST(ldm,       LDM,    0xE8900000)
A32INST(stm,       LDM,    0xE8800000)
A32INST(sxtb,      EXT,    0xE6AF0070)
A32INST(sxth,      EXT,    0xE6BF0070)
A32INST(uxtb,      EXT,    0xE6EF0070)
A32INST(uxth,      EXT,    0xE6FF0070)
A32INST(mul,       MUL,    0xE0000090)
A32INST(adr,       NA,     0x00000000)

A32INST(addw,      NA,     0x00000000)
A32INST(bfc,       NA,     0x00000000)
A32INST(bfi,       NA,     0x00000000)
A32INST(bl,        BR,     0xEB000000)
A32INST(bkpt,      FIXED,  0xE7F001F0)
A32INST(cbnz,      NA,     0x00000000)
A32INST(cbz,       NA,     0x00000000)
A32INST(clz,       CLZ,    0xE16F0F10)
// ARMv6 has no DMB; its data memory barrier is the CP15 operation "mcr p15, 0, Rt, c7, c10, 5", with zero in Rt.
A32INST(dmb,       CP15,   0xEE070FBA)
A32INST(ism,       NA,     0x00000000)
A32INST(ldmdb,     LDM,    0xE9100000)
A32INST(ldrd,      AM3,    0xE00000D0)
A32INST(ldrex,     EXCL,   0xE1900F9F)
A32INST(ldrexb,    EXCL,   0xE1D00F9F)
A32INST(ldrexd,    EXCL,   0xE1B00F9F)
A32INST(ldrexh,    EXCL,   0xE1F00F9F)
A32INST(mla,       MUL,    0xE0200090)
A32INST(mls,       NA,     0x00000000)
A32INST(nop,       FIXED,  0xE320F000)
A32INST(nopw,      NA,     0x00000000)
A32INST(sbfx,      NA,     0x00000000)
A32INST(sdiv,      NA,     0x00000000)
A32INST(ssat,      SAT,    0xE6A00010)
A32INST(smlal,     MULL,   0xE0E00090)
A32INST(smull,     MULL,   0xE0C00090)
A32INST(stmdb,     LDM,    0xE9000000)
A32INST(strd,      AM3,    0xE00000F0)
A32INST(strex,     EXCL,   0xE1800F90)
A32INST(strexb,    EXCL,   0xE1C00F90)
A32INST(strexd,    EXCL,   0xE1A00F90)
A32INST(strexh,    EXCL,   0xE1E00F90)
A32INST(subw,      NA,     0x00000000)
A32INST(tbb,       NA,     0x00000000)
A32INST(tbh,       NA,     0x00000000)
A32INST(ubfx,      NA,     0x00000000)
A32INST(udiv,      NA,     0x00000000)
A32INST(umlal,     MULL,   0xE0A00090)
A32INST(umull,     MULL,   0xE0800090)
A32INST(usat,      SAT,    0xE6E00010)

#ifdef FEATURE_ITINSTRUCTION
A32INST(it,        NA,     0x00000000)
A32INST(itt,       NA,     0x00000000)
A32INST(ite,       NA,     0x00000000)
A32INST(ittt,      NA,     0x00000000)
A32INST(itte,      NA,     0x00000000)
A32INST(itet,      NA,     0x00000000)
A32INST(itee,      NA,     0x00000000)
A32INST(itttt,     NA,     0x00000000)
A32INST(ittte,     NA,     0x00000000)
A32INST(ittet,     NA,     0x00000000)
A32INST(ittee,     NA,     0x00000000)
A32INST(itett,     NA,     0x00000000)
A32INST(itete,     NA,     0x00000000)
A32INST(iteet,     NA,     0x00000000)
A32INST(iteee,     NA,     0x00000000)
#endif // FEATURE_ITINSTRUCTION

// The A32 encodings of the VFP instructions are the Thumb-2 ones, written as a single word.
A32INST(vstr,      VFP,    0xED000A00)
A32INST(vldr,      VFP,    0xED100A00)
A32INST(vstm,      VFP,    0xEC800A00)
A32INST(vldm,      VFP,    0xEC900A00)
A32INST(vpush,     VFP,    0xED2D0A00)
A32INST(vpop,      VFP,    0xECBD0A00)
A32INST(vmrs,      VFP,    0xEEF10A10)
A32INST(vadd,      VFP,    0xEE300A00)
A32INST(vsub,      VFP,    0xEE300A40)
A32INST(vmul,      VFP,    0xEE200A00)
A32INST(vdiv,      VFP,    0xEE800A00)
A32INST(vmov,      VFP,    0xEEB00A40)
A32INST(vabs,      VFP,    0xEEB00AC0)
A32INST(vsqrt,     VFP,    0xEEB10AC0)
A32INST(vneg,      VFP,    0xEEB10A40)
A32INST(vcmp,      VFP,    0xEEB40A40)
A32INST(vcmp0,     VFP,    0xEEB50A40)
A32INST(vcvt_d2i,  VFP,    0xEEBD0BC0)
A32INST(vcvt_f2i,  VFP,    0xEEBD0AC0)
A32INST(vcvt_d2u,  VFP,    0xEEBC0BC0)
A32INST(vcvt_f2u,  VFP,    0xEEBC0AC0)
A32INST(vcvt_i2f,  VFP,    0xEEB80AC0)
A32INST(vcvt_i2d,  VFP,    0xEEB80BC0)
A32INST(vcvt_u2f,  VFP,    0xEEB80A40)
A32INST(vcvt_u2d,  VFP,    0xEEB80B40)
A32INST(vcvt_d2f,  VFP,    0xEEB70BC0)
A32INST(vcvt_f2d,  VFP,    0xEEB70AC0)
A32INST(vmov_i2d,  VFP,    0xEC400B10)
A32INST(vmov_d2i,  VFP,    0xEC500B10)
A32INST(vmov_i2f,  VFP,    0xEE000A10)
A32INST(vmov_f2i,  VFP,    0xEE100A10)
// clang-format on

#undef A32INST
