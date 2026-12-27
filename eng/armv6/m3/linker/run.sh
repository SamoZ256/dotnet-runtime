#!/usr/bin/env bash
# Linker conformance of the A32 branches, calls and address islands of the ARMv6 JIT and
# ILC. The fixtures in this directory are assembled for ARMv6KZ with VFPv2 and linked with
# harness.c into PIE executables with -z text against the armv6 sysroot, by ld.lld through
# armv6-cc (the supported linker) and by GNU ld (-fuse-ld=bfd). Every object and executable
# goes through armv6-isa-check.py, and the executables run under qemu-arm -cpu arm1176,
# apart from GNU ld's one with Thumb code. Positive rows must pass with both linkers;
# negative rows must fail for the reason they check. Each row prints what it proves about
# the linkers as 'fact' lines, which are also collected in $WORK/m3/linker/facts.txt.
#
#   run.sh [ROW...]   run the rows (default: all); output in $WORK/m3/linker/ROW/
set -euo pipefail
source "$(dirname "$0")/../../scripts/common.sh"
source "$KIT/m3/paths.sh"
positive=(near plt island far)
negative=(island-mapping call-cond abs32-text thumb-jump24 v7-input)
src="$KIT/m3/linker"
obj="$M3_LINKER/obj"
facts="$M3_LINKER/facts.txt"
# More than the 32 MiB that B and BL reach.
far_padding=0x2100000

linker_name() { if [[ "$1" == lld ]]; then echo lld; else echo "GNU ld"; fi; }
fact() { echo "fact $row: $*" | tee -a "$facts"; }

assemble() {
  local name="$1"
  shift
  arm-linux-gnueabihf-as -march=armv6kz -mfpu=vfp -mfloat-abi=hard --noexecstack -I "$src" "$@" \
    "$src/$name.S" -o "$obj/$name.o"
}

# Each relocation of an executable section of $obj/NAME.o: place, type and symbol.
relocations() { python3 -I "$src/inspect.py" relocations "$obj/$1.o" | tr '\t' ' '; }
# LABEL MNEMONIC TARGET for the branch at each LABEL of an executable.
branches() { python3 -I "$src/inspect.py" branches "$@" | cut -f1,3,4 | tr '\t' ' '; }
# The words of the branches at the LABELs of an executable.
branch_words() { python3 -I "$src/inspect.py" branches "$@" | cut -f2 | xargs; }
veneers() { python3 -I "$src/inspect.py" veneers "$1"; }

# Requires the output of COMMAND to be the lines on stdin.
expect() {
  local what="$1" expected actual
  shift
  expected="$(cat)"
  actual="$("$@")"
  [[ "$actual" == "$expected" ]] || die "Unexpected $what:"$'\n'"$actual"$'\n'"expected:"$'\n'"$expected"
}

# Links the harness and the ARGs (objects and options) into $out/NAME.LINKER, a PIE with
# -z text that exports the fixtures' symbols to the harness. The linker's messages go to
# $out/NAME.LINKER.log.
link() {
  local linker="$1" exe="$out/$2.$1"
  shift 2
  "$KIT/scripts/armv6-cc" -fuse-ld="$linker" -pie -Wl,-z,text -Wl,--export-dynamic -o "$exe" \
    "$obj/harness.o" "$@" > "$exe.log" 2>&1
}
must_link() {
  link "$@" || { cat "$out/$2.$1.log"; die "$(linker_name "$1") did not link $2"; }
}
# LINKER NAME MESSAGE ARG...: the link must fail with MESSAGE.
must_not_link() {
  local linker="$1" name="$2" message="$3"
  shift 3
  ! link "$linker" "$name" "$@" || die "$(linker_name "$linker") linked $name"
  grep -Fq -- "$message" "$out/$name.$linker.log" ||
    { cat "$out/$name.$linker.log"; die "$(linker_name "$linker") did not report '$message' for $name"; }
}

