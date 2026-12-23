#!/usr/bin/env bash
# Builds and runs the NativeAOT tests under src/tests. With 'arm' the tests are
# cross-built for linux-arm and every test executable is started under qemu-arm
# through the harness's _DebuggerFullPath hook (src/tests/Common/scripts/nativeaottest.sh).
set -euo pipefail
source "$(dirname "$0")/common.sh"
require_repo
usage="Usage: [CONFIG=Checked|Release|Debug] [ARM_PROFILE=armv7|armv6] upstream-tests.sh host|arm smoke|smoke-pri1|pri0|pri1 [--expect N]"
[[ $# -ge 2 ]] || die "$usage"
target="$1"; scope="$2"; shift 2
config="${CONFIG:-Release}"
case "$config" in Debug|Checked|Release) ;; *) die "Invalid CONFIG";; esac
case "$scope" in
  smoke) build_scope=(-tree:nativeaot); run_scope=(--tree=nativeaot);;
  smoke-pri1) build_scope=(-priority1 -tree:nativeaot); run_scope=(--tree=nativeaot);;
  pri0) build_scope=(); run_scope=();;
  pri1) build_scope=(-priority1); run_scope=();;
  *) die "$usage";;
esac
cd "$REPO"
case "$target" in
  host)
    unset ROOTFS_DIR
    build=(./src/tests/build.sh -nativeaot "$config" "${build_scope[@]}" /p:LibrariesConfiguration=Release)
    run=(./src/tests/run.sh "$config" --runnativeaottests "${run_scope[@]}")
    name="$(host_rid)"
    ;;
  arm)
    profile="${ARM_PROFILE:-armv7}"
    export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/$profile}"
    check_rootfs "$ROOTFS_DIR" "$profile"
    qemu_profile "$profile"
    env_file="$WORK/qemu-$profile-tests.env"
    # run.sh only reads an absolute --test-env path; each test script sources it before
    # starting the test, which also raises the per-group timeout for emulated runs.
    {
      printf 'export _DebuggerFullPath=%q\n' "$(command -v qemu-arm)"
      printf 'export QEMU_CPU=%q QEMU_LD_PREFIX=%q\n' "$QEMU_CPU" "$QEMU_LD_PREFIX"
      printf 'export __TestTimeout=%q\n' "${TEST_TIMEOUT_MS:-3600000}"
      printf 'ulimit -c 0\n'
    } > "$env_file"
    build=(./src/tests/build.sh -cross arm "$config" -nativeaot "${build_scope[@]}"
      /p:IlcUseServerGc=false /p:LibrariesConfiguration=Release /p:LinkerFlavor=lld)
    run=(./src/tests/run.sh arm "$config" --runnativeaottests "${run_scope[@]}" --test-env="$env_file")
    name="linux-arm-$profile"
    ;;
  *) die "$usage";;
esac
log_run "tests-build-$name-$scope-$config" "${build[@]}"
marker="$(mktemp "$WORK/.tests-run.XXXXXX")"
rc=0
log_run "tests-run-$name-$scope-$config" "${run[@]}" || rc=$?
echo "run.sh exit code: $rc"
"$KIT/scripts/test-results.py" --newer "$marker" "$@" "$REPO/artifacts/log" "$REPO/artifacts/tests" \
  | tee "$LOGS/tests-$name-$scope-$config.summary.json"
