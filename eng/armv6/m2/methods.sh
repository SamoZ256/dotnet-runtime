#!/usr/bin/env bash
# Compiles the M2 method corpus with a cross JIT through ILC's single-method mode and checks
# the code of every method (see methods.py):
#
#   methods.sh --mode armv6|armv7 --jit CHECKED_JIT [--release-jit RELEASE_JIT]
#              [--out DIR] [--filter REGEX] [--jobs N] [--no-build]
#
# armv6 expects the ARMv6 JIT (clrjit_unix_armv6_<host>): A32 code for ARM1176, and an
# explicit failure for every 'nyi' row. armv7 expects the linux-arm JIT
# (clrjit_universal_arm_<host>), which compiles every row, as the control. The corpus is
# rebuilt first unless --no-build is given. Results go to DIR (default $WORK/m2/methods/MODE).
set -euo pipefail
source "$(dirname "$0")/../scripts/common.sh"
source "$KIT/m2/paths.sh"
usage() { die "Usage: methods.sh --mode armv6|armv7 --jit CHECKED_JIT [--release-jit RELEASE_JIT] [--out DIR] [--filter REGEX] [--jobs N] [--no-build]"; }
mode= jit= out= build=1
extra=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) mode="$2"; shift 2;;
    --jit) jit="$2"; shift 2;;
    --release-jit) extra+=(--release-jit "$2"); shift 2;;
    --out) out="$2"; shift 2;;
    --filter|--jobs) extra+=("$1" "$2"); shift 2;;
    --no-build) build=0; shift;;
    *) usage;;
  esac
done
[[ "$mode" == armv6 || "$mode" == armv7 ]] || usage
[[ -f "$jit" ]] || die "JIT not found: $jit"
ilc="$(linux_arm_ilc)"
aotsdk="$(linux_arm_aotsdk)"
framework="$(linux_arm_framework)"
out="${out:-$M2/methods/$mode}"
[[ "$build" -eq 0 ]] || "$KIT/m2/corpus/build.sh"
[[ -f "$M2_CORPUS/manifest.tsv" ]] || die "No corpus in $M2_CORPUS; run corpus/build.sh"
rm -rf -- "${out:?}"
mkdir -p "$out"
# A Checked JIT reports NYI_ARMV6 as an assertion, which ends ILC, about a thousand times per
# run. Without core dumps that stays cheap; a kernel core pattern that pipes to a crash
# reporter ignores this limit, though (see the README).
ulimit -c 0
"$KIT/m2/methods.py" --mode "$mode" --jit "$jit" --out "$out" --manifest "$M2_CORPUS/manifest.tsv" \
  --corpus "$M2_CORPUS" --ilc "$ilc" --aotsdk "$aotsdk" --framework "$framework" \
  --gate "$KIT/scripts/armv6-isa-check.py" "${extra[@]}"
