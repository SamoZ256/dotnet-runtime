#!/usr/bin/env python3
"""Turns the oracle's vectors into the execution harness's job file, and checks the
harness's output against the oracle's results. Run through run.sh.

The harness maps the code of the method in its ILC object as it is, so it only runs methods without
relocations. A method with relocations (calls, addresses) needs a link: it is listed in
FILE.needs-link and reported, but not run here.

  vectors.py jobs --mode armv6|armv7 --manifest TSV --expected JSON --methods DIR --jobs FILE
  vectors.py compare --mode armv6|armv7 --manifest TSV --expected JSON --jobs FILE
                     --output HARNESS_OUTPUT --out DIR
  vectors.py selftest --mode armv6|armv7 --jobs FILE [--output HARNESS_OUTPUT]
                     writes, then checks, small methods that break each rule the harness
                     enforces, so that a harness that checks nothing fails

Arguments are placed as the managed ARM32 convention (AAPCS-VFP) does: 32-bit values and
byrefs in r0-r3, int64 in an even register pair, float and double in s0-s15/d0-d7 with
back-filling, and the rest on the stack, 8-byte aligned for 64-bit values; once a
floating-point argument is on the stack, all later ones are too. Results are compared at
the width of the return type, and results narrower than a word must also be extended to 32
bits in r0; floats bit for bit, except that any NaN matches a NaN.
"""
import argparse
import json
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "corpus"))
import manifest  # noqa: E402

WIDTH = {"bool": 8, "int8": 8, "uint8": 8, "int16": 16, "uint16": 16, "char": 16, "int32": 32, "uint32": 32,
         "int64": 64, "uint64": 64, "float32": 32, "float64": 64}
SIGNED = {"int8", "int16", "int32", "int64"}
OPTS = ("minopts", "fullopts")
# Argument registers the method does not take hold these values.
UNUSED_CORE = [0xDEAD0000 + i for i in range(4)]
UNUSED_VFP = [0x7FF4DEAD00000000 + i for i in range(8)]
FPSCR = 0


def safe_name(text):
    return re.sub(r"[^A-Za-z0-9._-]", "_", text)


