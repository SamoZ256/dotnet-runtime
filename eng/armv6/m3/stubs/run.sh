#!/usr/bin/env bash
# Checks the A32 code of ILC's ARM stubs for ARMv6 (check.py):
#
#   run.sh [--out DIR]
#
# StubHost.cs runs the ARM emitter and the stub nodes in process with the ILCompiler assemblies of the
# linux-arm build (coreclr/linux.arm.Release/ilc under LINUX_ARM_BIN), after a scan of StubCases.cs,
# and check.py compares their code with LLVM MC and the contract with the runtime, and gates and links
# the object that ILC's object writer makes of the stubs. Results go to DIR (default $WORK/m3/stubs).
set -euo pipefail
source "$(dirname "$0")/../../scripts/common.sh"
source "$KIT/m3/paths.sh"
usage() { die "Usage: run.sh [--out DIR]"; }
HERE="$KIT/m3/stubs"
out="$M3_STUBS"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out="$2"; shift 2;;
    *) usage;;
  esac
done
ilc="$(linux_arm_bin)/coreclr/linux.arm.Release/ilc"
[[ -f "$ilc/ILCompiler.Compiler.dll" ]] || linux_arm_missing "ILCompiler assemblies"
aotsdk="$(linux_arm_aotsdk)"
framework="$(linux_arm_framework)"
shared=("$REPO"/.dotnet/shared/Microsoft.NETCore.App/*)
[[ -f "${shared[-1]}/System.Runtime.dll" ]] || die "No shared framework under $REPO/.dotnet"

rm -rf -- "${out:?}"
mkdir -p "$out"
csc -target:library -optimize+ -nostdlib -r:"$aotsdk/System.Private.CoreLib.dll" -r:"$framework/System.Runtime.dll" \
  -out:"$out/StubCases.dll" "$HERE/StubCases.cs"

host=(-nostdlib)
for lib in System.Private.CoreLib System.Runtime System.Collections System.Linq System.Console System.Runtime.Loader \
  System.Collections.Immutable System.Reflection.Metadata; do
  host+=(-r:"${shared[-1]}/$lib.dll")
done
for lib in ILCompiler.Compiler ILCompiler.RyuJit ILCompiler.TypeSystem ILCompiler.DependencyAnalysisFramework; do
  host+=(-r:"$ilc/$lib.dll")
done
csc -target:exe -optimize+ "${host[@]}" -out:"$out/StubHost.dll" "$HERE/StubHost.cs"
cat > "$out/StubHost.runtimeconfig.json" <<EOF
{ "runtimeOptions": { "tfm": "net$(basename "${shared[-1]}" | cut -d. -f1-2)",
  "framework": { "name": "Microsoft.NETCore.App", "version": "$(basename "${shared[-1]}")" } } }
EOF

"$REPO/.dotnet/dotnet" exec "$out/StubHost.dll" "$ilc" "$aotsdk" "$framework" "$out/StubCases.dll" "$out"
python3 -I "$HERE/check.py" --out "$out" --gate "$KIT/scripts/armv6-isa-check.py"
