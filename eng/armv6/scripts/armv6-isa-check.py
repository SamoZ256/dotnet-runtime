#!/usr/bin/env python3
"""Checks that ARM ELF files contain only code that ARM1176JZF-S implements: A32 ARMv6KZ
with VFPv2 (D0-D15), without Thumb, NEON or any later extension.

Each PATH is a relocatable object, an ar archive of them, or a linked executable or
shared library. Exit status: 0 clean, 1 violations or an allowlist mismatch, 2 a tool or
input error. Violations, by kind:

  thumb, unclassified  Every byte of every executable section must lie in an $a or $d
                       range of the mapping symbols. $t ranges, Thumb function symbols
                       and bytes that no mapping symbol covers are violations; Thumb-1
                       is not exempt.
  alignment            Every $a range and every A32 function symbol (bit 0 clear) must
                       start at an address that is a multiple of 4, and an executable
                       section of a relocatable object that has either must be aligned
                       to 4. Otherwise the decoder reads words that straddle instructions.
  undecodable          Each word of an $a range is disassembled with llvm-mc (or $LLVM_MC)
                       for ARM1176. Words it rejects, reports as UNPREDICTABLE or decodes
                       only by ignoring bits that must be zero or one are violations.
                       Feeding raw words keeps the disassembler from enabling the
                       features named in the file's build attributes.
  armv7, vfpv3, neon   Instructions that LLVM decodes for ARM1176 although the core does
                       not implement them, such as ldrht or fixed-point vcvt.
  coprocessor          Generic coprocessor instructions other than the CP14 and CP15
                       accesses ARM1176 implements. LLVM decodes ARMv8.2 NEON (vsdot,
                       vcmla) and iWMMXt instructions as such for ARM1176.
  attribute            Build attributes of relocatable objects that ask for more than
                       ARMv6KZ, Thumb-1 and VFPv2 with VFP argument passing. lld picks
                       MOVW/MOVT thunks as soon as one input is ARMv7, whatever the
                       attributes of the output say. With --require-vfp-args, a
                       relocatable object must also declare Tag_ABI_VFP_args 1.
  relocation           Thumb, MOVW/MOVT and TLS descriptor relocations in relocatable objects.
                       --relocations armv6 allows only the relocations of the code that
                       ILC writes for ARMv6: R_ARM_NONE, R_ARM_REL32, R_ARM_CALL and
                       R_ARM_JUMP24, R_ARM_ABS32 outside executable sections and
                       R_ARM_PREL31 in .ARM.exidx sections. In an executable section,
                       R_ARM_REL32 must patch a word of a $d range, and R_ARM_CALL and
                       R_ARM_JUMP24 one of an $a range. R_ARM_CALL must patch an
                       unconditional BL or BLX: lld writes it as BL whatever the condition.
  elf-flags, textrel   Linked files must be EABI5 hard-float and free of text relocations.

Linked files are only checked with their mapping symbols: from their own symbol table,
from --symbols, or from PATH.dbg. Their build attributes are not checked, because lld
keeps those of its first input, unless --attributes-only is given. That option checks
only build attributes, ELF flags and text relocations, for files built and linked by GCC
and GNU ld, which merge the attributes of their inputs.

Each entry of an --allowlist names a file (an fnmatch pattern for the input path),
optionally an archive member, a function, a kind, optionally the instruction words, and
the exact number of violations it matches in every input whose path the pattern matches.
Matching violations are reported as allowlisted. An entry that matches another number of
violations, or none, fails the check.
"""
import argparse
import bisect
import fnmatch
import json
import os
import re
import struct
import subprocess
import sys

KINDS = ("thumb", "unclassified", "alignment", "undecodable", "armv7", "vfpv3", "neon", "coprocessor",
         "attribute", "relocation", "elf-flags", "textrel", "allowlist")

STRICT = ["-triple=armv6kz-linux-gnueabihf", "-mcpu=arm1176jzf-s",
          "-mattr=+vfp2,-thumb2,-neon,-d32,-vfp3,-vfp3d16,-vfp3d16sp,-vfp3sp,-vfp4,-fp16,-mp"]
# Only names the instructions that the ARM1176 decoder rejects.
PERMISSIVE = ["-triple=armv8.6a-linux-gnueabihf",
              "-mattr=+neon,+crypto,+crc,+fp-armv8,+mp,+virtualization,+trustzone,+fullfp16,+fp16fml,+ras,+sb,"
              "+dotprod,+i8mm,+bf16"]

EM_ARM = 40
ET_REL, ET_EXEC, ET_DYN = 1, 2, 3
SHT_SYMTAB, SHT_RELA, SHT_DYNAMIC, SHT_NOTE, SHT_NOBITS, SHT_REL = 2, 4, 6, 7, 8, 9
SHT_SYMTAB_SHNDX = 18
SHT_ARM_ATTRIBUTES = 0x70000003
SHF_EXECINSTR = 4
STT_NOTYPE, STT_FUNC, STT_GNU_IFUNC = 0, 2, 10
SHN_XINDEX = 0xffff
EF_ARM_EABIMASK, EF_ARM_EABI_VER5 = 0xff000000, 0x05000000
EF_ARM_ABI_FLOAT_SOFT, EF_ARM_ABI_FLOAT_HARD = 0x200, 0x400
DT_TEXTREL, DT_FLAGS, DF_TEXTREL = 22, 30, 4

MAPPING_SYMBOL = re.compile(r"\$([atd])(?:\..*)?")

