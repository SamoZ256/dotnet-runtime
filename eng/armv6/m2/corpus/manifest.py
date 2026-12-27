#!/usr/bin/env python3
"""Checks and drafts the method manifest of the corpus against the oracle's listing.

  manifest.py check MANIFEST LISTING   every listed method has exactly one row and every row
                                       matches a listed method; rows ILC can select are the
                                       first overload; the IL of a 'nyi' row has the feature its
                                       reason names; the vectors of a row that compiles are ones
                                       the harness can pass, or 'none' for a known reason
  manifest.py draft LISTING [ASSEMBLY...]
                                       prints rows for the listed methods (of the given
                                       assemblies) with the status and vectors the rules give,
                                       for review

Manifest columns, tab-separated, with a header line:
  id         unique name: bu.[<file>.]<type>.<method>[-<overload>] for the BringUp tests
             (with the file when it has an assembly of its own), st.<class>.<method> for
             the generated ones
  type       assembly-qualified type name as ILC's --singlemethodtypename takes it
  method     method name
  signature  return(parameters), see Oracle.cs; 'instance ' for instance methods
  status     ok             compiles at MinOpts and with -O
             nyi:<reason>   the ARMv6 JIT fails at both levels with one of the NYI_ARMV6
                            messages of NYI_MESSAGES[<reason>]
             nyi:<reason>/ok  fails like that at MinOpts and compiles with -O, where the
                            optimizer removes what the reason names
             skip:<reason>  not compiled: ILC cannot select the method, or fails on it with
                            any JIT
  vectors    what the oracle, the M2 execution harness and the M3 corpus runner call the method
             with at the levels it compiles: auto | range:LO..HI (every integer argument) |
             none:<reason>, for a signature the harness cannot pass (executable()) or a reason
             of NO_VECTORS; none:nyi and none:skip for a row that compiles at neither level
"""
import json
import sys

COLUMNS = ["id", "type", "method", "signature", "status", "vectors"]
# The IL features that the oracle lists for each method (Oracle.cs). The ARMv6 JIT of M2 failed
# on all of them; since M3 it generates them all.
FEATURES = ["call", "static", "array", "throw", "eh", "switch", "checked", "div", "rem", "lmul", "lshift", "lconv",
            "localloc", "object", "volatile"]
# What the ARMv6 JIT still refuses and IL can reach, by 'nyi' reason, with the NYI_ARMV6 messages
# (grep -rn NYI_ARMV6 src/coreclr/jit) that a row may fail with. No corpus method reaches one.
NYI_MESSAGES = {
    # ckfinite (M5), which C# does not emit.
    "checked": ("ckfinite",),
}
# Why a row that compiles has no vectors, apart from a signature the harness cannot pass.
NO_VECTORS = {
    "cctor": "a static constructor, which the runtime runs",
    "throws": "throws for every argument",
    "oracle": "the oracle's runtime does not return what linux-arm NativeAOT returns",
}
SCALARS = {"bool", "char", "int8", "uint8", "int16", "uint16", "int32", "uint32", "int64", "uint64", "float32",
           "float64"}
OPTS = ("minopts", "fullopts")


def level_status(status, opt):
    """The status of a row at one optimization level: 'ok', 'nyi:<reason>' or 'skip:<reason>'."""
    if status.endswith("/ok"):
        return status.removesuffix("/ok") if opt == "minopts" else "ok"
    return status


def read_manifest(path):
    rows = []
    header = None
    with open(path) as f:
        for number, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            cells = line.split("\t")
            if header is None:
                header = cells
                if header != COLUMNS:
                    sys.exit(f"{path}: header must be {COLUMNS}")
                continue
            if len(cells) != len(COLUMNS):
                sys.exit(f"{path}:{number}: expected {len(COLUMNS)} columns")
            rows.append(dict(zip(COLUMNS, cells)))
    return rows


def read_listing(path):
    """The listed methods, without those of the Xunit stubs."""
    with open(path) as f:
        methods = [json.loads(line) for line in f if line.strip()]
    return [m for m in methods if not m["type"].startswith("Xunit.")]


def type_name(method):
    return f"{method['type']}, {method['assembly']}"


def parameters(signature):
    signature = signature.removeprefix("instance ")
    inner = signature[signature.index("(") + 1:-1]
    return [p for p in inner.split(",") if p], signature[:signature.index("(")]


