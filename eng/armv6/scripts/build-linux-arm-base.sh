#!/usr/bin/env bash
# Builds the linux-arm ILC, NativeAOT SDK and framework of the upstream commit in upstream-base
# (build-runtime.sh armv7, Release) in a worktree and copies them to DEST in the layout of
# artifacts/bin, as the reference of aot-zero-diff.sh. DEST defaults to linux_arm_base_bin
# (common.sh). Needs the armv7 sysroot.
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -le 1 && "${1:-}" != -* ]] || die "Usage: build-linux-arm-base.sh [DEST]"
require_repo
base="$(git -C "$REPO" rev-parse --verify "$(cat "$KIT/upstream-base")^{commit}")"
dest="$(realpath -m "${1:-$(linux_arm_base_bin)}")"
src="$WORK/linux-arm-base/src"

add_worktree "$src" "$base"
RUNTIME_REPO="$src" CONFIG=Release "$KIT/scripts/build-runtime.sh" armv7
rm -rf "$dest"
stage_linux_arm "$src/artifacts/bin" "$dest"
echo "Staged the linux-arm build of $base in $dest"
