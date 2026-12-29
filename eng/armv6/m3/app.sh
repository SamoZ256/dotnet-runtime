#!/usr/bin/env bash
# Builds an app with NativeAOT for ARMv6, or for linux-arm (ARMv7) as the control, without the SDK,
# checks every stage and runs it under qemu-arm:
#
#   app.sh [--target armv6|armv7] [--jit Release|Checked] [--runtime Release|Checked] [-O]
#          [--object OBJECT] [--no-object-gate] [--out DIR] [--no-run] APP
#
# APP is a directory with C# sources, or the name of one in m3/apps. It may hold expected-exit and
# expected-stdout, which the run must match, and references: further IL assemblies, one path per
# line, optionally preceded by an extern alias and '='.
#
#   csc         compiles the sources against the CoreLib of the NativeAOT SDK and the framework of
#               the linux-arm build (LINUX_ARM_BIN)
#   ilc         compiles the app as Microsoft.NETCore.Native.targets does for linux-arm with
#               InvariantGlobalization (app_ilc_options), with --targetarch:armv6 and the ARMv6 JIT or
#               with --targetarch:arm and the ARMv7 JIT (cross_jit, the --jit configuration), with
#               --directpinvoke:libc and a map; methods the JIT fails are listed by reason
#   object      armv6: the ISA gate checks the object with --relocations armv6 --require-vfp-args
#   link        links the object as Microsoft.NETCore.Native.Unix.targets links an app, with -z text:
#               gate/NAME without --discard-all, so that it keeps the mapping symbols, and NAME, the
#               shipping link, with it
#   identical   the allocated bytes of the two links are identical apart from the build ID
#   executable  elfcheck.py checks gate/NAME and lists the linker thunks; armv6: the ISA gate checks
#               gate/NAME with isa-allowlist.json
#   run         NAME runs under qemu-arm, arm1176 (on one CPU, see one_cpu in common.sh) or cortex-a7,
#               and must exit with expected-exit and print expected-stdout
#
# --object links OBJECT, such as the stand-in for ILC output in m1/startup, in place of the app's
# code, so that the link, the checks and the run of a runtime pack can be shown without ILC; APP then
# only gives the expected results. --no-object-gate links an object that the ISA gate would reject,
# for the negative controls.
#
# armv6 links the armv6 runtime pack of the --runtime configuration (ARMV6_BIN), armv7 the runtime and
# native libraries of LINUX_ARM_BIN. Output goes to DIR, by default $WORK/m3/apps/NAME/TARGET-JIT-OPT,
# where OPT is minopts or fullopts (-O). summary.txt has one line per stage; the exit status is 1 at
# the first stage that fails.
set -euo pipefail
source "$(dirname "$0")/../scripts/common.sh"
source "$KIT/m3/paths.sh"
usage() {
  die "Usage: app.sh [--target armv6|armv7] [--jit Release|Checked] [--runtime Release|Checked] [-O] [--object OBJECT] [--no-object-gate] [--out DIR] [--no-run] APP"
}
target=armv6 jit_config=Release runtime_config=Release opt=minopts object= object_gate=1 out= run=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --target|--jit|--runtime|--object|--out)
      [[ $# -ge 2 ]] || usage
      case "$1" in
        --target) target="$2";;
        --jit) jit_config="$2";;
        --runtime) runtime_config="$2";;
        --object) object="$(realpath "$2")";;
        --out) out="$2";;
      esac
      shift 2;;
    -O) opt=fullopts; shift;;
    --no-object-gate) object_gate=0; shift;;
    --no-run) run=0; shift;;
    -*) usage;;
    *) break;;
  esac
done
[[ $# -eq 1 ]] || usage
case "$jit_config" in Release|Checked) ;; *) usage;; esac
case "$runtime_config" in Release|Checked) ;; *) usage;; esac
if [[ -d "$1" ]]; then
  app="$(realpath "$1")"
