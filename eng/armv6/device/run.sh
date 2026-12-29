#!/bin/sh
# Checks a Raspberry Pi 1 or another ARM1176 board for the ARMv6 NativeAOT apps of this bundle,
# runs them, and in a terminal shows the demo:
#
#   sh run.sh
#
# It needs no root and writes only results/ and results.tar.gz next to itself. It prints one PASS
# or FAIL line per run and a summary line; if a run fails, results.tar.gz holds the details.
#
# For a rehearsal in the dev container (device/rehearse.sh), PI_DEMO_RUNNER is a command that runs
# the ARM executables, such as qemu-arm, and PI_DEMO_ROOT the root file system that the checks
# read in place of /.
set -u
cd "$(dirname "$0")" || exit 1
runner="${PI_DEMO_RUNNER:-}"
root="${PI_DEMO_ROOT:-}"
rm -rf results results.tar.gz
mkdir results || exit 1
trap 'tar -czf results.tar.gz results 2>/dev/null; exit 130' INT TERM HUP
passed=0
failed=0

say() { printf '%s\n' "$*" | tee -a results/summary.txt; }
stop() {
  say "STOP: $*"
  tar -czf results.tar.gz results 2>/dev/null
  exit 1
}
board() { if [ -r /proc/device-tree/model ]; then tr -d '\000' < /proc/device-tree/model; else echo unknown; fi; }
glibc_version() {
  for libc in "$root/lib/libc.so.6" "$root/usr/lib/libc.so.6" "$root/lib/arm-linux-gnueabihf/libc.so.6" ""; do
    [ -z "$libc" ] || [ -e "$libc" ] && break
  done
  [ -n "$libc" ] || return
  tr '\000' '\n' < "$libc" | grep -o 'release version [0-9][0-9.]*' | head -n 1 | sed 's/release version //; s/\.$//'
}
alignment_faults() { awk '/^User:/ { print $2 }' "$root/proc/cpu/alignment" 2>/dev/null; }
# busybox awk prints %d as a 32-bit int and ash computes in 32 bits, so the milliseconds since boot
# would overflow after 24.9 days: the difference is taken in awk, in floating point.
since_ms() { awk -v start="$1" '{ printf "%.0f\n", ($1 - start) * 1000 }' /proc/uptime; }
# TEST: whether the output of TEST is the expected one. The sign of a NaN that an operation makes is not
# specified, and the VFP11 and the kernel's VFP support code choose another one than qemu-arm, so in the
# results of the corpus the default NaNs of both signs, and no other values, are the same.
same_nans() { sed 's/ fff8000000000000/ 7ff8000000000000/g; s/ ffc00000 / 7fc00000 /g; s/ ffc00000 / 7fc00000 /g; s/ ffc00000$/ 7fc00000/' "$1"; }
same_output() {
  cmp -s "expected/$1.stdout" "results/$1.stdout" && return 0
  case "$1" in corpus-*) ;; *) return 1;; esac
  same_nans "expected/$1.stdout" > results/expected.nans
  same_nans "results/$1.stdout" > results/actual.nans
  same=0
  cmp -s results/expected.nans results/actual.nans || same=1
  rm -f results/expected.nans results/actual.nans
  return "$same"
}
# LIMIT REPORT COMMAND...: runs COMMAND with the variables of run_env for at most LIMIT seconds,
# under catch, which writes REPORT.
run_env=""
bounded() {
  limit="$1" report="$2"
  shift 2
  if [ -n "$runner" ]; then
    timeout --foreground "$limit" env $run_env $runner "$@"
  else
    env $run_env ./bin/catch -t "$limit" -o "$report" "$@"
  fi
}

