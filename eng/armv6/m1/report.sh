#!/usr/bin/env bash
# Summarizes the M1 CI artifacts downloaded into ARTIFACTS (one m1-JOB-ARCH directory each,
# holding m1-logs.tar.gz) as Markdown, and compares what single jobs cannot:
#   - the armv6 build with the linux-arm build of the same host (compare-builds.py), which
#     must pass;
#   - the armv6 runtime pack built on the two hosts (zero-diff.py), for information.
set -euo pipefail
[[ $# -eq 1 ]] || { echo "Usage: report.sh ARTIFACTS" >&2; exit 2; }
kit="$(cd "$(dirname "$0")/.." && pwd)"
cd "$1"
for dir in m1-*/; do
  [[ -f "$dir/m1-logs.tar.gz" ]] && tar -xzf "$dir/m1-logs.tar.gz" -C "$dir"
done

echo "## M1 steps"
echo
shopt -s nullglob
results=(m1-*/logs/m1/results.jsonl)
if [[ "${#results[@]}" -gt 0 ]]; then
  python3 -I "$kit/m0/report.py" "${results[@]}"
else
  echo "No results."
fi

status=0
for arch in amd64 arm64; do
  arm="m1-armv7-zero-diff-$arch/m1/compare/arm"
  armv6="m1-armv6-native-$arch/m1/compare/armv6"
  echo
  echo "## armv6 compared with linux-arm ($arch host)"
  echo
  if [[ ! -d "$arm" || ! -d "$armv6" ]]; then
    echo "Missing the inputs of one of the builds."
    status=1
    continue
  fi
  echo '```'
  {
    python3 -I "$kit/scripts/compare-builds.py" files "$arm/aotsdk.txt" "$armv6/aotsdk.txt" &&
    python3 -I "$kit/scripts/compare-builds.py" files "$arm/native.txt" "$armv6/native.txt" &&
    python3 -I "$kit/scripts/compare-builds.py" defines --only /nativeaot/ \
      "$arm/compile_commands.coreclr.json" "$(cat "$arm/checkout.txt")" \
      "$armv6/compile_commands.coreclr.json" "$(cat "$armv6/checkout.txt")" "$kit/m1/defines-nativeaot.expected" &&
    python3 -I "$kit/scripts/compare-builds.py" defines \
      "$arm/compile_commands.native.json" "$(cat "$arm/checkout.txt")" \
      "$armv6/compile_commands.native.json" "$(cat "$armv6/checkout.txt")" "$kit/m1/defines-native.expected"
  } 2>&1 || status=1
  echo '```'
done

echo
echo "## armv6 runtime pack built on amd64 and arm64"
echo
amd64=m1-armv6-native-amd64/m1/compare/armv6/outputs.json
arm64=m1-armv6-native-arm64/m1/compare/armv6/outputs.json
if [[ -f "$amd64" && -f "$arm64" ]]; then
  echo '```'
  python3 -I "$kit/scripts/zero-diff.py" compare --raw "$amd64" "$arm64" 2>&1 > cross-host.json || true
  echo '```'
else
  echo "Missing the output manifest of one of the hosts."
fi
exit "$status"
