#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
UPSTREAM=https://github.com/dotnet/runtime.git
# Set PINNED_COMMIT to the same full SHA on both hosts for comparisons.
if [[ ! -e "$REPO" ]]; then
  git clone --single-branch --branch release/10.0 "$UPSTREAM" "$REPO"
  git -C "$REPO" remote rename origin upstream
  if [[ -n "${PINNED_COMMIT:-}" ]]; then
    [[ "$PINNED_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "PINNED_COMMIT must be full SHA"
    git -C "$REPO" switch --detach "$PINNED_COMMIT"
  fi
  git -C "$REPO" switch -c armv6-nativeaot
  git -C "$REPO" rev-parse HEAD > "$WORK/upstream-commit.txt"
fi
require_repo
if [[ -n "${PINNED_COMMIT:-}" ]]; then
  [[ -f "$WORK/upstream-commit.txt" ]] || die "Existing checkout has no baseline manifest"
  [[ "$(cat "$WORK/upstream-commit.txt")" == "$PINNED_COMMIT" ]] || die "Existing checkout baseline differs; use a separate volume"
fi
if [[ -n "${FORK_URL:-}" ]]; then
  if git -C "$REPO" remote get-url origin >/dev/null 2>&1; then
    [[ "$(git -C "$REPO" remote get-url origin)" == "$FORK_URL" ]] || die "origin already differs"
  else git -C "$REPO" remote add origin "$FORK_URL"; fi
fi
git -C "$REPO" status --short --branch
printf 'HEAD: %s\n' "$(git -C "$REPO" rev-parse HEAD)"
[[ ! -f "$WORK/upstream-commit.txt" ]] || cat "$WORK/upstream-commit.txt"
