#!/usr/bin/env python3
"""Writes the A32-stress part of the M2 corpus: Stress.cs and its manifest rows, stress.tsv.

  stress.py --seed N OUTDIR

The methods target the A32 encodings the ARM JIT reaches from IL: constants that need one
to four rotated 8-bit chunks, ALU and compare immediates around the rotated-imm8 limits,
loads and stores at offsets beyond the halfword (255) and word (4095) immediate ranges,
int64 carry chains, constant shifts, every compare condition, and VFPv2 arithmetic and
conversions. The seed picks the random constants; the rest is fixed.
"""
import argparse
import os
import random

TOKENS = {"int": "int32", "uint": "uint32", "long": "int64", "ulong": "uint64", "short": "int16", "ushort": "uint16",
          "sbyte": "int8", "byte": "uint8", "char": "char", "bool": "bool", "float": "float32", "double": "float64",
          "void": "void"}


def ror32(value, amount):
    amount %= 32
    return ((value >> amount) | (value << (32 - amount))) & 0xFFFFFFFF


def cs_int(value, bits):
    value &= (1 << bits) - 1
    if bits == 64:
        return f"unchecked((long)0x{value:016X}UL)"
    return f"unchecked((int)0x{value:08X}u)"


def token(t):
    """The manifest's signature token for a C# parameter type; 'ref X' for a byref."""
    if t.startswith("ref "):
        pointee = t[4:]
        return "ref " + TOKENS.get(pointee, "valuetype M2Stress." + pointee)
    return TOKENS[t]


class Corpus:
    def __init__(self):
        self.structs = []
        self.classes = {}
        self.rows = []

    def method(self, cls, name, ret, params, body, status="ok", vectors="auto"):
        signature = f"{token(ret)}({','.join(token(t) for t, _ in params)})"
        text = (f"    [MethodImpl(MethodImplOptions.NoInlining)]\n"
                f"    public static {ret} {name}({', '.join(f'{t} {n}' for t, n in params)})")
        text += f"\n    {body}\n" if body.startswith("{") else f" => {body};\n"
        self.classes.setdefault(cls, []).append(text)
        self.rows.append((f"st.{cls}.{name}", f"M2Stress.{cls}, Stress", name, signature, status, vectors))


def constants(c, rng):
    values = set()
    for r in range(0, 32, 2):
        for imm in (0x01, 0x80, 0xFF, 0x81):
            v = ror32(imm, r)
            values.update({v, (v + 1) & 0xFFFFFFFF, (v - 1) & 0xFFFFFFFF, ~v & 0xFFFFFFFF, -v & 0xFFFFFFFF})
    picked = sorted(rng.sample(sorted(values), 64))
    for n in (2, 3, 4):
        for _ in range(8):
            v = 0
            for r in rng.sample(range(0, 32, 8), n):
                v |= rng.randrange(1, 0x100) << r
            picked.append(v)
            picked.append(~v & 0xFFFFFFFF)
    picked += [rng.getrandbits(32) for _ in range(16)]
    picked += [0, 0xFFFFFFFF, 0x80000000, 0x7FFFFFFF, 0x0000FFFF, 0xFFFF0000, 0x00FF00FF, 0x12345678]
    for i, v in enumerate(dict.fromkeys(picked)):
        c.method("Constants", f"I32_{i:03}", "int", [], cs_int(v, 32))
    longs = [(rng.choice(picked) << 32) | rng.choice(picked) for _ in range(24)]
    longs += [0, 0xFFFFFFFFFFFFFFFF, 0x8000000000000000, 0x00000000FFFFFFFF, 0xFFFFFFFF00000000, 0x0000000100000000,
              0x7FFFFFFFFFFFFFFF, 0x00000000000000FF, 0xFFFFFFFFFFFFFF00]
    for i, v in enumerate(dict.fromkeys(longs)):
        c.method("Constants", f"I64_{i:03}", "long", [], cs_int(v, 64))
    floats = [0.0, -0.0, 1.0, -2.5, 0.1, 1e-40, 3.4028234663852886e38, float("inf"), float("-inf"), float("nan")]
    for i, v in enumerate(floats):
        c.method("Constants", f"F32_{i:02}", "float", [], float_literal(v, "f"))
    doubles = floats + [1e-310, 1.0 / 3, 2147483648.0, 123456789.125]
    for i, v in enumerate(doubles):
        c.method("Constants", f"F64_{i:02}", "double", [], float_literal(v, "d"))


