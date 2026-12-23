#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
: "${ROOTFS_DIR:=$WORK/sysroots/armv6}"
export ROOTFS_DIR
: "${ARMV6_CC:?Set ARMV6_CC to an ARMv6 cross compiler executable or wrapper; not generic Debian gcc}"
check_rootfs "$ROOTFS_DIR"
out="$WORK/smoke/abi-$(host_rid)"
mkdir -p "$out"
flags=(--sysroot="$ROOTFS_DIR" -mcpu=arm1176jzf-s -marm -mfpu=vfp -mfloat-abi=hard -O2)
"$ARMV6_CC" --version
"$ARMV6_CC" "${flags[@]}" -fPIC -shared "$KIT/smoke/abi.c" -o "$out/libabi.so"
"$ARMV6_CC" "${flags[@]}" "$KIT/smoke/hello.c" -L"$out" -Wl,-rpath,'$ORIGIN' -labi -o "$out/hello"
arm-linux-gnueabihf-readelf -h -A -l -d "$out/hello" > "$out/hello.elf.txt"
arm-linux-gnueabihf-readelf -A "$out/libabi.so" > "$out/libabi.attributes.txt"
grep -q 'Tag_ABI_VFP_args: VFP registers' "$out/libabi.attributes.txt" || die "Missing hard-float ABI attribute"
arm-linux-gnueabihf-objdump -d "$out/libabi.so" > "$out/libabi.disasm"
"$KIT/scripts/qemu-run.sh" "$out/hello" | tee "$out/run.log"
grep -Fxq 'ARMv6 ABI: 3.75 3.00' "$out/run.log" || die "Unexpected result"
echo 'PASS dynamic C/float ABI smoke (not full sysroot qualification)'
