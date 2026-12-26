#!/usr/bin/env bash
# Shows that a change leaves the code of the ARMv7 cross JIT untouched. Builds
# clrjit_universal_arm_<host> at two commits, compiles the same managed code for linux-arm
# with each through one ILC, and requires byte-identical objects (zero-diff.py compare
# --raw). Each input is compiled with and without -O:
#   ArmV6Sample   the kit sample as the SDK compiles it, with the framework code it uses
#   CoreLib       the same app with every method of System.Private.CoreLib rooted
#   ASSEMBLY      further IL assemblies, as libraries with every method rooted
#
# ILC, the NativeAOT SDK and the framework come from the linux-arm build under
# LINUX_ARM_BIN (common.sh). The JITs are built in a worktree under $WORK/jit-zero-diff
# and kept there per commit, so BASE is only built once.
set -euo pipefail
source "$(dirname "$0")/common.sh"
usage="Usage: jit-zero-diff.sh [--control] [--rebuild] [--ilc FILE] BASE [HEAD [ASSEMBLY...]]
  BASE, HEAD   commits to compare; HEAD defaults to the checkout's HEAD
  ASSEMBLY     further IL assemblies to compile, each as a library with all its methods
  --control    compile everything twice with the BASE JIT first and require identical output
  --rebuild    build the JITs even if a build of the commit is kept
  --ilc FILE   ILC to use instead of the one of the linux-arm build"
control=false
rebuild=false
ilc=
while [[ $# -gt 0 && "$1" == --* ]]; do
  case "$1" in
    --control) control=true; shift;;
    --rebuild) rebuild=true; shift;;
    --ilc) ilc="${2:?$usage}"; shift 2;;
    *) die "$usage";;
  esac
