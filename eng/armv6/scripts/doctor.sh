#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
{
  date -u
  echo "Host RID: $(host_rid)"
  uname -a
  dpkg --print-architecture
  clang --version | head -1
  ld.lld --version
  cmake --version | head -1
  echo "ninja $(ninja --version)"
  qemu-arm --version | head -1
  # 'qemu-arm -cpu help' lists the CPU models and then exits with status 1.
  cpus="$(qemu-arm -cpu help || true)"
  grep -qw arm1176 <<<"$cpus" || die "QEMU missing arm1176"
  echo "ARM1176 CPU available"
  # qemu-user cannot run 4 KiB-aligned ARM32 binaries on hosts with larger pages.
  pagesize="$(getconf PAGESIZE)"
  [[ "$pagesize" == 4096 ]] || die "Unsupported host page size $pagesize"
  echo "Page size: $pagesize"
  echo "CPUs: $(nproc)"
  free -g | sed -n 2p
  if [[ "$(uname -m)" == aarch64 ]]; then
    # Native AArch32 would run ARM32 executables without going through QEMU's CPU model.
    if setarch linux32 true 2>/dev/null; then echo "AArch32 EL0: yes"; else echo "AArch32 EL0: no"; fi
  fi
  if [[ -d "$REPO/.git" ]]; then
    git -C "$REPO" rev-parse HEAD
    git -C "$REPO" status --short
    cat "$REPO/global.json"
    [[ ! -x "$REPO/.dotnet/dotnet" ]] || "$REPO/.dotnet/dotnet" --info
  fi
  df -h "$WORK"
} 2>&1 | tee "$LOGS/doctor-$(host_rid).log"
