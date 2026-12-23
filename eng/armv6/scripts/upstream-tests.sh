#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
require_repo
mode="${1:-smoke}"
config="${CONFIG:-Release}"
case "$config" in Debug|Release) ;; *) die "Use Debug/Release for upstream baseline tests; check upstream help for Checked";; esac
cd "$REPO"
unset ROOTFS_DIR
# This is HOST NativeAOT baseline only. Cross test launcher needs adaptation.
case "$mode" in
 smoke) build=(./src/tests/build.sh -nativeaot "$config" -tree:nativeaot);;
 pri0) build=(./src/tests/build.sh -nativeaot "$config");;
 *) die "Usage: upstream-tests.sh smoke|pri0 (host baseline only)";;
esac
log_run "tests-build-$mode-$(host_rid)" "${build[@]}"
log_run "tests-run-$mode-$(host_rid)" ./src/tests/run.sh --runnativeaottests "$config"
