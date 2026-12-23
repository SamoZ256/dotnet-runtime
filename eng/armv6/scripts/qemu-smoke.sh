#!/usr/bin/env bash
# Checks that qemu-arm's arm1176 model runs ARMv6 code and rejects ARMv7-only
# instructions, using freestanding fixtures that need no sysroot. Every negative
# fixture must run on cortex-a7, so a SIGILL can only come from the CPU model.
set -euo pipefail
source "$(dirname "$0")/common.sh"
out="$WORK/smoke/$(host_rid)"
check="${ISA_CHECK:-$KIT/scripts/armv6-isa-check.py}"
rm -rf "$out"
mkdir -p "$out"
ulimit -c 0

# The fixtures declare VFP argument passing: otherwise lld marks the executables
# soft-float, which armv6-isa-check.py rejects.
link=(-nostdlib -static -fuse-ld=lld -Wl,-e,_start)
armv6=(--target=arm-linux-gnueabihf -mcpu=arm1176jzf-s -marm -mfpu=vfp -mfloat-abi=hard)
armv7=(--target=arm-linux-gnueabihf -march=armv7ve -marm -mfpu=neon-vfpv4 -mfloat-abi=hard)

# Implemented by ARMv7 cores but not by ARM1176.
negatives=(
  'movw r0, #0x1234'
  'movt r0, #0x1234'
  'dmb ish'
  'dsb sy'
  'isb sy'
  'sdiv r0, r1, r2'
  'udiv r0, r1, r2'
  'ubfx r0, r1, #4, #8'
  'sbfx r0, r1, #4, #8'
  'bfi r0, r1, #4, #8'
  'bfc r0, #4, #8'
  'rbit r0, r1'
  'mls r0, r1, r2, r3'
  'vmov.f32 s0, #1.0'
  'vmov.f64 d0, #1.0'
  'vcvt.f32.s32 s0, s0, #16'
  'vmov.f64 d16, d0'
  'vfma.f32 s0, s1, s2'
  'vcvtb.f32.f16 s0, s1'
  'vadd.i32 d0, d1, d2'
)

run() {
  local want="$1" cpu="$2" bin="$3" rc=0
  timeout 20s qemu-arm -cpu "$cpu" "$bin" > "$bin.$cpu.log" 2>&1 || rc=$?
  [[ "$rc" -eq "$want" ]] || die "$(basename "$bin") on $cpu: expected exit status $want, got $rc; see $bin.$cpu.log"
  if [[ "$want" -eq 132 ]]; then
    grep -q 'uncaught target signal 4' "$bin.$cpu.log" || die "$(basename "$bin") on $cpu did not stop with SIGILL; see $bin.$cpu.log"
  fi
}

positives=(ok vfp v6)
for name in "${positives[@]}"; do
  clang "${armv6[@]}" "${link[@]}" "$KIT/smoke/$name.S" -o "$out/$name"
done
"$check" "${positives[@]/#/$out/}" || die "ARMv6 fixtures contain instructions ARM1176 does not implement"

negative_names=(forbidden)
clang "${armv7[@]}" "${link[@]}" "$KIT/smoke/forbidden.S" -o "$out/forbidden"
# QEMU's arm1176 model executes IT and CBZ, and decodes 32-bit Thumb-2 encodings as
# BL/BLX halves, so Thumb-2 code branches somewhere instead of trapping. Only the
# static check can reject it.
clang "${armv7[@]}" "${link[@]}" "$KIT/smoke/thumb2.S" -o "$out/thumb2"
run 0 cortex-a7 "$out/thumb2"
for i in "${!negatives[@]}"; do
  insn="${negatives[$i]}"
  name="$(printf 'neg-%02d-%s' "$i" "${insn%% *}")"
  printf '.syntax unified\n.arm\n.eabi_attribute Tag_ABI_VFP_args, 1\n.global _start\n.text\n_start:\n    %s\n    mov r0, #0\n    mov r7, #1\n    svc #0\n.section .note.GNU-stack,"",%%progbits\n' \
    "$insn" > "$out/$name.S"
  clang "${armv7[@]}" "${link[@]}" "$out/$name.S" -o "$out/$name"
  negative_names+=("$name")
done
for name in "${positives[@]}" "${negative_names[@]}"; do
  arm-linux-gnueabihf-objdump -d "$out/$name" > "$out/$name.disasm"
done
grep -qi '\bmovw\b' "$out/forbidden.disasm" || die "Negative fixture must contain MOVW"

for name in "${negative_names[@]}" thumb2; do
  rc=0
  "$check" "$out/$name" > "$out/$name.isa-check.log" 2>&1 || rc=$?
  [[ "$rc" -eq 1 ]] || die "armv6-isa-check.py did not flag $name (exit status $rc); see $out/$name.isa-check.log"
done

for name in "${positives[@]}"; do
  run 0 arm1176 "$out/$name"
done
for name in "${negative_names[@]}"; do
  run 0 cortex-a7 "$out/$name"
  run 132 arm1176 "$out/$name"
done

# Without a binfmt handler (and without native AArch32) the kernel cannot execute an
# ARM32 binary directly. If it can, only explicit qemu-arm runs prove anything.
rc=0
( unset QEMU_CPU QEMU_LD_PREFIX; "$out/forbidden" ) > "$out/direct-exec.log" 2>&1 || rc=$?
if [[ "$rc" -ne 0 ]] && grep -q 'Exec format error' "$out/direct-exec.log"; then
  direct="ARM32 executables cannot run without qemu-arm"
else
  direct="WARNING: ARM32 executables run without qemu-arm here (exit status $rc)"
fi
printf 'PASS ARM1176: %d ARMv6 fixtures run, %d ARMv7-only fixtures raise SIGILL, all flagged statically\n%s\n' \
  "${#positives[@]}" "${#negative_names[@]}" "$direct" | tee "$out/result.txt"
