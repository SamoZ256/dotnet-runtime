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
| `armv6` | The ARMv6 build sysroot (below), based on Raspberry Pi OS Lite (Legacy, 32-bit) Bookworm, the oldest ARMv6 userspace with the glibc 2.34 time64 interfaces ARM32 .NET requires. |
| `armv6-trixie` | Raspberry Pi OS Lite (32-bit) Trixie, as installed. |

`scripts/import-sysroot.sh` imports other tar archives or disk images without mounting
them. ARMv6 sysroots are rejected if their startup objects or libgcc are tagged for a
newer architecture, and the build sysroot also if a development file is missing or a
`-dev` package does not have the version of its library.

## ARMv6 build sysroot

The image has no development files for OpenSSL, ICU, GSSAPI and LTTng, which the native
build requires. The build sysroot is therefore a build artifact: a recipe in
`sysroot/` and a published copy pinned by digest. Raspbian keeps only the newest version
of each package, so the recipe can no longer be rebuilt after the next Bookworm update of
a locked package; the published copy stays valid.

`scripts/build-sysroot.sh OUTDIR` writes `sysroot.tar.gz`, the sysroot under
`crossrootfs/armv6`, and `sysroot.manifest`. Its inputs:

- `bookworm.image`: the image URL and SHA-256 (the image's signature is also checked
  against the Raspberry Pi Downloads key) and the pin of the published copy.
- `bookworm.packages`: the image packages that are kept, with exactly the files their
  dpkg file lists name: libc, the GCC 12 libraries and headers, the kernel headers, the
  libraries the `-dev` packages need, and the archive keyrings.
- `bookworm-dev.lock`: the `-dev` packages added on top, each pinned by SHA-256.

The same inputs give a byte-identical tarball on every host. To update the inputs after
an image bump, extract the image and resolve the packages again:

```bash
eng/armv6/dev.sh run /kit/scripts/build-sysroot.sh --extract-image /work/image-root
eng/armv6/dev.sh run /work/runtime/eng/armv6/scripts/resolve-dev-debs.py --packages /work/image-root
```

`resolve-dev-debs.py` verifies the InRelease files of both archives with the keyrings in
the image and checks the signing keys' fingerprints. It resolves the `-dev` packages
against the image's dpkg status, so their versions equal those of the installed
libraries, and rewrites the lock and the package list. Review both diffs.

Starting `.github/workflows/armv6-ci.yml` by hand with the `publish_sysroot` input
builds the recipe on x64 and arm64 and requires identical tarballs. It then downloads the
Debian sources of every package in the sysroot (`scripts/fetch-sources.py`) and pushes
two artifacts to the repository named in `bookworm.image`:
`bookworm-<image date>-<hash of the lock and package list>`, whose only layer is the
tarball, and the same tag with `-sources`, holding the sources, copyright files and
manifests. Set `SYSROOT_LAYER` in `bookworm.image` to the layer digest from the run's
summary; `fetch-sysroot.sh armv6` then downloads that layer instead of running the
recipe. The package is linked to the repository that publishes it and has the same
visibility, so a public fork publishes a public package.

The kit does not use `eng/common/cross/build-rootfs.sh`: it no longer has an armv6
target, it needs root, chroot and binfmt (or Python modules the dev image lacks), it
installs the newest version of each package from a single mirror without pinning, and
it would produce the Raspbian userland rather than that of Raspberry Pi OS.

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
`ubuntu-24.04-arm` weekly, and when started by hand with the `baseline` input.

## ARMv6 native runtime (M1)

`scripts/build-runtime.sh armv6` builds the NativeAOT runtime and the framework native
libraries (`clr.nativeaotruntime+libs.native`) for armv6 against the ARMv6 build sysroot.
Nothing else can be built for armv6 yet: the JIT and ILC do not emit A32 code.

`m1/m1.sh STEP...` runs the M1 steps (`m1/m1.sh --list`) like `m0.sh` and records them in
`/work/logs/m1/results.jsonl`:

- `isa-gate` checks every file of the armv6 runtime pack with `armv6-isa-check.py`;
  `link-closure` links all of its archives into one executable per GC flavour and checks
  the result, so that code the linker adds is covered too.
- `build-hygiene` (`scripts/build-hygiene.py`) checks that every compile command used the
  ARMv6 flags and the sysroot, and that no header came from the build host.
