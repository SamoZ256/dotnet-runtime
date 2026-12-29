#!/usr/bin/env bash
# Packs ARMv6 apps for a run on a Raspberry Pi 1 or another ARM1176 board into
# $WORK/device/pi-demo.tar.gz, with run.sh, which checks the board and runs them there:
#
#   device/bundle.sh
#
# The apps are the shipping links that the m3.sh steps apps-armv6 and corpus-runner-armv6 built with
# the Release JIT, and their runs on qemu-arm arm1176 must have passed. They are bundled without
# debug information, and elfcheck.py compare shows that their allocated bytes are those of the gate
# links, which the ISA gate checked; $WORK/device/debug keeps them with it, for symbolizing. Each app
# must exit as it did on arm1176 and print what it must print there; the corpus runner, whose output
# the oracle checked, what it printed there. The bundle also holds smoke/v6.S and catch.c, built and
# checked by the ISA gate, the sysroot's libgcc_s.so.1 for boards without one, SHA256SUMS of every
# file but MANIFEST, and MANIFEST, which records the build. Every executable must need GLIBC_2.34 at
# most (elfcheck.py glibc).
set -euo pipefail
source "$(dirname "$0")/../scripts/common.sh"
source "$KIT/m3/paths.sh"
out="$WORK/device"
bundle="$out/pi-demo"
sysroot="${ROOTFS_DIR:-$WORK/sysroots/armv6}"
check_rootfs "$sysroot" armv6
rm -rf -- "$out"
mkdir -p "$bundle"/{bin,expected,lib} "$out/debug"
elfcheck=(python3 -I "$KIT/m3/elfcheck.py")
isa_check=("$KIT/scripts/armv6-isa-check.py" --allowlist "$KIT/isa-allowlist.json")

# NAME APP VARIANT: the name in the bundle and the app.sh build of $M3_APPS/APP/VARIANT.
builds=(
  "ret42-minopts ret42 armv6-release-minopts"
  "ret42 ret42 armv6-release-fullopts"
  "features-minopts features armv6-release-minopts"
  "features features armv6-release-fullopts"
  "features-checked-runtime features armv6-release-fullopts-checked-runtime"
  "hello hello armv6-release-fullopts"
  "hello-checked-runtime hello armv6-release-fullopts-checked-runtime"
  "sysinfo sysinfo armv6-release-fullopts"
  "threads-minopts threads armv6-release-minopts"
  "threads threads armv6-release-fullopts"
  "threads-checked-runtime threads armv6-release-fullopts-checked-runtime"
  "nanbits-minopts nanbits armv6-release-minopts"
  "nanbits nanbits armv6-release-fullopts"
  "corpus-minopts corpus-minopts armv6-release-manifest"
  "corpus-fullopts corpus-fullopts armv6-release-manifest"
)
executables=()
for build in "${builds[@]}"; do
  read -r name app variant <<< "$build"
  dir="$M3_APPS/$app/$variant"
  status="$(sed -nE 's/^PASS run: exit status ([0-9]+) on arm1176$/\1/p' "$dir/summary.txt" 2>/dev/null || true)"
  [[ -n "$status" ]] || die "No passing arm1176 run of $app in $dir; run the m3.sh steps apps-armv6 and corpus-runner-armv6"
  case "$app" in
    corpus-*)
      python3 -I -c 'import json, sys; s = json.load(open(sys.argv[1]))
sys.exit(0 if s["finished"] and s["failed"] == 0 and s["rows"] > 0 else 1)' \
        "$M3_CORPUS_RUNNER/$variant/summary-${app#corpus-}.json" ||
        die "The corpus runner did not match the oracle for $app; see $M3_CORPUS_RUNNER/$variant"
      cp "$dir/run.stdout" "$bundle/expected/$name.stdout"
      ;;
    *)
      [[ ! -f "$KIT/m3/apps/$app/expected-stdout" ]] || cp "$KIT/m3/apps/$app/expected-stdout" "$bundle/expected/$name.stdout"
      ;;
  esac
  echo "$status" > "$bundle/expected/$name.exit"
  case "$name" in
    hello|sysinfo) target="$bundle/$name";;
    *) target="$bundle/bin/$name";;
  esac
  cp "$dir/$app" "$out/debug/$name"
  llvm-objcopy --strip-debug "$dir/$app" "$target"
  "${elfcheck[@]}" compare "$dir/gate/$app" "$target" | sed "s|^|$name: |" >> "$out/compare.log" ||
    die "The allocated bytes of $name differ from $dir/gate/$app; see $out/compare.log"
  echo "$name $app/$variant" >> "$out/sources.txt"
  executables+=("$target")
done

# Freestanding, so that it runs before anything else can fail: the ARMv6K, CP15 and VFPv2 features
# the port relies on, as qemu-smoke.sh builds it.
clang --target=arm-linux-gnueabihf -mcpu=arm1176jzf-s -marm -mfpu=vfp -mfloat-abi=hard -nostdlib -static \
  -fuse-ld=lld -Wl,-e,_start "$KIT/smoke/v6.S" -o "$bundle/bin/smoke-v6"
echo 0 > "$bundle/expected/smoke-v6.exit"
"$KIT/scripts/armv6-cc" -O2 -Wall -Wextra -Werror -fPIE -pie "$KIT/device/catch.c" -o "$bundle/bin/catch"
"${isa_check[@]}" "$bundle/bin/smoke-v6" "$bundle/bin/catch" > "$out/isa.log" 2>&1 ||
  die "The ISA gate rejects smoke-v6 or catch; see $out/isa.log"
qemu_profile armv6
qemu-arm "$bundle/bin/smoke-v6" || die "smoke-v6 fails on arm1176"
executables+=("$bundle/bin/catch")

libgcc="$(find "$sysroot/lib" "$sysroot/usr/lib" -name libgcc_s.so.1 -print -quit)"
[[ -n "$libgcc" ]] || die "No libgcc_s.so.1 in $sysroot"
cp -L "$libgcc" "$bundle/lib/libgcc_s.so.1"
executables+=("$bundle/lib/libgcc_s.so.1")
"${elfcheck[@]}" glibc "${executables[@]}" | sed "s|$bundle/||" > "$out/glibc.log" ||
  die "An executable of the bundle needs a newer glibc; see $out/glibc.log"

cp "$KIT/device/run.sh" "$KIT/device/README" "$bundle/"
find "$bundle" -type d -exec chmod 755 {} +
find "$bundle" -type f -exec chmod 644 {} +
chmod 755 "$bundle/run.sh" "$bundle/hello" "$bundle/sysinfo" "$bundle"/bin/* "$bundle/lib/libgcc_s.so.1"
(cd "$bundle" && find . -type f | LC_ALL=C sort | xargs sha256sum) > "$out/SHA256SUMS"
mv "$out/SHA256SUMS" "$bundle/SHA256SUMS"
{
  print_manifest
  echo "files:"
  sed 's/^/  /' "$out/sources.txt"
  echo "glibc:"
  sed 's/^/  /' "$out/glibc.log"
} > "$bundle/MANIFEST"
tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$out" -cf - pi-demo | gzip -9n > "$out/pi-demo.tar.gz"
echo "$out/pi-demo.tar.gz: $(stat -c %s "$out/pi-demo.tar.gz") bytes, $(find "$bundle" -type f | wc -l) files"
cat "$out/glibc.log"