def float_literal(v, suffix):
    if v != v:
        return f"{'float' if suffix == 'f' else 'double'}.NaN"
    if v in (float("inf"), float("-inf")):
        return f"{'float' if suffix == 'f' else 'double'}.{'Positive' if v > 0 else 'Negative'}Infinity"
    if v == 0 and str(v).startswith("-"):
        return f"-0.0{suffix}"
    return f"{v!r}{suffix}"


IMM32 = [1, 0xFF, 0x100, 0x101, 0x3FC, 0xFF0, 0x102, 0xFFFF, 0xFF000000, 0xF000000F, 0x12345678, 0xFFFFFFFF,
         0xFFFFFF01, 0xFFFFFF00, 0x80000000, 0x7FFFFFFF, 4095, 4096]
IMM64 = [1, 0xFF, 0x101, 0xFFFFFFFF, 0x100000000, 0x1000000FF, 0xFFFFFFFF00000000, 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFF80000000]


def immediates(c):
    for i, v in enumerate(IMM32):
        k = cs_int(v, 32)
        c.method("Imm", f"Add_{i:02}", "int", [("int", "x")], f"x + {k}")
        c.method("Imm", f"Sub_{i:02}", "int", [("int", "x")], f"x - {k}")
        c.method("Imm", f"Rsb_{i:02}", "int", [("int", "x")], f"{k} - x")
        c.method("Imm", f"And_{i:02}", "int", [("int", "x")], f"x & {k}")
        c.method("Imm", f"Or_{i:02}", "int", [("int", "x")], f"x | {k}")
        c.method("Imm", f"Xor_{i:02}", "int", [("int", "x")], f"x ^ {k}")
        c.method("Imm", f"Eq_{i:02}", "bool", [("int", "x")], f"x == {k}")
        c.method("Imm", f"Lt_{i:02}", "bool", [("int", "x")], f"x < {k}")
        c.method("Imm", f"GeU_{i:02}", "bool", [("uint", "x")], f"x >= {v}u")
        c.method("Imm", f"Mul_{i:02}", "int", [("int", "x")], f"x * {k}")
    for i, v in enumerate(IMM64):
        k = cs_int(v, 64)
        c.method("Imm", f"AddL_{i:02}", "long", [("long", "x")], f"x + {k}")
        c.method("Imm", f"SubL_{i:02}", "long", [("long", "x")], f"x - {k}")
        c.method("Imm", f"AndL_{i:02}", "long", [("long", "x")], f"x & {k}")
        c.method("Imm", f"OrL_{i:02}", "long", [("long", "x")], f"x | {k}")
        c.method("Imm", f"XorL_{i:02}", "long", [("long", "x")], f"x ^ {k}")
        c.method("Imm", f"LtL_{i:02}", "bool", [("long", "x")], f"x < {k}")
        c.method("Imm", f"GtUL_{i:02}", "bool", [("ulong", "x")], f"x > {v}UL")


