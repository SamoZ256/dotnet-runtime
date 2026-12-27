#!/usr/bin/env bash
# Checks armv6-isa-check.py against fixtures: every negative must be flagged with exactly
# the expected kinds of violation, every positive must pass, and inputs it cannot check
# must fail with exit status 2. Needs no sysroot.
set -euo pipefail
source "$(dirname "$0")/common.sh"
out="$WORK/isa-selftest"
rm -rf "$out"
mkdir -p "$out/neg" "$out/pos" "$out/linked" "$out/nodbg" "$out/dup/1" "$out/dup/2"
check="$KIT/scripts/armv6-isa-check.py"
src="$KIT/smoke/isa"
armv6=(--target=arm-linux-gnueabihf -mcpu=arm1176jzf-s -marm -mfpu=vfp -mfloat-abi=hard)
armv7=(--target=arm-linux-gnueabihf -march=armv7-a -marm -mfpu=vfpv3-d16 -mfloat-abi=hard)
link=(ld.lld -static --build-id=sha1)

# Runs the checker and requires an exit status. Its output goes to $out/last.log.
expect_status() {
  local want="$1" rc=0
  shift
  "$check" "$@" > "$out/last.log" 2>&1 || rc=$?
  ! grep -q Traceback "$out/last.log" || die "armv6-isa-check.py crashed on $*; see $out/last.log"
  [[ "$rc" -eq "$want" ]] || die "armv6-isa-check.py $*: expected exit status $want, got $rc; see $out/last.log"
}

# Each line of FILE names an input (PATH, or PATH(MEMBER#N) for an archive member), the
# sorted kinds of violation it must have ('-' for none), and optionally a function that
# must have one of them.
verify_report() {
  python3 -I - "$1" "$2" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    report = json.load(f)
units = {}
for entry in report["inputs"]:
    for m in entry["members"]:
        name = entry["path"] if m["name"] is None else f"{entry['path']}({m['name']}#{m['index']})"
        units[name] = m["violations"]
errors = []
with open(sys.argv[2]) as f:
    for line in f:
        target, kinds, function = (line.rstrip("\n").split("\t") + [""])[:3]
        if target not in units:
            errors.append(f"{target}: not in the report")
            continue
        found = ",".join(sorted({v["kind"] for v in units[target]})) or "-"
        if found != kinds:
            errors.append(f"{target}: expected {kinds}, found {found}")
        if function and not any(v["function"] == function for v in units[target]):
            errors.append(f"{target}: nothing flagged in {function}")
print("\n".join(errors))
sys.exit(1 if errors else 0)
PY
}

