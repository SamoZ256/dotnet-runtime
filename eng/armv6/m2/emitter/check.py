#!/usr/bin/env python3
"""Checks the A32 emitter unit tests of the ARMv6 cross JIT (src/coreclr/jit/codegenarmv6test.cpp).
Run through run.sh.

  check.py --out DIR --gate GATE --repo REPO SECTION...
  check.py --list

DIR/SECTION holds the ILC run of one section: ilc.log, status (the exit status), jit.txt (JitStdOutFile)
and code.hex (JitRawHexCode). The test prints an A32TEST record for every instruction it emits.

A positive section must compile. The words between the start marker (INS_bkpt twice, 0xE7F001F0, then
'mov r12, #83', 0xE3A0C053) and the end marker ('mov r12, #69', 0xE3A0C045, then INS_bkpt twice) are
paired with the records by index, and every word must:
  1. equal what LLVM MC assembles from its record (ARMv6KZ, ARM1176, the ISA gate's strict features);
  2. equal what GNU as assembles from it, apart from the equivalent encodings in GNU_EQUIVALENT;
  3. decode with LLVM MC to text that LLVM MC assembles back to the same word;
  4. pass the ISA gate with --relocations armv6, written as an .inst word.
A record that refers to the undefined symbol 'target' ('bl target', '.word target - .') describes a
word with a relocation. The assemblers must give it the relocation that ILC writes for the word in its
object (DIR/SECTION/host.o), and the word they assemble is compared with the word in that object, which
holds the relocation's inline addend. A '.word' record is data: it is not decoded, and the gate gets it
as data.
A negative section must fail the compilation at the NYI_ARMV6, or at the check that also stops a Release
JIT, that NEGATIVE names, after its A32NEG line. ILC must exit with 1 and report the method as failed with
the Checked JIT's assertion, at a source line that the check finds in REPO. The predicates section must
agree with whether LLVM MC accepts each value in the instructions of IMM_PREDICATES and OFF_PREDICATES; the
predicates in CONSERVATIVE may reject values that A32 encodes, but never accept one it does not.

Writes DIR/results.jsonl (a line per record, negative section and predicate) and DIR/summary.json.
The exit status is 1 if any check failed.
"""
import argparse
import collections
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

POSITIVE = ["dp-imm", "dp-reg-shift", "dp-reg-shiftreg", "mul", "ext", "mem-am2", "mem-am3", "ldm", "branch",
            "address", "label", "call", "excl", "barrier", "funclet", "localloc", "vfp", "fuzz"]

# The failure each negative section must end in: 'nyi' for NYI_ARMV6, 'noway' for a NO_WAY, unreached or
# noway_assert, which also stop a Release JIT; and text the message must contain.
NEGATIVE = {
    "neg-movw": ("nyi", "Thumb-only instruction"),
    "neg-movt": ("nyi", "Thumb-only instruction"),
    "neg-mov-imm16": ("nyi", "mov immediate cannot be encoded"),
    # ARM32 always divides with helpers (USE_HELPERS_FOR_INT_DIV), so the emitter has no sdiv or udiv.
    "neg-sdiv": ("noway", "unreached"),
    "neg-udiv": ("noway", "unreached"),
    "neg-ubfx": ("nyi", "Thumb-only instruction"),
    "neg-sbfx": ("nyi", "Thumb-only instruction"),
    "neg-bfi": ("nyi", "Thumb-only instruction"),
    "neg-bfc": ("nyi", "Thumb-only instruction"),
    "neg-mls": ("nyi", "Thumb-only instruction"),
    # The A32 barrier is a CP15 operation on a register that holds zero, which methods with barriers reserve.
    "neg-dmb": ("nyi", "dmb with a barrier option"),
    "neg-barrier-unreserved": ("noway", "(regSet.rsMaskResvd & RBM_OPT_RSVD) != 0"),
    "neg-cbz": ("nyi", "cbz/cbnz"),
    "neg-cbnz": ("nyi", "cbz/cbnz"),
    "neg-tbb": ("nyi", "Thumb-only instruction"),
    "neg-tbh": ("nyi", "Thumb-only instruction"),
    "neg-nopw": ("nyi", "Thumb-only instruction"),
    "neg-pld": ("nyi", "Thumb-only instruction"),
    "neg-adr": ("nyi", "Thumb-only instruction"),
    "neg-orn": ("nyi", "Thumb-only instruction"),
    "neg-orn-imm": ("nyi", "and/bic/orr immediate cannot be encoded"),
    "neg-addw": ("nyi", "add/sub immediate cannot be encoded"),
    "neg-subw": ("nyi", "add/sub immediate cannot be encoded"),
    "neg-cmp-imm": ("nyi", "cmp immediate cannot be encoded"),
    "neg-tst-imm": ("nyi", "cmn/tst/teq immediate cannot be encoded"),
    "neg-mvn-imm": ("nyi", "mvn immediate cannot be encoded"),
    "neg-eor-imm": ("nyi", "rsb/adc/eor/sbc immediate cannot be encoded"),
    "neg-ldrex-offset": ("nyi", "ldrex with an offset"),
    "neg-ldrexd-odd": ("noway", "A32 LDREXD needs an even/odd register pair"),
    "neg-ldrd": ("nyi", "ldrd/strd"),
    "neg-strd": ("nyi", "ldrd/strd"),
    # The emitter's store exclusive has no status register operand, so 'strex Rd, Rt, [Rn]' with Rd equal
    # to Rt or Rn cannot even be asked for.
    "neg-strex": ("nyi", "strex"),
    "neg-strexb": ("nyi", "strexb"),
    "neg-strexh": ("nyi", "strexh"),
    "neg-strexd": ("nyi", "strexd"),
    "neg-ldrh-scaled": ("nyi", "Scaled index register in a halfword or signed byte access"),
    "neg-pc-operand": ("noway", "PC operand in an A32 data processing instruction"),
    "neg-pc-dest": ("noway", "PC operand in an A32 data processing instruction"),
    "neg-pc-index": ("noway", "PC index register in an A32 load/store"),
    "neg-pc-base": ("nyi", "PC-relative load"),
    "neg-pc-literal": ("nyi", "PC-relative load"),
    "neg-pc-vldr": ("nyi", "PC-relative load"),
    "neg-writeback-base": ("noway", "writeback of the transferred register"),
    "neg-stm-base": ("noway", "A32 load/store multiple with writeback of a listed base register"),
    "neg-push-sp": ("noway", "SP in the register list"),
    "neg-pop-sp": ("noway", "SP in the register list"),
    # ARM32 codegen reaches statics through relocatable handles, never through emitIns_R_C.
    "neg-static-field-address": ("nyi", "Static field address"),
}

