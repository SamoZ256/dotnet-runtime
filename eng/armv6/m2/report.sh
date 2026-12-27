#!/usr/bin/env bash
# Summarizes the M2 CI artifacts downloaded into ARTIFACTS (one m2-ARCH directory each,
# holding m2-logs.tar.gz) as Markdown, and compares what single jobs cannot: the code that the
# ARMv6 and ARMv7 JITs built on the two hosts generate for the corpus, which must be identical.
set -euo pipefail
[[ $# -eq 1 ]] || { echo "Usage: report.sh ARTIFACTS" >&2; exit 2; }
kit="$(cd "$(dirname "$0")/.." && pwd)"
cd "$1"
for dir in m2-*/; do
  [[ -f "$dir/m2-logs.tar.gz" ]] && tar -xzf "$dir/m2-logs.tar.gz" -C "$dir"
done

echo "## M2 steps"
echo
shopt -s nullglob
results=(m2-*/logs/m2/results.jsonl)
if [[ "${#results[@]}" -gt 0 ]]; then
  python3 -I "$kit/m0/report.py" "${results[@]}"
else
  echo "No results."
fi

status=0
for mode in armv6 armv7; do
  amd64="m2-amd64/m2/compare/code-$mode.tsv"
  arm64="m2-arm64/m2/compare/code-$mode.tsv"
  echo
  echo "## $mode corpus code from the amd64 and arm64 hosts"
  echo
  if [[ ! -f "$amd64" || ! -f "$arm64" ]]; then
    echo "Missing the code from one of the hosts."
    status=1
  elif cmp -s "$amd64" "$arm64"; then
    echo "Identical: $(wc -l < "$amd64") compiled methods."
  else
    echo "Different:"
    echo '```'
    diff "$amd64" "$arm64" | head -40 || true
    echo '```'
    status=1
  fi
done
exit "$status"
