#!/usr/bin/env bash
# Source only.
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${ARMV6_WORK:-/work}"
REPO="${RUNTIME_REPO:-$WORK/runtime}"
LOGS="$WORK/logs"
mkdir -p "$LOGS" "$WORK/sysroots"
die() { echo "ERROR: $*" >&2; exit 2; }
require_repo() { [[ -x "$REPO/build.sh" ]] && git -C "$REPO" rev-parse --git-dir > /dev/null 2>&1 || die "Runtime repository not found at $REPO"; }
host_rid() {
  case "$(uname -m)" in x86_64) echo linux-x64;; aarch64) echo linux-arm64;; *) die "Unsupported Linux host";; esac
}
host_arch() { local rid; rid="$(host_rid)"; echo "${rid#linux-}"; }
log_run() {
  local name="$1"; shift
  local target="$LOGS/$name-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
  printf 'Log: %s\n' "$target" >&2
  {
    printf 'Command:'; printf ' %q' "$@"; printf '\n'
    printf 'Directory: %s\n' "$PWD"
    [[ ! -d "$REPO/.git" ]] || printf 'Commit: %s\n' "$(git -C "$REPO" rev-parse HEAD)"
    printf 'ROOTFS_DIR: %s\n\n' "${ROOTFS_DIR:-}"
  } > "$target"
  "$@" 2>&1 | tee -a "$target"
}

# Downloads URL to FILE unless FILE already has the expected SHA256. Further arguments
# are passed to curl.
download() {
  local url="$1" file="$2" sha="${3:-}"
  shift "$(( $# < 3 ? $# : 3 ))"
  if [[ -n "$sha" && -f "$file" ]] && echo "$sha  $file" | sha256sum --check --status; then
    return
  fi
  curl -fL --retry 3 --retry-delay 5 "$@" -o "$file.part" "$url"
  mv "$file.part" "$file"
  [[ -z "$sha" ]] || echo "$sha  $file" | sha256sum --check --quiet || die "Checksum mismatch for $url"
}

# Downloads a Raspberry Pi OS image and its signature to FILE and FILE.sig and verifies
# both.
fetch_raspios_image() {
  local url="$1" sha="$2" file="$3" keyring="$WORK/downloads/raspberrypi-downloads.gpg"
  mkdir -p "$(dirname "$file")" "$WORK/downloads"
  download "$url" "$file" "$sha"
  download "$url.sig" "$file.sig"
  # Raspberry Pi Downloads Signing Key F4AADD86C4687D69AE04543E796C114AD12B2292
  gpg --dearmor < "$KIT/keys/raspberrypi-downloads.asc" > "$keyring"
  gpgv --keyring "$keyring" "$file.sig" "$file"
}

# Copies PATHs (absolute files or directories) from the root file system of a disk image,
# its first Linux partition, into DEST without mounting it. SCRATCH holds the
# uncompressed image.
extract_image_root() {
  local image="$1" scratch="$2" dest="$3" start sector path
  shift 3
  if [[ "$image" == *.xz ]]; then
    xz -T0 -dc "$image" > "$scratch/disk.img"
    image="$scratch/disk.img"
  fi
  read -r start sector < <(sfdisk -J "$image" | python3 -I -c '
import json, sys
table = json.load(sys.stdin)["partitiontable"]
linux = ("83", "0FC63DAF-8483-4772-8E79-3D69D8477DE4")
part = next(p for p in table["partitions"] if p["type"].upper() in linux)
print(part["start"], table.get("sectorsize", 512))')
  for path in "$@"; do
    mkdir -p "$dest$(dirname "$path")"
    debugfs -R "rdump $path $dest$(dirname "$path")" "$image?offset=$(( start * sector ))"
    [[ -e "$dest$path" || -L "$dest$path" ]] || die "$path is missing from $image"
  done
  rm -f "$scratch/disk.img"
}

# Selects the emulated CPU and sysroot for ARM32 executables. The settings are exported
# rather than passed as qemu-arm options so that child processes started through
# execve inherit them.
qemu_profile() {
  case "$1" in
    armv6) export QEMU_CPU=arm1176;;
    armv7) export QEMU_CPU=cortex-a7;;
    *) die "Unknown QEMU profile: $1";;
  esac
  export QEMU_LD_PREFIX="${ROOTFS_DIR:-$WORK/sysroots/$1}"
  [[ -d "$QEMU_LD_PREFIX" ]] || die "Missing sysroot: $QEMU_LD_PREFIX"
}

