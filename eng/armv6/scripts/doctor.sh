#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
{
  date -u
  echo "Host RID: $(host_rid)"
  uname -a
  dpkg --print-architecture
  clang --version
  ld.lld --version
  cmake --version
  qemu-arm --version
  cpus="$(qemu-arm -cpu help)"
  grep -qw arm1176 <<<"$cpus" || die "QEMU missing arm1176"
  echo "ARM1176 CPU available"
  if [[ -d "$REPO/.git" ]]; then
    git -C "$REPO" rev-parse HEAD
    git -C "$REPO" status --short
    cat "$REPO/global.json"
    [[ ! -x "$REPO/.dotnet/dotnet" ]] || "$REPO/.dotnet/dotnet" --info
  fi
  df -h "$WORK"
} | tee "$LOGS/doctor-$(host_rid).log"
