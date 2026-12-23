#!/usr/bin/env bash
# Runs the ARMv6 dev image with this repository bind-mounted. Compatible with the
# bash 3.2 that ships with macOS.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
case "$(uname -m)" in
  arm64|aarch64) default=arm64;;
  x86_64|amd64) default=amd64;;
  *) echo "Unsupported host" >&2; exit 2;;
esac
# A Rosetta shell on Apple Silicon reports x86_64, but an emulated amd64 container is
# not a substitute for the arm64 host.
if [ "$default" = amd64 ] && [ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" = 1 ]; then
  default=arm64
fi
ARCH="${BUILD_ARCH:-$default}"
case "$ARCH" in amd64|arm64) ;; *) echo "BUILD_ARCH must be amd64 or arm64" >&2; exit 2;; esac
IMAGE="${ARMV6_IMAGE:-armv6-nativeaot:dev-$ARCH}"
VOLUME="${ARMV6_VOLUME:-armv6-nativeaot-$ARCH}"
PLATFORM="linux/$ARCH"
usage() {
  cat <<USAGE
Usage: $0 image | shell | run COMMAND [ARGS...] | info
  Platform:   $PLATFORM (override with BUILD_ARCH=amd64|arm64)
  Repository: $REPO at /work/runtime; $HERE at /kit (read-only)
  State:      Docker volumes $VOLUME-{work,artifacts,dotnet}, or directories
              under ARMV6_HOST_WORK when it is set
  ARMV6_EXCHANGE:    host directory to mount at /exchange
  ARMV6_DOCKER_ARGS: extra 'docker run' arguments
USAGE
}
command -v docker >/dev/null || { echo "Install Docker Desktop (macOS) or Docker Engine with buildx (Linux)." >&2; exit 127; }
case "${1:-}" in
  image)
    docker buildx build --platform "$PLATFORM" --load -t "$IMAGE" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE:-ubuntu:24.04}" "$HERE"
    ;;
  shell|run)
    action="$1"; shift
    # Build output must live on a case-sensitive Linux file system and must not mix
    # with a build of the same checkout on the host.
    if [ -n "${ARMV6_HOST_WORK:-}" ]; then
      mkdir -p "$ARMV6_HOST_WORK/work" "$ARMV6_HOST_WORK/artifacts" "$ARMV6_HOST_WORK/dotnet"
      args=(--mount "type=bind,source=$ARMV6_HOST_WORK/work,target=/work"
        --mount "type=bind,source=$ARMV6_HOST_WORK/artifacts,target=/work/runtime/artifacts"
        --mount "type=bind,source=$ARMV6_HOST_WORK/dotnet,target=/work/runtime/.dotnet")
    else
      args=(--mount "type=volume,source=$VOLUME-work,target=/work"
        --mount "type=volume,source=$VOLUME-artifacts,target=/work/runtime/artifacts"
        --mount "type=volume,source=$VOLUME-dotnet,target=/work/runtime/.dotnet")
    fi
    args+=(--rm --platform "$PLATFORM" --init
      --mount "type=bind,source=$REPO,target=/work/runtime"
      --mount "type=bind,source=$HERE,target=/kit,readonly")
    if [ -n "${ARMV6_EXCHANGE:-}" ]; then
      mkdir -p "$ARMV6_EXCHANGE"
      args+=(--mount "type=bind,source=$ARMV6_EXCHANGE,target=/exchange")
    fi
    if [ -n "${ARMV6_DOCKER_ARGS:-}" ]; then
      read -r -a extra <<< "$ARMV6_DOCKER_ARGS"
      [ "${#extra[@]}" -eq 0 ] || args+=("${extra[@]}")
    fi
    if [ "$action" = shell ]; then
      args+=(-it)
      set -- bash
    elif [ "$#" -eq 0 ]; then
      usage; exit 2
    fi
    docker run "${args[@]}" "$IMAGE" bash -c 'mkdir -p /work/home /work/nuget /work/logs /work/sysroots; exec "$@"' bash "$@"
    ;;
  info)
    docker image inspect "$IMAGE" --format '{{.Os}}/{{.Architecture}} {{.Id}}'
    if [ -n "${ARMV6_HOST_WORK:-}" ]; then
      printf 'State: %s/{work,artifacts,dotnet}\n' "$ARMV6_HOST_WORK"
    else
      printf 'State: Docker volumes %s-{work,artifacts,dotnet}\n' "$VOLUME"
    fi
    ;;
  *) usage; exit 2;;
esac
