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
    die "ARMv6 backend not implemented; refusing to build ARMv7 code under an ARMv6 name"
    ;;
  *) die "Unknown build mode: $mode";;
esac
log_run "build-$mode-$(host_rid)-$config" "${cmd[@]}" "$@"
