# ARMv6 NativeAOT development kit

Tools for bringing up NativeAOT on Linux ARMv6 (ARM1176JZF-S, as in the Raspberry Pi 1
and Zero) and for comparing it with the existing ARMv7 (`linux-arm`) target. None of
this is part of the product build.

Builds run in a Linux container on a linux-x64 or linux-arm64 host (Apple Silicon via
Docker Desktop works). ARM32 code is only ever executed by `qemu-arm` in user mode with
an explicit CPU model: `arm1176` for ARMv6, `cortex-a7` for the ARMv7 baseline.

## Quick start

```bash
eng/armv6/dev.sh image                                # build the dev image
eng/armv6/dev.sh run /kit/m0/m0.sh doctor qemu-smoke  # check the toolchain and QEMU
eng/armv6/dev.sh shell                                # interactive shell
```

`dev.sh` mounts this repository at `/work/runtime` and this directory at `/kit`.
`artifacts/`, `.dotnet/`, the NuGet cache, sysroots and logs live in Docker volumes, so
the Linux build never mixes with a host build of the same checkout. Set
`ARMV6_HOST_WORK` to keep that state in host directories instead (used in CI), and
`ARMV6_EXCHANGE` to mount a host directory at `/exchange`.

## Sysroots

`scripts/fetch-sysroot.sh NAME` downloads, verifies and imports a pinned sysroot into
`/work/sysroots/NAME`:

| Name | Contents |
|---|---|
| `armv7` | The `linux-arm` rootfs of the build image used by upstream CI (Ubuntu 22.04). |
| `armv6` | Raspberry Pi OS Lite (Legacy, 32-bit) Bookworm, the oldest ARMv6 userspace with the glibc 2.34 time64 interfaces ARM32 .NET requires. |
| `armv6-trixie` | Raspberry Pi OS Lite (32-bit) Trixie. |

`scripts/import-sysroot.sh` imports other tar archives or disk images without mounting
them. ARMv6 sysroots are rejected if their startup objects or libgcc are tagged for a
newer architecture.

## Running ARM32 executables

```bash
ARM_PROFILE=armv6 /kit/scripts/qemu-run.sh ./app        # arm1176, armv6 sysroot
ARM_PROFILE=armv7 /kit/scripts/test-target.sh ./app     # cortex-a7, armv7 sysroot, logged
CONFIG=Checked /kit/scripts/upstream-tests.sh arm smoke # src/tests NativeAOT tests
```

The profile is exported as `QEMU_CPU` and `QEMU_LD_PREFIX`, so child processes started
by a test keep the same CPU model. `qemu-smoke.sh` reports whether the host can run ARM32
executables without `qemu-arm` (a binfmt handler or native AArch32); on such hosts only
explicit `qemu-arm` runs are meaningful.

QEMU's `arm1176` model does not trap Thumb-2 code, and lld keeps the build attributes of
its first input only, so neither proves that a linked file is ARMv6 code.
`scripts/armv6-isa-check.py` checks objects, archives (member by member) and linked files.
All code must be A32; Thumb-1 is rejected too. Each instruction must decode for ARM1176
with llvm-mc and must not be one of the ARMv6T2, VFPv3 or NEON forms that LLVM decodes
anyway, nor a coprocessor instruction that ARM1176 does not implement. Relocatable
objects must not ask for more than ARMv6KZ and VFPv2 in their build attributes or use
Thumb, MOVW/MOVT or TLS descriptor relocations: a single ARMv7 object makes lld write
MOVW/MOVT thunks. Linked files must be EABI5 hard-float without text relocations, and
stripped ones are only checked with their `.dbg` file, which has the mapping symbols.
`--attributes-only` is for libraries built by GCC, such as those of the sysroot. The
known exceptions are listed with their reasons in `isa-allowlist.json` (`--allowlist`).
Entries name their input files, so a linked executable that contains one of these
functions needs entries of its own; an entry that does not match exactly fails the
check. `scripts/isa-selftest.sh` checks the gate against the fixtures in `smoke/isa/`.

## Toolchain qualification

`scripts/armv6-cc [--c++] ARGS...` runs clang against the armv6 sysroot (or `ROOTFS_DIR`)
with the target, sysroot and code generation flags of the runtime's armv6 build.
`scripts/toolchain-check.sh ROW...|all` builds the programs in `smoke/toolchain/` with it,
checks every object and linked file with the ISA gate, runs every executable on `arm1176`
and writes its results to `/work/toolchain/<host>/<row>/`:

| Row | Checks |
|---|---|
| `link` | C and C++ as PIE and `-static`, C++ also with static libstdc++ and libgcc. `-static-pie` is unsupported: glibc has no static PIE support for 32-bit ARM, so there is no `rcrt1.o`. |
| `tls` | Local-exec, initial-exec, general-dynamic and `dlopen`'d TLS in 4 threads, without TLS descriptors. |
| `eh` | C++ exceptions across a shared library both ways, a C frame and threads, and from libstdc++; dynamic and static. |
| `atomics` | 1 to 8-byte atomics are inline; 3 and 16-byte ones need `-latomic`; a 4-thread stress test. |
| `barriers` | Fences are the CP15 barrier, never `dmb`, `dsb` or `isb`. |
| `abi` | 16 AAPCS-VFP checks across a library built at `-O0` and `-O2`, and calls into glibc and libm. |
| `time64` | 64-bit `time_t` and `off_t`, bound to the `GLIBC_2.34` functions. |
| `isolation` | Include and library directories and link inputs stay in the sysroot; the headers of the runtime's dependencies resolve inside it or not at all. |
| `sysroot-isa` | The sysroot's startup objects and static libraries pass the ISA gate, its shared libraries the attribute check. |
| `negative` | The ARMv7 build of the `abi` program stops with SIGILL in `main`; the gate flags it and `smoke/{forbidden,thumb2}.S`. |

In these rows, functions that a static link copies from an archive member keep that
member's allowlist entries.

## Baseline (M0)

`m0/m0.sh STEP...` runs the baseline steps (`m0/m0.sh --list`) and records each outcome
in `/work/logs/m0/results.jsonl`. `m0/report.py` combines the results of several hosts
into one table. Expected test counts are taken from upstream CI for the same commit.
`.github/workflows/armv6-ci.yml` runs the same steps on `ubuntu-24.04` and
`ubuntu-24.04-arm` for pushes to the `armv6` branch of a fork.
