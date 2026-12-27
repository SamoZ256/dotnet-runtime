#!/usr/bin/env python3
"""Runs the M2 method corpus as a NativeAOT app: generates its driver from the manifest and the
oracle's vectors, and checks the driver's output against the oracle. Run through run.sh.

  runner.py manifest --rows manifest|all --manifest TSV --out TSV
      writes the rows to run, at either optimization level, as a manifest for 'Oracle run'
  runner.py driver --level minopts|fullopts --rows manifest|all --manifest TSV --listing JSONL
                   --corpus DIR --expected JSON --oracle-log LOG --out APP_DIR
      writes the driver app for one level: Program.cs, references and expected-exit
  runner.py compare --level minopts|fullopts --rows manifest|all --manifest TSV --expected JSON
                    --oracle-log LOG --driver APP_DIR --output STDOUT --out DIR
      compares the driver's output with the oracle's results

The rows to run at a level are those whose manifest status is 'ok' there and whose vectors are not
'none:' (manifest.level_status), as in M2. 'all' adds the 'nyi' rows without parameters that return
a value the oracle can compare, such as the BringUp test entry points, unless the oracle's method
throws: on linux-arm every row compiles. Other 'nyi' rows have no reviewed vectors, and arbitrary
ones can make a method recurse without end.

The driver calls each row's method on each vector and prints 'R ID VECTOR RESULT OUT...': the bit
pattern of the result at its width ('-' for void) and, for each byref argument, its value after the
call or, for a struct, the byte runs that differ from the pattern the oracle fills it with
('OFFSET:HEX,...' or '-'). It ends with 'D ROWS VECTORS'. Public methods are called through a
function pointer, so that their own code runs, unless they take byrefs; others through an
UnsafeAccessor. Corpus assemblies
get extern aliases, because BringUp files reuse type names. Results are compared as in M2
(m2/exec/vectors.py): integers bit for bit at their width, floats too, except that any NaN matches a
NaN.
"""
import argparse
import json
import os
import re
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "m2", "corpus"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "m2", "exec"))
import manifest  # noqa: E402
import vectors  # noqa: E402

LEVELS = ("minopts", "fullopts")
# 'nyi' rows that --rows all leaves out, because the oracle is no reference for them.
UNRELIABLE = {
    "bu.Test_Rotate.TestEntryPoint": "the test fails (-1) on the oracle's runtime, even alone in a process, and "
                                     "passes (100) on linux-arm",
}
CS_TYPES = {"bool": "bool", "char": "char", "int8": "sbyte", "uint8": "byte", "int16": "short", "uint16": "ushort",
            "int32": "int", "uint32": "uint", "int64": "long", "uint64": "ulong", "float32": "float",
            "float64": "double"}
# C# expressions that turn a ulong bit pattern into a value of each type, and a value of the type back
# into its bit pattern.
DECODE = {"bool": "{} != 0", "char": "(char){}", "int8": "(sbyte){}", "uint8": "(byte){}", "int16": "(short){}",
          "uint16": "(ushort){}", "int32": "(int){}", "uint32": "(uint){}", "int64": "(long){}", "uint64": "{}",
          "float32": "BitConverter.UInt32BitsToSingle((uint){})", "float64": "BitConverter.UInt64BitsToDouble({})"}
ENCODE = {"bool": "({} ? 1UL : 0UL)", "char": "(ulong){}", "int8": "(byte){}", "uint8": "(ulong){}",
          "int16": "(ushort){}", "uint16": "(ulong){}", "int32": "(uint){}", "uint32": "(ulong){}",
          "int64": "(ulong){}", "uint64": "{}", "float32": "BitConverter.SingleToUInt32Bits({})",
          "float64": "BitConverter.DoubleToUInt64Bits({})"}


def row_vectors(row):
    """The vectors of a row: the manifest's, or 'auto' for a 'nyi' row without parameters."""
    if row["vectors"].startswith("none:") and row["status"].startswith("nyi:") and \
            not manifest.parameters(row["signature"])[0]:
        return manifest.executable(row["signature"])
    return row["vectors"]


def selected(row, level, rows):
    status = manifest.level_status(row["status"], level)
    if row["signature"].startswith("instance ") or row["method"] == ".cctor":
        return False
    if status == "ok":
        return not row["vectors"].startswith("none:")
    return rows == "all" and status.startswith("nyi:") and not row_vectors(row).startswith("none:") and \
        manifest.parameters(row["signature"])[1] != "void"


