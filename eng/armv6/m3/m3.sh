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

# The objects that ILC wrote for the corpus methods that m2.sh methods-armv6 compiled: A32 code
# under $a and $d mapping symbols, only the relocations of ARMv6 code, ARM1176 build attributes.
step_ilc_objects() {
  local objects
  mapfile -t objects < <(find "$M2/methods/armv6/rows" -name checked.o 2>/dev/null | sort)
  [[ ${#objects[@]} -gt 0 ]] || die "No ILC objects under $M2/methods/armv6; run m2.sh methods-armv6"
  echo "${#objects[@]} objects"
  python3 -I "$KIT/scripts/armv6-isa-check.py" --quiet --relocations armv6 --require-vfp-args "${objects[@]}"
}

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
