#!/usr/bin/env bash
# ARMv6 cross JIT (M2) steps, run inside the dev container:
#
#   m2.sh STEP...   run the steps in order; a failing step does not stop the others
#   m2.sh --list    list the steps
#
# Each step logs to $WORK/logs/m2/STEP.log and appends its outcome to
# $WORK/logs/m2/results.jsonl. The exit status is non-zero if any step failed.
set -uo pipefail
source "$(dirname "$0")/../scripts/common.sh"
source "$KIT/scripts/steps.sh"
M2="$WORK/m2"
M2_LOGS="$LOGS/m2"
mkdir -p "$M2" "$M2_LOGS"
BIN="$REPO/artifacts/bin"
OBJ="$REPO/artifacts/obj"

# The host build of the cross JITs (build-runtime.sh armv6-jit) in CONFIG.
jit_dir() { echo "$BIN/coreclr/linux.$(host_arch).$1"; }
armv6_jit() { echo "$(jit_dir "$1")/libclrjit_unix_armv6_$(host_arch).so"; }
arm_jit() { echo "$(jit_dir "$1")/libclrjit_universal_arm_$(host_arch).so"; }

step_build_armv6_jit_release() { CONFIG=Release "$KIT/scripts/build-runtime.sh" armv6-jit; }
step_build_armv6_jit_checked() { CONFIG=Checked "$KIT/scripts/build-runtime.sh" armv6-jit; }

# In every configuration that was built.
step_jit_defines() {
  local config commands checked=0 failed=0
  for config in Release Checked; do
    commands="$OBJ/coreclr/linux.$(host_arch).$config/compile_commands.json"
    [[ -f "$commands" ]] || continue
    echo "== $config"
    "$KIT/scripts/jit-defines.py" --host "$(host_arch)" "$commands" || failed=1
    checked=$(( checked + 1 ))
  done
  [[ "$checked" -gt 0 ]] || die "No host build of the cross JITs under $OBJ/coreclr"
  return "$failed"
}

step_jit_zero_diff() { "$KIT/scripts/jit-zero-diff.sh" "$(cat "$KIT/upstream-base")" HEAD; }

step_manifest() {
  local config lib
  {
    print_manifest
    for config in Release Checked; do
      for lib in "$(armv6_jit "$config")" "$(arm_jit "$config")"; do
        [[ ! -f "$lib" ]] || echo "jit $config: $(sha256sum "$lib")"
      done
    done
    if lib="$(linux_arm_ilc 2> /dev/null)"; then
      echo "linux-arm ilc: $(sha256sum "$lib")"
    fi
    for lib in "$WORK"/jit-zero-diff/jits/*/*.so; do
      [[ ! -f "$lib" ]] || echo "jit-zero-diff jit: $(sha256sum "$lib")"
    done
  } | tee "$M2_LOGS/manifest-$(host_rid).txt"
}

run_steps "$M2_LOGS" "$@"
