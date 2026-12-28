#!/usr/bin/env bash
# ARMv6 toolchain, sysroot and native runtime (M1) steps, run inside the dev container:
#
#   m1.sh STEP...   run the steps in order; a failing step does not stop the others
#   m1.sh --list    list the steps
#
# Each step logs to $WORK/logs/m1/STEP.log and appends its outcome to
# $WORK/logs/m1/results.jsonl. The exit status is non-zero if any step failed.
set -uo pipefail
source "$(dirname "$0")/../scripts/common.sh"
source "$KIT/scripts/steps.sh"
source "$KIT/scripts/sysroot-steps.sh"
M1="$WORK/m1"
M1_LOGS="$LOGS/m1"
mkdir -p "$M1" "$M1_LOGS"
ALLOWLIST="$KIT/isa-allowlist.json"
BIN="$REPO/artifacts/bin"
OBJ="$REPO/artifacts/obj"
ZERO_DIFF="$WORK/zero-diff"

isa_check() { "$KIT/scripts/armv6-isa-check.py" --allowlist "$ALLOWLIST" "$@"; }

# The outputs of build-runtime.sh armv6 that make up the NativeAOT runtime pack.
armv6_aotsdk() { echo "$BIN/coreclr/linux.armv6.${1:-Release}/aotsdk"; }
armv6_native() {
  local dirs=("$BIN"/native/*-linux-Release-armv6)
  [[ -d "${dirs[0]}" ]] || die "No armv6 build of the native libraries under $BIN/native"
  echo "${dirs[0]}"
}

step_doctor() { "$KIT/scripts/doctor.sh"; }
step_mock_check() { "$KIT/validation/mock-check.sh"; }
step_qemu_smoke() { "$KIT/scripts/qemu-smoke.sh"; }
step_isa_selftest() { "$KIT/scripts/isa-selftest.sh"; }

step_toolchain_link() { "$KIT/scripts/toolchain-check.sh" link; }
step_toolchain_tls() { "$KIT/scripts/toolchain-check.sh" tls; }
step_toolchain_eh() { "$KIT/scripts/toolchain-check.sh" eh; }
step_toolchain_atomics() { "$KIT/scripts/toolchain-check.sh" atomics; }
step_toolchain_barriers() { "$KIT/scripts/toolchain-check.sh" barriers; }
step_toolchain_abi() { "$KIT/scripts/toolchain-check.sh" abi; }
step_toolchain_time64() { "$KIT/scripts/toolchain-check.sh" time64; }
step_toolchain_isolation() { "$KIT/scripts/toolchain-check.sh" isolation; }
step_toolchain_sysroot_isa() { "$KIT/scripts/toolchain-check.sh" sysroot-isa; }
step_toolchain_negative() { "$KIT/scripts/toolchain-check.sh" negative; }

step_build_armv6_release() { CONFIG=Release "$KIT/scripts/build-runtime.sh" armv6; }
step_build_armv6_checked() { CONFIG=Checked "$KIT/scripts/build-runtime.sh" armv6; }

# Every native file of the armv6 runtime pack, in each configuration that was built.
step_isa_gate() {
  local files=() config dir native
  for config in Release Checked; do
    dir="$(armv6_aotsdk "$config")"
    [[ -d "$dir" ]] || continue
    files+=("$dir"/*.a "$dir"/*.o)
  done
  native="$(armv6_native)"
  files+=("$native"/*.a "$native"/*.so)
  [[ "${#files[@]}" -gt 2 ]] || die "No armv6 runtime outputs to check"
  isa_check --json "$M1/isa-gate.json" "${files[@]}"
}

# Links every archive of the runtime pack into one executable per GC flavour, so that
# code the linker adds (PLT entries, veneers, thunks) is checked too. lld picks movw/movt
# thunks as soon as one input is tagged ARMv7, even if the output is tagged ARMv6. The
# executables must need no glibc newer than the apps may (elfcheck.py glibc).
step_link_closure() {
  local aotsdk native out="$M1/link-closure" gc variant failed=0
  aotsdk="$(armv6_aotsdk Release)"
  native="$(armv6_native)"
  mkdir -p "$out"
  for gc in WorkstationGC:enabled ServerGC:disabled; do
    variant="${gc#*:}"
    gc="${gc%:*}"
    "$KIT/scripts/armv6-cc" -fPIE -pie -o "$out/closure-$gc" "$aotsdk/libbootstrapper.o" \
      -Wl,--whole-archive "$aotsdk/libRuntime.$gc.a" "$aotsdk/libeventpipe-$variant.a" \
      "$aotsdk/libstandalonegc-$variant.a" "$aotsdk/libaotminipal.a" "$aotsdk/libstdc++compat.a" \
      "$native"/*.a -Wl,--no-whole-archive -Wl,--allow-multiple-definition \
      -Wl,--unresolved-symbols=ignore-all -ldl -lm -lpthread
  done
  isa_check --json "$M1/link-closure.json" "$out"/closure-* || failed=1
  python3 -I "$KIT/m3/elfcheck.py" glibc "$out"/closure-* || failed=1
  return "$failed"
}

step_build_hygiene() {
  local native_obj=("$OBJ"/native/*-linux-Release-armv6)
  "$KIT/scripts/build-hygiene.py" --sysroot "$WORK/sysroots/armv6" --root "$REPO" \
    --require=-mcpu=arm1176jzf-s --require=-marm --require=-mfpu=vfp --require=-mfloat-abi=hard \
    --forbid='^-mthumb$' --forbid='^-march=armv7' --forbid='^-mfpu=(vfpv3|vfpv4|neon)' \
    "$OBJ/coreclr/linux.armv6.Release" "${native_obj[0]}"
  # The framework libraries must load OpenSSL at run time: libcrypto picks its NEON and ARMv7
  # code at run time and is not checked by the ISA gate.
  grep -Eq '^FEATURE_DISTRO_AGNOSTIC_SSL:[A-Z]+=1$' "${native_obj[0]}/CMakeCache.txt" ||
    die "The armv6 build of the native libraries links OpenSSL directly"
}

step_helpers_armv6() {
  "$KIT/scripts/helpers-harness.sh" armv6 "$(armv6_aotsdk Release)/libRuntime.WorkstationGC.a" \
    "$OBJ/coreclr/linux.armv6.Release/nativeaot/Runtime/AsmOffsets.inc"
}
step_libs_armv6() { "$KIT/scripts/libs-native-harness.sh" armv6 "$(armv6_native)" "$(armv6_aotsdk Release)"; }

# Every configuration of the armv6 runtime that was built.
step_startup_armv6() {
  local config dir ran=0 failed=0
  for config in Release Checked; do
    dir="$(armv6_aotsdk "$config")"
    [[ -d "$dir" ]] || continue
    ran=1
    "$KIT/scripts/startup-harness.sh" "$dir" || failed=1
  done
  [[ "$ran" -eq 1 ]] || die "No armv6 runtime build to start"
  return "$failed"
}

# The ARMv7 controls use the linux-arm build of the zero-diff step.
step_helpers_armv7() {
  "$KIT/scripts/helpers-harness.sh" armv7 "$ZERO_DIFF/head/aotsdk/libRuntime.WorkstationGC.a" \
    "$ZERO_DIFF/head-meta/AsmOffsets.inc"
}
step_libs_armv7() { "$KIT/scripts/libs-native-harness.sh" armv7 "$ZERO_DIFF/head/native" "$ZERO_DIFF/head/aotsdk"; }

step_thumb_coupled_inventory() {
  local path count pattern why actual failed=0
  while IFS=$'\t' read -r path count pattern why; do
    [[ -n "$path" && "$path" != \#* ]] || continue
    actual="$(grep -cE -- "$pattern" "$REPO/$path" || true)"
    if [[ "$actual" == "$count" ]]; then
      echo "ok $path: $count x '$pattern' ($why)"
    else
      echo "CHANGED $path: expected $count x '$pattern', found $actual"
      failed=1
    fi
  done < "$KIT/m1/thumb-coupled.tsv"
  [[ "$failed" -eq 0 ]] || die "The Thumb-coupled code changed; update m1/thumb-coupled.tsv"
}

step_zero_diff() {
  local args=()
  [[ -z "${ZERO_DIFF_BASE_MANIFEST:-}" ]] || args+=(--base-manifest "$ZERO_DIFF_BASE_MANIFEST")
  "$KIT/scripts/zero-diff.sh" "${args[@]}" "$(cat "$KIT/upstream-base")" HEAD
}

# The gate must find the Thumb-2 code of the linux-arm build, its ARMv7 build attributes and
# its Thumb and movw/movt relocations, or it checks nothing. Little of that build is A32, so
# the decoder is covered by isa-selftest instead.
step_isa_control() {
  local rc=0
  isa_check --quiet --json "$M1/isa-control.json" "$ZERO_DIFF"/head/aotsdk/*.a "$ZERO_DIFF"/head/native/*.a || rc=$?
  [[ "$rc" -eq 1 ]] || die "Expected violations in the linux-arm build, got exit status $rc"
  python3 -I - "$M1/isa-control.json" <<'PY'
import json, sys
totals = json.load(open(sys.argv[1]))["totals"]
print("violations by kind:", totals)
missing = [k for k in ("thumb", "attribute", "relocation") if not totals.get(k)]
sys.exit(f"the gate found no {', '.join(missing)} violations in the linux-arm build" if missing else 0)
PY
}

# Inputs of compare-builds.py for one build, so that builds from different jobs can be compared.
collect_build() {
  local out="$M1/compare/$1"
  rm -rf "$out"
  mkdir -p "$out"
  echo "$2" > "$out/checkout.txt"
  ls "$3" > "$out/aotsdk.txt"
  ls "$4" > "$out/native.txt"
  cp "$5" "$out/compile_commands.coreclr.json"
  cp "$6" "$out/compile_commands.native.json"
}
step_collect_armv6() {
  local native_obj=("$OBJ"/native/*-linux-Release-armv6)
  collect_build armv6 "$REPO" "$(armv6_aotsdk Release)" "$(armv6_native)" \
    "$OBJ/coreclr/linux.armv6.Release/compile_commands.json" "${native_obj[0]}/compile_commands.json"
  # Lets the outputs of the two build hosts be compared.
  rm -rf "$M1/outputs"
  mkdir -p "$M1/outputs"
  cp -a "$(armv6_aotsdk Release)" "$M1/outputs/aotsdk"
  cp -a "$(armv6_native)" "$M1/outputs/native"
  "$KIT/scripts/zero-diff.py" manifest "$M1/outputs" > "$M1/compare/armv6/outputs.json"
}
step_collect_arm() {
  collect_build arm "$ZERO_DIFF/src" "$ZERO_DIFF/head/aotsdk" "$ZERO_DIFF/head/native" \
    "$ZERO_DIFF/head-meta/compile_commands.json" "$ZERO_DIFF/head-meta/compile_commands.native.json"
}

# Compares the armv6 build with the linux-arm build from the collected inputs of both:
# the same runtime pack files, and the same compile definitions apart from the expected ones.
step_compare_builds() {
  local arm="${COMPARE_ARM:-$M1/compare/arm}" armv6="${COMPARE_ARMV6:-$M1/compare/armv6}" list failed=0
  for list in aotsdk native; do
    "$KIT/scripts/compare-builds.py" files "$arm/$list.txt" "$armv6/$list.txt" || failed=1
  done
  "$KIT/scripts/compare-builds.py" defines --only /nativeaot/ \
    "$arm/compile_commands.coreclr.json" "$(cat "$arm/checkout.txt")" \
    "$armv6/compile_commands.coreclr.json" "$(cat "$armv6/checkout.txt")" "$KIT/m1/defines-nativeaot.expected" || failed=1
  "$KIT/scripts/compare-builds.py" defines \
    "$arm/compile_commands.native.json" "$(cat "$arm/checkout.txt")" \
    "$armv6/compile_commands.native.json" "$(cat "$armv6/checkout.txt")" "$KIT/m1/defines-native.expected" || failed=1
  return "$failed"
}

step_manifest() { print_manifest | tee "$M1_LOGS/manifest-$(host_rid).txt"; }

run_steps "$M1_LOGS" "$@"
