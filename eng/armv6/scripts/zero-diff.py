#!/usr/bin/env python3
"""Manifests and comparisons of build outputs for zero-diff.sh and aot-zero-diff.sh.

  zero-diff.py manifest DIR            print a JSON manifest of every file under DIR
  zero-diff.py compare BASE HEAD       compare two manifests; exit 1 on a difference
  zero-diff.py identity BASE HEAD      compare two builds of a managed assembly; exit 1 if
                                       they differ in more than their identity

A file matches when its normalized bytes are identical. Normalization removes what
changes without a change in code or data: DWARF (it records line numbers, so adding
lines to a shared header changes it), the .gnu_debuglink CRC of the separate debug
file, the GNU build ID (a hash over the file before its debug information was split
off) and the commit in the version string. Raw hashes are reported as well. Debug
files (.dbg) are compared raw only. With --raw, files must be byte-identical.

When both builds are on disk, a differing ELF file is explained by the sections and
symbols whose contents differ (a symbol's bytes together with the relocations in it)
and a disassembly diff of the first differing function.

The identity of a deterministically built assembly is its MVID, the COFF and debug directory
timestamps, the PE checksum and the ID and checksum of its PDB, which the compiler derives from
the content of the assembly and of its PDB.
"""
import argparse
import bisect
import difflib
import hashlib
import json
import os
import re
import shlex
import struct
import subprocess
import sys
import tempfile

OBJCOPY = os.environ.get("LLVM_OBJCOPY", "llvm-objcopy")
OBJDUMP = os.environ.get("LLVM_OBJDUMP", "llvm-objdump")
OBJDUMP_ARGS = shlex.split(os.environ.get("LLVM_OBJDUMP_ARGS", ""))
SCCSID = re.compile(rb"(@\(#\)Version [0-9.]+ @Commit: )([0-9a-f]{40})")
SHT_SYMTAB, SHT_RELA, SHT_NOTE, SHT_NOBITS, SHT_REL, SHT_DYNSYM, SHT_SYMTAB_SHNDX = 2, 4, 7, 8, 9, 11, 18
SHF_EXECINSTR = 4
SHN_LORESERVE, SHN_XINDEX = 0xFF00, 0xFFFF
STT_FUNC, STT_SECTION = 2, 3
EM_ARM = 40
# Larger files are only disassembled one differing function at a time.
WHOLE_FILE_DIFF_LIMIT = 8 << 20


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def ar_members(data):
    """Yields (index, name, bytes) for the members of a GNU-format archive, in order."""
    pos, index, longnames = 8, 0, b""
    while pos + 60 <= len(data):
        header = data[pos:pos + 60]
        name = header[:16].decode("ascii").rstrip()
        size = int(header[48:58].decode("ascii").strip())
        body = data[pos + 60:pos + 60 + size]
        pos += 60 + size + (size & 1)
        if name in ("/", "/SYM64/"):
            continue
        if name == "//":
            longnames = body
            continue
        if name.startswith("/") and name[1:].isdigit():
            start = int(name[1:])
            name = longnames[start:longnames.index(b"/\n", start)].decode("utf-8")
        else:
            name = name.rstrip("/")
        yield index, name, body
        index += 1


def zero_build_id(data):
    data = bytearray(data)
    if data[:4] != b"\x7fELF" or data[4] != 1:
        return bytes(data)
    shoff, = struct.unpack_from("<I", data, 0x20)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x2e)
    sections = [struct.unpack_from("<IIIIIIIIII", data, shoff + i * shentsize) for i in range(shnum)]
    names = sections[shstrndx]
    for sh_name, sh_type, _, _, offset, size, *_ in sections:
        end = data.index(b"\0", names[4] + sh_name)
        if sh_type != SHT_NOTE or data[names[4] + sh_name:end] != b".note.gnu.build-id":
            continue
        namesz, descsz, _ = struct.unpack_from("<III", data, offset)
        desc = offset + 12 + ((namesz + 3) & ~3)
        data[desc:desc + descsz] = bytes(descsz)
    return bytes(data)


def _cstring(data, offset):
    return data[offset:data.index(b"\0", offset)].decode("utf-8", "replace")