elif [[ "$1" != */* && -d "$KIT/m3/apps/$1" ]]; then
  app="$KIT/m3/apps/$1"
else
  die "No app directory $1"
fi
sources=("$app"/*.cs)
[[ -f "${sources[0]}" || -n "$object" ]] || die "No C# sources in $app"
[[ -z "$object" || -f "$object" ]] || die "No object $object"
name="$(basename "$app")"
variant="$target-${jit_config,,}-$opt"
[[ -z "$object" ]] || variant="$target-$(basename "${object%.*}")"
[[ "$runtime_config" == Release ]] || variant+="-${runtime_config,,}-runtime"
out="${out:-$M3_APPS/$name/$variant}"

ilc="$(linux_arm_ilc)"
aotsdk="$(linux_arm_aotsdk)"
framework="$(linux_arm_framework)"
case "$target" in
  armv6)
    targetarch=armv6
    runtime="$(armv6_aotsdk "$runtime_config")"
    native="$(armv6_native)"
    check_rootfs "${ROOTFS_DIR:-$WORK/sysroots/armv6}" armv6
    cc=("$KIT/scripts/armv6-cc")
    ;;
  armv7)
    targetarch=arm
    [[ "$runtime_config" == Release ]] || die "The linux-arm build has a Release runtime only"
    runtime="$aotsdk"
    native="$(linux_arm_native)"
    check_rootfs "${ROOTFS_DIR:-$WORK/sysroots/armv7}" armv7
    # Microsoft.NETCore.Native.Unix.targets for linux-arm with LinkerFlavor=lld.
    cc=(clang --target=armv7-linux-gnueabihf --sysroot="${ROOTFS_DIR:-$WORK/sysroots/armv7}" -fuse-ld=lld)
    ;;
  *) usage;;
esac
rm -rf -- "${out:?}"
mkdir -p "$out"
summary="$out/summary.txt"

passed() {
  echo "PASS $1: $2" | tee -a "$summary"
}
failed() {
  echo "FAIL $1: $2" | tee -a "$summary"
  echo "$name $variant stops at $1; see $out"
  exit 1
}
skipped() {
  echo "SKIP $1: $2" | tee -a "$summary"
}

# Compiles the app with csc and ILC to $out/NAME.o and its exports file.
compile_app() {
  local jit references rc=0
  jit="$(cross_jit "$target" "$jit_config")"
  app_csc "$app" "$out/$name.dll" > "$out/csc.log" 2>&1 || failed csc "see $out/csc.log"
  passed csc "$name.dll"
  references="$(app_references "$app")"
  {
    printf '%s\n' "$out/$name.dll" -o:"$out/$name.o"
    app_ilc_options "$targetarch"
    printf '%s\n' -r:"$aotsdk/*.dll" -r:"$framework/*.dll"
    [[ -z "$references" ]] || sed 's/^\([^=]*=\)\{0,1\}/-r:/' <<< "$references"
    printf '%s\n' --jitpath:"$jit" --map:"$out/$name.map.xml" --exportsfile:"$out/$name.exports"
    [[ "$opt" == minopts ]] || echo -O
  } > "$out/ilc.rsp"
  "$ilc" @"$out/ilc.rsp" > "$out/ilc.log" 2>&1 || rc=$?
  # ILC reports each method the ARMv6 JIT fails as 'error IL1005: Code generation failed for method
  # 'M': REASON', where a Checked JIT's reason starts with its first assertion.
  sed -nE "s/^ILC: error IL1005: Code generation failed for method '(.*)': (.*)$/\1\t\2/p" "$out/ilc.log" |
    sed -E "s/\t(Assertion failed '([^']*)'.*|(.*))$/\t\2\3/" > "$out/failed-methods.tsv"
  if [[ -s "$out/failed-methods.tsv" ]]; then
    echo "Methods the $jit_config JIT failed to compile, by reason:"
    cut -f2 "$out/failed-methods.tsv" | sort | uniq -c | sort -k1,1nr -k2 | tee "$out/failed-reasons.txt"
    failed ilc "$(wc -l < "$out/failed-methods.tsv") methods failed to compile (IL1005, exit status $rc); see $out/failed-methods.tsv"
  fi
  [[ "$rc" -eq 0 && -f "$out/$name.o" ]] || failed ilc "exit status $rc; see $out/ilc.log"
  passed ilc "$name.o, $(stat -c %s "$out/$name.o") bytes"
}

# Takes OBJECT as $out/NAME.o and writes the exports file that ILC writes for an app.
use_object() {
  cp "$object" "$out/$name.o"
  printf '%s\n' 'V1.0 {' '    global:' '        DotNetRuntimeContractDescriptor;' '    local: *;' '};' > "$out/$name.exports"
  skipped csc "--object"
  skipped ilc "--object $object"
}

if [[ -n "$object" ]]; then
  use_object
else
  compile_app
fi

if [[ "$object_gate" -eq 0 ]]; then
  skipped object "--no-object-gate"
elif [[ "$target" == armv6 ]]; then
  "$KIT/scripts/armv6-isa-check.py" --relocations armv6 --require-vfp-args --json "$out/object.isa.json" \
    "$out/$name.o" > "$out/object.isa.log" 2>&1 || failed object "the ISA gate rejects $name.o; see $out/object.isa.log"
  passed object "$(tail -n 1 "$out/object.isa.log")"
else
  skipped object "linux-arm code is Thumb-2"
fi

echo 'OVERWRITE_SECTIONS { __modules : { KEEP(*(__modules)) } }' > "$out/sections.ld"
# The order of Microsoft.NETCore.Native.Unix.targets: the framework's native libraries, without
# System.Globalization.Native for InvariantGlobalization, the runtime, then the compression libraries
# that System.IO.Compression.Native needs.
libraries=()
for lib in System.Native System.IO.Compression.Native System.Net.Security.Native \
  System.Security.Cryptography.Native.OpenSsl; do
  libraries+=("$native/lib$lib.a")
done
libraries+=("$runtime"/{libbootstrapper.o,libRuntime.WorkstationGC.a,libeventpipe-disabled.a,libstandalonegc-disabled.a}
  "$runtime"/{libaotminipal.a,libstdc++compat.a} "$native"/{libz.a,libbrotlienc.a,libbrotlidec.a,libbrotlicommon.a,libzstd.a})
for lib in "${libraries[@]}"; do
  [[ -f "$lib" ]] || die "No $lib"
done
# Links DIR/NAME with the further linker ARGs and writes its linker map to DIR/NAME.map. The output is
# named the same in every directory, because lld writes the name into the version definitions.
link() {
  local dir="$1"
  shift
  mkdir -p "$dir"
  (cd "$dir" && "${cc[@]}" "$out/$name.o" -o "$name" -Wl,--version-script="$out/$name.exports" -Wl,--export-dynamic \
    -Wl,-u,DotNetRuntimeContractDescriptor -gz=zlib "${libraries[@]}" -g -Wl,--build-id=sha1 -Wl,--as-needed \
    -pthread -ldl -lrt -lm -pie -Wl,-pie -Wl,-z,relro -Wl,-z,now -Wl,-z,text -Wl,--eh-frame-hdr -Wl,--icf=all "$@" \
    -Wl,--gc-sections -Wl,-T,"$out/sections.ld" -Wl,-Map,"$name.map") > "$dir/$name.link.log" 2>&1
}
link "$out/gate" || failed link "gate/$name; see $out/gate/$name.link.log"
link "$out" -Wl,--discard-all || failed link "$name; see $out/$name.link.log"
passed link "gate/$name and $name"

python3 -I "$KIT/m3/elfcheck.py" compare "$out/gate/$name" "$out/$name" > "$out/identical.log" 2>&1 ||
  failed identical "$(grep -m1 ERROR "$out/identical.log" || tail -n 1 "$out/identical.log")"
passed identical "$(tail -n 1 "$out/identical.log")"

python3 -I "$KIT/m3/elfcheck.py" check --target "$target" --json "$out/elfcheck.json" "$out/gate/$name" \
  > "$out/elfcheck.log" 2>&1 || { cat "$out/elfcheck.log"; failed executable "see $out/elfcheck.log"; }
grep -E '^(dynamic relocations|thunk |[0-9]+ linker thunks|glibc:)' "$out/elfcheck.log" || true
if [[ "$target" == armv6 ]]; then
  "$KIT/scripts/armv6-isa-check.py" --allowlist "$KIT/isa-allowlist.json" --json "$out/executable.isa.json" \
    "$out/gate/$name" > "$out/executable.isa.log" 2>&1 ||
    failed executable "the ISA gate rejects gate/$name; see $out/executable.isa.log"
  passed executable "PIE, $(grep -c '^thunk ' "$out/elfcheck.log") thunks; $(tail -n 1 "$out/executable.isa.log")"
else
  passed executable "PIE, $(grep -c '^thunk ' "$out/elfcheck.log") thunks"
fi

if [[ "$run" -eq 0 ]]; then
  skipped run "--no-run"
  exit 0
fi
rc=0
runner=()
[[ "$target" != armv6 ]] || runner=(taskset -c "$(one_cpu)")
ARM_PROFILE="$target" "${runner[@]}" "$KIT/scripts/qemu-run.sh" "$out/$name" > "$out/run.stdout" 2> "$out/run.stderr" || rc=$?
[[ ! -f "$app/expected-stdout" ]] || cat "$out/run.stdout"
if [[ -f "$app/expected-exit" && "$rc" -ne "$(cat "$app/expected-exit")" ]]; then
  head -n 20 "$out/run.stderr"
  failed run "exit status $rc, expected $(cat "$app/expected-exit")"
fi
if [[ -f "$app/expected-stdout" ]] && ! diff -u "$app/expected-stdout" "$out/run.stdout" > "$out/run.diff"; then
  head -n 40 "$out/run.diff"
  failed run "the output differs from expected-stdout; see $out/run.diff"
fi
passed run "exit status $rc on $(qemu_profile "$target" && echo "$QEMU_CPU")"
