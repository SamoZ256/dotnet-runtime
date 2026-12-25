#!/usr/bin/env bash
# Imports a trusted ARM32 Linux userspace as a sysroot without mounting, chroot or a
# privileged container. The source is either a tar archive or a raw disk image whose
# first Linux partition holds the root filesystem (for example a Raspberry Pi OS image).
set -euo pipefail
source "$(dirname "$0")/common.sh"
usage="Usage: [SYSROOT_NAME=name] import-sysroot.sh [--root PREFIX] KIND ARCHIVE|IMAGE.img[.xz] SHA256
  KIND           armv6 (build sysroot), armv6-base (ARMv6 userspace) or armv7; see check_rootfs
  --root PREFIX  import only PREFIX from the archive (e.g. crossrootfs/arm) and treat it
                 as the root when rewriting absolute symlinks"
prefix=
if [[ "${1:-}" == --root ]]; then
  prefix="${2:?$usage}"; prefix="${prefix#/}"; prefix="${prefix%/}"
  shift 2
fi
[[ $# -eq 3 ]] || die "$usage"
kind="$1"; source_file="$2"; expected="$3"
[[ "$kind" == armv6 || "$kind" == armv6-base || "$kind" == armv7 ]] || die "Unknown sysroot kind: $kind"
[[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || die "Expected SHA256 required"
dest="$WORK/sysroots/${SYSROOT_NAME:-$kind}"
[[ ! -e "$dest" ]] || die "$dest exists; move it away to import a new sysroot"
actual="$(sha256sum "$source_file" | cut -d' ' -f1)"
[[ "${expected,,}" == "$actual" ]] || die "Checksum mismatch: got $actual"
tmp="$(mktemp -d "$WORK/sysroots/.import-$kind.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
root="$tmp/root"
mkdir "$root"

case "$source_file" in
  *.img|*.img.xz)
    # A sysroot needs the libraries, headers, loader configuration and the package list.
    extract_image_root "$source_file" "$tmp" "$root" /usr /lib /bin /sbin /etc /var/lib/dpkg/status
    ;;
  *)
    strip=()
    if [[ -n "$prefix" ]]; then
      IFS=/ read -r -a parts <<<"$prefix"
      strip=(--strip-components="${#parts[@]}" "$prefix")
    fi
    tar --extract --file "$source_file" --directory "$root" --no-same-owner "${strip[@]}"
    ;;
esac

"$KIT/scripts/fix-symlinks.py" "$root" "$prefix"
check_rootfs "$root" "$kind"
printf '%s  %s\n' "$actual" "$(basename "$source_file")" > "$root/.sysroot-source"
mv "$root" "$dest"
echo "Imported $dest"
