#!/usr/bin/env bash
# Summarizes the M3 CI artifacts downloaded into ARTIFACTS (one m3-ARCH directory each, holding
# m3-logs.tar.gz) as Markdown, and compares what single jobs cannot. The amd64 and arm64 hosts must
# build the ARMv6 apps byte for byte alike: ILC's objects and the gate and shipping executables, as
# m3.sh collect lists them. Their corpus runner results, census summaries and linker conformance
# facts must be the same.
set -euo pipefail
[[ $# -eq 1 ]] || { echo "Usage: report.sh ARTIFACTS" >&2; exit 2; }
kit="$(cd "$(dirname "$0")/.." && pwd)"
cd "$1"
for dir in m3-*/; do
  [[ -f "$dir/m3-logs.tar.gz" ]] && tar -xzf "$dir/m3-logs.tar.gz" -C "$dir"
done

echo "## M3 steps"
echo
shopt -s nullglob
results=(m3-*/logs/m3/results.jsonl)
if [[ "${#results[@]}" -gt 0 ]]; then
  python3 -I "$kit/m0/report.py" "${results[@]}"
else
  echo "No results."
fi

# The files of either host whose paths match the find pattern PATTERN, relative to m3-ARCH.
files_of() {
  local host
  for host in m3-amd64 m3-arm64; do
    [[ ! -d "$host" ]] || (cd "$host" && find . -path "$1" -type f | sed 's|^\./||')
  done | LC_ALL=C sort -u
}

# Returns 0 if both hosts have FILE with the same contents, and prints how they differ otherwise.
same_on_hosts() {
  if [[ ! -f "m3-amd64/$1" || ! -f "m3-arm64/$1" ]]; then
    echo "\`$1\` is missing from one of the hosts."
  elif ! cmp -s "m3-amd64/$1" "m3-arm64/$1"; then
    echo "\`$1\` differs between the amd64 and the arm64 host:"
    echo '```'
    diff "m3-amd64/$1" "m3-arm64/$1" | head -40 || true
    echo '```'
  else
    return 0
  fi
  return 1
}

status=0
echo
echo "## ARMv6 apps from the amd64 and arm64 hosts"
echo
amd64=m3-amd64/m3/compare/outputs.json
arm64=m3-arm64/m3/compare/outputs.json
if [[ ! -f "$amd64" || ! -f "$arm64" ]]; then
  echo "Missing the outputs of one of the hosts."
  status=1
else
  python3 -I -c '
import json, sys
names = set()
for path in sys.argv[1:]:
    with open(path) as f:
        names |= set(json.load(f)["files"])
builds = sorted({"/".join(name.split("/")[:2]) for name in names})
print(f"{len(names)} files of {len(builds)} builds: " + ", ".join(f"`{b}`" for b in builds))' "$amd64" "$arm64"
  echo
  echo '```'
  python3 -I "$kit/scripts/zero-diff.py" compare --raw "$amd64" "$arm64" 2>&1 > cross-host.json || status=1
  echo '```'
fi

echo
echo "## Corpus runner"
echo
mapfile -t files < <(files_of './m3/corpus-runner/*/summary-*.json')
[[ "${#files[@]}" -gt 0 ]] || echo "No results."
for file in "${files[@]}"; do
  same_on_hosts "$file" || { status=1; continue; }
  python3 -I -c '
import json, os, sys
with open(sys.argv[1]) as f:
    s = json.load(f)
run = os.path.basename(os.path.dirname(sys.argv[1]))
level, passed, rows, vectors, not_run = s["level"], s["passed"], s["rows"], s["vectors"], len(s["not_run"])
print(f"- `{run}` {level}: {passed} of {rows} rows matched the oracle on {vectors} vectors, {not_run} not run; "
      "the same on both hosts")' "m3-arm64/$file"
done

echo
echo "## Census"
mapfile -t files < <(files_of './m3/census/*/summary.txt')
[[ "${#files[@]}" -gt 0 ]] || { echo; echo "No results."; }
for file in "${files[@]}"; do
  echo
  if same_on_hosts "$file"; then
    echo "\`$(basename "$(dirname "$file")")\`, the same on both hosts:"
    echo '```'
    cat "m3-arm64/$file"
    echo '```'
  else
    status=1
  fi
done

echo
echo "## Linker conformance"
echo
file=m3/linker/facts.txt
if same_on_hosts "$file"; then
  echo "The same $(grep -c '^fact ' "m3-arm64/$file") facts on both hosts."
else
  status=1
fi

echo
echo "## Raspberry Pi bundle"
echo
file=device/pi-demo/SHA256SUMS
if same_on_hosts "$file"; then
  echo "The same $(wc -l < "m3-arm64/$file") files on both hosts, in the artifacts pi-demo-amd64 and pi-demo-arm64."
else
  status=1
fi
for log in m3-*/device/rehearsal/*/run.log; do
  [[ -f "$log" ]] || continue
  echo "- ${log%%/*} rehearsal \`$(basename "$(dirname "$log")")\`: $(grep -aE '^([0-9]+ of [0-9]+ passed|STOP:)' "$log" | tail -n 1)"
done
exit "$status"
