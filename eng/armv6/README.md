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
MOVW/MOVT thunks. Every `$a` range and A32 function symbol must start at a multiple of 4.
Linked files must be EABI5 hard-float without text relocations, and stripped ones are only
checked with their `.dbg` file, which has the mapping symbols. For the objects ILC writes
for ARMv6, `--relocations armv6` allows only R_ARM_NONE, R_ARM_REL32 in `$d` ranges,
R_ARM_CALL on unconditional and R_ARM_JUMP24 on any branches in `$a` ranges, R_ARM_ABS32
outside code and R_ARM_PREL31 in `.ARM.exidx`, and `--require-vfp-args` requires
`Tag_ABI_VFP_args` to declare VFP argument passing.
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
It configures them without `arc4random_buf`, which the sysroot's glibc 2.36 has and exports as
`GLIBC_2.36` on ARM; minipal then uses `getrandom`, and nothing in the pack needs a glibc newer
than 2.34 (see Running on a Raspberry Pi).
Nothing else can be built for armv6 yet: the JIT and ILC do not emit A32 code.

`m1/m1.sh STEP...` runs the M1 steps (`m1/m1.sh --list`) like `m0.sh` and records them in
`/work/logs/m1/results.jsonl`:

- `isa-gate` checks every file of the armv6 runtime pack with `armv6-isa-check.py`;
  `link-closure` links all of its archives into one executable per GC flavour and checks
  the result, so that code the linker adds is covered too, and that it needs no glibc symbol
  version newer than `GLIBC_2.34` (`m3/elfcheck.py glibc`).
- `build-hygiene` (`scripts/build-hygiene.py`) checks that every compile command used the
  ARMv6 flags and the sysroot, and that no header came from the build host.
- `helpers-armv6` and `libs-armv6` run the helper and native library harnesses on the
  armv6 build under `arm1176`; `helpers-armv7` and `libs-armv7` run them on the linux-arm
  build of `zero-diff` under `cortex-a7` as controls. `startup-armv6` runs the startup
  harness on each configuration of the armv6 build.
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
  ILC, the ARMv6 runtime code that replaces it, and the ILC and JIT code that M3 changes to
  emit A32.

`scripts/helpers-harness.sh armv6|armv7 ARCHIVE ASMOFFSETS` links the assembly helpers of a
`libRuntime` archive (write barriers, allocation, PInvoke, GC poll, stack probe, interface
dispatch) and the stub decoder `RhGetCodeTarget` into the C harness in `m1/helpers` and
checks their exact results, one QEMU process per check. The interface dispatch checks follow
a resolved target into the method, which `armv6` must enter at the address as it is and
`armv7` with the Thumb bit set; `RhGetCodeTarget` must decode the A32 stubs on `armv6`, and follow
their jump through a range extension thunk of lld or GNU ld, of a PIE or not, unless a method starts
at the thunk, and the Thumb-2 ones on `armv7`.

`scripts/startup-harness.sh AOTSDK` links the runtime of an armv6 `aotsdk` directory, as an
app is linked, with `m1/startup/managed.S`, which stands in for the output of ILC, and runs
it on `arm1176`. The runtime must initialize, register the module and return the exit code
of `__managed__Main`; stop with a fatal error at registration when a classlib function has
the Thumb bit; and turn a NULL read in managed code into a call of `RhThrowHwEx` in ARM
state, from A32 code and from Thumb code.

The `armv6` workflow runs the M1 steps for every push in three jobs per host (`toolchain`,
`armv6-native`, `armv7-zero-diff`). `m1-report` then compares the armv6 build with the
linux-arm build of the same host and the armv6 outputs of the two hosts (`m1/report.sh`).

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

## ARMv6 cross JIT (M2)

`scripts/build-runtime.sh armv6-jit` builds the JITs that run on the build host and target
other architectures (`clr.alljitscommunity`), among them `clrjit_unix_armv6_<host>`, the ARM
JIT built with `TARGET_ARMV6`, and the ARMv7 JIT `clrjit_universal_arm_<host>`. Keep these
artifacts apart from a host build of ILC, which packages every cross JIT it finds.

The ARMv6 JIT emits A32 code for ARM1176 with VFPv2. An address is loaded from an inline literal
(`ldr Rd, [pc, #4]; add Rd, pc, Rd; b .+8; .word addr - .`, with a RELATIVE32 relocation that ILC
writes as R_ARM_REL32), the address of a label in the method is computed from the PC with three
ADD or SUB instructions, and calls are BL or B with the A32 branch relocation (R_ARM_CALL or
R_ARM_JUMP24) or BLX and BX through a register. A call that passes a value in r12 never uses BL,
since lld's long branch veneer clobbers r12. Everything that needs a later milestone fails the
compile in Release and Checked builds with `NYI_ARMV6: <what>`. The JITs are loaded with
`--jitpath` by the ILC of a linux-arm build (`build-runtime.sh armv7`, Release) of the same
commit, since the JIT-EE interface changes, in `artifacts/bin` or in the `artifacts/bin` that
`LINUX_ARM_BIN` names; its NativeAOT SDK and framework are the references. ILC compiles for the ARMv6 JIT with `--targetarch:armv6`, which
sets the `CORJIT_FLAG_A32` that the ARMv6 JIT requires and the ARMv7 JIT rejects, and loads
`clrjit_unix_armv6_<host>` from its own directory without `--jitpath`. For that target, ILC
reports every method the JIT fails as error IL1005 with the reason, the Checked JIT's first
assertion or the Release JIT's result, goes on with the other methods, and then exits with 1
without writing an object. The checks below take the code bytes from the JIT; the objects ILC
writes for that target are checked by `m3.sh ilc-objects` (M3).

