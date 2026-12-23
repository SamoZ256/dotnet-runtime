#!/usr/bin/env python3
"""Lists instructions in ARM ELF files that ARM1176 (ARMv6KZ with VFPv2) does not implement.

Build attributes cannot answer this for linked files: lld keeps the attributes of the
first input only, and assemblers do not raise them for '.arch' directives. QEMU's
arm1176 model does not trap Thumb-2 either. objdump relies on the mapping symbols
($a, $t, $d) to tell ARM, Thumb and data apart, so only unstripped files are checked
reliably. Exits with status 1 if anything was found.
"""
import os
import re
import subprocess
import sys

LINE = re.compile(r"^\s*([0-9a-f]+):\t([0-9a-f]{8}|[0-9a-f]{4}(?: [0-9a-f]{4})?)\s*\t(\S+)\s*(.*)$")
ARMV7_ONLY = re.compile(
    r"^(movw|movt|dmb|dsb|isb|sdiv|udiv|ubfx|sbfx|bfi|bfc|rbit|mls|pli|it[te]{0,3}|cbn?z"
    r"|vfn?m[as]|vcvt[bt]|lda(ex)?[bhd]?|stl(ex)?[bhd]?)(\.|$)")
NEON = re.compile(r"\.(i8|i16|i32|i64|s8|u8|s16|u16|p8|p16)(\.|$)|^v(ld|st)[1-4]")
HIGH_VFP_REGS = re.compile(r"\b(d(1[6-9]|2[0-9]|3[01])|q([0-9]|1[0-5]))\b")


def violation(raw, mnemonic, operands):
    if mnemonic.startswith("."):
        return None
    if " " in raw and mnemonic not in ("bl", "blx"):
        return "32-bit Thumb-2 encoding"
    if ARMV7_ONLY.match(mnemonic):
        return "ARMv6T2/ARMv7 instruction"
    if NEON.search(mnemonic):
        return "Advanced SIMD"
    if mnemonic.startswith("v"):
        if HIGH_VFP_REGS.search(operands):
            return "D16-D31 or Q register"
        if (mnemonic.startswith("vmov.f") or mnemonic.startswith("vcvt")) and "#" in operands:
            return "VFPv3 immediate form"
    return None


def main():
    found = False
    for path in sys.argv[1:]:
        dump = subprocess.run([os.environ.get("OBJDUMP", "arm-linux-gnueabihf-objdump"), "-d", path],
                              capture_output=True, text=True, check=True).stdout
        for line in dump.splitlines():
            m = LINE.match(line)
            if not m:
                continue
            address, raw, mnemonic, operands = m.groups()
            reason = violation(raw, mnemonic, operands)
            if reason:
                found = True
                print(f"{path}: {address}: {mnemonic} {operands} ({reason})")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