# LOG ARG...: the ISA gate must pass the ARGs (options and files).
gate_passes() {
  local log="$1"
  shift
  "$KIT/scripts/armv6-isa-check.py" "$@" > "$log" 2>&1 || { cat "$log"; die "The ISA gate rejects $*"; }
}
# LOG KINDS ARG...: the ISA gate must find violations of exactly the KINDS (sorted, comma
# separated) in the ARGs.
gate_flags() {
  local log="$1" kinds="$2" rc=0 found
  shift 2
  "$KIT/scripts/armv6-isa-check.py" --json "$log.json" "$@" > "$log" 2>&1 || rc=$?
  [[ "$rc" -eq 1 ]] || { cat "$log"; die "Expected the ISA gate to reject $*, got exit status $rc"; }
  found="$(python3 -I -c 'import json, sys; print(",".join(sorted(json.load(open(sys.argv[1]))["totals"])))' "$log.json")"
  [[ "$found" == "$kinds" ]] || { cat "$log"; die "The ISA gate found $found in $*, expected $kinds"; }
}
# LOG TEXT: the first violation in LOG that contains TEXT, without the file name.
gate_reported() {
  grep -Fq -- "$2" "$1" || { cat "$1"; die "The ISA gate did not report '$2'"; }
  grep -F -- "$2" "$1" | head -1 | sed -E 's/^[^:]*: //'
}
# LOG KIND: the texts of the violations of KIND in LOG.
gate_texts() { sed -nE "s/^.*: $2: //p" "$1" | paste -sd ',' | sed 's/,/, /g'; }

# EXE CASE...: runs the harness cases on arm1176, which must all pass. The output is in
# EXE.out.
run() {
  local exe="$1" cases
  shift
  cases="$(printf '%s\n' "$@" | grep -cxE 'call|address|probe')"
  ARM_PROFILE=armv6 "$KIT/scripts/qemu-run.sh" "$exe" "$@" > "$exe.out" 2>&1 ||
    { cat "$exe.out"; die "${exe##*/} failed on arm1176"; }
  [[ "$(grep -c '^PASS ' "$exe.out")" -eq "$cases" ]] || { cat "$exe.out"; die "${exe##*/} did not pass $cases cases"; }
  sed "s/^/arm1176, ${exe##*/}: /" "$exe.out"
}
# OUTPUT FUNCTION: the distance from FUNCTION in the output of its case.
distance() { sed -nE "s/.* ([+-][0-9]+) bytes from $2\$/\\1/p" "$1" | head -1; }

prepare() {
  local name
  rm -rf "$M3_LINKER"
  mkdir -p "$obj"
  for name in extern near call-cond plt island island-unmapped abs32 thumb; do
    assemble "$name"
  done
  assemble far --defsym FAR_PADDING="$far_padding"
  arm-linux-gnueabihf-as -march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard --noexecstack "$src/v7.S" -o "$obj/v7.o"
  "$KIT/scripts/armv6-cc" -O2 -fPIE -Wall -Wextra -Werror -c "$src/harness.c" -o "$obj/harness.o"
  gate_passes "$obj/harness.isa.log" --require-vfp-args "$obj/harness.o"
  {
    echo "ld.lld: $("$(armv6_linker lld)" --version | head -1)"
    echo "GNU ld: $("$(armv6_linker bfd)" --version | head -1)"
    echo "GNU as: $(arm-linux-gnueabihf-as --version | head -1)"
    qemu-arm --version | head -1
  } | tee "$facts"
}

row_near() {
  local linker name exe
  expect "relocations of near.o" relocations near <<'EOF'
near_bl_site R_ARM_CALL near_target
near_b_site R_ARM_JUMP24 near_target
near_blne_site R_ARM_JUMP24 near_target
near_bne_site R_ARM_JUMP24 near_target
EOF
  fact "GNU as: bl to a symbol in another object gets R_ARM_CALL; b, blne and bne get R_ARM_JUMP24"
  gate_passes "$out/objects.isa.log" --relocations armv6 --require-vfp-args "$obj/near.o" "$obj/extern.o"
  for linker in lld bfd; do
    name="$(linker_name "$linker")"
    exe="$out/near.$linker"
    must_link "$linker" near "$obj/near.o" "$obj/extern.o"
    expect "branches of near.$linker" branches "$exe" near_bl_site near_b_site near_blne_site near_bne_site <<'EOF'
near_bl_site bl near_target
near_b_site b near_target
near_blne_site blne near_target
near_bne_site bne near_target
EOF
    [[ -z "$(veneers "$exe")" ]] || die "$name added veneers to near.$linker"
    gate_passes "$exe.isa.log" "$exe"
    run "$exe" call near_bl 0 5a call near_b 0 5a call near_blne 1 5a call near_blne 0 0 call near_bne 1 5a \
      call near_bne 0 0
    fact "$name: R_ARM_CALL and R_ARM_JUMP24 within reach become direct bl, b, blne and bne to near_target" \
      "($(branch_words "$exe" near_bl_site near_b_site near_blne_site near_bne_site)), keeping the conditions;" \
      "no veneers; the 6 calls give the expected results on arm1176"
  done
}

