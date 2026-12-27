#!/usr/bin/env bash
# Source only, after scripts/common.sh. Locations shared by the M3 scripts.
M3="$WORK/m3"
M3_LINKER="$M3/linker"
M3_STUBS="$M3/stubs"
M3_APPS="$M3/apps"
M3_CENSUS="$M3/census"
M3_CORPUS_RUNNER="$M3/corpus-runner"

# The linker that armv6-cc runs with -fuse-ld=lld or -fuse-ld=bfd.
armv6_linker() {
  "$KIT/scripts/armv6-cc" -### -fuse-ld="$1" -pie -o /dev/null -x assembler /dev/null 2>&1 |
    sed -nE '$s/^ "([^"]+)".*/\1/p'
}

# The cross JIT for TARGET (armv6: clrjit_unix_armv6_<host>, armv7: clrjit_universal_arm_<host>) in
# CONFIG from the host build of the cross JITs (build-runtime.sh armv6-jit) in the artifacts/bin that
# JIT_BIN names, by default the repository's.
cross_jit() {
  local target="$1" config="$2" name jit
  case "$target" in
    armv6) name="unix_armv6";;
    armv7) name="universal_arm";;
    *) die "Unknown target: $target";;
  esac
  jit="${JIT_BIN:-$REPO/artifacts/bin}/coreclr/linux.$(host_arch).$config/libclrjit_${name}_$(host_arch).so"
  [[ -f "$jit" ]] || die "No $config JIT for $target at $jit; run build-runtime.sh armv6-jit or set JIT_BIN"
  echo "$jit"
}

# The armv6 runtime pack (build-runtime.sh armv6) in the artifacts/bin that ARMV6_BIN names, by
# default the repository's: the NativeAOT runtime in CONFIG and the framework's native libraries.
armv6_aotsdk() {
  local dir="${ARMV6_BIN:-$REPO/artifacts/bin}/coreclr/linux.armv6.$1/aotsdk"
  [[ -f "$dir/libRuntime.WorkstationGC.a" ]] || die "No armv6 $1 runtime in $dir; run build-runtime.sh armv6 or set ARMV6_BIN"
  echo "$dir"
}
armv6_native() {
  local dirs=("${ARMV6_BIN:-$REPO/artifacts/bin}"/native/*-linux-Release-armv6)
  [[ -f "${dirs[0]}/libSystem.Native.a" ]] || die "No armv6 native libraries under ${ARMV6_BIN:-$REPO/artifacts/bin}/native"
  echo "${dirs[0]}"
}

# The assemblies that the references file of the app directory APP names, one per line, each
# optionally preceded by an extern alias and '='.
app_references() {
  local line
  [[ -f "$1/references" ]] || return 0
  while read -r line; do
    [[ -n "$line" && "$line" != \#* ]] || continue
    [[ -f "${line#*=}" ]] || die "No assembly ${line#*=}, which $1/references names"
    echo "$line"
  done < "$1/references"
}

# Compiles the C# sources of the app directory APP into the executable OUTPUT against the CoreLib of
# the NativeAOT SDK, the framework of the linux-arm build and the assemblies of APP/references.
app_csc() {
  local app="$1" output="$2" references=(-r:"$(linux_arm_aotsdk)/System.Private.CoreLib.dll") assembly lines
  for assembly in "$(linux_arm_framework)"/*.dll; do
    references+=(-r:"$assembly")
  done
  lines="$(app_references "$app")" || return
  while read -r assembly; do
    [[ -z "$assembly" ]] || references+=(-r:"$assembly")
  done <<< "$lines"
  csc -target:exe -optimize+ -unsafe -nostdlib "${references[@]}" -out:"$output" "$app"/*.cs
}

# The ILC options of an app for --targetarch:TARGETARCH, one per line: linux_arm_ilc_options, with
# InvariantGlobalization as the SDK passes it, since the apps do without ICU, which those options give
# no direct P/Invoke for, and with output through libc.
app_ilc_options() {
  local options
  options="$(linux_arm_ilc_options)"
  grep -qx -- --targetarch:arm <<< "$options" || die "linux_arm_ilc_options does not name --targetarch:arm"
  sed "s/^--targetarch:arm\$/--targetarch:$1/" <<< "$options"
  printf '%s\n' --feature:System.Globalization.Invariant=true --runtimeknob:System.Globalization.Invariant=true \
    --directpinvoke:libc
}
