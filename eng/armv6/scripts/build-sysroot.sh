#!/usr/bin/env bash
# Builds the ARMv6 build sysroot from the inputs in eng/armv6/sysroot: the pinned
# Raspberry Pi OS image, trimmed to the packages in bookworm.packages, plus the -dev
# packages of bookworm-dev.lock. The same inputs give a byte-identical tarball.
#
#   build-sysroot.sh OUTDIR
#       writes OUTDIR/sysroot.tar.gz (the sysroot under crossrootfs/armv6) and
#       OUTDIR/sysroot.manifest
#   build-sysroot.sh --extract-image DIR
#       only extracts the image's root file system and dpkg database, the input of
#       resolve-dev-debs.py
#
# Packages are cached in $WORK/downloads/debs.
set -euo pipefail
source "$(dirname "$0")/common.sh"
usage="Usage: build-sysroot.sh OUTDIR | --extract-image DIR"
extract_only=
if [[ "${1:-}" == --extract-image ]]; then
  extract_only=1
  shift
fi
[[ $# -eq 1 ]] || die "$usage"
out="$1"
[[ -z "$extract_only" || ! -e "$out" ]] || die "$out exists"
inputs="$KIT/sysroot"
source "$inputs/bookworm.image"
lock="$inputs/bookworm-dev.lock"
packages="$inputs/bookworm.packages"
# Modes of the directories and files this script creates end up in the tarball.
umask 022

tmp="$(mktemp -d "$WORK/.sysroot-build.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
image="$WORK/downloads/$(basename "$IMAGE_URL")"
fetch_raspios_image "$IMAGE_URL" "$IMAGE_SHA256" "$image"
if [[ -n "$extract_only" ]]; then
  extract_image_root "$image" "$tmp" "$out" /usr /lib /bin /sbin /etc /var/lib/dpkg
  echo "Extracted $image to $out"
  exit 0
fi

[[ "$(basename "$IMAGE_URL")" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})- ]] || die "No date in $IMAGE_URL"
tag="bookworm-${BASH_REMATCH[1]}-$(cat "$lock" "$packages" | sha256sum | cut -c1-12)"
extract_image_root "$image" "$tmp" "$tmp/image" /usr /lib /bin /sbin /etc /var/lib/dpkg
root="$tmp/crossrootfs/armv6"
"$KIT/scripts/sysroot-tree.py" keep "$tmp/image" "$packages" "$root"
rm -rf "$tmp/image"

debs="$WORK/downloads/debs"
mkdir -p "$debs"
while IFS=$'\t' read -r _ _ archive filename size sha; do
  deb="$debs/$(basename "$filename")"
  # The SHA-256 pins the content, so any mirror the archive redirects to is acceptable.
  download "$archive/$filename" "$deb" "$sha" --no-progress-meter
  [[ "$(stat -c %s "$deb")" == "$size" ]] || die "Unexpected size of $deb"
  dpkg-deb --field "$deb" > "$tmp/control"
  dpkg-deb --extract "$deb" "$tmp/deb"
  "$KIT/scripts/sysroot-tree.py" overlay "$root" "$tmp/deb" "$tmp/control"
  rm -rf "$tmp/deb"
done < <(tail -n +2 "$lock")

# Links such as libcom_err.so -> /lib/... would otherwise resolve on the host.
"$KIT/scripts/fix-symlinks.py" "$root"
check_rootfs "$root" armv6

mkdir -p "$out"
tar --create --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --format=gnu --no-acls --no-xattrs \
  --directory "$tmp" crossrootfs | gzip -n -9 > "$tmp/sysroot.tar.gz"
{
  echo "tag: $tag"
  echo "image: $IMAGE_URL"
  echo "image-sha256: $IMAGE_SHA256"
  echo "lock-sha256: $(sha256sum "$lock" | cut -d' ' -f1)"
  echo "packages-sha256: $(sha256sum "$packages" | cut -d' ' -f1)"
  echo "packages: $(dpkg-query --admindir="$root/var/lib/dpkg" --show | wc -l)"
  echo "files: $(find "$root" -type f | wc -l)"
  echo "file-bytes: $(find "$root" -type f -printf '%s\n' | awk '{ total += $1 } END { print total }')"
  echo "tarball-sha256: $(sha256sum "$tmp/sysroot.tar.gz" | cut -d' ' -f1)"
  echo "tarball-size: $(stat -c %s "$tmp/sysroot.tar.gz")"
} > "$tmp/sysroot.manifest"
mv "$tmp/sysroot.tar.gz" "$tmp/sysroot.manifest" "$out/"
cat "$out/sysroot.manifest"
