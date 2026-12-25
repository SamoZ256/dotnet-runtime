#!/usr/bin/env bash
# Downloads, verifies and imports a pinned sysroot into $WORK/sysroots/<name>:
#   armv7         linux-arm rootfs of the official build image (Ubuntu 22.04, ARMv7)
#   armv6         the ARMv6 build sysroot pinned in eng/armv6/sysroot/bookworm.image:
#                 Raspberry Pi OS Lite (Legacy, 32-bit) Bookworm, the oldest Raspberry Pi
#                 OS with the glibc 2.34 time64 interfaces that ARM32 .NET requires, with
#                 the development files the native build needs. Built with
#                 build-sysroot.sh until a published copy is pinned.
#   armv6-trixie  Raspberry Pi OS Lite (32-bit) Trixie
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -eq 1 ]] || die "Usage: fetch-sysroot.sh armv7|armv6|armv6-trixie"
name="$1"
downloads="$WORK/downloads"
mkdir -p "$downloads"

imported() {
  local source="$WORK/sysroots/$name/.sysroot-source"
  [[ -f "$source" ]] && grep -q "^$1 " "$source" && echo "Using existing $WORK/sysroots/$name"
}

# Downloads a blob of a public GHCR repository with an anonymous pull token.
ghcr_blob() {
  local repository="$1" digest="$2" file="$3" token
  if [[ -f "$file" ]] && echo "$digest  $file" | sha256sum --check --status; then
    return
  fi
  token="$(curl -fsS "https://ghcr.io/token?scope=repository:$repository:pull" |
    python3 -I -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
  download "https://ghcr.io/v2/$repository/blobs/sha256:$digest" "$file" "$digest" --oauth2-bearer "$token"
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
  armv6)
    source "$KIT/sysroot/bookworm.image"
    if [[ -n "$SYSROOT_LAYER" ]]; then
      imported "$SYSROOT_LAYER" && exit 0
      file="$downloads/armv6-sysroot-$SYSROOT_LAYER.tar.gz"
      ghcr_blob "${SYSROOT_REPOSITORY#ghcr.io/}" "$SYSROOT_LAYER" "$file"
      sha="$SYSROOT_LAYER"
    else
      "$KIT/scripts/build-sysroot.sh" "$WORK/sysroot-build"
      file="$WORK/sysroot-build/sysroot.tar.gz"
      sha="$(sha256sum "$file" | cut -d' ' -f1)"
      imported "$sha" && exit 0
    fi
    SYSROOT_NAME="$name" "$KIT/scripts/import-sysroot.sh" --root crossrootfs/armv6 armv6 "$file" "$sha"
    ;;
  armv6-trixie)
    url=https://downloads.raspberrypi.com/raspios_lite_armhf/images/raspios_lite_armhf-2026-12-22/2026-12-22-raspios-trixie-armhf-lite.img.xz
    sha=d9ead21a4e8d4109a37811b0a84594fc3c0dc095805943cc6a958d0da79a6dee
    imported "$sha" && exit 0
    file="$downloads/$(basename "$url")"
    fetch_raspios_image "$url" "$sha" "$file"
    SYSROOT_NAME="$name" "$KIT/scripts/import-sysroot.sh" armv6-base "$file" "$sha"
    ;;
  *) die "Unknown sysroot: $name";;
esac