FORBIDDEN_RELOCATIONS = {
    7: "R_ARM_THM_ABS5", 10: "R_ARM_THM_CALL", 11: "R_ARM_THM_PC8", 13: "R_ARM_TLS_DESC",
    14: "R_ARM_THM_SWI8", 16: "R_ARM_THM_XPC22", 30: "R_ARM_THM_JUMP24",
    43: "R_ARM_MOVW_ABS_NC", 44: "R_ARM_MOVT_ABS", 45: "R_ARM_MOVW_PREL_NC", 46: "R_ARM_MOVT_PREL",
    47: "R_ARM_THM_MOVW_ABS_NC", 48: "R_ARM_THM_MOVT_ABS", 49: "R_ARM_THM_MOVW_PREL_NC",
    50: "R_ARM_THM_MOVT_PREL", 51: "R_ARM_THM_JUMP19", 52: "R_ARM_THM_JUMP6",
    53: "R_ARM_THM_ALU_PREL_11_0", 54: "R_ARM_THM_PC12",
    84: "R_ARM_MOVW_BREL_NC", 85: "R_ARM_MOVT_BREL", 86: "R_ARM_MOVW_BREL",
    87: "R_ARM_THM_MOVW_BREL_NC", 88: "R_ARM_THM_MOVT_BREL", 89: "R_ARM_THM_MOVW_BREL",
    90: "R_ARM_TLS_GOTDESC", 91: "R_ARM_TLS_CALL", 92: "R_ARM_TLS_DESCSEQ", 93: "R_ARM_THM_TLS_CALL",
    102: "R_ARM_THM_JUMP11", 103: "R_ARM_THM_JUMP8", 129: "R_ARM_THM_TLS_DESCSEQ16",
    130: "R_ARM_THM_TLS_DESCSEQ32", 131: "R_ARM_THM_GOT_BREL12", 132: "R_ARM_THM_ALU_ABS_G0_NC",
    133: "R_ARM_THM_ALU_ABS_G1_NC", 134: "R_ARM_THM_ALU_ABS_G2_NC", 135: "R_ARM_THM_ALU_ABS_G3",
    136: "R_ARM_THM_BF16", 137: "R_ARM_THM_BF12", 138: "R_ARM_THM_BF18", 251: "R_ARM_THM_RPC22",
}
RELOCATION_NAMES = {
    0: "R_ARM_NONE", 1: "R_ARM_PC24", 2: "R_ARM_ABS32", 3: "R_ARM_REL32", 4: "R_ARM_LDR_PC_G0",
    5: "R_ARM_ABS16", 6: "R_ARM_ABS12", 8: "R_ARM_ABS8", 9: "R_ARM_SBREL32", 17: "R_ARM_TLS_DTPMOD32",
    18: "R_ARM_TLS_DTPOFF32", 19: "R_ARM_TLS_TPOFF32", 24: "R_ARM_GOTOFF32", 25: "R_ARM_BASE_PREL",
    26: "R_ARM_GOT_BREL", 27: "R_ARM_PLT32", 28: "R_ARM_CALL", 29: "R_ARM_JUMP24", 38: "R_ARM_TARGET1",
    40: "R_ARM_V4BX", 41: "R_ARM_TARGET2", 42: "R_ARM_PREL31", 55: "R_ARM_ABS32_NOI", 56: "R_ARM_REL32_NOI",
    57: "R_ARM_ALU_PC_G0_NC", 58: "R_ARM_ALU_PC_G0", 59: "R_ARM_ALU_PC_G1_NC", 60: "R_ARM_ALU_PC_G1",
    61: "R_ARM_ALU_PC_G2", 62: "R_ARM_LDR_PC_G1", 63: "R_ARM_LDR_PC_G2", 64: "R_ARM_LDRS_PC_G0",
    65: "R_ARM_LDRS_PC_G1", 66: "R_ARM_LDRS_PC_G2", 67: "R_ARM_LDC_PC_G0", 68: "R_ARM_LDC_PC_G1",
    69: "R_ARM_LDC_PC_G2", 94: "R_ARM_PLT32_ABS", 95: "R_ARM_GOT_ABS", 96: "R_ARM_GOT_PREL",
    97: "R_ARM_GOT_BREL12", 98: "R_ARM_GOTOFF12", 99: "R_ARM_GOTRELAX", 104: "R_ARM_TLS_GD32",
    105: "R_ARM_TLS_LDM32", 106: "R_ARM_TLS_LDO32", 107: "R_ARM_TLS_IE32", 108: "R_ARM_TLS_LE32",
    109: "R_ARM_TLS_LDO12", 110: "R_ARM_TLS_LE12", 111: "R_ARM_TLS_IE12GP", **FORBIDDEN_RELOCATIONS,
}
R_ARM_NONE, R_ARM_ABS32, R_ARM_REL32, R_ARM_CALL, R_ARM_JUMP24, R_ARM_PREL31 = 0, 2, 3, 28, 29, 42

CPU_ARCH = ("Pre-v4", "v4", "v4T", "v5T", "v5TE", "v5TEJ", "v6", "v6KZ", "v6T2", "v6K", "v7",
            "v6-M", "v6S-M", "v7E-M", "v8-A", "v8-R", "v8-M.baseline", "v8-M.mainline",
            "v8.1-A", "v8.2-A", "v8.3-A", "v8.1-M.mainline", "v9-A")
FP_ARCH = ("none", "VFPv1", "VFPv2", "VFPv3", "VFPv3-D16", "VFPv4", "VFPv4-D16", "FP-ARMv8",
           "FPv5-D16")
VFP_ARGS = ("base (soft-float)", "VFP registers", "toolchain-specific", "no floating-point arguments")


def name_of(names, value):
    return names[value] if value < len(names) else str(value)


def relocation_name(kind):
    return RELOCATION_NAMES.get(kind, f"relocation type {kind}")


# Tag, name, predicate for a violation, and a description of the value. Tag_CPU_arch
# numbers are not ordered by capability: v6K (9) follows v6T2 (8).
ATTRIBUTE_RULES = (
    (6, "Tag_CPU_arch", lambda v: v not in (0, 1, 2, 3, 4, 5, 6, 7, 9), lambda v: name_of(CPU_ARCH, v)),
    (9, "Tag_THUMB_ISA_use", lambda v: v > 1, lambda v: name_of(("none", "Thumb-1", "Thumb-2"), v)),
    (10, "Tag_FP_arch", lambda v: v > 2, lambda v: name_of(FP_ARCH, v)),
    (11, "Tag_WMMX_arch", lambda v: v != 0, str),
    (12, "Tag_Advanced_SIMD_arch", lambda v: v != 0,
     lambda v: name_of(("none", "NEONv1", "NEONv2", "ARMv8 NEON", "ARMv8.1 NEON"), v)),
    (28, "Tag_ABI_VFP_args", lambda v: v in (0, 2), lambda v: name_of(VFP_ARGS, v)),
    (36, "Tag_FP_HP_extension", lambda v: v != 0, str),
    (42, "Tag_MPextension_use", lambda v: v != 0, str),
    (44, "Tag_DIV_use", lambda v: v == 2, str),
    (68, "Tag_Virtualization_use", lambda v: v & 2, str),
)

