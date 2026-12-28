#!/usr/bin/env python3
"""Checks the linked executables of the M3 apps. Run through app.sh.

  elfcheck.py compare GATE SHIP
      GATE and SHIP are two links of the same app, without and with --discard-all. Their program
      headers, entry points and allocated sections (name, type, flags, address, size and contents)
      must be identical, apart from the contents of .note.gnu.build-id.
  elfcheck.py check --target armv6|armv7 [--json FILE] EXE
      EXE must be a PIE (ET_DYN with DF_1_PIE and an interpreter) for EABI5 with the hard-float
      ABI, without text relocations, whose entry point is A32 code on armv6. Its dynamic
      relocations must be R_ARM_RELATIVE, R_ARM_GLOB_DAT, R_ARM_JUMP_SLOT, R_ARM_ABS32 or TLS ones,
      none of them in an executable segment. Every branch thunk the linker added is printed with
      its target. A thunk overwrites r12, so none may lead to a function that reads r12 on entry;
      on armv6 every thunk must be one of lld's A32 thunks. On armv6 every thunk that ILC writes for
      an undefined symbol (X$thunk) must branch to X, and X must be a function: code that loads the
      address of a thunk in place of that of data reads an instruction. On armv6 EXE must also
      pass the glibc check.
  elfcheck.py glibc EXE...
      Each EXE may need glibc versions GLIBC_x.y up to GLIBC_2.34 only, and no other GLIBC_ version
      such as GLIBC_ABI_DT_RELR. Devices with glibc 2.34 or 2.35, such as Yocto honister and
      kirkstone, then run it; 2.34 is the first glibc with the 64-bit time_t functions that .NET
      uses on ARM32.

The exit status is 1 if a check fails.
"""
import argparse
import importlib.util
import json
import os
import re
import struct
import sys

sys.dont_write_bytecode = True


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


HERE = os.path.dirname(os.path.abspath(__file__))
gate = load("armv6_isa_check", os.path.join(HERE, "..", "scripts", "armv6-isa-check.py"))
linker = load("m3_linker_inspect", os.path.join(HERE, "linker", "inspect.py"))

ET_DYN = 3
PT_LOAD, PT_DYNAMIC, PT_INTERP = 1, 2, 3
PF_X = 1
SHF_ALLOC = 2
SHT_RELA, SHT_DYNAMIC, SHT_REL, SHT_RELR = 4, 6, 9, 19
SHT_DYNSYM, SHT_GNU_VERNEED, SHT_GNU_VERSYM = 11, 0x6FFFFFFE, 0x6FFFFFFF
GLIBC_FLOOR = (2, 34)
GLIBC_VERSION = re.compile(r"GLIBC_(\d+)\.(\d+)")
DT_TEXTREL, DT_FLAGS, DT_FLAGS_1 = 22, 30, 0x6FFFFFFB
DF_TEXTREL, DF_1_PIE = 0x4, 0x08000000
EF_HARD_FLOAT_EABI5 = 0x05000400
DYNAMIC_RELOCATIONS = {2: "R_ARM_ABS32", 17: "R_ARM_TLS_DTPMOD32", 18: "R_ARM_TLS_DTPOFF32", 19: "R_ARM_TLS_TPOFF32",
                       21: "R_ARM_GLOB_DAT", 22: "R_ARM_JUMP_SLOT", 23: "R_ARM_RELATIVE"}
THUNK = re.compile(r"__(?:ARM|Thumb)\w*?Thunk_(.+)")
# lld's thunks for ARMv5 and ARMv6 targets, which are A32 and use no instruction of ARMv6T2 or later.
A32_THUNK = re.compile(r"__ARMv[45]\w*Thunk_.+")
# The runtime entry points that take an argument in r12: the interface dispatch stubs, which get the
# dispatch cell there (src/coreclr/nativeaot/Runtime/arm/DispatchResolve.S). No other entry point in
# src/coreclr/nativeaot/Runtime/arm or src/coreclr/runtime/arm reads r12 before writing it.
R12_READERS = re.compile(r"RhpInterfaceDispatch\w*")
ILC_THUNK = re.compile(r"(.+)\$thunk")