def write_manifest(args):
    rows = manifest.read_manifest(args.manifest)
    count = 0
    with open(args.out, "w") as f:
        f.write("\t".join(manifest.COLUMNS) + "\n")
        for row in rows:
            if any(selected(row, level, args.rows) for level in LEVELS):
                f.write("\t".join([row["id"], row["type"], row["method"], row["signature"], "ok", row_vectors(row)])
                        + "\n")
                count += 1
    print(f"{count} rows for the oracle in {args.out}")


def level_rows(args):
    """(rows to run at the level, {id: why a selected row is not run})."""
    with open(args.expected) as f:
        expected = json.load(f)["methods"]
    thrown = {}
    if getattr(args, "oracle_log", None):
        with open(args.oracle_log) as f:
            for line in f:
                m = re.match(r"^(\S+): (.*)$", line.rstrip("\n"))
                if m:
                    thrown[m.group(1)] = m.group(2)
    rows, skipped = [], {}
    for row in manifest.read_manifest(args.manifest):
        if not selected(row, args.level, args.rows):
            continue
        if row["id"] in UNRELIABLE and manifest.level_status(row["status"], args.level) != "ok":
            skipped[row["id"]] = UNRELIABLE[row["id"]]
        elif row["id"] in expected:
            rows.append(row)
        else:
            skipped[row["id"]] = "the oracle: " + thrown.get(row["id"], "no results")
    return rows, expected, skipped


def cs_type(token, aliases, assembly):
    """The C# name of a signature token; struct types are named through the alias of their assembly,
    which is that of the method."""
    base = token.removeprefix("ref ")
    prefix = "ref " if token.startswith("ref ") else ""
    if base in CS_TYPES:
        return prefix + CS_TYPES[base]
    if base.startswith("valuetype "):
        return prefix + f"{aliases[assembly]}::{base.split(' ', 1)[1].replace('+', '.')}"
    raise ValueError(f"unsupported type {token}")


def generate(args):
    rows, expected, skipped = level_rows(args)
    with open(args.listing) as f:
        listing = {(m["type"] + ", " + m["assembly"], m["method"], m["signature"]): m
                   for m in (json.loads(line) for line in f if line.strip())}
    assemblies = sorted({row["type"].rsplit(",", 1)[1].strip() for row in rows})
    aliases = {a: f"A{i}" for i, a in enumerate(assemblies)}
    methods, data, accessors, calls, emitted = [], [], [], [], []
    for row in rows:
        params, ret = manifest.parameters(row["signature"])
        assembly = row["type"].rsplit(",", 1)[1].strip()
        type_name = row["type"].rsplit(",", 1)[0].strip()
        entry = listing.get((row["type"], row["method"], row["signature"]))
        if entry is None or "visible" not in entry:
            sys.exit(f"{row['id']}: not in {args.listing}, or without 'visible'; build the corpus again")
        try:
            cs_params = [cs_type(p, aliases, assembly) for p in params]
            cs_ret = "void" if ret == "void" else cs_type(ret, aliases, assembly)
        except ValueError as e:
            skipped[row["id"]] = str(e)
            continue
        # A function pointer type tells ref, in and out apart, which the signature does not; an
        # UnsafeAccessor binds to the IL signature, but it cannot name a struct that is not public.
        pointer_call = entry["visible"] and not any(p.startswith("ref ") for p in params)
        if not entry["visible"] and any("valuetype" in p for p in params):
            skipped[row["id"]] = "not public, with a struct parameter"
            continue
        index = len(emitted)
        emitted.append(row["id"])
        vectors_ = expected[row["id"]]["vectors"]
        words = []
        for v in vectors_:
            for p, a in zip(params, v["args"]):
                words.append("0" if a.startswith("pattern:") or p.startswith("ref valuetype") else a)
        data.append(f"    static ReadOnlySpan<ulong> D{index} => [{', '.join(words)}];")
        pointer = f"delegate*<{', '.join(cs_params + [cs_ret])}>"
        lines = [f"    // {row['id']}", f"    static void R{index}()", "    {"]
        if pointer_call:
            target = f"&{aliases[assembly]}::{type_name.replace('+', '.')}.{row['method']}"
            lines.append(f"        {pointer} method = {target};")
            call = "method"
        else:
            accessors += [f"    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = \"{row['method']}\")]",
                          f"    static extern {cs_ret} C{index}([UnsafeAccessorType(\"{row['type']}\")] object type"
                          + "".join(f", {p} a{i}" for i, p in enumerate(cs_params)) + ");"]
            call = f"C{index}"
        n = len(params)
        lines += [f"        ReadOnlySpan<ulong> data = D{index};",
                  f"        for (int v = 0; v < {len(vectors_)}; v++)", "        {"]
        arguments = []
        for i, p in enumerate(params):
            base = p.removeprefix("ref ")
            if base.startswith("valuetype "):
                lines += [f"            {cs_params[i][4:]} a{i} = default;",
                          f"            Fill((byte*)&a{i}, sizeof({cs_params[i][4:]}));"]
            else:
                lines.append(f"            {CS_TYPES[base]} a{i} = {DECODE[base].format(f'data[v * {n} + {i}]')};")
            arguments.append(("ref " if p.startswith("ref ") else "") + f"a{i}")
        invoke = f"{call}({', '.join(([] if pointer_call else ['null']) + arguments)})"
        lines.append(f"            {'' if ret == 'void' else 'var r = '}{invoke};")
        lines.append(f"            Begin({index}, v);")
        if ret == "void":
            lines.append("            Text(\" -\");")
        else:
            lines.append(f"            Hex({ENCODE[ret].format('r')});")
        for i, p in enumerate(params):
            base = p.removeprefix("ref ")
            if not p.startswith("ref "):
                continue
            if base.startswith("valuetype "):
                lines.append(f"            Runs((byte*)&a{i}, sizeof({cs_params[i][4:]}));")
            else:
                lines.append(f"            Hex({ENCODE[base].format(f'a{i}')});")
        lines += ["            End();", "        }", "    }"]
        methods.append("\n".join(lines))
        calls.append(f"        R{index}();")
    os.makedirs(args.out, exist_ok=True)
    with open(os.path.join(args.out, "Program.cs"), "w") as f:
        f.write(DRIVER.format(
            level=args.level, aliases="\n".join(f"extern alias {a};" for a in aliases.values()),
            ids=",\n".join(f"        \"{i}\"" for i in emitted), calls="\n".join(calls),
            methods="\n\n".join(methods), accessors="\n".join(accessors), data="\n".join(data)))
    with open(os.path.join(args.out, "references"), "w") as f:
        f.writelines(f"{alias}={os.path.join(args.corpus, a + '.dll')}\n" for a, alias in aliases.items())
    with open(os.path.join(args.out, "expected-exit"), "w") as f:
        f.write("0\n")
    with open(os.path.join(args.out, "skipped.json"), "w") as f:
        json.dump(skipped, f, indent=1)
    print(f"{args.level}: {len(emitted)} rows on {sum(len(expected[i]['vectors']) for i in emitted)} vectors in "
          f"{args.out}; {len(skipped)} selected rows not run")