# Fields of the byref Block struct: type, offsets. Offsets are naturally aligned and sit
# around the A32 limits: 255 for halfword, signed byte and doubleword, 1020 for VFP, 4095
# for word and byte.
BLOCK_FIELDS = [
    ("byte", [255, 256, 4095, 4096, 8191]), ("sbyte", [255, 256, 4095, 4096, 8190]),
    ("short", [254, 256, 4094, 4096, 8188]), ("ushort", [254, 256, 4094, 4096, 8186]),
    ("int", [252, 256, 1020, 1024, 4092, 4096, 8180]), ("long", [248, 256, 4088, 4096, 8168]),
    ("float", [1020, 1024, 4092, 8160]), ("double", [1016, 1024, 4088, 8152]),
]
BLOCK_SIZE = 8192

# Struct locals whose fields lie beyond 255 or 4095 bytes from the frame base in MinOpts code.
# Frames of 4096 bytes or more need the stack probe helper; with -O the struct is promoted and
# the frame is small.
LOCALS = [(400, 300, "ok"), (3000, 2900, "ok"), (5000, 4100, "nyi:probe/ok"), (9000, 8800, "nyi:probe/ok")]


def frames(c):
    fields = []
    for t, offsets in BLOCK_FIELDS:
        for off in offsets:
            name = f"{t.capitalize()}{off}"
            fields.append(f"    [FieldOffset({off})] public {t} {name};")
            c.method("Frames", f"Ld{name}", t, [("ref Block", "b")], f"b.{name}")
            c.method("Frames", f"St{name}", "void", [("ref Block", "b"), (t, "v")], f"b.{name} = v")
    c.structs.append(f"[StructLayout(LayoutKind.Explicit, Size = {BLOCK_SIZE})]\npublic struct Block\n{{\n"
                     + "\n".join(fields) + "\n}\n")
    for size, base, status in LOCALS:
        layout = [("short", base), ("ushort", base + 2), ("sbyte", base + 4), ("byte", base + 5), ("int", base + 8),
                  ("long", base + 16)]
        c.structs.append(f"[StructLayout(LayoutKind.Explicit, Size = {size})]\npublic struct Local{size}\n{{\n"
                         + "\n".join(f"    [FieldOffset({o})] public {t} F{o};" for t, o in layout) + "\n}\n")
        body = ("{\n" f"        Local{size} f;\n"
                f"        f.F{base} = (short)x;\n        f.F{base + 2} = (ushort)(x >> 3);\n"
                f"        f.F{base + 4} = (sbyte)(x >> 7);\n        f.F{base + 5} = (byte)(x >> 11);\n"
                f"        f.F{base + 8} = x ^ 0x5A5A5A5A;\n        f.F{base + 16} = (long)x << 20;\n"
                f"        return f.F{base} + f.F{base + 2} + f.F{base + 4} + f.F{base + 5} + f.F{base + 8}"
                f" + (int)(f.F{base + 16} >> 17);\n    }}")
        c.method("Frames", f"Locals{size}", "int", [("int", "x")], body, status=status)
    # A fixed buffer in a local makes the JIT protect the frame with a GS cookie.
    c.structs.append("public unsafe struct Buffer16\n{\n    public fixed byte B[16];\n}\n")
    c.method("Frames", "FixedBuffer", "int", [("int", "x")],
             "{\n        Buffer16 b = default;\n        unsafe\n        {\n            b.B[x & 15] = 1;\n"
             "            return b.B[3];\n        }\n    }", status="nyi:gs")


