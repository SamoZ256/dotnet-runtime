#!/usr/bin/env bash
# Baseline (M0) steps, run inside the dev container:
#
#   m0.sh STEP...   run the steps in order; a failing step does not stop the others
#   m0.sh --list    list the steps
#
# Each step logs to $WORK/logs/m0/STEP.log and appends its outcome to
# $WORK/logs/m0/results.jsonl. The exit status is non-zero if any step failed.
set -uo pipefail
source "$(dirname "$0")/../scripts/common.sh"
M0="$WORK/m0"
M0_LOGS="$LOGS/m0"
mkdir -p "$M0" "$M0_LOGS"

# Failures that only occur in this environment, not in upstream CI for the same commit.
# The container runs as root, so creating a directory in / succeeds.
KNOWN_AS_ROOT=CreateSubdirectory_RootDriveSubfolder_ThrowsUnauthorizedAccessException_Linux
# qemu-user without binfmt cannot start the ARM32 child process this test launches.
KNOWN_UNDER_QEMU=AggregateExecutableLibrary/AggregateLibrary
# These tests corrupt a named mutex's shared memory file and expect opening it to fail;
# under qemu-arm the runtime does not see the modified file.
KNOWN_LIBS_UNDER_QEMU=(
  MutexTests.NamedMutex_InvalidSharedMemoryHeaderKind
  MutexTests.NamedMutex_InvalidSharedMemoryHeaderVersion
  MutexTests.NamedMutex_SharedMemoryFileAlreadyOpen
  MutexTests.NamedMutex_TooSmallSharedMemoryFile
)

expected_host_smoke() {
  # Results reported by upstream PR CI (build 1745753) for the nativeaot tree.
  case "$(host_arch)" in x64) echo 29;; arm64) echo 24;; esac
}

hello_project() {
  local dir="$M0/${1:-hello}"
  if [[ ! -f "$dir/hello.csproj" ]]; then
    mkdir -p "$dir"
    (cd "$dir" && "$REPO/dotnet.sh" new console --force --name hello --output .) >&2
    # The SDK restores the ILCompiler packs even when the live build is used instead.
    cat > "$dir/NuGet.config" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="dotnet12" value="https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet12/nuget/v3/index.json" />
    <add key="dotnet-public" value="https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-public/nuget/v3/index.json" />
  </packageSources>
</configuration>
XML
  fi
  echo "$dir"
}

# Publishes a project with NativeAOT using the compiler and runtime built in this
# repository rather than the packages the SDK would pick.
publish_live() {
  local rid="$1" config="$2" project="$3" out="$4"; shift 4
  local bin="$REPO/artifacts/bin/coreclr/linux.${rid#linux-}.$config"
  local fx="$REPO/artifacts/bin/microsoft.netcore.app.runtime.$rid/Release/runtimes/$rid"
  local tfm
  tfm="$(ls "$fx/lib")"
  "$REPO/dotnet.sh" publish "$project" -c Release -r "$rid" -o "$out" -p:PublishAot=true \
    -p:IlcToolsPath="$bin/$(host_arch)/ilc/" -p:IlcSdkPath="$bin/aotsdk/" \
    -p:IlcFrameworkPath="$fx/lib/$tfm/" -p:IlcFrameworkNativePath="$fx/native/" \
    -p:IlcBuildTasksPath="$bin/ilc-published/netstandard/ILCompiler.Build.Tasks.dll" \
    -p:ILCompilerTargetsPath="$bin/build/Microsoft.DotNet.ILCompiler.SingleEntry.targets" \
    -p:_IlcReferencedAsPackage=false "$@"
}

expect_sigill() {
  local log="$1"; shift
  local rc=0
  "$@" > "$log" 2>&1 || rc=$?
  [[ "$rc" -eq 132 ]] && grep -q 'uncaught target signal 4' "$log" || die "Expected SIGILL, got exit status $rc; see $log"
}

# Prints where an ARM32 executable stops with SIGILL under the current QEMU profile, so
# that the signal can be attributed to code in the executable rather than to libc or
# the startup objects.
sigill_site() {
  local exe="$1" socket qemu
  socket="$(mktemp -u "$WORK/.gdb.XXXXXX")"
  qemu-arm -g "$socket" "$exe" > /dev/null 2>&1 &
  qemu=$!
  for _ in $(seq 50); do [[ -S "$socket" ]] && break; sleep 0.1; done
  gdb-multiarch -batch -nx -ex "set sysroot $QEMU_LD_PREFIX" -ex "target remote $socket" \
    -ex continue -ex 'x/i $pc' -ex 'p/x $pc' -ex 'info sharedlibrary' "$exe" 2>&1 |
    grep -E 'SIGILL|^=>|^\$1 = |^0x[0-9a-f]+ +0x[0-9a-f]+ ' || true
  kill "$qemu" 2> /dev/null || true
  wait "$qemu" 2> /dev/null || true
  rm -f "$socket"
}