DRIVER = """// Generated by eng/armv6/m3/corpus-runner/runner.py: the M2 corpus rows that run at {level}.
{aliases}

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

static unsafe class Driver
{{
    [DllImport("libc", EntryPoint = "write"), SuppressGCTransition]
    static extern nint Write(int fd, byte* buffer, nint count);

    static readonly string[] s_ids =
    [
{ids}
    ];
    static byte* s_buffer;
    static int s_length, s_rows, s_vectors;

    static int Main()
    {{
        byte* buffer = stackalloc byte[4096];
        s_buffer = buffer;
{calls}
        Text("D ");
        Decimal(s_rows);
        Text(" ");
        Decimal(s_vectors);
        Text("\\n");
        Flush();
        return 0;
    }}

    static void Flush()
    {{
        for (int done = 0; done < s_length;)
            done += (int)Write(1, s_buffer + done, s_length - done);
        s_length = 0;
    }}

    static void Text(string text)
    {{
        foreach (char c in text)
            s_buffer[s_length++] = (byte)c;
    }}

    static void Decimal(int value)
    {{
        if (value >= 10)
            Decimal(value / 10);
        s_buffer[s_length++] = (byte)('0' + value % 10);
    }}

    static void Hex(ulong value)
    {{
        s_buffer[s_length++] = (byte)' ';
        int shift = 60;
        while (shift > 0 && (value >> shift) == 0)
            shift -= 4;
        for (; shift >= 0; shift -= 4)
            s_buffer[s_length++] = (byte)"0123456789abcdef"[(int)(value >> shift) & 15];
    }}

    static int s_last = -1;

    static void Begin(int row, int vector)
    {{
        if (s_length > 3072)
            Flush();
        if (row != s_last)
        {{
            s_last = row;
            s_rows++;
        }}
        s_vectors++;
        Text("R ");
        Text(s_ids[row]);
        Text(" ");
        Decimal(vector);
    }}

    static void End() => Text("\\n");

    // The bytes the oracle fills a struct argument with (Values.Pattern in m2/oracle/Oracle.cs).
    static void Fill(byte* bytes, int size)
    {{
        for (int i = 0; i < size; i++)
            bytes[i] = (byte)((i * 0x9D) ^ (i >> 7) ^ 0xA5);
    }}

    static void Runs(byte* bytes, int size)
    {{
        bool any = false;
        Text(" ");
        for (int i = 0; i < size;)
        {{
            if (bytes[i] == (byte)((i * 0x9D) ^ (i >> 7) ^ 0xA5))
            {{
                i++;
                continue;
            }}
            if (any)
                Text(",");
            any = true;
            Decimal(i);
            Text(":");
            for (; i < size && bytes[i] != (byte)((i * 0x9D) ^ (i >> 7) ^ 0xA5); i++)
            {{
                s_buffer[s_length++] = (byte)"0123456789ABCDEF"[bytes[i] >> 4];
                s_buffer[s_length++] = (byte)"0123456789ABCDEF"[bytes[i] & 15];
            }}
        }}
        if (!any)
            Text("-");
    }}

{accessors}

{methods}

{data}
}}
"""


