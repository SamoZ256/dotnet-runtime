#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -ge 1 ]] || die "Usage: [ARM_PROFILE=armv6|armv7] [ROOTFS_DIR=sysroot] qemu-run.sh ELF [args...]"
qemu_profile "${ARM_PROFILE:-armv6}"
ulimit -c 0
exec timeout --kill-after=5s "${TEST_TIMEOUT:-120s}" qemu-arm "$@"