row_plt() {
  local linker name exe address entry
  expect "relocations of plt.o" relocations plt <<'EOF'
plt_bl_site R_ARM_CALL strlen
plt_b_site R_ARM_JUMP24 strlen
EOF
  gate_passes "$out/objects.isa.log" --relocations armv6 --require-vfp-args "$obj/plt.o"
  for linker in lld bfd; do
    name="$(linker_name "$linker")"
    exe="$out/plt.$linker"
    must_link "$linker" plt "$obj/plt.o"
    python3 -I "$src/inspect.py" branches "$exe" plt_bl_site plt_b_site > "$exe.branches"
    [[ "$(cut -f3 "$exe.branches" | xargs)" == "bl b" && "$(cut -f4 "$exe.branches" | sort -u)" == .plt+* &&
      "$(cut -f4 "$exe.branches" | sort -u | wc -l)" -eq 1 ]] ||
      { cat "$exe.branches"; die "plt.$linker does not branch to one PLT entry"; }
    llvm-readelf -r "$exe" > "$exe.relocs"
    grep -Eq 'R_ARM_JUMP_SLOT +[0-9a-f]+ +strlen' "$exe.relocs" || die "plt.$linker has no R_ARM_JUMP_SLOT for strlen"
    address="$(cut -f5 "$exe.branches" | head -1)"
    llvm-objdump -d --no-show-raw-insn --start-address="$address" --stop-address="$((address + 12))" "$exe" |
      sed -nE 's/^ +[0-9a-f]+:\s+//p' | tr -s ' \t' ' ' > "$exe.entry"
    [[ "$(wc -l < "$exe.entry")" -eq 3 ]] && ! grep -vEq '^(add|ldr) (r12|pc),' "$exe.entry" ||
      { cat "$exe.entry"; die "The PLT entry of strlen in plt.$linker writes other registers than r12 and pc"; }
    entry="$(paste -sd ';' "$exe.entry" | sed 's/;/; /g')"
    gate_passes "$exe.isa.log" "$exe"
    run "$exe" call plt_bl 0 24 call plt_b 0 24
    fact "$name: bl and b to strlen in libc go to its PLT entry $(cut -f4 "$exe.branches" | head -1)" \
      "($(branch_words "$exe" plt_bl_site plt_b_site)) with R_ARM_JUMP_SLOT strlen; the entry, '$entry'," \
      "writes only r12 and pc; strlen returns the expected length on arm1176"
  done
}

row_island() {
  local linker name exe
  expect "relocations of island.o" relocations island <<'EOF'
island_code+0xc R_ARM_REL32 code_target
island_data+0xc R_ARM_REL32 data_target
island_extern+0xc R_ARM_REL32 extern_data
EOF
  gate_passes "$out/objects.isa.log" --relocations armv6 --require-vfp-args "$obj/island.o" "$obj/extern.o"
  fact "GNU as: the island word '.word SYM - .' gets R_ARM_REL32 with addend 0 in a \$d range; the ISA gate" \
    "with --relocations armv6 accepts island.o"
  for linker in lld bfd; do
    name="$(linker_name "$linker")"
    exe="$out/island.$linker"
    must_link "$linker" island "$obj/island.o" "$obj/extern.o"
    gate_passes "$exe.isa.log" "$exe"
    run "$exe" address island_code code_target address island_data data_target address island_extern extern_data
    fact "$name: R_ARM_REL32 in .text links with -z text and no text relocation; on arm1176 the islands load" \
      "the addresses that dlsym finds for a function in another section ($(distance "$exe.out" island_code) bytes" \
      "away), data in .data ($(distance "$exe.out" island_data)) and data in another object" \
      "($(distance "$exe.out" island_extern))"
  done
}

row_island_mapping() {
  local linker name exe
  gate_passes "$out/unmapped.isa.log" "$obj/island-unmapped.o"
  fact "without --relocations, the ISA gate passes island-unmapped.o: its unlinked word 00000000 decodes as" \
    "andeq r0, r0, r0"
  gate_flags "$out/unmapped.policy.log" relocation --relocations armv6 "$obj/island-unmapped.o"
  fact "--relocations armv6 flags it:" \
    "$(gate_reported "$out/unmapped.policy.log" 'R_ARM_REL32 unmapped_target: a word outside $d ranges')"
  for linker in lld bfd; do
    name="$(linker_name "$linker")"
    exe="$out/unmapped.$linker"
    must_link "$linker" unmapped "$obj/island-unmapped.o"
    run "$exe" address unmapped_island unmapped_target
    gate_flags "$exe.isa.log" undecodable "$exe"
    fact "$name: the island without \$d loads unmapped_target on arm1176, but the ISA gate decodes its linked" \
      "word: $(gate_reported "$exe.isa.log" '<unmapped_island+0xc>: undecodable: fffffff0')"
  done
}

