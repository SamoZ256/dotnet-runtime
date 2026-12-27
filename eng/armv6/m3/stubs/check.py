#!/usr/bin/env python3
"""Checks the A32 code of ILC's ARM stubs for ARMv6, as StubHost wrote it to DIR. Run through run.sh.

  check.py --out DIR --gate GATE

Emitter operations (DIR/emitter.tsv): the words of each call must equal what LLVM MC assembles from the
instructions the case names (ARMv6KZ, ARM1176), with the relocations that RELOCATIONS gives for the case
and none other; a '!rejected' case must have thrown.

Stubs (DIR/nodes.tsv): every word that is not a literal must decode with LLVM MC for ARM1176 to text that
LLVM MC assembles back to the same word. The contract with the runtime (RhGetCodeTarget) and the linker:
- a RELPTR32 relocation patches a zero literal word that follows either an address load into rX
  'ldr rX, [pc, #4]; add rX, pc, rX; b .+8' or the jump through a cell 'ldr r12, [pc, #4];
  add r12, pc, r12; ldr pc, [r12]';
- an ARM_BRANCH24 relocation patches 'b' with a zero offset (the object writer adds the -8);
- no other relocation;
- a stub ends with 'bx lr', a 'b' to a symbol or the jump through a cell;
- the barrier is 'mov r12, #0; mcr p15, #0, r12, c7, c10, #5';
- unboxing stubs are 'add r0, r0, #4; b target', jump stubs 'b target' or the jump through a cell,
  tentative methods 'b target';
- the stubs include every kind in REQUIRED_KINDS, and a lookup with the barrier.

The object writer must refuse code with an absolute or a Thumb-2 relocation, naming the node
(DIR/relocations.tsv), and write code with a RELPTR32 one and data with an absolute one.

DIR/stubs.o, the object ILC's object writer makes of the stubs, must pass the ISA gate with
--relocations armv6 --require-vfp-args, mark each literal word with $d, and link into a shared object
with -z text by lld and GNU ld, which must pass the gate too. The object refers to the functions it
does not define through a thunk of ILC (X$thunk), and to the data it does not define directly; the
link gets hidden definitions of that data, as an app's object has them (DIR/stubs-data.s).

Writes DIR/summary.json. The exit status is 1 if any check failed.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

LLVM_MC = ["llvm-mc", "-triple=armv6kz-linux-gnueabihf", "-mcpu=arm1176jzf-s",
           "-mattr=+vfp2,-thumb2,-neon,-d32,-vfp3,-vfp3d16,-vfp3d16sp,-vfp3sp,-vfp4,-fp16,-mp"]

# (case name pattern, [(word index, relocation type, symbol)]) for the cases with relocations.
RELOCATIONS = [
    (r"address \S+", [(3, "IMAGE_REL_BASED_RELPTR32", "m3_data")]),
    (r"jump", [(0, "IMAGE_REL_BASED_ARM_BRANCH24", "m3_data")]),
    (r"jump-cell", [(3, "IMAGE_REL_BASED_RELPTR32", "m3_cell(cell)")]),
]

# Patterns of the stub kinds that must occur: each helper, the lookups from a type's and from a method's
# dictionary, and each kind of the lookups that do more than load the dictionary entry.
REQUIRED_KINDS = [
    r"ReadyToRunHelper\.GetNonGCStaticBase", r"ReadyToRunHelper\.GetGCStaticBase",
    r"ReadyToRunHelper\.GetThreadStaticBase", r"ReadyToRunHelper\.DelegateCtor",
    r"ReadyToRunHelper\.ResolveVirtualFunction", r"ReadyToRunGenericLookupFromTypeNode\..*",
    r"ReadyToRunGenericLookupFromDictionaryNode\..*",
    *(rf"ReadyToRunGenericLookupFrom\w+Node\.{id}" for id in
      ("GetNonGCStaticBase", "GetGCStaticBase", "GetThreadStaticBase", "DelegateCtor", "TypeHandle")),
    r"UnboxingStubNode", r"TentativeMethodNode", r"TestJumpStub",
]
TENTATIVE = ("TentativeMethodNode", "TentativeInstanceMethodNode")

ISLAND = re.compile(r"e59f(?P<r>[0-9a-e])004 e08f(?P=r)00(?P=r) ea000000")
CELL_JUMP = ["e59fc004", "e08fc00c", "e59cf000"]
BARRIER = ["e3a0c000", "ee07cfba"]
BRANCH = "ea000000"


def run(cmd, data=None):
    p = subprocess.run(cmd, input=data, capture_output=True, text=data is None or isinstance(data, str))
    return p.returncode, p.stdout, p.stderr


def assemble(lines):
    """Assembles A32 lines with LLVM MC and returns the words, or raises with LLVM MC's message."""
    with tempfile.TemporaryDirectory() as tmp:
        source, obj, binary = (os.path.join(tmp, n) for n in ("a.s", "a.o", "a.bin"))
        with open(source, "w") as f:
            f.write(".text\n.arm\n" + "\n".join(lines) + "\n")
        rc, _, err = run([*LLVM_MC, "-filetype=obj", "-o", obj, source])
        if rc != 0:
            raise ValueError(err.strip())
        rc, _, err = run(["llvm-objcopy", "-O", "binary", "--only-section=.text", obj, binary])
        if rc != 0:
            raise ValueError(err.strip())
        data = open(binary, "rb").read()
    return [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data), 4)]


