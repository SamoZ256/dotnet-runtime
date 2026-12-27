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
source "$KIT/m2/paths.sh"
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
step_sysroot_armv6() { "$KIT/scripts/fetch-sysroot.sh" armv6; }
step_sysroot_armv7() { "$KIT/scripts/fetch-sysroot.sh" armv7; }

# Copies the linux-arm ILC, NativeAOT SDK and framework from the artifacts/bin SOURCE to DEST,
# in the same layout, so that DEST can serve as LINUX_ARM_BIN.
stage_linux_arm() {
  local source="$1" dest="$2" path dirs
  dirs=("$source"/microsoft.netcore.app.runtime.linux-arm/Release/runtimes/linux-arm/lib/net*)
  for path in "coreclr/linux.arm.Release/$(host_arch)/ilc" coreclr/linux.arm.Release/aotsdk "${dirs[0]#"$source"/}"; do
    [[ -d "$source/$path" ]] || die "No $path under $source"
    mkdir -p "$dest/$path"
    cp -a "$source/$path/." "$dest/$path/"
  done
  LINUX_ARM_BIN="$dest" linux_arm_ilc > /dev/null && LINUX_ARM_BIN="$dest" linux_arm_aotsdk > /dev/null &&
    LINUX_ARM_BIN="$dest" linux_arm_framework > /dev/null
}

# Builds the linux-arm ILC, NativeAOT SDK and framework (build-runtime.sh armv7, Release),
# and copies them to LINUX_ARM_BIN when that names another directory, which CI keeps between
# runs. Needs the armv7 sysroot.
step_linux_arm() {
  CONFIG=Release "$KIT/scripts/build-runtime.sh" armv7 || return
  [[ "$(realpath -m "$(linux_arm_bin)")" == "$(realpath -m "$BIN")" ]] || stage_linux_arm "$BIN" "$(linux_arm_bin)"
}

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

step_corpus() { "$KIT/m2/corpus/build.sh"; }

# Also compiles the corpus libraries.
step_jit_zero_diff() {
  local libraries=("$M2_CORPUS"/*.dll)
  [[ -f "${libraries[0]}" ]] || die "No corpus in $M2_CORPUS; run the corpus step first"
  "$KIT/scripts/jit-zero-diff.sh" "$(cat "$KIT/upstream-base")" HEAD "${libraries[@]}"
}

# The corpus compiled and run with the ARMv6 JIT, and with the ARMv7 JIT of the same build
# as the control of the checks and of the harness.
step_methods_armv6() {
  "$KIT/m2/methods.sh" --no-build --mode armv6 --jit "$(armv6_jit Checked)" --release-jit "$(armv6_jit Release)"
}
step_exec_armv6() { "$KIT/m2/exec/run.sh" --mode armv6; }
step_methods_armv7() {
  "$KIT/m2/methods.sh" --no-build --mode armv7 --jit "$(arm_jit Checked)" --release-jit "$(arm_jit Release)"
}
step_exec_armv7() { "$KIT/m2/exec/run.sh" --mode armv7; }

step_emitter_tests() {
  "$KIT/m2/emitter/run.sh" --jit "$(armv6_jit Checked)"
}

# The code of every compiled corpus method (id, optimization, bytes), for comparing the runs of
# the two build hosts (m2/report.sh).
step_collect() {
  local mode rows found=0
  mkdir -p "$M2/compare"
  for mode in armv6 armv7; do
    rows="$M2/methods/$mode/rows"
    [[ -d "$rows" ]] || continue
    (cd "$rows" && find . -name checked.hex | LC_ALL=C sort | while read -r hex; do
      hex="${hex#./}"
      printf '%s\t%s\t%s\n' "${hex%%/*}" "$(basename "$(dirname "$hex")")" "$(tr -d '[:space:]' < "$hex")"
    done) > "$M2/compare/code-$mode.tsv"
    echo "$mode: $(wc -l < "$M2/compare/code-$mode.tsv") compiled methods"
    found=1
  done
  [[ "$found" -eq 1 ]] || die "No corpus results under $M2/methods; run the methods steps first"
}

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
    [[ ! -f "$M2_CORPUS/manifest.tsv" ]] ||
      echo "corpus: seed ${M2_SEED:-1}, manifest $(sha256sum < "$M2_CORPUS/manifest.tsv" | cut -d' ' -f1)"
  } | tee "$M2_LOGS/manifest-$(host_rid).txt"
}

run_steps "$M2_LOGS" "$@"