row_far() {
  local linker name exe veneer form kind count targets plt
  expect "relocations of far.o" relocations far <<'EOF'
far_bl_site R_ARM_CALL far_probe
far_bl_return+0xc R_ARM_REL32 probe_record
far_b_site R_ARM_JUMP24 far_probe
far_b_return+0xc R_ARM_REL32 probe_record
island_far+0xc R_ARM_REL32 far_probe
far_probe+0x10 R_ARM_REL32 probe_record
EOF
  gate_passes "$out/objects.isa.log" --relocations armv6 --require-vfp-args "$obj/far.o"
  for linker in lld bfd; do
    name="$(linker_name "$linker")"
    exe="$out/far.$linker"
    if [[ "$linker" == lld ]]; then
      veneer=__ARMv4PILongBXThunk_far_probe form='__ARMv4PILongBXThunk_[^\t]+\t[^\t]+\te59fc004 e08fc00c e12fff1c [0-9a-f]{8}\t'
    else
      veneer=__far_probe_veneer form='__[^\t]+_veneer\t[^\t]+\te59fc000 e08ff00c [0-9a-f]{8}\t'
    fi
    must_link "$linker" far "$obj/far.o"
    expect "branches of far.$linker" branches "$exe" far_bl_site far_b_site <<EOF
far_bl_site bl $veneer
far_b_site b $veneer
EOF
    veneers "$exe" > "$exe.veneers"
    grep -Pq "^$veneer\t.*\tfar_probe\$" "$exe.veneers" || { cat "$exe.veneers"; die "$veneer does not branch to far_probe"; }
    ! grep -vPq "^$form" "$exe.veneers" || { cat "$exe.veneers"; die "far.$linker has veneers of another form"; }
    gate_passes "$exe.isa.log" "$exe"
    run "$exe" probe far_bl far_bl_return probe far_b far_b_return address island_far far_probe
    [[ "$(distance "$exe.out" far_bl)" -gt 33554432 && "$(distance "$exe.out" island_far)" -gt 33554432 ]] ||
      die "far_probe is within 32 MiB of its callers in far.$linker"
    count="$(wc -l < "$exe.veneers")"
    kind="$(grep -P "^$veneer\t" "$exe.veneers" | cut -f3)"
    targets="$(cut -f4 "$exe.veneers" | grep -v '^\.plt+' | paste -sd ',' | sed 's/,/, /g')"
    plt="$(cut -f4 "$exe.veneers" | grep -c '^\.plt+' || true)"
    [[ "$plt" -eq 0 ]] || targets+=" and $plt PLT entries"
    fact "$name: bl and b to far_probe, $(distance "$exe.out" far_bl) bytes away, go through $veneer ($kind)," \
      "which branches to far_probe; at far_probe, r0-r11, sp and lr are as before the branch, and r12 is" \
      "$(sed -nE 's/^PASS probe far_bl: .*; r12 ([^;]+);.*/\1/p' "$exe.out") (it was 0xac)"
    fact "$name: veneers in all: $count, of this form, which writes only r12 and pc; to $targets"
    fact "$name: the island in island_far loads far_probe, $(distance "$exe.out" island_far) bytes away"
  done
}

