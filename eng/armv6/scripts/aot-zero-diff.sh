#!/usr/bin/env bash
# Shows that a change leaves the linux-arm (ARMv7) NativeAOT output untouched, even when it
# changes ILC, the JIT-EE interface and the JIT together. Compiles the same managed code for
# linux-arm with two linux-arm builds, each with its own ILC, clrjit_universal_arm_<host>,
# NativeAOT SDK and framework, and requires byte-identical objects (zero-diff.py compare --raw).
# Each input is compiled with and without -O:
#   ArmV6Sample   the kit sample as the SDK compiles it, with the framework code it uses
#   CoreLib       the same app with every method of System.Private.CoreLib rooted
#   corpus        the M2 corpus libraries (m2/paths.sh) if they are built, with every method rooted
#   ASSEMBLY      further IL assemblies: apps, and libraries with every method rooted
#
# BASE and HEAD are the artifacts/bin of linux-arm builds by build-runtime.sh armv7, whose managed
# output depends only on the sources: by default that of the upstream commit (linux_arm_base_bin,
# build-linux-arm-base.sh) and LINUX_ARM_BIN. The inputs are compiled once, against BASE, and fed
# to both.
set -euo pipefail
source "$(dirname "$0")/common.sh"
source "$KIT/m2/paths.sh"
usage="Usage: aot-zero-diff.sh [--control] [--base BASE] [--head HEAD] [ASSEMBLY...]
  --base BASE  the linux-arm build to compare with; default $(linux_arm_base_bin)
  --head HEAD  the linux-arm build to check; default $(linux_arm_bin)
  --control    compile everything twice with BASE first and require identical output
  ASSEMBLY     further IL assemblies: an executable is compiled as an app, a library with
               every method rooted"
control=false
base_bin="$(linux_arm_base_bin)"
head_bin="$(linux_arm_bin)"
while [[ $# -gt 0 && "$1" == --* ]]; do
  case "$1" in
    --control) control=true; shift;;
    --base) base_bin="${2:?$usage}"; shift 2;;
    --head) head_bin="${2:?$usage}"; shift 2;;
    *) die "$usage";;
  esac