COND = r"(?:eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le|al)?"
# ARM1176 implements the nop, yield, wfe, wfi and sev hints, which LLVM prints by name;
# it prints other hints (dbg, sevl, esb, ...) as 'hint #N' for this CPU.
ARMV7_MNEMONIC = re.compile(
    r"(?:movw|movt|dmb|dsb|isb|csdb|dbg|hint|sevl|esb|tsb|clrbhb|pli|pldw|sdiv|udiv|ubfx|sbfx|bfi"
    r"|bfc|rbit|mls|it[te]{0,3}|cbn?z|ldrht|strht|ldrsbt|ldrsht|lda(?:ex)?[bhd]?|stl(?:ex)?[bhd]?"
    r"|crc32c?[bhw]|hvc|eret|hlt|setpan)" + COND + r"|sb|ssbb|pssbb")
VFPV3_MNEMONIC = re.compile(
    r"(?:vfma|vfms|vfnma|vfnms|vcvt[btanpm]|vrint[anpmxzr]|vsel(?:eq|ge|gt|vs)|vmaxnm|vminnm"
    r"|vjcvt|vins|vmovx)" + COND)
NEON_MNEMONIC = re.compile(r"(?:veor|vorr|vorn|vand|vbic|vbsl|vbit|vbif|vswp|vmvn)" + COND
                           + r"|aes[de]|aesi?mc|sha1[chmp]|sha1su[01]|sha256(?:h2?|su[01])"
                           + r"|vsdot|vudot|vusdot|vsudot|vdot|vcmla|vcadd|vfmal|vfmsl|vsmmla|vummla"
                           + r"|vusmmla|vmmla|vfmab|vfmat")
# ARM1176 accesses CP14 (debug) with MRC, MCR, LDC and STC, and CP15 (system control) with
# MRC, MCR and MCRR; CP10 and CP11 instructions decode as VFP. LLVM decodes the other
# coprocessor instructions generically, including ARMv8.2 NEON and iWMMXt ones.
COPROCESSOR = re.compile(r"(cdp|ldc|stc|mcrr|mrrc|mcr|mrc)(2?)l?" + COND)
COPROCESSOR_ACCESS = {"mcr": ("p14", "p15"), "mrc": ("p14", "p15"), "ldc": ("p14",), "stc": ("p14",),
                      "mcrr": ("p15",)}
MSR_MRS = re.compile(r"(?:msr|mrs)" + COND)
VMOV = re.compile(r"vmov" + COND)
VCVT = re.compile(r"vcvtr?" + COND)
BANKED_REGISTER = re.compile(
    r"\b(?:r(?:8|9|1[0-4])_(?:usr|fiq)|(?:sp|lr)_(?:usr|fiq|irq|svc|abt|und|mon|hyp)|elr_hyp"
    r"|spsr_(?:fiq|irq|svc|abt|und|mon|hyp))\b", re.I)
S_REGISTER = re.compile(r"\bs(?:[0-9]|[12][0-9]|3[01])\b")
HIGH_D_REGISTER = re.compile(r"\bd(?:1[6-9]|2[0-9]|3[01])\b")
Q_REGISTER = re.compile(r"\bq(?:[0-9]|1[0-5])\b")
NEON_TYPE = re.compile(r"[iusp](?:8|16|32|64)|8|16|64|bf16")


def explicit_kind(text):
    """Returns the kind of violation for an instruction that LLVM decodes for ARM1176."""
    mnemonic, _, operands = text.partition(" ")
    base, *types = mnemonic.split(".")
    coprocessor = COPROCESSOR.fullmatch(base)
    if coprocessor:
        allowed = () if coprocessor[2] else COPROCESSOR_ACCESS.get(coprocessor[1], ())
        return None if operands.split(",")[0] in allowed else "coprocessor"
    if ARMV7_MNEMONIC.fullmatch(base) or (MSR_MRS.fullmatch(base) and BANKED_REGISTER.search(operands)):
        return "armv7"
    if NEON_MNEMONIC.fullmatch(base):
        return "neon"
    if VFPV3_MNEMONIC.fullmatch(base) or "f16" in types or "mvfr2" in operands:
        return "vfpv3"
    single = S_REGISTER.search(operands) is not None
    # VFPv3 immediate moves and fixed-point conversions; VFPv2 only compares with #0.
    if "#" in operands and (VMOV.fullmatch(base) or VCVT.fullmatch(base)):
        return "vfpv3" if single or "f64" in types else "neon"
    # VFP names integer types only in conversions, next to a floating-point type, and
    # S registers for single precision; vmov.32 to or from a D register lane is VFPv2.
    floating = any(t.startswith("f") for t in types)
    if (Q_REGISTER.search(operands) or (not floating and any(NEON_TYPE.fullmatch(t) for t in types))
            or ("32" in types and not VMOV.fullmatch(base)) or ("f32" in types and not single)):
        return "neon"
    if HIGH_D_REGISTER.search(operands):
        return "vfpv3"
    return None


class InputError(Exception):
    """An input that cannot be checked."""


class ToolError(Exception):
    """A failure that makes every result meaningless."""


class Section:
    __slots__ = ("index", "name", "type", "flags", "addr", "offset", "size", "link", "info", "align")


class Symbol:
    __slots__ = ("name", "value", "size", "type", "shndx")