row_call_cond() {
  local linker name exe mnemonic
  expect "relocations of call-cond.o" relocations call-cond <<'EOF'
call_cond_site R_ARM_CALL near_target
EOF
  gate_flags "$out/callcond.policy.log" relocation --relocations armv6 "$obj/call-cond.o"
  fact "--relocations armv6 flags it:" \
    "$(gate_reported "$out/callcond.policy.log" 'R_ARM_CALL near_target: a conditional instruction')"
  for linker in lld bfd; do
    name="$(linker_name "$linker")"
    exe="$out/callcond.$linker"
    must_link "$linker" callcond "$obj/call-cond.o" "$obj/extern.o"
    if [[ "$linker" == lld ]]; then
      mnemonic=bl
      printf '%s\n' 'PASS call call_cond(1) = 0x5a, expected 0x5a' 'FAIL call call_cond(0) = 0x5a, expected 0' > "$exe.expected"
    else
      mnemonic=bleq
      printf '%s\n' 'FAIL call call_cond(1) = 0, expected 0x5a' 'FAIL call call_cond(0) = 0x5a, expected 0' > "$exe.expected"
    fi
    expect "branches of callcond.$linker" branches "$exe" call_cond_site <<<"call_cond_site $mnemonic near_target"
    gate_passes "$exe.isa.log" "$exe"
    ARM_PROFILE=armv6 "$KIT/scripts/qemu-run.sh" "$exe" call call_cond 1 5a call call_cond 0 0 > "$exe.out" 2>&1 || true
    diff "$exe.expected" "$exe.out" || die "callcond.$linker did not behave as $mnemonic"
    fact "$name: writes R_ARM_CALL on blne as $mnemonic ($(branch_words "$exe" call_cond_site)), so" \
      "$(grep -c FAIL "$exe.out") of 2 calls go wrong on arm1176: BLcc needs R_ARM_JUMP24"
  done
}

row_abs32_text() {
  local linker name exe
  gate_passes "$out/abs32.isa.log" "$obj/abs32.o"
  gate_flags "$out/abs32.policy.log" relocation --relocations armv6 "$obj/abs32.o"
  fact "the ISA gate passes abs32.o, and --relocations armv6 flags it:" \
    "$(gate_reported "$out/abs32.policy.log" 'R_ARM_ABS32 extern_data: absolute address in an executable section')"
  must_not_link lld abs32 "relocation R_ARM_ABS32 cannot be used against symbol 'extern_data'; recompile with -fPIC" \
    "$obj/abs32.o" "$obj/extern.o"
  fact "lld: $(grep -m1 'error:' "$out/abs32.lld.log" | sed 's/^.*error: //')"
  must_not_link bfd abs32 "read-only segment has dynamic relocations" "$obj/abs32.o" "$obj/extern.o"
  fact "GNU ld: $(grep -m1 'warning: relocation' "$out/abs32.bfd.log" | sed 's/^.*warning: //'); with -z text," \
    "$(grep -m1 'read-only segment' "$out/abs32.bfd.log" | sed 's/^.*ld\.bfd: //')"
  for linker in lld bfd; do
    name="$(linker_name "$linker")"
    exe="$out/abs32-notext.$linker"
    must_link "$linker" abs32-notext "$obj/abs32.o" "$obj/extern.o" -Wl,-z,notext
    llvm-readelf -d "$exe" | grep -q TEXTREL || die "abs32-notext.$linker has no DT_TEXTREL"
    gate_flags "$exe.isa.log" textrel "$exe"
    run "$exe" address abs32_load extern_data
    fact "$name: with -z notext instead, the link succeeds with DT_TEXTREL, which the ISA gate flags (textrel)," \
      "and the dynamic loader writes the address into .text on arm1176"
  done
}

row_thumb_jump24() {
  local exe="$out/thumb.bfd"
  gate_flags "$out/thumb.isa.log" relocation,thumb "$obj/thumb.o"
  [[ "$(arm-linux-gnueabihf-readelf -A "$obj/thumb.o" | sed -nE 's/^ +Tag_CPU_arch: //p')" == v6KZ ]] ||
    die "thumb.o is not tagged ARMv6KZ"
  fact "the ISA gate flags thumb.o (Tag_CPU_arch v6KZ): its Thumb code and R_ARM_THM_JUMP24"
  must_not_link lld thumb "relocation R_ARM_THM_JUMP24 to near_target not supported for Armv5 or Armv6 targets" \
    "$obj/thumb.o" "$obj/extern.o"
  fact "lld: $(grep -m1 'error:' "$out/thumb.lld.log" | sed 's/^.*error: //')"
  must_link bfd thumb "$obj/thumb.o" "$obj/extern.o"
  veneers "$exe" > "$exe.veneers"
  grep -q '^__near_target_from_thumb' "$exe.veneers" || { cat "$exe.veneers"; die "GNU ld added no Thumb stub to near_target"; }
  gate_flags "$exe.isa.log" thumb "$exe"
  fact "GNU ld: links it with the stubs $(cut -f1,3 "$exe.veneers" | sed -E 's/\t/ (/; s/$/)/' | paste -sd ',' |
    sed 's/,/, /g'), and the ISA gate flags the Thumb code of the stub:" \
    "$(gate_reported "$exe.isa.log" '<__near_target_from_thumb+0x0>: thumb:')"
}

