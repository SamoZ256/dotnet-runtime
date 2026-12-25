#!/usr/bin/env bash
# Orchestration tests with a mocked compiler, emulator and Docker. Needs the Linux
# tools of the dev image: ./dev.sh run /kit/validation/mock-check.sh
set -euo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export ARMV6_WORK="$tmp/work"
export PATH="$tmp/bin:$PATH"
cat > "$tmp/bin/clang" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" != --version ]] || { echo 'clang version 0.0 (mock)'; exit 0; }
while [[ $# -gt 0 ]]; do
  if [[ "$1" == -o ]]; then shift; touch "$1"; exit; fi
  shift
done
exit 2
MOCK
cat > "$tmp/bin/arm-linux-gnueabihf-objdump" <<'MOCK'
#!/usr/bin/env bash
case "${*: -1}" in
  */ok|*/vfp|*/v6) printf '    1000:\te3a00000 \tmov\tr0, #0\n';;
  *) printf '    1000:\te3001234 \tmovw\tr0, #4660\n';;
esac
MOCK
# The mock compiler writes empty files, which the real checker cannot read.
cat > "$tmp/bin/armv6-isa-check" <<'MOCK'
#!/usr/bin/env bash
for f in "$@"; do
  case "$f" in */ok|*/vfp|*/v6) ;; *) exit "${MOCK_ISA_STATUS:-1}";; esac
done
MOCK
export ISA_CHECK="$tmp/bin/armv6-isa-check"
cat > "$tmp/bin/qemu-arm" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" != --version ]] || { echo 'qemu-arm version 0.0 (mock)'; exit 0; }
[[ "$1" == -cpu ]] || exit 99
# Like the real qemu-arm, list the models and fail.
[[ "$2" != help ]] || { printf '  arm1176\n  cortex-a7\n'; exit 1; }
case "$2:${3##*/}" in
  arm1176:forbidden|arm1176:neg-*)
    status="${MOCK_NEGATIVE_STATUS:-132}"
    [[ "$status" -ne 132 ]] || echo 'qemu: uncaught target signal 4 (Illegal instruction) - core dumped' >&2
    exit "$status";;
esac
exit 0
MOCK
cat > "$tmp/bin/docker" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$DOCKER_ARGS"
MOCK
chmod +x "$tmp/bin/"*
"$KIT/scripts/doctor.sh" > /dev/null
grep -Fxq 'ARM1176 CPU available' "$ARMV6_WORK/logs/doctor-"*.log
"$KIT/scripts/qemu-smoke.sh"
if MOCK_NEGATIVE_STATUS=0 "$KIT/scripts/qemu-smoke.sh" >/dev/null 2>&1; then
  echo 'ERROR: accepted erroneous ARMv7 positive result'; exit 1
fi
if MOCK_NEGATIVE_STATUS=124 "$KIT/scripts/qemu-smoke.sh" >/dev/null 2>&1; then
  echo 'ERROR: accepted timeout as SIGILL'; exit 1
fi
if MOCK_ISA_STATUS=0 "$KIT/scripts/qemu-smoke.sh" >/dev/null 2>&1; then
  echo 'ERROR: accepted an ARMv7 fixture that the ISA check passed'; exit 1
fi
if MOCK_ISA_STATUS=2 "$KIT/scripts/qemu-smoke.sh" >/dev/null 2>&1; then
  echo 'ERROR: accepted an ISA check error as a finding'; exit 1
