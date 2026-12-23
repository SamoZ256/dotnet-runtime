#!/usr/bin/env python3
"""Summarizes xunit result files written after a marker file.

The test scripts cannot be trusted to signal failures through their exit code: run.sh
exits 0 on unknown switches and merged test runners always report success to the
harness. Missing, crashed, empty or failing results are what decide the outcome.
"""
import argparse
import json
import os
import sys
import xml.etree.ElementTree as ET


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--newer", required=True, help="only consider files modified after this file")
    parser.add_argument("--expect", type=int, help="required number of reported tests")
    parser.add_argument("--expect-files", type=int, help="required number of result files")
    parser.add_argument("--allow-empty", action="store_true",
                        help="accept result files without tests; the libraries test runner sometimes "
                             "writes only the assembly element although the tests ran")
    parser.add_argument("--known-failure", action="append", default=[], metavar="SUBSTRING",
                        help="a failure of a test whose name contains SUBSTRING does not fail the run")
    parser.add_argument("roots", nargs="+")
    args = parser.parse_args()

    since = os.path.getmtime(args.newer)
    results, crashed = [], []
    for root in args.roots:
        for folder, _, files in os.walk(root):
            for name in files:
                path = os.path.join(folder, name)
                if os.path.getmtime(path) <= since:
                    continue
                if name.endswith(".testRun.xml.crashed"):
                    crashed.append(path)
                elif name.endswith(".testRun.xml") or name == "testResults.xml":
                    results.append(path)

    counts = {"Pass": 0, "Fail": 0, "Skip": 0, "NotRun": 0}
    unreadable, empty, errors, failed, known = [], [], [], [], []
    for path in results:
        try:
            root = ET.parse(path).getroot()
        except ET.ParseError:
            unreadable.append(path)
            continue
        tests = list(root.iter("test"))
        if not tests:
            empty.append(path)
        for test in tests:
            result = test.get("result", "NotRun")
            result = result if result in counts else "NotRun"
            counts[result] += 1
            if result == "Fail":
                name = test.get("name", "")
                (known if any(k in name for k in args.known_failure) else failed).append(name)
        # Fixture, cleanup and catastrophic failures are reported as errors, not as tests.
        errors += [f"{path}: {e.get('type', 'error')} {e.get('name', '')}".strip() for e in root.iter("error")]

    total = sum(counts.values())
    summary = {"files": len(results), "total": total, "passed": counts["Pass"], "failed": counts["Fail"],
               "skipped": counts["Skip"], "not_run": counts["NotRun"], "known_failures": known,
               "failures": failed, "errors": errors, "crashed": crashed, "empty": empty, "unreadable": unreadable}
    print(json.dumps(summary))

    ok = bool(results) and not (failed or errors or crashed or unreadable or (empty and not args.allow_empty))
    if args.expect is not None and total != args.expect:
        print(f"Expected {args.expect} tests, found {total}", file=sys.stderr)
        ok = False
    if args.expect_files is not None and len(results) != args.expect_files:
        print(f"Expected {args.expect_files} result files, found {len(results)}", file=sys.stderr)
        ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