expected="$out/negatives.tsv"
fallback="$out/fallback.tsv"
: > "$expected"
: > "$fallback"
instructions=()
i=0
explicit=0
while read -r kind fallback_kind insn; do
  [[ -n "$kind" && "$kind" != \#* ]] || continue
  i=$((i + 1))
  [[ "$fallback_kind" == undecodable ]] || explicit=$((explicit + 1))
  name="$out/neg/$(printf '%02d-%s' "$i" "${insn%% *}")"
  printf '%s\n' '.syntax unified' '.arch armv8.6-a' '.arch_extension mp' '.arch_extension sec' \
    '.arch_extension virt' '.arch_extension crc' '.arch_extension crypto' '.fpu crypto-neon-fp-armv8' \
    '.arm' '.text' '.global negative' '.type negative, %function' 'negative:' "    $insn" '    bx lr' > "$name.S"
  clang "${armv6[@]}" -c "$name.S" -o "$name.o"
  llvm-objcopy --remove-section=.ARM.attributes "$name.o"
  instructions+=("$name.o")
  printf '%s\t%s\tnegative\n' "$name.o" "$kind" >> "$expected"
  printf '%s\t%s\tnegative\n' "$name.o" "$fallback_kind" >> "$fallback"
done < "$src/negatives.txt"
[[ "$i" -gt 0 ]] || die "No negative instructions in $src/negatives.txt"
negatives=("${instructions[@]}")

for name in thumb1 thumb-label thumb-alias thunk textrel truncated-range misaligned-range misaligned-function \
  allow positives relocations; do
  clang "${armv6[@]}" -c "$src/$name.S" -o "$out/$name.o"
done
# Directives such as '.arch' do not change the build attributes clang writes.
clang "${armv7[@]}" -c "$src/v7-attributes.S" -o "$out/v7-attributes.o"
printf '%s\tthumb\t%s\n' "$out/thumb1.o" thumb1 "$out/thumb-label.o" thumb_label \
  "$out/thumb-alias.o" thumb_alias >> "$expected"
printf '%s\tattribute\n' "$out/v7-attributes.o" >> "$expected"
printf '%s\talignment,undecodable\ttruncated_range\n' "$out/truncated-range.o" >> "$expected"
negatives+=("$out/thumb1.o" "$out/thumb-label.o" "$out/thumb-alias.o" "$out/v7-attributes.o" "$out/truncated-range.o")

# A32 code at addresses that are not multiples of 4, in objects and linked files, and in a
# section whose alignment would not keep the offsets of its code aligned.
llvm-objcopy --set-section-alignment .text=2 "$out/positives.o" "$out/neg/align2.o"
for name in misaligned-range misaligned-function; do
  "${link[@]}" -e "${name//-/_}" "$out/$name.o" -o "$out/neg/$name"
  negatives+=("$out/$name.o" "$out/neg/$name")
  printf '%s\talignment\t%s\n' "$out/$name.o" "${name//-/_}" "$out/neg/$name" "${name//-/_}" >> "$expected"
done
negatives+=("$out/neg/align2.o")
printf '%s\talignment\n' "$out/neg/align2.o" >> "$expected"

# Objects that differ from ARM1176 code in one build attribute, and objects with values
# that ARM1176 code may have.
attribute_object() {
  printf '%s\n' '.syntax unified' '.arm' ".eabi_attribute $2, $3" '.text' 'nop' > "$1.S"
  clang "${armv6[@]}" -c "$1.S" -o "$1.o"
}
for attribute in Tag_CPU_arch:8 Tag_CPU_arch:10 Tag_CPU_arch:11 Tag_CPU_arch:14 Tag_THUMB_ISA_use:2 \
  Tag_FP_arch:3 Tag_WMMX_arch:1 Tag_Advanced_SIMD_arch:1 Tag_ABI_VFP_args:0 Tag_ABI_VFP_args:2 \
  Tag_FP_HP_extension:1 Tag_MPextension_use:1 Tag_DIV_use:2 Tag_Virtualization_use:2; do
  name="$out/neg/${attribute/:/-}"
  attribute_object "$name" "${attribute%:*}" "${attribute#*:}"
  negatives+=("$name.o")
  printf '%s\tattribute\n' "$name.o" >> "$expected"
done
attribute_positives=()
for attribute in Tag_CPU_arch:9 Tag_ABI_VFP_args:3 Tag_DIV_use:1 Tag_Virtualization_use:1; do
  name="$out/pos/${attribute/:/-}"
  attribute_object "$name" "${attribute%:*}" "${attribute#*:}"
  attribute_positives+=("$name.o")
done

for reloc in R_ARM_MOVW_ABS_NC R_ARM_MOVT_PREL R_ARM_THM_CALL R_ARM_TLS_GOTDESC; do
  printf '%s\n' '.syntax unified' '.arm' '.text' '.global relocated' '.type relocated, %function' \
    'relocated:' "    .reloc ., $reloc, external" '    nop' '    bx lr' > "$out/neg/$reloc.S"
  clang "${armv6[@]}" -c "$out/neg/$reloc.S" -o "$out/neg/$reloc.o"
  negatives+=("$out/neg/$reloc.o")
  printf '%s\trelocation\trelocated\n' "$out/neg/$reloc.o" >> "$expected"
done

# Without a symbol table nothing tells code from data.
llvm-objcopy --strip-all "$out/positives.o" "$out/neg/stripped.o"
negatives+=("$out/neg/stripped.o")
printf '%s\tunclassified\n' "$out/neg/stripped.o" >> "$expected"

# The ARMv7 object takes no part in the branch, yet it makes lld use MOVW/MOVT.
"${link[@]}" "$out/thunk.o" "$out/thumb1.o" "$out/v7-attributes.o" -o "$out/neg/thunk-v7"
"${link[@]}" "$out/thunk.o" "$out/thumb1.o" -o "$out/neg/thunk-v6"
negatives+=("$out/neg/thunk-v7" "$out/neg/thunk-v6")
printf '%s\tthumb,undecodable\t__ARMv7ABSLongThunk_thumb1\n' "$out/neg/thunk-v7" >> "$expected"
printf '%s\tthumb\tthumb1\n' "$out/neg/thunk-v6" >> "$expected"

# lld marks an executable soft-float unless an input declares VFP argument passing. The
# EABI version is the top byte of e_flags.
"${link[@]}" -e v7_attributes "$out/v7-attributes.o" -o "$out/neg/soft-float"
"${link[@]}" -e positives "$out/positives.o" -o "$out/neg/eabi4"
printf '\x04' | dd of="$out/neg/eabi4" bs=1 seek=39 conv=notrunc status=none
negatives+=("$out/neg/soft-float" "$out/neg/eabi4")
printf '%s\telf-flags\n' "$out/neg/soft-float" "$out/neg/eabi4" >> "$expected"

# lld marks text relocations with both DT_TEXTREL and DF_TEXTREL, and each must suffice.
# 'keep_textrel_marker FILE DT_TEXTREL' clears DF_TEXTREL; 'keep_textrel_marker FILE
# DF_TEXTREL' turns the DT_TEXTREL entry into DT_DEBUG.
keep_textrel_marker() {
  python3 -I - "$@" <<'PY'
import struct
import sys

path, keep = sys.argv[1:]
with open(path, "rb") as f:
    data = bytearray(f.read())
shoff, = struct.unpack_from("<I", data, 32)
shnum, = struct.unpack_from("<H", data, 48)
for i in range(shnum):
    _, kind, _, _, offset, size = struct.unpack_from("<6I", data, shoff + 40 * i)
    if kind != 6:  # SHT_DYNAMIC
        continue
    for pos in range(offset, offset + size, 8):
        tag, value = struct.unpack_from("<iI", data, pos)
        if tag == 30 and keep == "DT_TEXTREL":
            struct.pack_into("<I", data, pos + 4, value & ~4)
        elif tag == 22 and keep == "DF_TEXTREL":
            struct.pack_into("<i", data, pos, 21)
with open(path, "wb") as f:
    f.write(data)
PY
}
ld.lld -shared -z notext "$out/textrel.o" -o "$out/neg/textrel.so"
for marker in DT_TEXTREL DF_TEXTREL; do
  cp "$out/neg/textrel.so" "$out/neg/$marker.so"
  keep_textrel_marker "$out/neg/$marker.so" "$marker"
  llvm-readelf -d "$out/neg/$marker.so" > "$out/neg/$marker.dynamic"
  [[ "$(grep -c TEXTREL "$out/neg/$marker.dynamic")" -eq 1 ]] || die "$marker.so must have one text relocation marker; see $out/neg/$marker.dynamic"
done
negatives+=("$out/neg/textrel.so" "$out/neg/DT_TEXTREL.so" "$out/neg/DF_TEXTREL.so")
printf '%s\ttextrel\n' "$out/neg/textrel.so" "$out/neg/DT_TEXTREL.so" "$out/neg/DF_TEXTREL.so" >> "$expected"

expect_status 1 --json "$out/negatives.json" "${negatives[@]}"
verify_report "$out/negatives.json" "$expected" || die "Negative fixtures were not flagged as expected; see $out/negatives.json"

# Positives, also as a stripped executable with its symbols in a separate file.
clang "${armv6[@]}" -O2 -fPIC -ffreestanding -c "$src/positive.c" -o "$out/pos/positive-c.o"
"${link[@]}" -e positives "$out/positives.o" -o "$out/linked/app.full"
llvm-objcopy --only-keep-debug "$out/linked/app.full" "$out/linked/app.dbg"
llvm-objcopy --strip-all "$out/linked/app.full" "$out/linked/app"
cp "$out/linked/app" "$out/nodbg/app"
positives=("$out/positives.o" "$out/pos/positive-c.o" "$out/linked/app.full" "$out/linked/app"
  "${attribute_positives[@]}")
expect_status 0 "${positives[@]}"
expect_status 0 --symbols "$out/linked/app.dbg" "$out/nodbg/app"
expect_status 2 "$out/nodbg/app"
expect_status 2 --symbols "$out/linked/app.dbg" "$out/positives.o"
# The symbol file of another executable, without a build ID to tell them apart, and one
# with the same layout under another build ID.
llvm-objcopy --only-keep-debug --remove-section=.note.gnu.build-id "$out/neg/thunk-v7" "$out/neg/thunk-v7.dbg"
expect_status 2 --symbols "$out/neg/thunk-v7.dbg" "$out/nodbg/app"
grep -q 'symbol file does not match' "$out/last.log" || die "Section mismatch not reported; see $out/last.log"
ld.lld -static --build-id="0x$(printf '%040d' 1)" -e positives "$out/positives.o" -o "$out/linked/other.full"
llvm-objcopy --only-keep-debug "$out/linked/other.full" "$out/linked/other.dbg"
expect_status 2 --symbols "$out/linked/other.dbg" "$out/nodbg/app"
grep -q 'different build ID' "$out/last.log" || die "Build ID mismatch not reported; see $out/last.log"
expect_status 0 --attributes-only "$out/nodbg/app" "$out/thumb1.o"
expect_status 1 --attributes-only "$out/v7-attributes.o"

# --relocations armv6 accepts the relocations of relocations.S and rejects those of other
# types or in other places, which pass without the option, as well as the forbidden ones.
llvm-readelf -r "$out/relocations.o" > "$out/relocations.relocs"
types="$(grep -oE 'R_ARM_[A-Z0-9_]+' "$out/relocations.relocs" | sort -u | xargs)"
[[ "$types" == "R_ARM_ABS32 R_ARM_CALL R_ARM_JUMP24 R_ARM_NONE R_ARM_PREL31 R_ARM_REL32" ]] ||
  die "relocations.o has the relocation types '$types'; see $out/relocations.relocs"
expect_status 0 --relocations armv6 --require-vfp-args "$out/relocations.o"
policy=()
: > "$out/policy.tsv"
# NAME FUNCTION LINE...: an object whose LINEs follow a function and place one relocation.
relocation_object() {
  local name="$1" function="$2"
  shift 2
  printf '%s\n' '.syntax unified' '.arm' '.text' '.global relocated' '.type relocated, %function' \
    'relocated:' '    bx lr' "$@" > "$out/neg/$name.S"
  clang "${armv6[@]}" -c "$out/neg/$name.S" -o "$out/neg/$name.o"
  policy+=("$out/neg/$name.o")
  printf '%s\trelocation\t%s\n' "$out/neg/$name.o" "$function" >> "$out/policy.tsv"
}
relocation_object abs32-code relocated '    .reloc ., R_ARM_ABS32, external' '    .word 0'
relocation_object prel31-data '' '.data' '    .reloc ., R_ARM_PREL31, external' '    .word 0'
relocation_object got-prel relocated '    .reloc ., R_ARM_GOT_PREL, external' '    .word 0'
relocation_object rel32-code relocated '    .reloc ., R_ARM_REL32, external' '    .inst 0'
relocation_object call-data relocated '    .reloc ., R_ARM_CALL, external' '    .word 0xebfffffe'
relocation_object call-conditional relocated '    .reloc ., R_ARM_CALL, external' '    .inst 0x1bfffffe'
expect_status 0 "${policy[@]}"
policy_only="${#policy[@]}"
for reloc in R_ARM_MOVW_ABS_NC R_ARM_THM_CALL; do
  policy+=("$out/neg/$reloc.o")
  printf '%s\trelocation\trelocated\n' "$out/neg/$reloc.o" >> "$out/policy.tsv"
done
expect_status 1 --relocations armv6 --json "$out/policy.json" "${policy[@]}"
verify_report "$out/policy.json" "$out/policy.tsv" || die "Relocations outside the armv6 policy were not flagged as expected; see $out/policy.json"

# --require-vfp-args rejects objects that do not declare VFP argument passing, which pass
# without the option. It does not apply to linked files.
printf '%s\n' '.syntax unified' '.arm' '.text' 'nop' > "$out/neg/vfp-args-none.S"
clang "${armv6[@]}" -c "$out/neg/vfp-args-none.S" -o "$out/neg/vfp-args-none.o"
vfp_args=("$out/neg/vfp-args-none.o" "$out/pos/Tag_ABI_VFP_args-3.o")
printf '%s\tattribute\n' "${vfp_args[@]}" > "$out/vfp-args.tsv"
expect_status 0 "${vfp_args[@]}"
expect_status 1 --require-vfp-args --json "$out/vfp-args.json" "${vfp_args[@]}"
verify_report "$out/vfp-args.json" "$out/vfp-args.tsv" || die "Objects without VFP argument passing were not flagged; see $out/vfp-args.json"
expect_status 0 --require-vfp-args "$out/positives.o" "$out/pos/positive-c.o" "$out/linked/app.full"

# LLVM might one day decode some of these instructions for ARM1176. With a disassembler
# that accepts every extension, the explicit rules alone must flag each negative
# instruction and still accept the positives.
cat > "$out/llvm-mc-any" <<'SH'
#!/usr/bin/env bash
args=()
for arg in "$@"; do
  case "$arg" in -triple=*|-mcpu=*|-mattr=*) ;; *) args+=("$arg");; esac