`m2/m2.sh STEP...` runs the M2 steps (`m2/m2.sh --list`) like `m1.sh` and records them in
`/work/logs/m2/results.jsonl`. A full run:

```bash
/kit/m2/m2.sh build-armv6-jit-release build-armv6-jit-checked jit-defines sysroot-armv6 sysroot-armv7 \
  corpus aot-zero-diff emitter-tests methods-armv6 exec-armv6 methods-armv7 exec-armv7 collect manifest
```

- `build-armv6-jit-release` and `build-armv6-jit-checked` run `build-runtime.sh armv6-jit`.
- `jit-defines` (`scripts/jit-defines.py`) checks in `compile_commands.json` that every
  object of the ARMv6 JIT and of `gcinfo_unix_armv6` is compiled with `TARGET_ARMV6` and
  `TARGET_ARM`, and that no other object is, in particular none of the ARMv7 JIT.
- `sysroot-armv6` and `sysroot-armv7` fetch the sysroots the execution harness runs with.
- `linux-arm` builds the linux-arm ILC (with its assemblies), NativeAOT SDK and framework
  (`build-runtime.sh armv7`, Release, which needs the armv7 sysroot) and copies them, with the
  static libraries of the framework's native code, to `LINUX_ARM_BIN` when that names another
  directory. CI keeps that directory between runs, keyed by the managed sources, `build-runtime.sh`
  and `common.sh`, which stages it. The build has no Source Link and maps source paths to `/_/`:
  ILC writes the MVIDs and source paths of the framework into its objects, and with them two builds
  of the same sources would only compile alike from the same commit and directory.
- `linux-arm-base` (`scripts/build-linux-arm-base.sh`) builds the same at the upstream commit in
  `upstream-base`, in a worktree, and copies it to `LINUX_ARM_BASE_BIN` (default
  `/work/linux-arm-base-bin`). CI keeps it per upstream commit, keyed with the dev image and the
  build scripts.
- `corpus` builds the method corpus and the oracle into `/work/m2`.
- `aot-zero-diff` (`scripts/aot-zero-diff.sh`) shows that the linux-arm NativeAOT output is that
  of the upstream commit, also when ILC, the JIT-EE interface and the ARMv7 JIT change together
  (ILC refuses a JIT of another JIT-EE version). It proves two things. Code generation: the ILC and
  `clrjit_universal_arm_<host>` of the `linux-arm` build and those of the `linux-arm-base` build,
  both with the NativeAOT SDK and framework of the base build, compile the same inputs for
  linux-arm to byte-identical objects. References: the framework assemblies of the two builds are
  byte-identical, and so are their NativeAOT SDK assemblies, apart from those the script lists
  with the reason: System.Private.CoreLib takes the Thumb bit of the interop thunks from the address
  of a method (`ThunkPool.cs`), because the ARMv6 apps use the same assembly, System.Private.TypeLoader
  compiles ILC's `TargetDetails.cs`, whose ARMv6 additions it does not use, and System.Private.Reflection.Execution and
  System.Private.StackTraceMetadata, whose PDBs record its MVID, may differ in their identity only
  (MVID, timestamps, PDB ID and checksum; `zero-diff.py identity`). A difference in any other
  assembly fails, but how CoreLib and TypeLoader differ is not checked.
  The inputs, built once against the base build and each compiled with and without `-O`, are the
  kit sample as the SDK compiles it, the same app with every method of CoreLib rooted, the corpus
  libraries with every method rooted, and further assemblies given on the command line. The step
  compiles everything twice with the ILC and JIT of the base build first (`--control`). A code
  difference is reported in `/work/aot-zero-diff/report.json` by section and symbol, with a
  disassembly diff of one method, the assemblies in `references.txt`; `summary.txt` has the
  builds, the object sizes and the timings.