# Each predicate is checked against LLVM MC: the value is valid if every template assembles. 'same' also
# requires the instruction LLVM MC encodes to have the template's mnemonic, where LLVM MC would otherwise
# take an alias (add #-4 as sub #4, and #~x as bic #x, adc #~x as sbc #x, ...) that the emitter does not.
IMM_PREDICATES = {
    "modimm": (["eor r0, r1, #{v}"], "same"),
    "alu": (["eor r0, r1, #{v}"], "same"),
    "mov": (["mov r0, #{v}"], "any"),
    "add": (["add r0, r1, #{v}"], "any"),
    "add.s": (["adds r0, r1, #{v}"], "any"),
    "cmp": (["cmp r0, #{v}"], "any"),
    "addsp": (["add sp, sp, #{v}"], "same"),
    "vi.add": (["add r0, r1, #{v}"], "any"),
    "vi.sub": (["sub r0, r1, #{v}"], "any"),
    "vi.cmp": (["cmp r0, #{v}"], "any"),
    "vi.cmn": (["cmn r0, #{v}"], "any"),
    "vi.and": (["and r0, r1, #{v}"], "any"),
    "vi.bic": (["bic r0, r1, #{v}"], "any"),
    "vi.orr": (["orr r0, r1, #{v}"], "same"),
    "vi.orn": (["orn r0, r1, #{v}"], "same"),
    "vi.mvn": (["mvn r0, #{v}"], "any"),
    "vi.mov": (["mov r0, #{v}"], "any"),
    "vi.eor": (["eor r0, r1, #{v}"], "same"),
    "vi.tst": (["tst r0, #{v}"], "same"),
    "vi.teq": (["teq r0, #{v}"], "same"),
    "vi.adc": (["adc r0, r1, #{v}"], "same"),
    "vi.sbc": (["sbc r0, r1, #{v}"], "same"),
    "vi.rsb": (["rsb r0, r1, #{v}"], "same"),
    "vi.addw": (["addw r0, r1, #{v}"], "same"),
    "vi.subw": (["subw r0, r1, #{v}"], "same"),
}


def mem(mnemonic, rt="r0"):
    return f"{mnemonic} {rt}, [r1, #{{v}}]"


