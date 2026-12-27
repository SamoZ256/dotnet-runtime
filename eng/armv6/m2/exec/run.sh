#!/usr/bin/env bash
# Runs the methods that methods.sh compiled under qemu-arm and compares their results with
# those of the host .NET oracle:
#
#   exec/run.sh --mode armv6|armv7 [--methods DIR] [--out DIR]
#
# armv6 runs the A32 code of the ARMv6 JIT on arm1176 with a harness built by armv6-cc;
# armv7 runs the Thumb-2 code of the linux-arm JIT (entry address with bit 0 set) on
# cortex-a7 with a harness built like the M1 helpers control. Every row of the manifest
# whose vectors are not 'none:' runs at each level at which it is 'ok' (MinOpts, -O), unless
# its code has relocations: those need a link and are only reported. DIR defaults to
# $WORK/m2/methods/MODE for the input and $WORK/m2/exec/MODE for the results.
set -euo pipefail
source "$(dirname "$0")/../../scripts/common.sh"
source "$KIT/m2/paths.sh"
usage() { die "Usage: exec/run.sh --mode armv6|armv7 [--methods DIR] [--out DIR]"; }
mode= methods= out=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) mode="$2"; shift 2;;
    --methods) methods="$2"; shift 2;;
    --out) out="$2"; shift 2;;
    *) usage;;
  esac
done
case "$mode" in
  armv6) cc=("$KIT/scripts/armv6-cc");;
  armv7) cc=(clang --target=arm-linux-gnueabihf -mthumb -march=armv7-a -mfpu=vfpv3 -mfloat-abi=hard
    --sysroot="${ROOTFS_DIR:-$WORK/sysroots/armv7}" -fuse-ld=lld -D_FILE_OFFSET_BITS=64 -D_TIME_BITS=64);;
  *) usage;;
esac
methods="${methods:-$M2/methods/$mode}"
out="${out:-$M2/exec/$mode}"
manifest="$M2_CORPUS/manifest.tsv"
[[ -f "$methods/results.jsonl" ]] || die "No method results in $methods; run methods.sh --mode $mode first"
[[ -f "$manifest" && -f "$M2_ORACLE/Oracle.dll" ]] || die "No corpus in $M2_CORPUS; run corpus/build.sh"
export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/$mode}"
check_rootfs "$ROOTFS_DIR" "$mode"
rm -rf -- "${out:?}"
mkdir -p "$out"

"$REPO/.dotnet/dotnet" exec "$M2_ORACLE/Oracle.dll" run "$manifest" "$M2_CORPUS" "$out/expected.json" "${M2_SEED:-1}"
"${cc[@]}" -O2 -g -fPIE -pie -std=gnu11 -Wall -Wextra -Werror -I"$KIT/m2/exec" \
  "$KIT/m2/exec/harness.c" "$KIT/m2/exec/shim.S" -o "$out/harness"
export ARM_PROFILE="$mode"
# The harness must catch each kind of fault before its silence on the corpus means anything.
"$KIT/m2/exec/vectors.py" selftest --mode "$mode" --jobs "$out/selftest.txt"
"$KIT/scripts/qemu-run.sh" "$out/harness" "$out/selftest.txt" > "$out/selftest.out"
"$KIT/m2/exec/vectors.py" selftest --mode "$mode" --jobs "$out/selftest.txt" --output "$out/selftest.out"

vectors=("$KIT/m2/exec/vectors.py" --mode "$mode" --manifest "$manifest" --expected "$out/expected.json"
  --jobs "$out/jobs.txt")
"${vectors[@]}" jobs --methods "$methods"
rc=0
TEST_TIMEOUT="${EXEC_TIMEOUT:-3600s}" "$KIT/scripts/qemu-run.sh" "$out/harness" "$out/jobs.txt" > "$out/harness.out" ||
  rc=$?
[[ "$rc" -eq 0 ]] || echo "The harness exited with status $rc; see $out/harness.out" >&2
"${vectors[@]}" compare --output "$out/harness.out" --out "$out"
[[ "$rc" -eq 0 ]]