{
  echo "== os-release"; cat "$root/etc/os-release" 2>&1
  echo "== kernel"; uname -a; cat /proc/cmdline 2>&1
  echo "== board"; board
  echo "== cpu"; cat /proc/cpuinfo 2>&1
  echo "== alignment"; cat /proc/cpu/alignment 2>&1
  echo "== vfp"; dmesg 2>/dev/null | grep -i 'vfp' | head -n 5
  echo "== glibc"; echo "$(glibc_version)"
  echo "== libraries"
  ls -l "$root"/lib/ld-linux-armhf.so.3 "$root"/lib/ld-linux.so.3 "$root"/lib/ld-musl-armhf.so.1 "$root"/lib/libc.so.6 \
    "$root"/lib/libm.so.6 "$root"/lib/libgcc_s.so.1 "$root"/usr/lib/libgcc_s.so.1 \
    "$root"/lib/arm-linux-gnueabihf/libc.so.6 "$root"/lib/arm-linux-gnueabihf/libgcc_s.so.1 "$root"/etc/ld.so.preload 2>&1
  echo "== memory"; grep -E '^(MemTotal|MemAvailable|SwapTotal):' /proc/meminfo
  echo "overcommit_memory $(cat /proc/sys/vm/overcommit_memory 2>&1)"
  echo "== mounts"; grep -E ' (/|/tmp|/var/volatile|/home|/data) ' /proc/mounts
  echo "== this directory"; pwd; df -k . 2>&1 | tail -n 1
  echo "== environment"
  echo "LANG=${LANG:-} LC_ALL=${LC_ALL:-} LC_MESSAGES=${LC_MESSAGES:-} TERM=${TERM:-}"
  ls -d "$root"/etc/terminfo "$root"/lib/terminfo "$root"/usr/share/terminfo 2>&1
  echo "== kernel configuration"
  zcat /proc/config.gz 2>/dev/null | grep -E '^CONFIG_(VFP|KUSER_HELPERS|MEMBARRIER|SMP|ARM_ERRATA_411920|ALIGNMENT_TRAP)='
} > results/device.txt 2>&1

say "Board:  $(board)"
say "OS:     $(sed -n 's/^PRETTY_NAME=//p' "$root/etc/os-release" 2>/dev/null | tr -d '"')"
say "Kernel: $(uname -r), $(uname -m)"
say "glibc:  $(glibc_version)"

if command -v sha256sum > /dev/null 2>&1; then
  sha256sum -c SHA256SUMS > results/sha256sum.txt 2>&1 || stop "files of the bundle are damaged; see results/sha256sum.txt. Copy pi-demo.tar.gz again."
fi
# Console takes the character set from the locale and throws, if only internally, for one that .NET
# does not know: a path no other test takes.
locale="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
charset=""
case "$locale" in *.*) charset="${locale#*.}"; charset="${charset%%@*}";; esac
case "$(echo "$charset" | tr 'A-Z' 'a-z')" in
  ''|utf-8|utf8) ;;
  *)
    say "NOTE: the locale $locale names the character set $charset; the runs and the demo set LC_ALL=C."
    LC_ALL=C
    export LC_ALL
    ;;
esac

# The order of risk: the CPU features without any library, the runtime alone, the code generation
# features, then System.Console, file I/O, threads, tests for NaN and the corpus of methods.
tests="smoke-v6 ret42-minopts ret42 features-minopts features features-checked-runtime hello hello-checked-runtime
  sysinfo threads-minopts threads threads-checked-runtime nanbits-minopts nanbits
  corpus-minopts corpus-fullopts"

rc=0
$runner ./bin/smoke-v6 > results/smoke-v6.stdout 2> results/smoke-v6.stderr || rc=$?
case "$rc" in
  126) stop "bin/smoke-v6 cannot be run: this directory's file system is mounted noexec, so extract the bundle elsewhere, such as in /home/root, or the files lost their modes, so extract it with tar." ;;
  132) stop "the CPU rejected an ARMv6K or VFPv2 instruction (SIGILL); this is not an ARM1176 board." ;;
esac
interpreter="$root/lib/ld-linux-armhf.so.3"
[ -e "$interpreter" ] || stop "there is no $interpreter: this is not a hard-float glibc system (a musl or soft-float image), which the apps need."
version="$(glibc_version)"
if [ -n "$version" ] && ! echo "$version" | awk -F. '{ exit !($1 > 2 || ($1 == 2 && $2 >= 34)) }'; then
  stop "glibc $version is older than 2.34, the first glibc with the 64-bit time functions the apps call; the device needs a newer image."
