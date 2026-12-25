#!/usr/bin/env bash
# Qualifies the cross toolchain and the sysroot for ARMv6 code, inside the dev container:
#
#   toolchain-check.sh ROW...   run the rows in order; a failing row does not stop the others
#   toolchain-check.sh all      run every row
#
# Each row builds the programs of smoke/toolchain with armv6-cc into
# $WORK/toolchain/<host>/<row>/, checks every object and linked file with
# armv6-isa-check.py, runs every executable under qemu-arm -cpu arm1176 and prints a PASS
# line. The exit status is non-zero if any row failed. ROOTFS_DIR selects the sysroot.
set -euo pipefail
source "$(dirname "$0")/common.sh"
: "${ROOTFS_DIR:=$WORK/sysroots/armv6}"
export ROOTFS_DIR
rows=(link tls eh atomics barriers abi time64 isolation sysroot-isa negative)
src="$KIT/smoke/toolchain"
cc=("$KIT/scripts/armv6-cc")
cxx=("$KIT/scripts/armv6-cc" --c++)
warnings=(-Wall -Wextra -Werror)
multiarch="$ROOTFS_DIR/usr/lib/arm-linux-gnueabihf"

pass() { echo "PASS $row: $*" | tee "$out/result.txt"; }

# Checks objects and linked files with armv6-isa-check.py. A link copies the functions
# of archive members unchanged, so the isa-allowlist.json entries of those members also
# apply to the linked file, under its own name.
gate() {
  local name="$1"
  shift
  python3 -I - "$KIT/isa-allowlist.json" "$out/$name.allowlist.json" "$@" <<'PY'
import glob
import json
import subprocess
import sys

source, target, *paths = sys.argv[1:]
with open(source, encoding="utf-8") as f:
    entries = [e for e in json.load(f)["entries"] if "member" in e]
derived = []
for path in paths:
    defined = set(subprocess.run(["llvm-nm", "--defined-only", "--just-symbol-name", path],
                                 capture_output=True, text=True, check=True).stdout.split())
    for entry in entries:
        if entry["function"] in defined:
            derived.append(dict({k: v for k, v in entry.items() if k != "member"}, file=glob.escape(path)))
with open(target, "w", encoding="utf-8") as f:
    json.dump({"entries": derived}, f, indent=1)
PY
  if ! "$KIT/scripts/armv6-isa-check.py" --allowlist "$out/$name.allowlist.json" --json "$out/$name.isa.json" "$@" \
    > "$out/$name.isa.log" 2>&1; then
    cat "$out/$name.isa.log"
    die "Code ARM1176 does not implement in $name; see $out/$name.isa.log"
  fi
  echo "ISA gate, $name: $(tail -n 1 "$out/$name.isa.log")"
}

# Runs an ARMv6 executable under arm1176 and requires EXPECTED as a line of its output.
run_armv6() {
  local expected="$1" exe="$2"
  shift
  if ! ARM_PROFILE=armv6 "$KIT/scripts/qemu-run.sh" "$@" > "$exe.out" 2>&1; then
    cat "$exe.out"
    die "${exe##*/} failed on arm1176; see $exe.out"
  fi
  grep -Fxq "$expected" "$exe.out" || die "${exe##*/} did not print '$expected'; see $exe.out"
  echo "arm1176, ${exe##*/}: $expected"
}

