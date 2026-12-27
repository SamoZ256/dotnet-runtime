// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.Diagnostics;
using System.Numerics;

namespace ILCompiler.DependencyAnalysis.ARM
{
    /// <summary>
    /// Encodes the ARM stubs as Thumb-2, or as A32 for ARMv6, which has no Thumb-2.
    /// </summary>
    public struct ARMEmitter
    {
        public ARMEmitter(NodeFactory factory, bool relocsOnly)
        {
            Builder = new ObjectDataBuilder(factory, relocsOnly);
            TargetRegister = new TargetRegisterMap(factory.Target.OperatingSystem);
            _a32 = factory.Target.IsArmV6;
        }

        public ObjectDataBuilder Builder;
        public TargetRegisterMap TargetRegister;
        private readonly bool _a32;

        // check the value length
        private static bool IsBitNumOverflow(int value, byte numBits)
        {
            return (value >> numBits) != 0;
        }

        private static bool IsLowReg(Register reg)
        {
            return !IsBitNumOverflow((int)reg, 3);
        }

        private static bool IsValidReg(Register reg)
        {
            return !IsBitNumOverflow((int)reg, 4);
        }

        private void EmitA32(uint instruction)
        {
            Builder.EmitUInt(instruction);
        }

        // An A32 modified immediate constant: an 8-bit value rotated right by an even amount,
        // encoded as rotation / 2 in bits 11-8 and the value in bits 7-0. Of several encodings
        // of a constant, this is the one with the smallest rotation, as assemblers choose.
        private static bool TryEncodeA32Immediate(uint value, out uint encoding)
        {
            for (int rotation = 0; rotation < 32; rotation += 2)
            {
                uint imm8 = BitOperations.RotateLeft(value, rotation);
                if (imm8 <= 0xFF)
                {
                    encoding = ((uint)rotation << 7) | imm8;
                    return true;
                }
            }

            encoding = 0;
            return false;
        }

        private static uint EncodeA32Immediate(int value)
        {
            if (!TryEncodeA32Immediate((uint)value, out uint encoding))
                throw new NotSupportedException($"{value} is not an A32 immediate constant");
            return encoding;
        }

        // mov reg, immediate
        // reg range: [0..7]
        // immediage range: [0..255]
        // A32: reg range [0..12, LR], immediate a modified immediate constant
        public void EmitMOV(Register reg, int immediate)
        {
            if (_a32)
            {
                Debug.Assert(reg <= Register.R12 || reg == TargetRegister.LR);
                EmitA32(0xE3A00000u | ((uint)reg << 12) | EncodeA32Immediate(immediate));
                return;
            }

            Debug.Assert(IsLowReg(reg) && !IsBitNumOverflow(immediate, 8));
            Builder.EmitShort((short)(0x2000 + ((byte)reg << 8) + immediate));
        }

        // movw reg, #imm16
        // reg range: [0..12, LR, PC]
        // immediate range: [0..65535]
        public void EmitMOV(Register reg, ushort immediate)
        {
            if (_a32)
                throw new NotSupportedException("MOVW needs ARMv6T2");

            Debug.Assert(IsValidReg(reg));
            int imm16 = immediate;
            Builder.EmitShort((short)(0xF240 | (((imm16 >> 11) & 1) << 10) | ((imm16 >> 12) & 0xF)));
            Builder.EmitShort((short)((((imm16 >> 8) & 7) << 12) | ((byte)reg << 8) | (imm16 & 0xFF)));
        }

        // cmp reg, immediate
        // reg range: [0..7]
        // immediage range: [0..255]
        // A32: reg range [0..12, LR], immediate a modified immediate constant
        public void EmitCMP(Register reg, int immediate)
        {
            if (_a32)
            {
                Debug.Assert(reg <= Register.R12 || reg == TargetRegister.LR);
                EmitA32(0xE3500000u | ((uint)reg << 16) | EncodeA32Immediate(immediate));
                return;
            }

            Debug.Assert(IsLowReg(reg) && !IsBitNumOverflow(immediate, 8));
            Builder.EmitShort((short)(0x2800 + ((byte)reg << 8) + immediate));
        }

