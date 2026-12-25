#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
require_repo
[[ $# -ge 1 ]] || die "Usage: build-runtime.sh host|armv7|armv6 [extra build.sh arguments]"
mode="$1"; shift
config="${CONFIG:-Release}"
case "$config" in Debug|Checked|Release) ;; *) die "Invalid CONFIG";; esac
cd "$REPO"
case "$mode" in
  host)
    unset ROOTFS_DIR
    cmd=(./build.sh clr.aot+libs -rc "$config" -lc Release /p:RunAnalyzers=false)
    ;;
  armv7)
    export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/armv7}"
    check_rootfs "$ROOTFS_DIR" armv7
    cmd=(./build.sh clr.aot+libs -a arm --cross -rc "$config" -lc Release /p:RunAnalyzers=false)
    ;;
  armv6)
    # Only the native runtime can be built for armv6 until the JIT and ILC emit A32 code.
    [[ $# -eq 0 ]] || die "armv6 builds clr.nativeaotruntime and libs.native only and take no extra arguments"
    export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/armv6}"
    check_rootfs "$ROOTFS_DIR" armv6
    cmd=(./build.sh clr.nativeaotruntime+libs.native -a armv6 --cross -rc "$config" -lc Release /p:RunAnalyzers=false)
    ;;
  *) die "Unknown build mode: $mode";;
esac
log_run "build-$mode-$(host_rid)-$config" "${cmd[@]}" "$@"