def executable(signature):
    """Returns 'auto', or 'none:<reason>' if the harness cannot pass the arguments."""
    if signature.startswith("instance "):
        return "none:instance"
    params, ret = parameters(signature)
    for t in params + [ret]:
        base = t.removeprefix("ref ")
        if t == "void" or base in SCALARS:
            continue
        if t.startswith("ref valuetype "):
            continue
        return "none:" + base.split(" ")[0].split(".")[-1]
    return "auto"


def draft_status(method, first):
    if not first:
        return "skip:overload"
    if method["generic"]:
        return "skip:generic"
    return "ok"


def draft_vectors(method, status):
    if status != "ok":
        return "none:" + status.split(":")[0]
    return "none:cctor" if method["method"] == ".cctor" else executable(method["signature"])


def draft(listing, assemblies):
    print("\t".join(COLUMNS))
    for m in listing:
        if assemblies and m["assembly"] not in assemblies:
            continue
        scope = m["assembly"].removeprefix("BringUp").lstrip(".")
        name = ".".join(filter(None, [scope, m["type"].replace("+", "."), m["method"].lstrip(".")]))
        suffix = "" if m["overload"] == 1 else f"-{m['overload']}"
        status = draft_status(m, m["overload"] == 1)
        print("\t".join([f"bu.{name}{suffix}", type_name(m), m["method"], m["signature"], status,
                         draft_vectors(m, status)]))


def check(rows, listing):
    errors = []
    by_key = {}
    for m in listing:
        by_key[(type_name(m), m["method"], m["signature"])] = m
    ids = set()
    seen = set()
    for row in rows:
        where = row["id"]
        if row["id"] in ids:
            errors.append(f"{where}: duplicate id")
        ids.add(row["id"])
        key = (row["type"], row["method"], row["signature"])
        m = by_key.get(key)
        if m is None:
            errors.append(f"{where}: no method {row['method']} {row['signature']} in {row['type']}")
            continue
        if key in seen:
            errors.append(f"{where}: the method has another row")
        seen.add(key)
        status = row["status"]
        vectors = row["vectors"]
        if status.startswith("skip:"):
            if vectors != "none:skip":
                errors.append(f"{where}: a row that is not compiled must have the vectors 'none:skip'")
            continue
        levels = {level_status(status, opt) for opt in OPTS}
        nyi = [level.removeprefix("nyi:") for level in levels if level.startswith("nyi:")]
        if not (status == "ok" or (nyi and levels <= {"ok", "nyi:" + nyi[0]})):
            errors.append(f"{where}: unknown status '{status}'")
            continue
        if nyi and nyi[0] not in NYI_MESSAGES:
            errors.append(f"{where}: manifest.py has no NYI_ARMV6 messages for nyi:{nyi[0]}")
        if nyi and nyi[0] in FEATURES and nyi[0] not in m["features"]:
            errors.append(f"{where}: '{status}' but the IL has no {nyi[0]}")
        if m["overload"] != 1:
            errors.append(f"{where}: ILC selects the first overload of {row['method']}; mark this one 'skip:overload'")
        if "ok" not in levels:
            if vectors != "none:nyi":
                errors.append(f"{where}: a row that compiles at neither level must have the vectors 'none:nyi'")
        elif vectors.startswith("none:"):
            if vectors != executable(row["signature"]) and vectors.removeprefix("none:") not in NO_VECTORS:
                errors.append(f"{where}: no vectors for an unknown reason, '{vectors}'")
        elif not (vectors == "auto" or vectors.startswith("range:")):
            errors.append(f"{where}: unknown vectors '{vectors}'")
        elif executable(row["signature"]) != "auto":
            errors.append(f"{where}: the harness cannot pass {row['signature']}; use '{executable(row['signature'])}'")
    for key, m in by_key.items():
        if key not in seen:
            errors.append(f"{type_name(m)}::{m['method']} {m['signature']} has no row")
    return errors


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "check":
        rows = read_manifest(sys.argv[2])
        errors = check(rows, read_listing(sys.argv[3]))
        for e in errors:
            print("ERROR:", e)
        counts = {}
        for row in rows:
            key = row["status"].split(":")[0]
            counts[key] = counts.get(key, 0) + 1
        print(f"{len(rows)} rows: " + ", ".join(f"{v} {k}" for k, v in sorted(counts.items())))
        sys.exit(1 if errors else 0)
    if len(sys.argv) >= 3 and sys.argv[1] == "draft":
        draft(read_listing(sys.argv[2]), set(sys.argv[3:]))
        return
    sys.exit(__doc__)


if __name__ == "__main__":
    main()
