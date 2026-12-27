#!/usr/bin/env bash
# The negative controls of the M3 app pipeline. Each must fail for the reason it names:
#
#   negatives/run.sh [APP]   APP defaults to ret42, whose linux-arm build by app.sh (--target armv7,
#                            Release JIT, MinOpts) the controls take
#
#   gate-linux-arm   the ISA gate rejects the linux-arm executable of APP as ARMv6 code
#   object-gate      app.sh for armv6 stops at the ISA gate of the linux-arm object of APP; ILC
#                    writes a .ARM.attributes section for linux-arm that GNU readelf cannot parse
#                    either, so a copy without it must show Thumb code and relocations
#   link             lld does not link the linux-arm object of APP against the armv6 runtime pack:
#                    its Thumb branches to the A32 runtime need thunks that ARMv6 has none of
#   jit-without-a32  ILC for linux-arm with the ARMv6 JIT, which requires CORJIT_FLAG_A32, writes no
#                    object: the Checked JIT asserts, the Release JIT fails the first method
#   jit-with-a32     ILC for armv6 with the ARMv7 JIT, which rejects CORJIT_FLAG_A32, reports error
#                    IL1005 and writes no object
#   r12-thunk        elfcheck.py rejects a linker thunk, which overwrites r12, on the way to
#                    RhpInterfaceDispatch, which reads r12; the same call to another name passes
#   data-thunk       elfcheck.py rejects a thunk of ILC for an undefined symbol that is data, whose
#                    address code would load as that of the thunk; the thunk of a function passes
#
# Output goes to $WORK/m3/negatives.
set -euo pipefail
source "$(dirname "$0")/../../scripts/common.sh"
source "$KIT/m3/paths.sh"
[[ $# -le 1 ]] || die "Usage: negatives/run.sh [APP]"
name="${1:-ret42}"
src="$M3_APPS/$name/armv7-release-minopts"
[[ -f "$src/$name.o" && -f "$src/gate/$name" ]] ||
  die "No linux-arm build of $name in $src; run app.sh --target armv7 $name first"
out="$M3/negatives"
rm -rf -- "$out"
mkdir -p "$out"
# The Checked JIT's assertion ends ILC with SIGABRT; keep its core dump out of the way.
ulimit -c 0
ilc="$(linux_arm_ilc)"
aotsdk="$(linux_arm_aotsdk)"
framework="$(linux_arm_framework)"
passed=0
failed=0
pass() {
  echo "PASS $1: $2"
  passed=$((passed + 1))
}
fail() {
  echo "FAIL $1: $2"
  failed=$((failed + 1))
}

if "$KIT/scripts/armv6-isa-check.py" --allowlist "$KIT/isa-allowlist.json" "$src/gate/$name" \
  > "$out/gate-linux-arm.log" 2>&1; then
  fail gate-linux-arm "the ISA gate passes $src/gate/$name"
elif grep -q ': thumb: ' "$out/gate-linux-arm.log"; then
  pass gate-linux-arm "$(tail -n 1 "$out/gate-linux-arm.log")"
else
  fail gate-linux-arm "the ISA gate finds no Thumb code; see $out/gate-linux-arm.log"
fi

# Prints the stage at which app.sh stopped with its ARGS, or 'none'.
app_stops_at() {
  local log="$1"
  shift
  if "$KIT/m3/app.sh" --target armv6 --object "$src/$name.o" "$@" "$name" > "$log" 2>&1; then
    echo none
  else
    sed -nE 's/^FAIL ([a-z]+): .*/\1/p' "$log" | head -n 1
  fi
}
stage="$(app_stops_at "$out/object-gate.log" --out "$out/object-gate")"
log="$out/object-gate/object.isa.log"
if [[ "$stage" != object ]]; then
  fail object-gate "app.sh stops at '$stage' instead of the ISA gate of the object; see $out/object-gate.log"
elif grep -q ': thumb: ' "$log"; then
  pass object-gate "$(tail -n 1 "$log")"
elif grep -q 'malformed .ARM.attributes section' "$log"; then
  llvm-objcopy --strip-debug --remove-section=.ARM.attributes "$src/$name.o" "$out/object-gate/no-attributes.o"
  "$KIT/scripts/armv6-isa-check.py" --relocations armv6 "$out/object-gate/no-attributes.o" \
    > "$out/object-gate/no-attributes.isa.log" 2>&1 || true
  if grep -q ': thumb: ' "$out/object-gate/no-attributes.isa.log" &&
    grep -Eq ': relocation: [0-9a-f]{8} R_ARM_THM_' "$out/object-gate/no-attributes.isa.log"; then
    pass object-gate "malformed .ARM.attributes section; without it: $(tail -n 1 "$out/object-gate/no-attributes.isa.log")"
  else
    fail object-gate "without .ARM.attributes the gate finds no Thumb code and relocations; see $out/object-gate"
  fi
else
  fail object-gate "the ISA gate rejects the object for another reason; see $log"
fi
stage="$(app_stops_at "$out/link.log" --no-object-gate --out "$out/link")"
message="$(grep -m1 -o 'relocation R_ARM_THM_JUMP24 to .* not supported for Armv5 or Armv6 targets' \
  "$out/link/gate/$name.link.log" 2> /dev/null || true)"
if [[ "$stage" == link && -n "$message" ]]; then
  pass link "$message"
else
  fail link "app.sh stops at '$stage' without lld's R_ARM_THM_JUMP24 error; see $out/link.log"
fi

# CONTROL TARGETARCH JIT CONFIG EXPECTED_STATUS MESSAGE: ILC must exit with the status, print the
# message and write no object.
ilc_fails() {
  local control="$1" targetarch="$2" jit config="$4" status="$5" message="$6" rc=0
  jit="$(cross_jit "$3" "$config")"
  "$ilc" "$src/$name.dll" -o "$out/$control-$config.o" --targetos:linux --targetarch:"$targetarch" \
    -r:"$aotsdk/*.dll" -r:"$framework/*.dll" --jitpath:"$jit" > "$out/$control-$config.log" 2>&1 || rc=$?
  if [[ "$rc" -ne "$status" ]]; then
    fail "$control" "$config JIT: ILC exited with status $rc, expected $status; see $out/$control-$config.log"
  elif ! grep -qF -- "$message" "$out/$control-$config.log"; then
    fail "$control" "$config JIT: no '$message' in $out/$control-$config.log"
  elif compgen -G "$out/$control-$config.o*" > /dev/null; then
    fail "$control" "$config JIT: ILC wrote an object"
  else
    pass "$control" "$config JIT: exit status $rc, '$(grep -m1 -F -- "$message" "$out/$control-$config.log" | cut -c1-160)'"
  fi
}
ilc_fails jit-without-a32 arm armv6 Checked 134 "Assertion failed 'The ARMv6 JIT needs an ARMv6 target'"
ilc_fails jit-without-a32 arm armv6 Release 1 "Code generation failed for method"
first="error IL1005: Code generation failed for method '[$name]<Module>.StartupCodeMain(int32,native int)'"
ilc_fails jit-with-a32 armv6 armv7 Checked 1 "$first: Assertion failed 'The Thumb-2 JIT cannot generate code for an ARMv6 target'"
ilc_fails jit-with-a32 armv6 armv7 Release 1 "$first: the JIT returned CORJIT_INTERNALERROR"

# More than the 32 MiB that BL reaches.
for callee in RhpInterfaceDispatch far_callee; do
  "$KIT/scripts/armv6-cc" -DCALLEE="$callee" -DFAR_PADDING=0x2100000 -pie -o "$out/r12-thunk-$callee" \
    "$KIT/m3/negatives/r12-thunk.S"
  rc=0
  log="$out/r12-thunk-$callee.log"
  python3 -I "$KIT/m3/elfcheck.py" check --target armv6 "$out/r12-thunk-$callee" > "$log" 2>&1 || rc=$?
  rm -f "$out/r12-thunk-$callee"
  thunk="$(grep -m1 "^thunk __ARMv4PILongBXThunk_$callee " "$log" || true)"
  if [[ -z "$thunk" ]]; then
    fail r12-thunk "no thunk to $callee; see $log"
  elif [[ "$callee" == RhpInterfaceDispatch ]]; then
    if [[ "$rc" -ne 0 ]] && grep -q "ERROR: .* RhpInterfaceDispatch, which reads r12 on entry" "$log"; then
      pass r12-thunk "$(grep -m1 '^ERROR' "$log")"
    else
      fail r12-thunk "elfcheck.py accepts $thunk"
    fi
  elif [[ "$rc" -eq 0 ]]; then
    pass r12-thunk "the control passes: $thunk"
  else
    fail r12-thunk "elfcheck.py rejects the control; see $log"
  fi
done

for target in m3_data m3_function; do
  "$KIT/scripts/armv6-cc" -DTARGET="$target" -pie -o "$out/data-thunk-$target" "$KIT/m3/negatives/data-thunk.S"
  rc=0
  log="$out/data-thunk-$target.log"
  python3 -I "$KIT/m3/elfcheck.py" check --target armv6 "$out/data-thunk-$target" > "$log" 2>&1 || rc=$?
  if [[ "$target" == m3_data ]]; then
    if [[ "$rc" -ne 0 ]] && grep -q "ERROR: m3_data\$thunk is a thunk of ILC for m3_data, which is not a function" "$log"; then
      pass data-thunk "$(grep -m1 '^ERROR' "$log")"
    else
      fail data-thunk "elfcheck.py accepts the thunk of ILC for m3_data; see $log"
    fi
  elif [[ "$rc" -eq 0 ]]; then
    pass data-thunk "the control passes: $(grep -m1 'thunks of ILC' "$log")"
  else
    fail data-thunk "elfcheck.py rejects the control; see $log"
  fi
done

echo "$passed of $((passed + failed)) negative controls behaved as expected; logs in $out"
[[ "$failed" -eq 0 ]]
