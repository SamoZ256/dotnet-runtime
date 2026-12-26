#!/usr/bin/env python3
"""Checks that only the ARMv6 cross JIT is compiled with TARGET_ARMV6.

  jit-defines.py --host ARCH COMPILE_COMMANDS

COMPILE_COMMANDS is the compile_commands.json of a host build of the cross JITs
(build-runtime.sh armv6-jit). Every object of clrjit_unix_armv6_<ARCH> and of
gcinfo_unix_armv6 must be compiled with -DTARGET_ARMV6 and -DTARGET_ARM, and no other
compile command may define or undefine TARGET_ARMV6, in particular none of
clrjit_universal_arm_<ARCH>, the ARMv7 cross JIT. Objects are assigned to their CMake
target by their CMakeFiles/<target>.dir/ path. Exits with status 1 if the check fails.
"""
import argparse
import json
import re
import shlex
import sys

TARGET_DIR = re.compile(r"(?:^|/)CMakeFiles/([^/]+)\.dir/")
ARMV6 = "TARGET_ARMV6"
LIMIT = 20


def output_of(entry, args):
    if "output" in entry:
        return entry["output"]
    for i, arg in enumerate(args):
        if arg == "-o" and i + 1 < len(args):
            return args[i + 1]
    return entry["file"]


def definitions(args):
    """The -D and -U arguments of a command line, as '-DNAME[=VALUE]' or '-UNAME'."""
    result = []
    for i, arg in enumerate(args):
        if arg in ("-D", "-U") and i + 1 < len(args):
            result.append(arg + args[i + 1])
        elif arg.startswith(("-D", "-U")) and len(arg) > 2:
            result.append(arg)
    return result


def name_of(definition):
    return definition[2:].split("=", 1)[0]


def report(title, items):
    for item in items[:LIMIT]:
        print(f"{title} {item}")
    if len(items) > LIMIT:
        print(f"{title} ... and {len(items) - LIMIT} more")


def check(path, host):
    armv6_targets = (f"clrjit_unix_armv6_{host}", "gcinfo_unix_armv6")
    arm_target = f"clrjit_universal_arm_{host}"
    with open(path) as f:
        entries = json.load(f)
    objects = {}
    for entry in entries:
        args = entry.get("arguments") or shlex.split(entry["command"])
        output = output_of(entry, args)
        match = TARGET_DIR.search(output)
        target = match.group(1) if match else ""
        objects.setdefault(target, []).append((output, definitions(args)))

    missing, leaked = [], []
    for target in armv6_targets:
        for output, defs in objects.get(target, []):
            armv6 = [d for d in defs if name_of(d) == ARMV6]
            if armv6 != ["-D" + ARMV6] or "-DTARGET_ARM" not in defs:
                missing.append(f"{output}: {' '.join(armv6) or 'no TARGET_ARMV6'}, "
                               f"{'with' if '-DTARGET_ARM' in defs else 'without'} -DTARGET_ARM")
    for target, items in objects.items():
        if target in armv6_targets:
            continue
        for output, defs in items:
            armv6 = [d for d in defs if name_of(d) == ARMV6]
            if armv6:
                leaked.append(f"{output}: {' '.join(armv6)}")

    failed = False
    for target in (*armv6_targets, arm_target):
        if not objects.get(target):
            print(f"FAIL no compile commands for {target}")
            failed = True
    report("FAIL armv6 object without exactly -DTARGET_ARMV6 and -DTARGET_ARM:", missing)
    report("FAIL TARGET_ARMV6 outside the armv6 JIT:", leaked)
    for target in (*armv6_targets, arm_target):
        print(f"{target}: {len(objects.get(target, []))} objects")
    others = sum(len(items) for target, items in objects.items() if target not in (*armv6_targets, arm_target))
    print(f"other targets: {others} objects")
    print(f"{len(missing)} armv6 objects without exactly -DTARGET_ARMV6 and -DTARGET_ARM, "
          f"{len(leaked)} other objects with TARGET_ARMV6")
    return 1 if failed or missing or leaked else 0


def main():
    parser = argparse.ArgumentParser(usage=__doc__)
    parser.add_argument("--host", required=True, help="host architecture in the JIT names, such as x64 or arm64")
    parser.add_argument("compile_commands")
    args = parser.parse_args()
    return check(args.compile_commands, args.host)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(2)
