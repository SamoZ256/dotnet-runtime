#!/usr/bin/env bash
# Builds the M2 method corpus and the host oracle:
#
#   corpus/build.sh
#
# $M2/corpus gets the corpus libraries (compiled for linux-arm), Stress.cs from stress.py
# (seed M2_SEED, default 1), manifest.tsv (bringup.tsv and the generated rows) and
# methods.jsonl, the oracle's listing of every corpus method, which the manifest is checked
# against. $M2/oracle gets Oracle.dll, built for the host runtime of the repository's SDK.
set -euo pipefail
source "$(dirname "$0")/../../scripts/common.sh"
source "$KIT/m2/paths.sh"
here="$KIT/m2/corpus"
out="$M2_CORPUS"
oracle="$M2/oracle"
framework="$(linux_arm_framework)"
[[ -f "$AOTSDK/System.Private.CoreLib.dll" ]] || die "No NativeAOT SDK at $AOTSDK"
rm -rf -- "${out:?}" "${oracle:?}"
mkdir -p "$out" "$oracle"

refs=(-nostdlib -r:"$AOTSDK/System.Private.CoreLib.dll")
for lib in System.Runtime System.Console System.Runtime.InteropServices; do
  refs+=(-r:"$framework/$lib.dll")
done
library() {
  local name="$1"; shift
  csc -target:library -optimize+ -unsafe -warn:0 "${refs[@]}" -out:"$out/$name.dll" "$@"
}

declare -A groups=()
while read -r file assembly; do
  [[ -n "$file" && "$file" != \#* ]] || continue
  source_file="$REPO/src/tests/JIT/CodeGenBringUpTests/$file"
  [[ -f "$source_file" ]] || die "$file is not in src/tests/JIT/CodeGenBringUpTests"
  groups[${assembly:-BringUp}]+="$source_file"$'\n'
done < "$here/bringup.txt"
for assembly in "${!groups[@]}"; do
  mapfile -t files < <(printf '%s' "${groups[$assembly]}")
  library "$assembly" "$here/Xunit.cs" "${files[@]}"
done

"$here/stress.py" --seed "${M2_SEED:-1}" "$out"
library Stress "$out/Stress.cs"
{
  grep -v '^#' "$here/bringup.tsv"
  cat "$out/stress.tsv"
} > "$out/manifest.tsv"

shared=("$REPO"/.dotnet/shared/Microsoft.NETCore.App/*)
[[ -f "${shared[-1]}/System.Runtime.dll" ]] || die "No shared framework under $REPO/.dotnet"
host=(-nostdlib)
for lib in System.Private.CoreLib System.Runtime System.Console System.Linq System.Collections \
  System.Runtime.InteropServices; do
  host+=(-r:"${shared[-1]}/$lib.dll")
done
csc -target:exe -optimize+ -nullable:enable "${host[@]}" -out:"$oracle/Oracle.dll" "$KIT/m2/oracle/Oracle.cs"
cat > "$oracle/Oracle.runtimeconfig.json" <<EOF
{ "runtimeOptions": { "tfm": "net$(basename "${shared[-1]}" | cut -d. -f1-2)",
  "framework": { "name": "Microsoft.NETCore.App", "version": "$(basename "${shared[-1]}")" } } }
EOF

corpus_libraries=()
for dll in "$out"/*.dll; do corpus_libraries+=("$dll"); done
"$DOTNET" exec "$oracle/Oracle.dll" list "${corpus_libraries[@]}" > "$out/methods.jsonl"
"$here/manifest.py" check "$out/manifest.tsv" "$out/methods.jsonl"