def disassemble(words):
    """Returns the LLVM MC text of each word, None for a word it does not decode."""
    text = "".join(" ".join(f"0x{b:02x}" for b in w.to_bytes(4, "little")) + "\n" for w in words)
    _, out, err = run([*LLVM_MC, "--disassemble", "-show-encoding"], text)
    # LLVM MC reports an undecodable word on stderr, at its input line, and goes on with the next one.
    invalid = {int(n) - 1 for n in re.findall(r"<stdin>:(\d+):\d+: warning: invalid instruction encoding", err)}
    decoded = iter(ln for ln in out.splitlines() if "@ encoding:" in ln)
    result = []
    for i, w in enumerate(words):
        if i in invalid:
            result.append(None)
            continue
        line = next(decoded, "")
        encoding = re.search(r"@ encoding: \[(.*?)\]", line)
        if not encoding or int("".join(reversed([e.strip()[2:] for e in encoding.group(1).split(",")])), 16) != w:
            raise ValueError(f"LLVM MC output out of step at {w:08x}: {line.strip() or err.strip()[:200]}")
        result.append(line.split("@")[0].strip())
    return result


def parse_relocations(field):
    relocs = []
    for item in field.split():
        offset, kind, symbol = item.split(":", 2)
        relocs.append((int(offset), kind, symbol))
    return relocs


def check_emitter(path, failures):
    cases = []
    with open(path) as f:
        for line in f:
            name, expected, words, relocs = line.rstrip("\n").split("\t")
            cases.append((name, expected, [int(w, 16) for w in words.split()], relocs))
    checked = rejected = 0
    batch = [(n, e.split(";"), w) for n, e, w, _ in cases if e != "!rejected"]
    lines = [i for _, instructions, _ in batch for i in instructions]
    expected_words = assemble(lines)
    position = 0
    for name, instructions, words in batch:
        want = expected_words[position:position + len(instructions)]
        position += len(instructions)
        if words != want:
            failures.append(f"emitter {name}: {' '.join(f'{w:08x}' for w in words)}, LLVM MC assembles "
                            f"'{'; '.join(instructions)}' to {' '.join(f'{w:08x}' for w in want)}")
        checked += 1
    for name, expected, words, relocs in cases:
        if expected == "!rejected":
            rejected += 1
            if not relocs.startswith("rejected"):
                failures.append(f"emitter {name}: accepted ({' '.join(f'{w:08x}' for w in words)}), must throw")
            continue
        want = []
        for pattern, spec in RELOCATIONS:
            if re.fullmatch(pattern, name):
                want = [(4 * index, kind, symbol) for index, kind, symbol in spec]
        if parse_relocations(relocs) != want:
            failures.append(f"emitter {name}: relocations {relocs or 'none'}, expected {want or 'none'}")
    return {"cases": checked, "rejected": rejected}


