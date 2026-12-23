#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
require_repo
mode="${1:-}"; [[ $# -ge 1 ]] || die "Usage: build-runtime.sh host|armv7|packages|armv6 [extra upstream arguments]"
shift
config="${CONFIG:-Release}"
case "$config" in Debug|Checked|Release) ;; *) die "Invalid CONFIG";; esac
cd "$REPO"
case "$mode" in
  host)
    unset ROOTFS_DIR
    cmd=(./build.sh clr.aot+clr.alljits+libs -rc "$config" -lc Release)
    ;;
  armv7)
    export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/armv7}"
    check_rootfs "$ROOTFS_DIR"
    cmd=(./build.sh --subset clr.aot+libs -rc "$config" -lc Release --arch arm --cross)
    ;;
  packages)
    unset ROOTFS_DIR
    cmd=(./build.sh -c Release)
    ;;
  armv6)
    die "ARMv6 backend not implemented. Add an explicit port build mode in the fork after ISA, runtime and linker changes. Do not silently build ARMv7."
    ;;
  *) die "Unknown build mode: $mode";;
esac
printf '%q ' "${cmd[@]}" "$@"; echo
log_run "build-$mode-$(host_rid)-$config" "${cmd[@]}" "$@"
