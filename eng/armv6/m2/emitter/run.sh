#!/usr/bin/env bash
# Runs the A32 emitter unit tests of the ARMv6 cross JIT (src/coreclr/jit/codegenarmv6test.cpp) and checks
# their code (check.py):
#
#   run.sh [--jit CHECKED_JIT] [--out DIR] [--jobs N] [SECTION...]
#
# The JIT generates each section into a trivial method that ILC compiles in single-method mode, one
# process per section, since every negative section fails the compilation. Without SECTION, all sections
# run (check.py --list). The JIT defaults to the Checked build of build-runtime.sh armv6-jit; the tests
# only exist in Checked JITs. Results go to DIR (default $WORK/m2/emitter):
# DIR/SECTION/{ilc.log,status,jit.txt,code.hex}, DIR/results.jsonl and DIR/summary.json.
set -euo pipefail
source "$(dirname "$0")/../../scripts/common.sh"
source "$KIT/m2/paths.sh"
usage() { die "Usage: run.sh [--jit CHECKED_JIT] [--out DIR] [--jobs N] [SECTION...]"; }
HERE="$KIT/m2/emitter"
jit="$REPO/artifacts/bin/coreclr/linux.$(host_arch).Checked/libclrjit_unix_armv6_$(host_arch).so"
out="$M2/emitter"
jobs="$(nproc)"
sections=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --jit) jit="$2"; shift 2;;
    --out) out="$2"; shift 2;;
    --jobs) jobs="$2"; shift 2;;
    -*) usage;;
    *) sections+=("$1"); shift;;
  esac
done
[[ -f "$jit" ]] || die "JIT not found: $jit"
jit="$(realpath "$jit")"
[[ ${#sections[@]} -gt 0 ]] || mapfile -t sections < <("$HERE/check.py" --list)
ilc="$(linux_arm_ilc)"
aotsdk="$(linux_arm_aotsdk)"
framework="$(linux_arm_framework)"

rm -rf -- "${out:?}"
mkdir -p "$out"
csc -target:library -optimize+ -nostdlib -r:"$aotsdk/System.Private.CoreLib.dll" \
  -r:"$framework/System.Runtime.dll" -out:"$out/EmitterHost.dll" "$HERE/EmitterHost.cs"

# A JIT that crashes would end one ILC process per method; keep their core dumps out of the way.
ulimit -c 0
compile() {
  local section="$1" dir="$out/$1" status=0
  mkdir -p "$dir"
  "$ilc" "$out/EmitterHost.dll" -o "$dir/host.o" --targetos:linux --targetarch:armv6 --jitpath:"$jit" \
    -r:"$aotsdk/*.dll" -r:"$framework/*.dll" \
    --singlemethodtypename "M2.EmitterHost, EmitterHost" --singlemethodname Host \
    --codegenopt JitEmitUnitTests=Host --codegenopt JitEmitUnitTestsSections="$section" \
    --codegenopt JitRawHexCode=Host --codegenopt JitRawHexCodeFile="$dir/code.hex" \
    --codegenopt JitStdOutFile="$dir/jit.txt" > "$dir/ilc.log" 2>&1 || status=$?
  echo "$status" > "$dir/status"
}

for section in "${sections[@]}"; do
  while [[ "$(jobs -rp | wc -l)" -ge "$jobs" ]]; do
    wait -n
  done
  compile "$section" > /dev/null 2>&1 &
done
wait

"$HERE/check.py" --out "$out" --gate "$KIT/scripts/armv6-isa-check.py" --repo "$REPO" "${sections[@]}"
