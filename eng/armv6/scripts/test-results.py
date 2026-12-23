#!/usr/bin/env python3
"""Summarizes xunit result files written after a marker file.

The test scripts cannot be trusted to signal failures through their exit code: run.sh
exits 0 on unknown switches and merged test runners always report success to the
harness. Missing, crashed or failing results are what decide the outcome.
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
    unreadable = []
    for path in results:
        try:
            tests = ET.parse(path).getroot().iter("test")
        except ET.ParseError:
            unreadable.append(path)
            continue
        for test in tests:
            result = test.get("result", "NotRun")
            counts[result if result in counts else "NotRun"] += 1

    total = sum(counts.values())
    summary = {"files": len(results), "crashed": crashed, "unreadable": unreadable, "total": total,
               "passed": counts["Pass"], "failed": counts["Fail"], "skipped": counts["Skip"],
               "not_run": counts["NotRun"]}
    print(json.dumps(summary))

    ok = results and not crashed and not unreadable and counts["Fail"] == 0
    if args.expect is not None and total != args.expect:
        print(f"Expected {args.expect} tests, found {total}", file=sys.stderr)
        ok = False
    if args.expect_files is not None and len(results) != args.expect_files:
        print(f"Expected {args.expect_files} result files, found {len(results)}", file=sys.stderr)
        ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