done
exec llvm-mc "${args[@]}" -triple=armv8.6a-linux-gnueabihf \
  -mattr=+neon,+crypto,+crc,+fp-armv8,+mp,+virtualization,+trustzone,+fullfp16,+fp16fml,+ras,+sb,+dotprod,+i8mm,+bf16
SH
chmod +x "$out/llvm-mc-any"
LLVM_MC="$out/llvm-mc-any" expect_status 1 --json "$out/fallback.json" "${instructions[@]}"
verify_report "$out/fallback.json" "$fallback" || die "The explicit rules missed instructions; see $out/fallback.json"
LLVM_MC="$out/llvm-mc-any" expect_status 0 "${positives[@]}"

# Archive members are reported by position; two of them have the same name.
cp "$out/thumb1.o" "$out/dup/1/dup.o"
cp "${negatives[0]}" "$out/dup/2/dup.o"
cp "$out/positives.o" "$out/dup/a-member-name-longer-than-sixteen-bytes.o"
llvm-ar qc --format=gnu "$out/dup.a" "$out/dup/1/dup.o" "$out/dup/2/dup.o" "$out/dup/a-member-name-longer-than-sixteen-bytes.o"
printf '%s\t%s\n' "$out/dup.a(dup.o#1)" thumb "$out/dup.a(dup.o#2)" undecodable \
  "$out/dup.a(a-member-name-longer-than-sixteen-bytes.o#3)" - > "$out/archive.tsv"
