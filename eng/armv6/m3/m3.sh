#!/usr/bin/env bash
# ARMv6 ELF, relocations, calls and managed startup (M3) steps, run inside the dev container:
#
#   m3.sh STEP...   run the steps in order; a failing step does not stop the others
#   m3.sh --list    list the steps
#
# Each step logs to $WORK/logs/m3/STEP.log and appends its outcome to
# $WORK/logs/m3/results.jsonl. The exit status is non-zero if any step failed.
set -uo pipefail
source "$(dirname "$0")/../scripts/common.sh"
source "$KIT/scripts/steps.sh"
source "$KIT/scripts/sysroot-steps.sh"
source "$KIT/m3/paths.sh"
source "$KIT/m2/paths.sh"
M3_LOGS="$LOGS/m3"
mkdir -p "$M3" "$M3_LOGS"

# The cross JITs and the armv6 runtime packs, as m2.sh and m1.sh build them, into the repository's
# artifacts/bin, where JIT_BIN and ARMV6_BIN point by default. The runtime packs need the armv6 sysroot.
step_build_armv6_jit_release() { CONFIG=Release "$KIT/scripts/build-runtime.sh" armv6-jit; }
step_build_armv6_jit_checked() { CONFIG=Checked "$KIT/scripts/build-runtime.sh" armv6-jit; }
step_build_armv6_release() { CONFIG=Release "$KIT/scripts/build-runtime.sh" armv6; }
step_build_armv6_checked() { CONFIG=Checked "$KIT/scripts/build-runtime.sh" armv6; }

# The tools that linker-conformance qualifies, at the versions it qualified: the linkers
# that armv6-cc runs, the assembler of the fixtures and QEMU.
step_toolchain_versions() {
  local entry tool expected line found failed=0
  for entry in "$(armv6_linker lld)=18.1.3" "$(armv6_linker bfd)=2.42" "$(command -v arm-linux-gnueabihf-as)=2.42" \
    "$(command -v qemu-arm)=8.2.2"; do
    tool="${entry%=*}"
    expected="${entry##*=}"
    [[ -x "$tool" ]] || { echo "ERROR: no tool for version $expected"; failed=1; continue; }
    line="$("$tool" --version | head -1)"
    found="$(grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)*' <<<"$line" | head -1)"
    echo "$tool: $line"
    if [[ "$found" != "$expected" ]]; then
      echo "ERROR: $tool is version $found, linker-conformance was proved with $expected"
      failed=1
    fi
  done
  return "$failed"
}

step_linker_conformance() { "$KIT/m3/linker/run.sh"; }

step_stub_encodings() { "$KIT/m3/stubs/run.sh"; }

# The corpus compiled as m2.sh methods-armv6 compiles it, for the objects that ilc-objects checks.
step_methods_armv6() {
  "$KIT/m2/methods.sh" --no-build --mode armv6 --jit "$(cross_jit armv6 Checked)" --release-jit "$(cross_jit armv6 Release)"
}