class Elf:
    """An ELF32 little-endian ARM file."""

    def __init__(self, data):
        self.data = data
        if len(data) < 52 or bytes(data[:4]) != b"\x7fELF":
            raise InputError("not an ELF file")
        if data[4] != 1 or data[5] != 1:
            raise InputError("not a 32-bit little-endian ELF file")
        (self.type, machine, _, _, _, shoff, self.flags, _, _, _, shentsize, shnum,
         shstrndx) = struct.unpack_from("<HHIIIIIHHHHHH", data, 16)
        if machine != EM_ARM:
            raise InputError(f"not an ARM ELF file (e_machine {machine})")
        self.sections = []
        if shoff == 0:
            return
        if shentsize != 40:
            raise InputError(f"unexpected section header size {shentsize}")
        first = struct.unpack_from("<10I", data, shoff)
        if shnum == 0:
            shnum = first[5]
        if shstrndx == SHN_XINDEX:
            shstrndx = first[6]
        if shoff + 40 * shnum > len(data):
            raise InputError("section headers extend past the end of the file")
        for index in range(shnum):
            s = Section()
            (name, s.type, s.flags, s.addr, s.offset, s.size, s.link, s.info, s.align,
             _) = struct.unpack_from("<10I", data, shoff + 40 * index)
            s.index, s.name = index, name
            self.sections.append(s)
        names = bytes(self.contents(self.sections[shstrndx])) if shstrndx < shnum else b""
        for s in self.sections:
            s.name = c_string(names, s.name)

    def contents(self, section):
        if section.type == SHT_NOBITS:
            return memoryview(b"")
        if section.offset + section.size > len(self.data):
            raise InputError(f"section {section.name or section.index} extends past the end of the file")
        return self.data[section.offset:section.offset + section.size]

    def find(self, section_type):
        return [s for s in self.sections if s.type == section_type]

    def symbols(self):
        """Returns the .symtab entries, or None if there is no symbol table."""
        if not hasattr(self, "_symbols"):
            self._symbols = self._read_symbols()
        return self._symbols

    def _read_symbols(self):
        tables = self.find(SHT_SYMTAB)
        if not tables:
            return None
        table = tables[0]
        if table.link >= len(self.sections):
            raise InputError("symbol table without string table")
        names = bytes(self.contents(self.sections[table.link]))
        raw = self.contents(table)
        extended = next((s for s in self.find(SHT_SYMTAB_SHNDX) if s.link == table.index), None)
        if extended is not None:
            table_bytes = bytes(self.contents(extended))
            xindex = struct.unpack(f"<{len(table_bytes) // 4}I", table_bytes[:len(table_bytes) // 4 * 4])
        result = []
        entries = struct.iter_unpack("<IIIBBH", raw[:len(raw) // 16 * 16])
        for i, (name, value, size, info, _, shndx) in enumerate(entries):
            if shndx == SHN_XINDEX and extended is not None and i < len(xindex):
                shndx = xindex[i]
            sym = Symbol()
            sym.name, sym.value, sym.size, sym.type, sym.shndx = c_string(names, name), value, size, info & 15, shndx
            result.append(sym)
        return result

    def build_id(self):
        for s in self.find(SHT_NOTE):
            if s.name == ".note.gnu.build-id":
                return bytes(self.contents(s))
        return None


def c_string(table, offset):
    end = table.find(b"\0", offset)
    return table[offset:end if end >= 0 else len(table)].decode("utf-8", "replace")


def uleb128(data, pos):
    value = shift = 0
    while True:
        byte = data[pos]
        pos += 1
        value |= (byte & 0x7f) << shift
        shift += 7
        if byte < 0x80:
            return value, pos


def attribute_sets(blob):
    """Yields the "aeabi" build attributes of each scope (file, section, symbol) as a dict."""
    if not blob:
        return
    if blob[0] != ord("A"):
        raise InputError("unknown .ARM.attributes format")
    pos = 1
    while pos < len(blob):
        (length,) = struct.unpack_from("<I", blob, pos)
        end = pos + length
        if length < 5 or end > len(blob):
            raise InputError("malformed .ARM.attributes section")
        vendor_end = blob.index(b"\0", pos + 4, end)
        vendor = blob[pos + 4:vendor_end]
        sub = vendor_end + 1
        pos = end
        if vendor != b"aeabi":
            continue
        while sub < end:
            start = sub
            scope, sub = uleb128(blob, sub)
            (size,) = struct.unpack_from("<I", blob, sub)
            sub += 4
            sub_end = start + size
            if size < 5 or sub_end > end:
                raise InputError("malformed .ARM.attributes subsection")
            if scope != 1:
                while True:
                    number, sub = uleb128(blob, sub)
                    if number == 0:
                        break
            values = {}
            while sub < sub_end:
                tag, sub = uleb128(blob, sub)
                if tag in (4, 5, 67) or (tag > 32 and tag % 2 == 1):
                    sub = blob.index(b"\0", sub, sub_end) + 1
                elif tag == 32:
                    values[tag], sub = uleb128(blob, sub)
                    sub = blob.index(b"\0", sub, sub_end) + 1
                else:
                    values[tag], sub = uleb128(blob, sub)
            yield values
            sub = sub_end


def archive_members(data):
    """Yields (name, position, contents) for each member of a GNU or BSD ar archive. Member
    names are not unique, so members are identified by their position, counted from 1."""
    if bytes(data[:8]) == b"!<thin>\n":
        raise InputError("thin archives are not supported")
    pos, names, position = 8, b"", 0
    while pos < len(data):
        header = bytes(data[pos:pos + 60])
        if len(header) < 60 or header[58:60] != b"`\n":
            raise InputError(f"malformed archive member header at offset {pos}")
        raw = header[:16].decode("latin-1").rstrip(" ")
        try:
            size = int(header[48:58].decode("latin-1").strip())
        except ValueError:
            raise InputError(f"malformed archive member size at offset {pos}") from None
        start, end = pos + 60, pos + 60 + size
        if end > len(data):
            raise InputError(f"archive member at offset {pos} extends past the end of the file")
        body = data[start:end]
        pos = end + (end & 1)
        if raw in ("/", "/SYM64/", "__.SYMDEF", "__.SYMDEF SORTED"):
            continue
        if raw == "//":
            names = bytes(body)
            continue
        if raw.startswith("#1/"):
            length = int(raw[3:])
            name, body = bytes(body[:length]).rstrip(b"\0").decode("utf-8", "replace"), body[length:]
            if name in ("__.SYMDEF", "__.SYMDEF SORTED"):
                continue
        elif raw[:1] == "/" and raw[1:].isdigit():
            offset = int(raw[1:])
            stop = names.find(b"/\n", offset)
            if offset >= len(names) or stop < 0:
                raise InputError(f"bad long member name reference {raw}")
            name = names[offset:stop].decode("utf-8", "replace")
        else:
            name = raw[:-1] if raw.endswith("/") else raw
        position += 1
        yield name, position, body


class Unit:
    """The violations found in one object, archive member or linked file."""

    def __init__(self, path, member=None, index=None):
        self.path, self.member, self.index = path, member, index
        self.violations = []
        self.words = 0
        # Set by check_code until report_words has added the decoded violations.
        self.code, self.linked, self.code_first, self.pending = None, False, 0, []

    def add(self, kind, text, section=None, offset=None, address=None, function=None, word=None):
        name, delta = function if function else (None, None)
        self.violations.append({
            "file": self.path, "member": self.member, "index": self.index, "section": section,
            "offset": offset, "address": address, "function": name, "function_offset": delta,
            "kind": kind, "word": word, "text": text})


class CodeSection:
    """An executable section with its mapping ranges and function symbols."""

    def __init__(self, section, contents):
        self.section, self.contents = section, contents
        self.marks = {}
        self.thumb_functions = []
        self.arm_functions = []
        self.sized = []
        self.labels = []

    def finish(self):
        self.sized.sort()
        self.sized_starts = [start for start, _, _ in self.sized]
        # Function symbols sort after other labels at the same address, and win.
        self.labels.sort(key=lambda label: (label[0], label[1]))
        self.label_starts = [start for start, _, _ in self.labels]
        self.mark_starts = sorted(self.marks)

    def mapping(self, offset):
        """Returns the kind of the mapping range that contains offset ("a", "d", "t"), or None."""
        i = bisect.bisect_right(self.mark_starts, offset) - 1
        return self.marks[self.mark_starts[i]] if i >= 0 else None

    def function(self, offset):
        """Returns the (name, offset) of the function that contains offset."""
        i = bisect.bisect_right(self.sized_starts, offset) - 1
        if i >= 0 and offset < self.sized[i][1]:
            return self.sized[i][2], offset - self.sized[i][0]
        i = bisect.bisect_right(self.label_starts, offset) - 1
        if i >= 0:
            return self.labels[i][2], offset - self.labels[i][0]
        return None

    def ranges(self):
        """Returns (start, end, kind) for each mapping range; kind None for unmapped bytes."""
        points = sorted(self.marks.items())
        size = self.section.size
        result = []
        if not points or points[0][0] > 0:
            result.append((0, points[0][0] if points else size, None))
        for i, (start, kind) in enumerate(points):
            end = points[i + 1][0] if i + 1 < len(points) else size
            result.append((start, end, kind))
        return result


def code_sections(elf, symbol_elf):
    """Returns the executable sections of elf with the symbols of symbol_elf placed in them."""
    linked = elf.type != ET_REL
    code = {s.index: CodeSection(s, elf.contents(s)) for s in elf.sections
            if s.flags & SHF_EXECINSTR and s.type != SHT_NOBITS and s.size}
    if symbol_elf is elf:
        placement = code
    else:
        by_name = {c.section.name: c for c in code.values()}
        placement = {}
        for s in symbol_elf.sections:
            c = by_name.get(s.name)
            if c is not None and s.flags & SHF_EXECINSTR:
                if s.addr != c.section.addr or s.size != c.section.size:
                    raise InputError(f"symbol file does not match: section {s.name} differs")
                placement[s.index] = c
        missing = set(by_name) - {c.section.name for c in placement.values()}
        if missing:
            raise InputError(f"symbol file lacks section {sorted(missing)[0]}")
    for sym in symbol_elf.symbols() or ():
        c = placement.get(sym.shndx)
        if c is None:
            continue
        value = sym.value - c.section.addr if linked else sym.value
        mapping = MAPPING_SYMBOL.fullmatch(sym.name) if sym.type == STT_NOTYPE else None
        if mapping:
            if 0 <= value < c.section.size:
                # Later symbols win when several mark the same offset.
                c.marks[value] = mapping[1]
        elif sym.type in (STT_FUNC, STT_GNU_IFUNC):
            start = value & ~1
            if value & 1:
                c.thumb_functions.append((start, sym.name))
            else:
                c.arm_functions.append((start, sym.name))
            if sym.size:
                c.sized.append((start, start + sym.size, sym.name))
            c.labels.append((start, 1, sym.name))
        elif sym.type == STT_NOTYPE and sym.name and not sym.name.startswith(".L"):
            c.labels.append((value, 0, sym.name))
    for c in code.values():
        c.finish()
    return code


def check_code(unit, code, linked):
    """Checks the mapping ranges and queues the words of $a ranges for decoding."""
    unit.code, unit.linked, unit.code_first = code, linked, len(unit.violations)
    for c in code.values():
        s, data = c.section, c.contents
        thumb = []
        a32 = bool(c.arm_functions)
        for start, end, kind in c.ranges():
            if end <= start or kind == "d":
                continue
            where = dict(section=s.name, offset=start, address=s.addr + start if linked else None,
                         function=c.function(start))
            if kind is None:
                unit.add("unclassified", f"{end - start} bytes not covered by a mapping symbol", **where)
            elif kind == "t":
                thumb.append((start, end))
                halfword = f"{struct.unpack_from('<H', data, start)[0]:04x}" if end - start >= 2 else None
                unit.add("thumb", f"Thumb code, {end - start} bytes", word=halfword, **where)
            else:
                a32 = True
                if (s.addr + start) % 4:
                    unit.add("alignment", "$a range not aligned to 4 bytes", **where)
                count = (end - start) // 4
                words = struct.unpack_from(f"<{count}I", data, start)
                unit.words += count
                unit.pending.append((c, start, words))
                if (end - start) % 4:
                    tail = start + 4 * count
                    where.update(offset=tail, address=s.addr + tail if linked else None, function=c.function(tail))
                    unit.add("undecodable", f"truncated instruction ({end - tail} bytes)", **where)
        for start, name in c.thumb_functions:
            if not any(lo <= start < hi for lo, hi in thumb):
                unit.add("thumb", f"Thumb function symbol {name}", section=s.name, offset=start,
                         address=s.addr + start if linked else None, function=(name, 0))
        for start, name in c.arm_functions:
            if (s.addr + start) % 4:
                unit.add("alignment", f"A32 function symbol {name} not aligned to 4 bytes", section=s.name,
                         offset=start, address=s.addr + start if linked else None, function=(name, 0))
        # Offsets in a relocatable object keep their alignment only in a section aligned to 4.
        if a32 and not linked and s.align < 4:
            unit.add("alignment", f"section aligned to {s.align} bytes holds A32 code", section=s.name, offset=0)


def report_words(unit, verdicts):
    if unit.code is None:
        return
    for c, start, words in unit.pending:
        for i, word in enumerate(words):
            verdict = verdicts[word]
            if verdict is not None:
                offset = start + 4 * i
                unit.add(verdict[0], verdict[1], section=c.section.name, offset=offset,
                         address=c.section.addr + offset if unit.linked else None,
                         function=c.function(offset), word=f"{word:08x}")
    order = {c.section.name: i for i, c in enumerate(unit.code.values())}
    first = unit.code_first
    unit.violations[first:] = sorted(unit.violations[first:], key=lambda v: (order[v["section"]], v["offset"]))
    unit.code, unit.pending = None, []


def check_attributes(unit, elf, require_vfp_args=False):
    vfp_args = set()
    for s in elf.find(SHT_ARM_ATTRIBUTES):
        blob = bytes(elf.contents(s))
        try:
            sets = list(attribute_sets(blob))
        except (IndexError, ValueError, struct.error):
            raise InputError("malformed .ARM.attributes section") from None
        for values in sets:
            for tag, name, bad, describe in ATTRIBUTE_RULES:
                if tag in values and bad(values[tag]):
                    unit.add("attribute", f"{name}: {describe(values[tag])}", section=s.name)
            if 28 in values:
                vfp_args.add(values[28])
    if not require_vfp_args:
        return
    if not vfp_args:
        unit.add("attribute", "Tag_ABI_VFP_args: not declared, VFP registers required")
    # ATTRIBUTE_RULES has flagged 0 and 2.
    for value in sorted(vfp_args - {0, 1, 2}):
        unit.add("attribute", f"Tag_ABI_VFP_args: {name_of(VFP_ARGS, value)}, VFP registers required")


def armv6_relocation_problem(kind, target, code, offset):
    """Returns why --relocations armv6 rejects a relocation in the section target, or None."""
    if kind not in (R_ARM_NONE, R_ARM_ABS32, R_ARM_REL32, R_ARM_PREL31, R_ARM_CALL, R_ARM_JUMP24):
        return "not a relocation of ARMv6 code"
    if kind == R_ARM_ABS32 and target.flags & SHF_EXECINSTR:
        return "absolute address in an executable section"
    if kind == R_ARM_PREL31 and not target.name.startswith(".ARM.exidx"):
        return "outside .ARM.exidx"
    if code is not None and kind != R_ARM_NONE:
        want = "d" if kind == R_ARM_REL32 else "a"
        if code.mapping(offset) != want or code.mapping(offset + 3) != want:
            return "a word outside $d ranges" if want == "d" else "an instruction outside $a ranges"
        if kind == R_ARM_CALL and struct.unpack_from("<I", code.contents, offset)[0] >> 28 < 14:
            return "a conditional instruction"
    return None


def check_relocations(unit, elf, code, policy=None):
    symbols = elf.symbols() or []
    for s in elf.find(SHT_REL) + elf.find(SHT_RELA):
        if s.info >= len(elf.sections):
            continue
        target = elf.sections[s.info]
        entry = 8 if s.type == SHT_REL else 12
        raw = elf.contents(s)
        layout = "<II" if s.type == SHT_REL else "<IIi"
        c = code.get(target.index)
        for fields in struct.iter_unpack(layout, raw[:len(raw) // entry * entry]):
            kind, offset = fields[1] & 0xff, fields[0]
            name = FORBIDDEN_RELOCATIONS.get(kind)
            problem = None
            if name is None:
                if policy != "armv6":
                    continue
                problem = armv6_relocation_problem(kind, target, c, offset)
                if problem is None:
                    continue
                name = relocation_name(kind)
            index = fields[1] >> 8
            symbol = symbols[index].name if index < len(symbols) else ""
            word = None
            if c is not None and offset + 4 <= len(c.contents):
                word = f"{struct.unpack_from('<I', c.contents, offset)[0]:08x}"
            text = f"{name} {symbol}".rstrip() + (f": {problem}" if problem else "")
            unit.add("relocation", text, section=target.name, offset=offset,
                     function=c.function(offset) if c is not None else None, word=word)


def check_linked_flags(unit, elf):
    if elf.flags & EF_ARM_EABIMASK != EF_ARM_EABI_VER5:
        unit.add("elf-flags", f"e_flags {elf.flags:#010x}: not EABI version 5")
    if not elf.flags & EF_ARM_ABI_FLOAT_HARD or elf.flags & EF_ARM_ABI_FLOAT_SOFT:
        unit.add("elf-flags", f"e_flags {elf.flags:#010x}: not hard-float")
    for s in elf.find(SHT_DYNAMIC):
        raw = elf.contents(s)
        for tag, value in struct.iter_unpack("<iI", raw[:len(raw) // 8 * 8]):
            if tag == 0:
                break
            if tag == DT_TEXTREL or (tag == DT_FLAGS and value & DF_TEXTREL):
                unit.add("textrel", "text relocations (DT_TEXTREL)", section=s.name)
                break


class Decoder:
    """Classifies A32 instruction words, each word once."""

    DIAGNOSTIC = re.compile(r"^<stdin>:(\d+):(\d+): (?:warning|error): (.*)$", re.M)
    INSTRUCTION = re.compile(r"^\t(.*?)\s*@ encoding: \[(0x[0-9a-f]{2}(?:,0x[0-9a-f]{2}){3})\]$", re.M)
    STATUS = {"invalid instruction encoding": "invalid", "potentially undefined instruction encoding": "unpredictable"}

    def __init__(self, tool):
        self.tool = tool
        self.verdicts = {}

    def run(self, options, words):
        """Returns {word: (status, text, encoding)} with status "ok", "unpredictable" or
        "invalid", and the encoding of the instruction that llvm-mc printed."""
        source = "".join(f"0x{w & 0xff:02x} 0x{w >> 8 & 0xff:02x} 0x{w >> 16 & 0xff:02x} 0x{w >> 24:02x}\n"
                         for w in words)
        command = [self.tool, "--disassemble", "--show-encoding", *options]
        try:
            result = subprocess.run(command, input=source, capture_output=True, text=True)
        except OSError as e:
            raise ToolError(f"cannot run {self.tool}: {e.strerror}") from None
        if result.returncode != 0:
            detail = f": {result.stderr.strip()[:300]}" if result.stderr.strip() else ""
            raise ToolError(f"{self.tool} failed with exit status {result.returncode}{detail}")
        status = {}
        for m in self.DIAGNOSTIC.finditer(result.stderr):
            line, column = int(m[1]), int(m[2])
            if column != 1 or not 1 <= line <= len(words) or m[3] not in self.STATUS:
                raise ToolError(f"unexpected {self.tool} diagnostic: {m[0]}")
            status[line - 1] = self.STATUS[m[3]]
        decoded = self.INSTRUCTION.finditer(result.stdout)
        verdicts = {}
        for i, word in enumerate(words):
            if status.get(i) == "invalid":
                verdicts[word] = ("invalid", None, None)
                continue
            m = next(decoded, None)
            if m is None:
                raise ToolError(f"{self.tool} printed fewer instructions than it was given")
            encoding = int.from_bytes(bytes(int(b, 16) for b in m[2].split(",")), "little")
            verdicts[word] = (status.get(i, "ok"), " ".join(m[1].split()), encoding)
        if next(decoded, None) is not None:
            raise ToolError(f"{self.tool} printed more instructions than it was given")
        return verdicts

    def decode(self, words):
        new = sorted(set(words).difference(self.verdicts))
        if not new:
            return
        strict = self.run(STRICT, new)
        rejected = [w for w in new if strict[w][0] == "invalid"]
        names = self.run(PERMISSIVE, rejected) if rejected else {}
        for word in new:
            status, text, encoding = strict[word]
            if status == "invalid":
                self.verdicts[word] = ("undecodable", names[word][1] or "<unknown>")
            elif encoding != word:
                # LLVM decodes some words by ignoring bits that must be zero or one, not
                # always with a warning, and prints the encoding with those bits corrected.
                # This also makes output that drifts out of step with its input fail.
                self.verdicts[word] = ("undecodable", f"{text} (UNPREDICTABLE, encoded as {encoding:08x})")
            elif status == "unpredictable":
                self.verdicts[word] = ("undecodable", f"{text} (UNPREDICTABLE)")
            else:
                kind = explicit_kind(text)
                self.verdicts[word] = (kind, text) if kind else None


def load_symbol_file(path, elf):
    try:
        with open(path, "rb") as f:
            companion = Elf(memoryview(f.read()))
    except OSError as e:
        raise InputError(f"cannot read symbol file {path}: {e.strerror}") from None
    except InputError as e:
        raise InputError(f"symbol file {path}: {e}") from None
    if companion.symbols() is None:
        raise InputError(f"symbol file {path} has no symbol table")
    ids = elf.build_id(), companion.build_id()
    if None not in ids and ids[0] != ids[1]:
        raise InputError(f"symbol file {path} has a different build ID")
    return companion


def check_input(path, args, decoder):
    """Returns the report for one input path and its units."""
    report = {"path": path, "kind": None, "members": [], "error": None}
    units = []
    try:
        try:
            with open(path, "rb") as f:
                data = memoryview(f.read())
        except OSError as e:
            raise InputError(e.strerror) from None
        if bytes(data[:8]) in (b"!<arch>\n", b"!<thin>\n"):
            report["kind"] = "archive"
        else:
            elf = Elf(data)
            if elf.type not in (ET_REL, ET_EXEC, ET_DYN):
                raise InputError(f"unsupported ELF type {elf.type}")
            report["kind"] = "object" if elf.type == ET_REL else "linked"
        if args.symbols and report["kind"] != "linked":
            raise InputError("--symbols applies only to a linked file")
        if report["kind"] == "archive":
            for name, position, body in archive_members(data):
                unit = Unit(path, name, position)
                try:
                    elf = Elf(body)
                except InputError as e:
                    raise InputError(f"member {name}#{position}: {e}") from None
                if elf.type != ET_REL:
                    raise InputError(f"member {name}#{position} is not a relocatable object")
                check_relocatable(unit, elf, args)
                units.append(unit)
        else:
            unit = Unit(path)
            if report["kind"] == "object":
                check_relocatable(unit, elf, args)
            else:
                check_linked(unit, elf, path, args)
            units.append(unit)
        decoder.decode(w for unit in units for _, _, words in unit.pending for w in words)
        for unit in units:
            report_words(unit, decoder.verdicts)
    except InputError as e:
        report["error"] = str(e)
        units = []
    except (struct.error, IndexError, ValueError, UnicodeError) as e:
        report["error"] = f"malformed input ({type(e).__name__}: {e})"
        units = []
    return report, units


def check_relocatable(unit, elf, args):
    check_attributes(unit, elf, args.require_vfp_args)
    if args.attributes_only:
        return
    code = code_sections(elf, elf)
    check_relocations(unit, elf, code, args.relocations)
    check_code(unit, code, linked=False)


def check_linked(unit, elf, path, args):
    check_linked_flags(unit, elf)
    if args.attributes_only:
        check_attributes(unit, elf)
        return
    if not any(s.flags & SHF_EXECINSTR and s.type != SHT_NOBITS and s.size for s in elf.sections):
        raise InputError("no code to check (a separate debug file?)")
    if args.symbols:
        symbol_elf = load_symbol_file(args.symbols, elf)
    elif elf.symbols() is not None:
        symbol_elf = elf
    elif os.path.isfile(path + ".dbg"):
        symbol_elf = load_symbol_file(path + ".dbg", elf)
    else:
        raise InputError("stripped: pass its symbol file with --symbols or as PATH.dbg, or use --attributes-only")
    check_code(unit, code_sections(elf, symbol_elf), linked=True)


ENTRY_KEYS = {"file": str, "member": str, "function": str, "kind": str, "words": list, "count": int,
              "justification": str, "reference": str}


def load_allowlist(path):
    try:
        with open(path, encoding="utf-8") as f:
            entries = json.load(f)["entries"]
    except OSError as e:
        raise ToolError(f"cannot read allowlist {path}: {e.strerror}") from None
    except (ValueError, KeyError, TypeError) as e:
        raise ToolError(f"allowlist {path}: {e}") from None
    for i, entry in enumerate(entries):
        problem = None
        if not isinstance(entry, dict):
            problem = "not an object"
        elif set(entry) - set(ENTRY_KEYS):
            problem = f"unknown keys {sorted(set(entry) - set(ENTRY_KEYS))}"
        elif {"file", "function", "kind", "count", "justification", "reference"} - set(entry):
            problem = "file, function, kind, count, justification and reference are required"
        elif any(not isinstance(v, ENTRY_KEYS[k]) or isinstance(v, bool) for k, v in entry.items()):
            problem = "wrong value type"
        elif entry["kind"] not in KINDS[:-1]:
            problem = f"unknown kind {entry['kind']}"
        elif entry["count"] < 1:
            problem = "count must be at least 1"
        elif not all(isinstance(w, str) and re.fullmatch(r"[0-9a-f]{8}", w) for w in entry.get("words", [])):
            problem = "words must be 8-digit lower-case hex strings"
        if problem:
            raise ToolError(f"allowlist {path}: entry {i}: {problem}")
    return entries


def matches(entry, violation):
    return (fnmatch.fnmatchcase(violation["file"], entry["file"])
            and entry.get("member", violation["member"]) == violation["member"]
            and entry["function"] == violation["function"] and entry["kind"] == violation["kind"]
            and ("words" not in entry or violation["word"] in entry["words"]))


def apply_allowlist(entries, reports, units):
    """Moves allowlisted violations out of their units. Returns them and the entries whose
    match count differs from their count for some input path."""
    allowlisted = []
    found = {}
    for unit in units:
        kept = []
        for v in unit.violations:
            entry = next((i for i, e in enumerate(entries) if matches(e, v)), None)
            if entry is None:
                kept.append(v)
            else:
                allowlisted.append(dict(v, entry=entry))
                found[entry, v["file"]] = found.get((entry, v["file"]), 0) + 1
        unit.violations = kept
    problems = []
    for i, entry in enumerate(entries):
        for report in reports:
            if report["error"] or not fnmatch.fnmatchcase(report["path"], entry["file"]):
                continue
            n = found.get((i, report["path"]), 0)
            if n != entry["count"]:
                problems.append({
                    "entry": i, "file": entry["file"], "member": entry.get("member"),
                    "function": entry["function"], "kind": entry["kind"], "input": report["path"],
                    "expected": entry["count"], "found": n,
                    "message": "stale entry, nothing matched" if n == 0 else "match count differs"})
    return allowlisted, problems


def counts(violations):
    result = {}
    for v in violations:
        result[v["kind"]] = result.get(v["kind"], 0) + 1
    return dict(sorted(result.items(), key=lambda item: KINDS.index(item[0])))


def describe_counts(by_kind):
    return ", ".join(f"{kind} {n}" for kind, n in by_kind.items())


def describe(v):
    place = v["file"] + (f"({v['member']}#{v['index']})" if v["member"] is not None else "")
    if v["section"]:
        place += f": {v['section']}"
        if v["address"] is not None:
            place += f" {v['address']:#x}"
        elif v["offset"] is not None:
            place += f"+{v['offset']:#x}"
    if v["function"]:
        place += f" <{v['function']}+{v['function_offset']:#x}>"
    detail = " ".join(x for x in (v["word"], v["text"]) if x)
    return f"{place}: {v['kind']}: {detail}"


def error(message):
    # Keeps the order of both streams when they go to the same log.
    try:
        sys.stdout.flush()
    except OSError:
        pass
    print(f"ERROR: {message}", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                     formatter_class=argparse.RawDescriptionHelpFormatter,
                                     epilog=__doc__.split("\n\n", 1)[1])
    parser.add_argument("paths", nargs="+", metavar="PATH")
    parser.add_argument("--json", metavar="FILE", help="write a machine-readable report")
    parser.add_argument("--allowlist", metavar="FILE", help="JSON file of known violations")
    parser.add_argument("--symbols", metavar="ELF", help="symbol file of a single stripped linked PATH")
    parser.add_argument("--attributes-only", action="store_true",
                        help="check only build attributes, ELF flags and text relocations")
    parser.add_argument("--relocations", choices=("armv6",),
                        help="allow only the relocations of ARMv6 code in relocatable objects")
    parser.add_argument("--require-vfp-args", action="store_true",
                        help="require relocatable objects to declare VFP argument passing")
    parser.add_argument("--quiet", action="store_true", help="print only the summary")
    args = parser.parse_args()
    if args.symbols and len(args.paths) != 1:
        parser.error("--symbols applies to a single PATH")

    entries = load_allowlist(args.allowlist) if args.allowlist else []
    decoder = Decoder(os.environ.get("LLVM_MC", "llvm-mc"))
    reports, all_units = [], []
    for path in args.paths:
        report, units = check_input(path, args, decoder)
        report["units"] = units
        reports.append(report)
        all_units += units
    before = {id(u): len(u.violations) for u in all_units}
    allowlisted, problems = apply_allowlist(entries, reports, all_units)

    for report in reports:
        report["members"] = [{
            "name": u.member, "index": u.index, "words": u.words, "counts": counts(u.violations),
            "allowlisted": before[id(u)] - len(u.violations), "violations": u.violations}
            for u in report.pop("units")]
    violations = [v for u in all_units for v in u.violations]
    totals = counts(violations)
    if problems:
        totals["allowlist"] = len(problems)
    errors = [r for r in reports if r["error"]]

    if args.json:
        try:
            with open(args.json, "w", encoding="utf-8") as f:
                json.dump({"tool": "armv6-isa-check", "decoder": [decoder.tool, *STRICT], "inputs": reports,
                           "allowlisted": allowlisted, "allowlist_problems": problems, "totals": totals,
                           "errors": len(errors)}, f, indent=1)
                f.write("\n")
        except OSError as e:
            raise ToolError(f"cannot write {args.json}: {e.strerror}") from None

    if not args.quiet:
        for v in violations:
            print(describe(v))
    for report in reports:
        if report["error"]:
            error(f"{report['path']}: {report['error']}")
            continue
        members = report["members"]
        found = [v for m in members for v in m["violations"]]
        line = f"{len(found)} violations ({describe_counts(counts(found))})" if found else "clean"
        extra = []
        if report["kind"] == "archive":
            extra.append(f"{len(members)} members")
        extra.append(f"{sum(m['words'] for m in members)} A32 words")
        allowed = sum(m["allowlisted"] for m in members)
        if allowed:
            extra.append(f"{allowed} allowlisted")
        print(f"{report['path']}: {line}; {', '.join(extra)}")
        if report["kind"] == "archive" and not args.quiet:
            for m in members:
                if m["violations"]:
                    print(f"  {m['name']}#{m['index']}: {describe_counts(m['counts'])}")
    for p in problems:
        print(f"{p['input']}: allowlist entry {p['entry']} ({p['function']}, {p['kind']}): "
              f"{p['message']}: expected {p['expected']}, found {p['found']}")
    if errors:
        error(f"{len(errors)} of {len(reports)} inputs could not be checked")
        return 2
    if violations or problems:
        print(f"FAIL: {len(violations)} violations, {len(problems)} allowlist problems ({describe_counts(totals)})")
        return 1
    print(f"PASS: {len(reports)} inputs, {len(allowlisted)} allowlisted violations")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ToolError as e:
        error(e)
        sys.exit(2)
    except BrokenPipeError:
        sys.exit(2)
    except Exception as e:
        error(f"internal error: {type(e).__name__}: {e}")
        sys.exit(2)
