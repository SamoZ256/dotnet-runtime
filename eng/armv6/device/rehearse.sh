#!/usr/bin/env bash
# Rehearses a run of the bundle of bundle.sh on a board: run.sh, from the extracted
# $WORK/device/pi-demo.tar.gz, runs the apps under qemu-arm arm1176 against the ARMv6 sysroot
#
#   plain        without a terminal, as through ssh without -t
#   terminal     in a pseudo-terminal, as through ssh -t, with TERM=xterm-256color, whose terminfo
#                entry the sysroot has, so that Console reads it in the demo
#   no-terminfo  in a pseudo-terminal, with a TERM that has no terminfo entry
#   high         without a terminal, with highmem.so preloaded, so that the GC heap and the stacks
#                of threads lie above 0x80000000, as they do on a board
#   no-libgcc    against a root with only the loader, libc and libm of the sysroot, so that run.sh
#                must use the bundle's libgcc_s.so.1
#
# and every run must pass. run.sh must stop, saying why, for a root whose glibc is 2.31 (old-glibc)
# and for one without the hard-float loader (no-loader). qemu-arm cannot trace, so catch is checked natively: it must locate a
# crash in the main thread and in another one, pass on a signal that the program handles, its exit
# status, let a program with threads exit, and kill a program that runs too long, also while it
# keeps catch busy with signals.
set -euo pipefail
source "$(dirname "$0")/../scripts/common.sh"
out="$WORK/device/rehearsal"
tarball="$WORK/device/pi-demo.tar.gz"
[[ -f "$tarball" ]] || die "No $tarball; run device/bundle.sh"
rm -rf -- "$out"
mkdir -p "$out"
qemu_profile armv6
# The apps run on one CPU, as on a board.
cpu="$(one_cpu)"
failed=0

"$KIT/scripts/armv6-cc" -O2 -Wall -Wextra -Werror -fPIC -shared "$KIT/device/highmem.c" -o "$out/highmem.so"
# With highmem.so, a mapping and the stack of a thread made after startup must lie above 0x80000000.
cat > "$out/high-probe.c" <<'EOF'
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>

static void* Thread(void* arg)
{
    int local = 0;
    *(uintptr_t*)arg = (uintptr_t)&local;
    return NULL;
}

int main(void)
{
    uintptr_t stack = 0;
    void* mapping = mmap(NULL, 16 << 20, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    pthread_t thread;
    pthread_create(&thread, NULL, Thread, &stack);
    pthread_join(thread, NULL);
    printf("mapping %p, thread stack %#lx\n", mapping, (unsigned long)stack);
    return mapping != MAP_FAILED && (uintptr_t)mapping >= 0x80000000u && stack >= 0x80000000u ? 0 : 1;
}
EOF
"$KIT/scripts/armv6-cc" -O2 -Wall -Werror -fPIE -pie -pthread "$out/high-probe.c" -o "$out/high-probe"
qemu-arm -E LD_PRELOAD="$out/highmem.so" "$out/high-probe" > "$out/high-probe.log" 2>&1 ||
  die "With highmem.so, mappings still lie below 0x80000000: $(cat "$out/high-probe.log")"
echo "high: $(cat "$out/high-probe.log")"

for condition in plain terminal no-terminfo high; do
  dir="$out/$condition"
  mkdir -p "$dir"
  tar -xzf "$tarball" -C "$dir"
  runner="taskset -c $cpu qemu-arm"
  [[ "$condition" != high ]] || runner="$runner -E LD_PRELOAD=$out/highmem.so"
  run=(env PI_DEMO_RUNNER="$runner" PI_DEMO_ROOT="$QEMU_LD_PREFIX" sh "$dir/pi-demo/run.sh")
  rc=0
  case "$condition" in
    plain|high) "${run[@]}" < /dev/null > "$dir/run.log" 2>&1 || rc=$?;;
    terminal) TERM=xterm-256color script -qec "$(printf '%q ' "${run[@]}")" /dev/null < /dev/null > "$dir/run.log" 2>&1 || rc=$?;;
    no-terminfo) TERM=pi-demo-no-terminfo script -qec "$(printf '%q ' "${run[@]}")" /dev/null < /dev/null > "$dir/run.log" 2>&1 || rc=$?;;
  esac
  summary="$(grep -aE '^[0-9]+ of [0-9]+ passed' "$dir/run.log" | tail -n 1 || true)"
  if [[ "$condition" == terminal || "$condition" == no-terminfo ]] && ! grep -aq '^PASS demo in a terminal' "$dir/run.log"; then
    rc=1
  fi
  if [[ "$rc" -eq 0 ]]; then
    echo "PASS $condition: $summary"
  else
    echo "FAIL $condition: exit status $rc, ${summary:-no summary}; see $dir/run.log"
    grep -aE '^(FAIL|STOP)' "$dir/run.log" | head -n 10 || true
    failed=1
  fi
done