OFF_PREDICATES = {
    "ldst4": ([mem("ldr"), mem("str")], "same"),
    "ldst2": ([mem("ldrh"), mem("strh"), mem("ldrsh")], "same"),
    # Every byte access, signed or not.
    "ldst1": ([mem("ldrb"), mem("strb"), mem("ldrsb")], "same"),
    "vldst": ([mem("vldr", "d0"), mem("vstr", "d0"), mem("vldr", "s0"), mem("vstr", "s0")], "same"),
    "ldr": ([mem("ldr")], "same"),
    "str": ([mem("str")], "same"),
    "ldrb": ([mem("ldrb")], "same"),
    "strb": ([mem("strb")], "same"),
    "ldrh": ([mem("ldrh")], "same"),
    "strh": ([mem("strh")], "same"),
    "ldrsb": ([mem("ldrsb")], "same"),
    "ldrsh": ([mem("ldrsh")], "same"),
    "ldrd": (["ldrd r2, r3, [r1, #{v}]"], "same"),
    "strd": (["strd r2, r3, [r1, #{v}]"], "same"),
    "vldr": ([mem("vldr", "d0"), mem("vldr", "s0")], "same"),
    "vstr": ([mem("vstr", "d0"), mem("vstr", "s0")], "same"),
    "ldrex": (["ldrex r0, [r1, #{v}]"], "same"),
    "vi.ldr": ([mem("ldr")], "same"),
    "vi.strh": ([mem("strh")], "same"),
    "vi.ldrsb": ([mem("ldrsb")], "same"),
    "vi.vldr": ([mem("vldr", "d0"), mem("vldr", "s0")], "same"),
    "vi.vstr": ([mem("vstr", "d0"), mem("vstr", "s0")], "same"),
    "disp.int": ([mem("ldr"), mem("str")], "same"),
    "disp.ubyte": ([mem("ldrb"), mem("strb")], "same"),
    "disp.byte": ([mem("ldrsb"), mem("strb")], "same"),
    "disp.short": ([mem("ldrsh"), mem("strh")], "same"),
    "disp.ushort": ([mem("ldrh"), mem("strh")], "same"),
    "disp.float": ([mem("vldr", "s0"), mem("vstr", "s0")], "same"),
    "disp.double": ([mem("vldr", "d0"), mem("vstr", "d0")], "same"),
}

# The VFP offset predicates of the Thumb JIT accept 0 to 1020 only, while vldr and vstr also take offsets
# down to -1020. Their callers then compute the address in a register first, which is correct.
CONSERVATIVE = {"vldst", "vi.vldr", "vi.vstr", "disp.float", "disp.double"}

# Encodings in which GNU as may differ from LLVM MC and the JIT, as (reason, predicate on the record text).
# There are none: GNU as encodes every record as LLVM MC does.
GNU_EQUIVALENT = []

BKPT = 0xE7F001F0
# An A32 NOP, which stands in for a data word while the words around it are decoded.
A32_NOP = 0xE320F000
START = [BKPT, BKPT, 0xE3A0C053]
END = [0xE3A0C045, BKPT, BKPT]

BRANCH = re.compile(r"^(b|bl|beq|bne|bhs|blo|bmi|bpl|bvs|bvc|bhi|bls|bge|blt|bgt|ble) \.([+-])(\d+)$")
RECORD = re.compile(r"^A32TEST (\d+) (.*)$")
ENCODING = re.compile(r"^\s*(.*?)\s*@ encoding: \[([^\]]*)\]")
DIAGNOSTIC = re.compile(r"^<stdin>:(\d+):\d+: (error|warning): (.*)$")


def load_gate(path):
    spec = importlib.util.spec_from_file_location("armv6_isa_check", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def run(cmd, stdin=None, timeout=600):
    p = subprocess.run(cmd, input=stdin, capture_output=True, text=True, timeout=timeout)
    return p.returncode, p.stdout, p.stderr


# ---- Assemblers -----------------------------------------------------------------------

def llvm_text(text):
    """LLVM MC does not resolve 'bl .+N' at assembly time, but takes a branch target as the offset from
    the branch + 8."""
    m = BRANCH.match(text)
    if not m:
        return text
    offset = int(m.group(3)) * (-1 if m.group(2) == "-" else 1)
    return f"{m.group(1)} #{offset - 8}"


def section_relocations(ctx, elf, section, start=0, end=None):
    """{word index from start: relocation type} for the relocations of a section in [start, end)."""
    relocations = {}
    for r in elf.find(ctx.gate.SHT_REL) + elf.find(ctx.gate.SHT_RELA):
        if r.info != section.index:
            continue
        entry = 8 if r.type == ctx.gate.SHT_REL else 12
        data = elf.contents(r)
        for i in range(0, len(data) - entry + 1, entry):
            offset = int.from_bytes(data[i:i + 4], "little")
            if offset >= start and (end is None or offset < end):
                relocations[(offset - start) // 4] = data[i + 4]
    return relocations


def text_words(ctx, path):
    """The words of .text of an object, and its relocations by word index."""
    with open(path, "rb") as f:
        elf = ctx.gate.Elf(memoryview(f.read()))
    text = [s for s in elf.sections if s.name == ".text"]
    if len(text) != 1:
        raise ValueError(f"{path} has {len(text)} .text sections")
    data = bytes(elf.contents(text[0]))
    return [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data), 4)], \
        section_relocations(ctx, elf, text[0])


