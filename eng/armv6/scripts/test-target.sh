#!/usr/bin/env bash
# Runs individually produced Linux ARM32 test executables, not upstream shell launchers.
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -ge 1 ]] || die "Usage: [ARM_PROFILE=armv6|armv7] test-target.sh ELF [args...]"
profile="${ARM_PROFILE:-armv6}"
binary="$1"
[[ -f "$binary" ]] || die "Executable not found"
info="$(arm-linux-gnueabihf-readelf -h "$binary")"
grep -Eq 'Class:.*ELF32' <<<"$info" || die "Not ELF32"
grep -Eq 'Machine:.*ARM' <<<"$info" || die "Not ARM"
grep -Eq 'Flags:.*hard-float ABI' <<<"$info" || die "Not a hard-float EABI executable"
if [[ "$profile" == armv6 ]]; then
  bad="$(armv6_attribute_violations "$binary")"
  [[ -z "$bad" ]] || die "Not an ARMv6 executable:"$'\n'"$bad"
fi
ARM_PROFILE="$profile" log_run "target-$profile-$(host_rid)" "$KIT/scripts/qemu-run.sh" "$@"
