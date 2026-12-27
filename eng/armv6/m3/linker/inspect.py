#!/usr/bin/env python3
"""Prints what the linker-conformance checks need to know about an ARM ELF file, one
tab-separated line per item:

  relocations OBJECT   each relocation of an executable section: its place (the label
                       at or before it, plus an offset), its type and its symbol
  branches FILE LABEL  the A32 branch at each LABEL of a linked file: its word, mnemonic,
                       target (a symbol at the target address, or section+offset) and
                       target address
  veneers FILE         each branch veneer that the linker added to a linked file (lld
                       thunks, GNU ld stubs): its name, address, words and, for the A32
                       position-independent forms, its target
"""
import importlib.util
import os
import re
import struct
import sys

CONDITIONS = ("eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "")
VENEER = re.compile(r"__\w+Thunk_\w+|__\w+_veneer|__\w+_from_(?:thumb|arm)")
STT_SECTION, STT_FILE, SHF_ALLOC = 3, 4, 2


def load_gate():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "scripts", "armv6-isa-check.py")
    spec = importlib.util.spec_from_file_location("armv6_isa_check", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


gate = load_gate()


def signed(value):
    return value - (1 << 32) if value >> 31 else value


def place(name, delta):
    return f"{name}+{delta:#x}" if delta else name


class File:
    def __init__(self, path):
        with open(path, "rb") as f:
            self.elf = gate.Elf(memoryview(f.read()))
        # Labels and functions, without mapping, section and file symbols.
        self.symbols = [s for s in self.elf.symbols() or [] if s.name and not s.name.startswith("$")
                        and s.type not in (STT_SECTION, STT_FILE)]

    def section_at(self, address):
        for s in self.elf.sections:
            if s.flags & SHF_ALLOC and s.type != gate.SHT_NOBITS and s.addr <= address < s.addr + s.size:
                return s
        raise SystemExit(f"no section holds {address:#x}")

    def word(self, address):
        s = self.section_at(address)
        return struct.unpack_from("<I", self.elf.contents(s), address - s.addr)[0]

    def symbol(self, name):
        found = [s for s in self.symbols if s.name == name]
        if len(found) != 1:
            raise SystemExit(f"{len(found)} symbols named {name}")
        return found[0]

    def name_at(self, address):
        """A symbol at address, preferring functions and names without an underscore, or
        section+offset."""
        found = [s for s in self.symbols if s.value & ~1 == address and s.shndx != 0]
        if found:
            return max(found, key=lambda s: (s.type == gate.STT_FUNC, not s.name.startswith("_"))).name
        s = self.section_at(address)
        return place(s.name, address - s.addr)


def relocations(path):
    f = File(path)
    elf = f.elf
    every = elf.symbols()
    for s in elf.find(gate.SHT_REL) + elf.find(gate.SHT_RELA):
        target = elf.sections[s.info]
        if not target.flags & gate.SHF_EXECINSTR:
            continue
        labels = sorted((sym.value & ~1, sym.name) for sym in f.symbols if sym.shndx == target.index)
        entry = 8 if s.type == gate.SHT_REL else 12
        raw = elf.contents(s)
        for fields in struct.iter_unpack("<II" if entry == 8 else "<IIi", raw[:len(raw) // entry * entry]):
            offset, info = fields[0], fields[1]
            before = [label for label in labels if label[0] <= offset]
            where = place(before[-1][1], offset - before[-1][0]) if before else place(target.name, offset)
            symbol = every[info >> 8]
            name = symbol.name or elf.sections[symbol.shndx].name
            print(f"{where}\t{gate.relocation_name(info & 0xff)}\t{name}")


def branches(path, labels):
    f = File(path)
    for label in labels:
        address = f.symbol(label).value
        word = f.word(address)
        if word >> 25 & 7 != 5:
            print(f"{label}\t{word:08x}\tnot a branch\t-\t-")
            continue
        target = address + 8 + (signed((word & 0xffffff) << 8) >> 6)
        if word >> 28 == 15:
            mnemonic, target = "blx", target + (word >> 23 & 2)
        else:
            mnemonic = ("bl" if word >> 24 & 1 else "b") + CONDITIONS[word >> 28]
        print(f"{label}\t{word:08x}\t{mnemonic}\t{f.name_at(target)}\t{target:#x}")


def veneer_target(address, words):
    """The target of the A32 position-independent veneers of lld and GNU ld, or None."""
    def imm16(word):
        return (word >> 4 & 0xf000) | (word & 0xfff)

    if words[:3] == [0xe59fc004, 0xe08fc00c, 0xe12fff1c] and len(words) > 3:
        return address + 12 + signed(words[3])  # lld ARMv4PILongBXThunk
    if words[:2] == [0xe59fc000, 0xe08ff00c] and len(words) > 2:
        return address + 12 + signed(words[2])  # GNU ld arm_stub_long_branch_any_arm_pic
    if (len(words) == 4 and words[0] & 0xfff0f000 == 0xe300c000 and words[1] & 0xfff0f000 == 0xe340c000
            and words[2:] == [0xe08cc00f, 0xe12fff1c]):
        return address + 16 + signed(imm16(words[1]) << 16 | imm16(words[0]))  # lld ARMV7PILongThunk
    return None


def veneers(path):
    f = File(path)
    for sym in sorted(f.symbols, key=lambda s: (s.value, s.name)):
        if not VENEER.fullmatch(sym.name):
            continue
        address = sym.value & ~1
        section = f.section_at(address)
        size = min(sym.size or 16, section.addr + section.size - address)
        words = [f.word(address + 4 * i) for i in range(size // 4)]
        target = None if sym.value & 1 else veneer_target(address, words)
        print(f"{sym.name}\t{address:#x}\t{' '.join(f'{w:08x}' for w in words)}\t"
              f"{f.name_at(target & 0xffffffff) if target is not None else '-'}")


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("relocations", "branches", "veneers"):
        sys.exit(__doc__)
    command, path, *rest = sys.argv[1:]
    if command == "relocations":
        relocations(path)
    elif command == "branches":
        branches(path, rest)
    else:
        veneers(path)


if __name__ == "__main__":
    main()
