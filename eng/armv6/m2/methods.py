#!/usr/bin/env python3
"""Compiles every method of the M2 manifest with ILC in single-method mode, at MinOpts and
with -O, and checks the code the JIT produced. Run through methods.sh.

  methods.py --mode armv6|armv7 --jit CHECKED_JIT [--release-jit RELEASE_JIT] --out DIR
             --manifest TSV --corpus DIR --ilc ILC --aotsdk DIR --framework DIR [--gate GATE]
             [--filter REGEX] [--jobs N]

Expected compile status, per optimization level (manifest.level_status): in armv6 mode, which
compiles for --targetarch:armv6, 'ok' methods must compile and 'nyi:<reason>' ones must fail with
one of the NYI_ARMV6 messages that manifest.py lists for the reason. ILC must report the method as
failed with the Checked JIT's assertion and exit with 1; the Release JIT, which has no message,
must fail it too. In armv7 mode, where the JIT is the Thumb-2 one for --targetarch:arm,
everything must compile. 'skip:' rows are not compiled. Each compiled method must:
  - be the method the manifest names, with its signature;
  - report optimized code with -O and MinOpts code without it;
  - have the same bytes in the ILC object as in JitRawHexCode: armv6 methods apart from
    relocated words, with only the relocations of ARMv6 code: R_ARM_REL32 at the literal word
    of an address load (ldr Rd, [pc, #4]; add Rd, pc, Rd; b .+8; .word), R_ARM_CALL at an
    unconditional BL and R_ARM_JUMP24 at B, B<cond> and BL<cond>, and apart from the words ILC
    resolves in place (literals of the method's own section, branches to the method itself);
    armv7 methods if they have no relocations, apart from the MOVW/MOVT pairs ILC resolves in place;
  - decode completely (armv6: A32 for ARM1176 with VFPv2; armv7: Thumb-2) and reassemble
    to the same bytes, with the literal words of address loads taken as data;
  - armv6 only: pass the ISA gate with --relocations armv6, wrapped as .inst words, the
    literal words as data, and their relocations;
  - match the JIT's disassembly: same offsets, code bytes and mnemonics after normalization;
  - have every GC and CFI offset on an instruction boundary within the method (armv6: a
    multiple of 4), and CFA adjustments that match the decoded push, vpush and sub sp;
  - armv6 only: test each float-to-unsigned conversion (vcvt.u32) for NaN first, since Linux's
    VFP support code on an ARM1176 converts a NaN to 0xFFFFFFFF where .NET requires 0:
    vcmp Sn, Sn; vmrs APSR_nzcv, fpscr; mov Rd, #0; bvs past the conversion; vcvt.u32 Sm, Sn;
    vmov Rd, Sm;
  - with --release-jit, have the same bytes and compile status in the Release JIT.

Writes DIR/results.jsonl (one line per method and optimization level), DIR/summary.json and
the compiler output under DIR/rows/ID/OPT, with the JIT's code in checked.hex and the code in the
ILC object in object.hex. The exit status is 1 if any check failed.
"""
import argparse
import concurrent.futures
import importlib.util
import json
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "corpus"))
import manifest  # noqa: E402

MODES = {
    "armv6": {"triple": ["-triple=armv6kz-linux-gnueabihf", "-mcpu=arm1176jzf-s",
                         "-mattr=+vfp2,-thumb2,-neon,-d32,-vfp3,-vfp3d16,-vfp3d16sp,-vfp3sp,-vfp4,-fp16,-mp"],
              "directive": ".arm", "align": 4, "targetarch": "armv6"},
    "armv7": {"triple": ["-triple=thumbv7a-linux-gnueabihf", "-mcpu=cortex-a7"], "directive": ".thumb", "align": 2,
              "targetarch": "arm"},
}
OPTS = {"minopts": [], "fullopts": ["-O"]}
CLR_TYPES = {"System.Boolean": "bool", "System.Char": "char", "System.SByte": "sbyte", "System.Byte": "byte",
             "System.Int16": "short", "System.UInt16": "ushort", "System.Int32": "int", "System.UInt32": "uint",
             "System.Int64": "long", "System.UInt64": "ulong", "System.Single": "float", "System.Double": "double",
             "System.IntPtr": "nint", "System.UIntPtr": "nuint"}
JIT_TYPES = {"bool": "bool", "char": "char", "int8": "sbyte", "uint8": "byte", "int16": "short", "uint16": "ushort",
             "int32": "int", "uint32": "uint", "int64": "long", "uint64": "ulong", "float32": "float",
             "float64": "double", "nint": "nint", "nuint": "nuint", "void": "void"}


