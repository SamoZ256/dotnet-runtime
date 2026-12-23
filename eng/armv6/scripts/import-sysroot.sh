#!/usr/bin/env bash
# Imports a trusted ARM32 Linux userspace as a sysroot without mounting, chroot or a
# privileged container. The source is either a tar archive or a raw disk image whose
# first Linux partition holds the root filesystem (for example a Raspberry Pi OS image).
set -euo pipefail
source "$(dirname "$0")/common.sh"
usage="Usage: [SYSROOT_NAME=name] import-sysroot.sh [--root PREFIX] armv6|armv7 ARCHIVE|IMAGE.img[.xz] SHA256
  --root PREFIX  import only PREFIX from the archive (e.g. crossrootfs/arm) and treat it
                 as the root when rewriting absolute symlinks"
prefix=
if [[ "${1:-}" == --root ]]; then
  prefix="${2:?$usage}"; prefix="${prefix#/}"; prefix="${prefix%/}"
  shift 2
fi
[[ $# -eq 3 ]] || die "$usage"
kind="$1"; source_file="$2"; expected="$3"
[[ "$kind" == armv6 || "$kind" == armv7 ]] || die "Unknown sysroot kind: $kind"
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
    image="$source_file"
    if [[ "$image" == *.xz ]]; then
      xz -dc "$image" > "$tmp/disk.img"
      image="$tmp/disk.img"
    fi
    read -r start size sector < <(sfdisk -J "$image" | python3 -I -c '
import json, sys
table = json.load(sys.stdin)["partitiontable"]
linux = ("83", "0FC63DAF-8483-4772-8E79-3D69D8477DE4")
part = next(p for p in table["partitions"] if p["type"].upper() in linux)
print(part["start"], part["size"], table.get("sectorsize", 512))')
    dd if="$image" of="$tmp/rootfs.img" bs="$sector" skip="$start" count="$size" status=none
    # A sysroot needs the libraries, headers, loader configuration and the package list.
    for entry in usr lib bin sbin etc; do
      debugfs -R "rdump /$entry $root" "$tmp/rootfs.img"
    done
    mkdir -p "$root/var/lib/dpkg"
    debugfs -R "dump /var/lib/dpkg/status $root/var/lib/dpkg/status" "$tmp/rootfs.img"
    rm -f "$tmp/rootfs.img" "$tmp/disk.img"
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

# Absolute symlinks must resolve inside the sysroot, not on the host.
python3 -I - "$root" "$prefix" <<'PY'
import os, sys
root, prefix = sys.argv[1], sys.argv[2]
escaping, dangling = [], 0
for folder, dirs, files in os.walk(root):
    for name in dirs + files:
        path = os.path.join(folder, name)
        if not os.path.islink(path):
            continue
        link = os.readlink(path)
        if prefix and (link == "/" + prefix or link.startswith("/" + prefix + "/")):
            link = link[len(prefix) + 1:] or "/"
        if link.startswith("/"):
            link = os.path.relpath(os.path.join(root, link.lstrip("/")), folder)
            os.unlink(path)
            os.symlink(link, path)
        target = os.path.normpath(os.path.join(os.path.relpath(folder, root), link))
        if target == ".." or target.startswith("../"):
            escaping.append(f"{os.path.relpath(path, root)} -> {link}")
        elif not os.path.exists(path):
            dangling += 1
if escaping:
    sys.exit("Symlinks escaping the sysroot:\n" + "\n".join(escaping))
print(f"Dangling symlinks: {dangling}")
PY

check_rootfs "$root" "$kind"
printf '%s  %s\n' "$actual" "$(basename "$source_file")" > "$root/.sysroot-source"
mv "$root" "$dest"
echo "Imported $dest"