def method_words(ctx, path):
    """The words of the single managed method in an ILC object, and its relocations by word index."""
    with open(path, "rb") as f:
        elf = ctx.gate.Elf(memoryview(f.read()))
    methods = [(sym, elf.sections[sym.shndx]) for sym in elf.symbols() or []
               if sym.type == ctx.gate.STT_FUNC and sym.size and sym.shndx < len(elf.sections)
               and elf.sections[sym.shndx].name == "__managedcode"]
    if len(methods) != 1:
        raise ValueError(f"{len(methods)} managed methods in {path}")
    sym, section = methods[0]
    start = sym.value & ~1
    data = bytes(elf.contents(section)[start:start + sym.size])
    return [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data) - len(data) % 4, 4)], \
        section_relocations(ctx, elf, section, start, start + sym.size)


def assemble(ctx, lines, tool):
    """Assembles one instruction per line. Returns (words, problems, relocations): a word or None per line,
    the diagnostics per line index and the relocation type per line index. A line the assembler rejects is
    replaced by a placeholder word and the rest assembled again, so the words stay in place."""
    problems = collections.defaultdict(list)
    lines = list(lines)
    for _ in range(3):
        with tempfile.TemporaryDirectory(dir=ctx.args.out) as tmp:
            source = os.path.join(tmp, "a.s")
            obj = os.path.join(tmp, "a.o")
            header = [".syntax unified", ".arm", ".text"]
            with open(source, "w") as f:
                f.write("\n".join(header + lines) + "\n")
            if tool == "llvm":
                rc, _, err = run(["llvm-mc", "-filetype=obj", *ctx.gate.STRICT, "-o", obj, source])
                pattern = re.compile(r"^" + re.escape(source) + r":(\d+):\d+: (error|warning): (.*)$")
            else:
                rc, _, err = run([*ctx.gas, "-o", obj, source])
                pattern = re.compile(r"^" + re.escape(source) + r":(\d+): (Error|Warning): (.*)$")
            bad = set()
            for line in err.splitlines():
                m = pattern.match(line)
                if m:
                    index = int(m.group(1)) - len(header) - 1
                    if 0 <= index < len(lines):
                        problems[index].append(f"{tool}: {m.group(2).lower()}: {m.group(3)}")
                        bad.add(index)
            if rc == 0 and not bad:
                words, relocations = text_words(ctx, obj)
                if len(words) != len(lines):
                    raise ValueError(f"{tool} assembled {len(lines)} lines into {len(words)} words")
                return [None if i in problems else w for i, w in enumerate(words)], problems, relocations
            if not bad:
                raise ValueError(f"{tool} failed without a diagnostic for a line: {err.strip()[:300]}")
            for index in bad:
                lines[index] = ".inst 0xffffffff"
    raise ValueError(f"{tool} kept rejecting lines")


def decode(ctx, words):
    """Disassembles each word with LLVM MC. Returns (text or None per word, problems per word index)."""
    problems = collections.defaultdict(list)
    source = "".join(" ".join(f"0x{(w >> s) & 0xFF:02x}" for s in (0, 8, 16, 24)) + "\n" for w in words)
    rc, out, err = run(["llvm-mc", "--disassemble", "-show-encoding", *ctx.gate.STRICT], stdin=source)
    for line in err.splitlines():
        m = DIAGNOSTIC.match(line)
        if m and 1 <= int(m.group(1)) <= len(words):
            problems[int(m.group(1)) - 1].append(f"decode: {m.group(2)}: {m.group(3)}")
    texts = [None] * len(words)
    position = 0
    for line in out.splitlines():
        m = ENCODING.match(line)
        if not m:
            continue
        encoding = bytes(int(b, 16) for b in m.group(2).split(","))
        word = int.from_bytes(encoding, "little") if len(encoding) == 4 else None
        while position < len(words) and words[position] != word:
            problems[position].append("decode: no instruction")
            position += 1
        if position < len(words):
            texts[position] = re.sub(r"\s+", " ", m.group(1).replace("\t", " ")).strip()
            position += 1
    for i in range(position, len(words)):
        problems[i].append("decode: no instruction")
    return texts, problems


