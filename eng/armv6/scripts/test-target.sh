#!/usr/bin/env bash
# Runs individually produced Linux ARMv6 test ELF, not upstream shell launchers.
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -ge 1 ]] || die "Usage: test-target.sh ELF [args...]"
export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/armv6}"
binary="$1"
[[ -f "$binary" ]] || die "Executable not found"
info="$(arm-linux-gnueabihf-readelf -h "$binary")"
grep -Eq 'Class:.*ELF32' <<<"$info" || die "Not ELF32"
grep -Eq 'Machine:.*ARM' <<<"$info" || die "Not ARM"
log_run "target-$(host_rid)" "$KIT/scripts/qemu-run.sh" "$@"