def longs(c):
    L = [("long", "a"), ("long", "b")]
    U = [("ulong", "a"), ("ulong", "b")]
    c.method("Long", "Add", "long", L, "a + b")
    c.method("Long", "Sub", "long", L, "a - b")
    c.method("Long", "Add3", "long", L + [("long", "c")], "a + b + c")
    c.method("Long", "AddSubChain", "long", L + [("long", "c"), ("long", "d")], "(a + b) - (c + d) + (a - d)")
    c.method("Long", "Neg", "long", [("long", "a")], "-a")
    c.method("Long", "Not", "long", [("long", "a")], "~a")
    c.method("Long", "Inc", "long", [("long", "a")], "a + 1")
    c.method("Long", "Dec", "long", [("long", "a")], "a - 1")
    c.method("Long", "Logic", "long", L + [("long", "c")], "(a & b) | (c ^ ~a)")
    c.method("Long", "CarryOut", "bool", U, "a + b < a")
    c.method("Long", "BorrowOut", "bool", U, "a - b > a")
    c.method("Long", "AddU", "ulong", U, "a + b")
    c.method("Long", "MulWiden", "long", [("int", "a"), ("int", "b")], "(long)a * b")
    c.method("Long", "MulWidenU", "ulong", [("uint", "a"), ("uint", "b")], "(ulong)a * b")
    c.method("Long", "MulAddWiden", "long", [("int", "a"), ("int", "b"), ("long", "c")], "c + (long)a * b")
    c.method("Long", "FromInt", "long", [("int", "a")], "a")
    c.method("Long", "FromUInt", "long", [("uint", "a")], "a")
    c.method("Long", "ToInt", "int", [("long", "a")], "(int)a")
    c.method("Long", "HighWord", "int", [("long", "a")], "(int)(a >> 32)")
    c.method("Long", "Args5", "long", [("int", "a"), ("long", "b"), ("int", "c"), ("long", "d"), ("long", "e")],
             "a + b - c + d - e")
    c.method("Long", "Mul", "long", L, "a * b", status="nyi:lmul")
    c.method("Long", "ShlVar", "long", [("long", "a"), ("int", "n")], "a << n", status="nyi:lshift")
    c.method("Long", "ToDouble", "double", [("long", "a")], "a", status="nyi:lconv")
    c.method("Long", "FromDouble", "long", [("double", "a")], "(long)a", status="nyi:lconv")
    c.method("Long", "SumTo", "long", [("int", "n")],
             "{\n        long s = 0;\n        for (int i = 0; i < n; i++)\n        {\n"
             "            s += (long)i << 29;\n        }\n        return s;\n    }", vectors="range:-5..300")


def small(c):
    """Arguments and results narrower than a word, which AAPCS passes extended to 32 bits."""
    for t in ("sbyte", "byte", "short", "ushort", "char"):
        c.method("Small", f"Add_{t}", t, [(t, "a"), (t, "b")], f"({t})(a + b)")
        c.method("Small", f"Widen_{t}", "int", [(t, "a")], "a * 3")
        c.method("Small", f"Narrow_{t}", t, [("int", "a")], f"({t})a")
    c.method("Small", "Not_bool", "bool", [("bool", "a")], "!a")
    c.method("Small", "Mul", "int", [("int", "a"), ("int", "b")], "a * b")
    c.method("Small", "MulU", "uint", [("uint", "a"), ("uint", "b")], "a * b")


def shifts(c):
    for n in (0, 1, 31):
        c.method("Shift", f"Shl{n}", "int", [("int", "x")], f"x << {n}")
        c.method("Shift", f"Sar{n}", "int", [("int", "x")], f"x >> {n}")
        c.method("Shift", f"Shr{n}", "uint", [("uint", "x")], f"x >> {n}")
    for n in (0, 1, 31, 32, 33, 63):
        c.method("Shift", f"ShlL{n}", "long", [("long", "x")], f"x << {n}")
        c.method("Shift", f"SarL{n}", "long", [("long", "x")], f"x >> {n}")
        c.method("Shift", f"ShrL{n}", "ulong", [("ulong", "x")], f"x >> {n}")
    c.method("Shift", "ShlVar", "int", [("int", "x"), ("int", "n")], "x << n")
    c.method("Shift", "SarVar", "int", [("int", "x"), ("int", "n")], "x >> n")
    c.method("Shift", "ShrVar", "uint", [("uint", "x"), ("int", "n")], "x >> n")
    c.method("Shift", "Rol13", "uint", [("uint", "x")], "(x << 13) | (x >> 19)")
    c.method("Shift", "AddShifted", "int", [("int", "x"), ("int", "y")], "x + (y << 5)")
    c.method("Shift", "SubShifted", "int", [("int", "x"), ("int", "y")], "x - (y >> 3)")