def _unique(names):
    """Numbers repeated names (name, name#1, ...) so that both files key them alike."""
    seen = {}
    for name in names:
        count = seen.get(name, 0)
        seen[name] = count + 1
        yield f"{name}#{count}" if count else name


class Elf:
    """The sections and symbols of a little-endian ELF file, for comparing two builds."""

    def __init__(self, data):
        if data[:4] != b"\x7fELF" or data[5] != 1:
            raise ValueError("not a little-endian ELF file")
        self.data = data
        self.wide = data[4] == 2
        e_type, machine = struct.unpack_from("<HH", data, 0x10)
        self.relocatable = e_type == 1
        self.arm = machine == EM_ARM
        if self.wide:
            shoff, = struct.unpack_from("<Q", data, 0x28)
            shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3a)
            header = "<IIQQQQIIQQ"
        else:
            shoff, = struct.unpack_from("<I", data, 0x20)
            shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x2e)
            header = "<IIIIIIIIII"
        self.sections = []
        if shoff:
            first = struct.unpack_from(header, data, shoff)
            shnum = shnum or first[5]
            shstrndx = first[6] if shstrndx == SHN_XINDEX else shstrndx
            self.sections = [struct.unpack_from(header, data, shoff + i * shentsize) for i in range(shnum)]
        names = self.sections[shstrndx][4] if self.sections else 0
        self.names = list(_unique(_cstring(data, names + s[0]) for s in self.sections))

    def content(self, index, start=0, length=None):
        _, kind, _, _, offset, size, *_ = self.sections[index]
        if kind == SHT_NOBITS:
            return b""
        end = offset + size if length is None else min(offset + start + length, offset + size)
        return self.data[offset + start:end]

    def section_digests(self):
        result = {}
        for i, name in enumerate(self.names[1:], 1):
            content = self.content(i)
            result[name] = (len(content), sha256(content))
        return result

    def _symbols(self, table):
        """Yields (name, section, offset, size, type) for the entries of a symbol table."""
        _, _, _, _, offset, size, link, _, _, entsize = self.sections[table]
        strings = self.sections[link][4]
        extended = next((self.content(i) for i, s in enumerate(self.sections)
                         if s[1] == SHT_SYMTAB_SHNDX and s[6] == table), b"")
        for i in range(size // entsize):
            if self.wide:
                name, info, _, shndx, value, length = struct.unpack_from("<IBBHQQ", self.data, offset + i * entsize)
            else:
                name, value, length, info, _, shndx = struct.unpack_from("<IIIBBH", self.data, offset + i * entsize)
            if shndx == SHN_XINDEX and extended:
                shndx, = struct.unpack_from("<I", extended, 4 * i)
            kind = info & 0xF
            if self.arm and kind == STT_FUNC:
                value &= ~1
            yield _cstring(self.data, strings + name), shndx, value, length, kind

    def symbol_digests(self):
        """Maps each defined symbol to its section, offset, size and a hash of its bytes
        with the relocations that apply to them, and returns the function symbols too.

        Mapping symbols ($a, $t, $d) are left out. Relocations are only attributed in
        relocatable files, where their offsets are relative to a section.
        """
        tables = [i for i, s in enumerate(self.sections) if s[1] == SHT_SYMTAB]
        tables = tables or [i for i, s in enumerate(self.sections) if s[1] == SHT_DYNSYM]
        if not tables:
            return {}, set()
        entries = list(self._symbols(tables[0]))
        defined = []
        for index, (name, shndx, value, length, kind) in enumerate(entries):
            if not name or name.startswith("$") or not 0 < shndx < SHN_LORESERVE or shndx >= len(self.sections):
                continue
            start = value if self.relocatable else value - self.sections[shndx][3]
            defined.append((name, shndx, start, length, index))
        keys = list(_unique(name for name, *_ in defined))
        relocations = {key: [] for key in keys}
        if self.relocatable:
            starts = {}
            for key, (_, shndx, start, length, _) in zip(keys, defined):
                starts.setdefault(shndx, []).append((start, start + length, key))
            for ranges in starts.values():
                ranges.sort()
            for i, section in enumerate(self.sections):
                if section[1] not in (SHT_REL, SHT_RELA) or section[6] != tables[0]:
                    continue
                ranges = starts.get(section[7], [])
                lows = [r[0] for r in ranges]
                fmt = ("<QQq" if section[1] == SHT_RELA else "<QQ") if self.wide else \
                    ("<IIi" if section[1] == SHT_RELA else "<II")
                for entry in struct.iter_unpack(fmt, self.content(i)):
                    offset, info, addend = entry[0], entry[1], entry[2] if len(entry) > 2 else 0
                    symbol, kind = (info >> 32, info & 0xFFFFFFFF) if self.wide else (info >> 8, info & 0xFF)
                    at = bisect.bisect_right(lows, offset) - 1
                    if at < 0 or offset >= ranges[at][1]:
                        continue
                    target = entries[symbol] if symbol < len(entries) else ("", 0, 0, 0, 0)
                    name = target[0]
                    if target[4] == STT_SECTION and 0 < target[1] < len(self.names):
                        name = self.names[target[1]]
                    relocations[ranges[at][2]].append(f"{offset - ranges[at][0]}:{kind}:{name}:{addend}")
        digests, functions = {}, set()
        for key, (_, shndx, start, length, index) in zip(keys, defined):
            content = self.content(shndx, start, length)
            digests[key] = (shndx, start, length, sha256(content + "\n".join(relocations[key]).encode()))
            if entries[index][4] == STT_FUNC and self.sections[shndx][2] & SHF_EXECINSTR and "#" not in key:
                functions.add(key)
        return digests, functions


def elf_differences(base_path, head_path, limit=40):
    """The sections and symbols of two ELF files whose contents differ, and the first
    differing function, if any."""
    with open(base_path, "rb") as f:
        base = Elf(f.read())
    with open(head_path, "rb") as f:
        head = Elf(f.read())
    base_sections, head_sections = base.section_digests(), head.section_digests()
    sections = [f"{name} ({base_sections.get(name, ('-',))[0]} -> {head_sections.get(name, ('-',))[0]} bytes)"
                for name in dict.fromkeys([*base_sections, *head_sections])
                if base_sections.get(name) != head_sections.get(name)]
    (base_symbols, functions), (head_symbols, _) = base.symbol_digests(), head.symbol_digests()
    names = sorted(set(base_symbols) | set(head_symbols),
                   key=lambda n: (*(base_symbols.get(n) or head_symbols[n])[:2], n))
    symbols = [n for n in names if base_symbols.get(n, (0,) * 4)[3] != head_symbols.get(n, (0,) * 4)[3]]
    # Code that refers to code in the same section changes with the layout, so a symbol
    # that changed size is the better hint.
    resized = [n for n in symbols if base_symbols.get(n, (0,) * 4)[2] != head_symbols.get(n, (0,) * 4)[2]]
    detail = {"sections": sections, "symbol_count": len(symbols), "symbols": symbols[:limit],
              "resized_count": len(resized), "resized": resized[:limit]}
    function = next((n for n in resized + symbols if n in functions and n in head_symbols), None)
    return detail, function


def classify(path, data):
    if path.endswith(".dbg"):
        return "debug"
    if data[:8] == b"!<arch>\n":
        return "archive"
    if data[:4] == b"\x7fELF":
        e_type, = struct.unpack_from("<H", data, 0x10)
        return "object" if e_type == 1 else "linked"
    return "other"


def normalize(path, kind, data):
    if kind in ("debug", "other"):
        return data
    with tempfile.TemporaryDirectory() as tmp:
        out = os.path.join(tmp, "out")
        args = [OBJCOPY, "--strip-debug"]
        if kind == "linked":
            args.append("--remove-section=.gnu_debuglink")
        subprocess.run(args + [path, out], check=True)
        with open(out, "rb") as f:
            data = f.read()
    if kind == "linked":
        data = zero_build_id(data)
    return SCCSID.sub(lambda m: m.group(1) + b"0" * 40, data)


def manifest(root):
    files = {}
    for folder, dirs, names in os.walk(root):
        dirs.sort()
        for name in sorted(names):
            path = os.path.join(folder, name)
            with open(path, "rb") as f:
                data = f.read()
            kind = classify(path, data)
            normal = normalize(path, kind, data)
            entry = {"kind": kind, "size": len(data), "raw": sha256(data), "normalized": sha256(normal)}
            if kind == "archive":
                entry["members"] = [{"index": i, "name": n, "normalized": sha256(b)} for i, n, b in ar_members(normal)]
            files[os.path.relpath(path, root)] = entry
    return {"root": os.path.abspath(root), "files": files}


def disassembly(path, member=None, symbol=None):
    with tempfile.TemporaryDirectory() as tmp:
        if member is not None:
            with open(path, "rb") as f:
                body = next(b for i, _, b in ar_members(f.read()) if i == member)
            path = os.path.join(tmp, "member.o")
            with open(path, "wb") as f:
                f.write(body)
        args = [OBJDUMP, "-dr", *OBJDUMP_ARGS] + ([f"--disassemble-symbols={symbol}"] if symbol else [])
        result = subprocess.run(args + [path], capture_output=True, text=True)
    lines = result.stdout.splitlines()
    return [line for line in lines if not line.startswith(path)]


def explain(base_root, head_root, name, base, head):
    """Describes where two files differ, down to the archive member or ELF symbol."""
    detail = {"file": name}
    comparable = all(root and os.path.isfile(os.path.join(root, name)) for root in (base_root, head_root))
    if base["kind"] == "archive" and head["kind"] == "archive":
        pairs = list(zip(base["members"], head["members"]))
        detail["member_count"] = [len(base["members"]), len(head["members"])]
        detail["members"] = [b["name"] for b, h in pairs if b != h]
        if comparable:
            for b, h in pairs:
                if b != h:
                    detail["first_member_diff"] = _diff(
                        disassembly(os.path.join(base_root, name), b["index"]),
                        disassembly(os.path.join(head_root, name), h["index"]))
                    break
    elif comparable and base["kind"] in ("object", "linked"):
        base_path, head_path = os.path.join(base_root, name), os.path.join(head_root, name)
        function = None
        try:
            differences, function = elf_differences(base_path, head_path)
            detail.update(differences)
        except (ValueError, struct.error) as e:
            detail["elf_error"] = str(e)
        if function:
            detail["function"] = function
            detail["diff"] = _diff(disassembly(base_path, symbol=function), disassembly(head_path, symbol=function))
        elif os.path.getsize(base_path) <= WHOLE_FILE_DIFF_LIMIT:
            detail["diff"] = _diff(disassembly(base_path), disassembly(head_path))
    return detail


def _diff(a, b, limit=40):
    return list(difflib.unified_diff(a, b, "base", "head", n=2, lineterm=""))[:limit]


def compare(base, head, raw=False):
    report = {"identical": [], "raw_only": [], "different": [], "missing": [], "extra": []}
    if raw:
        report["raw_different"] = []
    base_files, head_files = base["files"], head["files"]
    report["missing"] = sorted(set(base_files) - set(head_files))
    report["extra"] = sorted(set(head_files) - set(base_files))
    for name in sorted(set(base_files) & set(head_files)):
        b, h = base_files[name], head_files[name]
        if b["raw"] == h["raw"]:
            report["identical"].append(name)
        elif b["kind"] == "debug" or b["normalized"] == h["normalized"]:
            report["raw_only"].append(name)
            if raw:
                report["raw_different"].append(explain(base.get("root"), head.get("root"), name, b, h))
        else:
            report["different"].append(explain(base.get("root"), head.get("root"), name, b, h))
    report["pass"] = not (report["different"] or report["missing"] or report["extra"] or (raw and report["raw_only"]))
    return report


def identity_ranges(data):
    """{field: (offset, size)} of the identity fields of a managed PE file."""
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise ValueError("not a PE file")
    coff, optional = pe + 4, pe + 24
    sections_count = struct.unpack_from("<H", data, coff + 2)[0]
    optional_size = struct.unpack_from("<H", data, coff + 16)[0]
    directories = optional + (96 if struct.unpack_from("<H", data, optional)[0] == 0x10B else 112)
    sections = [struct.unpack_from("<8xIIII", data, optional + optional_size + 40 * i) for i in range(sections_count)]

    def offset(rva):
        for virtual_size, address, raw_size, raw in sections:
            if address <= rva < address + max(virtual_size, raw_size):
                return rva - address + raw
        raise ValueError(f"RVA 0x{rva:x} is in no section")

    fields = {"COFF timestamp": (coff + 4, 4), "PE checksum": (optional + 64, 4)}
    debug_rva, debug_size = struct.unpack_from("<II", data, directories + 8 * 6)
    for i in range(debug_size // 28 if debug_rva else 0):
        entry = offset(debug_rva) + 28 * i
        kind, size = struct.unpack_from("<II", data, entry + 12)
        raw = struct.unpack_from("<I", data, entry + 24)[0]
        fields[f"debug directory entry {i} timestamp"] = (entry + 4, 4)
        if kind == 2:
            # CodeView: 'RSDS', the PDB ID (GUID) and age, the path.
            fields["PDB ID"] = (raw + 4, 20)
        elif kind == 19:
            # PDB checksum: the algorithm's name, the checksum.
            name_end = data.index(b"\0", raw)
            fields["PDB checksum"] = (name_end + 1, raw + size - name_end - 1)
    cli_rva = struct.unpack_from("<I", data, directories + 8 * 14)[0]
    if not cli_rva:
        raise ValueError("not a managed assembly")
    metadata = offset(struct.unpack_from("<I", data, offset(cli_rva) + 8)[0])
    position = metadata + 16 + struct.unpack_from("<I", data, metadata + 12)[0]
    streams = struct.unpack_from("<H", data, position + 2)[0]
    position += 4
    for _ in range(streams):
        stream, _ = struct.unpack_from("<II", data, position)
        name_end = data.index(b"\0", position + 8)
        if data[position + 8:name_end] == b"#GUID":
            # The module's MVID is the first GUID.
            fields["MVID"] = (metadata + stream, 16)
        position = (name_end + 4) & ~3
    return fields


def identity(base_path, head_path):
    """(identity fields that differ, number of other bytes that differ) between two builds of an
    assembly, or None if their sizes or the places of their identity fields differ."""
    with open(base_path, "rb") as f:
        base = f.read()
    with open(head_path, "rb") as f:
        head = f.read()
    fields = identity_ranges(base)
    if len(base) != len(head) or identity_ranges(head) != fields:
        return None
    differing, other = set(), 0
    for i in (i for i in range(len(base)) if base[i] != head[i]):
        field = next((name for name, (start, size) in fields.items() if start <= i < start + size), None)
        if field is None:
            other += 1
        else:
            differing.add(field)
    return sorted(differing), other


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    m = sub.add_parser("manifest")
    m.add_argument("root")
    c = sub.add_parser("compare")
    c.add_argument("base")
    c.add_argument("head")
    c.add_argument("--raw", action="store_true", help="require identical raw bytes (determinism check)")
    i = sub.add_parser("identity")
    i.add_argument("base")
    i.add_argument("head")
    args = parser.parse_args()
    if args.command == "manifest":
        json.dump(manifest(args.root), sys.stdout, indent=1)
        print()
        return 0
    if args.command == "identity":
        result = identity(args.base, args.head)
        if result is None:
            print("the size or the layout differs")
            return 1
        fields, other = result
        print(f"identity: {', '.join(fields) or 'the same'}; other bytes: {other}")
        return 1 if other else 0
    with open(args.base) as f:
        base = json.load(f)
    with open(args.head) as f:
        head = json.load(f)
    report = compare(base, head, args.raw)
    json.dump(report, sys.stdout, indent=1)
    print()
    for item in report["different"] + report.get("raw_different", []):
        where = item.get("members") or item.get("sections") or []
        print(f"DIFFERENT {item['file']} {', '.join(where[:10])}", file=sys.stderr)
        if item.get("symbols"):
            print(f"  {item['symbol_count']} symbols differ, {item['resized_count']} in size; first: "
                  f"{', '.join((item['resized'] or item['symbols'])[:5])}", file=sys.stderr)
    for name in report["missing"] + report["extra"]:
        print(f"ONLY IN ONE BUILD {name}", file=sys.stderr)
    print(f"{len(report['identical'])} identical, {len(report['raw_only'])} identical without debug information, "
          f"{len(report['different'])} different, {len(report['missing']) + len(report['extra'])} unmatched",
          file=sys.stderr)
    return 0 if report["pass"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, subprocess.CalledProcessError, ValueError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(2)