expect_status 1 --json "$out/archive.json" "$out/dup.a"
verify_report "$out/archive.json" "$out/archive.tsv" || die "Archive members were not reported as expected; see $out/archive.json"

# An allowlist entry must match exactly, as often as it says, in each input its file
# pattern names; other inputs ignore it.
allowlist() {
  local common='"function": "save_high", "kind": "undecodable", "justification": "Self-test."'
  printf '{"entries": [{%s, %s, "reference": "eng/armv6/smoke/isa/allow.S"}]}\n' "$2" "$common" > "$out/allowlist-$1.json"
}
llvm-ar qc --format=gnu "$out/allow2.a" "$out/allow.o" "$out/allow.o"
allowlist exact '"file": "*/allow.o", "words": ["ecc00b20"], "count": 1'
allowlist fewer '"file": "*/allow.o", "count": 2'
allowlist more '"file": "*/allow2.a", "member": "allow.o", "count": 1'
allowlist word '"file": "*/allow.o", "words": ["ecd00b20"], "count": 1'
allowlist member '"file": "*/allow2.a", "member": "other.o", "count": 2'
expect_status 0 --allowlist "$out/allowlist-exact.json" --json "$out/allowlist.json" "$out/allow.o"
python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); sys.exit(len(r["allowlisted"]) != 1)' \
  "$out/allowlist.json" || die "The allowlisted violation is missing from $out/allowlist.json"