        // add reg, immediate
        // reg range: [0..7]
        // immediage range: [0..255]
        // A32: add reg, reg, #immediate; reg range [0..12, LR], immediate a modified immediate constant
        public void EmitADD(Register reg, int immediate)
        {
            if (_a32)
            {
                Debug.Assert(reg <= Register.R12 || reg == TargetRegister.LR);
                EmitA32(0xE2800000u | ((uint)reg << 16) | ((uint)reg << 12) | EncodeA32Immediate(immediate));
                return;
            }

            Debug.Assert(IsLowReg(reg) && !IsBitNumOverflow(immediate, 8));
            Builder.EmitShort((short)(0x3000 + ((byte)reg << 8) + immediate));
        }

        // sub reg, immediate
        // reg range: [0..7]
        // immediage range: [0..255]
        // A32: sub reg, reg, #immediate; reg range [0..12, LR], immediate a modified immediate constant
        public void EmitSUB(Register reg, int immediate)
        {
            if (_a32)
            {
                Debug.Assert(reg <= Register.R12 || reg == TargetRegister.LR);
                EmitA32(0xE2400000u | ((uint)reg << 16) | ((uint)reg << 12) | EncodeA32Immediate(immediate));
                return;
            }

            Debug.Assert(IsLowReg(reg) && !IsBitNumOverflow(immediate, 8));
            Builder.EmitShort((short)(0x3800 + ((byte)reg << 8) + immediate));
        }

        // nop
        public void EmitNOP()
        {
            if (_a32)
            {
                EmitA32(0xE320F000);
                return;
            }

            Builder.EmitByte(0x00);
            Builder.EmitByte(0xbf);
        }

        // __debugbreak
        // A32: udf #16, the breakpoint of Linux on ARM
        public void EmitDebugBreak()
        {
            if (_a32)
            {
                EmitA32(0xE7F001F0);
                return;
            }

            Builder.EmitByte(0xde);
            Builder.EmitByte(0xfe);
        }

        // push reg
        // reg range: [0..12, LR]
        public void EmitPUSH(Register reg)
        {
            Debug.Assert(reg >= Register.R0 && (reg <= Register.R12 || reg == TargetRegister.LR));
            if (_a32)
            {
                // str reg, [sp, #-4]!
                EmitA32(0xE52D0004u | ((uint)reg << 12));
                return;
            }

            Builder.EmitByte(0x4d);
            Builder.EmitByte(0xf8);
            Builder.EmitShort((short)(0x0d04 + ((byte)reg << 12)));
        }

        // pop reg
        // reg range: [0..12, LR, PC]
        public void EmitPOP(Register reg)
        {
            Debug.Assert(IsValidReg(reg) && reg != TargetRegister.SP);
            if (_a32)
            {
                // ldr reg, [sp], #4
                EmitA32(0xE49D0004u | ((uint)reg << 12));
                return;
            }

            Builder.EmitByte(0x5d);
            Builder.EmitByte(0xf8);
            Builder.EmitShort((short)(0x0b04 + ((byte)reg << 12)));
        }

        // mov reg, reg
        // reg range: [0..PC]
        public void EmitMOV(Register destination, Register source)
        {
            Debug.Assert(IsValidReg(destination) && IsValidReg(source));
            if (_a32)
            {
                EmitA32(0xE1A00000u | ((uint)destination << 12) | (uint)source);
                return;
            }

            Builder.EmitShort((short)(0x4600 + (((byte)destination & 0x8) << 4) + (((byte)source & 0x8) << 3) + (((byte)source & 0x7) << 3) + ((byte)destination & 0x7)));
        }

        // ldr reg, [reg]
        // reg range: [0..PC]
        public void EmitLDR(Register destination, Register source)
        {
            // If both registers are low (R0-R7), use the compact 16-bit encoding
            if (!_a32 && IsLowReg(destination) && IsLowReg(source))
            {
                Builder.EmitShort((short)(0x6800 + (((byte)source & 0x7) << 3) + ((byte)destination & 0x7)));
            }
            else
            {
                // For high registers (R8-R12), use the 32-bit encoding with offset 0
                Debug.Assert(IsValidReg(destination) && IsValidReg(source));
                EmitLDR(destination, source, 0);
            }
        }

