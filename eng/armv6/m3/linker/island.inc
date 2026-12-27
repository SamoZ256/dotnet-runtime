@ island REG, SYM loads the address of SYM into REG with the 16-byte A32 sequence of the
@ ARMv6 JIT. The word holds SYM minus the word's own address (R_ARM_REL32), and the add,
@ which reads pc as its own address + 8, adds the word's address back.
.macro island reg, sym
    ldr \reg, [pc, #4]
    add \reg, pc, \reg
    b .+8
    .word \sym - .
.endm

@ The same island with the word emitted as an instruction, so that no $d mapping symbol
@ marks it as data.
.macro island_unmapped reg, sym
    ldr \reg, [pc, #4]
    add \reg, pc, \reg
    b .+8
    .reloc ., R_ARM_REL32, \sym
    .inst 0
.endm
