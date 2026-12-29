#!/usr/bin/env bash
# Checks how the runtime stops threads in managed ARMv6 code for a GC:
#
#   run.sh [APP...]      default: threads
#
#   tables    the recognizer of prologs and epilogs (A32PrologEpilog.h) finds every instruction of the
#             ARMv6 builds of the APPs, and of the corpus runner if it is built, at which the unwind
#             table of its method does not hold (check.py); each build of the APPs has a method whose
#             prolog probes the stack
#   control   check.py fails for recognizers that miss one kind of instruction
#   signals   each build of the APPs passes with one guest instruction per translated block, on one CPU:
#             qemu-arm delivers signals between blocks, so that they arrive after any instruction, as on
#             a board, and not mostly at calls and returns
#
# The builds are those of app.sh (the apps-armv6 step), and the apps must have expected-stdout.
set -euo pipefail
source "$(dirname "$0")/../../scripts/common.sh"
source "$KIT/m3/paths.sh"
[[ $# -gt 0 ]] || set -- threads
out="$M3/unwind"
header="$REPO/src/coreclr/nativeaot/Runtime/unix/A32PrologEpilog.h"
rm -rf -- "$out"
mkdir -p "$out"
failed=0

# DIR HEADER: builds classify.cpp with HEADER to DIR/classify.
build_classify() {
  mkdir -p "$1"
  [[ "$2" -ef "$1/A32PrologEpilog.h" ]] || cp "$2" "$1/A32PrologEpilog.h"
  g++ -O2 -Wall -Wextra -Werror -I"$1" "$KIT/m3/unwind/classify.cpp" -o "$1/classify"
}

builds=() gates=()
for app in "$@"; do
  for dir in "$M3_APPS/$app"/armv6-*/; do
    [[ -f "$dir/$app" && -f "$dir/gate/$app" ]] || continue
    builds+=("${dir%/}/$app")
    gates+=("${dir%/}/gate/$app")
  done
done
[[ ${#builds[@]} -gt 0 ]] || die "No ARMv6 builds of $*; run apps-armv6"
for gate in "$M3_APPS"/corpus-*/armv6-*/gate/corpus-{minopts,fullopts}; do
  [[ ! -f "$gate" ]] || gates+=("$gate")
done

build_classify "$out" "$header"
printf '%s\n' "${gates[@]}" | xargs -P "$(nproc)" -n 1 python3 -I "$KIT/m3/unwind/check.py" "$out/classify" > "$out/tables.log" ||
  failed=1
sort "$out/tables.log"
for gate in "${gates[@]:0:${#builds[@]}}"; do
  grep -F " $gate: " "$out/tables.log" | grep -qE ' [1-9][0-9]* of them in the app' ||
    { echo "FAIL tables: no method of the app in $gate probes the stack in its prolog"; failed=1; }
done

# NAME PATTERN [REPLACEMENT]: check.py must fail without the line of the recognizer that PATTERN names, or
# with REPLACEMENT in its place.
control() {
  local name="$1" pattern="$2" dir="$out/control-$1"
  mkdir -p "$dir"
  [[ "$(grep -cF -- "$pattern" "$header")" -eq 1 ]] || die "No line of its own for '$pattern' in $header"
  awk -v pattern="$pattern" -v replacement="${3:-}" \
    'index($0, pattern) { if (replacement != "") print replacement; next } { print }' "$header" > "$dir/A32PrologEpilog.h"
  build_classify "$dir" "$dir/A32PrologEpilog.h"
  if python3 -I "$KIT/m3/unwind/check.py" "$dir/classify" "${gates[0]}" > "$dir/check.log"; then
    echo "FAIL control $name: check.py passes without '$pattern'"
    failed=1
  elif grep -q 'not recognized$' "$dir/check.log"; then
    echo "PASS control $name: $(grep -oE '[0-9]+ missed' "$dir/check.log")"
  else
    echo "FAIL control $name: check.py did not run; see $dir/check.log"
    failed=1
  fi
}
control sub-sp '// sub sp, sp, #<const>'
control localloc-sp '// mov r9, sp '
control pop '// pop {<registers>} '
control stack-probe 'pCurrent = pProbe + 2;' 'pCurrent = pProbe + 2; if (pInstr >= pProbe) { return false; }'

qemu_profile armv6
run_build() {
  local exe="$1" name dir log rc=0
  dir="$(dirname "$exe")"
  name="$(basename "$exe") $(basename "$dir")"
  log="$out/${name// /-}"
  ulimit -c 0
  timeout -k 5 600 taskset -c "$2" qemu-arm -one-insn-per-tb "$exe" > "$log.stdout" 2> "$log.stderr" || rc=$?
  if [[ "$rc" -ne "$(cat "$KIT/m3/apps/$(basename "$exe")/expected-exit")" ]]; then
    echo "FAIL signals $name: exit status $rc; see $log.stdout and $log.stderr"
    head -n 20 "$log.stderr"
  elif ! cmp -s "$KIT/m3/apps/$(basename "$exe")/expected-stdout" "$log.stdout"; then
    echo "FAIL signals $name: the output differs from expected-stdout; see $log.stdout"
  else
    echo "PASS signals $name"
  fi
}
export -f run_build
export out KIT
mapfile -t cpus < <(python3 -c 'import os; print(*sorted(os.sched_getaffinity(0)), sep="\n")')
for i in "${!builds[@]}"; do
  echo "${builds[$i]} ${cpus[$(( i % ${#cpus[@]} ))]}"
done | xargs -P "$(( (${#cpus[@]} + 1) / 2 ))" -n 2 bash -c 'run_build "$1" "$2"' bash | tee "$out/signals.log"
! grep -q '^FAIL' "$out/signals.log" || failed=1
exit "$failed"