# The function named in gdb's disassembly of the faulting instruction.
sigill_function() {
  sed -nE 's/^=> 0x[0-9a-f]+ <([^+>]+)(\+[0-9]+)?>:.*/\1/p' "$1" | head -1
}

# True if the faulting address is outside every shared library, i.e. in the executable.
# Symbols cannot be used for this: NativeAOT links with --discard-all.
in_executable() {
  python3 -I - "$1" <<'PY'
import re
import sys
text = open(sys.argv[1]).read()
pc = re.search(r"^\$1 = (0x[0-9a-f]+)$", text, re.M)
libraries = re.findall(r"^(0x[0-9a-f]+) +(0x[0-9a-f]+) ", text, re.M)
sys.exit(0 if pc and not any(int(lo, 16) <= int(pc.group(1), 16) < int(hi, 16) for lo, hi in libraries) else 1)
PY
}

max_glibc() {
  arm-linux-gnueabihf-readelf -V "$1" | grep -oE 'GLIBC_2\.[0-9]+' | sort -t. -k2,2n -u | tail -1
}

step_mock_check() { "$KIT/validation/mock-check.sh"; }
step_doctor() { "$KIT/scripts/doctor.sh"; }
step_qemu_smoke() { "$KIT/scripts/qemu-smoke.sh"; }
step_sysroot_armv7() { "$KIT/scripts/fetch-sysroot.sh" armv7; }
step_sysroot_armv6() { "$KIT/scripts/fetch-sysroot.sh" armv6; }
step_sysroot_armv6_trixie() { "$KIT/scripts/fetch-sysroot.sh" armv6-trixie; }
step_build_host_checked() { CONFIG=Checked "$KIT/scripts/build-runtime.sh" host; }
step_build_host_release() { CONFIG=Release "$KIT/scripts/build-runtime.sh" host; }
step_build_arm_checked() { CONFIG=Checked "$KIT/scripts/build-runtime.sh" armv7; }
step_build_arm_release() { CONFIG=Release "$KIT/scripts/build-runtime.sh" armv7; }
step_tests_host_checked() { CONFIG=Checked "$KIT/scripts/upstream-tests.sh" host smoke --expect "$(expected_host_smoke)"; }
step_tests_host_release() { CONFIG=Release "$KIT/scripts/upstream-tests.sh" host smoke --expect "$(expected_host_smoke)"; }
# Matches the 'nativeaot' work item of the upstream linux-arm Pri1 run (Helix 74f9ac79).
step_tests_arm() {
  CONFIG=Checked ARM_PROFILE=armv7 "$KIT/scripts/upstream-tests.sh" arm smoke-pri1 --expect 23 \
    --known-failure "$KNOWN_UNDER_QEMU"
}

step_hello_host() {
  local rid out
  rid="$(host_rid)"
  out="$M0/hello-$rid"
  publish_live "$rid" Release "$(hello_project)" "$out"
  "$out/hello" | tee "$out.log"
  grep -Fxq 'Hello, World!' "$out.log"
}

step_hello_arm() {
  local out="$M0/hello-arm"
  export ROOTFS_DIR="$WORK/sysroots/armv7"
  publish_live linux-arm Release "$(hello_project)" "$out" \
    -p:SysRoot="$ROOTFS_DIR" -p:LinkerFlavor=lld -p:InvariantGlobalization=true
  arm-linux-gnueabihf-readelf -h -A "$out/hello"
  ARM_PROFILE=armv7 "$KIT/scripts/qemu-run.sh" "$out/hello" | tee "$out.log"
  grep -Fxq 'Hello, World!' "$out.log"
}

step_libs_host() {
  local marker rc=0
  marker="$(mktemp "$WORK/.libs.XXXXXX")"
  cd "$REPO"
  unset ROOTFS_DIR
  ./build.sh clr.aot+host.native+libs+libs.tests -rc Release -lc Release /p:TestNativeAot=true \
    /p:RunSmokeTestsOnly=true /p:IlcUseServerGc=false /p:RunAnalyzers=false -test || rc=$?
  echo "build.sh exit code: $rc"
  "$KIT/scripts/test-results.py" --newer "$marker" --expect-files 12 --allow-empty \
    --known-failure "$KNOWN_AS_ROOT" artifacts/bin
}

