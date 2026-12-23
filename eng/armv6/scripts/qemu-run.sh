#!/usr/bin/env bash
set -euo pipefail
[[ $# -ge 1 ]] || { echo "Usage: qemu-run.sh ELF [args...]" >&2; exit 2; }
: "${ROOTFS_DIR:?Set ROOTFS_DIR to ARMv6 sysroot}"
[[ -d "$ROOTFS_DIR" ]] || exit 2
ulimit -c 0
exec timeout --kill-after=5s "${TEST_TIMEOUT:-120s}" qemu-arm -cpu arm1176 -L "$ROOTFS_DIR" "$@"