# Requires each path read from stdin to resolve inside the sysroot, the compiler's
# resource directory or the row's output directory, and at least one path.
check_inside() {
  local what="$1" path real count=0 outside=()
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    real="$(realpath -m "$path")"
    count=$((count + 1))
    case "$real/" in
      "$sysroot_real"/*|"$resource"/*|"$out"/*) ;;
      *) outside+=("$path");;
    esac
  done
  [[ "${#outside[@]}" -eq 0 ]] || die "$what outside the sysroot:"$'\n'"$(printf '  %s\n' "${outside[@]}")"
  [[ "$count" -gt 0 ]] || die "No $what found"
  echo "$what: $count, all inside the sysroot, the compiler or the build directory"
}

# Requires the set of TLS relocation types of a file to be exactly the expected one.
tls_relocations() {
  local file="$1" expected="$2" actual
  llvm-readelf -r "$out/$file" > "$out/$file.relocs"
  actual="$(grep -oE 'R_ARM_TLS_[A-Z0-9_]+' "$out/$file.relocs" | sort -u | xargs || true)"
  [[ "$actual" == "$expected" ]] || die "$file has TLS relocations '$actual', expected '$expected'"
  echo "TLS relocations, $file: $actual"
}

row_link() {
  local exe
  "${cc[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/hello.c" -o "$out/hello-c.o"
  "${cxx[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/hello.cpp" -o "$out/hello-cxx.o"
  "${cc[@]}" -pie "$out/hello-c.o" -o "$out/c-pie"
  "${cc[@]}" -static "$out/hello-c.o" -o "$out/c-static"
  "${cxx[@]}" -pie "$out/hello-cxx.o" -o "$out/cxx-pie"
  "${cxx[@]}" -static "$out/hello-cxx.o" -o "$out/cxx-static"
  "${cxx[@]}" -pie -static-libstdc++ -static-libgcc "$out/hello-cxx.o" -o "$out/cxx-static-libstdc++"
  for exe in c-pie c-static cxx-pie cxx-static cxx-static-libstdc++; do
    llvm-readelf -h -l -d "$out/$exe" > "$out/$exe.elf"
    case "$exe" in
      *-static)
        grep -Eq 'Type: +EXEC' "$out/$exe.elf" && ! grep -Eq 'program interpreter|\(NEEDED\)' "$out/$exe.elf" ||
          die "$exe is not a static executable; see $out/$exe.elf"
        ;;
      *)
        grep -Eq 'Type: +DYN' "$out/$exe.elf" && grep -q 'program interpreter: /lib/ld-linux-armhf.so.3' "$out/$exe.elf" ||
          die "$exe is not a position-independent executable; see $out/$exe.elf"
        ;;
    esac
    case "$exe" in
      *-static-libstdc++) ! grep -Eq 'libgcc_s|libstdc\+\+' "$out/$exe.elf" || die "$exe needs libstdc++ or libgcc_s";;
      cxx-pie)
        grep -q 'Shared library: \[libstdc++.so.6\]' "$out/$exe.elf" && grep -q 'Shared library: \[libgcc_s.so.1\]' "$out/$exe.elf" ||
          die "$exe does not need libstdc++ and libgcc_s"
        ;;
    esac
  done
  gate link "$out"/hello-{c,cxx}.o "$out"/c-{pie,static} "$out"/cxx-{pie,static,static-libstdc++}
  for exe in c-pie c-static; do
    run_armv6 'hello from C' "$out/$exe"
  done
  for exe in cxx-pie cxx-static cxx-static-libstdc++; do
    run_armv6 'hello from C++' "$out/$exe"
  done
  # glibc has no static PIE support for 32-bit ARM (no SUPPORT_STATIC_PIE), so no rcrt1.o.
  [[ ! -e "$multiarch/rcrt1.o" ]] || die "The sysroot has rcrt1.o: check -static-pie as a supported link"
  if "${cc[@]}" -static-pie "$out/hello-c.o" -o "$out/c-static-pie" > "$out/c-static-pie.log" 2>&1; then
    die "-static-pie linked without rcrt1.o"
  fi
  grep -q 'cannot open rcrt1.o' "$out/c-static-pie.log" || die "-static-pie failed for another reason; see $out/c-static-pie.log"
  echo "-static-pie: lld cannot open rcrt1.o"
  pass "C and C++ link as PIE and -static, C++ also with static libstdc++ and libgcc, and run;" \
    "-static-pie is unsupported because the sysroot has no rcrt1.o"
}

row_tls() {
  local object accessors
  "${cc[@]}" "${warnings[@]}" -O2 -fPIC -c "$src/tls_lib.c" -o "$out/tls_lib.o"
  "${cc[@]}" "${warnings[@]}" -O2 -fPIC -c "$src/tls_dl.c" -o "$out/tls_dl.o"
  "${cc[@]}" "${warnings[@]}" -O2 -fPIE -pthread -c "$src/tls_main.c" -o "$out/tls_main.o"
  "${cc[@]}" -shared "$out/tls_lib.o" -o "$out/libtls.so"
  "${cc[@]}" -shared "$out/tls_dl.o" -o "$out/libtls_dl.so"
  "${cc[@]}" -pie -pthread "$out/tls_main.o" -L"$out" -Wl,-rpath,'$ORIGIN' -ltls -o "$out/tls_main"
  # Local-exec and initial-exec in the executable, general-dynamic and initial-exec in the
  # library. Exact sets exclude the TLS descriptor relocations.
  tls_relocations tls_main.o 'R_ARM_TLS_IE32 R_ARM_TLS_LE32'
  tls_relocations tls_lib.o 'R_ARM_TLS_GD32 R_ARM_TLS_IE32'
  tls_relocations tls_dl.o 'R_ARM_TLS_GD32'
  tls_relocations tls_main 'R_ARM_TLS_TPOFF32'
  tls_relocations libtls.so 'R_ARM_TLS_DTPMOD32 R_ARM_TLS_DTPOFF32 R_ARM_TLS_TPOFF32'
  tls_relocations libtls_dl.so 'R_ARM_TLS_DTPMOD32 R_ARM_TLS_DTPOFF32'
  for object in tls_main.o tls_lib.o tls_dl.o; do
    llvm-nm -u --just-symbol-name "$out/$object"
  done > "$out/undefined.txt"
  accessors="$(grep -Ei 'tls|_tp' "$out/undefined.txt" | sort -u | xargs || true)"
  [[ "$accessors" == '__aeabi_read_tp __tls_get_addr' ]] || die "Unexpected thread pointer accessors: $accessors"
  echo "Thread pointer accessors: $accessors"
  # -mtp=cp15 would read TPIDRURO directly.
  llvm-objdump -d "$out"/tls_{main,lib,dl}.o "$out"/libtls{,_dl}.so "$out/tls_main" > "$out/tls.disasm"
  ! grep -E 'mrc\s+p15, #0x0, r[0-9]+, c13, c0, #0x3' "$out/tls.disasm" || die "Code reads TPIDRURO directly"
  gate tls "$out"/tls_{main,lib,dl}.o "$out"/libtls{,_dl}.so "$out/tls_main"
  run_armv6 'TLS threads=4 main=1' "$out/tls_main" "$out/libtls_dl.so"
  pass "local-exec, initial-exec, general-dynamic and dlopen'd TLS are distinct in 4 threads;" \
    "no TLS descriptors; the thread pointer comes from __aeabi_read_tp and __tls_get_addr"
}

row_eh() {
  local f
  "${cxx[@]}" "${warnings[@]}" -O2 -fPIC -c "$src/eh_lib.cpp" -o "$out/eh_lib.o"
  "${cc[@]}" "${warnings[@]}" -O2 -fPIC -fexceptions -c "$src/eh_c.c" -o "$out/eh_c.o"
  "${cxx[@]}" "${warnings[@]}" -O2 -fPIE -pthread -c "$src/eh_main.cpp" -o "$out/eh_main.o"
  "${cxx[@]}" -shared "$out/eh_lib.o" "$out/eh_c.o" -o "$out/libeh.so"
  "${cxx[@]}" -pie -pthread "$out/eh_main.o" -L"$out" -Wl,-rpath,'$ORIGIN' -leh -o "$out/eh"
  "${cxx[@]}" -static -pthread "$out/eh_main.o" "$out/eh_lib.o" "$out/eh_c.o" -o "$out/eh-static"
  for f in libeh.so eh eh-static; do
    llvm-readelf -S -d "$out/$f" > "$out/$f.elf"
    grep -q '\.ARM\.exidx' "$out/$f.elf" || die "$f has no .ARM.exidx"
  done
  for f in libeh.so eh; do
    grep -q 'Shared library: \[libgcc_s.so.1\]' "$out/$f.elf" || die "$f does not need libgcc_s.so.1"
  done
  echo "EHABI: .ARM.exidx in libeh.so, eh and eh-static; libeh.so and eh need libgcc_s.so.1"
  gate eh "$out"/eh_{lib,c,main}.o "$out/libeh.so" "$out/eh" "$out/eh-static"
  run_armv6 'EH score=63' "$out/eh"
  run_armv6 'EH score=63' "$out/eh-static"
  pass "exceptions cross the library boundary both ways, a C frame and threads, and come from libstdc++;" \
    "dynamic and static"
}

row_atomics() {
  local objects=("$out"/atomics_{main,inline,wide}.o) object calls insn function
  "${cxx[@]}" "${warnings[@]}" -O2 -fPIE -pthread -c "$src/atomics_main.cpp" -o "$out/atomics_main.o"
  "${cc[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/atomics_inline.c" -o "$out/atomics_inline.o"
  "${cc[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/atomics_wide.c" -o "$out/atomics_wide.o"
  for object in atomics_main.o atomics_inline.o; do
    calls="$(llvm-nm -u --just-symbol-name "$out/$object" | grep -E '^__(atomic|sync)_' | xargs || true)"
    [[ -z "$calls" ]] || die "$object calls out for 1, 2, 4 or 8-byte atomics: $calls"
  done
  llvm-objdump -d "$out/atomics_inline.o" > "$out/atomics_inline.disasm"
  for insn in ldrexb strexb ldrexh strexh ldrex strex ldrexd strexd; do
    grep -qw "$insn" "$out/atomics_inline.disasm" || die "atomics_inline.o has no $insn"
  done
  echo "1, 2, 4 and 8-byte atomics: inline LDREX/STREX, no __atomic_* or __sync_* calls"
  for function in add_s3 add_s16; do
    llvm-objdump -dr --disassemble-symbols="$function" "$out/atomics_wide.o" > "$out/$function.disasm"
    grep -Eq 'R_ARM_(CALL|JUMP24)\s+__atomic_' "$out/$function.disasm" || die "$function does not call libatomic"
  done
  if "${cxx[@]}" -pie -pthread "${objects[@]}" -o "$out/atomics-without-libatomic" > "$out/atomics-without-libatomic.log" 2>&1; then
    die "3 and 16-byte atomics linked without -latomic"
  fi
  grep -q 'undefined symbol: __atomic_' "$out/atomics-without-libatomic.log" ||
    die "The link without -latomic failed for another reason; see $out/atomics-without-libatomic.log"
  echo "3 and 16-byte atomics without -latomic: $(sed -n 's/.*undefined symbol: //p' "$out/atomics-without-libatomic.log" |
    sort -u | xargs) undefined"
  "${cxx[@]}" -pie -pthread "${objects[@]}" -latomic -o "$out/atomics"
  "${cxx[@]}" -static -pthread "${objects[@]}" -latomic -o "$out/atomics-static"
  llvm-readelf -d "$out/atomics" > "$out/atomics.dynamic"
  grep -q 'Shared library: \[libatomic.so.1\]' "$out/atomics.dynamic" || die "atomics does not need libatomic.so.1"
  gate atomics "${objects[@]}" "$out/atomics" "$out/atomics-static"
  run_armv6 'ATOMICS ok=1 threads=4 iterations=20000' "$out/atomics"
  run_armv6 'ATOMICS ok=1 threads=4 iterations=20000' "$out/atomics-static"
  pass "1, 2, 4 and 8-byte atomics are inline, 3 and 16-byte ones need -latomic;" \
    "4-thread stress test and 64-bit acquire/release, dynamic and static"
}

row_barriers() {
  local function
  "${cxx[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/barriers.cpp" -o "$out/barriers.o"
  "${cxx[@]}" -pie "$out/barriers.o" -o "$out/barriers"
  for function in fence_seq_cst fence_acquire fence_release sync_synchronize; do
    llvm-objdump -d --disassemble-symbols="$function" "$out/barriers.o" > "$out/$function.disasm"
    grep -Eq 'mcr\s+p15, #0x0, r[0-9]+, c7, c10, #0x5' "$out/$function.disasm" ||
      die "$function has no CP15 data memory barrier; see $out/$function.disasm"
  done
  llvm-objdump -d "$out/barriers.o" "$out/barriers" > "$out/barriers.disasm"
  ! grep -wE 'dmb|dsb|isb' "$out/barriers.disasm" || die "ARMv7 barriers in $out/barriers.disasm"
  llvm-nm -u --just-symbol-name "$out/barriers.o" > "$out/barriers.undefined"
  ! grep -q '__sync_synchronize' "$out/barriers.undefined" || die "__sync_synchronize is a call"
  gate barriers "$out/barriers.o" "$out/barriers"
  run_armv6 'barriers ran' "$out/barriers"
  pass "seq_cst, acquire and release fences and __sync_synchronize are 'mcr p15, 0, rX, c7, c10, 5'; no dmb, dsb or isb"
}

row_abi() {
  local level object
  "${cc[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/abi_main.c" -o "$out/abi_main.o"
  for level in O0 O2; do
    mkdir -p "$out/$level"
    "${cc[@]}" "${warnings[@]}" "-$level" -fPIC -c "$src/abi_lib.c" -o "$out/$level/abi_lib.o"
    "${cc[@]}" -shared "$out/$level/abi_lib.o" -o "$out/$level/libabi.so"
    "${cc[@]}" -pie "$out/abi_main.o" -L"$out/$level" -Wl,-rpath,'$ORIGIN' -labi -lm -o "$out/$level/abi"
  done
  for object in abi_main.o O0/abi_lib.o O2/abi_lib.o; do
    arm-linux-gnueabihf-readelf -A "$out/$object" > "$out/$object.attributes"
    grep -q 'Tag_ABI_VFP_args: VFP registers' "$out/$object.attributes" || die "$object does not pass arguments in VFP registers"
  done
  gate abi "$out/abi_main.o" "$out"/O{0,2}/abi_lib.o "$out"/O{0,2}/libabi.so "$out"/O{0,2}/abi
  for level in O0 O2; do
    run_armv6 'ABI checks=16 bad=0' "$out/$level/abi"
  done
  pass "16 AAPCS-VFP checks across libraries built at -O0 and -O2 and into glibc and libm"
}

row_time64() {
  "${cc[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/time64.c" -o "$out/time64.o"
  "${cc[@]}" -pie "$out/time64.o" -o "$out/time64"
  # The static assertions hold only because of the defines.
  if "${cc[@]}" -U_TIME_BITS -U_FILE_OFFSET_BITS -fsyntax-only "$src/time64.c" > "$out/time32.log" 2>&1; then
    die "time64.c compiles with 32-bit time_t and off_t"
  fi
  grep -q 'time_t is not 64-bit' "$out/time32.log" && grep -q 'off_t is not 64-bit' "$out/time32.log" ||
    die "time64.c failed to compile for another reason; see $out/time32.log"
  llvm-readelf --dyn-syms -W "$out/time64" > "$out/time64.dynsym"
  grep -q '__clock_gettime64@GLIBC_2\.34' "$out/time64.dynsym" || die "time64 does not bind __clock_gettime64@GLIBC_2.34"
  grep -Eq 'stat64[a-z0-9_]*@GLIBC_2\.34' "$out/time64.dynsym" || die "time64 does not bind a 64-bit stat"
  echo "Bindings: $(grep -oE '[a-z_]+64[a-z0-9_]*@GLIBC_2\.34' "$out/time64.dynsym" | sort -u | xargs)"
  gate time64 "$out/time64.o" "$out/time64"
  run_armv6 'time_t=8 off_t=8 year=2106' "$out/time64"
  pass "time_t and off_t are 64-bit, and glibc's 64-bit time and stat functions bind"
}

row_isolation() {
  local lang driver kind header rc found sysroot_real resource
  local -a link inside=() absent=()
  # check_inside reads these.
  sysroot_real="$(realpath "$ROOTFS_DIR")"
  resource="$(realpath "$(clang -print-resource-dir)")"
  for lang in c c++; do
    driver=("${cc[@]}")
    [[ "$lang" == c ]] || driver=("${cxx[@]}")
    if ! "${driver[@]}" -v -fsyntax-only -x "$lang" /dev/null > "$out/include-$lang.log" 2>&1; then
      cat "$out/include-$lang.log"
      die "clang -v failed for $lang"
    fi
    sed -n '/search starts here:$/,/^End of search list\.$/s/^ //p' "$out/include-$lang.log" |
      check_inside "$lang include directories"
  done
  "${cc[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/hello.c" -o "$out/hello-c.o"
  "${cxx[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/hello.cpp" -o "$out/hello-cxx.o"
  for lang in c cxx; do
    driver=("${cc[@]}")
    [[ "$lang" == c ]] || driver=("${cxx[@]}")
    for kind in pie static; do
      link=(-pie)
      [[ "$kind" == pie ]] || link=(-static)
      if ! "${driver[@]}" -v "${link[@]}" "$out/hello-$lang.o" -Wl,--trace -o "$out/$lang-$kind" \
        > "$out/$lang-$kind.trace" 2> "$out/$lang-$kind.log"; then
        cat "$out/$lang-$kind.log"
        die "$lang-$kind failed to link"
      fi
      sed -n 's/^Selected GCC installation: //p' "$out/$lang-$kind.log" | check_inside "$lang-$kind GCC installation"
      grep -E '^ "[^"]*ld\.lld" ' "$out/$lang-$kind.log" | tr ' ' '\n' | sed -nE 's/^"?-L([^"]+)"?$/\1/p' |
        check_inside "$lang-$kind library directories"
      sed 's/(.*)$//' "$out/$lang-$kind.trace" | check_inside "$lang-$kind link inputs"
    done
  done
  # Headers of the runtime's native dependencies; the dev image has some of them for the host.
  for header in openssl/ssl.h unicode/ucurr.h gssapi/gssapi.h lttng/tracepoint.h zlib.h; do
    printf '#include <%s>\n' "$header" > "$out/${header//\//_}.c"
    rc=0
    "${cc[@]}" -H -fsyntax-only "$out/${header//\//_}.c" > "$out/${header//\//_}.log" 2>&1 || rc=$?
    found="$(sed -nE 's/^\.+ //p' "$out/${header//\//_}.log")"
    [[ "$rc" -ne 0 && -z "$found" ]] || check_inside "headers for $header" <<<"$found"
    if [[ "$rc" -eq 0 ]]; then
      inside+=("$header")
    else
      grep -q "'$header' file not found" "$out/${header//\//_}.log" || die "$header failed to compile; see $out/${header//\//_}.log"
      echo "$header: not in the sysroot$([[ ! -e "/usr/include/$header" ]] || echo ", although the host has /usr/include/$header")"
      absent+=("$header")
    fi
  done
  gate isolation "$out"/hello-{c,cxx}.o "$out"/{c,cxx}-{pie,static}
  for kind in pie static; do
    run_armv6 'hello from C' "$out/c-$kind"
    run_armv6 'hello from C++' "$out/cxx-$kind"
  done
  pass "include and library directories and link inputs are in the sysroot;" \
    "headers in the sysroot: ${inside[*]:-none}; not found: ${absent[*]:-none}"
}

row_sysroot_isa() {
  local gccdir
  local -a archives libraries
  gccdir="$(dirname "$("${cc[@]}" -print-libgcc-file-name)")"
  archives=("$multiarch"/{crt1.o,Scrt1.o,crti.o,crtn.o} "$gccdir"/crt{begin,beginS,beginT,end,endS}.o
    "$gccdir"/{libgcc.a,libgcc_eh.a,libatomic.a,libstdc++.a,libsupc++.a} "$multiarch"/{libc_nonshared.a,libc.a,libm.a})
  # GCC built these, and GNU ld merged the build attributes of their inputs. libcrypto is
  # left out: the runtime loads it with dlopen, and it selects its ARMv7 and NEON code at
  # run time.
  libraries=("$multiarch"/{libc.so.6,libm.so.6,libstdc++.so.6,libgcc_s.so.1,libatomic.so.1} "$ROOTFS_DIR/lib/ld-linux-armhf.so.3")
  if ! "$KIT/scripts/armv6-isa-check.py" --allowlist "$KIT/isa-allowlist.json" --json "$out/link-inputs.isa.json" \
    "${archives[@]}" > "$out/link-inputs.isa.log" 2>&1; then
    cat "$out/link-inputs.isa.log"
    die "The sysroot's link inputs contain code ARM1176 does not implement"
  fi
  sed '$d' "$out/link-inputs.isa.log"
  if ! "$KIT/scripts/armv6-isa-check.py" --attributes-only --json "$out/libraries.isa.json" "${libraries[@]}" \
    > "$out/libraries.isa.log" 2>&1; then
    cat "$out/libraries.isa.log"
    die "The sysroot's shared libraries ask for more than ARM1176"
  fi
  sed '$d' "$out/libraries.isa.log"
  pass "the ISA gate passes ${#archives[@]} startup objects and archives" \
    "($(sed -n 's/^PASS: .*, \([0-9]*\) allowlisted.*/\1/p' "$out/link-inputs.isa.log") allowlisted violations)" \
    "and the build attributes of ${#libraries[@]} shared libraries"
}