- `helpers-armv6` and `libs-armv6` run the helper and native library harnesses on the
  armv6 build under `arm1176`; `helpers-armv7` and `libs-armv7` run them on the linux-arm
  build of `zero-diff` under `cortex-a7` as controls.
- `zero-diff` (`scripts/zero-diff.sh`) builds the linux-arm native runtime at the upstream
  commit in `upstream-base` and at `HEAD`, in the same directory, and requires identical
  output apart from debug information (`scripts/zero-diff.py`). `--control` builds the base
  twice first to show that the build is deterministic. `isa-control` requires the ISA gate
  to reject that linux-arm build. Update `upstream-base` when rebasing.
- `compare-builds` (`scripts/compare-builds.py`) requires the armv6 runtime pack to have
  the same files as linux-arm and its objects to be compiled with the same definitions,
  apart from the ones listed in `m1/defines-*.expected`.
- `thumb-coupled-inventory` counts the code that still assumes Thumb-2 managed code
  (`m1/thumb-coupled.tsv`): runtime code, which can only change together with the JIT and
  ILC, and the ILC and JIT code that M3 changes to emit A32.

`scripts/helpers-harness.sh armv6|armv7 ARCHIVE ASMOFFSETS` links the assembly helpers of a
`libRuntime` archive (write barriers, allocation, PInvoke, GC poll, stack probe, interface
dispatch) into the C harness in `m1/helpers` and checks their exact results, one QEMU
process per check.

The `armv6` workflow runs the M1 steps for every push in three jobs per host (`toolchain`,
`armv6-native`, `armv7-zero-diff`). `m1-report` then compares the armv6 build with the
linux-arm build of the same host and the armv6 outputs of the two hosts (`m1/report.sh`).

## ARMv6 cross JIT (M2)

`scripts/build-runtime.sh armv6-jit` builds the JITs that run on the build host and target
other architectures (`clr.alljitscommunity`), among them `clrjit_unix_armv6_<host>`: the
ARM JIT built with `TARGET_ARMV6`, which ILC loads with `--jitpath`. Keep these artifacts
apart from a host build of ILC, which packages every cross JIT it finds.

`m2/m2.sh STEP...` runs the M2 steps (`m2/m2.sh --list`) like `m1.sh` and records them in
`/work/logs/m2/results.jsonl`:

- `build-armv6-jit-release` and `build-armv6-jit-checked` run `build-runtime.sh armv6-jit`.
- `jit-defines` (`scripts/jit-defines.py`) checks in `compile_commands.json` that every
  object of the ARMv6 JIT and of `gcinfo_unix_armv6` is compiled with `TARGET_ARMV6` and
  `TARGET_ARM`, and that no other object is, in particular none of the ARMv7 cross JIT
  `clrjit_universal_arm_<host>`.
- `jit-zero-diff` (`scripts/jit-zero-diff.sh`) shows that the ARMv7 cross JIT generates the
  same code as at the upstream commit in `upstream-base`. It builds
  `clrjit_universal_arm_<host>` at both commits in one worktree, compiles the same inputs
  for linux-arm with each through one ILC, and requires byte-identical objects. The inputs,
  each compiled with and without `-O`, are the kit sample as the SDK compiles it, the same
  app with every method of CoreLib rooted, and the IL assemblies given after the commits,
  compiled as libraries with every method rooted. `--control` first compiles everything
  twice with the base JIT. JIT builds are kept per commit under `/work/jit-zero-diff/jits`.
  A difference is reported in `/work/jit-zero-diff/run/report.json` by section and symbol,
  with a disassembly diff of one method, preferably one whose size changed.
- `manifest` adds the JITs and ILC with their SHA-256 to the manifest of the run.

ILC, the NativeAOT SDK and the framework come from a linux-arm build (`build-runtime.sh
armv7`) in `artifacts/bin`, or from the `artifacts/bin` directory in `LINUX_ARM_BIN`, such
as that of an M0 run.

## Native library harness