done
corpus=("$M2_CORPUS"/*.dll)
[[ -f "${corpus[0]}" ]] || corpus=()
assemblies=()
for assembly in "${corpus[@]}" "$@"; do
  [[ -f "$assembly" ]] || die "No such assembly: $assembly"
  assemblies+=("$(realpath "$assembly")")
done
[[ -d "$base_bin" ]] || die "No linux-arm build in $base_bin; run build-linux-arm-base.sh or pass --base"

jit_name="libclrjit_universal_arm_$(host_arch).so"
declare -A bin ilc jit sdk fw
bin[base]="$(realpath "$base_bin")"
bin[head]="$(realpath -m "$head_bin")"
for side in base head; do
  ilc[$side]="$(LINUX_ARM_BIN="${bin[$side]}" linux_arm_ilc)"
  jit[$side]="$(dirname "${ilc[$side]}")/$jit_name"
  [[ -f "${jit[$side]}" ]] || die "No $jit_name next to ${ilc[$side]}"
  sdk[$side]="$(LINUX_ARM_BIN="${bin[$side]}" linux_arm_aotsdk)"
  fw[$side]="$(LINUX_ARM_BIN="${bin[$side]}" linux_arm_framework)"
done

out="$WORK/aot-zero-diff"
rm -rf "$out"
mkdir -p "$out/inputs" "$out/rsp" "$out/logs"
timings="$out/timings.tsv"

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

# True if the PE file is an executable: csc sets IMAGE_FILE_DLL for libraries only.
is_executable() {
  local header characteristics
  header="$(od -An -tu4 -j60 -N4 "$1")"
  characteristics="$(od -An -tu2 -j$(( header + 22 )) -N2 "$1")"
  (( (characteristics & 0x2000) == 0 ))
}

# The kit sample as an app, compiled against the framework the way the SDK would.
cp "$KIT/sample/Program.cs" "$out/inputs/"
printf 'global using %s;\n' System System.Collections.Generic System.IO System.Linq System.Net.Http \
  System.Threading System.Threading.Tasks > "$out/inputs/GlobalUsings.cs"
references=(-r:"${sdk[base]}/System.Private.CoreLib.dll")
for assembly in "${fw[base]}"/*.dll; do
  references+=(-r:"$assembly")
done
timed "csc ArmV6Sample" csc -target:exe -optimize+ -nullable:enable -nostdlib "${references[@]}" \
  -out:"$out/inputs/ArmV6Sample.dll" "$out/inputs/Program.cs" "$out/inputs/GlobalUsings.cs"

# Every compile writes to the same path, so that nothing in the output depends on the build used.
obj="$out/obj"
mapfile -t options < <(linux_arm_ilc_options)
compiles=()
# Writes the response files that compile NAME with and without -O from INPUT and ARGS. The
# references of the build used and its JIT are added on the command line.
add_compile() {
  local name="$1" mode rsp
  shift
  for mode in optimized debug; do
    rsp="$out/rsp/$name.$mode.rsp"
    printf '%s\n' "$@" -o:"$obj/$name.$mode.o" "${options[@]}" -r:"$out/inputs/*.dll" > "$rsp"
    [[ "$mode" == debug ]] || echo -O >> "$rsp"
    compiles+=("$name.$mode")
  done
}
add_compile ArmV6Sample "$out/inputs/ArmV6Sample.dll"
add_compile CoreLib "$out/inputs/ArmV6Sample.dll" --root:System.Private.CoreLib
for assembly in "${assemblies[@]}"; do
  input="$out/inputs/$(basename "$assembly")"
  name="$(basename "${input%.*}")"
  [[ ! -e "$input" && ! -e "$out/rsp/$name.debug.rsp" ]] || die "More than one input is named $name"
  cp "$assembly" "$input"
  if is_executable "$input"; then
    add_compile "$name" "$input"
  else
    add_compile "$name" "$input" --nativelib --root:"$name"
  fi
done

# Compiles every input with the linux-arm build SIDE into $out/LABEL and writes the manifest
# $out/LABEL.json.
compile_all() {
  local label="$1" side="$2" compile log
  mkdir -p "$out/$label"
  for compile in "${compiles[@]}"; do
    rm -rf "$obj"
    mkdir -p "$obj"
    log="$out/logs/$label.$compile.log"
    timed "ilc $label $compile" "${ilc[$side]}" @"$out/rsp/$compile.rsp" -r:"${sdk[$side]}/*.dll" \
      -r:"${fw[$side]}/*.dll" --jitpath:"${jit[$side]}" > "$log" 2>&1 ||
      die "ILC of the $side build failed for $compile; see $log"
    mv "$obj"/* "$out/$label/"
  done
  timed "manifest $label" "$KIT/scripts/zero-diff.py" manifest "$out/$label" > "$out/$label.json"
}

# ILC tags its ARM objects as ARMv4T, which hides Thumb-2 from the disassembler.
compare() {
  LLVM_OBJDUMP_ARGS=--mcpu=cortex-a7 timed "compare $1 $2" \
    "$KIT/scripts/zero-diff.py" compare --raw "$out/$1.json" "$out/$2.json" > "$out/$3"
}

compile_all base base
if $control; then
  compile_all control base
  compare base control control-report.json ||
    die "Two compiles with the build in ${bin[base]} differ; see $out/control-report.json"
fi
compile_all head head
status=0
compare base head report.json || status=$?

python3 -I - "$out" "$status" "${bin[base]}" "${ilc[base]}" "${jit[base]}" \
  "${bin[head]}" "${ilc[head]}" "${jit[head]}" <<'PY' | tee "$out/summary.txt"
import hashlib, json, os, subprocess, sys
out, status, *paths = sys.argv[1:]
def sha256(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()
with open(os.path.join(out, "timings.tsv")) as f:
    timings = dict(line.rstrip("\n").split("\t") for line in f)
with open(os.path.join(out, "base.json")) as f:
    sizes = {name: entry["size"] for name, entry in json.load(f)["files"].items()}
builds = {}
for label, (root, ilc, jit) in (("base", paths[:3]), ("head", paths[3:])):
    # ILC's version string, the only text in its objects that identifies it.
    comment = subprocess.run(["llvm-readelf", "-p", ".comment", os.path.join(out, label, next(iter(sizes)))],
                             capture_output=True, text=True, check=True).stdout
    builds[label] = {"bin": root, "ilc": {"path": ilc, "sha256": sha256(ilc)}, "jit": {"path": jit, "sha256": sha256(jit)},
                     "comment": [line.split("] ", 1)[1] for line in comment.splitlines() if "] " in line]}
summary = {
    "builds": builds,
    "inputs": {n: sha256(os.path.join(out, "inputs", n)) for n in sorted(os.listdir(os.path.join(out, "inputs")))},
    "outputs": sizes,
    "seconds": {label: float(seconds) for label, seconds in timings.items()},
    "pass": status == "0",
}
with open(os.path.join(out, "summary.json"), "w") as f:
    json.dump(summary, f, indent=1)
for label, build in builds.items():
    print(f"{label} {build['bin']}: ILC {build['ilc']['sha256'][:16]}, JIT {build['jit']['sha256'][:16]}, "
          f"{', '.join(build['comment'])}")
for name, size in sorted(sizes.items()):
    print(f"{size:>11}  {name}")
for label, seconds in summary["seconds"].items():
    print(f"{seconds:>10.1f}s  {label}")
print(f"{sum(summary['seconds'].values()):>10.1f}s  total")
PY
[[ "$status" -eq 0 ]] || die "linux-arm output of the build in ${bin[head]} differs from ${bin[base]}; see $out/report.json"
echo "PASS linux-arm output of the build in ${bin[head]} matches ${bin[base]}"