def reassemble(ctx, texts):
    """Assembles the decoded texts with LLVM MC. Returns (word or None per text, problems per index)."""
    problems = collections.defaultdict(list)
    lines = [t if t is not None else "nop" for t in texts]
    rc, out, err = run(["llvm-mc", "-show-encoding", *ctx.gate.STRICT],
                       stdin=".syntax unified\n.arm\n" + "".join(t + "\n" for t in lines))
    bad = set()
    for line in err.splitlines():
        m = DIAGNOSTIC.match(line)
        if m and 3 <= int(m.group(1)) < 3 + len(lines):
            index = int(m.group(1)) - 3
            problems[index].append(f"reassemble: {m.group(2)}: {m.group(3)}")
            if m.group(2) == "error":
                bad.add(index)
    words = [None] * len(lines)
    encodings = []
    for line in out.splitlines():
        m = ENCODING.match(line)
        if m:
            encodings.append(bytes(int(b, 16) for b in m.group(2).split(",")))
    good = [i for i in range(len(lines)) if i not in bad]
    if len(good) != len(encodings):
        for i in good:
            problems[i].append(f"reassemble: {len(encodings)} encodings for {len(good)} instructions")
        return words, problems
    for i, encoding in zip(good, encodings):
        words[i] = int.from_bytes(encoding, "little") if len(encoding) == 4 else None
    return words, problems


