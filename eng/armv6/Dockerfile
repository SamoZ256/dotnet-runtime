ARG BASE_IMAGE=ubuntu:24.04
FROM ${BASE_IMAGE}
ARG TARGETARCH
ENV DEBIAN_FRONTEND=noninteractive
RUN case "$TARGETARCH" in amd64|arm64) ;; *) echo "Unsupported image: $TARGETARCH"; exit 1;; esac
# Build prerequisites from docs/workflow/requirements/linux-requirements.md, then the
# ARM32 cross/emulation tools and what is needed to extract and verify OS images.
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential clang lld lldb llvm cmake ninja-build cpio curl git \
    libicu-dev libkrb5-dev liblttng-ust-dev libssl-dev python-is-python3 pigz \
    ca-certificates file locales tzdata unzip \
    qemu-user gdb-multiarch binutils-arm-linux-gnueabihf \
    e2fsprogs fdisk gnupg gpgv xz-utils zstd \
    && rm -rf /var/lib/apt/lists/* \
    && localedef -i en_US -c -f UTF-8 -A /usr/share/locale/locale.alias en_US.UTF-8
# The repository is bind-mounted and owned by a different user than root.
RUN git config --system --add safe.directory '*'
ENV LANG=en_US.UTF-8 HOME=/work/home DOTNET_CLI_HOME=/work/home NUGET_PACKAGES=/work/nuget \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
WORKDIR /work
CMD ["bash"]