# Builds the libraries smoke tests for linux-arm and runs each test executable through
# its generated RunTests.sh, with the executable started under qemu-arm.
step_libs_arm() {
  local marker script dir exe rc
  marker="$(mktemp "$WORK/.libs.XXXXXX")"
  cd "$REPO"
  export ROOTFS_DIR="$WORK/sysroots/armv7"
  check_rootfs "$ROOTFS_DIR" armv7
  # ArchiveTests generates RunTests.sh without running the tests, which -test would do natively.
  ./build.sh clr.aot+host.native+libs+libs.tests -a arm --cross -rc Release -lc Release /p:TestNativeAot=true \
    /p:RunSmokeTestsOnly=true /p:ArchiveTests=true /p:IlcUseServerGc=false /p:RunAnalyzers=false
  qemu_profile armv7
  ulimit -c 0
  while read -r script; do
    dir="$(dirname "$script")"
    exe="$(sed -nE 's/.*chmod \+rwx ([^ ]+) && \.\/.*/\1/p' "$script" | head -1)"
    [[ -n "$exe" && -f "$dir/$exe" ]] || continue
    arm-linux-gnueabihf-readelf -h "$dir/$exe" 2>/dev/null | grep -Eq 'Machine:[[:space:]]+ARM$' || continue
    sed 's#&& \./#\&\& qemu-arm ./#' "$script" > "$dir/RunTests.qemu.sh"
    rc=0
    (cd "$dir" && timeout "${TEST_TIMEOUT:-3h}" bash ./RunTests.qemu.sh --runtime-path /dev/null) \
      < /dev/null > "$dir/qemu-run.log" 2>&1 || rc=$?
    echo "$exe: exit status $rc"
  done < <(find artifacts/bin -name RunTests.sh)
  "$KIT/scripts/test-results.py" --newer "$marker" --expect-files 12 --allow-empty \
    --known-failure "$KNOWN_AS_ROOT" "${KNOWN_LIBS_UNDER_QEMU[@]/#/--known-failure=}" artifacts/bin
}

step_armv6_c() {
  local out="$WORK/smoke/abi-$(host_rid)"
  mkdir -p "$WORK/bin"
  printf '#!/bin/sh\nexec clang --target=arm-linux-gnueabihf -fuse-ld=lld "$@"\n' > "$WORK/bin/armv6-cc"
  chmod +x "$WORK/bin/armv6-cc"
  export ROOTFS_DIR="$WORK/sysroots/armv6"
  ARMV6_CC="$WORK/bin/armv6-cc" "$KIT/scripts/verify-toolchain.sh"
  # The same program built for ARMv7 against the same sysroot must stop in main on ARM1176.
  # ARM state keeps the ARMv7-only instructions undefined on ARMv6; Thumb-2 would not trap.
  "$WORK/bin/armv6-cc" --sysroot="$ROOTFS_DIR" -march=armv7-a -marm -mfpu=vfpv3 -mfloat-abi=hard -O2 \
    "$KIT/smoke/hello.c" -L"$out" -Wl,-rpath,'$ORIGIN' -labi -o "$out/hello-v7"
  expect_sigill "$out/hello-v7.log" env ARM_PROFILE=armv6 "$KIT/scripts/qemu-run.sh" "$out/hello-v7"
  qemu_profile armv6
  sigill_site "$out/hello-v7" | tee "$out/hello-v7.site"
  [[ "$(sigill_function "$out/hello-v7.site")" == main ]] || die "SIGILL was not raised in main"
}

# The upstream ARMv7 build, linked against the ARMv6 sysroot so that the startup objects
# are ARMv6, runs on that userspace with an ARMv7 CPU and stops with SIGILL inside the
# executable on ARM1176.
step_net_negative() {
  local out="$M0/hello-arm-armv6-sysroot"
  export ROOTFS_DIR="$WORK/sysroots/armv6"
  # A separate project: a different SysRoot alone does not relink an up-to-date executable.
  publish_live linux-arm Release "$(hello_project hello-armv6-sysroot)" "$out" \
    -p:SysRoot="$ROOTFS_DIR" -p:LinkerFlavor=lld -p:InvariantGlobalization=true -p:StripSymbols=false
  ARM_PROFILE=armv7 "$KIT/scripts/qemu-run.sh" "$out/hello" | tee "$out.armv7.log"
  grep -Fxq 'Hello, World!' "$out.armv7.log"
  expect_sigill "$out.armv6.log" env ARM_PROFILE=armv6 "$KIT/scripts/qemu-run.sh" "$out/hello"
  qemu_profile armv6
  sigill_site "$out/hello" | tee "$out.site"
  in_executable "$out.site" || die "SIGILL was not raised in the executable"
  echo "Faulting function: $(sigill_function "$out.site")"
  echo "Startup objects: $(arm-linux-gnueabihf-readelf -A "$ROOTFS_DIR/usr/lib/arm-linux-gnueabihf/Scrt1.o" | grep -E 'Tag_CPU_arch:')"
}

