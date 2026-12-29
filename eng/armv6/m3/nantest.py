#!/usr/bin/env python3
"""Checks that the ARMv6 JIT compiles tests for NaN to integer instructions.

    nantest.py EXECUTABLE...

EXECUTABLE is a gate link of nanbits. Its tests for NaN, and double.IsNaN and float.IsNaN where they are not
inlined, must not compare in the VFP, which leaves a NaN to the kernel, and must have the instructions of
CodeGen::genCodeForNaNTest or call one of those that has them.
"""
import re
import subprocess
import sys

# How many overloads of each method of nanbits test for NaN.
METHODS = {"IsNaN": 2, "IsNotNaN": 2, "EqualsItself": 2, "Branch": 2, "Select": 1, "EitherIsNaN": 1, "Replace": 1,
           "StaticIsNaN": 1, "StaticSingleIsNaN": 1}
LIBRARY = re.compile(r"(?:_fram0)?(?:Double|Single)__IsNaN$")
INTEGER_TEST = re.compile(r"(?:rsbs (\w+), \1, #-16777216|cmp (\w+), \w+)\nsbcs (\w+), \3, \3(?:\n|$)")


def run(*command):
    return subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True).stdout


def code_of(path, address, size):
    """The instructions of the method, also those after a literal in it."""
    listing = run("llvm-objdump", "-d", "--no-show-raw-insn", "--mattr=+vfp2", f"--start-address=0x{address:x}",
                  f"--stop-address=0x{address + size:x}", path)
    return "\n".join(" ".join(line.split(":", 1)[1].split("@")[0].split())
                     for line in listing.splitlines() if re.match(r"\s*[0-9a-f]+:\s", line))


def check(path):
    symbols = {}
    for line in run("llvm-nm", "-S", path).splitlines():
        field = line.split()
        if len(field) == 4 and field[2] in "tT":
            symbols[field[3]] = int(field[0], 16), int(field[1], 16)
    tests = sorted(name for name in symbols if re.fullmatch(r"(?:Double|Single)__IsNaN", name))
    problems = []
    for method, count in METHODS.items():
        found = sorted(name for name in symbols if re.fullmatch(rf"nanbits_Program__{method}(?:_\d+)?", name))
        tests += found
        if len(found) != count:
            problems.append(f"{len(found)} methods {method}, expected {count}")
    integer = 0
    for name in tests:
        text = code_of(path, *symbols[name])
        if re.search(r"^vcmp", text, re.M):
            problems.append(f"{name} compares in the VFP")
        if INTEGER_TEST.search(text):
            integer += 1
        elif not any(LIBRARY.match(target) for target in re.findall(r"^bl? .*<(\w+)>", text, re.M)):
            problems.append(f"{name} has no integer test for NaN")
    print(f"{'FAIL' if problems else 'PASS'} {path}: {len(tests)} methods test for NaN, {integer} in integer registers")
    for problem in problems:
        print(f"  {problem}")
    return not problems


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    passed = [check(path) for path in sys.argv[1:]]
    raise SystemExit(0 if all(passed) else 1)


main()