- `emitter-tests` (`m2/emitter/run.sh`) runs the A32 emitter tests of the Checked ARMv6 JIT
  (`src/coreclr/jit/codegenarmv6test.cpp`). For each section, ILC compiles a trivial method
  (`m2/emitter/EmitterHost.cs`) with `JitEmitUnitTests`; the JIT emits the section's
  instructions through the emitter interface codegen uses and prints one `A32TEST` record per
  instruction with the instruction it expects in unified assembler syntax. `m2/emitter/check.py`
  requires each word to equal what LLVM MC and GNU as assemble from the record, to decode to an
  instruction that assembles back to it, and to pass the ISA gate. A record that names the symbol
  `target` (`bl target`, `.word target - .`) is a word with a relocation: the assemblers must give
  it the relocation that ILC writes in its object, and the word is compared in that object.
  `fuzz` sweeps every modified immediate constant and every register in every operand slot,
  `predicates` compares the immediate and offset predicates with what LLVM MC accepts, and each
  `neg-*` section must fail at the `NYI_ARMV6` or `NO_WAY` that `check.py --list` names for it.
- `methods-armv6` and `exec-armv6` compile the corpus with the Checked and Release ARMv6 JITs,
  check the code and run it on `arm1176`. `methods-armv7` and `exec-armv7` do the same with
  the ARMv7 JIT of the same build on `cortex-a7`, which compiles every row: the control of the
  checks, the harness and the oracle.
- `collect` writes the code of every compiled corpus method to `/work/m2/compare/code-MODE.tsv`.
  The `m2-report` CI job (`m2/report.sh`) requires the tables of the amd64 and arm64 hosts to
  be identical.
- `manifest` adds the JITs, ILC and the corpus manifest with their SHA-256 to the manifest of
  the run.

The corpus (`m2/corpus/build.sh`, in `/work/m2/corpus`) is:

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
  describes the columns). `ok` methods must compile at both levels, with no relocations but
  those of ARMv6 code; since M3 every corpus method is `ok`. `nyi:<reason>` ones must fail with
  one of the `NYI_ARMV6` messages that `manifest.py` lists for what the ARMv6 JIT still refuses,
  and `nyi:<reason>/ok` ones only at MinOpts, because the optimizer removes the feature.
  `skip:<reason>` ones are not compiled: ILC's single-method mode cannot select them. The
  vectors are `auto`, `range:LO..HI` for every integer argument or `none:<reason>`, reviewed so
  that the oracle, the execution harness and the M3 corpus runner can call every method that
  compiles: divisors are not 0, indices stay in bounds, recursion and `stackalloc` stay small,
  and a method that always throws, or that the oracle's runtime computes otherwise than
  linux-arm NativeAOT, has none.

The oracle, `m2/oracle/Oracle.cs`, runs on the runtime of the repository's SDK. It lists the
corpus methods with the IL features that the ARMv6 JIT of M2 left out (calls, statics, arrays,
throws, EH, switch, checked arithmetic, integer division and remainder, long multiplication,
variable long shifts, long/floating-point conversions, volatile accesses), which `manifest.py
check` compares with the manifest on every corpus build, and it computes the expected results on
IL_Conformance-style boundary values and seeded random ones.

A crash in ILC or the JIT ends one ILC process per method. On a host whose
`/proc/sys/kernel/core_pattern` pipes core dumps to a crash reporter (apport, systemd-coredump),
each of them is dumped despite `ulimit -c 0`; set the pattern to `core` first, as CI does.

`m2/methods.sh --mode armv6|armv7 --jit CHECKED_JIT [--release-jit RELEASE_JIT]` compiles
every row at MinOpts and with `-O` through ILC's single-method mode and checks each method
(`m2/methods.py`): the expected status, optimized code with `-O`, the same bytes in the ILC object
apart from relocated words and the words ILC resolves in place (an address in the method's own
section, a branch to the method itself), relocations only at their places in ARMv6 code
(R_ARM_REL32 at the literal word of an address load, R_ARM_CALL at an unconditional BL,
R_ARM_JUMP24 at another branch), a complete decode by llvm-mc that reassembles to the
same bytes, with the literal words as data, the ISA gate with `--relocations armv6` (armv6), the
JIT's disassembly against the decoder's after normalizing the mnemonics, GC and CFI offsets on
instruction boundaries, CFA adjustments that match the prolog, and the same bytes from the
Release JIT. In ARMv6 code, each conversion to an unsigned integer (`vcvt.u32`) must come after a
test for NaN that skips it and gives 0 (`vcmp`, `vmrs`, `mov #0`, `bvs`): an ARM1176 leaves an
operation on a NaN to the kernel's VFP support code, and Linux converts a NaN to an unsigned
integer as 0xFFFFFFFF, which `qemu-arm` does not reproduce. `m2/exec/run.sh --mode armv6|armv7` maps the code that the ILC object holds for every
method that compiles as `ok` without relocations into the C harness in `m2/exec` (a method with
relocations needs a link: it is only reported here, and the M3 corpus runner runs it), calls it
through `shim.S` with the AAPCS-VFP convention on the oracle's vectors, and requires the oracle's
results and preserved r4-r11, d8-d15, FPSCR control bits, sp and caller memory; a self-test first
checks that the harness catches each of these faults. Results go to `/work/m2/methods/MODE` and
`/work/m2/exec/MODE`.

