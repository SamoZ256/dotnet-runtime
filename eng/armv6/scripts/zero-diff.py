#!/usr/bin/env python3
"""Manifests and comparisons of native build outputs for zero-diff.sh.

  zero-diff.py manifest DIR            print a JSON manifest of every file under DIR
  zero-diff.py compare BASE HEAD       compare two manifests; exit 1 on a difference

A file matches when its normalized bytes are identical. Normalization removes what
changes without a change in code or data: DWARF (it records line numbers, so adding
lines to a shared header changes it), the .gnu_debuglink CRC of the separate debug
file, the GNU build ID (a hash over the file before its debug information was split
off) and the commit in the version string. Raw hashes are reported as well. Debug
files (.dbg) are compared raw only.
"""
import argparse
import difflib
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import tempfile

OBJCOPY = os.environ.get("LLVM_OBJCOPY", "llvm-objcopy")
OBJDUMP = os.environ.get("LLVM_OBJDUMP", "llvm-objdump")
SCCSID = re.compile(rb"(@\(#\)Version [0-9.]+ @Commit: )([0-9a-f]{40})")
SHT_NOTE = 7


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
            entry = {"kind": kind, "raw": sha256(data), "normalized": sha256(normal)}
            if kind == "archive":
                entry["members"] = [{"index": i, "name": n, "normalized": sha256(b)} for i, n, b in ar_members(normal)]
            files[os.path.relpath(path, root)] = entry
    return {"root": os.path.abspath(root), "files": files}


def disassembly(path, member=None):
    with tempfile.TemporaryDirectory() as tmp:
        if member is not None:
            with open(path, "rb") as f:
                body = next(b for i, _, b in ar_members(f.read()) if i == member)
            path = os.path.join(tmp, "member.o")
            with open(path, "wb") as f:
                f.write(body)
        result = subprocess.run([OBJDUMP, "-dr", path], capture_output=True, text=True)
    lines = result.stdout.splitlines()
    return [line for line in lines if not line.startswith(path)]


def explain(base_root, head_root, name, base, head):
    """Describes where two normalized files differ, down to the archive member."""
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
        detail["diff"] = _diff(disassembly(os.path.join(base_root, name)),
                               disassembly(os.path.join(head_root, name)))
    return detail


def _diff(a, b, limit=40):
    return list(difflib.unified_diff(a, b, "base", "head", n=2, lineterm=""))[:limit]


def compare(base, head):
    report = {"identical": [], "raw_only": [], "different": [], "missing": [], "extra": []}
    base_files, head_files = base["files"], head["files"]
    report["missing"] = sorted(set(base_files) - set(head_files))
    report["extra"] = sorted(set(head_files) - set(base_files))
    for name in sorted(set(base_files) & set(head_files)):
        b, h = base_files[name], head_files[name]
        if b["raw"] == h["raw"]:
            report["identical"].append(name)
        elif b["kind"] == "debug" or b["normalized"] == h["normalized"]:
            report["raw_only"].append(name)
        else:
            report["different"].append(explain(base.get("root"), head.get("root"), name, b, h))
    report["pass"] = not (report["different"] or report["missing"] or report["extra"])
    return report


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    m = sub.add_parser("manifest")
    m.add_argument("root")
    c = sub.add_parser("compare")
    c.add_argument("base")
    c.add_argument("head")
    c.add_argument("--raw", action="store_true", help="require identical raw bytes (determinism check)")
    args = parser.parse_args()
    if args.command == "manifest":
        json.dump(manifest(args.root), sys.stdout, indent=1)
        print()
        return 0
    with open(args.base) as f:
        base = json.load(f)
    with open(args.head) as f:
        head = json.load(f)
    report = compare(base, head)
    if args.raw and report["raw_only"]:
        report["pass"] = False
    json.dump(report, sys.stdout, indent=1)
    print()
    for item in report["different"]:
        print(f"DIFFERENT {item['file']} {', '.join(item.get('members', []))}", file=sys.stderr)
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