def locations(params):
    """One location per parameter: ('r', first, count), ('s', n), ('d', n) or ('stack', word, count)."""
    ncrn, nsaa, spilled = 0, 0, False
    free = [True] * 16
    result = []
    for p in params:
        kind = "word" if p.startswith("ref ") else {"int64": "pair", "uint64": "pair", "float32": "s",
                                                    "float64": "d"}.get(p, "word")
        if kind in ("s", "d"):
            step = 1 if kind == "s" else 2
            slot = next((i for i in range(0, 16, step) if all(free[i:i + step])), None) if not spilled else None
            if slot is None:
                spilled = True
                nsaa += nsaa % step
                result.append(("stack", nsaa, step))
                nsaa += step
            else:
                free[slot:slot + step] = [False] * step
                result.append(("s", slot) if kind == "s" else ("d", slot // 2))
        elif kind == "pair":
            ncrn += ncrn % 2
            if ncrn + 2 <= 4:
                result.append(("r", ncrn, 2))
                ncrn += 2
            else:
                ncrn = 4
                nsaa += nsaa % 2
                result.append(("stack", nsaa, 2))
                nsaa += 2
        elif ncrn < 4:
            result.append(("r", ncrn, 1))
            ncrn += 1
        else:
            result.append(("stack", nsaa, 1))
            nsaa += 1
    return result, nsaa


def extend(value, t):
    """The 32-bit word (or 64-bit value) that carries value of type t, extended as AAPCS
    requires for types narrower than a word."""
    bits = WIDTH[t]
    if t in SIGNED and value >> (bits - 1) & 1:
        value -= 1 << bits
    return value & (0xFFFFFFFFFFFFFFFF if bits == 64 else 0xFFFFFFFF)


def vector_line(index, params, args):
    locs, stack_words = locations(params)
    core = list(UNUSED_CORE)
    vfp = list(UNUSED_VFP)
    stack = [0] * stack_words
    buffers = []
    for p, loc, arg in zip(params, locs, args):
        if p.startswith("ref "):
            pointee = p[4:]
            if arg.startswith("pattern:"):
                size, init = int(arg.split(":")[1]), "-"
            else:
                size = WIDTH[pointee] // 8
                init = int(arg, 16).to_bytes(size, "little").hex().upper()
            slot = loc[1] if loc[0] == "r" else 100 + loc[1]
            buffers.append(f"{slot:x} {size:x} {init}")
            words = [0]
        elif WIDTH[p] == 64:
            value = int(arg, 16)
            words = [value & 0xFFFFFFFF, value >> 32]
        else:
            words = [extend(int(arg, 16), p)]
        if loc[0] == "r":
            core[loc[1]:loc[1] + loc[2]] = words
        elif loc[0] == "stack":
            stack[loc[1]:loc[1] + loc[2]] = words
        elif loc[0] == "d":
            vfp[loc[1]] = words[0] | words[1] << 32
        else:
            d, high = divmod(loc[1], 2)
            vfp[d] = (vfp[d] & (0xFFFFFFFF << (0 if high else 32))) | (words[0] << (32 if high else 0))
    fields = ["V", f"{index:x}", f"{FPSCR:x}"] + [f"{w:x}" for w in core] + [f"{d:x}" for d in vfp]
    fields += [f"{len(stack):x}"] + [f"{w:x}" for w in stack] + [f"{len(buffers):x}"] + buffers
    return " ".join(fields)


def executable_methods(rows, expected):
    """(row, opt) for each level at which a row compiles, if the harness can pass its vectors."""
    return [(r, opt) for r in rows for opt in OPTS if manifest.level_status(r["status"], opt) == "ok"
            and not r["vectors"].startswith("none:") and r["id"] in expected]


def method_results(methods):
    compiled = {}
    with open(os.path.join(methods, "results.jsonl")) as f:
        for line in f:
            r = json.loads(line)
            compiled[(r["id"], r["opt"])] = r
    return compiled


def write_jobs(args):
    rows = manifest.read_manifest(args.manifest)
    with open(args.expected) as f:
        expected = json.load(f)["methods"]
    compiled = method_results(args.methods)
    thumb = 1 if args.mode == "armv7" else 0
    count = 0
    needs_link = []
    with open(args.jobs, "w") as out:
        for row, opt in executable_methods(rows, expected):
            params, _ = manifest.parameters(row["signature"])
            r = compiled.get((row["id"], opt))
            path = os.path.join(args.methods, "rows", safe_name(row["id"]), opt, "object.hex")
            if not r or not r.get("compiled") or not os.path.exists(path):
                continue
            if r.get("relocations"):
                needs_link.append(f"{row['id']} {opt}\n")
                continue
            with open(path) as f:
                code = f.read().strip()
            out.write(f"M {row['id']} {opt} {thumb} {code}\n")
            for i, v in enumerate(expected[row["id"]]["vectors"]):
                out.write(vector_line(i, params, v["args"]) + "\n")
            out.write("E\n")
            count += 1
    with open(args.jobs + ".needs-link", "w") as out:
        out.writelines(needs_link)
    print(f"{count} methods in {args.jobs}; {len(needs_link)} need a link")


def same_value(actual, expected, t):
    bits = WIDTH[t]
    mask = (1 << bits) - 1
    actual &= mask
    if t == "float32" and (expected >> 23 & 0xFF) == 0xFF and expected & 0x7FFFFF:
        return (actual >> 23 & 0xFF) == 0xFF and actual & 0x7FFFFF != 0
    if t == "float64" and (expected >> 52 & 0x7FF) == 0x7FF and expected & 0xFFFFFFFFFFFFF:
        return (actual >> 52 & 0x7FF) == 0x7FF and actual & 0xFFFFFFFFFFFFF != 0
    return actual == expected & mask


def returned(t, r0, r1, d0):
    if t == "float64":
        return d0
    if t == "float32":
        return d0 & 0xFFFFFFFF
    if WIDTH[t] == 64:
        return r0 | r1 << 32
    return r0


def struct_changes(text):
    if text == "-":
        return []
    runs = []
    for run in text.split(","):
        offset, data = run.split(":")
        runs.append([int(offset), data.upper()])
    return runs


def compare(args):
    rows = {r["id"]: r for r in manifest.read_manifest(args.manifest)}
    with open(args.expected) as f:
        expected = json.load(f)["methods"]
    jobs = {}
    with open(args.jobs) as f:
        for line in f:
            if line.startswith("M "):
                _, id_, opt, _, _ = line.split(" ", 4)
                jobs[(id_, opt)] = {"id": id_, "opt": opt, "mode": args.mode, "vectors": 0, "errors": []}
    seen = set()
    with open(args.output, errors="replace") as f:
        for line in f:
            fields = line.split()
            if len(fields) < 3 or fields[0] not in "RADX" or (fields[1], fields[2]) not in jobs:
                continue
            result = jobs[(fields[1], fields[2])]
            if fields[0] == "X":
                result["errors"].append("crashed: " + " ".join(fields[3:]))
            elif fields[0] == "A":
                result["errors"].append(f"vector {fields[3]}: " + " ".join(fields[4:]))
            elif fields[0] == "D":
                result["done"] = True
            else:
                index = int(fields[3])
                seen.add((result["id"], result["opt"], index))
                result["vectors"] += 1
                check_vector(result, rows[result["id"]], expected[result["id"]]["vectors"][index], index, fields[4:])
    results = sorted(jobs.values(), key=lambda r: (r["id"], r["opt"]))
    for r in results:
        if not r.get("done") and not any(e.startswith("crashed") for e in r["errors"]):
            r["errors"].append("the harness did not finish the method")
        wanted = len(expected[r["id"]]["vectors"])
        if r["vectors"] != wanted:
            r["errors"].append(f"{r['vectors']} of {wanted} vectors ran")
        r.pop("done", None)
    needs_link = set()
    if os.path.exists(args.jobs + ".needs-link"):
        with open(args.jobs + ".needs-link") as f:
            needs_link = {tuple(line.split()) for line in f if line.strip()}
    missing = [(r["id"], opt) for r, opt in executable_methods(rows.values(), expected)
               if (r["id"], opt) not in jobs and (r["id"], opt) not in needs_link]
    os.makedirs(args.out, exist_ok=True)
    failed = 0
    with open(os.path.join(args.out, "results.jsonl"), "w") as f:
        for r in results:
            r["result"] = "fail" if r["errors"] else "pass"
            failed += bool(r["errors"])
            f.write(json.dumps(r) + "\n")
        for id_, opt in missing:
            f.write(json.dumps({"id": id_, "opt": opt, "mode": args.mode, "result": "fail",
                                "errors": ["not compiled, so not run"]}) + "\n")
        for id_, opt in sorted(needs_link):
            f.write(json.dumps({"id": id_, "opt": opt, "mode": args.mode, "result": "needs link",
                                "errors": []}) + "\n")
    summary = {"mode": args.mode, "methods": len(results), "passed": len(results) - failed, "failed": failed,
               "not_compiled": len(missing), "needs_link": len(needs_link),
               "vectors": sum(r["vectors"] for r in results)}
    with open(os.path.join(args.out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    for r in results:
        if r["errors"]:
            print(f"FAIL {r['id']} {r['opt']}: " + "; ".join(r["errors"][:3]))
    for id_, opt in missing:
        print(f"FAIL {id_} {opt}: not compiled, so not run")
    print(f"{args.mode}: {summary['passed']} of {len(results)} methods matched the oracle on all "
          f"{summary['vectors']} vectors; {len(missing)} 'ok' methods were not compiled, {len(needs_link)} "
          f"have relocations and need a link")
    sys.exit(1 if failed or missing else 0)


def check_vector(result, row, vector, index, fields):
    params, ret = manifest.parameters(row["signature"])
    errors = result["errors"]
    if len(errors) > 20:
        return
    r0, r1, d0 = int(fields[0], 16), int(fields[1], 16), int(fields[2], 16)
    buffers = fields[3:]
    args = ", ".join(vector["args"])
    if ret != "void":
        want = int(vector["ret"], 16)
        got = returned(ret, r0, r1, d0)
        if not same_value(got, want, ret):
            errors.append(f"vector {index} ({args}): returned 0x{got & ((1 << WIDTH[ret]) - 1):x}, expected 0x{want:x}")
        elif WIDTH[ret] < 32 and got != extend(want, ret):
            errors.append(f"vector {index} ({args}): returned r0 = 0x{got:08x}, which is not 0x{want:x} extended to 32 bits")
    refs = [(p, out) for p, out in zip(params, vector["out"]) if p.startswith("ref ")]
    if len(refs) != len(buffers):
        errors.append(f"vector {index}: {len(buffers)} buffers for {len(refs)} byref arguments")
        return
    for (p, want), got in zip(refs, buffers):
        pointee = p[4:]
        if pointee in WIDTH:
            value = int.from_bytes(bytes.fromhex(got), "little")
            if not same_value(value, int(want, 16), pointee):
                errors.append(f"vector {index} ({args}): {p} is 0x{value:x} after the call, expected {want}")
        elif struct_changes(got) != [[o, d.upper()] for o, d in want]:
            errors.append(f"vector {index}: {p} changed at {got}, expected {want}")


TRIPLES = {"armv6": ["-triple=armv6kz-linux-gnueabihf", "-mcpu=arm1176jzf-s", "-mattr=+vfp2"],
           "armv7": ["-triple=thumbv7a-linux-gnueabihf", "-mcpu=cortex-a7"]}
# Name, instructions, extra vector fields (stack words, buffers), the harness output it must give.
SELFTESTS = [
    ("ret42", ["mov r0, #42", "bx lr"], "0 0", r"^R selftest ret42 0 0000002A DEAD0001 "),
    ("r4", ["mov r4, #0", "bx lr"], "0 0", r"^A selftest r4 0 r4 changed"),
    ("r11", ["mov r11, #0", "bx lr"], "0 0", r"^A selftest r11 0 r11 changed"),
    ("d8", ["vmov.f64 d8, d0", "bx lr"], "0 0", r"^A selftest d8 0 d8 changed"),
    ("d15", ["vmov.f64 d15, d0", "bx lr"], "0 0", r"^A selftest d15 0 d15 changed"),
    ("fpscr-mode", ["vmrs r1, fpscr", "orr r1, r1, #0x400000", "vmsr fpscr, r1", "bx lr"], "0 0",
     r"^A selftest fpscr-mode 0 FPSCR changed"),
    ("fpscr-status", ["vmrs r1, fpscr", "orr r1, r1, #0xf0000000", "orr r1, r1, #0x9f", "vmsr fpscr, r1", "bx lr"],
     "0 0", r"^R selftest fpscr-status 0 "),
    ("sp", ["sub sp, sp, #8", "bx lr"], "0 0", r"^A selftest sp 0 sp is 0x"),
    ("caller-stack", ["str r0, [sp, #8]", "bx lr"], "2 1 2 0", r"^A selftest caller-stack 0 the caller's stack changed"),
    ("stack-argument", ["ldr r0, [sp, #4]", "bx lr"], "2 11 1234 0", r"^R selftest stack-argument 0 00001234 "),
    ("buffer", ["str r1, [r0, #4]", "bx lr"], "0 1 0 4 -", r"^A selftest buffer 0 a write outside buffer 0"),
    ("vfp-result", ["vmov.f64 d0, d1", "bx lr"], "0 0", r"^R selftest vfp-result 0 \S+ \S+ 7FF4DEAD00000001"),
    ("crash", ["trap", "bx lr"], "0 0", r"^X selftest crash vector 0: signal 4 .* at pc code\+0x0,"),
]


def selftest_jobs(args):
    thumb = 1 if args.mode == "armv7" else 0
    with open(args.jobs, "w") as out:
        for name, code, extra, _ in SELFTESTS:
            source = ".syntax unified\n" + ("" if thumb else ".arm\n") + "".join(f"{line}\n" for line in code)
            p = subprocess.run(["llvm-mc", "-show-encoding", *TRIPLES[args.mode]], input=source, capture_output=True,
                               text=True)
            encodings = re.findall(r"@ encoding: \[([^\]]*)\]", p.stdout)
            if p.returncode != 0 or len(encodings) != len(code):
                sys.exit(f"cannot assemble the {name} self-test: {p.stderr.strip()}")
            hexcode = "".join(b.strip()[2:].zfill(2) for e in encodings for b in e.split(","))
            core = " ".join(f"{w:x}" for w in UNUSED_CORE)
            vfp = " ".join(f"{d:x}" for d in UNUSED_VFP)
            out.write(f"M selftest {name} {thumb} {hexcode}\nV 0 {FPSCR:x} {core} {vfp} {extra}\nE\n")


def selftest_check(args):
    with open(args.output, errors="replace") as f:
        output = f.read()
    failed = 0
    for name, _, _, expected in SELFTESTS:
        lines = [line for line in output.splitlines() if line.split(" ")[1:3] == ["selftest", name]]
        found = any(re.search(expected, line) for line in lines)
        clean = expected.startswith("^R") and not any(line.startswith(("A ", "X ")) for line in lines)
        if found and (clean or not expected.startswith("^R")):
            print(f"ok   {name}: {next(line for line in lines if re.search(expected, line))[:120]}")
        else:
            failed += 1
            print(f"FAIL {name}: expected /{expected}/, the harness printed: {' | '.join(lines)[:300]}")
    sys.exit(1 if failed else 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("command", choices=("jobs", "compare", "selftest"))
    parser.add_argument("--mode", choices=("armv6", "armv7"), required=True)
    parser.add_argument("--manifest")
    parser.add_argument("--expected")
    parser.add_argument("--methods")
    parser.add_argument("--jobs", required=True)
    parser.add_argument("--output")
    parser.add_argument("--out")
    args = parser.parse_args()
    if args.command == "jobs":
        write_jobs(args)
    elif args.command == "selftest":
        if args.output:
            selftest_check(args)
        else:
            selftest_jobs(args)
    else:
        compare(args)


if __name__ == "__main__":
    main()