# A CPU of the host that this process may use, for taskset. QEMU translates the CP15 data memory
# barrier, the only one ARMv6 has, to nothing, so threads of an ARMv6 program that run on several
# CPUs of the host can see memory accesses reordered across it, which no ARM1176 board, with its one
# CPU, does. On one CPU, qemu-arm runs the threads as a board does.
one_cpu() { taskset -cp "$BASHPID" | sed -E 's/.*: *([0-9]+).*/\1/'; }

# Runs a command that must stop with SIGILL under qemu-arm, with its output in LOG.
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

# Prints the build attributes of ARM objects and archive members that require more
# than ARMv6KZ with VFPv2. Only meaningful for compiler output that has not been
# linked by lld, which keeps the attributes of its first input; use
# armv6-isa-check.py for linked files.
armv6_attribute_violations() {
  local f
  for f in "$@"; do
    arm-linux-gnueabihf-readelf -A "$f" 2>/dev/null \
      | grep -E 'Tag_CPU_arch: (v6T2|v7|v8)|Tag_THUMB_ISA_use: Thumb-2|Tag_FP_arch: (VFPv3|VFPv4|FPv5|FP for ARMv8)|Tag_Advanced_SIMD_arch: (NEON|ARMv8)' \
      | sed "s|^|$f: |" || true
  done
}

dpkg_version() { dpkg-query --admindir="$1/var/lib/dpkg" --show --showformat='${Version}' "$2" 2>/dev/null; }

# The linux-arm build (build-runtime.sh armv7, Release) whose ILC, NativeAOT SDK and
# framework compile managed code with the ARM cross JITs, which ILC loads with --jitpath.
# LINUX_ARM_BIN names another artifacts/bin, such as that of an M0 run.
linux_arm_bin() { echo "${LINUX_ARM_BIN:-$REPO/artifacts/bin}"; }
linux_arm_missing() { die "No linux-arm $1 under $(linux_arm_bin); run build-runtime.sh armv7 or set LINUX_ARM_BIN"; }
linux_arm_ilc() {
  local ilc
  ilc="$(linux_arm_bin)/coreclr/linux.arm.Release/$(host_arch)/ilc/ilc"
  [[ -x "$ilc" ]] || linux_arm_missing ILC
  echo "$ilc"
}
linux_arm_aotsdk() {
  local dir
  dir="$(linux_arm_bin)/coreclr/linux.arm.Release/aotsdk"
  [[ -f "$dir/System.Private.CoreLib.dll" ]] || linux_arm_missing "NativeAOT SDK"
  echo "$dir"
}
linux_arm_framework() {
  local dirs=("$(linux_arm_bin)"/microsoft.netcore.app.runtime.linux-arm/Release/runtimes/linux-arm/lib/net*)
  [[ -f "${dirs[0]}/System.Runtime.dll" ]] || linux_arm_missing framework
  echo "${dirs[0]}"
}
# The static libraries of the framework's native code, which a linux-arm app links.
linux_arm_native() {
  local dir
  dir="$(linux_arm_bin)/microsoft.netcore.app.runtime.linux-arm/Release/runtimes/linux-arm/native"
  [[ -f "$dir/libSystem.Native.a" ]] || linux_arm_missing "native libraries"
  echo "$dir"
}

# An artifacts/bin with the same parts of the linux-arm build of the upstream commit in
# upstream-base (build-linux-arm-base.sh), the reference of aot-zero-diff.sh. LINUX_ARM_BASE_BIN
# names another directory.
linux_arm_base_bin() { echo "${LINUX_ARM_BASE_BIN:-$WORK/linux-arm-base-bin}"; }