row_v7_input() {
  local exe
  gate_flags "$out/v7.isa.log" attribute "$obj/v7.o"
  fact "the ISA gate flags v7.o: $(gate_texts "$out/v7.isa.log" attribute)"
  exe="$out/v7.lld"
  must_link lld v7 "$obj/far.o" "$obj/v7.o"
  expect "branches of v7.lld" branches "$exe" far_bl_site <<<"far_bl_site bl __ARMV7PILongThunk_far_probe"
  veneers "$exe" > "$exe.veneers"
  ! grep -vq '^__ARMV7PILongThunk_' "$exe.veneers" || { cat "$exe.veneers"; die "v7.lld has veneers of another form"; }
  grep -Pq '^__ARMV7PILongThunk_far_probe\t.*\tfar_probe$' "$exe.veneers" || die "No movw/movt thunk to far_probe"
  gate_flags "$exe.isa.log" undecodable "$exe"
  gate_passes "$exe.attributes.log" --attributes-only "$exe"
  fact "lld: with v7.o in the link, all $(wc -l < "$exe.veneers") veneers are ARMV7PILongThunk" \
    "($(grep -P '^__ARMV7PILongThunk_far_probe\t' "$exe.veneers" | cut -f3)), and the ISA gate flags each movw and" \
    "movt: $(gate_reported "$exe.isa.log" '<__ARMV7PILongThunk_far_probe+0x0>: undecodable:')"
  fact "lld: the executable has the build attributes of its first input, Scrt1.o" \
    "(Tag_CPU_arch $(arm-linux-gnueabihf-readelf -A "$exe" | sed -nE 's/^ +Tag_CPU_arch: //p')), so they" \
    "do not show the ARMv7 input: --attributes-only passes it"
  expect_sigill "$exe.out" env ARM_PROFILE=armv6 "$KIT/scripts/qemu-run.sh" "$exe" probe far_bl far_bl_return
  qemu_profile armv6
  sigill_site "$exe" > "$exe.site"
  [[ "$(sigill_function "$exe.site")" == __ARMV7PILongThunk_* ]] || { cat "$exe.site"; die "SIGILL was not raised in a thunk"; }
  fact "lld: on arm1176 the executable stops with SIGILL in $(sigill_function "$exe.site")"
  exe="$out/v7.bfd"
  must_link bfd v7 "$obj/far.o" "$obj/v7.o"
  expect "branches of v7.bfd" branches "$exe" far_bl_site <<<"far_bl_site bl __far_probe_veneer"
  gate_passes "$exe.isa.log" "$exe"
  gate_flags "$exe.attributes.log" attribute --attributes-only "$exe"
  run "$exe" probe far_bl far_bl_return
  [[ "$(gate_texts "$exe.attributes.log" attribute)" == *"Tag_CPU_arch: v7"* ]] ||
    die "--attributes-only does not report Tag_CPU_arch v7 for v7.bfd"
  fact "GNU ld: with v7.o in the link, the veneer stays A32, and the code passes the ISA gate and runs on" \
    "arm1176, but --attributes-only flags the merged build attributes: $(gate_texts "$exe.attributes.log" attribute)"
}

rows=("${positive[@]}" "${negative[@]}")
[[ $# -gt 0 ]] || set -- "${rows[@]}"
for row in "$@"; do
  [[ " ${rows[*]} " == *" $row "* ]] || die "Unknown row: $row (rows: ${rows[*]})"
done
prepare
failed=()
for row in "$@"; do
  out="$M3_LINKER/$row"
  mkdir -p "$out"
  kind=positive
  [[ " ${negative[*]} " != *" $row "* ]] || kind=negative
  echo "== $row ($kind)"
  rc=0
  # In the background, so that 'set -e' applies inside the row.
  "row_${row//-/_}" &
  wait $! || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    echo "PASS $row"
  else
    failed+=("$row")
    echo "FAIL $row (exit status $rc)"
  fi
  printf '%s\t%s\t%s\n' "$row" "$kind" "$([[ "$rc" -eq 0 ]] && echo pass || echo fail)" >> "$M3_LINKER/results.tsv"
done
[[ "${#failed[@]}" -eq 0 ]] || die "Failed rows: ${failed[*]}"
echo "PASS linker-conformance: $# rows; positive rows pass with lld and GNU ld, negative rows fail as expected"
