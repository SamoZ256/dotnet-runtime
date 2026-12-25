#!/usr/bin/env python3
"""Compares the armv6 build of the native runtime with the linux-arm build.

  compare-builds.py files ARM ARMV6
      Both must contain the same file names. Each is a directory (for example aotsdk/ or
      the native library directory) or a text file with one name per line.
  compare-builds.py defines [--only REGEX] ARM_COMPILE_COMMANDS ARM_CHECKOUT ARMV6_COMPILE_COMMANDS
                    ARMV6_CHECKOUT EXPECTED
      Compares the preprocessor definitions each object file is compiled with, and the
      set of compiled objects, limited to object paths that match REGEX. The checkouts are
      the repository roots of the two builds. Every difference must be listed in EXPECTED,
      one per line:
        +NAME[=VALUE] / -NAME[=VALUE]   a definition only armv6 / only linux-arm has
        armv6-only PATH / arm-only PATH an object compiled for one architecture only
      Entries of EXPECTED that no longer occur are reported too.

Exits with status 1 if anything differs that is not expected.
"""
import argparse
import json
import os
import re
import shlex
import sys

ARCH_DIR = re.compile(r"linux\.arm(?:v6)?\.|-linux-([A-Za-z]+)-arm(?:v6)?/")


def normalize(text, checkout):
    """Makes paths comparable between the two builds and their checkout locations."""
    return ARCH_DIR.sub("ARCH/", text.replace(checkout.rstrip("/") + "/", ""))


def definitions(path, checkout, only):
    with open(path) as f:
        entries = json.load(f)
    result = {}
    for entry in entries:
        args = entry.get("arguments") or shlex.split(entry["command"])
        defs = set()
        for i, arg in enumerate(args):
            if arg in ("-D", "-U") and i + 1 < len(args):
                defs.add(arg[1] + args[i + 1])
            elif arg.startswith(("-D", "-U")) and len(arg) > 2:
                defs.add(arg[1] + arg[2:])
        # A source can be compiled for several targets; the object file tells them apart.
        key = normalize(os.path.join(entry["directory"], entry.get("output", entry["file"])), checkout)
        if only.search(key):
            result[key] = {normalize(d, checkout) for d in defs}
    return result


def compare_defines(arm_path, arm_checkout, armv6_path, armv6_checkout, expected_path, only):
    arm, armv6 = definitions(arm_path, arm_checkout, only), definitions(armv6_path, armv6_checkout, only)
    with open(expected_path) as f:
        expected = {line.strip() for line in f if line.strip() and not line.startswith("#")}
    found = set()
    for source in sorted(set(arm) | set(armv6)):
        if source not in armv6:
            found.add(f"arm-only {source}")
        elif source not in arm:
            found.add(f"armv6-only {source}")
        else:
            found.update("+" + d[1:] for d in armv6[source] - arm[source])
            found.update("-" + d[1:] for d in arm[source] - armv6[source])
    unexpected, missing = sorted(found - expected), sorted(expected - found)
    for line in unexpected:
        print(f"UNEXPECTED {line}")
    for line in missing:
        print(f"NO LONGER DIFFERENT {line}")
    print(f"{len(set(arm) & set(armv6))} objects compiled for both, {len(found)} differences, "
          f"{len(unexpected)} unexpected, {len(missing)} expected but not found")
    return 1 if unexpected or missing else 0


def names(path):
    if os.path.isdir(path):
        return set(os.listdir(path))
    with open(path) as f:
        return {line.strip() for line in f if line.strip()}


def compare_files(arm_path, armv6_path):
    arm, armv6 = names(arm_path), names(armv6_path)
    for name in sorted(arm - armv6):
        print(f"ONLY linux-arm: {name}")
    for name in sorted(armv6 - arm):
        print(f"ONLY armv6: {name}")
    print(f"{len(arm & armv6)} files in both")
    return 1 if arm != armv6 else 0


def main():
    parser = argparse.ArgumentParser(usage=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    files = sub.add_parser("files")
    files.add_argument("arm")
    files.add_argument("armv6")
    defines = sub.add_parser("defines")
    defines.add_argument("--only", default="")
    for name in ("arm_compile_commands", "arm_checkout", "armv6_compile_commands", "armv6_checkout", "expected"):
        defines.add_argument(name)
    args = parser.parse_args()
    if args.command == "files":
        return compare_files(args.arm, args.armv6)
    return compare_defines(args.arm_compile_commands, args.arm_checkout, args.armv6_compile_commands,
                           args.armv6_checkout, args.expected, re.compile(args.only))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(2)