# Roots with the loader, libc and libm of the sysroot and nothing else, for run.sh to check.
make_root() {
  local root="$out/roots/$1" lib
  mkdir -p "$root/lib/arm-linux-gnueabihf" "$root/etc"
  cp -L "$QEMU_LD_PREFIX/lib/ld-linux-armhf.so.3" "$root/lib/"
  for lib in libc.so.6 libm.so.6; do
    cp -L "$QEMU_LD_PREFIX/lib/arm-linux-gnueabihf/$lib" "$root/lib/arm-linux-gnueabihf/"
  done
  cp -L "$QEMU_LD_PREFIX/etc/os-release" "$root/etc/"
  echo "$root"
}
# CONDITION ROOT STATUS PATTERN: run.sh against ROOT must exit with STATUS and print PATTERN.
expect_run() {
  local condition="$1" root="$2" status="$3" pattern="$4" dir="$out/$1" rc=0
  mkdir -p "$dir"
  tar -xzf "$tarball" -C "$dir"
  QEMU_LD_PREFIX="$root" PI_DEMO_RUNNER="taskset -c $cpu qemu-arm" PI_DEMO_ROOT="$root" sh "$dir/pi-demo/run.sh" < /dev/null \
    > "$dir/run.log" 2>&1 || rc=$?
  if [[ "$rc" -eq "$status" ]] && grep -aEq "$pattern" "$dir/run.log"; then
    echo "PASS $condition: $(grep -aE "$pattern" "$dir/run.log" | head -n 1)"
  else
    echo "FAIL $condition: exit status $rc, expected $status, and a line matching '$pattern'; see $dir/run.log"
    failed=1
  fi
}
expect_run no-libgcc "$(make_root no-libgcc)" 0 '^[0-9]+ of [0-9]+ passed'
grep -aq '^NOTE: the device has no libgcc_s.so.1' "$out/no-libgcc/run.log" ||
  { echo "FAIL no-libgcc: run.sh did not use lib/libgcc_s.so.1"; failed=1; }
root="$(make_root old-glibc)"
printf 'GNU C Library (GNU libc) stable release version 2.31.\n' > "$root/lib/libc.so.6"
expect_run old-glibc "$root" 1 '^STOP: glibc 2.31 is older than 2.34'
root="$(make_root no-loader)"
rm "$root/lib/ld-linux-armhf.so.3"
expect_run no-loader "$root" 1 '^STOP: there is no .*/lib/ld-linux-armhf.so.3'

# catch, built for the dev container, on a program that crashes, handles a signal, exits or waits.
native="$out/catch-native"
mkdir -p "$native"
cc -O2 -Wall -Wextra -Werror "$KIT/device/catch.c" -o "$native/catch"
cat > "$native/crash.c" <<'EOF'
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

static sigjmp_buf s_recover;

__attribute__((noinline)) void Fault(volatile int* p) { *p = 1; }

static void OnSegv(int signal) { siglongjmp(s_recover, signal); }

static void OnUsr1(int signal) { (void)signal; }

static void* Thread(void* arg) { Fault(arg); return NULL; }

static void* Idle(void* arg) { return arg; }

int main(int argc, char** argv)
{
    const char* mode = argc > 1 ? argv[1] : "";
    if (strcmp(mode, "exit") == 0)
        return 7;
    if (strcmp(mode, "wait") == 0)
        sleep(30);
    if (strcmp(mode, "handled") == 0)
    {
        signal(SIGSEGV, OnSegv);
        if (sigsetjmp(s_recover, 1) == 0)
            Fault(NULL);
        return 3;
    }
    if (strcmp(mode, "storm") == 0)
    {
        signal(SIGUSR1, OnUsr1);
        for (;;)
            raise(SIGUSR1);
    }
    if (strcmp(mode, "threads") == 0)
    {
        pthread_t threads[8];
        for (int i = 0; i < 8; i++)
            pthread_create(&threads[i], NULL, Idle, NULL);
        for (int i = 0; i < 8; i++)
            pthread_join(threads[i], NULL);
        return 5;
    }
    if (strcmp(mode, "thread") == 0)
    {
        pthread_t thread;
        pthread_create(&thread, NULL, Thread, NULL);
        pthread_join(thread, NULL);
    }
    Fault(NULL);
    return 0;
}
EOF
cc -O1 -fPIE -pie -pthread "$native/crash.c" -o "$native/crash"
read -r fault size < <(nm -S "$native/crash" | awk '$4 == "Fault" { print $1, $2 }')
expect() {
  local name="$1" status="$2" pattern="$3" rc=0
  shift 3
  timeout -s KILL 60 "$native/catch" "$@" > "$native/$name.stdout" 2> "$native/$name.stderr" || rc=$?
  if [[ "$rc" -ne "$status" ]] || { [[ -n "$pattern" ]] && ! grep -Eq "$pattern" "$native/$name.stderr"; }; then
    echo "FAIL catch $name: exit status $rc, expected $status, and stderr matching '$pattern'; see $native/$name.stderr"
    failed=1
    return
  fi
  echo "PASS catch $name"
}
in_fault() {
  local name="$1" offset
  offset="$(sed -nE 's|.*pc [^ ]*/crash\+0x([0-9a-f]+);.*|\1|p' "$native/$name.stderr" | head -n 1)"
  if [[ -z "$offset" ]] || (( 16#$offset < 16#$fault || 16#$offset >= 16#$fault + 16#$size )); then
    echo "FAIL catch $name: the pc is not located in Fault (0x$fault, 0x$size bytes); see $native/$name.stderr"
    failed=1
  fi
}
expect main 139 '^catch: thread [0-9]+: Segmentation fault \(code 1\) at 0;' -o "$native/main.report" "$native/crash"
in_fault main
# Without PTRACE_O_TRACECLONE the fault of the second thread would not be recorded.
expect thread 139 '^catch: thread [0-9]+: Segmentation fault' "$native/crash" thread
in_fault thread
expect handled 3 '^catch: thread [0-9]+: Segmentation fault' "$native/crash" handled
in_fault handled
expect exit 7 '' "$native/crash" exit
expect threads 5 '' "$native/crash" threads
expect timeout 124 'killed after 1 seconds' -t 1 "$native/crash" wait
expect storm 124 'killed after 1 seconds' -t 1 "$native/crash" storm
grep -q '^catch: exit status 139$' "$native/main.report" || { echo "FAIL catch report: see $native/main.report"; failed=1; }
exit "$failed"