def check_stub(kind, name, words, relocs, decoded, failures):
    where = f"stub {kind} {name}"
    hexwords = [f"{w:08x}" for w in words]
    literals = set()
    for offset, reloc, symbol in relocs:
        if offset % 4:
            failures.append(f"{where}: relocation at unaligned offset {offset}")
            continue
        i = offset // 4
        if reloc == "IMAGE_REL_BASED_RELPTR32":
            literals.add(i)
            before = " ".join(hexwords[max(i - 3, 0):i])
            island = i >= 3 and ISLAND.fullmatch(before)
            if words[i] != 0 or not (island or hexwords[i - 3:i] == CELL_JUMP):
                failures.append(f"{where}: RELPTR32 word {i} ({hexwords[i]}) after '{before}' is neither an "
                                f"address load nor a jump through a cell")
        elif reloc == "IMAGE_REL_BASED_ARM_BRANCH24":
            if hexwords[i] != BRANCH:
                failures.append(f"{where}: branch relocation on {hexwords[i]}, not 'b' with a zero offset")
        else:
            failures.append(f"{where}: relocation {reloc} at {offset}")
    for i, w in enumerate(words):
        if i not in literals and decoded[w] is not None:
            failures.append(f"{where}: word {i} {w:08x} {decoded[w]}")
    for i, w in enumerate(hexwords):
        if w == BARRIER[0] and hexwords[i + 1:i + 2] != BARRIER[1:]:
            failures.append(f"{where}: 'mov r12, #0' at word {i} is not followed by the CP15 barrier")
    branches = {offset // 4 for offset, reloc, _ in relocs if reloc == "IMAGE_REL_BASED_ARM_BRANCH24"}
    last = max((i for i in range(len(words)) if i not in literals), default=-1)
    ends = last >= 0 and (hexwords[last] == "e12fff1e" or last in branches or hexwords[last] == CELL_JUMP[2])
    if not ends:
        failures.append(f"{where}: ends with {hexwords[last] if last >= 0 else 'nothing'}, not a return or jump")
    shape = " ".join(hexwords)
    if kind == "UnboxingStubNode" and (shape != "e2800004 ea000000" or [r[:2] for r in relocs] != [(4, "IMAGE_REL_BASED_ARM_BRANCH24")]):
        failures.append(f"{where}: {shape}, not 'add r0, r0, #4; b target'")
    if (kind in TENTATIVE or kind == "TestJumpStub") and name != "m3_jump_cell" and (shape != BRANCH or [r[:2] for r in relocs] != [(0, "IMAGE_REL_BASED_ARM_BRANCH24")]):
        failures.append(f"{where}: {shape}, not 'b target'")
    if name == "m3_jump_cell" and (hexwords[:3] != CELL_JUMP or len(words) != 4 or relocs != [(12, "IMAGE_REL_BASED_RELPTR32", "m3_cell(cell)")]):
        failures.append(f"{where}: {shape}, not the jump through the cell m3_cell")


def decode_words(words):
    """Returns for each word None if LLVM MC decodes it for ARM1176 to text that it assembles back to the
    word, else what is wrong."""
    words = sorted(words)
    texts = dict(zip(words, disassemble(words)))
    decodable = [w for w in words if texts[w] is not None]
    again = dict(zip(decodable, assemble([texts[w] for w in decodable])))
    return {w: "does not decode for ARM1176" if texts[w] is None else
            None if again[w] == w else f"'{texts[w]}' assembles to {again[w]:08x}" for w in words}


def check_nodes(path, failures):
    stubs = []
    with open(path) as f:
        for line in f:
            kind, name, words, relocs = line.rstrip("\n").split("\t")
            stubs.append((kind, name, [int(w, 16) for w in words.split()], parse_relocations(relocs)))
    code = {w for _, _, words, relocs in stubs for i, w in enumerate(words)
            if (4 * i, "IMAGE_REL_BASED_RELPTR32") not in [r[:2] for r in relocs]}
    try:
        decoded = decode_words(code)
    except ValueError as e:
        failures.append(f"stubs: {e}")
        return {}
    kinds = {}
    barrier = 0
    for kind, name, words, relocs in stubs:
        check_stub(kind, name, words, relocs, decoded, failures)
        kinds[kind] = kinds.get(kind, 0) + 1
        if BARRIER[1] in [f"{w:08x}" for w in words]:
            barrier += 1
    for pattern in REQUIRED_KINDS:
        if not any(re.fullmatch(pattern, kind) for kind in kinds):
            failures.append(f"no stub of kind {pattern}")
    if not barrier:
        failures.append("no stub with the barrier of a lazy class constructor check")
    return {"kinds": kinds, "with barrier": barrier}


def check_object(out, gate, nodes_path, failures):
    obj = os.path.join(out, "stubs.o")
    rc, text, err = run([sys.executable, "-I", gate, "--relocations", "armv6", "--require-vfp-args", obj])
    if rc != 0:
        failures.append(f"stubs.o: ISA gate: {(text + err).strip()[-500:]}")
    literals = 0
    with open(nodes_path) as f:
        for line in f:
            literals += line.split("\t")[3].count("IMAGE_REL_BASED_RELPTR32")
    _, symbols, _ = run(["llvm-readelf", "-s", obj])
    marks = len(re.findall(r"NOTYPE\s+LOCAL\s+DEFAULT\s+\d+ \$d$", symbols, re.M))
    if marks != literals:
        failures.append(f"stubs.o: {marks} $d mapping symbols for {literals} literal words")
    _, undefined, _ = run(["llvm-nm", "--undefined-only", "--format=just-symbols", obj])
    _, defined, _ = run(["llvm-nm", "--defined-only", "--format=just-symbols", obj])
    thunks = {name.removesuffix("$thunk") for name in defined.splitlines() if name.endswith("$thunk")}
    data = sorted(set(undefined.splitlines()) - thunks)
    cc = os.path.join(os.path.dirname(gate), "armv6-cc")
    source, data_obj = os.path.join(out, "stubs-data.s"), os.path.join(out, "stubs-data.o")
    with open(source, "w") as f:
        f.write(".data\n.balign 4\n" + "".join(f'.globl "{name}"\n.hidden "{name}"\n"{name}":\n.word 0\n' for name in data))
    rc, _, err = run([cc, "-c", "-o", data_obj, source])
    if rc != 0:
        failures.append(f"stubs-data.s does not assemble: {err.strip()[:300]}")
    result = {"literal words": literals, "$d": marks, "thunks of functions": len(thunks), "data": len(data)}
    for linker in ("lld", "bfd"):
        so = os.path.join(out, f"stubs-{linker}.so")
        rc, _, err = run([cc, "-shared", f"-fuse-ld={linker}", "-Wl,-z,text", "-nostdlib", "-o", so, obj, data_obj])
        if rc != 0:
            failures.append(f"stubs.o does not link with {linker}: {err.strip()[:300]}")
            continue
        rc, text, err = run([sys.executable, "-I", gate, so])
        if rc != 0:
            failures.append(f"stubs-{linker}.so: ISA gate: {(text + err).strip()[-300:]}")
        result[f"linked with {linker}"] = True
    return result


def check_relocations(path, failures):
    counts = {"refused": 0, "written": 0}
    with open(path) as f:
        for line in f:
            name, expected, result = line.rstrip("\n").split("\t")
            refused = result.startswith("refused:")
            counts["refused" if refused else "written"] += 1
            if expected == "reject" and not (refused and f"'{name}'" in result):
                failures.append(f"relocation case {name}: {result}, expected a refusal that names the node")
            if expected == "accept" and refused:
                failures.append(f"relocation case {name}: {result}, expected an object")
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", required=True)
    parser.add_argument("--gate", required=True)
    args = parser.parse_args()
    failures = []
    summary = {
        "emitter": check_emitter(os.path.join(args.out, "emitter.tsv"), failures),
        "stubs": check_nodes(os.path.join(args.out, "nodes.tsv"), failures),
        "object": check_object(args.out, args.gate, os.path.join(args.out, "nodes.tsv"), failures),
        "relocations": check_relocations(os.path.join(args.out, "relocations.tsv"), failures),
    }
    summary["failures"] = failures
    with open(os.path.join(args.out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    for failure in failures:
        print(f"FAIL {failure}")
    if failures:
        print(f"ERROR: {len(failures)} checks of the ARMv6 stubs failed")
        return 1
    print(f"PASS stub-encodings: {summary['emitter']['cases']} emitter cases match LLVM MC, "
          f"{summary['emitter']['rejected']} rejected; {sum(summary['stubs']['kinds'].values())} stubs of "
          f"{len(summary['stubs']['kinds'])} kinds follow the A32 contract; stubs.o passes the gate and links; "
          f"the object writer refuses {summary['relocations']['refused']} relocations in code")
    return 0


if __name__ == "__main__":
    sys.exit(main())