class Image:
    def __init__(self, path):
        with open(path, "rb") as f:
            self.data = memoryview(f.read())
        self.path = path
        self.elf = gate.Elf(self.data)
        (self.ident, self.type, _, _, self.entry, phoff, _, self.flags, _, phentsize, phnum) = struct.unpack_from(
            "<16sHHIIIIIHHH", self.data, 0)
        self.segments = [struct.unpack_from("<8I", self.data, phoff + i * phentsize) for i in range(phnum)]

    def allocated(self):
        return [s for s in self.elf.sections if s.flags & SHF_ALLOC]

    def executable(self, address):
        return any(p[0] == PT_LOAD and p[6] & PF_X and p[2] <= address < p[2] + p[5] for p in self.segments)

    def dynamic(self):
        tags = {}
        for s in self.elf.find(SHT_DYNAMIC):
            raw = self.elf.contents(s)
            for tag, value in struct.iter_unpack("<iI", raw[:len(raw) // 8 * 8]):
                if tag == 0:
                    break
                tags[tag] = tags.get(tag, 0) | value if tag in (DT_FLAGS, DT_FLAGS_1) else value
        return tags


def compare(args):
    a, b = Image(args.gate), Image(args.ship)
    problems = []
    if a.segments != b.segments:
        problems.append("the program headers differ")
    if a.entry != b.entry:
        problems.append(f"the entry points differ: {a.entry:#x} and {b.entry:#x}")
    sections_a, sections_b = a.allocated(), b.allocated()
    layout = [(s.name, s.type, s.flags, s.addr, s.size) for s in sections_a]
    if layout != [(s.name, s.type, s.flags, s.addr, s.size) for s in sections_b]:
        problems.append("the allocated sections differ in name, type, flags, address or size")
    compared = 0
    if not problems:
        for x, y in zip(sections_a, sections_b):
            if x.name == ".note.gnu.build-id":
                continue
            if bytes(a.elf.contents(x)) != bytes(b.elf.contents(y)):
                problems.append(f"the contents of {x.name} differ")
            compared += x.size if x.type != gate.SHT_NOBITS else 0
    for p in problems:
        print(f"ERROR: {args.gate} and {args.ship}: {p}")
    if problems:
        return 1
    print(f"{len(sections_a)} allocated sections identical ({compared} bytes) apart from the build ID: "
          f"{bytes(a.elf.build_id() or b'')[-20:].hex()} and {bytes(b.elf.build_id() or b'')[-20:].hex()}")
    return 0


def dynamic_relocations(image):
    """(problems, counts by type) of the relocations the dynamic loader applies."""
    problems, counts = [], {}
    for s in image.allocated():
        if s.type in (SHT_RELA, SHT_RELR):
            problems.append(f"{s.name}: relocation section type {s.type}, expected REL")
            continue
        if s.type != SHT_REL:
            continue
        raw = image.elf.contents(s)
        for offset, info in struct.iter_unpack("<II", raw[:len(raw) // 8 * 8]):
            kind = DYNAMIC_RELOCATIONS.get(info & 0xFF, f"type {info & 0xFF}")
            counts[kind] = counts.get(kind, 0) + 1
            if (info & 0xFF) not in DYNAMIC_RELOCATIONS:
                problems.append(f"{s.name}: {kind} at {offset:#x} is not allowed")
            if image.executable(offset):
                problems.append(f"{s.name}: {kind} at {offset:#x} is in an executable segment")
    return problems, counts


def thunks(image, target):
    """(problems, thunks) for the branch thunks of the linker, by their symbols."""
    problems, found = [], []
    symbols = [s for s in image.elf.symbols() or [] if s.name and s.shndx != 0]
    names = {}
    for s in symbols:
        if not s.name.startswith("$") and s.type != linker.STT_SECTION:
            names.setdefault(s.value & ~1, []).append(s)
    for s in symbols:
        m = THUNK.fullmatch(s.name)
        if not m:
            continue
        address = s.value & ~1
        section = image.elf.sections[s.shndx]
        start = address - section.addr
        raw = bytes(image.elf.contents(section)[start:start + max(s.size, 16)])
        words = [w for (w,) in struct.iter_unpack("<I", raw[:len(raw) // 4 * 4])]
        destination = None if s.value & 1 else linker.veneer_target(address, words)
        at, place = [], None
        if destination is not None:
            destination &= 0xFFFFFFFF
            at = [x.name for x in names.get(destination & ~1, []) if not THUNK.fullmatch(x.name)]
            place = next((f"{x.name}+{destination - x.addr:#x}" for x in image.allocated()
                          if x.addr <= destination < x.addr + x.size), None)
        entry = {"thunk": s.name, "address": address, "target": m.group(1),
                 "decoded": destination, "symbols": at, "place": place}
        found.append(entry)
        if R12_READERS.fullmatch(m.group(1)) or any(R12_READERS.fullmatch(n) for n in at):
            problems.append(f"{s.name} overwrites r12 on the way to {m.group(1)}, which reads r12 on entry")
        if target == "armv6" and (not A32_THUNK.fullmatch(s.name) or s.value & 1):
            problems.append(f"{s.name} is not one of lld's A32 thunks for ARMv6")
        if destination is not None and at and m.group(1) not in at:
            problems.append(f"{s.name} leads to {', '.join(at)} at {destination:#x}, not to {m.group(1)}")
    return problems, found


def ilc_thunks(image):
    """(problems, number) for the A32 thunks that ILC writes for the undefined symbols of its object."""
    problems, number = [], 0
    symbols = [s for s in image.elf.symbols() or [] if s.name]
    by_name = {}
    for s in symbols:
        by_name.setdefault(s.name, []).append(s)
    for s in symbols:
        m = ILC_THUNK.fullmatch(s.name)
        if not m or s.shndx == 0:
            continue
        number += 1
        targets = by_name.get(m.group(1), [])
        if not any(t.type in (gate.STT_FUNC, gate.STT_GNU_IFUNC) for t in targets):
            kinds = ", ".join(sorted({f"type {t.type}" for t in targets})) or "no symbol"
            problems.append(f"{s.name} is a thunk of ILC for {m.group(1)}, which is not a function ({kinds})")
            continue
        section = image.elf.sections[s.shndx]
        (word,) = struct.unpack_from("<I", image.elf.contents(section), s.value - section.addr)
        defined = [t for t in targets if t.shndx != 0 and t.type in (gate.STT_FUNC, gate.STT_GNU_IFUNC)]
        if word >> 24 != 0xEA:
            problems.append(f"{s.name} at {s.value:#x} is {word:#010x}, not an A32 b")
        elif defined:
            destination = (s.value + 8 + (((word & 0xFFFFFF) ^ 0x800000) - 0x800000) * 4) & 0xFFFFFFFF
            if all(destination != t.value & ~1 for t in defined):
                problems.append(f"{s.name} at {s.value:#x} branches to {destination:#x}, not to {m.group(1)}")
    return problems, number


def glibc_versions(image):
    """{name: sorted names of the dynamic symbols bound to it} for every GLIBC_* version that the image
    needs (.gnu.version_r), which the dynamic loader checks whether or not a symbol is bound to it."""
    names_by_index, needed = {}, set()
    for s in image.elf.find(SHT_GNU_VERNEED):
        raw = bytes(image.elf.contents(s))
        strings = bytes(image.elf.contents(image.elf.sections[s.link]))
        offset = 0
        for _ in range(s.info):
            _, count, _, aux, following = struct.unpack_from("<HHIII", raw, offset)
            entry = offset + aux
            for _ in range(count):
                _, _, index, name, next_aux = struct.unpack_from("<IHHII", raw, entry)
                names_by_index[index & 0x7FFF] = gate.c_string(strings, name)
                needed.add(names_by_index[index & 0x7FFF])
                entry += next_aux
            offset += following
    versions = {name: set() for name in needed if name.startswith("GLIBC_")}
    for table in image.elf.find(SHT_DYNSYM):
        versym = next((s for s in image.elf.find(SHT_GNU_VERSYM) if s.link == table.index), None)
        if versym is None:
            continue
        indices = struct.unpack_from(f"<{versym.size // 2}H", image.elf.contents(versym))
        strings = bytes(image.elf.contents(image.elf.sections[table.link]))
        raw = image.elf.contents(table)
        for i, (name, _, _, _, _, _) in enumerate(struct.iter_unpack("<IIIBBH", raw[:len(raw) // 16 * 16])):
            version = names_by_index.get(indices[i] & 0x7FFF) if i < len(indices) else None
            if version in versions:
                versions[version].add(gate.c_string(strings, name))
    return {v: sorted(s) for v, s in versions.items()}


def glibc_problems(image):
    """(problems, newest (major, minor)) for the GLIBC_* versions that the image needs: each must be
    GLIBC_major.minor no newer than the floor; GLIBC_PRIVATE and GLIBC_ABI_DT_RELR, for example, fail."""
    problems, numbered = [], []
    for name, symbols in sorted(glibc_versions(image).items()):
        m = GLIBC_VERSION.fullmatch(name)
        version = (int(m.group(1)), int(m.group(2))) if m else None
        if version is not None:
            numbered.append(version)
        if version is None or version > GLIBC_FLOOR:
            problems.append(f"needs {name}, which glibc {GLIBC_FLOOR[0]}.{GLIBC_FLOOR[1]} does not have"
                            + (f", for {', '.join(symbols)}" if symbols else ""))
    return problems, max(numbered, default=None)


def glibc(args):
    failed = 0
    for path in args.exe:
        problems, newest = glibc_problems(Image(path))
        print(f"{path}: needs GLIBC_{newest[0]}.{newest[1]} at most" if newest else f"{path}: needs no glibc version")
        for p in problems:
            print(f"ERROR: {path}: {p}")
        failed |= bool(problems)
    return failed


def check(args):
    image = Image(args.exe)
    problems = []
    tags = image.dynamic()
    if image.type != ET_DYN or not tags.get(DT_FLAGS_1, 0) & DF_1_PIE:
        problems.append(f"not a PIE (e_type {image.type}, DT_FLAGS_1 {tags.get(DT_FLAGS_1, 0):#x})")
    if not any(p[0] == PT_INTERP for p in image.segments):
        problems.append("no PT_INTERP")
    textrel = DT_TEXTREL in tags or tags.get(DT_FLAGS, 0) & DF_TEXTREL
    if textrel:
        problems.append("text relocations (DT_TEXTREL)")
    if image.flags != EF_HARD_FLOAT_EABI5:
        problems.append(f"e_flags {image.flags:#010x}, expected EABI5 hard-float ({EF_HARD_FLOAT_EABI5:#010x})")
    if not image.executable(image.entry & ~1):
        problems.append(f"the entry point {image.entry:#x} is not in an executable segment")
    if args.target == "armv6" and image.entry & 1:
        problems.append(f"the entry point {image.entry:#x} is Thumb code")
    relocation_problems, counts = dynamic_relocations(image)
    problems += relocation_problems
    thunk_problems, found = thunks(image, args.target)
    problems += thunk_problems
    newest = None
    if args.target == "armv6":
        ilc_problems, ilc_thunk_number = ilc_thunks(image)
        problems += ilc_problems
        glibc_found, newest = glibc_problems(image)
        problems += glibc_found
    print(f"{args.exe}: e_type {image.type}, DT_FLAGS_1 {tags.get(DT_FLAGS_1, 0):#x}, e_flags {image.flags:#010x}, "
          f"entry {image.entry:#x}, text relocations: {'yes' if textrel else 'none'}")
    print("dynamic relocations: " + (", ".join(f"{n} {k}" for k, n in sorted(counts.items())) or "none"))
    print(f"{len(found)} linker thunks")
    if args.target == "armv6":
        print(f"{ilc_thunk_number} thunks of ILC for undefined symbols")
        print(f"glibc: GLIBC_{newest[0]}.{newest[1]} at most" if newest else "glibc: no version needed")
    for t in found:
        decoded = (f"{t['decoded']:#x} {','.join(t['symbols']) or t['place']}" if t["decoded"] is not None
                   else "not decoded")
        print(f"thunk {t['thunk']} at {t['address']:#x} -> {t['target']} ({decoded})")
    for p in problems:
        print(f"ERROR: {p}")
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"path": args.exe, "target": args.target, "entry": image.entry, "flags": image.flags,
                       "dynamic_relocations": counts, "thunks": found,
                       "glibc": f"{newest[0]}.{newest[1]}" if newest else None, "problems": problems}, f, indent=1)
    return 1 if problems else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("compare")
    p.add_argument("gate")
    p.add_argument("ship")
    p = commands.add_parser("check")
    p.add_argument("--target", choices=("armv6", "armv7"), required=True)
    p.add_argument("--json")
    p.add_argument("exe")
    p = commands.add_parser("glibc")
    p.add_argument("exe", nargs="+")
    args = parser.parse_args()
    try:
        sys.exit({"compare": compare, "check": check, "glibc": glibc}[args.command](args))
    except (gate.InputError, OSError) as e:
        sys.exit(f"ERROR: {e}")


if __name__ == "__main__":
    main()
