#!/usr/bin/env python3
"""Prints a step-by-host Markdown table from one or more m0.sh, m1.sh or m2.sh results.jsonl files.

The last result of a step on a host wins, so steps can be re-run.
"""
import json
import sys


def main():
    results, steps, hosts = {}, [], []
    for path in sys.argv[1:]:
        with open(path) as f:
            for line in f:
                if not line.strip():
                    continue
                r = json.loads(line)
                if r["step"] not in steps:
                    steps.append(r["step"])
                if r["host"] not in hosts:
                    hosts.append(r["host"])
                results[(r["step"], r["host"])] = r

    print("| Step | " + " | ".join(hosts) + " |")
    print("|---|" + "---|" * len(hosts))
    for step in steps:
        cells = []
        for host in hosts:
            r = results.get((step, host))
            if not r:
                cells.append("-")
            elif r["status"] == "pass":
                cells.append(f"pass ({int(r['seconds']) // 60} min)")
            else:
                error = r.get("first_error", "").replace("|", "\\|")
                cells.append(f"**fail** (exit {r['exit_code']}): {error}" if error else f"**fail** (exit {r['exit_code']})")
        print(f"| {step} | " + " | ".join(cells) + " |")


if __name__ == "__main__":
    main()