step_glibc_floor() {
  local sysroot
  printf '#include <stdlib.h>\nint main(int argc, char **argv) { return (int)strtoul(argv[0], 0, 10); }\n' > "$M0/probe.c"
  for sysroot in armv6 armv6-trixie; do
    clang --target=arm-linux-gnueabihf -mcpu=arm1176jzf-s -marm -mfpu=vfp -mfloat-abi=hard -D_GNU_SOURCE -O2 \
      --sysroot="$WORK/sysroots/$sysroot" -fuse-ld=lld "$M0/probe.c" -o "$M0/probe-$sysroot"
    echo "C probe linked against $sysroot: $(max_glibc "$M0/probe-$sysroot")"
  done
  [[ ! -f "$M0/hello-arm/hello" ]] || echo "NativeAOT linux-arm hello, armv7 sysroot: $(max_glibc "$M0/hello-arm/hello")"
  [[ ! -f "$M0/hello-arm-armv6-sysroot/hello" ]] ||
    echo "NativeAOT linux-arm hello, armv6 sysroot: $(max_glibc "$M0/hello-arm-armv6-sysroot/hello")"
}

step_manifest() {
  local source
  {
    echo "host: $(host_rid)"
    echo "commit: $(git -C "$REPO" rev-parse HEAD)"
    echo "eng/armv6 tree: $(git -C "$REPO" rev-parse HEAD:eng/armv6)"
    echo "eng/armv6 local changes: $(git -C "$REPO" status --porcelain -- eng/armv6 | wc -l)"
    echo "sdk: $("$REPO/.dotnet/dotnet" --version 2>/dev/null || echo none)"
    qemu-arm --version | head -1
    clang --version | head -1
    cmake --version | head -1
    dpkg-query -W clang-18 lld-18 llvm-18 cmake ninja-build qemu-user binutils-arm-linux-gnueabihf
    for source in "$WORK"/sysroots/*/.sysroot-source; do
      [[ -f "$source" ]] || continue
      echo "sysroot $(basename "$(dirname "$source")"): $(cat "$source")"
    done
  } | tee "$M0_LOGS/manifest-$(host_rid).txt"
}

steps="$(declare -F | sed -nE 's/^declare -f step_(.*)/\1/p' | tr _ -)"
[[ $# -ge 1 ]] || die "Usage: m0.sh STEP... | --list"
if [[ "$1" == --list ]]; then
  echo "$steps"
  exit 0
fi
for step in "$@"; do
  grep -Fxq "$step" <<<"$steps" || die "Unknown step: $step"
done

failed=0
for step in "$@"; do
  log="$M0_LOGS/$step.log"
  start="$(date +%s)"
  echo "== $step ($(date -u +%H:%M:%SZ))"
  # Run in the background so that 'set -e' applies inside the step.
  ( set -e; "step_${step//-/_}" ) > "$log" 2>&1 &
  rc=0
  wait $! || rc=$?
  seconds=$(( $(date +%s) - start ))
  status=pass
  first_error=
  if [[ "$rc" -ne 0 ]]; then
    status=fail
    failed=1
    first_error="$(grep -m1 -E '(^|[^a-z])(error|ERROR)[ :]|FAIL|Expected' "$log" | cut -c1-300 || true)"
  fi
  python3 -I -c 'import json, sys; print(json.dumps(dict(zip(("step", "host", "status", "exit_code", "seconds", "log", "first_error"), sys.argv[1:]))))' \
    "$step" "$(host_rid)" "$status" "$rc" "$seconds" "$log" "$first_error" >> "$M0_LOGS/results.jsonl"
  echo "   $status in ${seconds}s (exit status $rc)"
  tail -n 3 "$log" | sed 's/^/   | /'
done
exit "$failed"