`scripts/libs-native-harness.sh armv6|armv7 NATIVE_DIR AOTSDK_DIR` links the framework's
native static libraries (the runtime pack's `native` directory) and the runtime's minipal
(`aotsdk`) into the C program in `m1/libs`, in the order a NativeAOT app links them. It
runs the program under QEMU against the sysroot's ICU, OpenSSL and GSSAPI and prints one
`PASS` or `FAIL` line per check:

- System.Native file I/O with sizes past 4 GiB and times past 2038;
- zlib, Brotli and Zstandard round trips;
- ICU collation and casing;
- SHA-256, HMAC, and X.509 validity through the OpenSSL shim's 32-bit `time_t` path;
- loading GSSAPI.

The `armv7` profile on the `linux-arm` build is the control for `armv6`. `ROOTFS_DIR`
selects another sysroot.

```bash
cd /work/runtime/artifacts/bin
/kit/scripts/libs-native-harness.sh armv7 \
  microsoft.netcore.app.runtime.linux-arm/Release/runtimes/linux-arm/native coreclr/linux.arm.Release/aotsdk
```

## Method corpus (M2)

The A32 JIT is tested on single methods compiled by the linux-arm ILC of `build-runtime.sh
armv7` (or the `artifacts/bin` named by `LINUX_ARM_BIN`), which loads the JIT under test
with `--jitpath`. `m2/corpus/build.sh` builds the inputs into `/work/m2`:

- the CodeGenBringUpTests files listed in `m2/corpus/bringup.txt`, compiled unchanged with
  stubs of the xunit attributes (`m2/corpus/Xunit.cs`); files that define the same type name
  go into an assembly of their own;
- `Stress.cs`, written by `m2/corpus/stress.py` with the seed `M2_SEED` (default 1):
  constants of one to four rotated 8-bit chunks, ALU and compare immediates around the
  rotated-imm8 limits, loads and stores beyond the halfword and word offset limits, int64
  carry chains, constant shifts, every compare condition, narrow arguments and results, and
  VFPv2 arithmetic and conversions;
- `manifest.tsv`, `m2/corpus/bringup.tsv` followed by the generated rows: one row per method
  with its signature, its expected status and its input vectors (`m2/corpus/manifest.py`
  describes the columns). `ok` methods must compile to relocation-free code, `nyi:<reason>`
  ones must fail explicitly in the ARMv6 JIT, and `skip:<reason>` ones cannot be selected
  by ILC;
- the host oracle, `m2/oracle/Oracle.cs`, built for the runtime of the repository's SDK. It
  lists the corpus methods with the IL features that make a method `nyi` in M2 (calls,
  statics, arrays, throws, EH, switch, checked arithmetic, integer division and remainder,
  long multiplication, variable long shifts, long/floating-point conversions), which
  `manifest.py check` compares with the manifest, and computes the expected results.

`m2/methods.sh --mode armv6|armv7 --jit CHECKED_JIT [--release-jit RELEASE_JIT]` compiles
every row at MinOpts and with `-O` and checks the code of each method (`m2/methods.py`): the
compile status the manifest expects, optimized code with `-O`, a complete decode by
llvm-mc that reassembles to the same bytes, the ISA gate (armv6), the JIT's disassembly
against the decoder's after normalizing the mnemonics, GC and CFI offsets on instruction
boundaries, CFA adjustments that match the prolog, and the same bytes from the Release JIT.
`armv6` expects A32 code from `clrjit_unix_armv6_<host>`; `armv7` is the control with
`clrjit_universal_arm_<host>`, which compiles every row. Results go to
`/work/m2/methods/MODE/results.jsonl`.

`m2/exec/run.sh --mode armv6|armv7` maps the code of every compiled `ok` method into the C
harness in `m2/exec`, calls it through `shim.S` with the AAPCS-VFP convention on the
oracle's vectors (IL_Conformance-style boundary values and seeded random ones) under
`arm1176` or `cortex-a7`, and requires the oracle's results and preserved r4-r11, d8-d15,
FPSCR control bits, sp and caller memory. A self-test first checks that the harness catches
each of these faults.

To add a corpus method, add it to `stress.py`, or add its file to `bringup.txt` and append
the rows that `manifest.py draft /work/m2/corpus/methods.jsonl ASSEMBLY` prints for it to
`bringup.tsv` after reviewing their status.

The ARMv7 control on an arm64 host, after `build-runtime.sh armv7` with `CONFIG=Release`
and `CONFIG=Checked`:

```bash
/kit/m2/methods.sh --mode armv7 \
  --jit /work/runtime/artifacts/bin/coreclr/linux.arm.Checked/arm64/libclrjit_universal_arm_arm64.so
/kit/m2/exec/run.sh --mode armv7
```
