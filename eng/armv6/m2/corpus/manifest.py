#!/usr/bin/env python3
"""Checks and drafts the M2 method manifest against the oracle's listing of the corpus.

  manifest.py check MANIFEST LISTING   every listed method has exactly one row and every row
                                       matches a listed method; rows ILC can select are the
                                       first overload; 'ok' rows have none of the IL features
                                       that M2 excludes, and the IL of a 'nyi' row has the one
                                       its reason names
  manifest.py draft LISTING [ASSEMBLY...]
                                       prints rows for the listed methods (of the given
                                       assemblies) with the status the rules give, for review

Manifest columns, tab-separated, with a header line:
  id         unique name: bu.[<file>.]<type>.<method>[-<overload>] for the BringUp tests
             (with the file when it has an assembly of its own), st.<class>.<method> for
             the generated ones
  type       assembly-qualified type name as ILC's --singlemethodtypename takes it
  method     method name
  signature  return(parameters), see Oracle.cs; 'instance ' for instance methods
  status     ok             compiles at MinOpts and with -O
             ok:<why>       the same, although the IL has a feature that M2 excludes,
                            because the JIT removes it at both levels
             nyi:<reason>   the ARMv6 JIT fails at both levels with one of the NYI_ARMV6
                            messages of NYI_MESSAGES[<reason>]
             nyi:<reason>/ok  fails like that at MinOpts and compiles with -O, where the
                            optimizer removes what the reason names
             skip:<reason>  not compiled: ILC cannot select the method, or fails on it with
                            any JIT
  vectors    auto | range:LO..HI (integer arguments) | none:<reason> (compile only); the
             harness runs the levels that compile
"""
import json
import sys

COLUMNS = ["id", "type", "method", "signature", "status", "vectors"]
# IL features that make a method fail in M2, in the order the status names them.
EXCLUDED = ["call", "static", "array", "throw", "eh", "switch", "checked", "div", "rem", "lmul", "lshift", "lconv",
            "localloc", "object", "volatile"]
# The NYI_ARMV6 messages of the ARMv6 JIT (grep -rn NYI_ARMV6 src/coreclr/jit) that each 'nyi'
# reason may fail with. The JIT stops at the first construct it cannot generate. Calls load
# their target from a relocatable address; helpers are called through one too, or directly.
HELPER_MESSAGES = ("Helper call", "Relocatable address", "Calls")
NYI_MESSAGES = {
    "call": ("Relocatable address", "Calls", "Direct call"),
    "static": ("Static field address",) + HELPER_MESSAGES,
    "array": HELPER_MESSAGES,
    "throw": HELPER_MESSAGES,
    "eh": ("Funclets", "Call to a finally"),
    "switch": ("Switch", "Jump table"),
    "checked": ("ckfinite",) + HELPER_MESSAGES,
    "div": HELPER_MESSAGES,
    "rem": HELPER_MESSAGES,
    "lmul": HELPER_MESSAGES,
    "lshift": HELPER_MESSAGES,
    "lconv": HELPER_MESSAGES,
    "localloc": ("localloc",),
    "object": HELPER_MESSAGES,
    "volatile": ("Memory barrier",),
    # Helper calls the JIT adds itself, such as struct copies at MinOpts.
    "helper": HELPER_MESSAGES,
    # Frames of 4096 bytes or more.
    "probe": ("Stack probe",),
    # Frames with an unsafe buffer.
    "gs": ("GS cookie",),
}
SCALARS = {"bool", "char", "int8", "uint8", "int16", "uint16", "int32", "uint32", "int64", "uint64", "float32",
           "float64"}
OPTS = ("minopts", "fullopts")


def level_status(status, opt):
    """The status of a row at one optimization level: 'ok', 'nyi:<reason>' or 'skip:<reason>'."""
    if status.startswith("ok:"):
        return "ok"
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
    features = method["features"]
    for feature in EXCLUDED:
        if feature in features:
            return "nyi:" + feature
    return "ok"


def draft(listing, assemblies):
    print("\t".join(COLUMNS))
    for m in listing:
        if assemblies and m["assembly"] not in assemblies:
            continue
        scope = m["assembly"].removeprefix("BringUp").lstrip(".")
        name = ".".join(filter(None, [scope, m["type"].replace("+", "."), m["method"].lstrip(".")]))
        suffix = "" if m["overload"] == 1 else f"-{m['overload']}"
        status = draft_status(m, m["overload"] == 1)
        vectors = executable(m["signature"]) if status == "ok" else "none:" + status.split(":")[0]
        print("\t".join([f"bu.{name}{suffix}", type_name(m), m["method"], m["signature"], status, vectors]))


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
        if status.startswith("skip:"):
            continue
        levels = {level_status(status, opt) for opt in OPTS}
        nyi = [level.removeprefix("nyi:") for level in levels if level.startswith("nyi:")]
        if not (status == "ok" or (status.startswith("ok:") and len(status) > 3)
                or (nyi and levels <= {"ok", "nyi:" + nyi[0]})):
            errors.append(f"{where}: unknown status '{status}'")
            continue
        if nyi and nyi[0] not in NYI_MESSAGES:
            errors.append(f"{where}: manifest.py has no NYI_ARMV6 messages for nyi:{nyi[0]}")
        if nyi and nyi[0] in EXCLUDED and nyi[0] not in m["features"]:
            errors.append(f"{where}: '{status}' but the IL has no {nyi[0]}")
        if m["overload"] != 1:
            errors.append(f"{where}: ILC selects the first overload of {row['method']}; mark this one 'skip:overload'")
        if status == "ok":
            bad = [f for f in EXCLUDED if f in m["features"]]
            if bad:
                errors.append(f"{where}: 'ok' but the IL has {', '.join(bad)}")
        if "ok" in levels:
            vectors = row["vectors"]
            if not (vectors == "auto" or vectors.startswith("range:") or vectors.startswith("none:")):
                errors.append(f"{where}: unknown vectors '{vectors}'")
            if not vectors.startswith("none:") and executable(row["signature"]) != "auto":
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
