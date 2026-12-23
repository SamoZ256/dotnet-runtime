#!/usr/bin/env bash
# Downloads, verifies and imports a pinned sysroot into $WORK/sysroots/<name>:
#   armv7         linux-arm rootfs of the official build image (Ubuntu 22.04, ARMv7)
#   armv6         Raspberry Pi OS Lite (Legacy, 32-bit) Bookworm: the oldest Raspberry
#                 Pi OS with the glibc 2.34 time64 interfaces that ARM32 .NET requires
#   armv6-trixie  Raspberry Pi OS Lite (32-bit) Trixie
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -eq 1 ]] || die "Usage: fetch-sysroot.sh armv7|armv6|armv6-trixie"
name="$1"
downloads="$WORK/downloads"
mkdir -p "$downloads"

download() {
  local url="$1" file="$2" sha="${3:-}"
  if [[ -n "$sha" && -f "$file" ]] && echo "$sha  $file" | sha256sum --check --status; then
    return
  fi
  curl -fL --retry 3 --retry-delay 5 -o "$file.part" "$url"
  mv "$file.part" "$file"
  [[ -z "$sha" ]] || echo "$sha  $file" | sha256sum --check --quiet || die "Checksum mismatch for $url"
}

imported() {
  local source="$WORK/sysroots/$name/.sysroot-source"
  [[ -f "$source" ]] && grep -q "^$1 " "$source" && echo "Using existing $WORK/sysroots/$name"
}

case "$name" in
  armv7)
    # Final layer (COPY /crossrootfs/arm) of the linux_arm build image pinned in
    # eng/pipelines/common/templates/pipeline-with-resources.yml:
    # mcr.microsoft.com/dotnet-buildtools/prereqs:azurelinux-4.0-net12.0-cross-arm@sha256:021e3b18b6c021fff47589f74c8c03547ba80314f33750dfa98a39004bec8e7a
    layer=eb65e4bbc7699678e3781cd33059ca4503fcce7ce86c1c89383b0c6777b9c87b
    imported "$layer" && exit 0
    file="$downloads/crossrootfs-arm-$layer.tar.gz"
    download "https://mcr.microsoft.com/v2/dotnet-buildtools/prereqs/blobs/sha256:$layer" "$file" "$layer"
    SYSROOT_NAME="$name" "$KIT/scripts/import-sysroot.sh" --root crossrootfs/arm armv7 "$file" "$layer"
    ;;
  armv6|armv6-trixie)
    if [[ "$name" == armv6 ]]; then
      url=https://downloads.raspberrypi.com/raspios_oldstable_lite_armhf/images/raspios_oldstable_lite_armhf-2026-12-20/2026-12-20-raspios-bookworm-armhf-lite.img.xz
      sha=5219cb99f15d379618576af7b8b71ab19e3825ceb952e8357d8ebecacc381fc6
    else
      url=https://downloads.raspberrypi.com/raspios_lite_armhf/images/raspios_lite_armhf-2026-12-22/2026-12-22-raspios-trixie-armhf-lite.img.xz
      sha=d9ead21a4e8d4109a37811b0a84594fc3c0dc095805943cc6a958d0da79a6dee
    fi
    imported "$sha" && exit 0
    file="$downloads/$(basename "$url")"
    download "$url" "$file" "$sha"
    download "$url.sig" "$file.sig"
    # Raspberry Pi Downloads Signing Key F4AADD86C4687D69AE04543E796C114AD12B2292
    keyring="$(mktemp)"
    trap 'rm -f "$keyring"' EXIT
    gpg --dearmor < "$KIT/keys/raspberrypi-downloads.asc" > "$keyring"
    gpgv --keyring "$keyring" "$file.sig" "$file"
    SYSROOT_NAME="$name" "$KIT/scripts/import-sysroot.sh" armv6 "$file" "$sha"
    ;;
  *) die "Unknown sysroot: $name";;
esac
