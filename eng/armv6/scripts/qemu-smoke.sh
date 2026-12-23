#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
out="$WORK/smoke/$(host_rid)"
mkdir -p "$out"
ulimit -c 0
for name in ok vfp forbidden; do
  arch=armv6zk
  [[ "$name" != forbidden ]] || arch=armv7-a
  clang --target=arm-linux-gnueabihf -march="$arch" -marm -mfpu=vfp \
    -nostdlib -static -fuse-ld=lld -Wl,-e,_start "$KIT/smoke/$name.S" -o "$out/$name"
  arm-linux-gnueabihf-objdump -d "$out/$name" > "$out/$name.disasm"
done
grep -qi '\bmovw\b' "$out/forbidden.disasm" || die "Negative fixture must contain MOVW"
timeout 20s qemu-arm -cpu arm1176 "$out/ok"
timeout 20s qemu-arm -cpu arm1176 "$out/vfp"
timeout 20s qemu-arm -cpu cortex-a7 "$out/forbidden" # control: fixture itself works
rc=0
timeout 20s qemu-arm -cpu arm1176 "$out/forbidden" > "$out/forbidden.log" 2>&1 || rc=$?
[[ "$rc" -eq 132 ]] || die "Expected SIGILL (132), got $rc; see $out/forbidden.log"
printf 'PASS ARM1176 A32, VFPv2, negative ARMv7 MOVW (SIGILL)\n' | tee "$out/result.txt"
