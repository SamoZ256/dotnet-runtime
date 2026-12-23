#!/usr/bin/env bash
# Host-side orchestration tests only. No actual emulator, compiler or Docker.
set -euo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export ARMV6_WORK="$tmp/work"
export PATH="$tmp/bin:$PATH"
cat > "$tmp/bin/clang" <<'MOCK'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  if [[ "$1" == -o ]]; then shift; touch "$1"; exit; fi
  shift
done
exit 2
MOCK
cat > "$tmp/bin/arm-linux-gnueabihf-objdump" <<'MOCK'
#!/usr/bin/env bash
echo 'movw r0, #4660'
MOCK
cat > "$tmp/bin/qemu-arm" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" == -cpu ]] || exit 99
if [[ "$2" == arm1176 && "${3##*/}" == forbidden ]]; then exit "${MOCK_NEGATIVE_STATUS:-132}"; fi
exit 0
MOCK
cat > "$tmp/bin/docker" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$DOCKER_ARGS"
MOCK
chmod +x "$tmp/bin/"*
"$KIT/scripts/qemu-smoke.sh"
if MOCK_NEGATIVE_STATUS=0 "$KIT/scripts/qemu-smoke.sh" >/dev/null 2>&1; then
  echo 'ERROR: accepted erroneous ARMv7 positive result'; exit 1
fi
if MOCK_NEGATIVE_STATUS=124 "$KIT/scripts/qemu-smoke.sh" >/dev/null 2>&1; then
  echo 'ERROR: accepted timeout as SIGILL'; exit 1
fi
export DOCKER_ARGS="$tmp/docker-args"
BUILD_ARCH=arm64 "$KIT/dev.sh" image
grep -Fxq linux/arm64 "$DOCKER_ARGS"
BUILD_ARCH=amd64 "$KIT/dev.sh" image
grep -Fxq linux/amd64 "$DOCKER_ARGS"
# Guard against pretending ARMv6 build is implemented, even with repo present.
mkdir -p "$ARMV6_WORK/runtime/.git"
touch "$ARMV6_WORK/runtime/build.sh"
chmod +x "$ARMV6_WORK/runtime/build.sh"
if "$KIT/scripts/build-runtime.sh" armv6 > "$tmp/guard" 2>&1; then exit 1; fi
grep -Fq 'ARMv6 backend not implemented' "$tmp/guard"
echo 'PASS mock QEMU statuses, host platform selection, unimplemented-port guard'