fi
export DOCKER_ARGS="$tmp/docker-args"
BUILD_ARCH=arm64 "$KIT/dev.sh" image
grep -Fxq linux/arm64 "$DOCKER_ARGS"
BUILD_ARCH=amd64 "$KIT/dev.sh" image
grep -Fxq linux/amd64 "$DOCKER_ARGS"
# An armv6 build is limited to the native runtime subsets and needs the ARMv6 build sysroot.
git init -q "$ARMV6_WORK/runtime"
touch "$ARMV6_WORK/runtime/build.sh"
chmod +x "$ARMV6_WORK/runtime/build.sh"
if "$KIT/scripts/build-runtime.sh" armv6 clr.jit > "$tmp/guard" 2>&1; then exit 1; fi
grep -Fq 'take no extra arguments' "$tmp/guard"
if "$KIT/scripts/build-runtime.sh" armv6 > "$tmp/guard" 2>&1; then exit 1; fi
grep -Fq 'Missing development headers' "$tmp/guard"
# Absolute symlinks and links into the --root prefix are made relative; a link out of the
# sysroot is rejected.
root="$tmp/rootfs"
mkdir -p "$root/usr/lib"
ln -s usr/lib "$root/lib"
touch "$root/usr/lib/libz.so.1"
ln -s /lib/libz.so.1 "$root/usr/lib/libz.so"
ln -s /crossrootfs/arm/usr/lib/libz.so.1 "$root/usr/lib/libz-prefix.so"
"$KIT/scripts/fix-symlinks.py" "$root" crossrootfs/arm > /dev/null
[[ "$(readlink "$root/usr/lib/libz.so")" == ../../lib/libz.so.1 && -f "$root/usr/lib/libz-prefix.so" ]]
ln -s ../../../libz.so.1 "$root/usr/lib/libz-escape.so"
if "$KIT/scripts/fix-symlinks.py" "$root" > /dev/null 2>&1; then echo 'ERROR: accepted a symlink out of the sysroot'; exit 1; fi
# A -dev package must match the library version installed in the image; the library is
# never taken from an archive instead.
python3 -I -B - "$KIT/scripts/resolve-dev-debs.py" <<'PY'
import contextlib
import importlib.util
import io
import sys
spec = importlib.util.spec_from_file_location("resolve", sys.argv[1])
resolve = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resolve)
installed = resolve.Installed({"libfoo1": ({"Package": "libfoo1", "Version": "1.0"}, "")})
def candidate(name, version, depends=""):
    return {"Package": name, "Version": version, "Depends": depends, "archive": "mock"}
available = {"libfoo-dev": [candidate("libfoo-dev", "1.1", "libfoo1 (= 1.1)"),
                            candidate("libfoo-dev", "1.0", "libfoo1 (= 1.0)")],
             "libfoo1": [candidate("libfoo1", "1.1"), candidate("libfoo1", "1.0")]}
chosen = {n: c["Version"] for n, c in resolve.Resolver(installed, available).resolve(["libfoo-dev"]).items()}
if chosen != {"libfoo-dev": "1.0"}:
    sys.exit(f"ERROR: resolved {chosen} against libfoo1 1.0")
del available["libfoo-dev"][1]
stderr = io.StringIO()
try:
    with contextlib.redirect_stderr(stderr):
        resolve.Resolver(installed, available).resolve(["libfoo-dev"])
except SystemExit as e:
    if e.code != 2 or "libfoo-dev 1.1 (mock): libfoo1 (= 1.1) [image: 1.0]" not in stderr.getvalue():
        sys.exit(f"ERROR: unexpected resolver failure {e.code}:\n{stderr.getvalue()}")
else:
    sys.exit("ERROR: resolved libfoo-dev 1.1 against libfoo1 1.0")
PY
# A package is merged through the merged-/usr symlinks and may not replace files.
mkdir -p "$root/var/lib/dpkg" "$tmp/deb/lib" "$tmp/deb/usr/share/doc/libfoo-dev"
touch "$tmp/deb/lib/libfoo.a" "$tmp/deb/usr/share/doc/libfoo-dev/copyright" "$root/var/lib/dpkg/status"
printf 'Package: libfoo-dev\nVersion: 1.0\n' > "$tmp/control"
"$KIT/scripts/sysroot-tree.py" overlay "$root" "$tmp/deb" "$tmp/control"
[[ -L "$root/lib" && -f "$root/usr/lib/libfoo.a" ]]
[[ "$(cat "$root/var/lib/dpkg/status")" == $'Package: libfoo-dev\nStatus: install ok installed\nVersion: 1.0' ]]
if "$KIT/scripts/sysroot-tree.py" overlay "$root" "$tmp/deb" "$tmp/control" 2>/dev/null; then
  echo 'ERROR: a package replaced installed files'; exit 1
fi
echo 'PASS mock doctor, QEMU and ISA check statuses, host platform selection, armv6 build guard, sysroot symlinks, -dev resolution and packages'
