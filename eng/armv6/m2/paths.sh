#!/usr/bin/env bash
# Source only, after scripts/common.sh. Locations shared by the M2 scripts.
#
# The linux-arm ILC, NativeAOT SDK and framework come from 'build-runtime.sh armv7'
# (Release) unless M2_LINUX_ARM_BIN names another artifacts/bin directory. ILC loads the
# JIT under test with --jitpath; it is never the one ILC was built with.
M2="${M2_WORK:-$WORK/m2}"
M2_CORPUS="$M2/corpus"
LINUX_ARM_BIN="${M2_LINUX_ARM_BIN:-$REPO/artifacts/bin}"
ILC="$LINUX_ARM_BIN/coreclr/linux.arm.Release/$(host_arch)/ilc/ilc"
AOTSDK="$LINUX_ARM_BIN/coreclr/linux.arm.Release/aotsdk"
DOTNET="$REPO/.dotnet/dotnet"

linux_arm_framework() {
  local dirs=("$LINUX_ARM_BIN"/microsoft.netcore.app.runtime.linux-arm/Release/runtimes/linux-arm/lib/net*)
  [[ -f "${dirs[0]}/System.Runtime.dll" ]] || die "No linux-arm framework under $LINUX_ARM_BIN; run build-runtime.sh armv7"
  echo "${dirs[0]}"
}

csc() {
  local compilers=("$REPO"/.dotnet/sdk/*/Roslyn/bincore/csc.dll)
  [[ -f "${compilers[0]}" ]] || die "No C# compiler under $REPO/.dotnet; run eng/common/dotnet.sh"
  "$DOTNET" exec "${compilers[0]}" -nologo -deterministic "$@"
}