        // ldr.w reg, [reg, #offset]
        // reg range: [0..PC]
        // offset range: [-255..4095]
        //
        // for offset >= 4096 we do an expansion into:
        // add.w destination, source, #const
        // ldr.w destination, [destination, #offset]
        //
        // A32: ldr reg, [reg, #offset], offset range [-4095..4095]; for offset >= 4096
        // we add the multiple of 4096 in modified immediate constants first:
        // add destination, source, #const
        // ...
        // ldr destination, [destination, #offset & 0xfff]
        public void EmitLDR(Register destination, Register source, int offset)
        {
            Debug.Assert(IsValidReg(destination) && IsValidReg(source));

            if (_a32)
            {
                Debug.Assert(offset > -0x1000);
                if (offset >= 0x1000)
                {
                    uint high = (uint)offset & ~0xfffu;
                    do
                    {
                        // The 8 bits at an even position that end with the highest set bit
                        int low = Math.Max(((31 - BitOperations.LeadingZeroCount(high)) & ~1) - 6, 0);
                        uint chunk = high & (0xffu << low);
                        EmitA32(0xE2800000u | ((uint)source << 16) | ((uint)destination << 12) | EncodeA32Immediate((int)chunk));
                        high &= ~chunk;
                        source = destination;
                    }
                    while (high != 0);

                    offset &= 0xfff;
                }

                if (offset >= 0)
                {
                    EmitA32(0xE5900000u | ((uint)source << 16) | ((uint)destination << 12) | (uint)offset);
                }
                else
                {
                    EmitA32(0xE5100000u | ((uint)source << 16) | ((uint)destination << 12) | (uint)-offset);
                }
                return;
            }

            if (offset >= 0x1000)
            {
                uint constVal = (uint)offset & ~0xfffu;
                uint mask32 = 0xff;
                uint imm8 = 0;
                int encode = 31; // 11111

                do
                {
                    mask32 <<= 1;
                    if ((constVal & ~mask32) == 0)
                    {
                        imm8 = (constVal & mask32) >> (32 - encode);
                        break;
                    }
                    encode--;
                } while (encode >= 8);

                Debug.Assert(encode >= 8);
                Debug.Assert((imm8 & 0x80) > 0);
                Builder.EmitShort((short)(0xF100 + (byte)source + (((byte)encode & 0x10) << 6)));
                Builder.EmitShort((short)((((byte)encode & 0xE) << 11) + ((byte)destination << 8) + (((byte)encode & 1) << 7) + (imm8 & 0x7f)));

                offset = (int)(offset & 0xfffu);
                source = destination;
            }

            Debug.Assert(offset >= -255 && offset <= 4095);
            if (offset >= 0)
            {
                Builder.EmitShort((short)(0xf8d0 + ((byte)(source))));
                Builder.EmitShort((short)(offset + (((byte)destination) << 12)));
            }
            else
            {
                Builder.EmitShort((short)(0xf850 + ((byte)(source))));
                Builder.EmitShort((short)(-offset + (((byte)destination) << 12) + (((byte)12) << 8)));
            }
        }

        // movw  reg, [reloc] & 0x0000FFFF
        // movt  reg, [reloc] & 0xFFFF0000
        // add   reg, pc
        // reg range: [0..12, LR]
        //
        // A32, with the address in a literal word that the branch skips:
        // ldr   reg, [pc, #4]
        // add   reg, pc, reg
        // b     .+8
        // .word symbol - .
        public void EmitMOV(Register destination, ISymbolNode symbol)
        {
            Debug.Assert(destination >= Register.R0 && (destination <= Register.R12 || destination == TargetRegister.LR));
            if (_a32)
            {
                EmitA32(0xE59F0004u | ((uint)destination << 12));
                EmitA32(0xE08F0000u | ((uint)destination << 12) | (uint)destination);
                EmitA32(0xEA000000);
                Builder.EmitReloc(symbol, RelocType.IMAGE_REL_BASED_RELPTR32);
                return;
            }

            Builder.EmitReloc(symbol, RelocType.IMAGE_REL_BASED_THUMB_MOV32_PCREL); // 12-byte offset is part of the relocation
            Builder.EmitShort(unchecked((short)0xf240));
            Builder.EmitShort((short)((byte)destination << 8));
            Builder.EmitShort(unchecked((short)0xf2c0));
            Builder.EmitShort((short)((byte)destination << 8));
            if (destination <= Register.R7)
            {
                Builder.EmitShort(unchecked((short)(0x4478u + (byte)destination)));
            }
            else
            {
                Builder.EmitShort(unchecked((short)(0x44f0u + (byte)destination)));
            }
        }

