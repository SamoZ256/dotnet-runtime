#!/usr/bin/env bash
# Links the NativeAOT runtime of an armv6 aotsdk directory with the stand-in managed module in
# m1/startup, as an app is linked, and runs each variant on arm1176:
#
#   startup-harness.sh AOTSDK_DIR
#
#   a32             the runtime starts, registers the module and returns __managed__Main's 42
#   thumb-classlib  a classlib function with the Thumb bit stops the runtime at registration
#   fault-a32       a NULL read in A32 managed code becomes a call of RhThrowHwEx (exit 77)
#   fault-thumb     so does one in Thumb state: the redirect must clear CPSR.T
#
# Output goes to $WORK/startup/CONFIG, after the configuration directory of AOTSDK_DIR.
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -eq 1 ]] || die "Usage: startup-harness.sh AOTSDK_DIR"
[[ -d "$1" ]] || die "aotsdk directory not found: $1"
aotsdk="$(realpath "$1")"
libs=(libRuntime.WorkstationGC.a libeventpipe-disabled.a libstandalonegc-disabled.a libaotminipal.a
  libstdc++compat.a)
for lib in libbootstrapper.o "${libs[@]}"; do
  [[ -f "$aotsdk/$lib" ]] || die "$lib not found in $aotsdk"
done
export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/armv6}"
check_rootfs "$ROOTFS_DIR" armv6
out="$WORK/startup/$(basename "$(dirname "$aotsdk")")"
rm -rf "$out"
mkdir -p "$out"
(cd "$aotsdk" && sha256sum libbootstrapper.o "${libs[@]}") > "$out/inputs.sha256"

export ARM_PROFILE=armv6
passed=0
failed=0
# Builds and runs one variant, which must exit with STATUS and print TEXT if given.
run_variant() {
  local variant="$1" define="$2" status="$3" text="${4:-}" defines=() rc=0
  [[ -z "$define" ]] || defines=(-D"$define")
  "$KIT/scripts/armv6-cc" "${defines[@]}" -c -o "$out/$variant.o" "$KIT/m1/startup/managed.S"
  "$KIT/scripts/armv6-cc" -fPIE -pie -o "$out/$variant" "$aotsdk/libbootstrapper.o" "$out/$variant.o" \
    "${libs[@]/#/$aotsdk/}" -ldl -lm -lrt -pthread -Wl,-z,relro,-z,now
  # The group also sends bash's report of a variant killed by a signal to the log.
  { TEST_TIMEOUT="${STARTUP_TIMEOUT:-120s}" "$KIT/scripts/qemu-run.sh" "$out/$variant"; } > "$out/$variant.log" 2>&1 || rc=$?
  if [[ "$rc" -ne "$status" ]]; then
    echo "FAIL $variant: exit status $rc, expected $status"
  elif [[ -n "$text" ]] && ! grep -qF -- "$text" "$out/$variant.log"; then
    echo "FAIL $variant: the output does not contain '$text'"
  else
    echo "PASS $variant (exit status $rc)"
    passed=$((passed + 1))
    return
  fi
  failed=$((failed + 1))
  head -n 20 "$out/$variant.log"
}
run_variant a32 "" 42
# RhFailFast aborts, and the status is 128 + SIGABRT.
run_variant thumb-classlib THUMB_CLASSLIB 134 "Fatal error. The managed code was compiled for Thumb-2"
run_variant fault-a32 FAULT_A32 77
run_variant fault-thumb FAULT_THUMB 77
echo "$(basename "$out"): $passed of $((passed + failed)) variants passed; logs in $out"
[[ "$failed" -eq 0 ]]
