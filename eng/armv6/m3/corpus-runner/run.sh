#!/usr/bin/env bash
# Runs the M2 method corpus as a NativeAOT app on the oracle's vectors (runner.py):
#
#   corpus-runner/run.sh [--target armv6|armv7] [--jit Release|Checked] [--rows manifest|all]
#
# Needs the corpus and the oracle of the m2.sh corpus step (m2/paths.sh). runner.py selects the rows:
# those the manifest says compile, at each optimization level, and with --rows all (default for
# armv7) also every 'nyi' one. 'Oracle run' computes their results. For each level, runner.py writes
# a driver app, app.sh builds and runs it (MinOpts, or -O for fullopts) with the --jit configuration
# (default Release) of the target's JIT, and runner.py compares its output with the oracle's.
# Output goes to $WORK/m3/corpus-runner/TARGET-JIT-ROWS; the apps are built in
# $WORK/m3/apps/corpus-LEVEL/TARGET-JIT-ROWS.
set -euo pipefail
source "$(dirname "$0")/../../scripts/common.sh"
source "$KIT/m2/paths.sh"
source "$KIT/m3/paths.sh"
usage() { die "Usage: corpus-runner/run.sh [--target armv6|armv7] [--jit Release|Checked] [--rows manifest|all]"; }
target=armv6 jit_config=Release rows=
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || usage
  case "$1" in
    --target) target="$2";;
    --jit) jit_config="$2";;
    --rows) rows="$2";;
    *) usage;;
  esac
  shift 2
done
case "$target" in armv6|armv7) ;; *) usage;; esac
[[ -n "$rows" ]] || rows="$([[ "$target" == armv7 ]] && echo all || echo manifest)"
case "$rows" in manifest|all) ;; *) usage;; esac
[[ -f "$M2_CORPUS/manifest.tsv" && -f "$M2_ORACLE/Oracle.dll" ]] ||
  die "No corpus in $M2_CORPUS; run the corpus step of m2.sh"
variant="$target-${jit_config,,}-$rows"
out="$M3_CORPUS_RUNNER/$variant"
rm -rf -- "$out"
mkdir -p "$out"
runner=(python3 -I "$KIT/m3/corpus-runner/runner.py")

"${runner[@]}" manifest --rows "$rows" --manifest "$M2_CORPUS/manifest.tsv" --out "$out/manifest.tsv"
rc=0
"$REPO/.dotnet/dotnet" exec "$M2_ORACLE/Oracle.dll" run "$out/manifest.tsv" "$M2_CORPUS" "$out/expected.json" \
  "${M2_SEED:-1}" > "$out/oracle.out" 2> "$out/oracle.log" || rc=$?
tail -n 1 "$out/oracle.out"
# The oracle reports each row it cannot run as 'ID: WHY' on stderr; the methods' output goes to stdout.
# Only 'nyi' rows may throw.
if [[ "$rc" -ne 0 ]]; then
  [[ "$rows" == all ]] || die "The oracle failed on rows the manifest says compile; see $out/oracle.log"
  ! grep -Ev '^[^ ]+: threw ' "$out/oracle.log" ||
    die "The oracle failed for another reason than an exception; see $out/oracle.log"
fi

status=0
for level in minopts fullopts; do
  app="$out/corpus-$level"
  common=(--level "$level" --rows "$rows" --manifest "$M2_CORPUS/manifest.tsv" --expected "$out/expected.json"
    --oracle-log "$out/oracle.log")
  "${runner[@]}" driver "${common[@]}" --listing "$M2_CORPUS/methods.jsonl" --corpus "$M2_CORPUS" --out "$app"
  optimize=()
  [[ "$level" == minopts ]] || optimize=(-O)
  build="$M3_APPS/corpus-$level/$variant"
  rc=0
  "$KIT/m3/app.sh" --target "$target" --jit "$jit_config" "${optimize[@]}" --out "$build" "$app" \
    > "$out/app-$level.log" 2>&1 || rc=$?
  cat "$build/summary.txt"
  if [[ "$rc" -ne 0 ]]; then
    [[ ! -f "$build/failed-reasons.txt" ]] || cat "$build/failed-reasons.txt"
    echo "FAIL $level: the driver app stops at $(sed -nE 's/^FAIL ([a-z]+):.*/\1/p' "$build/summary.txt"); see $out/app-$level.log"
    status=1
    continue
  fi
  "${runner[@]}" compare "${common[@]}" --driver "$app" --output "$build/run.stdout" --out "$out" || status=1
done
exit "$status"