fi
# A first start, to see whether the dynamic loader can load the apps.
start_ret42() {
  rc=0
  bounded 120 results/loader.catch ./bin/ret42 < /dev/null > results/loader.stdout 2> results/loader.stderr || rc=$?
}
start_ret42
if grep -q 'libgcc_s.so.1' results/loader.stderr; then
  if grep -q 'libgcc_s.so.1: cannot open' results/loader.stderr; then
    what="has no libgcc_s.so.1"
  else
    what="has a libgcc_s.so.1 that the apps cannot use"
  fi
  say "NOTE: the device $what; the runs use the copy in lib/. For the demo, run LD_LIBRARY_PATH=lib ./sysinfo"
  LD_LIBRARY_PATH="$(pwd)/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export LD_LIBRARY_PATH
  start_ret42
fi
if grep -q -e 'error while loading shared libraries' -e 'not found' results/loader.stderr; then
  stop "the dynamic loader cannot start the apps: $(head -n 3 results/loader.stderr | tr '\n' ' ')"
fi

run_env=LC_ALL=C
for test in $tests; do
  exe=bin/$test
  [ "$test" = hello ] || [ "$test" = sysinfo ] && exe=./$test
  case "$test" in corpus-*) limit=1200;; *) limit=300;; esac
  before="$(alignment_faults)"
  start="$(cut -d' ' -f1 /proc/uptime)"
  rc=0
  bounded "$limit" "results/$test.catch" "$exe" < /dev/null > "results/$test.stdout" 2> "results/$test.stderr" || rc=$?
  ms="$(since_ms "$start")"
  after="$(alignment_faults)"
  why=""
  wanted="$(cat "expected/$test.exit")"
  [ "$rc" -eq "$wanted" ] || why="exit status $rc, expected $wanted"
  [ "$rc" -eq 124 ] && why="still running after $limit s"
  [ "$rc" -gt 128 ] && [ "$rc" -ne 124 ] && why="killed by signal $(( rc - 128 ))"
  if [ -z "$why" ] && [ -f "expected/$test.stdout" ] && ! same_output "$test"; then
    why="the output differs from expected/$test.stdout, that on arm1176"
  fi
  if [ -n "$before" ] && [ -n "$after" ] && [ "$after" != "$before" ]; then
    note=", $(( after - before )) alignment fixups"
  else
    note=""
  fi
  if [ -z "$why" ]; then
    passed=$(( passed + 1 ))
    say "PASS $test (${ms} ms$note)"
  else
    failed=$(( failed + 1 ))
    say "FAIL $test: $why (${ms} ms$note)"
    head -n 5 "results/$test.stderr" | sed 's/^/     /' | tee -a results/summary.txt
    if [ "$rc" -gt 128 ]; then
      # A failed assertion of the Checked runtime prints its message to stdout before it stops.
      tail -n 5 "results/$test.stdout" | sed 's/^/     /' | tee -a results/summary.txt
      dmesg 2>/dev/null | tail -n 30 > "results/$test.dmesg"
    fi
  fi
done

# The demo in the terminal: Console then also reads the terminfo entry of TERM and watches for
# terminal resizes, which it does not when its output is a file.
run_env=""
tar -czf results.tar.gz results 2>/dev/null
if [ -t 0 ] && [ -t 1 ]; then
  echo
  echo "The demo, as you would run it yourself:"
  demo_failure=""
  n=0
  for command in hello sysinfo "sysinfo Ahoj z .NET"; do
    n=$(( n + 1 ))
    echo
    echo "\$ ./$command"
    rc=0
    bounded 120 "results/demo-$n.catch" ./$command || rc=$?
    [ "$rc" -eq 0 ] || demo_failure="${demo_failure}./$command exited with status $rc; "
  done
  echo
  if [ -z "$demo_failure" ]; then
    passed=$(( passed + 1 ))
    say "PASS demo in a terminal"
  else
    failed=$(( failed + 1 ))
    say "FAIL demo in a terminal: $demo_failure"
  fi
elif [ -s results/sysinfo.stdout ]; then
  say "sysinfo printed:"
  sed 's/^/  /' results/sysinfo.stdout | tee -a results/summary.txt
fi
say "$passed of $(( passed + failed )) passed"
tar -czf results.tar.gz results 2>/dev/null
[ "$failed" -eq 0 ] || say "Send results.tar.gz along with this summary."
[ "$failed" -eq 0 ]