def gate_violations(ctx, words, data=frozenset(), relocations=None):
    """Runs the ISA gate over the words, the indexes in data as data words, with the relocations given by
    word index. Returns the violations per word index."""
    found = collections.defaultdict(list)
    relocations = relocations or {}
    with tempfile.TemporaryDirectory(dir=ctx.args.out) as tmp:
        source = os.path.join(tmp, "gate.s")
        obj = os.path.join(tmp, "gate.o")
        report = os.path.join(tmp, "gate.json")
        with open(source, "w") as f:
            f.write(".syntax unified\n.arm\n.text\n")
            for i, w in enumerate(words):
                if i in relocations:
                    f.write(f".reloc ., {ctx.gate.relocation_name(relocations[i])}, target\n")
                f.write(f"{'.word' if i in data else '.inst'} 0x{w:08x}\n")
        rc, _, err = run(["llvm-mc", "-filetype=obj", *ctx.gate.STRICT, "-o", obj, source])
        if rc != 0:
            raise ValueError(f"wrapping the words for the ISA gate: {err.strip()[:300]}")
        rc, _, err = run([sys.executable, ctx.args.gate, "--quiet", "--relocations", "armv6", "--json", report, obj],
                         timeout=3600)
        if rc not in (0, 1) or not os.path.exists(report):
            raise ValueError(f"the ISA gate failed to run (exit status {rc}): {err.strip()[:300]}")
        with open(report) as f:
            data = json.load(f)
    for entry in data["inputs"]:
        if entry.get("error"):
            raise ValueError(f"ISA gate: {entry['error']}")
        for member in entry.get("members", []):
            for v in member["violations"]:
                found[(v.get("offset") or 0) // 4].append(f"gate: {v['kind']}: {v.get('text') or ''}")
    return found


# ---- JIT output -----------------------------------------------------------------------

def read_run(ctx, section):
    directory = os.path.join(ctx.args.out, section)

    def read(name):
        path = os.path.join(directory, name)
        return open(path, errors="replace").read() if os.path.exists(path) else ""

    status = read("status").strip()
    return {"status": int(status) if status else None, "log": read("ilc.log"), "text": read("jit.txt"),
            "hex": read("code.hex").strip()}


# How ILC reports the method that a Checked JIT failed to compile for ARMv6: its first assertion, with the
# source location.
FAILED = re.compile(r"^ILC: error IL1005: Code generation failed for method '.*?': Assertion failed '(.*)' in '.*"
                    r" at (\S+\.(?:cpp|h|hpp)):(\d+)$", re.M)


def failure_of(ctx, log):
    """(kind, message, location) of the assertion that failed the compilation in a Checked JIT."""
    failure = FAILED.search(log)
    if not failure:
        return None, None, None
    path, line = failure.group(2), int(failure.group(3))
    if not os.path.exists(path) and "/src/coreclr/" in path:
        path = os.path.join(ctx.args.repo, "src/coreclr", path.split("/src/coreclr/", 1)[1])
    source = ""
    if os.path.exists(path):
        with open(path, errors="replace") as f:
            lines = f.read().splitlines()
        source = lines[line - 1] if line <= len(lines) else ""
    if "NYI_ARMV6(" in source:
        kind = "nyi"
    elif re.search(r"\b(NO_WAY|unreached|noway_assert|NOWAY_MSG|IMPL_LIMITATION)\b", source):
        kind = "noway"
    else:
        kind = "assert"
    return kind, failure.group(1), f"{os.path.relpath(path, ctx.args.repo)}:{line}: {source.strip()}"


def form_of(text):
    """The instruction form of a record: its mnemonic and the shape of its operands."""
    mnemonic, _, operands = text.partition(" ")
    shape = re.sub(r"\{[^}]*\}", "{list}", operands)
    shape = re.sub(r"\.[+-]\d+", "label", shape)
    shape = re.sub(r"#-?\d+", "#", shape)
    shape = re.sub(r"\b(?:r\d+|sp|lr|pc)\b", "R", shape)
    shape = re.sub(r"\bs\d+\b", "S", shape)
    shape = re.sub(r"\bd\d+\b", "D", shape)
    return f"{mnemonic} {shape}".strip()


# ---- Sections -------------------------------------------------------------------------

def check_positive(ctx, section):
    run_ = read_run(ctx, section)
    results = []
    errors = []
    if run_["status"] != 0:
        kind, message, location = failure_of(ctx, run_["log"])
        errors.append(f"the compilation failed (ILC exit status {run_['status']}): {message or run_['log'][-300:]}"
                      + (f" at {location}" if location else ""))
    if f"A32SECTION {section}" not in run_["text"].splitlines():
        errors.append("the JIT did not run the section")
    for line in run_["text"].splitlines():
        if line.startswith("A32ERROR"):
            errors.append(line)
    if errors:
        return [{"section": section, "kind": "section", "errors": errors}]

    records = {}
    for line in run_["text"].splitlines():
        m = RECORD.match(line)
        if m:
            index = int(m.group(1))
            if index in records:
                errors.append(f"two records for index {index}")
            records[index] = m.group(2)
    code = bytes.fromhex(run_["hex"])
    stream = [int.from_bytes(code[i:i + 4], "little") for i in range(0, len(code) - len(code) % 4, 4)]

    def find(marker):
        return [i for i in range(len(stream) - len(marker) + 1) if stream[i:i + len(marker)] == marker]

    starts, ends = find(START), find(END)
    if len(starts) != 1 or len(ends) != 1 or ends[0] < starts[0] + len(START):
        return [{"section": section, "kind": "section",
                 "errors": [f"found {len(starts)} start and {len(ends)} end markers in {len(stream)} words"]}]
    words = stream[starts[0] + len(START):ends[0]]
    first = starts[0] + len(START)
    object_stream, object_relocations = method_words(ctx, os.path.join(ctx.args.out, section, "host.o"))
    if len(object_stream) != len(stream):
        return [{"section": section, "kind": "section",
                 "errors": [f"the object holds {len(object_stream)} words of code, JitRawHexCode {len(stream)}"]}]
    object_words = object_stream[first:ends[0]]
    relocated = {i - first: kind for i, kind in object_relocations.items() if first <= i < ends[0]}
    outside = sorted(i for i in object_relocations if not first <= i < ends[0])
    if outside:
        errors.append(f"relocations outside the tested words, at words {outside[:10]}")
    if set(records) != set(range(len(words))):
        missing = sorted(set(range(len(words))) - set(records))[:10]
        extra = sorted(set(records) - set(range(len(words))))[:10]
        errors.append(f"{len(words)} words and {len(records)} records; words without a record: {missing}, "
                      f"records without a word: {extra}")
    if errors:
        return [{"section": section, "kind": "section", "errors": errors}]

    expected = [records[i] for i in range(len(words))]
    data = {i for i, t in enumerate(expected) if t.startswith(".word")}
    llvm_words, llvm_problems, llvm_relocations = assemble(ctx, [llvm_text(t) for t in expected], "llvm")
    gas_words, gas_problems, gas_relocations = assemble(ctx, expected, "gas")
    decoded, decode_problems = decode(ctx, [A32_NOP if i in data else w for i, w in enumerate(words)])
    reassembled, reassemble_problems = reassemble(ctx, decoded)
    violations = gate_violations(ctx, words, data, relocated)

    for i, (text, word) in enumerate(zip(expected, words)):
        r = {"section": section, "kind": "record", "index": i, "expected": text, "form": form_of(text),
             "word": f"{word:08x}", "decoded": None if i in data else decoded[i], "errors": [], "notes": []}
        # A relocated word is compared in the object, where it holds the relocation's inline addend.
        kind = relocated.get(i)
        if kind is not None or i in llvm_relocations or i in gas_relocations:
            r["relocation"] = ctx.gate.relocation_name(kind) if kind is not None else None
            r["object_word"] = f"{object_words[i]:08x}"
            for tool, relocations in (("llvm-mc", llvm_relocations), ("GNU as", gas_relocations)):
                if relocations.get(i) != kind:
                    name = ctx.gate.relocation_name(relocations[i]) if i in relocations else "no relocation"
                    r["errors"].append(f"{tool} gives {name}, ILC {r['relocation'] or 'no relocation'}")
            word = object_words[i]
        elif object_words[i] != word:
            r["errors"].append(f"the object holds {object_words[i]:08x}")
        r["errors"] += llvm_problems.get(i, [])
        if llvm_words[i] is not None and llvm_words[i] != word:
            r["errors"].append(f"llvm-mc encodes {llvm_words[i]:08x}")
        r["errors"] += [p for p in gas_problems.get(i, []) if ": error:" in p]
        r["notes"] += [p for p in gas_problems.get(i, []) if ": error:" not in p]
        if gas_words[i] is not None and gas_words[i] != word:
            reasons = [reason for reason, applies in GNU_EQUIVALENT if applies(text)]
            if reasons:
                r["notes"].append(f"GNU as encodes {gas_words[i]:08x}: {reasons[0]}")
            else:
                r["errors"].append(f"GNU as encodes {gas_words[i]:08x}")
        if i not in data:
            r["errors"] += decode_problems.get(i, [])
            r["errors"] += reassemble_problems.get(i, [])
            if decoded[i] is not None and reassembled[i] is not None and reassembled[i] != words[i]:
                r["errors"].append(f"'{decoded[i]}' reassembles to {reassembled[i]:08x}")
        r["errors"] += violations.get(i, [])
        results.append(r)
    return results


def check_negative(ctx, section):
    run_ = read_run(ctx, section)
    expected_kind, expected_text = NEGATIVE[section]
    r = {"section": section, "kind": "negative", "expected": f"{expected_kind}: {expected_text}", "errors": [],
         "notes": []}
    if f"A32NEG {section}" not in run_["text"].splitlines():
        r["errors"].append("the JIT did not reach the section")
    if run_["status"] == 0:
        r["errors"].append("the compilation succeeded")
        return r
    kind, message, location = failure_of(ctx, run_["log"])
    r["failure"] = {"kind": kind, "message": message, "location": location, "status": run_["status"]}
    if kind is None or run_["status"] != 1:
        r["errors"].append(f"ILC did not report the method as failed with an assertion and exit with 1 (exit status "
                           f"{run_['status']}): {run_['log'][-300:]}")
    elif kind != expected_kind or expected_text not in (message or ""):
        r["errors"].append(f"failed with {kind} '{message}' at {location}, expected {expected_kind} '{expected_text}'")
    if kind == "nyi" and not (message or "").startswith("NYI_ARMV6: "):
        r["errors"].append(f"an NYI_ARMV6 site reported '{message}'")
    return r


def check_predicates(ctx):
    run_ = read_run(ctx, "predicates")
    if run_["status"] != 0 or "A32SECTION predicates" not in run_["text"].splitlines():
        return [{"section": "predicates", "kind": "section",
                 "errors": [f"the predicates did not run (ILC exit status {run_['status']})"]}]

    answers = {"imm": {}, "off": {}}
    conflicts = []
    for line in run_["text"].splitlines():
        if not line.startswith("A32PRED "):
            continue
        _, kind, value, *pairs = line.split()
        values = {name: int(answer) for name, answer in (p.split("=") for p in pairs)}
        known = answers[kind].setdefault(int(value), values)
        if known != values:
            conflicts.append(f"{kind} {value}: two sets of answers")

    results = []
    for kind, table in (("imm", IMM_PREDICATES), ("off", OFF_PREDICATES)):
        values = sorted(answers[kind])
        accepted = {}
        for templates, mode in table.values():
            for template in templates:
                if (template, mode) not in accepted:
                    accepted[(template, mode)] = llvm_accepts(ctx, template, mode, values)
        for name, (templates, mode) in table.items():
            disagree, conservative = [], 0
            for value in values:
                answer = answers[kind][value].get(name)
                oracle = all(accepted[(t, mode)][value] for t in templates)
                if answer is None:
                    disagree.append(f"{value}: no answer")
                elif bool(answer) != oracle:
                    if name in CONSERVATIVE and not answer:
                        conservative += 1
                    else:
                        disagree.append(f"{value}: the JIT says {answer}, LLVM MC {int(oracle)}")
            results.append({"section": "predicates", "kind": "predicate", "predicate": f"{kind} {name}",
                            "values": len(values), "conservative": conservative, "errors": disagree[:20],
                            "notes": [f"{len(disagree)} disagreements"] if len(disagree) > 20 else []})
    if conflicts:
        results.append({"section": "predicates", "kind": "section", "errors": conflicts[:20]})
    return results


def llvm_accepts(ctx, template, mode, values):
    """{value: whether LLVM MC assembles the template with it (as the same mnemonic for 'same')}."""
    mnemonic = template.split()[0]
    lines = [template.format(v=v) for v in values]
    if template.startswith("ldrex "):
        lines = ["ldrex r0, [r1]" if v == 0 else line for v, line in zip(values, lines)]
    rc, out, err = run(["llvm-mc", "-show-encoding", *ctx.gate.STRICT],
                       stdin=".syntax unified\n.arm\n" + "".join(line + "\n" for line in lines))
    rejected = set()
    for line in err.splitlines():
        m = DIAGNOSTIC.match(line)
        if m and m.group(2) == "error":
            rejected.add(int(m.group(1)) - 3)
    printed = [m.group(1).split()[0] for m in (ENCODING.match(line) for line in out.splitlines()) if m]
    taken = [i for i in range(len(values)) if i not in rejected]
    if len(printed) != len(taken):
        raise ValueError(f"llvm-mc printed {len(printed)} instructions for {len(taken)} accepted '{template}'")
    result = {v: False for v in values}
    for i, name in zip(taken, printed):
        result[values[i]] = (mode == "any") or (name == mnemonic)
    return result


# ---- Driver ---------------------------------------------------------------------------

class Context:
    def __init__(self, args):
        self.args = args
        self.gate = load_gate(args.gate)
        self.gas = ["arm-linux-gnueabihf-as", "-march=armv6kz", "-mfpu=vfpv2", "-mfloat-abi=hard"]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--list", action="store_true", help="print the names of all sections")
    parser.add_argument("--out")
    parser.add_argument("--gate")
    parser.add_argument("--repo")
    parser.add_argument("sections", nargs="*")
    args = parser.parse_args()
    if args.list:
        print("\n".join(POSITIVE + ["predicates"] + sorted(NEGATIVE)))
        return
    if not (args.out and args.gate and args.repo and args.sections):
        parser.error("--out, --gate, --repo and the sections are required")
    ctx = Context(args)

    results = []
    for section in args.sections:
        try:
            if section in POSITIVE:
                results += check_positive(ctx, section)
            elif section == "predicates":
                results += check_predicates(ctx)
            elif section in NEGATIVE:
                results.append(check_negative(ctx, section))
            else:
                results.append({"section": section, "kind": "section", "errors": ["unknown section"]})
        except (ValueError, OSError, subprocess.TimeoutExpired) as e:
            results.append({"section": section, "kind": "section", "errors": [f"check failed: {e}"]})

    summary = {"sections": {}, "forms": {}, "negative": {}, "predicates": {}, "passed": 0, "failed": 0}
    with open(os.path.join(args.out, "results.jsonl"), "w") as f:
        for r in results:
            r["result"] = "fail" if r["errors"] else "pass"
            summary["passed" if r["result"] == "pass" else "failed"] += 1
            s = summary["sections"].setdefault(r["section"], {"passed": 0, "failed": 0})
            s["passed" if r["result"] == "pass" else "failed"] += 1
            if r["kind"] == "record":
                form = summary["forms"].setdefault(r["form"], {"count": 0, "words": set(), "failed": 0})
                form["count"] += 1
                form["words"].add(r["word"])
                form["failed"] += r["result"] == "fail"
            elif r["kind"] == "negative":
                summary["negative"][r["section"]] = r.get("failure", {}).get("kind")
            elif r["kind"] == "predicate":
                summary["predicates"][r["predicate"]] = {"values": r["values"], "conservative": r["conservative"],
                                                         "result": r["result"]}
            f.write(json.dumps(r) + "\n")
    for form in summary["forms"].values():
        form["words"] = len(form["words"])
    with open(os.path.join(args.out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1, sort_keys=True)

    for r in results:
        if r["errors"]:
            where = f"{r['section']} {r.get('index', r.get('predicate', ''))}".strip()
            what = f" '{r['expected']}' ({r['word']})" if r["kind"] == "record" else ""
            print(f"FAIL {where}{what}: " + "; ".join(r["errors"][:3]))
    print(f"{'section':<20} {'passed':>8} {'failed':>8}")
    for name, s in summary["sections"].items():
        print(f"{name:<20} {s['passed']:>8} {s['failed']:>8}")
    print(f"{len(summary['forms'])} instruction forms; {summary['passed']} checks passed, {summary['failed']} failed; "
          f"results in {args.out}/results.jsonl")
    sys.exit(1 if summary["failed"] else 0)


if __name__ == "__main__":
    main()
