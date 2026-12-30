// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

// Recognizes the prologs and epilogs that the ARMv6 JIT generates (CodeGen::genFnProlog and
// CodeGen::genFnEpilog). The unwind information of a method describes its established frame only, so a
// thread that was stopped in a prolog or an epilog can be neither unwound nor hijacked.
//
// Taking an instruction of the method's body for one of an epilog is harmless, because the runtime lets
// the thread run and stops it again. Missing one of a prolog or an epilog is not.

#ifndef __A32PrologEpilog_h__
#define __A32PrologEpilog_h__

#include <stdint.h>

// The instructions of a prolog that push registers, allocate the frame or set up a register for it. All of
// them are unconditional.
inline bool IsA32PrologInstruction(uint32_t instr)
{
    return (instr & 0xFFFF0000) == 0xE92D0000 || // push {<registers>}     stmdb sp!, {<registers>}
           (instr & 0xFFFF0FFF) == 0xE52D0004 || // push {<register>}      str <register>, [sp, #-4]!
           (instr & 0xFFBF0F00) == 0xED2D0B00 || // vpush {<registers>}
           (instr & 0xFFFFF000) == 0xE24DD000 || // sub sp, sp, #<const>
           (instr & 0xFFFFF000) == 0xE28DB000 || // add r11, sp, #<const>
           instr == 0xE1A0900D ||                // mov r9, sp             the SP that localloc changes
           instr == 0xE1A0B00D;                  // mov r11, sp
}

// The instructions of an epilog that free the frame, pop registers or return.
inline bool IsA32EpilogInstruction(uint32_t instr)
{
    return (instr & 0xFFFFF000) == 0xE28DD000 || // add sp, sp, #<const>
           (instr & 0xFFBF0F00) == 0xECBD0B00 || // vpop {<registers>}
           (instr & 0xFFFF0000) == 0xE8BD0000 || // pop {<registers>}      ldmia sp!, {<registers>}
           (instr & 0xFFFF0FFF) == 0xE49D0004 || // pop {<register>}       ldr <register>, [sp], #4
           (instr & 0xFFFFFFF0) == 0xE12FFF10;   // bx <register>
}

// Any branch or call, other than an unconditional branch over one word, or a breakpoint.
inline bool IsA32BranchCallOrBreakpoint(uint32_t instr)
{
    return ((instr & 0x0E000000) == 0x0A000000 && instr != 0xEA000000) || // b, bl or blx <label>
           (instr & 0x0FFFFFD0) == 0x012FFF10 ||                          // bx <register> or blx <register>
           instr == 0xE7F001F0;                                           // udf #16, the breakpoint of the JIT and ILC
}

// True if the frame of the method that starts at pMethodStart is not established before the instruction at
// pInstr runs.
inline bool IsInA32Prolog(const uint32_t* pMethodStart, const uint32_t* pInstr)
{
    // The JIT allocates a frame of a page or more with
    //
    //    <r4 = frame size>                up to 4 instructions
    //    sub   r4, sp, r4
    //    <r5 = CORINFO_HELP_STACK_PROBE>  up to 4 instructions, or a load of a literal that a branch skips
    //    blx   r5
    //    mov   sp, r4
    const int MaxProbeInstructions = 16;
    const uint32_t BlxR5 = 0xE12FFF35;
    const uint32_t MovSpR4 = 0xE1A0D004;
    const uint32_t BranchOverLiteral = 0xEA000000;

    const uint32_t* pCurrent = pMethodStart;
    while (pCurrent <= pInstr)
    {
        if (IsA32PrologInstruction(*pCurrent))
        {
            pCurrent++;
            continue;
        }

        // Look for the end of a stack probe. A method ends with a return, a branch, or a call that does not
        // return and a breakpoint, none of which is part of a probe, so stopping at them stays in the method.
        const uint32_t* pProbe = pCurrent;
        while (pProbe < pCurrent + MaxProbeInstructions && !IsA32EpilogInstruction(*pProbe) &&
               !IsA32BranchCallOrBreakpoint(*pProbe))
        {
            // The literal can have any value.
            pProbe += (*pProbe == BranchOverLiteral) ? 2 : 1;
        }
        if (pProbe >= pCurrent + MaxProbeInstructions || pProbe[0] != BlxR5 || pProbe[1] != MovSpR4)
        {
            // The first instruction after the prolog.
            return false;
        }
        pCurrent = pProbe + 2;
    }

    return true;
}

// True if the instruction at pInstr, in the method that starts at pMethodStart, may be part of an epilog.
inline bool IsInA32Epilog(const uint32_t* pMethodStart, const uint32_t* pInstr)
{
    // Every instruction of an epilog that follows the first one is recognized by itself, other than the
    // branch to the target of a tail call.
    return IsA32EpilogInstruction(*pInstr) ||
           ((*pInstr & 0xFF000000) == 0xEA000000 && pInstr > pMethodStart && IsA32EpilogInstruction(pInstr[-1]));
}

#endif // __A32PrologEpilog_h__