OPS = [("Eq", "=="), ("Ne", "!="), ("Lt", "<"), ("Le", "<="), ("Gt", ">"), ("Ge", ">=")]


def compares(c):
    for t in ("int", "uint", "long", "ulong", "float", "double"):
        P = [(t, "a"), (t, "b")]
        for name, op in OPS:
            c.method("Compare", f"{name}_{t}", "bool", P, f"a {op} b")
            c.method("Compare", f"Br{name}_{t}", "int", P, f"{{\n        if (a {op} b)\n        {{\n"
                     "            return 11;\n        }\n        return 22;\n    }")
        if t in ("float", "double"):
            for name, op in OPS[2:]:
                c.method("Compare", f"Un{name}_{t}", "bool", P, f"!(a {negate(op)} b)")
                c.method("Compare", f"BrUn{name}_{t}", "int", P, f"{{\n        if (!(a {negate(op)} b))\n        {{\n"
                         "            return 11;\n        }\n        return 22;\n    }")


def negate(op):
    return {"<": ">=", "<=": ">", ">": "<=", ">=": "<"}[op]


def floats(c):
    for t in ("float", "double"):
        P = [(t, "a"), (t, "b")]
        for name, op in (("Add", "+"), ("Sub", "-"), ("Mul", "*"), ("Div", "/")):
            c.method("Float", f"{name}_{t}", t, P, f"a {op} b")
        c.method("Float", f"Neg_{t}", t, [(t, "a")], "-a")
        c.method("Float", f"MulAdd_{t}", t, P + [(t, "c")], "a * b + c")
        suffix = "f" if t == "float" else ""
        c.method("Float", f"Scale_{t}", t, [(t, "a")], f"a * 1.5{suffix} - 0.25{suffix}")
        c.method("Float", f"Args9_{t}", t, [(t, f"a{i}") for i in range(9)],
                 "a0 - a1 + a2 - a3 + a4 - a5 + a6 - a7 + a8")
    c.method("Float", "Mixed", "double", [("float", "a"), ("double", "b"), ("float", "c"), ("int", "d"), ("double", "e")],
             "a * b - c + d / e")
    conversions = [("float", "int"), ("double", "int"), ("float", "uint"), ("double", "uint"), ("int", "float"),
                   ("int", "double"), ("uint", "float"), ("uint", "double"), ("float", "double"),
                   ("double", "float"), ("short", "double"), ("byte", "float"), ("double", "short"),
                   ("float", "byte"), ("double", "sbyte")]
    for to, frm in conversions:
        c.method("Float", f"Conv_{frm}_{to}", to, [(frm, "a")], f"({to})a")


def write(outdir, seed):
    rng = random.Random(seed)
    c = Corpus()
    constants(c, rng)
    immediates(c)
    frames(c)
    longs(c)
    small(c)
    shifts(c)
    compares(c)
    floats(c)
    lines = ["// Generated by eng/armv6/m2/corpus/stress.py --seed %d." % seed, "using System;",
             "using System.Runtime.CompilerServices;", "using System.Runtime.InteropServices;", "",
             "namespace M2Stress;", ""]
    lines += c.structs
    for cls, methods in c.classes.items():
        lines.append(f"public static class {cls}\n{{")
        lines.append("\n".join(methods))
        lines.append("}\n")
    with open(os.path.join(outdir, "Stress.cs"), "w") as f:
        f.write("\n".join(lines))
    with open(os.path.join(outdir, "stress.tsv"), "w") as f:
        for row in c.rows:
            f.write("\t".join(row) + "\n")
    return len(c.rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("outdir")
    args = parser.parse_args()
    print(f"{write(args.outdir, args.seed)} stress methods (seed {args.seed})")


if __name__ == "__main__":
    main()