def compare(args):
    rows, expected, skipped = level_rows(args)
    by_id = {row["id"]: row for row in rows}
    results = {row["id"]: {"id": row["id"], "level": args.level, "vectors": 0, "errors": []} for row in rows}
    done = None
    with open(args.output, errors="replace") as f:
        for line in f:
            fields = line.split()
            if fields[:1] == ["D"] and len(fields) == 3:
                done = (int(fields[1]), int(fields[2]))
                continue
            if fields[:1] != ["R"] or len(fields) < 4 or fields[1] not in results:
                continue
            result = results[fields[1]]
            index = int(fields[2])
            vector = expected[fields[1]]["vectors"][index]
            result["vectors"] += 1
            check(result, by_id[fields[1]], vector, index, fields[3:])
    with open(os.path.join(args.driver, "skipped.json")) as f:
        skipped.update(json.load(f))
    failed = 0
    os.makedirs(args.out, exist_ok=True)
    with open(os.path.join(args.out, f"results-{args.level}.jsonl"), "w") as f:
        for r in results.values():
            if r["id"] in skipped:
                continue
            wanted = len(expected[r["id"]]["vectors"])
            if r["vectors"] != wanted:
                r["errors"].append(f"{r['vectors']} of {wanted} vectors ran")
            r["result"] = "fail" if r["errors"] else "pass"
            failed += bool(r["errors"])
            f.write(json.dumps(r) + "\n")
            if r["errors"]:
                print(f"FAIL {r['id']} {args.level}: " + "; ".join(r["errors"][:3]))
    ran = [r for r in results.values() if r["id"] not in skipped]
    if done is None:
        print(f"FAIL {args.level}: the driver did not finish (no 'D' line)")
    summary = {"level": args.level, "rows": len(ran), "passed": len(ran) - failed, "failed": failed,
               "finished": done is not None, "vectors": sum(r["vectors"] for r in ran), "not_run": skipped}
    with open(os.path.join(args.out, f"summary-{args.level}.json"), "w") as f:
        json.dump(summary, f, indent=1)
    print(f"{args.level}: {len(ran) - failed} of {len(ran)} rows matched the oracle on all their "
          f"{summary['vectors']} vectors; {len(skipped)} selected rows not run")
    return 1 if failed or done is None else 0


def check(result, row, vector, index, fields):
    params, ret = manifest.parameters(row["signature"])
    errors = result["errors"]
    if len(errors) > 20:
        return
    refs = [(p, out) for p, out in zip(params, vector["out"]) if p.startswith("ref ")]
    if len(fields) != 1 + len(refs):
        errors.append(f"vector {index}: {len(fields)} fields, expected {1 + len(refs)}")
        return
    args = ", ".join(vector["args"])
    if ret != "void":
        got, want = int(fields[0], 16), int(vector["ret"], 16)
        if not vectors.same_value(got, want, ret):
            errors.append(f"vector {index} ({args}): returned 0x{got:x}, expected 0x{want:x}")
    for (p, want), got in zip(refs, fields[1:]):
        pointee = p[4:]
        if pointee in vectors.WIDTH:
            if not vectors.same_value(int(got, 16), int(want, 16), pointee):
                errors.append(f"vector {index} ({args}): {p} is 0x{int(got, 16):x} after the call, expected {want}")
        elif vectors.struct_changes(got) != [[o, d.upper()] for o, d in want]:
            errors.append(f"vector {index}: {p} changed at {got}, expected {want}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("command", choices=("manifest", "driver", "compare"))
    parser.add_argument("--rows", choices=("manifest", "all"), required=True)
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--level", choices=LEVELS)
    parser.add_argument("--listing")
    parser.add_argument("--corpus")
    parser.add_argument("--expected")
    parser.add_argument("--oracle-log")
    parser.add_argument("--output")
    parser.add_argument("--driver")
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    if args.command == "manifest":
        write_manifest(args)
    elif args.command == "driver":
        generate(args)
    else:
        sys.exit(compare(args))


if __name__ == "__main__":
    main()
