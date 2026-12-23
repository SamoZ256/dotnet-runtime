#!/usr/bin/env bash
# Host entry point: macOS (Bash 3.2 OK) or Linux.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "$(uname -m)" in
  arm64|aarch64) default=arm64;;
  x86_64|amd64) default=amd64;;
  *) echo "Unsupported host" >&2; exit 2;;
esac
ARCH="${BUILD_ARCH:-$default}"
case "$ARCH" in amd64|arm64) ;; *) echo "BUILD_ARCH must be amd64 or arm64" >&2; exit 2;; esac
IMAGE="${ARMV6_IMAGE:-armv6-nativeaot:dev-$ARCH}"
VOLUME="${ARMV6_VOLUME:-armv6-nativeaot-work-$ARCH}"
PLATFORM="linux/$ARCH"
usage() {
  cat <<USAGE
Usage: $0 image | shell | run COMMAND [ARGS...] | info
  default: native $PLATFORM; BUILD_ARCH=amd64 overrides platform
  work: Docker volume $VOLUME (persistent Linux filesystem)
  inputs/exports: $HERE/exchange
USAGE
}
command -v docker >/dev/null || { echo "Install Docker Desktop (Mac) or Docker Engine + buildx (Linux)." >&2; exit 127; }
case "${1:-}" in
  image)
    docker buildx build --platform "$PLATFORM" --load -t "$IMAGE" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE:-ubuntu:24.04}" "$HERE"
    ;;
  shell|run)
    action="$1"; shift
    mkdir -p "$HERE/exchange"
    args=(--rm --platform "$PLATFORM" --init
      --mount "type=volume,source=$VOLUME,target=/work"
      --mount "type=bind,source=$HERE,target=/kit,readonly"
      --mount "type=bind,source=$HERE/exchange,target=/exchange")
    if [ "$action" = shell ]; then
      args+=(-it)
      set -- bash
    elif [ "$#" -eq 0 ]; then usage; exit 2
    fi
    docker run "${args[@]}" "$IMAGE" bash -c 'mkdir -p /work/home /work/nuget /work/logs /work/sysroots; exec "$@"' bash "$@"
    ;;
  info)
    docker image inspect "$IMAGE" --format '{{.Os}}/{{.Architecture}} {{.Id}}'
    printf 'Volume: %s\n' "$VOLUME"
    ;;
  *) usage; exit 2;;
esac
