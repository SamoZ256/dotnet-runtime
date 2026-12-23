#!/usr/bin/env bash
# Source only.
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${ARMV6_WORK:-/work}"
REPO="${RUNTIME_REPO:-$WORK/runtime}"
LOGS="$WORK/logs"
mkdir -p "$LOGS" "$WORK/sysroots"
die() { echo "ERROR: $*" >&2; exit 2; }
require_repo() { [[ -x "$REPO/build.sh" && -d "$REPO/.git" ]] || die "Run init-repo.sh first (expected $REPO)"; }
host_rid() {
  case "$(uname -m)" in x86_64) echo linux-x64;; aarch64) echo linux-arm64;; *) die "Unsupported Linux host";; esac
}
log_run() {
  local name="$1"; shift
  local target="$LOGS/$name-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
  printf 'Log: %s\n' "$target" >&2
  "$@" 2>&1 | tee "$target"
}
check_rootfs() {
  [[ -d "$1/usr/include" ]] || die "Missing development headers: $1/usr/include"
  [[ -f "$1/lib/ld-linux-armhf.so.3" ]] || die "Missing ARM hard-float loader: $1/lib/ld-linux-armhf.so.3"
  arm-linux-gnueabihf-readelf -h "$1/lib/ld-linux-armhf.so.3" | grep -Eq 'Machine:.*ARM' || die "Wrong loader architecture"
}
