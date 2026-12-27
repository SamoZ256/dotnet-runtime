#!/usr/bin/env bash
# Links the NativeAOT runtime's ARM assembly helpers and its stub decoder RhGetCodeTarget
# from a libRuntime archive into the harness in m1/helpers and checks their behaviour under
# qemu-arm, one process per check:
#
#   helpers-harness.sh armv6|armv7 libRuntime.WorkstationGC.a AsmOffsets.inc
#
# armv6 expects A32 helpers and runs on arm1176 against the ARMv6 sysroot; armv7 expects
# the linux-arm Thumb-2 helpers and runs on cortex-a7. Output goes to $WORK/helpers/PROFILE.
# HELPERS_TIMEOUT limits each check (default 60s).
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -eq 3 ]] || die "Usage: helpers-harness.sh armv6|armv7 ARCHIVE ASMOFFSETS"
profile="$1"
case "$profile" in
  armv6) cpu=(-march=armv6zk -mcpu=arm1176jzf-s -mfpu=vfp -mfloat-abi=hard -marm);;
  armv7) cpu=(-mthumb -march=armv7-a -mfpu=vfpv3 -mfloat-abi=hard);;
  *) die "Unknown profile: $profile";;
esac
[[ -f "$2" ]] || die "Archive not found: $2"
[[ -f "$3" ]] || die "AsmOffsets.inc not found: $3"
archive="$(realpath "$2")"
offsets="$(realpath "$3")"
# RuntimeInstance.cpp allocates with the operator new of the NativeAOT SDK.
compat="$(dirname "$archive")/libstdc++compat.a"
[[ -f "$compat" ]] || die "libstdc++compat.a not found next to $archive"
export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/$profile}"
check_rootfs "$ROOTFS_DIR" "$profile"
src="$KIT/m1/helpers"
out="$WORK/helpers/$profile"
rm -rf "$out"
mkdir -p "$out/members"

# ARM implements RhpPInvokeReturn in C++, so thread.cpp.o is linked too, and RhGetCodeTarget
# needs MiscHelpers.cpp.o and RuntimeInstance.cpp.o. They are compiled with -ffunction-sections:
# --gc-sections keeps these functions and what they use, and drops the rest.
members=(WriteBarriers.S.o MiscStubs.S.o PInvoke.S.o AllocFast.S.o DispatchResolve.S.o thread.cpp.o
  MiscHelpers.cpp.o RuntimeInstance.cpp.o)
listing="$(llvm-ar t "$archive")" || die "Cannot read $archive"
for member in "${members[@]}"; do
  [[ "$(grep -cFx "$member" <<<"$listing")" -eq 1 ]] || die "$archive must contain exactly one $member"
done
llvm-ar x --output="$out/members" "$archive" "${members[@]}"
# RhpPInvokeReturn tail-calls RhpWaitForGC2 in the same object. Weakening it lets the
# harness's definition receive the call without changing any code.
llvm-objcopy --weaken-symbol=RhpWaitForGC2 "$out/members/thread.cpp.o"
cp "$offsets" "$out/AsmOffsets.inc"
sha256sum "$archive" "$offsets" "$compat" > "$out/inputs.sha256"

if llvm-nm -u --format=just-symbols "$out/members/WriteBarriers.S.o" | grep -Fxq g_write_watch_table; then
  write_watch=1
  echo "Software write watch: compiled in"
else
  write_watch=0
  echo "Software write watch: not compiled in"
fi

flags=(--target=arm-linux-gnueabihf "${cpu[@]}" --sysroot="$ROOTFS_DIR" -O2 -g -fPIE -pthread -std=gnu11
  -Wall -Wextra -Werror -D_GNU_SOURCE -D_FILE_OFFSET_BITS=64 -D_TIME_BITS=64
  -DHARNESS_WRITE_WATCH="$write_watch" -I"$out" -I"$src")
objects=()
for source in "$src"/*.c "$src"/*.S; do
  objects+=("$out/$(basename "$source").o")
  clang "${flags[@]}" -c "$source" -o "${objects[-1]}"
done
clang "${flags[@]}" -fuse-ld=lld -pie -Wl,--gc-sections "${objects[@]}" "${members[@]/#/$out/members/}" \
  "$compat" -o "$out/harness"

export ARM_PROFILE="$profile"
mapfile -t checks < <("$KIT/scripts/qemu-run.sh" "$out/harness" --list)
[[ "${#checks[@]}" -gt 0 ]] || die "The harness lists no checks"
failed=0
for check in "${checks[@]}"; do
  rc=0
  # The group also sends bash's report of a check killed by a signal to the log.
  { TEST_TIMEOUT="${HELPERS_TIMEOUT:-60s}" "$KIT/scripts/qemu-run.sh" "$out/harness" "$check"; } \
    > "$out/$check.log" 2>&1 || rc=$?
  last="$(tail -n 1 "$out/$check.log")"
  if [[ "$rc" -eq 0 && "$last" == "PASS $check "* ]]; then
    echo "$last"
    continue
  fi
  failed=$((failed + 1))
  if [[ "$last" == "FAIL $check "* ]]; then
    echo "$last"
  elif [[ "$rc" -eq 124 ]]; then
    echo "FAIL $check (timed out)"
  else
    echo "FAIL $check (exit status $rc)"
  fi
  grep -v -e "^PASS $check " -e "^FAIL $check " "$out/$check.log" | head -n 20 || true
done
echo "$profile: $(( ${#checks[@]} - failed )) of ${#checks[@]} checks passed; logs in $out"
[[ "$failed" -eq 0 ]]