def load_gate_module(path):
    spec = importlib.util.spec_from_file_location("armv6_isa_check", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def run(cmd, timeout=300, stdin=None):
    try:
        p = subprocess.run(cmd, input=stdin, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, "", f"timed out after {timeout}s"


def safe_name(text):
    return re.sub(r"[^A-Za-z0-9._-]", "_", text)


# ---- JIT output -----------------------------------------------------------------------

# An instruction line of JitDisasmWithCodeBytes: the offset (Checked JITs only), the code as
# Thumb halfwords or an A32 word, the mnemonic and the operands.
DISASM_LINE = re.compile(r"^(?:([0-9A-F]{6})|\s)\s+((?:[0-9A-F]{4} )+|[0-9A-F]{8} )\s*(\S+)\s*(.*?)\s*$")
HEADER = re.compile(r"^; Assembly listing for method (.*) \(([^()]*)\)$")


def parse_disasm(text):
    """Returns (instructions, headers): instructions as dicts with offset, bytes, mnemonic and
    operands, in the order the JIT printed them. Offsets are counted from the code bytes and
    the offset column is checked against them where there is one."""
    instructions, headers = [], []
    offset = 0
    for line in text.splitlines():
        h = HEADER.match(line)
        if h:
            headers.append((h.group(1), h.group(2)))
            continue
        m = DISASM_LINE.match(line)
        if not m:
            continue
        code = bytearray()
        for group in m.group(2).split():
            value = int(group, 16)
            code += value.to_bytes(len(group) // 2, "little")
        if m.group(1) and int(m.group(1), 16) != offset:
            raise ValueError(f"disassembly line at 0x{int(m.group(1), 16):x} follows code up to 0x{offset:x}")
        instructions.append({"offset": offset, "bytes": bytes(code), "mnemonic": m.group(3), "operands": m.group(4)})
        offset += len(code)
    return instructions, headers


def jit_signature(name):
    """'Ns.T:M(int,byref):long' -> (['int', 'byref'], 'long', False); instance methods end
    in ':this' and return void when nothing precedes it."""
    instance = name.endswith(":this")
    name = name.removesuffix(":this")
    params = name[name.rindex("(") + 1:name.rindex(")")]
    ret = name[name.rindex(")") + 2:] if name[name.rindex(")") + 1:].startswith(":") else "void"
    return [p for p in params.split(",") if p], ret, instance


def expected_jit_signature(signature):
    params, ret = manifest.parameters(signature)
    instance = signature.startswith("instance ")

    def jit(t):
        if t.startswith("ref "):
            return "byref"
        if t.startswith("ptr "):
            return "ptr"
        if t.startswith("valuetype ") or t.startswith("class "):
            name = t.split(" ", 1)[1]
            element = name.removesuffix("[]")
            return CLR_TYPES.get(element, element) + name[len(element):]
        return JIT_TYPES.get(t, t)

    return [jit(p) for p in params], jit(ret), instance


def offsets_to_check(text):
    """(what, offset) for every code offset in the GC and unwind dumps. CFI code offsets are
    relative to the start of their fragment (the method or a funclet)."""
    found = []
    patterns = [
        (r"Set state of slot \d+ at instr offset 0x([0-9a-fA-F]+)", "gc slot state"),
        (r"^\s+Offset 0x([0-9a-fA-F]+), size \d+\.", "gc call site"),
        (r"Defining interruptible range: \[0x([0-9a-fA-F]+), 0x([0-9a-fA-F]+)\)", "gc interruptible range"),
        (r"Set GS Cookie stack slot to -?\d+, valid from 0x([0-9a-fA-F]+) to 0x([0-9a-fA-F]+)", "gc gs cookie range"),
        (r"Set prolog size 0x([0-9a-fA-F]+)", "gc prolog size"),
        (r">>\s+(?:Start|End) offset\s+: 0x([0-9a-fA-F]+)", "cfi range"),
    ]
    for pattern, what in patterns:
        for m in re.finditer(pattern, text, re.M):
            for group in m.groups():
                found.append((what, int(group, 16)))
    for offset in cfi_ops(text):
        found.append(("cfi", offset))
    return found


def cfi_ops(text):
    """{method code offset: [(op, DWARF register, value)]} from the CFI dump."""
    ops = {}
    start = 0
    for line in text.splitlines():
        m = re.search(r">> Start offset\s+: 0x([0-9a-fA-F]+)", line)
        if m:
            start = int(m.group(1), 16)
            continue
        m = re.search(r"CodeOffset: 0x([0-9a-fA-F]+) Op: (\w+)(?: DwarfReg:0x([0-9a-fA-F]+))?(?: Offset:0x([0-9a-fA-F]+))?",
                      line)
        if m:
            reg = int(m.group(3), 16) if m.group(3) else None
            value = int(m.group(4), 16) if m.group(4) else None
            ops.setdefault(start + int(m.group(1), 16), []).append((m.group(2), reg, value))
    return ops


# ---- Literals and relocations ----------------------------------------------------------

R_ARM_REL32, R_ARM_CALL, R_ARM_JUMP24 = 3, 28, 29
RELOCATION_NAMES = {R_ARM_REL32: "R_ARM_REL32", R_ARM_CALL: "R_ARM_CALL", R_ARM_JUMP24: "R_ARM_JUMP24"}


def word_at(code, offset):
    return int.from_bytes(code[offset:offset + 4], "little")


def literal_offsets(instructions, code):
    """The offsets of the literal words of the ARMv6 JIT's address loads, which the JIT lists as '.word':
    'ldr Rd, [pc, #4]; add Rd, pc, Rd; b .+8' followed by the word. Returns (offsets, problems)."""
    offsets, problems = set(), []
    for i in instructions:
        if i["mnemonic"] != ".word":
            continue
        offset = i["offset"]
        if offset < 12 or offset % 4:
            problems.append(f"0x{offset:x}: a literal word without its address load")
            continue
        ldr, add, branch = (word_at(code, offset - d) for d in (12, 8, 4))
        rd = (ldr >> 12) & 0xF
        if ldr & 0xFFFF0FFF != 0xE59F0004 or add != (0xE08F0000 | rd << 12 | rd) or branch != 0xEA000000:
            problems.append(f"0x{offset:x}: a literal word after {ldr:08x} {add:08x} {branch:08x}, not an address load")
            continue
        offsets.add(offset)
    return offsets, problems


def check_relocations(code, object_code, relocations, literals):
    """Problems with the relocations of an ARMv6 method and with the object bytes they explain."""
    problems = []
    relocated = {}
    for offset, kind in relocations:
        name = RELOCATION_NAMES.get(kind, f"relocation type {kind}")
        word = word_at(code, offset) if offset + 4 <= len(code) else None
        if offset in relocated:
            problems.append(f"0x{offset:x}: two relocations")
        relocated[offset] = kind
        if kind == R_ARM_REL32:
            if offset not in literals:
                problems.append(f"0x{offset:x}: {name} at a word that is not the literal of an address load")
        elif kind in (R_ARM_CALL, R_ARM_JUMP24):
            if word is None or not is_branch(word):
                problems.append(f"0x{offset:x}: {name} at {word or 0:08x}, which is not a B or BL")
            elif (kind == R_ARM_CALL) != (word >> 24 == 0xEB):
                problems.append(f"0x{offset:x}: {name} at {word:08x}; only an unconditional BL takes R_ARM_CALL")
            elif word_at(object_code, offset) >> 24 != word >> 24:
                problems.append(f"0x{offset:x}: the object holds {word_at(object_code, offset):08x} for {word:08x}")
        else:
            problems.append(f"0x{offset:x}: {name}, which ARMv6 code does not use")
    # ILC resolves a literal whose target is in the method's own section, and a B or BL to the method's
    # own symbol (recursion), in place, without a relocation.
    for offset in range(0, len(code) - len(code) % 4, 4):
        word, object_word = word_at(code, offset), word_at(object_code, offset)
        if offset in relocated or offset in literals or word == object_word:
            continue
        if not (is_branch(word) and object_word >> 24 == word >> 24 and branch_target(offset, object_word) == 0):
            problems.append(f"0x{offset:x}: the object holds {object_word:08x}, JitRawHexCode {word:08x}")
    return problems


def resolved_in_place_thumb(code, object_code):
    """True if Thumb-2 code differs from the object's only in MOVW/MOVT pairs to one register that the JIT
    leaves at 0 and ILC resolves in place to a PC-relative address in the method's own section."""
    halfwords = [[int.from_bytes(c[i:i + 2], "little") for i in range(0, len(c) - 1, 2)] for c in (code, object_code)]
    covered = set()
    for i in range(len(halfwords[0]) - 3):
        jit, obj = halfwords[0][i:i + 4], halfwords[1][i:i + 4]
        rd = jit[1] >> 8 & 0xF
        if jit == [0xF240, rd << 8, 0xF2C0, rd << 8] and obj[0] & 0xFBF0 == 0xF240 and obj[2] & 0xFBF0 == 0xF2C0 and \
                obj[1] >> 8 & 0xF == rd and obj[3] >> 8 & 0xF == rd:
            covered.update(range(2 * i, 2 * i + 8))
    return len(code) == len(object_code) and all(i in covered for i in range(len(code)) if code[i] != object_code[i])


def is_branch(word):
    """True for an A32 B or BL with a condition."""
    return (word >> 25) & 0x7 == 0x5 and word >> 28 != 0xF


def branch_target(offset, word):
    """The offset that the B or BL word at offset branches to."""
    return offset + 8 + (((word & 0xFFFFFF) ^ 0x800000) - 0x800000) * 4


# ---- Decoding -------------------------------------------------------------------------

ENCODING = re.compile(r"^\s*(.*?)\s*@ encoding: \[([^\]]*)\]")


def mc_listing(output):
    """[(text, bytes)] from llvm-mc -show-encoding output."""
    result = []
    for line in output.splitlines():
        m = ENCODING.match(line)
        if not m:
            continue
        text = re.sub(r"\s+", " ", m.group(1).replace("\t", " ")).strip()
        result.append((text, bytes(int(b, 16) for b in m.group(2).split(","))))
    return result


# An A32 NOP, which stands in for a literal word while the instructions around it are decoded.
A32_NOP = 0xE320F000


def decode(code, mode, literals=frozenset()):
    """Decodes the code with llvm-mc. Literal words are listed as data ('.word'), not decoded."""
    cfg = MODES[mode]
    decoded = bytearray(code)
    for offset in literals:
        decoded[offset:offset + 4] = A32_NOP.to_bytes(4, "little")
    rc, out, err = run(["llvm-mc", "--disassemble", "-show-encoding", *cfg["triple"]],
                       stdin=" ".join(f"0x{b:02x}" for b in decoded) + "\n")
    problems = [line.strip() for line in err.splitlines() if "warning" in line or "error" in line]
    if rc != 0 and not problems:
        problems.append(f"llvm-mc exited with status {rc}")
    instructions, offset = [], 0
    for text, encoding in mc_listing(out):
        if offset in literals:
            instructions.append({"offset": offset, "bytes": code[offset:offset + 4],
                                 "text": f".word 0x{word_at(code, offset):08x}", "data": True})
        else:
            instructions.append({"offset": offset, "bytes": encoding, "text": text})
        offset += len(encoding)
    return instructions, problems


def reassemble(instructions, mode):
    cfg = MODES[mode]
    instructions = [i for i in instructions if not i.get("data")]
    source = ".syntax unified\n" + cfg["directive"] + "\n" + "".join(i["text"] + "\n" for i in instructions)
    rc, out, err = run(["llvm-mc", "-show-encoding", *cfg["triple"]], stdin=source)
    listing = mc_listing(out)
    problems = [line.strip() for line in err.splitlines() if "error" in line or "warning" in line]
    if rc != 0 and not problems:
        problems.append(f"llvm-mc exited with status {rc}")
    if len(listing) != len(instructions):
        problems.append(f"{len(instructions)} instructions reassembled to {len(listing)}")
        return problems
    for i, (text, encoding) in zip(instructions, listing):
        if encoding != i["bytes"]:
            problems.append(f"0x{i['offset']:x} '{i['text']}' reassembles to {encoding.hex()} instead of {i['bytes'].hex()}")
    return problems


def wrap_for_gate(code, path, literals=frozenset(), relocations=()):
    """Writes the code to an object for the ISA gate: instructions as .inst, literal words as data, and the
    relocations of the method against an undefined symbol."""
    kinds = dict(relocations)
    lines = [".syntax unified", ".arm", ".text"]
    for offset in range(0, len(code) - len(code) % 4, 4):
        if offset in kinds:
            lines.append(f".reloc ., {RELOCATION_NAMES.get(kinds[offset], kinds[offset])}, target")
        lines.append(f"{'.word' if offset in literals else '.inst'} 0x{word_at(code, offset):08x}")
    rc, _, err = run(["llvm-mc", "-filetype=obj", *MODES["armv6"]["triple"], "-o", path],
                     stdin="\n".join(lines) + "\n")
    return None if rc == 0 else err.strip() or f"llvm-mc exited with status {rc}"


# ---- Mnemonic normalization -----------------------------------------------------------

CONDITIONS = {"cs": "hs", "cc": "lo"}
# The JIT's breakpoint is a permanently undefined instruction, which LLVM prints as 'trap'
# or 'udf'.
JIT_ALIASES = {"vcmp.0": "vcmp", "nop.w": "nop", "neg": "rsb", "ldmia": "ldm", "stmia": "stm", "ldmfd": "ldm",
               "stmfd": "stmdb", "bkpt": "udf"}
# The ARMv6 JIT's 'dmb' is the CP15 barrier operation.
ARMV6_JIT_ALIASES = {**JIT_ALIASES, "dmb": "mcr"}
LLVM_ALIASES = {"ldmia": "ldm", "stmia": "stm", "ldmfd": "ldm", "stmfd": "stmdb", "negs": "rsbs", "neg": "rsb",
                "cpy": "mov", "trap": "udf"}
# Data-processing mnemonics whose 16-bit Thumb forms set the flags outside an IT block
# whether the JIT asked for it or not.
FLAG_SETTING = {"add", "sub", "mov", "and", "orr", "eor", "bic", "mvn", "lsl", "lsr", "asr", "ror", "adc", "sbc",
                "rsb", "mul"}


def base_mnemonic(mnemonic, aliases):
    m = mnemonic.lower()
    if m in aliases:
        m = aliases[m]
    m = m.split(".", 1)[0]
    m = aliases.get(m, m)
    for long_form, short_form in CONDITIONS.items():
        if m.startswith("b") and m[1:] == long_form:
            m = "b" + short_form
    return m


# Mnemonics that name the same encoding: A32 'mov rd, rm, <shift> #n' prints as the shift.
EQUIVALENT = [{"mov", "lsl"}, {"mov", "lsr"}, {"mov", "asr"}, {"mov", "ror"}, {"movs", "lsls"}, {"movs", "lsrs"},
              {"movs", "asrs"}, {"movs", "rors"}, {"add", "adr"}, {"sub", "adr"}]


def same_mnemonic(jit, llvm, mode):
    # A single-register push or pop is a pre-indexed store or post-indexed load.
    llvm = re.sub(r"^ldr(?:\.w)? (\w+), \[sp\], #4$", r"pop {\1}", llvm)
    llvm = re.sub(r"^str(?:\.w)? (\w+), \[sp, #-4\]!$", r"push {\1}", llvm)
    a = base_mnemonic(jit, ARMV6_JIT_ALIASES if mode == "armv6" else JIT_ALIASES)
    b = base_mnemonic(llvm.split(" ", 1)[0], LLVM_ALIASES)
    if a == b or {a, b} in EQUIVALENT:
        return True
    if mode == "armv7":
        def strip(m):
            return m[:-1] if m.endswith("s") and m[:-1] in FLAG_SETTING else m
        return strip(a) == strip(b)
    return False


# ---- Prolog CFI -----------------------------------------------------------------------

REGISTER_LIST = re.compile(r"\{([^}]*)\}")


def register_numbers(text):
    """DWARF numbers of the registers in a {..} list (r0-r15: 0-15, d0-d31: 256-287)."""
    m = REGISTER_LIST.search(text)
    if not m:
        return None
    numbers = []
    for item in m.group(1).split(","):
        item = item.strip()
        names = item.split("-") if "-" in item else [item]
        nums = []
        for name in names:
            name = {"sp": "r13", "lr": "r14", "pc": "r15", "fp": "r11", "ip": "r12", "sb": "r9", "sl": "r10"}.get(name, name)
            if name[0] not in "rd" or not name[1:].isdigit():
                return None
            nums.append((256 if name[0] == "d" else 0) + int(name[1:]))
        numbers.extend(range(nums[0], nums[-1] + 1))
    return numbers


def stack_decrement(text):
    """(bytes, registers) an instruction pushes, or None if it does not adjust SP by a
    decodable amount."""
    mnemonic, _, operands = text.partition(" ")
    base = mnemonic.split(".")[0]
    regs = register_numbers(operands)
    if base == "push" or (base == "stmdb" and operands.startswith("sp!")):
        return (4 * len(regs), regs) if regs is not None else None
    if base == "vpush":
        return (8 * len(regs), regs) if regs is not None else None
    if base in ("sub", "subw"):
        m = re.fullmatch(r"sp, (?:sp, )?#(\d+)", operands)
        return (int(m.group(1)), []) if m else None
    if base == "str":
        m = re.fullmatch(r"(r\d+|lr), \[sp, #-4\]!", operands)
        return (4, register_numbers("{" + m.group(1) + "}")) if m else None
    return None


# The NaN test before a conversion to an unsigned integer, as codegenarm.cpp genFloatToIntCast emits
# it for ARMv6.
NAN_GUARD = [re.compile(r"vcmp\.f(32|64) ([sd]\d+), \2"), re.compile(r"vmrs APSR_nzcv, fpscr"),
             re.compile(r"mov (r\d+|lr), #0"), re.compile(r"bvs #4")]
UNSIGNED_CONVERSION = re.compile(r"vcvt\.u32\.f(32|64) (s\d+), ([sd]\d+)")


def check_unsigned_conversions(decoded):
    """Problems with the NaN tests before the conversions to unsigned integers of armv6 code."""
    problems = []
    code = [i for i in decoded if not i.get("data")]
    for n, i in enumerate(code):
        m = UNSIGNED_CONVERSION.fullmatch(i["text"])
        if not m:
            continue
        before = [c["text"] for c in code[max(n - 4, 0):n]]
        after = code[n + 1]["text"] if n + 1 < len(code) else ""
        found = [p.fullmatch(t) for p, t in zip(NAN_GUARD, before)]
        if len(found) != 4 or not all(found) or found[0].group(1) != m.group(1) or found[0].group(2) != m.group(3) or \
                after != f"vmov {found[2].group(1)}, {m.group(2)}":
            problems.append(f"0x{i['offset']:x} {i['text']}: not preceded by the NaN test "
                            f"(vcmp, vmrs, mov #0, bvs) and followed by the vmov to its register")
    return problems


def check_cfi(text, decoded):
    problems = []
    by_end = {i["offset"] + len(i["bytes"]): i for i in decoded}
    for offset, ops in sorted(cfi_ops(text).items()):
        adjust = sum(v for op, _, v in ops if op == "AdjustCfaOffset")
        saved = {reg for op, reg, _ in ops if op == "RelOffset"}
        insn = by_end.get(offset)
        if insn is None:
            continue
        effect = stack_decrement(insn["text"])
        if effect is None:
            if adjust and not re.match(r"mov(\.w)? sp, ", insn["text"]):
                problems.append(f"CFI at 0x{offset:x} adjusts the CFA by {adjust} after '{insn['text']}'")
            continue
        size, regs = effect
        if adjust != size:
            problems.append(f"CFI at 0x{offset:x} adjusts the CFA by {adjust}, '{insn['text']}' by {size}")
        if not saved <= set(regs):
            problems.append(f"CFI at 0x{offset:x} saves DWARF registers {sorted(saved - set(regs))} that "
                            f"'{insn['text']}' does not push")
    return problems


# ---- ELF ------------------------------------------------------------------------------

def method_in_object(gate, path):
    """(code bytes, relocations) of the single managed method in an ILC object; the relocations as
    (offset in the method, type)."""
    with open(path, "rb") as f:
        elf = gate.Elf(memoryview(f.read()))
    candidates = []
    for sym in elf.symbols() or []:
        if sym.type != gate.STT_FUNC or sym.size == 0 or sym.shndx >= len(elf.sections):
            continue
        section = elf.sections[sym.shndx]
        if section.name == "__managedcode":
            candidates.append((sym, section))
    if len(candidates) != 1:
        raise ValueError(f"{len(candidates)} managed method symbols in {path}")
    sym, section = candidates[0]
    start = (sym.value & ~1)
    code = bytes(elf.contents(section)[start:start + sym.size])
    relocations = []
    for rel in elf.find(gate.SHT_REL) + elf.find(gate.SHT_RELA):
        if rel.info != section.index:
            continue
        entry = 8 if rel.type == gate.SHT_REL else 12
        data = elf.contents(rel)
        for i in range(0, len(data), entry):
            r_offset = int.from_bytes(data[i:i + 4], "little")
            if start <= r_offset < start + sym.size:
                relocations.append((r_offset - start, data[i + 4]))
    return code, sorted(relocations)


# ---- One method -----------------------------------------------------------------------

class Context:
    def __init__(self, args):
        self.args = args
        self.gate = load_gate_module(args.gate)


# How ILC reports a method that the JIT failed to compile for ARMv6, with the JIT's reason: the
# Checked JIT's first assertion, such as "Assertion failed 'NYI_ARMV6: <message>' in ...", or the
# Release JIT's result.
CODEGEN_FAILED = re.compile(r"^ILC: error IL1005: Code generation failed for method '(.*?)': (.*)$", re.M)
NYI_ARMV6 = re.compile(r"Assertion failed 'NYI_ARMV6: ([^'\n]+)'")


def ilc(ctx, row, opt, jit, workdir, checked):
    assembly = row["type"].rsplit(",", 1)[1].strip()
    os.makedirs(workdir, exist_ok=True)
    tag = "checked" if checked else "release"
    stdout_file = os.path.join(workdir, f"{tag}.jit.txt")
    hex_file = os.path.join(workdir, f"{tag}.hex")
    for path in (stdout_file, hex_file):
        if os.path.exists(path):
            os.remove(path)
    cmd = [ctx.args.ilc, os.path.join(ctx.args.corpus, assembly + ".dll"), "-o", os.path.join(workdir, f"{tag}.o"),
           "--targetos:linux", f"--targetarch:{MODES[ctx.args.mode]['targetarch']}", f"--jitpath:{jit}",
           f"-r:{ctx.args.aotsdk}/*.dll", f"-r:{ctx.args.framework}/*.dll",
           "--singlemethodtypename", row["type"], "--singlemethodname", row["method"], *OPTS[opt],
           "--codegenopt", f"JitStdOutFile={stdout_file}", "--codegenopt", "JitDisasm=*",
           "--codegenopt", "JitDisasmWithCodeBytes=1"]
    if checked:
        cmd += ["--codegenopt", "JitRawHexCode=*", "--codegenopt", f"JitRawHexCodeFile={hex_file}",
                "--codegenopt", "JitGCDump=*", "--codegenopt", "JitUnwindDump=*"]
    rc, out, err = run(cmd)
    with open(os.path.join(workdir, f"{tag}.ilc.log"), "w") as f:
        f.write(" ".join(cmd) + "\n\n" + out + err)
    text = open(stdout_file, errors="replace").read() if os.path.exists(stdout_file) else ""
    raw = open(hex_file).read().strip() if checked and os.path.exists(hex_file) else ""
    return rc, out + err, text, bytes.fromhex(raw) if raw else b""


def check_method(ctx, row, opt):
    mode = ctx.args.mode
    workdir = os.path.join(ctx.args.out, "rows", safe_name(row["id"]), opt)
    status = manifest.level_status(row["status"], opt)
    result = {"id": row["id"], "opt": opt, "mode": mode, "status": status, "errors": [], "notes": []}
    errors, notes = result["errors"], result["notes"]
    expect_compile = mode == "armv7" or status == "ok"

    rc, log, text, code = ilc(ctx, row, opt, ctx.args.jit, workdir, checked=True)
    try:
        instructions, headers = parse_disasm(text)
    except ValueError as e:
        errors.append(f"disasm: {e}")
        instructions, headers = [], []
    compiled = rc == 0 and bool(code) and len(headers) == 1
    result["compiled"] = compiled
    if not compiled:
        failures = CODEGEN_FAILED.findall(log) if mode == "armv6" else []
        nyi = NYI_ARMV6.findall(failures[0][1]) if failures else []
        reported = [line for line in log.splitlines()
                    if re.match(r"\s*(ILC: )?(Assertion failed|Error|error|Unhandled exception)", line)]
        last = [line for line in log.splitlines() if line.strip()][-1:]
        result["failure"] = f"NYI_ARMV6: {nyi[0]}" if nyi else (reported or last or [""])[0].strip()[:300]
        reason = status.removeprefix("nyi:")
        if expect_compile:
            errors.append(f"did not compile (ILC exit status {rc}): {result['failure']}")
        elif len(failures) != 1 or f".{row['method']}(" not in failures[0][0] or rc != 1:
            errors.append(f"ILC reported {len(failures)} failed methods and exited with {rc} instead of reporting "
                          f"this one and exiting with 1: {result['failure']}")
        elif not nyi:
            errors.append(f"failed without NYI_ARMV6: {failures[0][1][:300]}")
        elif nyi[0] not in manifest.NYI_MESSAGES.get(reason, ()):
            errors.append(f"failed with '{result['failure']}', which manifest.py does not list for nyi:{reason}")
        if ctx.args.release_jit:
            rrc, rlog, rtext, _ = ilc(ctx, row, opt, ctx.args.release_jit, workdir, checked=False)
            if rrc == 0 and "; Assembly listing for method" in rtext:
                errors.append("the Release JIT compiled what the Checked JIT rejected")
            elif mode == "armv6" and not expect_compile and (rrc != 1 or len(CODEGEN_FAILED.findall(rlog)) != 1):
                errors.append(f"ILC did not report the Release JIT's failure as one failed method (exit status {rrc})")
        return result
    if not expect_compile:
        errors.append(f"compiled, but the manifest expects {status}")

    name, tier = headers[0]
    result["tier"] = tier
    expected = expected_jit_signature(row["signature"])
    if jit_signature(name) != expected:
        errors.append(f"compiled {name}, expected {'an instance' if expected[2] else 'a static'} method of "
                      f"({','.join(expected[0])}) returning {expected[1]}")
    if opt == "fullopts" and "; optimized code" not in text:
        errors.append(f"-O did not produce optimized code ({tier})")
    if opt == "minopts" and "; MinOpts code" not in text:
        errors.append(f"expected MinOpts code ({tier})")
    total = re.search(r"; Total bytes of code (\d+)", text)
    if not total or int(total.group(1)) != len(code):
        errors.append(f"JitRawHexCode has {len(code)} bytes, the listing reports {total.group(1) if total else 'none'}")
    result["size"] = len(code)
    if len(code) % MODES[mode]["align"]:
        errors.append(f"code size {len(code)} is not a multiple of {MODES[mode]['align']}")

    literals, problems = literal_offsets(instructions, code) if mode == "armv6" else (set(), [])
    errors += [f"literal: {p}" for p in problems]
    result["literals"] = len(literals)
    relocations = []
    try:
        object_code, relocations = method_in_object(ctx.gate, os.path.join(workdir, "checked.o"))
        result["relocations"] = [[offset, RELOCATION_NAMES.get(kind, kind)] for offset, kind in relocations]
        if mode == "armv7":
            if not relocations and object_code != code and not resolved_in_place_thumb(code, object_code):
                errors.append("the ILC object holds other bytes than JitRawHexCode")
        elif len(object_code) != len(code):
            errors.append(f"the ILC object holds {len(object_code)} bytes, JitRawHexCode {len(code)}")
        else:
            errors += [f"relocation: {p}" for p in check_relocations(code, object_code, relocations, literals)]
        with open(os.path.join(workdir, "object.hex"), "w") as f:
            f.write(object_code.hex().upper() + "\n")
    except ValueError as e:
        errors.append(str(e))

    decoded, problems = decode(code, mode, literals)
    result["instructions"] = len(decoded)
    errors += [f"decode: {p}" for p in problems]
    if sum(len(i["bytes"]) for i in decoded) != len(code):
        errors.append(f"decoded {sum(len(i['bytes']) for i in decoded)} of {len(code)} bytes")
    if any("<unknown>" in i["text"] for i in decoded):
        errors.append("decode: <unknown> instruction")
    if decoded:
        errors += [f"reassemble: {p}" for p in reassemble(decoded, mode)]
    with open(os.path.join(workdir, "decoded.s"), "w") as f:
        f.writelines(f"{i['offset']:06x}  {i['bytes'][::-1].hex()}  {i['text']}\n" for i in decoded)

    if mode == "armv6" and not len(code) % 4:
        problem = wrap_for_gate(code, os.path.join(workdir, "gate.o"), literals, relocations)
        if problem:
            errors.append(f"wrapping for the ISA gate: {problem}")

    # Instructions the JIT prints before it fills in a relocation or a label address show
    # placeholder bytes.
    placeholders = {i["offset"] for i in instructions if re.search(r"\b(RELOC|ADDRESS)\b", i["operands"])}
    result["placeholders"] = len(placeholders)
    by_offset = {i["offset"]: i for i in decoded}
    mismatches = []
    for i in instructions:
        d = by_offset.get(i["offset"])
        actual = code[i["offset"]:i["offset"] + len(i["bytes"])]
        if i["bytes"] != actual and i["offset"] not in placeholders:
            mismatches.append(f"0x{i['offset']:x} {i['mnemonic']}: the listing shows {i['bytes'].hex()}, "
                              f"the code has {actual.hex()}")
        elif d is None or len(d["bytes"]) != len(i["bytes"]):
            mismatches.append(f"0x{i['offset']:x} {i['mnemonic']}: not an instruction of the same size in the decoded code")
        elif d.get("data") or i["mnemonic"] == ".word":
            if not d.get("data") or i["mnemonic"] != ".word":
                mismatches.append(f"0x{i['offset']:x}: JIT '{i['mnemonic']} {i['operands']}' vs '{d['text']}'")
        elif not same_mnemonic(i["mnemonic"], d["text"], mode):
            mismatches.append(f"0x{i['offset']:x} JIT '{i['mnemonic']} {i['operands']}' vs '{d['text']}'")
    if len(instructions) != len(decoded):
        mismatches.append(f"the JIT lists {len(instructions)} instructions, the decoder {len(decoded)}")
    if sum(len(i["bytes"]) for i in instructions) != len(code):
        mismatches.append(f"the JIT lists {sum(len(i['bytes']) for i in instructions)} of {len(code)} code bytes")
    errors += [f"disasm: {m}" for m in mismatches[:10]]
    if len(mismatches) > 10:
        errors.append(f"disasm: {len(mismatches) - 10} more mismatches")

    boundaries = {i["offset"] for i in decoded if not i.get("data")} | {len(code)}
    for what, offset in offsets_to_check(text):
        if offset not in boundaries or offset % MODES[mode]["align"]:
            errors.append(f"{what} offset 0x{offset:x} is not an instruction boundary")
    errors += check_cfi(text, decoded)
    if mode == "armv6":
        errors += [f"nan test: {p}" for p in check_unsigned_conversions(decoded)]

    if ctx.args.release_jit:
        rrc, rlog, rtext, _ = ilc(ctx, row, opt, ctx.args.release_jit, workdir, checked=False)
        try:
            rinstructions, rheaders = parse_disasm(rtext)
        except ValueError as e:
            errors.append(f"Release disasm: {e}")
            rinstructions, rheaders = [], []
        if rrc != 0 or len(rheaders) != 1:
            errors.append(f"the Release JIT did not compile it (ILC exit status {rrc})")
        elif [(i["offset"], i["bytes"]) for i in rinstructions] != [(i["offset"], i["bytes"]) for i in instructions]:
            errors.append("the Release JIT's code bytes differ from the Checked JIT's")
    return result


# ---- Driver ---------------------------------------------------------------------------

def run_gate(ctx, results):
    """Runs the ISA gate once over the wrapped code of every compiled method."""
    paths = {}
    for r in results:
        path = os.path.join(ctx.args.out, "rows", safe_name(r["id"]), r["opt"], "gate.o")
        if r.get("compiled") and os.path.exists(path):
            paths[path] = r
    if not paths:
        return
    report = os.path.join(ctx.args.out, "isa-gate.json")
    rc, out, err = run([sys.executable, ctx.args.gate, "--quiet", "--relocations", "armv6", "--json", report, *paths],
                       timeout=3600)
    if rc not in (0, 1) or not os.path.exists(report):
        for r in paths.values():
            r["errors"].append(f"ISA gate failed to run (exit status {rc}): {err.strip()[:200]}")
        return
    with open(report) as f:
        data = json.load(f)
    for entry in data["inputs"]:
        r = paths.get(entry["path"])
        if r is None:
            continue
        if entry.get("error"):
            r["errors"].append(f"ISA gate: {entry['error']}")
        for member in entry.get("members", []):
            for v in member["violations"][:5]:
                r["errors"].append(f"ISA gate: {v['kind']} at 0x{(v.get('offset') or 0):x}: {v.get('text') or ''}")
            if len(member["violations"]) > 5:
                r["errors"].append(f"ISA gate: {len(member['violations']) - 5} more violations")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--mode", choices=MODES, required=True)
    parser.add_argument("--jit", required=True)
    parser.add_argument("--release-jit")
    parser.add_argument("--out", required=True)
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--corpus", required=True)
    parser.add_argument("--ilc", required=True)
    parser.add_argument("--aotsdk", required=True)
    parser.add_argument("--framework", required=True)
    parser.add_argument("--gate", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts",
                                                       "armv6-isa-check.py"))
    parser.add_argument("--filter", help="only rows whose id matches this regular expression")
    parser.add_argument("--jobs", type=int, default=os.cpu_count())
    args = parser.parse_args()
    args.jit = os.path.abspath(args.jit)
    args.release_jit = os.path.abspath(args.release_jit) if args.release_jit else None
    ctx = Context(args)
    rows = [r for r in manifest.read_manifest(args.manifest) if not r["status"].startswith("skip:")]
    if args.filter:
        rows = [r for r in rows if re.search(args.filter, r["id"])]
    os.makedirs(args.out, exist_ok=True)
    tasks = [(r, opt) for r in rows for opt in OPTS]
    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        futures = [pool.submit(check_method, ctx, r, opt) for r, opt in tasks]
        for future in futures:
            results.append(future.result())
    if args.mode == "armv6":
        run_gate(ctx, results)

    summary = {"mode": args.mode, "jit": args.jit, "release_jit": args.release_jit, "rows": len(rows),
               "methods": len(results), "passed": 0, "failed": 0, "by_status": {}}
    with open(os.path.join(args.out, "results.jsonl"), "w") as f:
        for r in results:
            r["result"] = "fail" if r["errors"] else "pass"
            summary["passed" if not r["errors"] else "failed"] += 1
            key = f"{r['status'].split(':')[0]} {'compiled' if r.get('compiled') else 'failed'} {r['result']}"
            summary["by_status"][key] = summary["by_status"].get(key, 0) + 1
            f.write(json.dumps(r) + "\n")
    with open(os.path.join(args.out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    for r in results:
        if r["errors"]:
            print(f"FAIL {r['id']} {r['opt']}: " + "; ".join(r["errors"][:3]))
    for key, count in sorted(summary["by_status"].items()):
        print(f"  {count:5} {key}")
    print(f"{args.mode}: {summary['passed']} of {summary['methods']} method compilations passed; "
          f"results in {args.out}/results.jsonl")
    sys.exit(1 if summary["failed"] else 0)


if __name__ == "__main__":
    main()