# Copies the linux-arm ILC, its assemblies, the NativeAOT SDK and the framework, and the static
# libraries of the framework's native code, from the artifacts/bin SOURCE to DEST, in the same
# layout, so that DEST can serve as LINUX_ARM_BIN.
stage_linux_arm() {
  local source="$1" dest="$2" path dirs native=microsoft.netcore.app.runtime.linux-arm/Release/runtimes/linux-arm/native
  dirs=("$source"/microsoft.netcore.app.runtime.linux-arm/Release/runtimes/linux-arm/lib/net*)
  for path in "coreclr/linux.arm.Release/$(host_arch)/ilc" coreclr/linux.arm.Release/ilc coreclr/linux.arm.Release/aotsdk \
    "${dirs[0]#"$source"/}"; do
    [[ -d "$source/$path" ]] || die "No $path under $source"
    mkdir -p "$dest/$path"
    cp -a "$source/$path/." "$dest/$path/"
  done
  [[ -d "$source/$native" ]] || die "No $native under $source"
  mkdir -p "$dest/$native"
  cp -a "$source/$native"/*.a "$dest/$native/"
  LINUX_ARM_BIN="$dest" linux_arm_ilc > /dev/null && LINUX_ARM_BIN="$dest" linux_arm_aotsdk > /dev/null &&
    LINUX_ARM_BIN="$dest" linux_arm_framework > /dev/null && LINUX_ARM_BIN="$dest" linux_arm_native > /dev/null
}

# What Microsoft.NETCore.Native.targets passes to ILC for a Release PublishAot of an app for
# linux-arm, apart from the inputs, references, output, warning options and the exports file.
# One option per line, as in a response file.
linux_arm_ilc_options() {
  local features=(
    Microsoft.Extensions.DependencyInjection.VerifyOpenGenericServiceTrimmability=true
    System.ComponentModel.DefaultValueAttribute.IsSupported=false
    System.ComponentModel.Design.IDesignerHost.IsSupported=false
    System.ComponentModel.TypeConverter.EnableUnsafeBinaryFormatterInDesigntimeLicenseContextSerialization=false
    System.ComponentModel.TypeDescriptor.IsComObjectDescriptorSupported=false
    System.Data.DataSet.XmlSerializationIsSupported=false
    System.Diagnostics.Tracing.EventSource.IsSupported=false
    System.Linq.Enumerable.IsSizeOptimized=true
    System.Net.Security.UseManagedNtlm=false
    System.Net.SocketsHttpHandler.Http3Support=false
    System.Reflection.Metadata.MetadataUpdater.IsSupported=false
    System.Resources.ResourceManager.AllowCustomResourceTypes=false
    System.Resources.UseSystemResourceKeys=false
    System.Runtime.CompilerServices.RuntimeFeature.IsDynamicCodeSupported=false
    System.Runtime.InteropServices.BuiltInComInterop.IsSupported=false
    System.Runtime.InteropServices.EnableConsumingManagedCodeFromNativeHosting=false
    System.Runtime.InteropServices.EnableCppCLIHostActivation=false
    System.Runtime.InteropServices.Marshalling.EnableGeneratedComInterfaceComImportInterop=false
    System.Runtime.Serialization.EnableUnsafeBinaryFormatterSerialization=false
    System.StartupHookProvider.IsSupported=false
    System.Text.Encoding.EnableUnsafeUTF7Encoding=false
    System.Text.Json.JsonSerializer.IsReflectionEnabledByDefault=false
    System.Threading.Thread.EnableAutoreleasePool=false
    System.Linq.Expressions.CanEmitObjectArrayDelegate=false
  )
  printf '%s\n' --targetos:linux --targetarch:arm --dehydrate -g \
    --export-dynamic-symbol:DotNetRuntimeContractDescriptor \
    --initassembly:System.Private.CoreLib --initassembly:System.Private.StackTraceMetadata \
    --initassembly:System.Private.TypeLoader --initassembly:System.Private.Reflection.Execution \
    --directpinvoke:System.Native --directpinvoke:System.IO.Compression.Native \
    --directpinvoke:System.Net.Security.Native --directpinvoke:System.Security.Cryptography.Native.OpenSsl \
    "${features[@]/#/--feature:}" "${features[@]/#/--runtimeknob:}" --runtimeknob:RUNTIME_IDENTIFIER=linux-arm \
    --stacktracedata:frames --scanreflection --methodbodyfolding:generic --singlewarn --resilient \
    --generateunmanagedentrypoints:System.Private.CoreLib,HIDDEN --feature:System.Diagnostics.Debugger.IsSupported=false
}

# Checks out COMMIT in a worktree of the repository at DIR, which replaces anything there, and
# removes the worktree when the shell exits. The worktree uses the repository's SDK.
add_worktree() {
  local dir="$1" commit="$2"
  git -C "$REPO" worktree remove --force "$dir" 2>/dev/null || true
  rm -rf "$dir"
  mkdir -p "$(dirname "$dir")"
  git -C "$REPO" worktree add --quiet --detach "$dir" "$commit"
  trap "git -C $(printf %q "$REPO") worktree remove --force $(printf %q "$dir")" EXIT
  ln -s "$REPO/.dotnet" "$dir/.dotnet"
}

# Runs the C# compiler of the repository's SDK without NuGet or the SDK's default references.
csc() {
  local compilers=("$REPO"/.dotnet/sdk/*/Roslyn/bincore/csc.dll)
  [[ -f "${compilers[0]}" ]] || die "No C# compiler under $REPO/.dotnet; install the SDK with eng/common/dotnet.sh"
  "$REPO/.dotnet/dotnet" exec "${compilers[0]}" -nologo -noconfig -deterministic "$@"
}