# The objects that ILC wrote for the corpus methods that methods-armv6 compiled: A32 code
# under $a and $d mapping symbols, only the relocations of ARMv6 code, ARM1176 build attributes.
step_ilc_objects() {
  local objects
  mapfile -t objects < <(find "$M2/methods/armv6/rows" -name checked.o 2>/dev/null | sort)
  [[ ${#objects[@]} -gt 0 ]] || die "No ILC objects under $M2/methods/armv6; run methods-armv6"
  echo "${#objects[@]} objects"
  python3 -I "$KIT/scripts/armv6-isa-check.py" --quiet --relocations armv6 --require-vfp-args "${objects[@]}"
}

M3_APP_NAMES=(ret42 features hello sysinfo threads nanbits)

# Runs app.sh for each app with each JIT configuration, at MinOpts and with -O, for TARGET with each
# RUNTIME configuration.
build_apps() {
  local target="$1" app config level runtime optimize failed=0
  shift
  for app in "${M3_APP_NAMES[@]}"; do
    for runtime in "$@"; do
      for config in Release Checked; do
        for level in minopts fullopts; do
          optimize=()
          [[ "$level" == minopts ]] || optimize=(-O)
          echo "== $app $target $config $level, $runtime runtime"
          "$KIT/m3/app.sh" --target "$target" --jit "$config" --runtime "$runtime" "${optimize[@]}" "$app" |
            grep -v '^thunk ' || failed=1
        done
      done
    done
  done
  return "$failed"
}

# The apps for linux-arm, the control of every stage after ILC, and for ARMv6, also with the Checked
# runtime.
step_apps_armv7() { build_apps armv7 Release; }
step_apps_armv6() {
  local failed=0
  build_apps armv6 Release Checked || failed=1
  python3 -I "$KIT/m3/nantest.py" "$M3_APPS"/nanbits/armv6-*/gate/nanbits || failed=1
  return "$failed"
}

# How the runtime stops threads for a GC, with the builds of apps-armv6 and corpus-runner-armv6.
step_suspension() { "$KIT/m3/unwind/run.sh" threads; }

# The armv6 runtime packs linked, checked and run with the stand-in for ILC output of m1/startup,
# which returns 42 as ret42 does.
step_app_stand_in() {
  local config failed=0
  mkdir -p "$M3_APPS/stand-in"
  "$KIT/scripts/armv6-cc" -c -o "$M3_APPS/stand-in/managed.o" "$KIT/m1/startup/managed.S"
  for config in Release Checked; do
    "$KIT/m3/app.sh" --target armv6 --runtime "$config" --object "$M3_APPS/stand-in/managed.o" ret42 || failed=1
  done
  return "$failed"
}

# Needs the linux-arm build of ret42 of apps-armv7.
step_app_negatives() { "$KIT/m3/negatives/run.sh" ret42; }

step_census_armv7() { "$KIT/m3/census.sh" --target armv7 --single-all --expect-none "${M3_APP_NAMES[@]}"; }
step_census_armv6() { "$KIT/m3/census.sh" --target armv6 --expect-none "${M3_APP_NAMES[@]}"; }

step_corpus() { "$KIT/m2/corpus/build.sh"; }
step_corpus_runner_armv7() { "$KIT/m3/corpus-runner/run.sh" --target armv7; }
# Also with the Checked JIT: the Release JIT compiles a method at MinOpts when its optimized compile
# fails, which only the Checked JIT reports.
step_corpus_runner_armv6() {
  local config rows failed=0
  for config in Release Checked; do
    for rows in manifest all; do
      echo "== $config JIT, $rows rows"
      "$KIT/m3/corpus-runner/run.sh" --target armv6 --jit "$config" --rows "$rows" || failed=1
    done
  done
  return "$failed"
}

# aot-zero-diff.sh, as m2.sh runs it, with the IL of the linux-arm builds of the apps and of the
# corpus runner's drivers (apps-armv7, corpus-runner-armv7) as further inputs.
step_aot_zero_diff() {
  local corpus=("$M2_CORPUS"/*.dll) inputs=() app builds
  [[ -f "${corpus[0]}" ]] || die "No corpus in $M2_CORPUS; run the corpus step first"
  for app in "${M3_APP_NAMES[@]}" corpus-minopts corpus-fullopts; do
    builds=("$M3_APPS/$app"/armv7-release-*/"$app.dll")
    [[ -f "${builds[0]}" ]] || die "No linux-arm build of $app in $M3_APPS; run apps-armv7 and corpus-runner-armv7"
    inputs+=("${builds[0]}")
  done
  "$KIT/scripts/aot-zero-diff.sh" --control "${inputs[@]}"
}

# The objects and the gate and shipping executables of every ARMv6 app build, and their manifest
# (zero-diff.py), in $M3/compare, for comparing the runs of the two build hosts (m3/report.sh).
step_collect() {
  local compare="$M3/compare" dir app variant file count=0
  rm -rf -- "$compare"
  for dir in "$M3_APPS"/*/armv6-*/; do
    dir="${dir%/}"
    app="$(basename "$(dirname "$dir")")"
    variant="$(basename "$dir")"
    for file in "$app.o" "gate/$app" "$app"; do
      [[ -f "$dir/$file" ]] || continue
      mkdir -p "$(dirname "$compare/outputs/$app/$variant/$file")"
      ln "$dir/$file" "$compare/outputs/$app/$variant/$file"
      count=$(( count + 1 ))
    done
  done
  [[ "$count" -gt 0 ]] || die "No ARMv6 app builds in $M3_APPS; run apps-armv6, app-stand-in or corpus-runner-armv6"
  python3 -I "$KIT/scripts/zero-diff.py" manifest "$compare/outputs" > "$compare/outputs.json"
  echo "$count files of $(find "$compare/outputs" -mindepth 2 -maxdepth 2 -type d | wc -l) ARMv6 app builds"
}

# The apps packed for a run on a board, and a run of that bundle under arm1176 as a board would run it.
step_device_bundle() { "$KIT/device/bundle.sh"; }
step_device_rehearsal() { "$KIT/device/rehearse.sh"; }

step_manifest() {
  local linker
  {
    print_manifest
    for linker in lld bfd; do
      echo "linker $linker: $(armv6_linker "$linker")"
    done
    [[ ! -f "$M3_LINKER/facts.txt" ]] || echo "linker-conformance facts: $(sha256sum < "$M3_LINKER/facts.txt" | cut -d' ' -f1)"
  } | tee "$M3_LOGS/manifest-$(host_rid).txt"
}

run_steps "$M3_LOGS" "$@"
