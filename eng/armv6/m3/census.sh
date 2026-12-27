#!/usr/bin/env bash
# The methods of the closures of the M3 apps that a JIT fails to compile, by reason (census.py):
#
#   census.sh [--target armv6|armv7] [--jit Release|Checked] [--single-all] [--expect-none] [APP...]
#
# APPs are what app.sh takes (default: ret42 features). Each is compiled by csc as app.sh compiles it,
# then at MinOpts and with -O by census.py with the options app.sh gives ILC: with the ARMv7 Release
# JIT for its closure and with the --jit configuration (default Checked, whose failures name the
# NYI_ARMV6 site) of the target's JIT. --single-all compiles every method of the closure in
# single-method mode, not only those the app compile does not reach; --expect-none fails if any
# method fails. Output goes to $WORK/m3/census/TARGET-JIT: census.json per optimization level and
# summary.txt.
set -euo pipefail
source "$(dirname "$0")/../scripts/common.sh"
source "$KIT/m3/paths.sh"
usage() { die "Usage: census.sh [--target armv6|armv7] [--jit Release|Checked] [--single-all] [--expect-none] [APP...]"; }
target=armv6 jit_config=Checked
flags=()
while [[ $# -gt 0 && "$1" == -* ]]; do
  case "$1" in
    --target) [[ $# -ge 2 ]] || usage; target="$2"; shift 2;;
    --jit) [[ $# -ge 2 ]] || usage; jit_config="$2"; shift 2;;
    --single-all|--expect-none) flags+=("$1"); shift;;
    *) usage;;
  esac
done
case "$target" in armv6) targetarch=armv6;; armv7) targetarch=arm;; *) usage;; esac
[[ $# -gt 0 ]] || set -- ret42 features
jit="$(cross_jit "$target" "$jit_config")"
reference_jit="$(cross_jit armv7 Release)"
aotsdk="$(linux_arm_aotsdk)"
framework="$(linux_arm_framework)"
out="$M3_CENSUS/$target-${jit_config,,}"
rm -rf -- "$out"
mkdir -p "$out/il"

apps=()
references=()
for app in "$@"; do
  if [[ -d "$app" ]]; then
    app="$(realpath "$app")"
  elif [[ "$app" != */* && -d "$KIT/m3/apps/$app" ]]; then
    app="$KIT/m3/apps/$app"
  else
    die "No app directory $app"
  fi
  app_csc "$app" "$out/il/$(basename "$app").dll" > "$out/il/$(basename "$app").csc.log" 2>&1 ||
    die "csc failed for $app; see $out/il/$(basename "$app").csc.log"
  apps+=("$out/il/$(basename "$app").dll")
  lines="$(app_references "$app")"
  while read -r line; do
    [[ -z "$line" ]] || references+=(-r:"${line#*=}")
  done <<< "$lines"
done
for side in reference target; do
  {
    app_ilc_options "$([[ "$side" == reference ]] && echo arm || echo "$targetarch")"
    printf '%s\n' -r:"$aotsdk/*.dll" -r:"$framework/*.dll" "${references[@]}"
  } > "$out/$side.rsp"
done

# A JIT that crashes would end one ILC process per method; keep their core dumps out of the way.
ulimit -c 0
ilc="$(linux_arm_ilc)"
{
  status=0
  for opt in minopts fullopts; do
    python3 -I "$KIT/m3/census.py" --ilc "$ilc" --options "$out/reference.rsp" --target-options "$out/target.rsp" \
      --jit "$jit" --reference-jit "$reference_jit" --opt "$opt" --out "$out/$opt" "${flags[@]}" "${apps[@]}" ||
      status=1
  done
  exit "$status"
} | tee "$out/summary.txt"
exit "${PIPESTATUS[0]}"
