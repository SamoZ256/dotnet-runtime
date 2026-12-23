#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
: "${ROOTFS_DIR:=$WORK/sysroots/armv6}"
export ROOTFS_DIR
: "${ARMV6_CC:?Set ARMV6_CC to an ARMv6 cross compiler executable or wrapper; not generic Debian gcc}"
check_rootfs "$ROOTFS_DIR" armv6
out="$WORK/smoke/abi-$(host_rid)"
mkdir -p "$out"
flags=(--sysroot="$ROOTFS_DIR" -mcpu=arm1176jzf-s -marm -mfpu=vfp -mfloat-abi=hard -O2)
"$ARMV6_CC" --version
"$ARMV6_CC" "${flags[@]}" -fPIC -c "$KIT/smoke/abi.c" -o "$out/abi.o"
"$ARMV6_CC" "${flags[@]}" -c "$KIT/smoke/hello.c" -o "$out/hello.o"
"$ARMV6_CC" "${flags[@]}" -shared "$out/abi.o" -o "$out/libabi.so"
"$ARMV6_CC" "${flags[@]}" "$out/hello.o" -L"$out" -Wl,-rpath,'$ORIGIN' -labi -o "$out/hello"
arm-linux-gnueabihf-readelf -h -A -l -d "$out/hello" > "$out/hello.elf.txt"
arm-linux-gnueabihf-readelf -A "$out/abi.o" > "$out/abi.attributes.txt"
grep -q 'Tag_ABI_VFP_args: VFP registers' "$out/abi.attributes.txt" || die "Compiler did not use the hard-float calling convention"
bad="$(armv6_attribute_violations "$out/abi.o" "$out/hello.o")"
[[ -z "$bad" ]] || die "Compiler targeted a newer architecture than ARMv6:"$'\n'"$bad"
# Linked outputs record the float ABI in the ELF header; lld does not keep Tag_ABI_VFP_args.
for f in "$out/hello" "$out/libabi.so"; do
  arm-linux-gnueabihf-readelf -h "$f" | grep -q 'hard-float ABI' || die "$f does not use the hard-float ABI"
done
"$KIT/scripts/armv6-isa-check.py" "$out/hello" "$out/libabi.so" || die "Linked code contains instructions ARM1176 does not implement"
arm-linux-gnueabihf-objdump -d "$out/libabi.so" > "$out/libabi.disasm"
ARM_PROFILE=armv6 "$KIT/scripts/qemu-run.sh" "$out/hello" | tee "$out/run.log"
grep -Fxq 'ARMv6 ABI: 3.75 3.00' "$out/run.log" || die "Unexpected result"
echo 'PASS dynamic C/float ABI smoke (not full sysroot qualification)'
