#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
require_repo
[[ $# -ge 1 ]] || die "Usage: build-runtime.sh host|armv7|armv6|armv6-jit [extra build.sh arguments]"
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
    # ILC writes the framework's MVIDs and source paths into its objects, and the names of
    # file-local types hash their source paths. Without Source Link, which records the commit,
    # and with mapped source paths, all of them depend only on the sources, so that the output
    # of builds at two commits can be compared (aot-zero-diff.sh).
    cmd=(./build.sh clr.aot+libs -a arm --cross -rc "$config" -lc Release /p:RunAnalyzers=false
      /p:EnableSourceLink=false /p:DeterministicSourcePaths=true)
    ;;
  armv6)
    # Only the native runtime can be built for armv6 until the JIT and ILC emit A32 code.
    [[ $# -eq 0 ]] || die "armv6 builds clr.nativeaotruntime and libs.native only and take no extra arguments"
    export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/armv6}"
    check_rootfs "$ROOTFS_DIR" armv6
    # The sysroot's glibc 2.36 has arc4random_buf, which is GLIBC_2.36 on ARM. Without it minipal
    # uses getrandom, and the runtime needs GLIBC_2.34 at most, as elfcheck.py requires.
    cmd=(./build.sh clr.nativeaotruntime+libs.native -a armv6 --cross -rc "$config" -lc Release /p:RunAnalyzers=false
      -cmakeargs -DHAVE_ARC4RANDOM_BUF=0)
    ;;
  armv6-jit)
    # The JITs that run on the build host and target other architectures, including the
    # ARMv6 one (clrjit_unix_armv6_<host>). Keep these artifacts apart from a host build of
    # ILC, which would package every cross JIT it finds.
    unset ROOTFS_DIR
    cmd=(./build.sh clr.alljitscommunity -rc "$config" /p:RunAnalyzers=false)
    ;;
  *) die "Unknown build mode: $mode";;
esac
log_run "build-$mode-$(host_rid)-$config" "${cmd[@]}" "$@"