row_negative() {
  local fixture kind rc
  # armv6-cc's flags for ARMv7: clang keeps ARMv6 when -mcpu=arm1176jzf-s comes with -march.
  local armv7=(clang --target=arm-linux-gnueabihf --sysroot="$ROOTFS_DIR" --gcc-toolchain="$ROOTFS_DIR/usr"
    -march=armv7-a -mfpu=vfpv3 -mfloat-abi=hard -marm -D_FILE_OFFSET_BITS=64 -D_TIME_BITS=64)
  "${cc[@]}" "${warnings[@]}" -O2 -fPIC -c "$src/abi_lib.c" -o "$out/abi_lib.o"
  "${cc[@]}" -shared "$out/abi_lib.o" -o "$out/libabi.so"
  "${armv7[@]}" "${warnings[@]}" -O2 -fPIE -c "$src/abi_main.c" -o "$out/abi_main-v7.o"
  "${armv7[@]}" -fuse-ld=lld -pie "$out/abi_main-v7.o" -L"$out" -Wl,-rpath,'$ORIGIN' -labi -lm -o "$out/abi-v7"
  gate negative "$out/abi_lib.o" "$out/libabi.so"
  # The ARMv7 build is a correct program: only the CPU model differs.
  ARM_PROFILE=armv7 "$KIT/scripts/qemu-run.sh" "$out/abi-v7" > "$out/abi-v7.cortex-a7.out" 2>&1 ||
    die "The ARMv7 build failed on cortex-a7; see $out/abi-v7.cortex-a7.out"
  grep -Fxq 'ABI checks=16 bad=0' "$out/abi-v7.cortex-a7.out" || die "The ARMv7 build failed on cortex-a7"
  echo "cortex-a7, abi-v7: ABI checks=16 bad=0"
  # ARM state keeps the ARMv7-only instructions undefined on ARMv6; Thumb-2 would not trap.
  expect_sigill "$out/abi-v7.arm1176.out" env ARM_PROFILE=armv6 "$KIT/scripts/qemu-run.sh" "$out/abi-v7"
  qemu_profile armv6
  sigill_site "$out/abi-v7" | tee "$out/abi-v7.site"
  [[ "$(sigill_function "$out/abi-v7.site")" == main ]] || die "SIGILL was not raised in main"
  "${armv7[@]}" -nostdlib -static -fuse-ld=lld -Wl,-e,_start "$KIT/smoke/forbidden.S" -o "$out/forbidden"
  "${armv7[@]}" -nostdlib -static -fuse-ld=lld -Wl,-e,_start "$KIT/smoke/thumb2.S" -o "$out/thumb2"
  for fixture in abi_main-v7.o:attribute abi-v7:undecodable forbidden:undecodable thumb2:thumb; do
    kind="${fixture#*:}"
    fixture="${fixture%%:*}"
    rc=0
    "$KIT/scripts/armv6-isa-check.py" "$out/$fixture" > "$out/$fixture.isa.log" 2>&1 || rc=$?
    [[ "$rc" -eq 1 ]] || die "The ISA gate did not flag $fixture (exit status $rc); see $out/$fixture.isa.log"
    grep -q ": $kind: " "$out/$fixture.isa.log" || die "The ISA gate did not report $kind in $fixture; see $out/$fixture.isa.log"
    echo "ISA gate flags $fixture: $(sed -n 's/^FAIL: //p' "$out/$fixture.isa.log")"
  done
  pass "the ARMv7 build runs on cortex-a7 and stops with SIGILL in main on arm1176;" \
    "the ISA gate flags it, forbidden.S and thumb2.S"
}

[[ $# -ge 1 ]] || die "Usage: toolchain-check.sh ROW...|all (rows: ${rows[*]})"
selected=()
for row in "$@"; do
  if [[ "$row" == all ]]; then
    selected+=("${rows[@]}")
  elif [[ " ${rows[*]} " == *" $row "* ]]; then
    selected+=("$row")
  else
    die "Unknown row: $row (rows: ${rows[*]})"
  fi
done
check_rootfs "$ROOTFS_DIR" armv6
failed=()
for row in "${selected[@]}"; do
  out="$WORK/toolchain/$(host_rid)/$row"
  rm -rf "$out"
  mkdir -p "$out"
  echo "== $row"
  start="${EPOCHREALTIME//[!0-9]/}"
  rc=0
  # In the background, so that 'set -e' applies inside the row.
  "row_${row//-/_}" &
  wait $! || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    failed+=("$row")
    echo "FAIL $row (exit status $rc)"
  fi
  echo "   $row: $(( (${EPOCHREALTIME//[!0-9]/} - start) / 1000 )) ms"
done
[[ "${#failed[@]}" -eq 0 ]] || die "Failed rows: ${failed[*]}"