# True if PATH exists and resolves to a location inside ROOT.
resolves_inside() {
  local real
  real="$(realpath -e "$2" 2>/dev/null)" && [[ "$real" == "$(realpath "$1")/"* ]]
}

# Checks a sysroot of KIND: armv7, armv6-base (an ARMv6 userspace as installed) or armv6
# (the build sysroot, which also has the development files of the libraries the native
# build uses).
check_rootfs() {
  local root="$1" kind="$2" multiarch gccdir bad f dev version
  case "$kind" in armv6|armv6-base|armv7) ;; *) die "Unknown sysroot kind: $kind";; esac
  multiarch="$root/usr/lib/arm-linux-gnueabihf"
  [[ -d "$root/usr/include" ]] || die "Missing development headers: $root/usr/include"
  [[ -e "$root/lib/ld-linux-armhf.so.3" ]] || die "Missing ARM hard-float loader: $root/lib/ld-linux-armhf.so.3"
  arm-linux-gnueabihf-readelf -h "$root/lib/ld-linux-armhf.so.3" | grep -Eq 'Machine:.*ARM' || die "Wrong loader architecture"
  for f in libc.so.6 Scrt1.o crti.o crtn.o libc_nonshared.a; do
    [[ -e "$multiarch/$f" ]] || die "Missing $multiarch/$f"
  done
  gccdir="$(find "$root/usr/lib/gcc/arm-linux-gnueabihf" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -1)"
  [[ -n "$gccdir" && -f "$gccdir/crtbeginS.o" && -f "$gccdir/libgcc.a" ]] || die "Missing libgcc under $root/usr/lib/gcc/arm-linux-gnueabihf"
  # .NET builds ARM32 code with _TIME_BITS=64, which needs glibc 2.34 or newer.
  grep -aq 'GLIBC_2\.34' "$multiarch/libc.so.6" || die "glibc in $root is older than 2.34"
  if [[ "$kind" == armv6* ]]; then
    bad="$(armv6_attribute_violations "$multiarch"/{libc.so.6,Scrt1.o,crt1.o,crti.o,crtn.o,libc_nonshared.a} \
      "$gccdir"/{crtbeginS.o,crtendS.o,libgcc.a,libgcc_eh.a})"
    [[ -z "$bad" ]] || die "$root contains objects built for a newer architecture than ARMv6:"$'\n'"$bad"
  fi
  [[ "$kind" == armv6 ]] || return 0
  for f in include/openssl/ssl.h include/arm-linux-gnueabihf/openssl/opensslconf.h include/unicode/ucurr.h \
    include/gssapi/gssapi_ext.h include/arm-linux-gnueabihf/lttng/tracepoint.h \
    lib/arm-linux-gnueabihf/{libssl,libcrypto,libicuuc,libicui18n,libgssapi_krb5,liblttng-ust}.so; do
    resolves_inside "$root" "$root/usr/$f" || die "$root/usr/$f is missing or resolves outside $root"
  done
  for dev in libssl-dev:libssl3 libicu-dev:libicu72 libkrb5-dev:libkrb5-3 liblttng-ust-dev:liblttng-ust1; do
    version="$(dpkg_version "$root" "${dev#*:}")" || die "${dev#*:} is not installed in $root"
    [[ "$(dpkg_version "$root" "${dev%:*}")" == "$version" ]] ||
      die "${dev%:*} in $root does not have the version of ${dev#*:} ($version)"
  done
}

# Versions of everything a run depends on, for the evidence of a run.
print_manifest() {
  local source
  echo "host: $(host_rid)"
  echo "commit: $(git -C "$REPO" rev-parse HEAD)"
  echo "upstream base: $(cat "$KIT/upstream-base")"
  echo "eng/armv6 tree: $(git -C "$REPO" rev-parse HEAD:eng/armv6)"
  echo "eng/armv6 local changes: $(git -C "$REPO" status --porcelain -- eng/armv6 | wc -l)"
  echo "sdk: $("$REPO/.dotnet/dotnet" --version 2>/dev/null || echo none)"
  qemu-arm --version | head -1
  clang --version | head -1
  cmake --version | head -1
  dpkg-query -W clang-18 lld-18 llvm-18 cmake ninja-build qemu-user binutils-arm-linux-gnueabihf dpkg
  echo "armv6 sysroot lock: $(sha256sum < "$KIT/sysroot/bookworm-dev.lock" | cut -d' ' -f1)"
  for source in "$WORK"/sysroots/*/.sysroot-source; do
    [[ -f "$source" ]] || continue
    echo "sysroot $(basename "$(dirname "$source")"): $(cat "$source")"
  done
}