done
[[ $# -ge 1 ]] || die "$usage"
require_repo
base="$(git -C "$REPO" rev-parse --verify "$1^{commit}")"
head="$(git -C "$REPO" rev-parse --verify "${2:-HEAD}^{commit}")"
shift "$(( $# < 2 ? $# : 2 ))"
extra=()
for assembly in "$@"; do
  [[ -f "$assembly" ]] || die "No such assembly: $assembly"
  extra+=("$(realpath "$assembly")")
done

ilc="${ilc:-$(linux_arm_ilc)}"
sdk="$(linux_arm_aotsdk)"
fw="$(linux_arm_framework)"
[[ -x "$ilc" ]] || die "No ILC at $ilc; build it with build-runtime.sh armv7 or set LINUX_ARM_BIN"
[[ -f "$sdk/System.Private.CoreLib.dll" ]] || die "No NativeAOT SDK at $sdk"
jit_target="clrjit_universal_arm_$(host_arch)"
jit_name="lib$jit_target.so"

out="$WORK/jit-zero-diff"
src="$out/src"
run="$out/run"
rm -rf "$run"
mkdir -p "$run/inputs" "$run/rsp" "$run/logs" "$out/jits"
timings="$run/timings.tsv"

# Runs COMMAND and appends LABEL and the seconds it took to the timings.
timed() {
  local label="$1" start ms rc=0
  shift
  start="$(date +%s%N)"
  "$@" || rc=$?
  ms=$(( ($(date +%s%N) - start) / 1000000 ))
  printf '%s\t%d.%03d\n' "$label" $(( ms / 1000 )) $(( ms % 1000 )) >> "$timings"
  return "$rc"
}

toolchain() { clang --version | head -1; cmake --version | head -1; }

# The worktree is only created when a JIT has to be built. Both commits are built in it the
# same way, so their JITs differ only by their sources.
have_worktree=false
worktree() {
  if $have_worktree; then
    return
  fi
  have_worktree=true
  git -C "$REPO" worktree remove --force "$src" 2>/dev/null || true
  rm -rf "$src"
  git -C "$REPO" worktree add --quiet --detach "$src" "$base"
  trap 'git -C "$REPO" worktree remove --force "$src"' EXIT
  ln -s "$REPO/.dotnet" "$src/.dotnet"
}

# Builds the ARMv7 cross JIT of COMMIT into $out/jits/COMMIT unless it is there already.
# Only its CMake target is built, after configuring the clr.alljits subset.
build_jit() {
  local commit="$1" dest="$out/jits/$1" obj
  if ! $rebuild && [[ -f "$dest/$jit_name" && "$(cat "$dest/toolchain.txt" 2>/dev/null)" == "$(toolchain)" ]]; then
    echo "Using the $jit_target of $commit built earlier in $dest"
    return
  fi
  worktree
  git -C "$src" checkout --quiet --force --detach "$commit"
  git -C "$src" clean -xdffq -e /.dotnet
  obj="$src/artifacts/obj/coreclr/linux.$(host_arch).Release"
  (cd "$src" && timed "configure $commit" log_run "jit-zero-diff-configure" ./build.sh clr.alljits -rc Release \
    /p:ConfigureOnly=true /p:RunAnalyzers=false /p:SourceRevisionId=0000000000000000000000000000000000000000)
  timed "build $commit" log_run "jit-zero-diff-build" cmake --build "$obj" --target "$jit_target"
  rm -rf "$dest"
  mkdir -p "$dest"
  cp "$obj/jit/$jit_name" "$dest/"
  toolchain > "$dest/toolchain.txt"
}

build_jit "$base"
build_jit "$head"
base_jit="$out/jits/$base/$jit_name"
head_jit="$out/jits/$head/$jit_name"

# The kit sample as an app, compiled against the framework the way the SDK would.
cp "$KIT/sample/Program.cs" "$run/inputs/"
printf 'global using %s;\n' System System.Collections.Generic System.IO System.Linq System.Net.Http \
  System.Threading System.Threading.Tasks > "$run/inputs/GlobalUsings.cs"
references=(-r:"$sdk/System.Private.CoreLib.dll")
for assembly in "$fw"/*.dll; do
  references+=(-r:"$assembly")
done
timed "csc ArmV6Sample" csc -target:exe -optimize+ -nullable:enable -nostdlib "${references[@]}" \
  -out:"$run/inputs/ArmV6Sample.dll" "$run/inputs/Program.cs" "$run/inputs/GlobalUsings.cs"
for assembly in "${extra[@]}"; do
  cp "$assembly" "$run/inputs/"
done

# What Microsoft.NETCore.Native.targets passes to ILC for a Release PublishAot of the sample
# for linux-arm, apart from warning options and the exports file.
features=(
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
common=(
  --targetos:linux --targetarch:arm --dehydrate -g
  -r:"$run/inputs/*.dll" -r:"$sdk/*.dll" -r:"$fw/*.dll"
  --export-dynamic-symbol:DotNetRuntimeContractDescriptor
  --initassembly:System.Private.CoreLib --initassembly:System.Private.StackTraceMetadata
  --initassembly:System.Private.TypeLoader --initassembly:System.Private.Reflection.Execution
  --directpinvoke:System.Native --directpinvoke:System.IO.Compression.Native
  --directpinvoke:System.Net.Security.Native --directpinvoke:System.Security.Cryptography.Native.OpenSsl
  "${features[@]/#/--feature:}" "${features[@]/#/--runtimeknob:}" --runtimeknob:RUNTIME_IDENTIFIER=linux-arm
  --stacktracedata:frames --scanreflection --methodbodyfolding:generic --singlewarn --resilient
  --generateunmanagedentrypoints:System.Private.CoreLib,HIDDEN --feature:System.Diagnostics.Debugger.IsSupported=false
)

# Every compile writes to the same path, so that nothing in the output depends on the JIT used.
obj="$run/obj"
compiles=()
# Writes the response files that compile NAME with and without -O from INPUT and ARGS.
add_compile() {
  local name="$1" mode rsp
  shift
  for mode in optimized debug; do
    rsp="$run/rsp/$name.$mode.rsp"
    printf '%s\n' "$@" -o:"$obj/$name.$mode.o" "${common[@]}" > "$rsp"
    [[ "$mode" == debug ]] || echo -O >> "$rsp"
    compiles+=("$name.$mode")
  done
}
add_compile ArmV6Sample "$run/inputs/ArmV6Sample.dll"
add_compile CoreLib "$run/inputs/ArmV6Sample.dll" --root:System.Private.CoreLib
for assembly in "${extra[@]}"; do
  name="$(basename "$assembly" .dll)"
  add_compile "$name" "$run/inputs/$name.dll" --nativelib --root:"$name"
done

# Compiles every input with JIT into $run/LABEL and writes the manifest $run/LABEL.json.
compile_all() {
  local label="$1" jit="$2" compile log
  mkdir -p "$run/$label"
  for compile in "${compiles[@]}"; do
    rm -rf "$obj"
    mkdir -p "$obj"
    log="$run/logs/$label.$compile.log"
    timed "ilc $label $compile" "$ilc" @"$run/rsp/$compile.rsp" --jitpath:"$jit" > "$log" 2>&1 ||
      die "ILC failed for $compile with the $label JIT; see $log"
    mv "$obj"/* "$run/$label/"
  done
  timed "manifest $label" "$KIT/scripts/zero-diff.py" manifest "$run/$label" > "$run/$label.json"
}

# ILC tags its ARM objects as ARMv4T, which hides Thumb-2 from the disassembler.
compare() {
  LLVM_OBJDUMP_ARGS=--mcpu=cortex-a7 timed "compare $1 $2" \
    "$KIT/scripts/zero-diff.py" compare --raw "$run/$1.json" "$run/$2.json" > "$run/$3"
}

printf 'base: %s\nhead: %s\n' "$base" "$head" > "$run/commits.txt"
compile_all base "$base_jit"
if $control; then
  compile_all control "$base_jit"
  compare base control control-report.json ||
    die "Two compiles with the $jit_target of $base differ; see $run/control-report.json"
fi
compile_all head "$head_jit"
status=0
compare base head report.json || status=$?

python3 -I - "$run" "$ilc" "$base_jit" "$head_jit" "$status" <<'PY' | tee "$run/summary.txt"
import hashlib, json, os, subprocess, sys
run, ilc, base_jit, head_jit, status = sys.argv[1:]
def sha256(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()
with open(os.path.join(run, "timings.tsv")) as f:
    timings = dict(line.rstrip("\n").split("\t") for line in f)
with open(os.path.join(run, "base.json")) as f:
    sizes = {name: entry["size"] for name, entry in json.load(f)["files"].items()}
with open(os.path.join(run, "commits.txt")) as f:
    commits = dict(line.strip().split(": ") for line in f)
# The only text ILC writes into its objects; it must not vary between runs of one ILC.
comment = subprocess.run(["llvm-readelf", "-p", ".comment", os.path.join(run, "base", next(iter(sizes)))],
                         capture_output=True, text=True, check=True).stdout
jits = {label: {"path": path, "sha256": sha256(path), "built": f"build {commits[label]}" in timings}
        for label, path in (("base", base_jit), ("head", head_jit))}
summary = {
    "commits": commits,
    "ilc": {"path": ilc, "sha256": sha256(ilc),
            "comment": [line.split("] ", 1)[1] for line in comment.splitlines() if "] " in line]},
    "jits": jits,
    "inputs": {n: sha256(os.path.join(run, "inputs", n)) for n in sorted(os.listdir(os.path.join(run, "inputs")))},
    "outputs": sizes,
    "seconds": {label: float(seconds) for label, seconds in timings.items()},
    "pass": status == "0",
}
with open(os.path.join(run, "summary.json"), "w") as f:
    json.dump(summary, f, indent=1)
print(f"ILC {ilc}: {', '.join(summary['ilc']['comment'])}")
for label, jit in jits.items():
    print(f"{label} JIT {jit['sha256'][:16]} ({'built' if jit['built'] else 'kept'}) {jit['path']}")
for name, size in sorted(sizes.items()):
    print(f"{size:>11}  {name}")
for label, seconds in summary["seconds"].items():
    print(f"{seconds:>10.1f}s  {label}")
print(f"{sum(summary['seconds'].values()):>10.1f}s  total")
PY
[[ "$status" -eq 0 ]] || die "Code generated by the $jit_target of $head differs from $base; see $run/report.json"
echo "PASS linux-arm code generated by the $jit_target of $head matches $base"
