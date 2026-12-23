#!/usr/bin/env bash
# Only import trusted OS images/archives. No mount, chroot or privileged Docker.
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -eq 3 ]] || die "Usage: import-sysroot.sh armv6|armv7 archive.tar[.gz|.xz] expected_sha256"
kind="$1"; archive="$2"; expected="$3"
[[ "$kind" == armv6 || "$kind" == armv7 ]] || die "Unknown target"
[[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || die "Expected SHA256 required"
dest="$WORK/sysroots/$kind"
[[ ! -e "$dest" ]] || die "$dest exists; use a fresh volume or explicitly move previous rootfs"
actual="$(sha256sum "$archive" | cut -d' ' -f1)"
[[ "${expected,,}" == "$actual" ]] || die "Checksum mismatch"
tmp="$(mktemp -d "$WORK/sysroots/.import-$kind.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
tar --extract --file "$archive" --directory "$tmp" --no-same-owner --no-same-permissions
# Absolute target symlinks must resolve inside sysroot, not host.
python3 - "$tmp" <<'PY'
import os, sys
from pathlib import Path
root = Path(sys.argv[1])
for folder, dirs, files in os.walk(root, followlinks=False):
    for name in dirs + files:
        p = Path(folder) / name
        if p.is_symlink():
            link = os.readlink(p)
            if link.startswith('/'):
                rel = os.path.relpath(root / link.lstrip('/'), p.parent)
                p.unlink()
                p.symlink_to(rel)
PY
check_rootfs "$tmp"
printf '%s  %s\n' "$actual" "$(basename "$archive")" > "$tmp/.armv6-starter-source.sha256"
mv "$tmp" "$dest"
trap - EXIT
echo "Imported $dest (ABI/ISA not yet certified)"
