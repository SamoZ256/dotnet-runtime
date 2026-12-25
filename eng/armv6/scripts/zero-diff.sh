#!/usr/bin/env bash
# Shows that a change leaves the linux-arm (ARMv7) native output untouched. Builds the
# NativeAOT runtime and System.*.Native for linux-arm at two commits in the same
# directory, together with the CoreCLR assembly objects that share the ARM macro files,
# and compares the results without their debug information (zero-diff.py).
set -euo pipefail
source "$(dirname "$0")/common.sh"
usage="Usage: zero-diff.sh [--control] [--base-manifest FILE] BASE [HEAD]
  BASE, HEAD             commits to compare; HEAD defaults to the checkout's HEAD
  --control              build BASE twice and require byte-identical output first
  --base-manifest FILE   take BASE from a manifest of an earlier run instead of building it"
control=false
base_manifest=
while [[ $# -gt 0 && "$1" == --* ]]; do
  case "$1" in
    --control) control=true; shift;;
    --base-manifest) base_manifest="${2:?$usage}"; shift 2;;
    *) die "$usage";;
  esac
done
[[ $# -ge 1 && $# -le 2 ]] || die "$usage"
require_repo
base="$(git -C "$REPO" rev-parse --verify "$1^{commit}")"
head="$(git -C "$REPO" rev-parse --verify "${2:-HEAD}^{commit}")"
export ROOTFS_DIR="$WORK/sysroots/armv7"
check_rootfs "$ROOTFS_DIR" armv7

out="$WORK/zero-diff"
src="$out/src"
if [[ -n "$base_manifest" ]]; then
  previous="$(mktemp)"
  cp "$base_manifest" "$previous"
fi
git -C "$REPO" worktree remove --force "$src" 2>/dev/null || true
rm -rf "$out"
mkdir -p "$out"
# Both commits are built in the same directory, so absolute paths in the output match.
git -C "$REPO" worktree add --quiet --detach "$src" "$base"
trap 'git -C "$REPO" worktree remove --force "$src"' EXIT
ln -s "$REPO/.dotnet" "$src/.dotnet"

build() {
  local label="$1" commit="$2" obj targets
  git -C "$src" checkout --quiet --force --detach "$commit"
  git -C "$src" clean -xdffq -e /.dotnet
  (cd "$src" && log_run "zero-diff-$label" ./build.sh clr.nativeaotruntime+libs.native -a arm --cross \
    -rc Release -lc Release /p:RunAnalyzers=false /p:SourceRevisionId=0000000000000000000000000000000000000000)
  obj="$src/artifacts/obj/coreclr/linux.arm.Release"
  mapfile -t targets < <(ninja -C "$obj" -t targets all | sed -nE 's#^((vm|pal/src)/[^:]*/arm/[^:/]*\.S\.o):.*#\1#p')
  [[ "${#targets[@]}" -gt 0 ]] || die "No CoreCLR ARM assembly objects in $obj"
  ninja -C "$obj" "${targets[@]}"
  mkdir -p "$out/$label/aotsdk" "$out/$label/native" "$out/$label/asm"
  cp -a "$src/artifacts/bin/coreclr/linux.arm.Release/aotsdk/." "$out/$label/aotsdk/"
  cp -a "$src"/artifacts/bin/native/*-linux-Release-arm/. "$out/$label/native/"
  for target in "${targets[@]}"; do
    cp "$obj/$target" "$out/$label/asm/${target//\//__}"
  done
  # Not compared: inputs for the ARMv7 controls of the harnesses and for comparing
  # compile definitions with the armv6 build.
  mkdir -p "$out/$label-meta"
  cp "$obj/nativeaot/Runtime/AsmOffsets.inc" "$obj/compile_commands.json" "$out/$label-meta/"
  cp "$src"/artifacts/obj/native/*-linux-Release-arm/compile_commands.json "$out/$label-meta/compile_commands.native.json"
  "$KIT/scripts/zero-diff.py" manifest "$out/$label" > "$out/$label.json"
}

if [[ -n "$base_manifest" ]]; then
  mv "$previous" "$out/base.json"
else
  build base "$base"
  if $control; then
    build control "$base"
    "$KIT/scripts/zero-diff.py" compare --raw "$out/base.json" "$out/control.json" > "$out/control-report.json" ||
      die "Two builds of $base differ; see $out/control-report.json"
  fi
fi
build head "$head"
printf 'base: %s\nhead: %s\n' "$base" "$head" > "$out/commits.txt"
"$KIT/scripts/zero-diff.py" compare "$out/base.json" "$out/head.json" > "$out/report.json" ||
  die "linux-arm output changed between $base and $head; see $out/report.json"
echo "PASS linux-arm native output of $head matches $base"
