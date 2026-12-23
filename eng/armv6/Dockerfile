# syntax=docker/dockerfile:1
# Initial dev image; freeze BASE_IMAGE digest and apt versions after M0.
ARG BASE_IMAGE=ubuntu:24.04
FROM ${BASE_IMAGE}
ARG TARGETARCH
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash build-essential clang clang-18 llvm llvm-18 lld lld-18 cmake ninja-build \
    git curl ca-certificates python3 pkg-config gettext file unzip zip rsync \
    libicu-dev libssl-dev zlib1g-dev libkrb5-dev liblttng-ust-dev libunwind-dev \
    libnuma-dev libcurl4-openssl-dev libxml2-dev libedit-dev libncurses-dev \
    qemu-user gdb-multiarch binutils-arm-linux-gnueabihf \
    && rm -rf /var/lib/apt/lists/*
RUN case "$TARGETARCH" in amd64|arm64) ;; *) echo "Unsupported image: $TARGETARCH"; exit 1;; esac
ENV HOME=/work/home DOTNET_CLI_HOME=/work/home NUGET_PACKAGES=/work/nuget \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
WORKDIR /work
# Source kit is mounted read-only by dev.sh; repo resides in Linux volume.
CMD ["bash"]