To add a corpus method, add it to `stress.py`, or add its file to `bringup.txt`, run the
`corpus` step and append the rows that `manifest.py draft /work/m2/corpus/methods.jsonl
ASSEMBLY` prints for it to `bringup.tsv` after reviewing their status. A method that compiles
although its row says `nyi`, or fails with a message its reason does not list, fails
`methods-armv6`.

## ELF, relocations and calls (M3)

For `--targetarch:armv6`, ILC writes A32 objects: code symbols without the Thumb bit, code
aligned to 4, `$a` at the start of each code section and `$d` on each literal word that a REL32
or RELPTR32 relocation patches in code, ARM1176 build attributes (arm1176jzf-s, ARMv6KZ, Thumb-1
at most, VFPv2, VFP arguments) and `EF_ARM_ABI_FLOAT_HARD`, and an A32 `b` with R_ARM_JUMP24 as the
thunk of each undefined symbol. It refuses absolute and Thumb relocations in code. Its stubs are
A32 (`ARMEmitter`'s A32 mode): addresses load from a literal word the code branches over (`ldr rX,
[pc, #4]; add rX, pc, rX; b .+8; .word S - .`), a jump through an indirection cell is `ldr r12,
[pc, #4]; add r12, pc, r12; ldr pc, [r12]; .word cell - .`, unboxing stubs are `add r0, r0, #4;
b target`, and the barrier is the CP15 operation with r12, as `RhGetCodeTarget` and the linker
conformance rows expect.

M3 builds NativeAOT apps for ARMv6 without the SDK, links them with lld against the armv6 runtime
pack and runs them under `arm1176`, with the same apps built for linux-arm as the control.
`m3/m3.sh STEP...` runs the M3 steps (`m3/m3.sh --list`) like `m2.sh` and records them in
`/work/logs/m3/results.jsonl`. A full run, as CI runs it:

```bash
/kit/m3/m3.sh sysroot-armv6 sysroot-armv7 toolchain-versions linker-conformance build-armv6-jit-release \
  build-armv6-jit-checked build-armv6-release build-armv6-checked stub-encodings corpus methods-armv6 \
  ilc-objects apps-armv7 app-negatives app-stand-in corpus-runner-armv7 apps-armv6 census-armv6 \
  corpus-runner-armv6 suspension aot-zero-diff collect device-bundle device-rehearsal manifest
```

The steps take the linux-arm ILC, NativeAOT SDK, framework and native libraries from
`LINUX_ARM_BIN` and the same build of the upstream base from `LINUX_ARM_BASE_BIN` (`m2.sh linux-arm`
and `linux-arm-base`, see M2), and the cross JITs and the armv6 runtime packs from the
`artifacts/bin` that `JIT_BIN` and `ARMV6_BIN` name, by default the repository's, where the build
steps put them.

- `sysroot-armv6` and `sysroot-armv7` fetch the sysroots, as in the other runners.
  `build-armv6-jit-release` and `build-armv6-jit-checked` build the cross JITs (`build-runtime.sh
  armv6-jit`), `build-armv6-release` and `build-armv6-checked` the armv6 runtime pack
  (`build-runtime.sh armv6`).
- `toolchain-versions` fails unless the linkers that `armv6-cc` runs are ld.lld 18.1.3
  (`-fuse-ld=lld`) and GNU ld 2.42 (`-fuse-ld=bfd`), the assembler is GNU as 2.42 and `qemu-arm`
  is 8.2.2: the versions `linker-conformance` was proved with. The image does not pin them.
- `linker-conformance` (`m3/linker/run.sh [ROW...]`) assembles the fixtures in `m3/linker` for
  ARMv6KZ, links each with `m3/linker/harness.c` into a PIE with `-z text`, by lld and by GNU ld,
  gates every object (the fixtures with `--relocations armv6 --require-vfp-args`) and executable,
  and runs the executables under `arm1176`. The harness checks the result of each case, and each
  loaded address against the one that `dlsym` computes. Each row prints the linker behaviour it
  proves as `fact` lines, collected in `/work/m3/linker/facts.txt` (rows below); the outputs of a
  row are in `/work/m3/linker/ROW`.
- `stub-encodings` (`m3/stubs/run.sh`) needs the ILCompiler assemblies that `m2.sh linux-arm`
  stages (`coreclr/linux.arm.Release/ilc`). Its C# host scans `m3/stubs/StubCases.cs` for ARMv6 in
  process, as ILC scans a library, and writes the code of every ARM stub of the scan, a helper of
  each kind, a tentative method, jump stubs to a method and to an indirection cell, and each
  emitter operation over all registers and a range of immediates and offsets. `m3/stubs/check.py`
  requires each emitter word to equal what LLVM MC assembles from the case's instructions, every
  stub word to decode for ARM1176 and reassemble to itself, the stub shapes and relocations above,
  and a stub of each kind; the object that ILC's object writer makes of the stubs must pass the gate
  with `--relocations armv6 --require-vfp-args`, have a `$d` per literal word and link into a shared
  object with `-z text` by lld and GNU ld, together with hidden definitions of the data it refers to
  but does not define, as an app's object defines them (its undefined functions go through ILC's
  thunks, its undefined data does not); and the object writer must refuse an absolute and a Thumb
  relocation in code, naming the node. Results go to `/work/m3/stubs`.
- `corpus` builds the M2 corpus and oracle. `methods-armv6` compiles the corpus as `m2.sh
  methods-armv6` does, and `ilc-objects` gates the objects that ILC wrote for its methods with
  `--relocations armv6 --require-vfp-args`.
- `apps-armv7` and `apps-armv6` build and run the apps in `m3/apps` with `app.sh` for linux-arm and
  for ARMv6, with the Release and the Checked JIT, at MinOpts and with `-O`, for ARMv6 with the
  Release and the Checked runtime. The linux-arm builds are the control of every stage after ILC.
- `app-stand-in` links, checks and runs the armv6 runtime packs, Release and Checked, with the
  stand-in for ILC output of `m1/startup` in place of the code of `ret42`, whose exit status it
  returns.
- `app-negatives` (`m3/negatives/run.sh`) runs the negative controls, which take the linux-arm build
  of `ret42`: the ISA gate rejects its executable and its object (whose `.ARM.attributes` section
  ILC writes malformed for linux-arm, so a copy without it shows the Thumb code and relocations),
  lld does not link the object against the armv6 runtime pack (R_ARM_THM_JUMP24 to A32 code), ILC
  writes no object when the ARMv6 JIT is used without `CORJIT_FLAG_A32` or the ARMv7 JIT with it,
  `elfcheck.py` rejects a thunk to `RhpInterfaceDispatch` and accepts one to another function, and
  it rejects a thunk of ILC for data (`m3/negatives/data-thunk.S`) and accepts one for a function.
- `census-armv6` and `census-armv7` (`m3/census.sh`) list the methods of the apps' closures that
  the Checked JIT fails to compile, by reason; neither may find any. `census-armv7` also compiles
  every method singly, which checks the census tool itself.
- `corpus-runner-armv7` and `corpus-runner-armv6` (`m3/corpus-runner/run.sh`) run the M2 corpus as
  an app and compare its results with the oracle's. `corpus-runner-armv6` runs it with the Release
  and the Checked JIT: when an optimized compile fails, the Release JIT compiles the method again
  at MinOpts, and only the Checked JIT reports it.
- `suspension` (`m3/unwind/run.sh [APP...]`) checks how the runtime stops threads in managed code for
  a GC. A signal can stop a thread at any instruction, but the unwind table of a method holds only
  while its frame is established, so the runtime recognizes the A32 prologs and epilogs that the JIT
  generates (`Runtime/unix/A32PrologEpilog.h`) and lets the thread run on from there. `check.py`
  follows the SP through every method of the ARMv6 builds of `threads` and the corpus runner and
  requires each instruction at which the table does not hold to be recognized; it must fail for
  recognizers that lack a line or do not know the end of a stack probe. To cover that end, each APP
  must have a method of its own with a frame of a page or more; of the apps here, only `threads` has
  one. Then the builds of `threads` must pass with `qemu-arm -one-insn-per-tb`: `qemu-arm` delivers
  signals between translated blocks, so otherwise they arrive mostly at calls and returns, where the
  runtime can stop a thread without the recognizer.
- `aot-zero-diff` runs `scripts/aot-zero-diff.sh --control` (see M2) with the IL of the linux-arm
  builds of the apps and of the corpus runner's drivers as further inputs, so it comes after
  `apps-armv7` and `corpus-runner-armv7`.
- `collect` hard-links the object and the gate and shipping executables of every ARMv6 app build
  into `/work/m3/compare/outputs` and writes their manifest (`scripts/zero-diff.py manifest`) to
  `/work/m3/compare/outputs.json`.
- `device-bundle` (`device/bundle.sh`) packs apps for a run on a board as
  `/work/device/pi-demo.tar.gz`, and `device-rehearsal` (`device/rehearse.sh`) runs that bundle
  under `arm1176` as a board would (see Running on a Raspberry Pi). They need `apps-armv6` and
  `corpus-runner-armv6`.
- `manifest` adds the linkers and the SHA-256 of the linker conformance facts to the manifest of
  the run.

| Row | Kind | Checks |
|---|---|---|
| `near` | positive | `bl` (R_ARM_CALL) and `b`, `blne`, `bne` (R_ARM_JUMP24) to another object become direct branches that keep their condition. |
| `plt` | positive | `bl` and `b` to `strlen` go to its PLT entry, which writes only r12 and pc. |
| `island` | positive | The 16-byte address island of the ARMv6 JIT (`ldr rX, [pc, #4]; add rX, pc, rX; b .+8; .word S - .`, R_ARM_REL32 under `$d`) loads the address of a function in another section, of data, and of data in another object. |
| `far` | positive | `bl` and `b` across 33 MiB of padding go through a veneer, lld's `__ARMv4PILongBXThunk_*` or GNU ld's `__*_veneer`, that leaves r0-r11, sp and lr intact and changes r12; an island loads the far address. |
| `island-mapping` | negative | Without `$d`, the island works, but the gate decodes its linked word, and `--relocations armv6` flags its object. |
| `call-cond` | negative | R_ARM_CALL on `blne` loses the condition: lld writes `bl`, GNU ld `bleq`. |
| `abs32-text` | negative | R_ARM_ABS32 in `.text` fails both PIE links with `-z text`; with `-z notext` they get DT_TEXTREL, which the gate flags. |
| `thumb-jump24` | negative | lld refuses R_ARM_THM_JUMP24 to an A32 function when no input is ARMv6T2 or later; GNU ld adds a Thumb stub, which the gate flags. |
| `v7-input` | negative | One input tagged ARMv7 turns every lld veneer into movw/movt (`__ARMV7PILongThunk_*`), which the gate flags and `arm1176` traps; GNU ld keeps A32 veneers, but merges the build attributes to v7, which `--attributes-only` flags. |

The ISA gate's own fixtures, including those of the alignment, relocation and VFP argument
checks, run in the `isa-selftest` step of `m1.sh`.

`m3/app.sh [--target armv6|armv7] [--jit Release|Checked] [--runtime Release|Checked] [-O] APP`
builds an app with NativeAOT without the SDK and runs it. `APP` is a directory with C# sources,
`expected-exit` and `expected-stdout`, or the name of one in `m3/apps`. Each stage is a line of
`summary.txt` in the output directory (`/work/m3/apps/APP/TARGET-JIT-LEVEL`), and the first that
fails ends the build:

- `csc` compiles the app against the NativeAOT SDK's CoreLib and the framework.
- `ilc` compiles it with the ILC options of a Release PublishAot for linux-arm
  (`linux_arm_ilc_options` in `scripts/common.sh`) with InvariantGlobalization, since the apps do
  without ICU, `--directpinvoke:libc` and a map, for `--targetarch:armv6` with the ARMv6 JIT or
  `--targetarch:arm` with the ARMv7 JIT. The methods the JIT fails are listed by reason
  (`failed-methods.tsv`).
- `object` (armv6) gates the object with `--relocations armv6 --require-vfp-args`.
- `link` links the object as `Microsoft.NETCore.Native.Unix.targets` links an app with lld, plus
  `-z text`, by `armv6-cc` against the armv6 runtime pack or by clang for `armv7-linux-gnueabihf`
  against the linux-arm runtime, twice: `gate/APP` without and `APP` with `--discard-all`, which
  drops the mapping symbols the gate needs. Both have the same name, which lld writes into the
  version definitions.
- `identical` requires the program headers and allocated sections of the two links to be identical
  apart from the build ID (`m3/elfcheck.py compare`).
- `executable` checks `gate/APP` with `m3/elfcheck.py check`: a PIE (DF_1_PIE, an interpreter) for
  EABI5 hard-float without text relocations, an A32 entry point on armv6, dynamic relocations of the
  kinds R_ARM_RELATIVE, GLOB_DAT, JUMP_SLOT, ABS32 and TLS only and none in an executable segment.
  It prints every linker thunk with its target and fails on a thunk to a function that reads r12 on
  entry (the interface dispatch stubs), since thunks overwrite r12, and on armv6 on any thunk but
  lld's A32 ones. On armv6 each thunk that ILC writes for an undefined symbol (`X$thunk`) must be a
  `b` to `X`, and `X` a function: code that loaded the address of a thunk for data would read an
  instruction. On armv6 it must need no glibc symbol version newer than `GLIBC_2.34`
  (`m3/elfcheck.py glibc`), and the ISA gate then checks `gate/APP` with `isa-allowlist.json`.
- `run` runs `APP` under `arm1176` or `cortex-a7` and compares its exit status and output. On armv6
  it runs on one CPU of the host, like a Pi 1: QEMU translates the CP15 data memory barrier to
  nothing, so threads on several CPUs can see accesses reordered across it.

`--object OBJECT` takes the object instead of compiling the app, for the stand-in and the negative
controls, and `--no-object-gate` skips the gate of the object, for the negative controls.

The apps:

- `ret42` returns 42 from `Main`, so it runs only the startup and shutdown of the runtime and
  CoreLib.
- `features` prints one `PASS` or `FAIL` line per case through
  `[DllImport("libc"), SuppressGCTransition] write` and exits with 0 only if all pass. The cases
  cover calls (static, instance, recursive, many and hard-float arguments, structs; virtual,
  interface, generic virtual, delegates, function pointers), statics, static constructors and
  thread statics, strings, shared generics, switches, try/finally on the normal path, stackalloc,
  Volatile and Interlocked, boxing and unboxing stubs, long arithmetic and a P/Invoke with a GC
  transition. It throws no exception, starts no thread and does not force a GC, which `threads`
  covers.
- `hello` prints `Hello, World!` with `Console.WriteLine`. Console's first write sets up the
  terminal and signal handling, which starts a native thread, and writes through a synchronized
  `StreamWriter` with the UTF-8 encoder and a `SafeFileHandle`, the first finalizable object.
- `sysinfo` greets the board it runs on, or prints its arguments, and prints what the device tree,
  the kernel (`getauxval`, `uname`) and glibc report, through Console and `File.ReadAllText`. Its
  output depends on the machine, so only its exit status is checked. It reads only files that
  exist and parses with `TryParse`, so that no exception is thrown.
- `threads` prints one `PASS` or `FAIL` line per case: starting and joining threads, thread statics
  and locals, a static constructor race, Interlocked and Volatile, monitors, events, semaphores and
  other synchronization, the thread pool, tasks, timers and async, garbage collections that stop
  running threads, finalizers, exceptions thrown by code and by the hardware on several threads, and
  calls from native code through `UnmanagedCallersOnly` methods, on a thread that the runtime did
  not create and through the thunks of delegates.
- `nanbits` tests values for NaN with `double.IsNaN`, `x != x` and other compares of a value with
  itself, and compares each result with a test of the value's bits. The ARMv6 JIT compiles tests for
  NaN to integer instructions (`CodeGen::genCodeForNaNTest`), since the VFP11 leaves a compare of a
  NaN to the kernel. Code that uses the VFP gives the same results, so `apps-armv6` also checks the
  instructions of the tests (`m3/nantest.py`).

`m3/census.sh [--target armv6|armv7] [--jit Release|Checked] [--single-all] [--expect-none] [APP...]`
takes each app's closure, at MinOpts and with `-O`, from a linux-arm compile with the ARMv7 JIT.
A failed method contributes no callees, so a whole-app compile with the target's JIT reaches only
part of the closure; `m3/census.py` compiles the rest (everything with `--single-all`) in ILC's
single-method mode, which covers neither overloads after the first nor methods that ILC
generates. It prints the share of the closure covered and the failing methods by reason (the
Checked JIT's `NYI_ARMV6` message); `--expect-none` fails if a method fails. Results are in
`/work/m3/census/TARGET-JIT`. Once nothing fails, the app compiles cover the closures and a census
takes seconds.

`m3/corpus-runner/run.sh [--target armv6|armv7] [--jit Release|Checked] [--rows manifest|all]` runs
the M2 corpus as an app. `m3/corpus-runner/runner.py` takes the rows that the manifest says compile
at a level and that have vectors, as `exec` does; since M3 these are all the rows the driver can
call, those with calls, statics and relocations included, so `--rows all`, which adds the rows that
do not compile but take no parameters, selects the same rows. For each level it generates a driver
that calls each row's method on the oracle's vectors, through a function pointer, so that the
method's own code runs, or, for a method that is not public or takes byrefs, an UnsafeAccessor,
with an extern alias per corpus assembly, since BringUp files reuse type names. It builds the
driver with `app.sh` (`-O` for the optimized level) and compares its output with the oracle's
results as M2 does. Results are in `/work/m3/corpus-runner/TARGET-JIT-ROWS`.

The `m3` job of the `armv6` workflow runs the full list above for every push on `ubuntu-24.04` and
`ubuntu-24.04-arm`. It shares the cache of the linux-arm build with the `m2` job, keyed by the
managed sources, the Dockerfile, `build-runtime.sh` and `common.sh` (whose `stage_linux_arm` decides
what the cache holds), and keeps the base build per upstream commit, keyed with the Dockerfile and
the build scripts; on a miss it builds them with `m2.sh linux-arm` and `linux-arm-base`. It runs
`aot-zero-diff` in place of the `m2` job, and leaves out `census-armv7`, the control of the census
tool, which compiles every method of the closures singly (about 8.5 minutes on 8 cores); run it
when `census.sh` or `census.py` changes. `m3-report` (`m3/report.sh`) then requires the files of
`collect` to be byte-identical from the two hosts, and their corpus runner summaries, census
summaries and linker conformance facts to be the same. Nothing is excluded: the debug information
names only paths inside the container, which are the same on both hosts, so the build IDs, SHA-1
hashes of the files, must match too.

## Running on a Raspberry Pi

`device/bundle.sh` (the `device-bundle` step) packs ARMv6 apps for a run on a Raspberry Pi 1, a
Zero or a Compute Module 1, or another ARM1176 board, into `/work/device/pi-demo.tar.gz`, which the
`m3` job also uploads as the artifacts `pi-demo-amd64` and `pi-demo-arm64`:

- `hello` and `sysinfo`, and in `bin/` `ret42`, `features`, `threads`, `nanbits` and the corpus runner's
  drivers, at MinOpts and with `-O`, `features`, `hello` and `threads` also with the Checked runtime: the shipping links
  of `apps-armv6` and `corpus-runner-armv6` with the Release JIT, without debug information.
  `elfcheck.py compare` shows that their allocated bytes are those of the gate links;
  `/work/device/debug` keeps them with debug information, for symbolizing.
- `expected/`: each app's exit status and output on `arm1176`; for the corpus runner, its output
  there, which the oracle checked.
- `bin/smoke-v6`, `smoke/v6.S` built freestanding: the ARMv6K, CP15 and VFPv2 operations the port
  relies on, before any library loads.
- `bin/catch` (`device/catch.c`), which runs a program and its threads traced with ptrace where the
  kernel allows it, and for each SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP and SIGABRT writes the
  fault address and pc, lr and sp as addresses in the files mapped there, which `llvm-symbolizer
  --obj` resolves against `/work/device/debug`, at once, before it passes the signal on unchanged.
  It kills a program after a time limit and otherwise exits as the program did.
- `lib/libgcc_s.so.1` from the sysroot, for images without one.
- `run.sh`, `README`, `SHA256SUMS` of every file but `MANIFEST`, and `MANIFEST`, which records the
  build.

The executables need glibc 2.34 or later with the hard-float loader `/lib/ld-linux-armhf.so.3`:
Raspberry Pi OS Bookworm or later, or Yocto 3.4 (honister) or later for `MACHINE=raspberrypi`,
`raspberrypi0` or `raspberrypi-cm`. glibc 2.34 brought the 64-bit `time_t` functions that .NET
calls on ARM32 and exports them whether or not the rest of an image is built with 64-bit `time_t`,
as Yocto does from 4.3 (nanbield) on; that only matters to libraries whose API passes `time_t`,
such as OpenSSL. Every executable in the bundle must need `GLIBC_2.34` at most (`elfcheck.py
glibc`). To run the bundle:

```bash
scp -O pi-demo.tar.gz root@BOARD:/tmp/       # -O: dropbear, Yocto's usual SSH server, has no SFTP
ssh -t root@BOARD 'cd /tmp && tar -xzf pi-demo.tar.gz && sh pi-demo/run.sh'
```

`run.sh` is POSIX sh, as busybox runs it, needs no root and writes only `results/` and
`results.tar.gz` in its directory. It records the board's facts in `results/device.txt`, then stops
with one sentence if the bundle is damaged, its file system is mounted noexec, the CPU rejects
`smoke-v6`, the loader is missing (a musl or soft-float image) or glibc is older than 2.34, and uses
`lib/` if the board's `libgcc_s.so.1` is missing or unusable. It then runs each executable under
`catch` with a time limit, its input from `/dev/null` and `LC_ALL=C`, and prints a `PASS` or `FAIL`
line with the time it took and the alignment fixups the kernel made (`/proc/cpu/alignment`). In the
results of the corpus runner it takes the default NaNs of both signs as the same: the sign of a NaN
that an operation makes is not specified, and a board gives another one than `qemu-arm`. In a
terminal it ends with the demo, `hello` and `sysinfo` as one would run them, also under `catch`,
where Console also reads the terminfo entry of `TERM`; with the board's locale, unless it names a
character set other than UTF-8: Console throws, if only internally, for one that .NET does not
know, so the demo then sets `LC_ALL=C` too. A failed run leaves its output, `catch`'s report and the
end of `dmesg` in `results.tar.gz`, which `run.sh` also writes when it is interrupted.

`device/rehearse.sh` (the `device-rehearsal` step) runs `run.sh` from the bundle with the apps
under `arm1176` against the sysroot, through `PI_DEMO_RUNNER` and `PI_DEMO_ROOT`: without a
terminal; in a pseudo-terminal with a `TERM` whose terminfo entry the sysroot has and with one it
does not; and with `device/highmem.c` preloaded, which reserves the free address space below
0xA0000000, so that the GC heap and the stacks of threads lie above 0x80000000, as on a board,
where the kernel maps from the top down, while `qemu-arm` maps upwards from 0x40000000. Every run
must pass, as must a run against a root without `libgcc_s.so.1`, and `run.sh` must stop, saying
why, for a glibc 2.31 and for a root without the hard-float loader. `qemu-arm` has no ptrace, so
the step builds `catch` for the container and checks that it locates a crash in the main thread
and in another one, passes on a signal that the program handles, keeps the exit status, lets a
program with threads exit, and kills a program that runs too long, also one that keeps raising
signals. `m3-report` requires
`SHA256SUMS` to be the same from the two hosts.

What `arm1176` does not show, and only a board does: the VFP11 coprocessor leaves NaN, subnormal
and underflowing operands to the kernel's VFP support code, so such operations are slow and take a
different path than QEMU's softfloat; the kernel fixes up unaligned LDM, STM, LDRD and STRD, where
`qemu-arm` raises SIGBUS; a signal, such as the one that suspends a thread for
a GC, can arrive after any instruction, while `qemu-arm` delivers it between translated blocks; and
its memory, storage and speed.