expect_status 1 --allowlist "$out/allowlist-fewer.json" "$out/allow.o"
grep -q 'match count differs: expected 2, found 1' "$out/last.log" || die "Count mismatch not reported; see $out/last.log"
expect_status 1 --allowlist "$out/allowlist-more.json" "$out/allow2.a"
grep -q 'match count differs: expected 1, found 2' "$out/last.log" || die "Count mismatch not reported; see $out/last.log"
for name in word member; do
  expect_status 1 --allowlist "$out/allowlist-$name.json" "$out/allow.o" "$out/allow2.a"
  grep -q 'stale entry' "$out/last.log" || die "Stale entry not reported; see $out/last.log"
done
expect_status 0 --allowlist "$out/allowlist-fewer.json" "$out/positives.o"
expect_status 1 "$out/allow.o"

# Inputs that cannot be checked.
head -c 100 "$out/positives.o" > "$out/truncated.o"
printf '!<arch>\nnot a member header\n' > "$out/broken.a"
for input in "$src/positives.S" "$out/truncated.o" "$out/broken.a" "$(command -v clang)" "$out/missing.o"; do
  expect_status 2 "$input"
done

{
  printf 'PASS armv6-isa-check.py: %d negative fixtures flagged as expected, the explicit rules alone flag %d of them, ' \
    "${#negatives[@]}" "$explicit"
  printf '%d more outside --relocations armv6, %d without VFP argument passing; positives accepted\n' \
    "$policy_only" "${#vfp_args[@]}"
} | tee "$out/result.txt"
