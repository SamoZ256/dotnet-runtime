#!/usr/bin/env python3
"""Checks that a cross build took nothing from the build host but the compiler.

  build-hygiene.py --sysroot DIR --root DIR... [--require FLAG...] [--forbid REGEX...] OBJDIR...

For every command in OBJDIR/compile_commands.json, the include directories must lie in the
sysroot, under a --root or in the compiler's resource directory, --sysroot must name the
sysroot, every --require flag must be present, and no argument may match a --forbid
pattern. Every header that ninja recorded as a dependency (ninja -t deps) must lie in the
same places. Exits with status 1 if anything was found.
"""
import argparse
import json
import os
import re
import shlex
import subprocess
import sys

INCLUDE_FLAGS = ("-I", "-isystem", "-iquote", "-idirafter", "--include-directory=")


def under(path, roots):
    path = os.path.realpath(path)
    return any(path == root or path.startswith(root + os.sep) for root in roots)


def include_dirs(args, directory):
    """Yields the include directories of a compiler command line."""
    i = 0
    while i < len(args):
        arg = args[i]
        for flag in INCLUDE_FLAGS:
            if arg == flag and i + 1 < len(args):
                i += 1
                yield os.path.join(directory, args[i])
                break
            if arg.startswith(flag) and len(arg) > len(flag):
                yield os.path.join(directory, arg[len(flag):])
                break
        i += 1


def check_commands(objdir, sysroot, roots, require, forbid, problems):
    with open(os.path.join(objdir, "compile_commands.json")) as f:
        entries = json.load(f)
    for entry in entries:
        args = entry.get("arguments") or shlex.split(entry["command"])
        source = entry["file"]
        sysroots = [a.split("=", 1)[1] for a in args if a.startswith("--sysroot=")]
        sysroots += [args[i + 1] for i, a in enumerate(args[:-1]) if a == "--sysroot"]
        if [os.path.realpath(s) for s in sysroots] != [sysroot]:
            problems.append(f"{source}: --sysroot is {sysroots or 'missing'}")
        for flag in require:
            if flag not in args:
                problems.append(f"{source}: missing {flag}")
        for pattern in forbid:
            for arg in args:
                if pattern.search(arg):
                    problems.append(f"{source}: forbidden argument {arg}")
        for folder in include_dirs(args, entry["directory"]):
            if not under(folder, roots):
                problems.append(f"{source}: include directory outside the allowed roots: {folder}")
    return len(entries)


def check_deps(objdir, roots, problems):
    deps = subprocess.run(["ninja", "-C", objdir, "-t", "deps"], capture_output=True, text=True, check=True).stdout
    headers = set()
    target = None
    for line in deps.splitlines():
        if not line.startswith(" ") and ":" in line:
            target = line.split(":", 1)[0]
        elif line.strip():
            headers.add((target, os.path.normpath(os.path.join(objdir, line.strip()))))
    seen = set()
    for target, header in sorted(headers):
        if header not in seen and not under(header, roots):
            seen.add(header)
            problems.append(f"{target}: depends on {header}")
    return len(headers)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--sysroot", required=True)
    parser.add_argument("--root", action="append", default=[])
    parser.add_argument("--require", action="append", default=[])
    parser.add_argument("--forbid", action="append", default=[])
    parser.add_argument("objdirs", nargs="+")
    args = parser.parse_args()
    sysroot = os.path.realpath(args.sysroot)
    resource = subprocess.run(["clang", "-print-resource-dir"], capture_output=True, text=True,
                              check=True).stdout.strip()
    roots = [sysroot, os.path.realpath(resource)] + [os.path.realpath(r) for r in args.root]
    forbid = [re.compile(p) for p in args.forbid]
    problems = []
    for objdir in args.objdirs:
        commands = check_commands(objdir, sysroot, roots, args.require, forbid, problems)
        headers = check_deps(objdir, roots, problems)
        print(f"{objdir}: {commands} compile commands, {headers} header dependencies")
    for problem in problems[:200]:
        print(problem)
    if problems:
        print(f"FAIL: {len(problems)} problems", file=sys.stderr)
        return 1
    print("PASS: the build used only the sysroot, the repository and the compiler's own headers")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(2)