        // b.w symbol
        //
        // A32: b symbol, or for an indirection cell
        // ldr   r12, [pc, #4]
        // add   r12, pc, r12
        // ldr   pc, [r12]
        // .word symbol - .
        public void EmitJMP(ISymbolNode symbol)
        {
            if (_a32)
            {
                if (symbol.RepresentsIndirectionCell)
                {
                    EmitA32(0xE59FC004);
                    EmitA32(0xE08FC00C);
                    EmitA32(0xE59CF000);
                    Builder.EmitReloc(symbol, RelocType.IMAGE_REL_BASED_RELPTR32);
                }
                else
                {
                    Builder.EmitReloc(symbol, RelocType.IMAGE_REL_BASED_ARM_BRANCH24);
                    EmitA32(0xEA000000);
                }
                return;
            }

            Debug.Assert(!symbol.RepresentsIndirectionCell);
            Builder.EmitReloc(symbol, RelocType.IMAGE_REL_BASED_THUMB_BRANCH24);
            Builder.EmitByte(0);
            Builder.EmitByte(0xF0);
            Builder.EmitByte(0);
            Builder.EmitByte(0xB8);
        }

        // bx reg
        // reg range: [0..PC]
        public void EmitJMP(Register destination)
        {
            Debug.Assert(IsValidReg(destination));
            if (_a32)
            {
                EmitA32(0xE12FFF10u | (uint)destination);
                return;
            }

            Builder.EmitShort((short)(0x4700 + ((byte)destination << 3)));
        }

        // bx lr
        public void EmitRET()
        {
            EmitJMP(TargetRegister.LR);
        }

        // bne #offset
        // offset range: [-256..254]
        // A32: offset a multiple of 4 in [-32M+8..32M+4]
        public void EmitBNE(int immediate)
        {
            if (_a32)
            {
                EmitA32Branch(0x1, immediate);
                return;
            }

            Debug.Assert(immediate >= -256 && immediate <= 254);
            // considering the pipeline with PC
            immediate -= 4;

            Builder.EmitByte((byte)(immediate >> 1));
            Builder.EmitByte(0xD1);
        }

        // beq #offset
        // offset range: [-256..254]
        // A32: offset a multiple of 4 in [-32M+8..32M+4]
        public void EmitBEQ(int immediate)
        {
            if (_a32)
            {
                EmitA32Branch(0x0, immediate);
                return;
            }

            Debug.Assert(immediate >= -256 && immediate <= 254);
            // considering the pipeline with PC
            immediate -= 4;

            Builder.EmitByte((byte)(immediate >> 1));
            Builder.EmitByte(0xD0);
        }

        // B<cond> #offset, the offset from this instruction
        private void EmitA32Branch(uint condition, int offset)
        {
            // considering the pipeline with PC
            offset -= 8;
            Debug.Assert(offset % 4 == 0 && offset >= -0x2000000 && offset < 0x2000000);

            EmitA32((condition << 28) | 0x0A000000u | (((uint)offset >> 2) & 0xFFFFFF));
        }

        // bne label(+4): ret(2) + next(2)
        // bx lr
        // label: ...
        //
        // A32: bxeq lr
        public void EmitRETIfEqual()
        {
            if (_a32)
            {
                EmitA32(0x012FFF1E);
                return;
            }

            EmitBNE(4);
            EmitRET();
        }

        // beq label(+4): ret(2) + next(2)
        // bx lr
        // label: ...
        //
        // A32: bxne lr
        public void EmitRETIfNotEqual()
        {
            if (_a32)
            {
                EmitA32(0x112FFF1E);
                return;
            }

            EmitBEQ(4);
            EmitRET();
        }

        // dmb
        //
        // A32: ARMv6 has no DMB but the equivalent CP15 operation, which reads a register that
        // must be zero:
        // mov   r12, #0
        // mcr   p15, #0, r12, c7, c10, #5
        public void EmitDMB()
        {
            if (_a32)
            {
                EmitA32(0xE3A0C000);
                EmitA32(0xEE07CFBA);
                return;
            }

            Builder.EmitUInt(0x8F5FF3BF);
        }
    }
}
