# Developing MyOS

Everything needed to build, run and work on MyOS. See also
[testing](testing.md), [debugging](debugging.md) and the [roadmap](todo.md).

## Prerequisites

| Tool | Version | Needed for |
| --- | --- | --- |
| [Zig](https://ziglang.org/download/) | 0.17.1 | everything |
| [Limine](https://github.com/Limine-Bootloader/Limine) | 12.11.1 (it must support `kaslr` and relocatable kernels) | the bootable ISO |
| xorriso | 1.5.8.pl02 (any recent one works) | the bootable ISO |
| QEMU (x86-64) | 11.1.3 (the tests expect its `max` CPU: AVX, RDRAND, SMEP/SMAP/UMIP) | running and testing |
| binutils (`objdump`) | any | the stack frame check in `zig build test` |
| OVMF (edk2) | any | UEFI boot in `scripts/run-qemu.sh` (optional, `--bios` works without) |
| GDB | any | debugging (optional) |
| kcov | 43 | `zig build coverage` (optional) |

The versions are the ones in `tools.versions`, which CI installs exactly
(kcov: 43). The build compares your tools with that file and prints a
warning for any that differ; it does not stop. See
[testing](testing.md#ci) for the check and how to install a pinned version.

Arch Linux:

```bash
sudo pacman -S zig zls limine xorriso qemu-desktop edk2-ovmf binutils gdb kcov
```

Debian/Ubuntu (Zig, Limine and QEMU are not packaged in the right versions;
install them with the scripts, as CI does):

```bash
sudo apt install xorriso ovmf binutils gdb \
    ninja-build pkg-config python3-venv libglib2.0-dev libpixman-1-dev libslirp-dev
scripts/install-zig.sh ~/.local/zig              # checksum-verified 0.17.1
export PATH=~/.local/zig:$PATH
scripts/install-limine.sh ~/.local/limine        # checksum-verified 12.11.1
export LIMINE=~/.local/limine PATH=~/.local/limine:$PATH
scripts/install-qemu.sh ~/.local/qemu            # optional: builds 11.1.3, the version CI uses (the packaged one is older)
export PATH=~/.local/qemu/bin:$PATH
scripts/install-kcov.sh ~/.local                 # optional, for coverage
```

`scripts/build.sh` looks for Limine's boot files in `$LIMINE` (default
`/usr/share/limine`) and runs the `limine` tool from `PATH`.

## First-time setup

The console font is not in the repository. Put it in place once:

```bash
scripts/fetch-font.sh
scripts/fetch-sysroot.sh   # done by scripts/build.sh, which fetches when the pinned list changed: the C library for dynamically linked programs
```

`scripts/fetch-font.sh` copies kbd's `default8x16` font from
`/usr/share/kbd/consolefonts/` to `src/assets/font.psf`, or downloads the
same file (checksum verified) if kbd is not installed. The kernel embeds it
at compile time, so the build fails without it.

The test programs for Linux (`tests/fixtures/src`: C, Rust, Go and .NET)
are not stored as binaries. `scripts/build.sh --package-test` builds them
with `tests/fixtures/build.sh`, using whatever of zig, gcc, rustc (with the
`x86_64-unknown-linux-musl` target), cargo, go and the .NET SDK this
machine has, and only when their sources or the toolchains changed. A
program whose toolchain is missing is left out, and the kernel test for
it says it was skipped. (`MYOS_FIXTURES_PREBUILT=1` takes `tests/fixtures/bin` as it
is, without building: CI builds the fixtures once, in its tools job.)

To run a program of your own, published elsewhere, put its folder under
a directory and name that directory when building the image:

```bash
dotnet publish -c Release -r linux-x64 --self-contained -o extra/app
MYOS_INITRD_EXTRA=extra scripts/build.sh    # the program is /app/<name>
```

`scripts/fetch-sysroot.sh` downloads Debian 13's glibc, libgcc and
libstdc++ packages (pinned by checksum) and unpacks the dynamic loader and
the shared libraries to `sysroot/`, which is not in the repository.
`scripts/build.sh` puts them into the image at the paths Linux programs
expect (`/lib64/ld-linux-x86-64.so.2`, `/lib/x86_64-linux-gnu/`). `scripts/build.sh` runs it every time, and it fetches again only when the stamp in `sysroot/.complete` is not that of the pinned list (a `sysroot/` of an older list, copied from another checkout, is replaced); offline,
everything still builds and statically linked programs run, dynamically
linked ones do not start, and the kernel tests for them report that they
were skipped. The pinned packages are in
`tests/fixtures/sysroot/packages.txt`. This fetch is for the tests
alone: a release is built without the libraries and carries nothing of
Debian's (they are other projects' binaries under the LGPL, and passing
them on has terms of its own). On a released MyOS the C library comes
with Debian: `userland install debian`, at the prompt of the installed
system ([below](#installing-myos-onto-a-disk)).

Then build and boot:

```bash
scripts/build.sh      # zig build + os.iso (+ disk.img the first time)
scripts/run-qemu.sh   # boots into the shell; try "ls /usr/bin", or "exit"
```

## Building

| Command | What it does |
| --- | --- |
| `zig build` | Build the kernel (`zig-out/bin/kernel.elf`) and user programs (`zig-out/bin/*.elf`). |
| `scripts/build.sh` | `zig build`, then pack the initrd and create `os.iso`. Creates `disk.img` (the NVMe disk: the system's image and its state, below) if it doesn't exist, and writes the image onto it again each time. |
| `zig build docs` | Generate API docs from `//!` and `///` comments into `zig-out/docs/`. |
| `zig build test-host` | Native host unit tests. |
| `zig build test-kernel` | Compile the test kernel only (no QEMU). |
| `zig build check-frames` | Check that no kernel function has a stack frame near the size of a stack guard page, and in a Debug build that the functions on the deepest paths stay under their ceilings (see [testing](testing.md#stack-frame-check)). |
| `zig build check-models` | Model-check the kernel's blocking protocols (see [testing](testing.md#model-checks)). |
| `zig build check-dispatch` | Check that the normal kernel calls its syscall dispatcher directly (see [testing](testing.md#syscall-dispatch-check)). |
| `zig build test-qemu` | Package a test ISO and run the QEMU scenarios (listed in [testing](testing.md#qemu-integration-test-scenarios)). |
| `zig build test` | Host tests, the model checks, the stack frame and syscall dispatch checks and QEMU scenarios. |
| `zig build coverage` | Host tests under kcov; report in `zig-out/coverage/`. |
| `scripts/fetch-seed.sh` | Fetch the seed (Debian's first tree, [below](#the-seed-debians-first-tree)) into `zig-out/seed/seed.tar` from the "Seed" workflow's artifact (with `gh`) and check it against `tools/seed/seed.sha256`; does nothing when it is there, or when none is pinned; says what to do when there is none to fetch. `scripts/build.sh --package-test` then also makes `zig-out/test/os-seed.iso`, which the QEMU scenario `seed` boots. |
| `scripts/test-release.sh` | Build a release (`scripts/build.sh --release 0.0.0-test`), check its files (one ISO, the kernel with symbols, `SHA256SUMS`; nothing of Debian's on the ISO) and boot that ISO with the release kernel and an empty disk: the prompt from memory, `myos-install`, then the disk alone; and with the seed (`scripts/fetch-seed.sh`), Debian installed from that prompt, the boot into it, and a package `apt` installs ([testing](testing.md#ci)). |
| `tools/bench/run.sh [--cpus N] [--save]` | The benchmark (`tools/bench/bench.zig`) in a Linux guest (the host's kernel, with and without mitigations) and a MyOS guest under the same QEMU and KVM; prints the medians side by side. `--save` keeps them in `tools/bench/results/<commit>.csv`; every run is compared with the newest kept results for the same CPU count and names what is more than 10% worse, as MyOS / Linux (a commit that changes speed keeps its results, so the next one is compared with it). The results say what MyOS ran with (ReleaseSafe, UMIP, SMEP, SMAP, guard pages, user-copy checks, KASLR). It also measures storage on an NVMe disk both guests get alike ([below](#storage-against-linux)). Needs KVM. |

Build options (they apply to the test commands too):

| Option | Values | Default |
| --- | --- | --- |
| `-Doptimize` | `Debug`, `ReleaseSafe`, `ReleaseFast` | `Debug` |
| `-Dlog-level` | `err`, `warn`, `info`, `debug` | `debug` in Debug, `info` otherwise |
| `-Dassertions` | `true`, `false` | `true` |
| `-Dalloc-debug` | `true`, `false` (log every heap allocation) | `false` |
| `-Dstack-usage` | `true`, `false` (measure kernel stack high-water marks) | `true` for Debug, else `false` |
| `-Dpoison` | `true`, `false` (fill freed heap memory and pages with a pattern, and check it when heap memory is reused; a heap block over 8 KiB only at its ends, `docs/testing.md`) | `true` for Debug, else `false` |
| `-Dallow-meltdown` | `true`, `false` (boot on CPUs where user programs can read kernel memory, instead of refusing) | `false` |
| `-Dstack-probe` | `true`, `false` (the test kernel measures the deepest path of each call: [debugging](debugging.md)) | `false` |
| `-Dbench` | `true`, `false` (the test kernel built as a release kernel is, without poisoning and stack measuring, and with the sampling profiler, `/proc/profile`: what `tools/bench` runs) | `false` |
| `-Dversion` | the name in the boot banner (releases) | `dev` |
| `-Dtest-filter` | name filter for `test-host` | none |

`scripts/build.sh` always builds with the defaults. `MYOS_KASLR=no
scripts/build.sh` makes an ISO that loads the kernel at its link address
instead of a random one (for debuggers). For an optimized ISO, run
`zig build -Doptimize=ReleaseSafe` and then repackage; `build.sh` packages
whatever is in `zig-out/bin`.

### Build outputs

| Path | Contents |
| --- | --- |
| `zig-out/bin/` | `kernel.elf`, `kernel-test.elf`, the system's programs (`bin-*`, put at `/usr/bin/<name>`), test programs (`test-*.elf`, at `/test/<name>` in the test image), `net-peer` (the host's end of the network tests), `mkgpt` (writes a GPT onto a disk image), `mkfat` (makes a FAT32 volume), `mkerofs` (makes an EROFS image), `mkfs-myfs` and `fsck-myfs` (make and check a [myfs](filesystem.md) volume), `crash-replay` (replays a recorded run's block writes at every crash point: `docs/persistence.md`) |
| `zig-out/disk/nvme-test.img` | The QEMU tests' NVMe disk, 96 MiB with a GPT of four partitions (FAT32, EROFS and myfs volumes on three of them: [testing](testing.md#qemu-integration-test-scenarios)); `scripts/test-qemu.sh` boots each scenario with a copy of it |
| `os.iso`, `iso_root/`, `initrd/` | Bootable image and the files packed into it (from `scripts/build.sh`) |
| `disk.img` | The NVMe disk for `scripts/run-qemu.sh` (256 MiB, sparse): a partition `root` holding the system's image (EROFS, the same tree as the initrd; written again by every build) and a partition `state` holding what the machine wrote (myfs; made once and kept: delete `disk.img` to start afresh). The command line in `limine.conf` names both (`root=LABEL=root state=LABEL=state`): the image is the root, and the state's directories are `/var`, `/home`, `/root` and, over the image's, `/etc` (`src/kernel/fs/sysdisk.zig`). Without the disk, or with one that has no such partitions, the system runs from the initrd and keeps nothing. |
| `zig-out/seed/seed.tar` | The seed, as `scripts/fetch-seed.sh` fetched and checked it |
| `zig-out/archive/archive.tar` | The archive (Debian's own packages for CI's `apt`), as `scripts/fetch-seed.sh archive` fetched and checked it, once one is pinned |
| `zig-out/test/` | Test ISO (`os.iso`; `os-seed.iso`, the same with the seed beside it, where there is a seed; `os-install.iso`, the form MyOS is installed from) and per-scenario serial logs (`<scenario>/serial.log`) |
| `os-install.iso` | The ISO MyOS is installed from, its root the system's image in memory (`root=boot-image`), the initrd only the drivers ([architecture](architecture.md#the-iso-myos-is-installed-from-and-the-installed-disk)). It is the form of a release's one ISO, `myos-<version>.iso`, which a release build makes in its place; `os.iso` beside it boots from its initrd, names a disk's partitions and is never released |
| `zig-out/docs/` | Generated API docs (serve over HTTP: `python3 -m http.server -d zig-out/docs`) |
| `zig-out/coverage/` | kcov report |

All of these are ignored by git.

## Running

`scripts/run-qemu.sh` boots `os.iso` with the serial port on the terminal:

| Option | Effect |
| --- | --- |
| `--bios` | Legacy BIOS boot instead of UEFI (OVMF) |
| `--no-kvm` | Software emulation even if `/dev/kvm` is usable |
| `--gdb` | Start paused and wait for GDB on `localhost:1234` (see [debugging](debugging.md)) |
| `--smp N` | Give the machine N CPUs (default 1). The kernel starts them all and says how many came up |
| `-- <args>` | Extra QEMU arguments |

It runs roughly:

```bash
qemu-system-x86_64 -M q35 -m 2G -cdrom os.iso \
  -bios /usr/share/edk2/x64/OVMF.4m.fd \
  -serial stdio -no-reboot -no-shutdown -enable-kvm -cpu host \
  -drive file=disk.img,if=none,id=nvm,format=raw \
  -device nvme,serial=myos0001,drive=nvm
```

Kernel output goes to both the serial port (your terminal) and the QEMU
window. Keys come from the QEMU window (PS/2 keyboard) and from the serial
line (your terminal). `init` starts the shell (`/bin/sh`): pipelines,
redirection, `;`, `&&`, `||`, quotes and `$VARIABLES`; `cd`, `pwd`,
`export` and `exit` built in, and `ls`, `cat`, `echo`, `mkdir`, `rm`,
`ps`, `wc`, `head`, `nc`, `ping` and the rest in `/usr/bin` (`app/bin/`). When
the shell ends, `init` starts a new one. Variables that last go in
`/etc/environment` or `~/.profile`
([where a variable is put](architecture.md#where-a-variable-is-put)).
Quit QEMU by closing the window,
or with Ctrl+A X on the serial line.

### Installing MyOS onto a disk

`myos-install` puts MyOS onto a whole disk, so the machine starts
without the ISO
([architecture](architecture.md#the-iso-myos-is-installed-from-and-the-installed-disk)).
It is run from a release's ISO (`myos-<version>.iso`), or from
`os-install.iso`, which a build makes in the same form. Started from
either, MyOS runs from memory and says so before the first prompt:
nothing written is kept until it is installed.
Try it on an image file, never a disk of your own machine:

```bash
scripts/build.sh                      # makes os-install.iso
truncate -s 8G target.img             # 3.3 GiB at least, sparse
qemu-system-x86_64 -M q35 -m 1G -enable-kvm -cpu host -serial stdio \
  -cdrom os-install.iso -boot d \
  -drive file=target.img,if=none,id=t,format=raw -device nvme,serial=t1,drive=t \
  -netdev user,id=n -device virtio-net-pci,netdev=n
```

At the prompt, `myos-install` lists the disks (size and model). It asks
which one, shows what is on it, and installs only when its name is
typed again. `myos-install --list` lists them and stops.
`myos-install --disk nvme0n1 --yes-erase` asks nothing, which is for
tests. It refuses a disk that is read-only, too small, or in use by the
running system. Then restart without the ISO, under UEFI or with
`-bios` left out for SeaBIOS:

```bash
qemu-system-x86_64 -M q35 -m 1G -enable-kvm -cpu host -serial stdio \
  -drive file=target.img,if=none,id=t,format=raw -device nvme,serial=t1,drive=t,bootindex=1 \
  -netdev user,id=n -device virtio-net-pci,netdev=n
```

From that prompt Debian is brought in: `userland install debian`
fetches Debian's smallest tree (the packages of the list the image
carries, each checked against its SHA-256) from Debian's archive and
installs it with Debian's own `dpkg`, into a tree of its own on the
state volume; after `reboot` that tree is laid over the root and the
prompt is Debian's, where `apt install <package>` brings in the rest.
`userland remove debian` takes it away again. On the ISO itself the
command refuses: there is no state volume, and the tree would not be
kept. (The image `scripts/build.sh` makes has the tests' C library in
it, which a release's has not; Debian's own takes its place once the
tree is laid over.)

Only NVMe disks can be installed onto (HW-8 brings SATA and USB), and
only the first NVMe controller is used (HW-12).

## Measured against Linux

`tools/bench/run.sh` runs the same static program (`tools/bench/bench.zig`)
in a Linux guest (the host's kernel) and a MyOS guest (ReleaseSafe, every
protection on) under the same QEMU and KVM, and prints the medians side
by side; `--save` keeps a commit's results in `tools/bench/results/`, and
every run is compared with the newest kept for the same CPU count. Linux's
guest loads `cpuidle-haltpoll`, as MyOS polls before it halts, so wake-ups
are compared like for like.

Where things stood when each was last worked on (4 CPUs under KVM on an
AMD Zen 5 development machine unless the row says otherwise; times per
operation, or MyOS's time ÷ Linux's). A row is a measurement of its date,
not a promise about today: run the benchmark again before relying on one.

| Operation | MyOS | Linux | Measured |
| --- | --- | --- | --- |
| `clock_gettime` (through the vDSO) | 17 ns | 15 ns | 2026-11-28 |
| A signal to oneself and back (`signal_roundtrip`) | 508 ns | 489 ns | 2026-11-30 |
| Futex round trip, one CPU | 568 ns | 981 ns | 2026-11-28 |
| Pipe round trip between two processes, one CPU | 0.91 µs | 1.36 µs | 2026-11-28 |
| `mmap`, touch and `munmap` of a page | 0.9 µs | 1.2 µs | 2026-11-28 |
| `fork` and `wait4` | 17 µs | 14 µs | 2026-11-28 |
| A thread started and joined | 31 µs | 32 µs | 2026-11-28 |
| `mmap_churn`, 4 threads | 23 µs | 29 µs | 2026-11-28 |
| `madv_dontneed`, 1 / 2 / 4 threads | 0.90 / 0.90 / 1.00 × | | 2026-11-28 |
| 8 CPUs: `mmap_churn`, 8 threads | 0.45 – 0.47 × | | 2026-11-30 |
| 8 CPUs: `page_fault`, 8 threads | 0.47 – 0.49 × | | 2026-11-30 |
| 8 CPUs: `madv_dontneed`, 8 threads | 1.27 – 1.56 × | | 2026-11-30 |
| .NET: arithmetic, 1 to N threads | 1.0 × | | 2026-11-28 |
| .NET: allocation, 4 threads (`dotnet_alloc`) | 1.16 – 1.19 × | | 2026-11-28 |
| .NET: the thread pool, 4 threads | 0.91 – 0.95 × | | 2026-11-28 |
| .NET: a thread-pool work item | 68 ns | 65 ns | 2026-11-28 |
| HTTP, one keep-alive connection on loopback, Go `net/http` | 16.8 µs | 14.3 µs | 2026-11-29 |
| HTTP, the same, ASP.NET Core (Kestrel) | 12.1 µs | 12.0 µs | 2026-11-29 |
| HTTP, ASP.NET Core, after the wake-up fix of 2026-11-30 | 6.5 – 7.1 µs | | 2026-12-01 |

The result files: `baseline-96acc89.csv` (the first run: a system call
1.5 times Linux's, `clock_gettime` 3.5, a page fault 13, `mmap` and
`munmap` 22), `address-space-lock-*.csv`, `http-*.csv`, `net-after-*.csv`,
`wake-polling.csv`, `disk-io-*.csv`, `storage-*.csv`. How each number was
reached is in the commit that moved it.

## Storage against Linux

**Where it stands** (the newest full run: 2026-12-08, commit 4e3db0f,
`tools/bench/results/4e3db0f.csv`; MyOS's time ÷ Linux's with one copy
and with four; Linux 7.3.8). Made on an idle machine, six runs one after
another that day, between which Linux's own times moved by 1 to 3% (the
cached `lookup`s by up to 10%). `seq_write` alone is not to be compared
at this precision: one run of it on myfs gave 40 to 117 µs. The sections
after the tables are the history, oldest first within each part.

| Benchmark | myfs ÷ ext4, 1 copy | 4 copies | Task |
| --- | --- | --- | --- |
| `stat` | 2.6 | 3.0 | – (FS-55, 2026-12-09: within twice) |
| `lookup` in a directory of 10 000 | 2.9 | 2.8 | – (FS-103, 2026-12-10: 1.7 and 1.8) |
| `tree_walk` (`getdents64` and `stat`) | 6.2 | – | – (FS-58, FS-55, 2026-12-09: within twice) |
| `rand_read`, cached | 1.3 | 1.4 | IO-1 |
| `seq_read`, cached | 1.6 | 1.5 | IO-1 |
| `seq_read_cold` | 2.4 | 2.6 | IO-2 |
| `rand_read_cold` | 1.15 | 1.4 | IO-2 |
| `seq_write` | 5.2 | 4.3 | FS-1 |
| `rand_write` | 0.97 | 1.4 | – |
| `create` | 1.5 | 12.7 | FS-106 (FS-2, 2026-12-10: 1.20 and 5.70) |
| `unlink` | 1.05 | 4.0 | FS-106 (FS-2, 2026-12-10: 0.78 and 3.58) |
| `fsync_append` (2026-12-09, c2719cf and FS-7) | 1.05 | 0.59 | – |

EROFS on both: `erofs_lookup` 3.2 and 8.7 (FS-15), `erofs_seq_read_cold`
2.6 and 2.5 (FS-17, FS-39), `erofs_tree_walk` 7.5 (2.1 since FS-58 and FS-55, 2026-12-10). FAT32
on both, with four copies: `vfat_lookup` 11.8, `vfat_stat` 15.0,
`vfat_rand_read_cold` 4.8 (FS-26, FS-27); with one it is at or ahead of
Linux's but for `vfat_lookup` (2.6), `vfat_stat` (1.9) and `vfat_unlink`
(1.7).

**The state laid over `/`, and what came after it** (the same day's
runs; ns for one call, one copy; Linux's stayed at 205, 250 and 260).
The benchmarks work in volumes mounted at `/mnt`, so what they pay of
the overlay is the walk's steps through `/` to the mount: nothing that
is seen. What a name found *through* the overlay costs they do not say;
a large directory listed through it is FS-54.

| Commit | `native_stat` | `native_lookup` | `native_tree_walk` | `erofs_tree_walk` |
| --- | --- | --- | --- | --- |
| b627468, before the overlay at `/` | 474 | 674 | 1329 | 1275 |
| cd14511, the overlay at `/` | 473 | 661 | 1366 | 1280 |
| 790d7d9 | 475 | 657 | 1354 | 1315 |
| 902cd32, a change acts on the walk's answer (FS-52's first step) | 504 | 733 | 1363 | 1321 |
| 19ff9e6, the frames above a walk made small | 523 | 776 | 1549 | 1508 |
| 4e3db0f | 535 | 707 | 1598 | 1504 |
| 25747cd, again (FS-59's runs, two) | 530 – 532 | 698 – 716 | 1552 – 1566 | 1501 – 1504 |
| FS-59, the walk's steps inlined again in a release build | 483 – 486 | 656 – 668 | 1362 – 1364 | 1309 – 1323 |

The walk's answer by the directory is about 6% of a `stat` and up to a
tenth of a `lookup`; the walk split into functions that are not inlined,
for the kernel stack's depth, is 14% of a tree walk on each of the three
filesystems. `create`, `unlink`, `fork_wait`, `pipe_pingpong` and
`futex_pingpong` did not move.

**The mounts of 2026-12-08, and the mount point found without a scan**
(runs of 2026-12-09 on an idle machine, one after another; ns for one
call, one copy; Linux's 205, 245 and 258). Every name of a walk asked
every slot of the mount table whether it is a mount point, a cache line
for each, so each filesystem the kernel mounts for itself made every
walk slower: `/dev` and `/dev/pts` (FS-53, with the table's slots from 8
to 12), then `/proc`, `/sys` and `/sys/fs/cgroup` (FS-60). FS-82 asks
one line that mount and unmount keep (`mountpoints.zig`), and the table
holds 24.

| Commit | `native_stat` | `native_lookup` | `native_tree_walk` | `erofs_tree_walk` |
| --- | --- | --- | --- | --- |
| 3768f20, FS-59 (as above, run again) | 463 | 675 | 1358 | 1303 |
| 53b2cdd: the seed's tree, a filesystem given the directory (FS-52), `/dev` a filesystem (FS-53) | 557 | 774 | 1538 | 1486 |
| `/proc` and `/sys` filesystems (FS-60) | 646 | 881 | 1077 | 1036 |
| the mount point found without a scan (FS-82) | 400 | 583 | 730 | 681 |

With four copies `stat` is 687, 636, 709 and 474, `lookup` 545, 615, 695
and 458. The tree walks fell with FS-60 because a listing and a `stat`
no longer compare the path's text for `/proc` and `/sys`. Compared to
Linux `stat` is now 2.0 times, `lookup` 2.4 and the tree walk 2.8 (2.3,
2.7 and 5.3 at 3768f20). `create`, `unlink`, `fork_wait` and the pipe
and futex pairs did not move; the cold EROFS reads came out 10% to 30%
slower in two of the five runs and as before in the three others, the
run with FS-82 among them, which holds the commit of one of the slow
runs: the disk's, not the code's.

FS-59 took the split back in the release build (`--myos-only` runs, two
each, on an idle machine; `vfat_tree_walk` 1703 – 1718 before, 1512 –
1513 after, 1491 at 790d7d9). Three things, measured one at a time
(tree walks on myfs, FAT32 and EROFS: 790d7d9 1339, 1463, 1308; the
split 1435, 1567, 1397 with only `noinline` taken away):

- The walk's steps are no longer `noinline`: a Debug build inlines
  nothing, so they are functions of their own there and the frames are
  as small as before (the cold case's peak 10720 bytes in Debug, 4712
  in ReleaseSafe, both as before); a release build inlines them. That
  alone gave `stat` 501 – 506 and the tree walk 1428 – 1444.
- `Walker` held the walk's `Walk` and `Moved`, whose addresses go to
  calls: the compiler kept the whole walker in memory, every field
  loaded and stored around each name. They are `walk`'s own locals now,
  the walker points to them, and the rest of it is in registers (the old
  loop in place of the walker: 30 ns less a tree walk).
- `Walk.beforeAsking` returned the cache's answer as a `?usize` in a
  union, and `stepIn` copied its padding on with two four-byte stores
  that overlap: a store the load after it cannot take its value from,
  for each name. It returns a plain `enum` now (the old `stepIn` in
  place of the split one: 55 ns less a tree walk).

`@call(.never_inline, ...)` in Debug was tried for the first and
dropped: a Debug build keeps the arguments' tuple as one more copy in
the caller's frame (336 bytes more on the cold case's path). What is
left of `stat` against 790d7d9, 2%, is the walk's answer by the
directory (902cd32: the count of directories' entries dropped read
through `names_core.Interface` at each pass, `Walked` 16 bytes larger).
The profile (`--only`) was no help here: a timer tick at 100 Hz gives
about a dozen samples in a benchmark this short.

An open directory and a working directory are objects (FS-52,
2026-12-09: a relative walk reads the object's present path, an
absolute one nothing new by the code). Measured, 81e86d1 against main
at 0cbf591, two runs of each in turn on an idle machine, one copy, ns
(`0cbf591.csv` and `81e86d1.csv` hold the second), main → the change:
`native_stat` 408, 406 → 415, 420; `native_lookup` 584, 588 → 592,
597; `native_tree_walk` 727, 726 → 743, 743; `erofs_lookup` 1024, 1027
→ 1035, 1042; `erofs_tree_walk` 693, 700 → 701, 710; `native_create`
3952, 4002 → 3891, 3996; `native_unlink` 2327, 2396 → 2384, 2415;
`fork_wait` 9400, 9359 → 9579, 9676. The names are 1% to 3% slower in
both runs (some 10 ns a call), which is more than two runs of one build
differ by: FS-52's walk from the object's handle is where that is to be
won back, and its done-when holds these numbers.

A walk from a held directory starts at the object (FS-52, 2026-12-09).
Where the 10 ns of an absolute path had gone, found by the sizes of
the functions in the benchmark's kernel against main's (`nm -S`) and
by one change at a time measured against main built beside it, not by
the profile:

- The steps of a path's walk (`Path.Walking.prepare`, `walk`,
  `finish`) and `statPath` had been one function with their caller,
  and were functions of their own once the walk made again called them
  from a second place (three calls more, the walk's state through
  memory, a `Plain` union copied out of `plainFromUser`). Now the path
  made again is a function of its own, never inlined (`Path.again`,
  `statPathAgain`, `openAtAgain`), the first try makes the steps part
  of its caller in a release build (`syscall.hot_call`), and
  `plainFromUser` writes into the walk's state.
- No pointer to `vfs.Walker` is handed out: one given to the helper
  that starts a walk at a held directory kept the whole walker in
  memory (`vfs.walk` 600 bytes larger).
- The count of held directories of a mount is not a field of the
  mount's slot. The compiler lays a struct's fields out by their
  alignment, so a field given a cache line of its own (to keep the
  stores of `open` and `close` of a directory off the line every walk
  reads) was put right after `gen`, and what had followed `gen` on its
  line (the mount's id, the start of its filesystem's calls) moved a
  line on: 12 ns a `stat` (415.5, 425.1 with it; 410.0, 407.6 without).
  The counts are an array beside the slots (`vfs.held_dirs`), a line
  each.
- `stat` and `open` take their path as a `Path.Result` in a release
  build and through a pointer in a Debug build (`syscall.small_frames`).
  Through a pointer in both, a `stat` was 12 ns slower (419.0, 423.2,
  416.0 against main's 406.0, 408.2, 407.4 in turn); as a result in
  both, the Debug frame of `openat` held the path twice, and the
  suite's deepest stack was 176 bytes more (10520, an `openat` that
  makes a file in place of the lookup in EROFS; 10344 again now).

An absolute path reads no word more than on main: no lock, no
allocation, no count; a relative one reads the count of moves twice
and the flag of a move in progress twice, writes nothing, and starts
at the directory. Measured against main at 45106d5 built beside it,
one benchmark at a time in turn on an idle machine, one copy, ns, main
→ the change: `native_stat` 412.5 (406.0 to 408.2 a few minutes
before) → 406.6, 407.1, 412.6; `native_lookup` 567.9, 612.7 → 590.5,
591.9; `native_tree_walk` (relative paths from open directories) 757.0
→ 613.2. The same build differs by some 10 ns from one run to another
on this machine as it warms, which is why each number has its
neighbour: an earlier reading of `native_lookup` as 3% slower did not
repeat.

The whole set once more after the rebase, main at 3cc76d3 against the
change (`tools/bench/results/3cc76d3.csv`, `0af4941.csv`), two rounds
each in turn on an idle machine, one copy, ns, main → the change:
`native_tree_walk` 735, 727 → 621, 622 (−15%); `erofs_tree_walk` 698,
692 → 592, 591 (−15%); `erofs_tree_walk_cold` 1865, 1812 → 1716, 1781;
`native_stat` 423, 397 → 424, 422; `native_lookup` 585, 622 → 597,
614; `vfat_tree_walk` 881, 867 → 877, 886 (FAT32 still walks by
path). Nothing else moved by more than it moves between two rounds of
one build.

A walk from a held directory of the overlay starts at the object too
(FS-52, 2026-12-09): the system's root is an overlay, so this is where
every relative path of an installed system goes. Nothing of the walk
changed; the overlay gives a directory one handle for as long as it is
there (the topmost read-only layer's of it, copied up or not, else the
top's own: [decisions](decisions.md)), which is all the walk from the
object needed (over a layer with no such handles, the archive in
memory, the overlay is as it was). An absolute path runs the code it
ran. What it costs is
in the overlay, where the cache of names has no answer: a directory of
the top looked up, or changed in, has the layers below asked by its
path (one look that ends at the first name they have not, for a
directory the top alone has; a change in one known by the top's own
handle asks nothing more than before).

There was no benchmark through an overlay, so `tools/bench` has
`overlay_create`, `overlay_stat`, `overlay_unlink`, `overlay_lookup`
and `overlay_tree_walk` now ([below](#storage-against-linux)). For
guidance only, on a machine with other work on it, one boot each
(`run.sh --only overlay --myos-only`), one copy, ns, the same build
with the overlay's handles said not to last → the change:
`overlay_tree_walk` (the image's tree, three directories below the
mount, each name looked at from its directory's descriptor) 1806 →
1690 and 1690 again, and run alone (`--only overlay_tree_walk`) 1595
→ 1492 (−6% both ways: the 100 to 116 ns an entry are what
`native_tree_walk` and `erofs_tree_walk` gained, of a larger whole,
most of it the listing: FS-54); `overlay_stat` (absolute paths) 438 →
443, 441, 443; `overlay_lookup` 1454 → 1470, 1441, 1492 (its runs are
1140 to 2180 apart in one boot); `overlay_create` 5984 → 6097 with the
layers asked on every change, 6033 and 5974 once a change in a
directory of the top alone asks nothing more; `overlay_unlink` 3644 →
3683, 3666, 3643. Against Linux's overlayfs (ext4 over EROFS) in that run:
`overlay_stat` 1.6 times, `overlay_lookup` 2.3, `overlay_create` 1.2
(3.1 and 6.4 with 2 and 4 copies, as `native_create`), `overlay_unlink`
1.2, `overlay_tree_walk` 6.1. The suite's deepest stack in a Debug
build is what it is on main at 610b6f2, 10360 bytes (the lookup in
EROFS read cold on the test's own thread; 16 more than the 10344
written above, on main already).

The whole set against main at 9573a26 (`tools/bench/results/9573a26.csv`,
`5b65080.csv`), two rounds each in turn, the benchmark on eight cores
of its own, one copy, ns, main → the change: `native_stat` 452, 437 →
413, 416; `native_lookup` 604, 621 → 613, 621; `native_tree_walk` 628,
656 → 638, 646; `erofs_lookup` 1052, 1062 → 1061, 1065;
`erofs_tree_walk` 590, 606 → 669, 605: paths that do not go through
the overlay are where they were. The overlay's own in that run:
`overlay_stat` 439, 428; `overlay_lookup` 1556, 1573;
`overlay_tree_walk` 1746, 1772; `overlay_create` 6692, 6436;
`overlay_unlink` 4499, 4201.

A walk from a held directory starts at it only if no directory was
renamed or removed since its path was read (2026-12-09; the case "held
directories" that once counted a missing file on four CPUs in CI). What
it adds to a relative path: one load of the count of moves in
`Walk.beginFrom`, after the mount's change count, and a compare (the
count is on a line every relative path reads already), and 8 bytes in
`vfs.From`; an absolute path runs the code it ran. Main at 2bfdacd
against the change, three rounds in turn, the benchmark on eight cores
of its own (`run.sh --only <name> --myos-only`), one copy, median ns,
main → the change: `native_tree_walk` (relative paths from open
directories) 606, 612, 611 → 618, 603, 615; `native_lookup` (absolute)
605, 617, 608 → 618, 620, 647 (min 524, 533, 525 → 538, 520, 545);
`overlay_lookup` 1002, 1005, 1006 → 1007, 1013, 1018; `native_stat`
410, 432, 420 → 417, 426, 427.

A listing through the overlay (FS-54, 2026-12-09). The profile of
`overlay_tree_walk` run alone has a dozen samples (a walk is some 7 ms,
the tick 100 Hz), so for the profile only the walk was made 250 times
a run in a local build of `bench.zig` (993 samples). It said a third
of the time was the heap: the overlay's `next` took a buffer of
`PATH_MAX` (above the heap's small blocks: the locked path) for each
entry, and the userland's tree (`subtree.zig`) joins a path in a block
of the heap for each call; and each entry found the directory over the
layers again (`vfs.resolve`, the overlay's `find`: three questions of
the state's tree and one of the image's). One change at a time, each
measured in the same looped build, one copy, ns an entry: 1494 at
first; the buffer only where a directory is merged over layers, 1328;
a listing in batches (`Fs.list`: `getdents64` resolves once a batch,
the overlay finds the directory once, the tree joins once), 995;
EROFS's `file_meta` (a `stat` of a file of the image through the
overlay made a node and the overlay's record of an open file, both
from the heap, and gave them back), 687; a directory's `meta_of` asks
the layers once where its topmost is the lowest, 659; which layers
apply under a directory kept (`Reached`), and the state not asked
where it does not apply, 580. What a directory found again on the
call that ends a listing costs was tried and is too little to see
(692, 687). The list of functions in `Fs` gives `list` the last place:
put after `next` it moved `what`, `node_of` and `file_meta` by 8 bytes
and `overlay_stat` was 463 against 446.

Then the benchmark as it is, main at 1f4b5cc against the change, one
after the other on an idle machine, the benchmark on eight cores of its
own (`taskset`), one copy unless said, ns, main → the change:
`overlay_tree_walk` 1743 → 588 (Linux's 291 in the run of 9573a26:
2.0 times; `erofs_tree_walk` was 590); `overlay_lookup` 1555 → 1056,
with 2 copies 1083 → 735, with 4 2123 → 2178; `overlay_stat` 436 →
446; `overlay_create` 6478 → 6553; `overlay_unlink` 4141 → 4205; paths
that do not go through the overlay: `native_stat` 424 → 429;
`native_lookup` 667 → 652; `native_tree_walk` 640 → 599 (a batch is
one `resolve`); `erofs_lookup` 1034 → 975; `erofs_tree_walk` 594 → 511
(and its `file_meta`). The Debug suite's deepest stack is what it was,
10360 bytes; what the overlay keeps costs 4.75 KiB in it, for as long
as it is mounted, and a `getdents64` call 2 KiB from the heap (it took
768 bytes, and the overlay 4 KiB an entry).

A listing from the filesystem down (FS-58, 2026-12-09). The walk made
200 times a run in a local build of `bench.zig` for the profile (650
samples of `native_tree_walk`): of the listing's part, myfs's `next`
found the directory by its path, took `tree` shared and walked the
tree from its root down for each entry (`findGE`: `itemIndex`,
`childIndex`, `leafFor` some 12% together), and a call took two blocks
of the heap. One change at a time, in that looped build, one copy, ns
an entry, `native`, `erofs`, `overlay`, `vfat` (`_tree_walk`): at
first 602, 514, 585, 838 (the stock benchmark: 604, 515, 585, 839);
`getdents64` cutting its room out of the buffer the CPU keeps for a
path instead of the heap, 584, 494, 563, 821; myfs's and EROFS's own
`list` (a stage of entries read under the volume's lock, myfs's in one
pass over its leaves), 465, 477, 538, 822 (FAT32 has no `list`).

A `stat` and a lookup (FS-55, 2026-12-09). Profiled from the stock
benchmark and from local builds that loop the walk and the lookup (the
profile with each sample's two callers): of a `stat` of a file, the
table of mounts read for whether one lay below it (`mountBelow`,
`sees`), the path copied from the program a page at a time (up to 4 KiB
for a path of 30 bytes), the descriptor's table locked twice for a path
relative to it (`getFile`, then `lacks`); of a lookup that the cache of
names did not have, the directory walked to from the volume's root by
its path for each name. One change at a time, the stock benchmark
(`native_tree_walk` from the looped build), ns, `native_stat` with 1, 2
and 4 copies, `native_lookup` with 1, 2 and 4, `native_tree_walk`: at
first (aa82169) 415, 426, 472; 657, 479, 486; 465. The table of mounts
read only for what the filesystem has nothing at (`vfs.mountsCount`):
364, 371, 418; 613, 421, 433; 430. The path copied in pieces of 128
bytes, then twice the last: 368, 381, 426; 570, 425, 436; 419. The
descriptor and its rights taken under one lock: 359, 375, 425; 580,
437, 432; 410. The end of a read of the cache of names a plain store,
not a locked add (only its CPU writes its count, with interrupts off):
356, 372, 420; 558, 411, 428; 418. A name asked of its directory by the
directory's handle (`Fs.what_in`, myfs and EROFS): 368, 364, 418; 515,
422, 436; 418 (`native_lookup` with 1 copy 472–705 among a run's
rounds before, 449–580 after). Tried and left out: myfs's cache of
inodes with two slots for each hash (a quarter of 10 000 inodes pushed
out of a slot of one): 360, 383, 432; 595, 470, 641; 443, and again
346, 375, 453; 583, 450, 514; 426. Linux in the run of 6be6e89: 205,
210, 235; 240, 209, 207; 260. `native_stat` and `native_tree_walk` are
within twice Linux's; `native_lookup` is not (FS-103).

FS-58 and FS-55 together against main (2bfdacd), three runs of each in
turn on an idle machine, every `native_`, `erofs_`, `overlay_` and
`vfat_` benchmark, the median of three, ns, main → the change, with 1,
2 and 4 copies where measured: `native_stat` 419, 440, 505 → 370, 383,
459; `native_lookup` 609, 477, 496 → 491, 423, 435; `native_tree_walk`
615 → 410 (cold 8138 → 7577); `native_unlink` 2399 → 2077;
`native_create` 3899 → 3657; `erofs_tree_walk` 522 → 427 (cold 1658 →
1065); `overlay_tree_walk` 605 → 485; `overlay_stat` 451, 464, 531 →
383, 403, 465; `overlay_lookup` 1052, 773 → 985, 678; `vfat_stat` 549
→ 492; `vfat_lookup` 927 → 860; `vfat_tree_walk` 873 → 799. The rest
within the runs' spread but for these, slower: `erofs_lookup` and
`overlay_lookup` with 4 copies, measured again on their own after
EROFS kept the directory a name was last asked of (three runs each,
main → the change): `erofs_lookup` 963–971, 711–743, 2104–2169 →
818–832, 654–705, 2214–2277; `overlay_lookup` 1011–1017, 721–823,
2124–2164 → 946–953, 654–659, 2164–2187 (one copy faster, four take
turns at EROFS's mutex more often: FS-15); and `vfat_stat` with 4
copies (6658 → 6745, 1.3%) and `native_rand_write_cold` (21059 →
21836, 3.7%), which take no path that changed.

A lookup in a large directory (FS-103, 2026-12-10). Profiled as FS-55
was, from a local build that loops the lookup (`LOOKUP_OPS` 2^24, some
8400 samples a run). Where the time went at first, of `native_lookup`:
the cache of names' look (`findOpaque` 14%, most of it its read section
with interrupts off, and its hash, FNV-1a a byte at a time: 16 multiplies
one after another for a name of eight bytes and its parent); myfs's
`file_meta` with what it calls (17%: the chain of a file's objects under
a spin lock; the inode cache missed for some of the names and the
tree walked for it; the inode copied out and decoded); taking and giving
back the CPU's path buffer (7%: the slots of eight CPUs on one cache
line, written twice a call by each); the path's copy and `normalize`
(FS-56, some 8%). With one copy the names the benchmark had made just
before were not in the cache of names: the median round asked myfs for about
three names in ten. One change at a time, the stock benchmark, ns,
`native_lookup` with 1, 2 and 4 copies (`--myos-only`, two or three
runs); main (e74514e): 490, 422, 435 and 490, 426, 457. A file made is
kept in the cache of names at once (as Linux's `d_instantiate`), myfs's
`pendingOf` reads a chain with no object without its lock, and each
CPU's path buffer slot is on a line of its own: 402, 417, 410; 404,
420, 409; 429, 393, 406 (the profile's path buffer from 7% to 2.7%,
`fileMeta` from 6.4% to 2.1%). The name hashed eight bytes at a time:
398, 395, 404; 402, 392, –. myfs's cache of inodes by an inode's number
modulo its slots, not a multiplicative hash: 390, 385, 396; 389, 384,
396; its slots' count rounded up to a power of two, not down (1 GiB had
8192 slots, fewer than the 10 000 files, and the tree was still 6% of
the profile): 365, 360, –; 376, 380, 382. The hash keyed with a secret
of the boot then cost nothing that shows.

The whole against main, three runs of each in turn with Linux, ns, 1,
2 and 4 copies, main → the change: 485, 487, 478; 422, 434, 415; 433,
449, 435 → 377, 384, 379; 368, 371, 367; 378, 451, 380. Linux (its
default mitigations) in the same runs: 225–227, 211–219, 212–216 (one
283 with four copies on a busy host). The medians, 379, 368 and 380,
are 1.68, 1.73 and 1.77 times Linux's: within twice (FS-103's *Done
when*). The one round of 451 with four copies: each copy's own time
printed (a local build) shows two copies at 1.43 times the other two's
in such a run (375, 385, 541, 550), on and off from run to run; with
the whole run held to four cores of the host that do not share one
(`taskset -c 0-3`) four runs in four had no such pair (all of them 374
to 377). Two virtual CPUs on the two threads of one core of the host,
then; Linux's copies, printed alike, were even in every run. A
benchmark of four copies is to be read with that in mind (TEST-16:
cores of their own).

Each virtual CPU on a core of its own (TEST-16, 2026-12-11). `run.sh`
pins QEMU's vCPU threads to distinct physical cores of the host -- the
first logical CPU of each, by its `thread_siblings_list`, so the cores'
sibling threads are left idle, nothing run there -- and QEMU's other
threads (its main one, `call_rcu`, `worker`, `kvm-nx-lpage-re`) to the
core after the last vCPU's; the Linux guest is pinned alike, both
starting through the same call. It is left out, saying so, without
`taskset` or with fewer physical cores than CPUs plus one. Checked by
the affinity of QEMU's threads while a guest ran, and by ten runs of
`--only native_lookup --myos-only` (sixteen cores, four of them used):
the medians of the ten runs, 1, 2 and 4 copies, ns: 370.9, 373.6,
381.9; 373.7, 366.5, 374.8; 370.9, 364.7, 373.2; 373.0, 370.3, 377.4;
370.3, 367.7, 374.0; 373.1, 369.1, 376.6; 370.3, 366.4, 374.7; 365.7,
365.5, 373.9; 374.7, 367.6, 376.6; 373.6, 367.5, 375.4. Within a run
the three copies' medians are within 3% of one another at the most, and
each level within 2.5% of the others across the runs: the 451 round and
the 541/550 pair above are gone.

What else moved, two runs of each in turn (`--only native`, `erofs`,
`overlay`, `--myos-only`; three of `--only lookup` for the lookups),
main → the change: `native_stat` with 4 copies 456, 482 → 395, 401
(with 1 and 2 the same); `native_tree_walk` 418, 417 → 400, 404;
`native_unlink` with 1 copy 2118, 2211 → 1846, 1896; `overlay_stat`
with 4 copies 455, 456 → 401, 405. Within the runs' spread: `native_create`
(3681, 3654 → 3662, 3702 with one copy: keeping the name made costs
nothing that shows), `erofs_lookup` (660, 662, 673 → 670, 687, 664 with
2 copies; 2177, 2190, 2193 → 2166, 2176, 2158 with 4: not worse),
`overlay_lookup`, `vfat_lookup`, the tree walks of EROFS and the
overlay, and every read and write.

A name looked up by the directory's handle and the name (FS-107,
2026-12-12: the filesystem in memory answers a name by the directory's
handle, as myfs and EROFS have since #129). The names' benchmarks, as
TEST-16 made them (each vCPU on a core of its own), `--myos-only`, main
at e338972 against the change, runs in turn on an idle machine, nothing
else run while one ran, two of main and three of the change, ns:
`native_lookup` with 1 copy 357.5, 360.8 → 371.1, 370.6, 369.8; with 2
355.3, 355.8 → 364.5, 364.7, 364.1; with 4 364.4, 363.5 → 374.8, 372.6,
374.0; `native_tree_walk` 381.9 → 397.6, 400.8: 2.5 to 4.5% the change,
the same in every run, and more than two runs of one build differ by.
The code of the paths did not change: the walk, the syscall's stat and
myfs's `what` and `file_meta` are at the same addresses in the two
builds, every function the paths go through is the same size, and the
bytes of the cache's look (`findOpaque`, `insertOpaque`) and of the
walk (`vfs.Walk.kept`) are the same. What the change adds is one
function, `tmpfs`'s `whatIn`, 980 bytes, which none of the benchmarks'
operations calls (their volumes are myfs, EROFS, FAT32 and the overlay).
The compiler placed it before the names_core's functions in `.text`,
and moved the cache of names' look and its hash 992 bytes further out.
The look is 14% of `native_lookup` as profiled at FS-103; the few ns
the warm lookups lost are what moving it costs, and the stillness of
the rest agrees: the cold paths did not move (`native_lookup_cold`
62130, 62056 → 62271, 63680, 62767; `native_tree_walk_cold` 1421 →
1428, 1432), where each operation is tens of µs of the filesystem's own
work, nor FAT32's nor the overlay's warm lookups (`vfat_lookup` 771.6,
775.7 → 774.4, 779.0; `overlay_lookup` 943.0, 943.9 → 949.7, 936.6),
within their runs' spread; EROFS's warm lookups moved with native's
(`erofs_lookup` with 1 copy 805.2, 819.2 → 828.3, 826.9;
`erofs_tree_walk` 419.6 → 431.0, 433.5). It is the effect of the new
function's address, not of its code -- the same bytes at new addresses
-- and it comes with adding any function to the kernel's text.

The inode cache one for all volumes (2026-12-13,
[decisions](decisions.md#storage): myfs's cache of inodes shared by
every mounted volume, a slot of 120 bytes for every 16 pages of memory,
from 1024 to 65536, for the whole machine). Its size: 4096 slots
(480 KiB) with 256 MiB, 16384 (1.875 MiB) with 1 GiB, 65536 (7.5 MiB,
the most) with 4 GiB and 16 GiB; before, as much for each volume
mounted. `run.sh --only native --myos-only`, 1 GiB, each vCPU on a
core of its own, on an idle machine, main at 720084d (two runs) → the
change (one run), median ns, 1, 2 and 4 copies: `native_lookup` 376.3,
372.4; 367.6, 365.9; 378.2, 380.1 → 382.6, 377.8, 388.0; `native_stat`
359.9, 342.1; 364.6, 361.5; 390.9, 443.4 → 356.2, 371.6, 400.8;
`native_create` 3977, 3917; 10716, 10393; 21018, 20803 → 4011, 10027,
20639; `native_unlink` 2043, 1959; 4680, 4715; 11744, 11776 → 2048,
4647, 11719; `native_tree_walk` 385.6, 384.9 → 390.2;
`native_lookup_cold` 79506, 79811 → 80782; `native_tree_walk_cold`
7264, 7062 → 7407. `--only native_lookup`, main and the change in turn:
370.5, 364.8, 374.4 → 376.8, 370.4, 382.9. The lookups are some 2%
slower (6 to 10 ns), the rest within the runs' spread: a lookup's
`stat` looks at the volume's number in the slot beside the inode's.
With each volume's start in the slots worked out at every look (a
multiply and a shift) it was 4% (392, 385, 397 against 372, 366,
380); worked out once at the mount, it is the 2%. Held to Linux's bare
inode hash table instead (4369 slots with 1 GiB, one run of each, main
→ that size): `native_lookup` 376.3, 367.6, 378.2 → 464.8, 463.5,
487.4 (24 to 29% slower: the directory of 10 000 files no longer fits)
and `native_stat` with 4 copies 390.9 → 525.3 (8000 files); the size
was chosen over that. There are no install-like benchmarks in
`tools/bench` that run without Debian.

The heap is kept ahead of need (FS-91, 2026-12-09: a look at one flag
on the way back to user mode and after an interrupt's handler; an
allocation that finds its magazine with a block does nothing new).
Measured as neither faster nor slower, 89573fa against main at
eafe3fa, two runs of each in turn on an idle machine, one copy, ns
(`89573fa.csv` holds the second), main → the change: `getppid` 31, 31
→ 32, 32; `clock_gettime_syscall` 45 → 45; `pipe_pingpong` 432 → 429;
`native_stat` 415, 419 → 417, 407; `native_create` 3910, 4003 → 3979,
3969; `native_unlink` 2376, 2574 → 2405, 2393; `fork_wait` 9288, 9301
→ 9496, 9492; `erofs_lookup` 1091, 1043 → 1279, 1051.

The last close of a removed file frees it itself (FS-97, 2026-12-09:
the hand-over of a page object's last hold marked in the count's own
word). Measured as neither faster nor slower, 101ba31 against main at
eafe3fa, two runs of each in turn on an idle machine, one copy, ns
(`eafe3fa.csv` and `101ba31.csv` hold the second), main → the change:
`native_unlink` 2376, 2574 → 2602, 2414; `native_create` 3910, 4003 →
3866, 4007; `native_stat` 415, 419 → 405, 409; `native_lookup` 592,
632 → 589, 586; `native_rand_write` 5218, 5281 → 5154, 5490;
`fork_wait` 9288, 9301 → 9695, 9394.

FS-31 (2026-12-09) made the deepest paths of the kernel stack shallower
in Debug ([testing](testing.md#stack-frame-check)) and changed the shape
of functions on the hot paths; no function was taken out of line
(`noinline`) for it. Measured as neither faster nor slower (6be6e89
against its base 53b2cdd, one copy, on an idle machine, ns, before →
after; `tools/bench/results/53b2cdd.csv` and `6be6e89.csv`):
`native_stat` 557 → 560, `native_lookup` 774 → 732, `native_tree_walk`
1538 → 1542, `native_create` 4064 → 4148, `native_unlink` 2615 → 2534,
`erofs_lookup` 1176 → 1170, `erofs_tree_walk` 1486 → 1470,
`native_rand_read` 270 → 289, `native_seq_read` 2350 → 2301. The cold
reads of EROFS were 10% to 30% slower in two of five runs of that
night, this change's among them and one of its base's code: the disk,
not the code. The rename and the unlink of a file whose blocks are
freed changed after that (below): the whole, 1160aae against main at
d885d72, two runs of each in turn (`d885d72.csv` and `1160aae.csv`
hold the second), main → the change: `native_stat` 400, 414 → 406,
404; `native_lookup` 590, 581 → 584, 585; `native_tree_walk` 733, 725
→ 730, 724; `native_create` 3950, 4021 → 4253, 4012; `native_unlink`
2305, 2324 → 2371, 2330; `native_rand_write` 5508, 5228 → 5361, 5360.
One run's creates differ by 8% and the next by none: two runs of one
build are that far apart. What a release
build does per call, as read from the code:

- The page cache: `getPage` returns the entry alone (whether it was made
  by this call is its state, read under the lock where it was returned
  beside it: less). `readPlain` is the same loop with the page found
  (`pinCached`), the page missing (`pinMissing`) and the copy
  (`copyOut`) as functions a release build inlines: the same. `read` is
  `ahead` and `readPlain`, as before in one body. `allocEntry` calls the
  heap directly, not through `std.mem.Allocator`'s table: one indirect
  call less on a miss.
- `blockfs.Cached.devRead` computes the offset once and calls the cache
  in one place; `block.Device.read` is inlined into it: the same or one
  call less.
- myfs's tree: `load` takes its upper bound and the child's key by
  pointer, `walkDirty` and `findInto` the key by pointer, `findEntryInto`
  and `Volume.lookup` their result in place: fewer copies of 24-byte
  keys and of entries. `decodeLeaf` reserves the items once and copies
  each value with one allocation, as `dupe` did: the same. `put` and
  `delete` keep the path of steps in a block the tree owns (one
  allocation more per tree opened, none per call: the same).
- `Volume.create` builds the new inode in place and passes it by
  pointer: two copies of an inode less.
- `execve` of a script: the first block is parsed by `parseScript` into
  a struct, the interpreter opened by `scriptProgram`: the same work.
  `lookupFollowing` keeps its three path buffers and its state in one
  heap block, where it had the buffers in one: the same allocation.
- `vfs.lookupFile` asks the filesystem by the path in one place, with
  what the walk's answer gives decided in `foundBy`: the same.
- EROFS: an lcluster's index, the extent's head and the extent go
  through out-pointers (`fullIndex`, `compactIndex`, `lcluster`,
  `zHead`, `mapAt`): copies of 56- and 72-byte structs less per
  extent mapped. `read` of a file that is not compressed is
  `readStored`, inlined back.
- The heap: `alloc`'s own path is untouched. The test's hook
  (`grow_next`) is read in `takeChunk` only, which runs when the
  magazine and the slab's list had nothing.
- myfs's `rename` over a file and `unlink`: `dropLink` says whether the
  file is to be removed and its caller does it (`removeReplaced` reads
  the replaced file's inode once more, in memory by then: one lookup in
  the tree more for a rename that removes a file, nothing for the
  others); `renamePlan`, `cutExtent`, `mergeWhich` and `mergeTwo` are
  the bodies of `renameFlags`, `dropBlocksFrom` and `mergeUp` as they
  were, inlined back: the same. `renameTry` gets its two paths through
  `pathInto`: the same.
- A myfs mount with files on the orphan list waits for one round of the
  committer in place of freeing them itself; a mount with none looks the
  list up once, as before.

Measured 2026-11-30 (commit 338eac8), and again 2026-12-01 (commit
ea27d6a) after the files' pages in the page cache, the caches of paths,
FAT32's runs and the read-ahead by file of that day; the table below has
both.

`tools/bench/run.sh` also measures storage (`bench.zig`, its storage
section): the same program in both guests, on the same virtual disk.

**How the two are made alike.** Each guest gets one NVMe disk, a raw file
on the host's filesystem (`zig-out/bench/disk.img`), copied afresh from a
template for every boot, so every run starts with fresh filesystems. The
template has four partitions: myfs (`tools/mkfs-myfs`), ext4 (the host's
`mkfs.ext4`, its tables written at once so that no lazy initialization
runs in the background), FAT32 (`tools/mkfat`) and EROFS (`tools/mkerofs`,
holding the files the read benchmarks read). The disk is
`cache=none,aio=native`: QEMU opens the file with `O_DIRECT`, so the host's
page cache is not a second cache under either guest and a cold read comes
from the host's disk; and the emulated disk reports a volatile write
cache, so a guest's Flush command becomes an `fdatasync` of the file on
the host. Both kernels send Flush for `fsync`, so `fsync` means "on the
host's disk" in both (`cache=writeback` would serve cold reads from the
host's memory, `cache=unsafe` would make Flush free, `writethrough` and
`directsync` would make every write synchronous). Both guests have 1 GiB
and 4 CPUs. Linux's NVMe driver, FAT and EROFS are modules of the host's
kernel (7.3), which `run.sh` puts into its initramfs; ext4 is built in.
MyOS measures myfs, FAT32 and EROFS, Linux ext4, FAT32 and EROFS; myfs
and ext4 are compared as `native_*`, a system's own filesystem. Last
comes an overlay as an installed system's root is one (`overlay_*`,
since 2026-12-09): a new, empty directory of the native volume laid
over the EROFS volume. Linux mounts overlayfs for it (a module too);
MyOS's `mount` makes no overlay, so the test kernel's "bench" scenario
lays it (`image_cases.benchOverlay`, the top a directory of the myfs
volume as a userland's tree is) and runs the program a second time for
those benchmarks alone: `create`, `stat` and `unlink` on the upper
layer through it, `lookup` and `tree_walk` in what the EROFS volume
holds, and `ls_bin` and `ls_lib` (since 2026-12-13): what `ls -l` asks
of the kernel (`getdents64` in a buffer of 32 KiB, `lstat` of each name,
`readlink` of each link; ns per entry, 40 listings a run) for two
directories of the upper layer merged with the EROFS volume's, the shape
of a Debian userland's `/usr/bin` (227 files, a second name, 20 links)
and `/usr/lib/x86_64-linux-gnu` (62 files, 38 links, 5 directories) over
the image's (9 and 8 names the image alone has, 20 and 10 both have),
as the seed has them. Their `_cold` runs list once after the overlay and
its volumes are unmounted and mounted again: Linux's by the program, and
MyOS's by the test kernel, which lays the overlay afresh and starts the
program again for each run (`overlay-cold`; it keeps its runs in
`/tmp`).

**The benchmarks**, each a fixed amount of work per run (a warm-up and five
runs, each after an untimed preparation; reads stop after 2 s of a run):
`seq_write` (a 64 MiB file written in 64 KiB calls, then `fsync`; ns per
call), `seq_read` (64 MiB read back in 64 KiB calls), `rand_read` (4 KiB
`pread`s at random in a 32 MiB file), `rand_write` (4096 4 KiB `pwrite`s
over a 32 MiB file, then `fsync`, per write), `fsync_append` (512 bytes
appended and `fsync`ed, 128 times: a database's log), `create`, `stat` and
`unlink` (2000 files of 1 KiB in one directory), `lookup` (`stat` of
random names in a directory of 10 000), `tree_walk` (`getdents64` and
`stat` of each of the 4368 entries of a tree three deep, per entry),
`stat_up` (`stat("../x")` from an open directory of that tree, 4096
times: a path that leaves the directory it is given from) and
`stat_cwd` (`stat("x")` of the names in the working directory, a
directory of that tree: a path walked from the working directory; with
2 and 4 copies the threads share that directory). The
`_cold` ones are measured after the volume was unmounted and mounted
again, which drops its cached pages on both kernels (MyOS has no
`drop_caches`); the others with the files cached. With 2 and 4 copies
each thread has its own files or directory (the large directory is
shared), and the time is per operation of one copy: flat is perfect
scaling.

**Where it is not fair.** ext4 is mounted with its defaults
(`data=ordered`, barriers, `relatime`): it journals metadata only, and an
`fsync` commits the journal; myfs copies data and metadata on write and
checksums every block, and its `fsync` is a commit of the whole volume
(`docs/filesystem.md`), so `fsync_append` and `rand_write` compare
different promises (myfs's is the stronger: data never overwritten in
place). MyOS's page cache holds at most a quarter of the memory (256 MiB
here), Linux's most of it; the files are sized so that what a cached
benchmark reads fits in both (64 MiB, or 4 × 32 MiB), but Linux reads
ahead and keeps more. The FAT32 and EROFS volumes are the very same bytes
on both. On 2026-11-30 MyOS's EROFS had no cache (it read the disk on
every call), so its cached and cold numbers were the same; since
2026-12-01 its files' pages are in the page cache as myfs's and FAT32's
are. The host is a development machine (idle for the runs of
2026-12-01): each set is two full runs (`tools/bench/results/
storage-338eac8-1.csv` and `-2.csv`, `storage-ea27d6a-1.csv` and
`-2.csv`), and each cell gives both; the profiles of the families run
alone are in `storage-338eac8-profile.txt` and
`storage-ea27d6a-profile.txt`.

**Results** (Linux with its default mitigations; one copy, and the ratio
with four; 2026-12-01, with MyOS's time and the ratios of 2026-11-30
beside them):

| Benchmark | Linux | MyOS | MyOS ÷ Linux | ÷ with 4 copies | MyOS 2026-11-30 | ÷ then | ÷ with 4 then |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `erofs_lookup` | 357 ns – 403 ns | 2.67 µs – 2.69 µs | 6.63 – 7.54 | 72.7 – 84.0 | 3175 µs – 3200 µs | 5468 – 8385 | 54377 – 55546 |
| `erofs_lookup_cold` | 13.3 µs – 13.5 µs | 17.0 µs – 18.1 µs | 1.26 – 1.36 | – | 3193 µs – 3199 µs | 222 – 224 | – |
| `erofs_rand_read` | 187 ns – 190 ns | 476 ns – 501 ns | 2.54 – 2.64 | 4.24 – 4.41 | 90.5 µs – 94.6 µs | 465 – 486 | 14705 – 14782 |
| `erofs_rand_read_cold` | 63.9 µs – 66.8 µs | 85.4 µs – 85.7 µs | 1.28 – 1.34 | 1.88 – 2.17 | 89.1 µs – 91.4 µs | 1.36 – 1.42 | 34.4 – 85.6 |
| `erofs_seq_read` | 1.43 µs | 6.73 µs – 6.74 µs | 4.70 – 4.72 | 3.96 – 4.72 | 1312 µs – 1314 µs | 902 – 925 | 27630 – 30618 |
| `erofs_seq_read_cold` | 15.0 µs – 15.2 µs | 63.0 µs – 63.9 µs | 4.14 – 4.26 | 3.12 – 4.56 | 1309 µs | 34.0 – 84.9 | 1200 – 2117 |
| `erofs_tree_walk` | 198 ns – 202 ns | 3.47 µs | 17.2 – 17.5 | – | 4905 µs – 4935 µs | 23479 – 23648 | – |
| `erofs_tree_walk_cold` | 1.25 µs – 1.32 µs | 3.58 µs – 3.65 µs | 2.76 – 2.86 | – | 4913 µs – 4928 µs | 3534 – 3732 | – |
| `native_create` | 2.96 µs – 3.19 µs | 10.2 µs – 10.7 µs | 3.21 – 3.63 | 12.0 – 16.9 | 95.8 µs – 96.8 µs | 29.0 – 32.4 | 80.0 – 99.3 |
| `native_fsync_append` | 849 µs – 869 µs | 1457 µs – 1487 µs | 1.68 – 1.75 | 1.53 – 1.54 | 1906 µs – 2007 µs | 2.04 – 2.23 | 2.42 – 2.75 |
| `native_lookup` | 245 ns – 258 ns | 2.44 µs – 2.53 µs | 9.79 – 9.94 | 126 – 128 | 18.5 µs – 18.7 µs | 68.7 – 72.3 | 346 – 406 |
| `native_lookup_cold` | 12.8 µs – 14.1 µs | 86.0 µs – 86.4 µs | 6.12 – 6.76 | – | 112 µs | 6.90 – 7.66 | – |
| `native_rand_read` | 210 ns – 216 ns | 479 ns – 496 ns | 2.22 – 2.36 | 6.05 – 7.43 | 6.73 µs – 7.01 µs | 27.1 – 27.9 | 256 – 366 |
| `native_rand_read_cold` | 66.8 µs – 66.9 µs | 80.9 µs – 81.5 µs | 1.21 – 1.22 | 4.10 – 5.22 | 84.7 µs – 86.4 µs | 1.26 – 1.29 | 5.08 – 6.57 |
| `native_rand_write` | 5.84 µs – 6.01 µs | 9.42 µs – 9.64 µs | 1.60 – 1.61 | 2.81 – 2.91 | 101 µs | 16.5 – 16.6 | 23.1 – 25.1 |
| `native_rand_write_cold` | 10.7 µs – 10.8 µs | 28.3 µs – 28.9 µs | 2.65 – 2.67 | – | 118 µs – 119 µs | 10.3 – 11.9 | – |
| `native_seq_read` | 1.38 µs – 1.58 µs | 6.69 µs – 6.70 µs | 4.23 – 4.87 | 4.68 – 4.88 | 106 µs – 108 µs | 62.3 – 73.1 | 145 – 180 |
| `native_seq_read_cold` | 35.3 µs – 35.7 µs | 46.9 µs – 48.0 µs | 1.33 – 1.34 | 1.70 – 2.71 | 1403 µs – 1407 µs | 39.1 – 39.6 | 83.3 – 90.1 |
| `native_seq_write` | 18.9 µs – 19.7 µs | 58.9 µs – 59.0 µs | 3.00 – 3.13 | 4.81 – 5.03 | 1442 µs – 1453 µs | 66.3 – 66.4 | 88.5 – 89.3 |
| `native_stat` | 199 ns – 202 ns | 2.20 µs – 2.21 µs | 10.9 – 11.1 | 109 – 140 | 4.08 µs – 4.14 µs | 14.1 – 19.0 | 142 – 148 |
| `native_tree_walk` | 260 ns – 266 ns | 4.56 µs – 4.60 µs | 17.3 – 17.6 | – | 14.1 µs – 14.2 µs | 52.1 – 52.7 | – |
| `native_tree_walk_cold` | 5.09 µs – 5.35 µs | 12.0 µs – 12.1 µs | 2.24 – 2.37 | – | 22.5 µs – 22.6 µs | 4.01 – 4.17 | – |
| `native_unlink` | 2.58 µs – 2.88 µs | 3.22 µs | 1.12 – 1.25 | 6.66 – 7.50 | 4.29 µs – 4.36 µs | 1.45 – 1.63 | 5.76 – 6.43 |
| `vfat_create` | 116 µs | 96.2 µs – 96.3 µs | 0.83 | 1.65 – 1.72 | 174 µs – 176 µs | 1.44 – 1.45 | 2.39 – 2.43 |
| `vfat_fsync_append` | 759 µs | 1328 µs – 1333 µs | 1.75 – 1.76 | 1.44 – 1.49 | 1395 µs – 1403 µs | 1.52 – 1.63 | 1.41 – 1.53 |
| `vfat_lookup` | 393 ns – 394 ns | 145 µs | 369 | 1275 – 1293 | 688 µs – 689 µs | 1557 – 1654 | 5558 – 5586 |
| `vfat_lookup_cold` | 428 µs – 429 µs | 154 µs | 0.36 | – | 701 µs – 716 µs | 1.57 – 1.61 | – |
| `vfat_rand_read` | 227 ns – 240 ns | 502 ns – 503 ns | 2.09 – 2.22 | 5.71 – 6.99 | 15.4 µs – 15.7 µs | 64.6 – 66.1 | 348 – 405 |
| `vfat_rand_read_cold` | 62.4 µs – 71.1 µs | 78.5 µs – 79.2 µs | 1.11 – 1.26 | 4.89 – 4.96 | 92.3 µs – 94.1 µs | 1.30 – 1.34 | 6.92 – 7.26 |
| `vfat_rand_write` | 6.65 µs – 6.72 µs | 11.9 µs – 12.2 µs | 1.77 – 1.84 | 2.03 – 2.47 | 79.5 µs – 80.0 µs | 11.0 – 11.2 | 15.7 – 16.2 |
| `vfat_rand_write_cold` | 12.7 µs – 13.2 µs | 17.8 µs – 19.4 µs | 1.35 – 1.52 | – | 94.1 µs – 94.2 µs | 6.49 – 6.69 | – |
| `vfat_seq_read` | 1.66 µs – 1.67 µs | 6.72 µs – 6.78 µs | 4.04 – 4.06 | 4.59 – 4.68 | 7.46 µs – 7.93 µs | 4.43 – 4.52 | 31.7 – 36.1 |
| `vfat_seq_read_cold` | 25.4 µs – 25.5 µs | 45.3 µs – 45.9 µs | 1.78 – 1.80 | 1.94 – 2.31 | 1276 µs – 1441 µs | 31.6 – 48.4 | 33.3 – 55.5 |
| `vfat_seq_write` | 45.3 µs – 45.7 µs | 22.9 µs – 24.3 µs | 0.51 – 0.53 | 0.12 | 1273 µs – 1284 µs | 25.7 – 27.5 | 6.61 – 7.70 |
| `vfat_stat` | 337 ns – 338 ns | 32.1 µs – 32.3 µs | 95.1 – 95.6 | 416 – 419 | 141 µs – 143 µs | 400 – 401 | 1188 – 1714 |
| `vfat_tree_walk` | 404 ns – 407 ns | 3.78 µs – 3.81 µs | 9.37 – 9.38 | – | 22.9 µs – 23.1 µs | 54.6 – 54.9 | – |
| `vfat_tree_walk_cold` | 10.6 µs | 4.15 µs – 4.17 µs | 0.39 – 0.40 | – | 29.3 µs – 29.8 µs | 2.60 – 2.66 | – |
| `vfat_unlink` | 8.27 µs – 8.44 µs | 698 µs – 734 µs | 84.5 – 87.0 | 101 – 104 | 944 µs – 955 µs | 106 – 110 | 124 – 126 |

**What changed most, 2026-11-30 to 2026-12-01.** Nothing crashed or hung,
and the two runs agree within a few percent, but for some with several
copies, Linux's as well as MyOS's (`erofs_seq_read_cold` with 4 copies
129–236 µs on MyOS, `native_seq_read_cold` with 4 copies 71–121 µs on
Linux, `native_seq_read` with 2 copies 8.1–12.8 µs on MyOS).
- Reads of what was read before, on all three filesystems: now a look in
  the page cache and a copy. `erofs_seq_read` 1.3 ms to 6.7 µs a 64 KiB
  call, `native_seq_read` 107 µs to 6.7 µs, `erofs_rand_read` 92 µs to
  0.49 µs, `native_rand_read` 6.9 µs to 0.49 µs, `vfat_rand_read` 15.5 µs
  to 0.50 µs.
- Names: `erofs_lookup` 3.2 ms to 2.7 µs and `erofs_tree_walk` 4.9 ms to
  3.5 µs an entry (EROFS read its directories from the disk every time),
  `native_lookup` 18.6 µs to 2.5 µs, `native_tree_walk` 14.1 µs to
  4.6 µs; FAT32's less (`vfat_lookup` 688 µs to 145 µs, `vfat_stat`
  142 µs to 32 µs, `vfat_unlink` 950 µs to 700–730 µs).
- The disk, with requests of many pages and read-ahead:
  `native_seq_read_cold` 1.4 ms to 47 µs, `vfat_seq_read_cold` 1.3–1.4 ms
  to 45 µs, `erofs_seq_read_cold` 1.3 ms to 63 µs; `native_seq_write`
  1.45 ms to 59 µs, `vfat_seq_write` 1.28 ms to 23 µs; myfs's writes
  `native_rand_write` 101 µs to 9.5 µs and `native_create` 96 µs to
  10.5 µs.
- Within 1.5 times of Linux with one copy now: `rand_read_cold` on all
  three (1.1 to 1.3: one request to the disk each, as on Linux),
  `native_seq_read_cold` (1.33), `erofs_lookup_cold` (1.3),
  `native_unlink` (1.1 to 1.25), and about `vfat_rand_write_cold` (1.35
  to 1.52).
  Faster than Linux's: `vfat_create` (0.83), `vfat_seq_write` (0.5, and
  0.12 with 4 copies: Linux's `vfat` here writes more slowly than its
  ext4, which has not been looked at), `vfat_lookup_cold` (0.36) and
  `vfat_tree_walk_cold` (0.4): MyOS's first scan of a FAT32 directory is
  cheaper than Linux's.

**After the completion core** (2026-12-01, commit b41b68c, one full run:
`tools/bench/results/b41b68c.csv`; I/O waits as requests, NVMe commands
ended by their interrupt with the page cache's I/O threads waiting for
none, a cached read without the cache's one lock):
- Cached reads with several copies, where the lock was met: with 4
  copies `native_seq_read` 4.7–4.9 times Linux to 2.9, `vfat_seq_read`
  4.6–4.7 to 2.7, `erofs_seq_read` 4.0–4.7 to 3.6, `erofs_rand_read`
  4.2–4.4 to 2.5, `native_rand_read` 6.1–7.4 to 5.8. With one copy
  nothing moved (`seq_read` 4.5–4.9, 6.5–6.8 µs a 64 KiB call;
  `rand_read` 2.1–2.5): the lock was not what one reader paid for. The
  profile of `erofs_seq_read` alone is the next look (`readPlain`'s
  per-page work, the read-ahead table's lock once a call in
  `lookAhead`, `memcpy`).
- The disk: within the spread of the runs before with one copy
  (`native_seq_read_cold` 47 µs, 1.34; `erofs_rand_read_cold` 1.23;
  `native_rand_read_cold` 1.16). Two copies reading in sequence are still
  slower than four (`native_seq_read_cold` 484 µs a call, 6.8 times;
  `vfat_seq_read_cold` 435 µs, 10.4), as before (5.3 and 8.5 then): not
  the I/O threads' waiting, which is gone; the task in the roadmap stays.
- Writes as before (the writing side is not done): `native_seq_write`
  3.0, `native_rand_write` 1.7, `native_create` 3.9 (3.2–3.6 before),
  `vfat_rand_write` 1.7.
- Pipes, futexes and the network as before or better: `pipe_pingpong`
  0.40 (0.49), `tcp_connect` 1.1, 1.6 with 4; `http_go` with one copy
  came out at 1.71 in this run and 1.12 (13.0 µs, from 7.7 to 24.9 µs)
  run again alone: the spread of that benchmark, not a change.

**After the writing side** (2026-12-01, commit 21c60bb, one full run:
`tools/bench/results/21c60bb.csv`; `write` into a file's pages only,
the volume told at write-back, a file's pages written back in runs of
up to 32; the baseline is b41b68c's run above and the table's):
- Writes: `native_rand_write` 1.15 times Linux (7.3 µs; 1.6 before),
  1.6 with 4 copies (2.8–2.9); `native_create` 1.97 (5.6 µs; 3.2–3.9
  before), but 11.8 with 2 copies and 29.9 with 4 (5.5 and 11.8 before);
  `native_unlink` 1.8 (1.25), 7.6 with 4 (6.1); `native_seq_write` 3.7
  (72.8 µs a 64 KiB call; 3.0–3.1 before), 3.6 with 4 copies (4.8–5.0
  before); `native_rand_write_cold` 2.1 (2.65); `native_fsync_append`
  1.58 (1.68–1.75), 0.90 with 4. FAT32: `vfat_rand_write` 1.65 (1.7–1.8),
  `vfat_rand_write_cold` 1.43, `vfat_seq_write` 0.76 (0.5; Linux's
  `vfat` is the slower here), `vfat_create` 1.08 (0.80–0.83),
  `vfat_fsync_append` 1.70.
- The first version wrote a file's pages back one at a time into the
  volume: `native_seq_write` took 536 µs a call with one copy (25.8
  times), all of it at the `fsync`; in runs, one call into myfs each
  (the inode read and written once), 71–73 µs.
- `native_seq_write` alone, profiled (three runs summed:
  `storage-21c60bb-seq-write-profile.txt`; few samples, 76): 45% in
  `copyInDirty` at the page cache's lock, 22% idle (the writer waiting
  for the write-back thread, the `fsync` for the syncer), 12% copying
  from the program (`sysWrite`), checksums 2.6% (`crc32c`); the cache's
  one lock (`cached_pages`) was met 3.9 million times in the run, 2.7 s
  waited: the writer takes it about three times a page (`getPage`,
  `markWritten`, `unpinAll`), the write-back once a page for its state
  and twice a block for the volume's copy of it (myfs writes the
  device's pages through the same cache). Copy-on-write and the commit
  are not where it goes; the cache's lock and the second copy are.
- Many small files at once got slower (`native_create` with 4 copies):
  each file is an object now, from its first `write` (the volume keeps
  1024, and lets one go a file past that, which writes it back through
  a syncer), and every `write` and `close` takes the volume's mutex a
  moment (`keepRoom`, `flush`). Both are tasks.

**After the cache of names** (2026-12-01, commit b496ec8, one full run:
`tools/bench/results/b496ec8.csv`; the baseline is a full run of the
unchanged tree, 695e3b5, `name-cache-before-695e3b5.csv`; MyOS ÷ Linux,
before → after):
- Names on myfs: `native_stat` 11.0 → 5.45 (2.22 µs → 1.16 µs), 28.0 →
  13.2 with 2 copies, 107 → 30.3 with 4; `native_lookup` 9.5 → 5.65
  (2.44 µs → 1.44 µs), 120 → 36 with 4; `native_tree_walk` 17.6 → 7.9;
  `native_tree_walk_cold` 2.34 → 1.82; `native_lookup_cold` 6.2 → 5.6
  (the first lookup of each name is the filesystem's, as before).
- EROFS: `erofs_lookup` 7.0 → 3.7 (2.59 µs → 1.44 µs), 80 → 9.1 with 4
  copies; `erofs_tree_walk` 17.1 → 8.5; `erofs_tree_walk_cold` 2.87 →
  2.22; `erofs_lookup_cold` 2.36 → 1.29.
- Changes of names: `native_create` 1.78 → 1.34, `native_unlink` 1.83 →
  1.42, 10.9 → 5.9 with 4 copies (the lookups on the way are the cache's).
- FAT32 as before in that run (`vfat_lookup` 352, `vfat_stat` 96,
  `vfat_unlink` 86): the cache knew the names, but a file's node was
  still asked by its path, which scanned the directory. `vfat_tree_walk`
  9.3 → 7.8.
- The cache's group locks were met 3 times in the whole run.

Then (the same day, the families run again alone, with Linux: `--only
lookup`, `--only stat`), with FAT32's node by its entry's place
(`fatfs.nodeOf`) and a `Path`'s 12 KiB buffer kept per CPU (it was a
large block of the heap, under the heap's one lock, twice a call):
`native_stat` 4.08 (815 ns), `native_lookup` 4.10 (1.08 µs),
`erofs_lookup` 3.14 (1.09 µs), `vfat_stat` 11.6 (3.9 µs; 26.6 and 56.6
with 2 and 4 copies), `vfat_lookup` 84 with one copy (a 99th percentile
of 275 µs: the names first seen in the run, each a scan of the
directory) and 10.6 and 14.1 with 2 and 4 copies, where most names were
seen before. With several copies myfs is its volume's mutex: in the
profile of `native_lookup` (two runs summed, 187 samples) `Mutex.lock`
and `unlock` are 25% and idle 51%; a `stat` takes it four times
(`nodeOf`, `size`, `meta`, the last `release`). Of `erofs_lookup`'s few
samples (38) the kernel's own are led by `vfs.resolve` (every mount
pinned for every path asked). Both are tasks (myfs's lock for each
inode; a path walked once a system call).
- More than 10% slower, each run again alone and within the spread of
  the runs kept before (none touches a name): `mmap_churn` 654 → 791 ns
  (710 alone; 733 and 762 in 21c60bb and b41b68c), `http_go` 25.0 →
  35.8 µs (23.6 alone), `vfat_fsync_append` 1.14 → 1.33 ms (1.30 alone;
  1.31–1.44 before), `native_seq_read_cold` with 4 copies 153 → 224 µs
  (145–200 before), `vfat_seq_read_cold` 40 → 45 µs (40–44 before).

**After myfs's locks** (2026-12-01, one full run:
`tools/bench/results/6e27c7d.csv`; the baseline is b496ec8's run above;
MyOS ÷ Linux, before → after, with 1/2/4 copies; readers of the tree in
parallel and beside the commit, one change at a time, an inode cache,
`stat` by the handle with no lock of the volume's,
[filesystem](filesystem.md#locking-in-the-kernel)):
- `native_stat` 5.45/13.2/30.3 → 2.43/4.49/11.7 (1158 → 498 ns, 7.5 →
  2.53 µs with 4); `native_lookup` 5.65/13.9/36 → 2.70/4.11/12.2 (1442
  → 673 ns, 7.6 → 2.54 µs with 4); `native_tree_walk` 7.9 → 5.4 (2087 →
  1418 ns); `native_tree_walk_cold` 1.82 → 1.77; `native_lookup_cold`
  5.6 → 6.2 (83.7 → 82.9 µs: Linux's was the faster in this run).
- Reads from the disk in parallel: `native_rand_read_cold` 1.15/2.71/5.04
  → 1.18/1.33/1.65 (327 → 104 µs with 4 copies; 87 µs run again alone).
- Changes: `native_unlink` 1.42/2.66/5.93 → 1.05/1.85/3.28 (24.1 → 12.4
  µs with 4); `native_create` 1.34/9.8/18.9 → 1.53/10.3/14.1 (80 → 59 µs
  with 4; 15 and 38 µs with 2 and 4 in a run alone: the spread is wide);
  `native_rand_write` 1.21/1.51/1.61 → 0.95/1.17/1.39;
  `native_seq_write` 3.77/4.15/3.59 → 4.03/3.25/3.81 (the page cache's
  lock, as before); `native_fsync_append` as before (1.63, 0.84 with 4).
- What is left with several copies is not myfs's: in the profile of
  `native_stat` with 4 copies `vfs.resolve` leads (every mount pinned for
  every path, and a `stat` asks for three: a task); `native_create`
  with 4 copies is half idle, the changes taking turns and a commit
  holding them across its two flushes (a task).
- More than 10% slower: `erofs_lookup` with 4 copies 1.90 → 2.66 µs was
  the first version's `stat`, which walked the path once for the handle
  and again for a node on a filesystem without `file_meta` (fixed:
  `vfs.statFile`, one walk; 2.05 µs run again alone). Each of the others
  run again alone, within the runs before (none touches what changed):
  `mmap_churn` with 2 copies 5.7 → 10.1 µs (6.7 alone), `vfat_fsync_append`
  1.33 → 1.70 ms (1.29 alone), `vfat_rand_read` with 2 copies 766 →
  1106 ns (749 alone), `native_rand_read` with 4 copies 1065 → 1284 ns
  (1025 alone), `vfat_seq_read_cold` with 2 copies 435 → 488 µs.

**After FAT32's directory index** (2026-12-02, commit e224698, one full
run: `tools/bench/results/e224698.csv`; the baseline is 6e27c7d's run
above; MyOS ÷ Linux, before → after, with 1/2/4 copies; a large
directory's names hashed, `fat32.Index`, and removed files' clusters
freed after the next flush instead of a flush each,
[persistence](persistence.md#fat32)):
- `vfat_lookup` 91/11.0/11.6 → 2.57/6.6/12.0 (35.8 → 1.02 µs; the 99th
  percentile 278 → 2.0 µs); `vfat_lookup_cold` 0.35 → 0.02 (150 → 10
  µs: the first lookup reads the directory through once, the others
  read one entry).
- `vfat_unlink` 89/103/101 → 1.80/2.57/3.20 (739 → 14.9 µs; the 99th
  percentile 0.69 ms, the flush every 64 files removed).
- `vfat_create` 0.86/1.20/1.52 → 0.15/0.21/0.45 (101 → 17.2 µs: the
  check that the name is new is the index's, and no flush waits for the
  files the run before removed).
- As before: `vfat_stat` 13.7/33/71 → 13.7/21.8/47.7 (4.6 µs), and
  `vfat_lookup` with 4 copies. Not the directory: in the profile of
  `vfat_stat` (`fat32-dirs-vfat-stat-profile.txt`, 133 samples, two
  thirds idle) `fatfs.nodeAt` and `nodeFor` are 15%, a walk of the
  volume's list of files held or not yet committed (`listed`: some
  2000 here) for every node asked; with several copies the volume's
  mutex. A task.
- `vfat_tree_walk` 3.86 → 3.88; `vfat_tree_walk_cold` 0.33 → 0.38 (3.6
  → 4.0 µs; 0.29, 3.2 µs, run again alone: its directories are small,
  not indexed).
- More than 10% worse, each run again alone and within the spread of the
  runs before (none touches FAT32's names): `native_seq_write` 4.03 →
  6.46 (3.76 alone), `http_go` 1.09 → 2.91 (2.33 alone; 1.12–1.71
  before), `native_rand_read_cold` with 4 copies 1.65 → 2.72 (2.62 alone,
  5.0 in b496ec8's run), `erofs_rand_read_cold` with 4 2.06 → 2.60
  (2.75 alone; 1.9–2.2 before), `vfat_seq_read_cold` with 4 1.23 → 2.00
  (2.35 alone; 1.9–2.3 before), `native_seq_read` 4.71 → 5.28, and the
  .NET workloads with 2 copies 0.87–0.93 → 1.00–1.04.

**After the cached reads** (2026-12-02, commit bac22be, one full run:
`tools/bench/results/bac22be.csv`; the baseline is e224698's run above;
MyOS ÷ Linux, before → after, with 1/2/4 copies; a read of cached pages
copied straight into the program's memory, the read-ahead table under a
lock of the index's, the index sized to the cache, a run of 16 pages
pinned under one lock, the descriptor's table locked once a call:
[locking](locking.md), `pagecache_core.zig`):
- `erofs_seq_read` 4.78/3.61/3.37 → 1.63/1.35/1.06 (6.55 → 2.23 µs a
  64 KiB call), `native_seq_read` 5.28/4.47/3.36 → 1.57/1.57/1.51 (7.44
  → 2.41 µs), `vfat_seq_read` 4.18/3.74/3.47 → 1.31/1.33/1.44 (7.30 →
  2.30 µs).
- `erofs_rand_read` 2.71/2.44/2.61 → 1.46/1.38/1.36 (475 → 264 ns),
  `native_rand_read` 2.43/3.01/3.55 → 1.22/1.87/1.47 (510 → 270 ns),
  `vfat_rand_read` 2.34/2.53/3.86 → 1.26/2.11/2.38 (558 → 311 ns; with
  several copies FAT32's volume mutex, taken once a call to find the
  file's object, is what is left: a task).
- Where the time went, one step at a time (MyOS alone, `erofs_seq_read`
  with one copy): the copy straight into the program's memory 6.5 → 3.0
  µs (the profile before it: `memcpy` into the 64 KiB buffer from the
  heap, the compiler's eight bytes at a time, four times the samples of
  the `rep movsb` to the program for the same bytes); the index sized to
  the cache 3.7 → 2.8 µs for `native_seq_read` (4096 chains for 65 536
  pages were 16 entries deep, walked for every page); the runs of 16
  2.8 → 2.3 µs. The read-ahead table off the cache's lock moved one copy
  within the spread, and is for several.
- What is left of a sequential read is the copy itself: in a profile of
  `erofs_seq_read` looped over its file for 2 s a run, `user_copy` (the
  `rep movsb`) is 85% of the samples, `pinRun` 5.5%, `unpinCached` 3.4%,
  `lookAhead` 1.3%. A 64 KiB `pread` of the same cached 64 KiB over and
  over takes 0.76 µs on MyOS and 0.82 on Linux; read on through 64 MiB
  it is 2.2 µs against 1.4: the same copy, of memory further away.
  Linux's file pages are large folios (64 KiB and up, physically
  contiguous); MyOS's are pages from anywhere. A task. Of a random 4 KiB
  read (`erofs_rand_read` looped, 3661 samples): `user_copy` 35%,
  `pinRun` 28% (its chain's entry missing the cache), `lookAhead` 9%,
  `getFileWith` 8%.
- `native_seq_write` 6.46/3.13/3.69 → 2.98/2.46/3.25 (125 → 57 µs;
  72.8 µs in 21c60bb's run): most likely the writer's lookups under the
  cache's lock walking the shorter chains too (not profiled); the
  copy-in is the write task's.
- More than 10% worse in the full run, each run again alone and as
  before (nothing of theirs changed): `native_lookup` with 4 copies 10.4
  → 14.4 (2.46 µs alone, 2.50 before), `native_stat` with 4 9.8 → 15.9
  (2.50 µs alone, 2.48 before), `native_unlink` with 4 3.27 → 5.13 (12.3
  µs alone, 12.2 before), `vfat_fsync_append` with 2 1.85 → 2.03, and
  `mmap_churn` 0.72 → 0.75.

**After the path walked once** (2026-12-07, commit 19e5378, one full
run: `tools/bench/results/19e5378.csv`; the baseline is a full run of
the tree before it, a9de99f, `path-walk-before-a9de99f.csv`; a path
walked a name after another with where the walk is kept, its answer
used by `stat`, `open`, `access` and `execve`, a mount found by reading
and held on a count of the CPU's own, `vfs.zig`). The machine was in use
during both runs (a load of 8–10 before, 15–27 after): Linux's own
times moved by up to twice between them, so MyOS's times are given, not
the ratios, and the names' benchmarks were run again alone on both
trees one after the other (`--only`, `--myos-only`, twice each).
- myfs, where a `stat` takes no lock of the volume's, no longer slows
  with copies: `native_stat` 520/941/2605 ns → 530/1015/652 ns with
  1/2/4 copies in the full runs, and alone 538–556/962–1550/4599–4819 →
  518–816/545–577/634–772; `native_lookup` 743/1009/2520 →
  725/773/742 (697/572/574 alone). Against Linux in the runs alone
  (`--only stat`, `--only lookup`): `native_stat` 2.45/2.27/1.96,
  `native_lookup` 1.77/1.51/1.72.
- With one copy nothing is faster: `native_stat` 520 → 530 ns,
  `native_lookup` 743 → 725, `erofs_lookup` 1183 → 1157, `vfat_stat` 660
  → 621, `native_tree_walk` 1656 → 1588 (1483 alone), `erofs_tree_walk`
  1442 → 1409. The walk does one look in the cache a name where there
  were k(k+1)/2 for k names, but the benchmarks' paths are three or four
  names long and a look is a few tens of nanoseconds; what a `stat` of
  one copy pays is elsewhere (the system call's path buffers,
  `normalize`, the filesystem's `file_meta`).
- EROFS and FAT32, where every call takes the volume's mutex, are not
  measurably different with several copies; the spread on the busy
  machine is wider than any change: `erofs_lookup` with 2 and 4 copies
  1147/2412 → 853/1970 in the full runs, 1017–1664/2480–4999 →
  1076–8422/2520–4830 alone; `vfat_lookup` 3565/9518 → 6556/10867 in the
  full runs and 3080–5462/16899–19325 → 2212–3371/7513–14779 alone;
  `vfat_stat` 1576/6240 → 4665/9397 in the full runs and
  1583–2272/12863–28815 → 2259–4597/14729–54046 alone. Their mutexes are
  tasks (EROFS's lookups, FAT32's page filled under its lock).
- More than 10% slower in the full run, none of which a path walk is
  most of: `native_create` 5.2 → 10.2 µs and `native_unlink` 3.0 → 4.5
  µs (alone, with Linux: 5.5 µs and 3.7 µs, 1.50 and 1.08 times Linux,
  as before), and the reads, writes, .NET and HTTP rows the run lists
  (`native_seq_read`, `erofs_rand_read`, `dotnet_threadpool` and others:
  Linux's times in the same run moved as much). To be measured again on
  an idle machine before anything is concluded from them.

**After local ports chosen per peer** (2026-12-09, NET-21; MyOS alone,
`--only tcp_connect` four times and `--only http_` three times before
and after, medians in ns with 1, 2 and 4 copies; a keyed hash and the
walk from the peer's counter in place of a random port):
- `tcp_connect` 11779–11971 / 19106–19239 / 34217–34989 before,
  11735–12015 / 19150–19560 / 34150–34947 after: the same.
- `http_go` 2 and 4 copies 8372–9093 / 11599–12399 before, 8892–9340 /
  11456–12512 after; with one copy 19096–22283 before and 11845–41990
  after, the spread that benchmark always has (its fastest calls 7.8–15.4
  µs before, 7.8–8.0 after). `http_aspnet` 8458–8873 / 10942–12082 /
  13844–14290 before, 8096–8480 / 11434–11986 / 13496–14217 after.

**After myfs's superblock written with Force Unit Access** (2026-12-09,
FS-7; on c2719cf, against the same tree before it; `--only native` and
`--only overlay`, three runs each side, the first of the native ones
with Linux; medians of the three, ns a call). Where the time was: in
QEMU's trace of the NVMe commands (`-trace pci_nvme_io_cmd`), an `fsync`
on myfs was write, write, flush, write, flush, and the flushes (the host's
`fdatasync` of the image) were most of it; ext4's is its data and journal
written, one flush, and its commit block written with FUA. myfs's
superblock is now written with FUA in place of its second flush
(`docs/filesystem.md`, "Committing and recovering").
- `native_fsync_append` 1150/1169/1202 µs → 725/744/789 µs with 1/2/4
  copies (spread 1135–1161 → 721–732 with 1); Linux's 699/1268/1340 in
  the same run: 1.05, 0.59 and 0.59 times (1.72, 0.95, 0.90 before).
- Nothing else is changed beyond its runs' spread: `native_create`
  4016/29987/48495 → 3939/28853/49281, `native_unlink` 2399/5204/12866 →
  2412/5238/12903, `native_seq_write` 61884/71055/155548 →
  52612/69670/152838, `native_rand_write` 5145/14645/32463 →
  5036/14217/32190, `native_rand_write_cold` 21756 → 20950, the reads
  from the disk within 1%, the cached ones within their spread
  (`native_seq_read` 1361/1576/1893 → 1483/1687/1540, ranges
  1284–1425/1538–1592/1542–1981 → 1337–1548/1469–1705/1493–1969);
  `overlay_create` 6213/18178/42077 → 6184/17619/40511, `overlay_unlink`
  3754/7584/17282 → 3784/7394/17459, `overlay_lookup` 1505/1099/2109 →
  1496/1101/2113, `overlay_tree_walk` 1716 → 1737. `native_stat`
  408/428/500 → 435/446/516, `native_lookup` with one copy 597 → 643 and
  `overlay_stat` 439/455/520 → 455/467/531 were slower in these runs, by
  more than their spread, on a path that touches nothing of this; run
  again alone on both trees one after the other (`--only stat`, `--only
  lookup`, twice each): `native_stat` 424/422/472 and 420/421/469 before,
  429/447/485 and 436/441/483 after, `overlay_stat` 446/446/491 and
  439/448/496 → 456/470/502 and 452/460/505, `native_lookup` 620/468/478
  and 606/468/545 → 618/484/505 and 633/485/492, `overlay_lookup` and
  `native_lookup_cold` as before. So 1 to 6% on a `stat`, which runs none
  of the code changed: where the kernel's code lies, not what it does.
- The install (the userland scenario's `userland install debian`, its
  session cut to one plain install, a ReleaseSafe test kernel, two boots
  that install a side, the image on the host's btrfs): dpkg's part 6.95
  and 7.01 s → 5.11–5.52 s, the unpacking 0.74 s as before. The same 69
  packages installed by the same `userland` program over ext4 on Linux
  7.3.8, in the same QEMU (q35, KVM, 2 CPUs, NVMe with QEMU's default
  cache, the image on the same btrfs): unpacked in 0.31 s, dpkg 2.50–2.54
  s. So 2.0 to 2.2 times Linux's (2.8 before). Of myfs's 5.8 s between
  the first and the last flush of the install, 2.1 s are flushes less than
  1 ms apart (dpkg's `fsync`s one after another, 0.8 ms each), 2.7 s gaps
  of 5 ms and more (Linux's: 0.8 s; the image on tmpfs there): processes
  started and run (1812 `execve`s at 0.22 ms; of 138 `vfork`s one was
  timed, 11 ms, which is its child's `execve`), not `fsync`; `rename`
  0.37 ms, `link` 0.23, `unlink` 0.15, `rmdir` 0.11 on average in the
  run (`/proc/syscalls`, which times one call in 64), a task (FS-102).

**An install of Debian: an `fsync` that the last commit has commits
nothing** (2026-12-10, FS-102; the install measured as above, a
ReleaseSafe test kernel, three boots a side, the side before being the
same tree with the new test of `fsync` turned off). Where the time was,
with every call timed for the run (one in 1 in place of one in 64, and
a time taken at points inside `rename`, the overlay and myfs, and over
the idle loop, in a kernel built for it and not kept; `/proc/syscalls`
read before dpkg's first run and after its last). The TSC of the guest
is not invariant, so these are TSC cycles, about 4.3 a nanosecond here:
- dpkg's 3342 `fsync`s took 11.0 G cycles, 3.3 M each; 3045 of them
  were a commit. dpkg unpacks a package's files as `.dpkg-new`, then
  for each in turn `fsync`s it and renames it into place; the rename
  changed the volume, so every next `fsync` committed again, though the
  file it was for was in the commit before.
- `rename` took 356 k cycles a call (2641 calls), of which myfs's own
  part 18 k; the overlay's 270 k, nearly all in its two looks at the
  names (`renameFrom` 142 k, `roomForRename` 107 k). I put that down to
  their walk of the layers from the root (`reach`, whose memo every
  change threw away); counted (FS-104, below), the walks were a small
  part, and the time was the lower layer's answers: in this scenario
  the root is the initrd's archive, which tarfs searched header by
  header for every name (some 100 k cycles a question). `rmdir` (6788
  calls) 88 k, `link` (1694) 208 k, `unlink` (2425) 150 k.
- After the change, the two CPUs were idle 22.2 G cycles (5.2 s) of the
  run's 2 × 4.07 s: most of the time one process runs while the other
  CPU waits, or both wait for the disk (about 1400 commits of some 3.7 M
  cycles, 0.87 ms, each: ext4's `fsync` is 0.7–0.8 ms).
- `/proc/profile` had 48 samples of the 5 seconds: the tick is one
  timer, 10 ms on, set again each time a CPU leaves its idle loop, so a load
  that idles every few milliseconds is seldom sampled (TEST-15).

The change (`myfs.Volume.changedSince`, [decisions](decisions.md)): myfs
keeps a bit for every inode changed since the last commit, and an
`fsync` of a file with no page waiting and its bit not set commits
nothing. dpkg's part of the install: 5.09, 5.22, 5.19 s → 4.07, 4.01,
4.02 s; Linux's 2.50–2.54 s (2026-12-09, the same tree, QEMU and host):
2.0–2.1 times before, 1.58–1.63 times now. The `fsync`s that commit: 3045
→ about 1400 (dpkg's database, `status` and `updates/`, and the files
the maintainer scripts write, each just written). What was left went to
FS-104.

**An install of Debian: what the overlay keeps of its layers, kept, and
the initrd indexed** (2026-12-10, FS-104; the install measured as
above, a ReleaseSafe test kernel with every call timed for the run, in
a build not kept; main at 1c5305c against the change, three boots a
side; `/proc/syscalls` read before the install and after, TSC cycles,
4.3 a nanosecond). Where the time was, counted in a build for it (a
count and the cycles at points in the overlay, read with
`/proc/syscalls`):
- With what `reach` keeps kept across changes of files (`Memo.dirs`,
  [decisions](decisions.md)), 89% of its questions were answered from
  it, and its walks of the layers took 66 M cycles in the whole
  install. Yet `rename` went only from 301 k to 266-273 k cycles a
  call: 36 k questions to the lower layer took 3.6 G cycles, 100 k
  each. The lower layer here is the initrd's archive (tarfs), which
  was searched header by header for every question, three times for a
  name it does not have (`vfs.whatIn` asks its `readlink`, `lookup`
  and `is_dir`), in 211 MiB of archive.
- With the archive indexed (`tar.Index`: 500 names, 19 KiB), a
  question to it is some 670 cycles. What was left of the overlay's
  part was its top layer's `what` (125 k calls, 5 k cycles each: the
  userland's tree joins the path and myfs walks it from its root),
  asked of the same directory up to three times a change; now once.

Cycles a call, main → the change, the three boots each: `rename` 290 k,
293 k, 291 k → 53 k, 53 k, 52 k; `link` 200 k, 200 k, 204 k → 95 k,
79 k, 68 k; `unlink` 136 k, 143 k, 136 k → 46 k, 46 k, 46 k; `rmdir`
84 k, 85 k, 84 k → 20 k, 19 k, 19 k; and beyond the overlay's changes,
the questions to the initrd under every path: `openat` 72 k, 75 k, 74 k
→ 25 k, 22 k, 23 k; `newfstatat` 28 k, 29 k, 29 k → 11 k, 11 k, 11 k.
dpkg's part of the install: 3.85, 3.88, 3.96 s → 3.28, 3.20, 3.20 s;
Linux's 2.50–2.54 s: 1.52–1.58 times before, 1.26–1.31 times now.

The benchmark's overlay (`--only overlay --myos-only`, main and the
change in turn, three runs each, the benchmark on eight cores of its
own; ns, the runs' medians, 1/2/4 copies): `overlay_create`
6374/6225/6258 → 5150/5159/5187 with 1, 17496/17747/17659 →
16053/15946/16028 with 2, 39822/40102/40007 → 36852/36598/36845 with 4
(the directory is asked once, `roomFor`); `overlay_unlink`
3736/3710/3702 → 3293/3287/3290 with 1, with 2 and 4 within their
spread (7392–7449 → 7330–7417, 17093–17813 → 17234–17956);
`overlay_stat` 368–371 → 352–364; `overlay_lookup` 937–1014 →
933–942; `overlay_tree_walk` 472–474 → 467–469. So in the install
`rename` is 2.4 times a create's loop (22 k cycles), `link` 3.1–4.3
times, `unlink` 3.3 times an unlink's (14 k): the task's aim of twice
is not reached, and what is left is in FS-105 (the top layer asked by
path, and myfs's own changes in large directories).

**A change in a directory of the state alone, by its handle** (2026-12-13,
FS-105; `--only overlay --myos-only`, main at bca383b and the change in
turn, two runs each, a ReleaseSafe `-Dbench` kernel, the host otherwise
idle: load average 0.6 to 2.1, no other QEMU running; ns a call, the
runs' medians, 1/2/4 copies). The benchmark has `rename` and `link` now
(`opRename`: each of the 2000 files of `create` renamed to a new name in
its directory, as `dpkg` puts what it unpacked in place; `opLink`: each
given a second name there), on the native filesystems and the overlay.
Its files are in a directory of the state alone (`bench/c0`, below the
image's `bench`), where a change asked the top by the path some five
times (each a join of the userland tree's path and myfs's walk of it from
its root, and `vfs.nameIn` the same again) and the image by the path
too; now it asks the top by the directory's handle, once a name
(`Fs.what_in`), and nothing of the image:
- `overlay_unlink` 3335/6870/15509, 3336/6621/15523 → 2624/5389/13838,
  2651/5432/13009 (0.79 with one copy);
- `overlay_rename` 5838/11368/22232, 5822/11345/21908 → 4745/9001/16825,
  4829/8632/17082 (0.82; 0.77 with 4);
- `overlay_link` 4958/9230/18086, 4949/9367/17803 → 4064/7388/14739,
  4055/7375/14144 (0.82; 0.80 with 4);
- `overlay_create` 5910/13926/33353, 5916/13878/33826 → 5479/12390/32021,
  5444/12268/31492 (0.92: its node and the write after are most of it);
- `overlay_stat`, `overlay_lookup` and `overlay_tree_walk` within their
  spread.

Against Linux in one run after (`--only native_rename`, `native_link`,
`overlay_`): `native_rename` 3079/6137/13401 against ext4's
4765/4809/4920; `native_link` 2423/4792/10347 against 1825/1825/1876;
through the overlay `overlay_rename` 4809/9246/17102 against overlayfs's
5809/5248/5456 (0.83/1.76/3.13 times), `overlay_link` 4076/7307/14348
against 3422/3411/3502 (1.19/2.14/4.10), `overlay_unlink` 0.87/1.63/3.75,
`overlay_create` 1.07/2.40/5.95. With one copy the overlay's own part is
now some 1.7 µs of a `rename` and of a `link` over myfs's (it still takes
its change lock, and the userland tree joins the path once for each name
the change gives myfs); with more copies what is left is myfs's own
(`native_*` with 2 and 4 copies, FS-2's) and the overlay's change lock,
held through each change. Not measured: the install of Debian, which the
task is to be judged by (no seed on this machine); and a directory merged
with the image's (one of the image's that the state has a copy of) is
asked by the path as before.

**An install of Debian: the walk asks the overlay by the directory, and
a change in a directory the image has too asks the top by its handle**
(2026-12-14, FS-105; all of it under KVM, 2 CPUs and 1 GiB for the
install). The install measured as on 2026-12-10: a ReleaseSafe test
kernel with every call timed for the run (a build not kept),
`/proc/syscalls` read before `userland install debian` and after, TSC
cycles (4.29 a nanosecond), the tree before and the tree after in turn,
three boots each, the host's load average 1.2 to 2.3. (Three boots a
side earlier the same day, on a host busy with other builds, gave the
same picture with a wider spread.)

Where the time was, counted in a build for it: not in the changes. The
install runs chrooted in the userland's tree, which is the state's
alone, so a change there asked the top by its handle already (one of
22 703 names a change was given had a path). What cost was around them:
- the walk. A name the cache of names did not have was asked of the
  overlay by its path (`what`: 19 120 calls, 14.5 k cycles each, 277 M
  in all), and the overlay asked its top by the path, walked from the
  top's root each time (34 386 questions, 7.4 k each). The VFS asks a
  filesystem by the directory's handle and the name where it can
  (`Fs.what_in`), and the overlay could not. It can now (`whatAt`): in a
  directory of the state alone the state's own answer by that handle, in
  one the image has too the state by the handle of its copy and the
  image by the path. The same 19 k questions: 2.8 to 3.0 k cycles each.
- the group and mode of the directory a file is made in, read by the
  directory's path for every file, directory and link made
  (`syscall.parentAttrs`: the overlay's `meta_of` 7308 times at some
  19 k cycles, three walks of the top each). By the handle the walk
  found the directory by now (`vfs.parentAttrs`).
- once the walk no longer went by the path, what was still asked by a
  path found nothing warm (myfs's memo of paths, the overlay's of which
  layers apply): `fstat` went from 3.0 k to 4.2–5.2 k a call in between,
  and `getdents64` from 20 k to 23–24 k. So what `stat` says of a
  directory of the top is asked of the top by its handle after one look
  for it (`dirMeta`, `mergedOf`: which layers it is merged over is known
  from its handle, not asked), and `fstat` of an open directory and the
  numbers of "." and ".." in its listing are asked by the handles the
  tree of held directories has (`syscall.heldStat`; `fstat` of a
  directory 15.7 k → 2.4 k cycles).

Cycles a call, before → after, the three boots each:
- `rename` 44.2 k, 45.2 k, 42.8 k → 37.0 k, 33.8 k, 33.7 k;
- `rmdir` 14.5 k, 14.4 k, 14.6 k → 6.8 k, 6.3 k, 6.4 k;
- `mkdir` 42.6 k, 37.0 k, 41.3 k → 24.8 k, 28.5 k, 22.8 k; `mkdirat`
  26.6 k, 24.9 k, 34.2 k → 10.3 k, 13.3 k, 15.5 k; `symlink` 25.5 k,
  24.9 k, 25.3 k → 18.7 k, 19.0 k, 18.1 k;
- `openat` 22.1 k, 23.0 k, 22.6 k → 16.8 k, 16.7 k, 16.7 k;
  `newfstatat` 6.95 k, 6.93 k, 6.92 k → 5.64 k, 5.32 k, 5.37 k; `fstat`
  2.84 k, 2.89 k, 2.82 k → 1.33 k, 1.27 k, 1.26 k;
- not moved: `link` 29.0 k, 29.6 k, 28.5 k → 30.0 k, 28.5 k, 29.1 k;
  `unlink` 18.4 k, 17.9 k, 17.8 k → 19.1 k, 18.2 k, 16.8 k; `statx` 2.8
  to 2.9 k → 2.7 to 3.0 k; `access` 8.4 to 8.9 k → 8.5 to 8.7 k; `execve`
  112 k → 112 to 120 k; `getdents64` 20.1 k, 20.4 k, 20.3 k → 20.4 k,
  19.2 k, 19.5 k (each batch still finds its directory by the path,
  9.4 k cycles of it, FS-146; with "." and ".." by their paths too it
  was 24.3 k, 23.0 k, 22.6 k); `fsync` 1.4 to 1.5 M on both sides (3411
  calls, some 1.2 s of the install: not the overlay's).
- every call that names a file or changes one, together: 1126, 1142,
  1135 M cycles → 927, 890, 891 M, some 55 ms of the install.
- dpkg's part of the install: 2.89, 2.88, 2.85 s → 2.90, 2.83, 2.76 s,
  which is within its spread (Linux's 2.50–2.54 s of 2026-12-09, not
  measured again: 1.1 times). The changes are a small part of it:
  `rename`, `link`, `unlink`, `rmdir` and `mkdir` together were some
  75 ms of it before.

A directory the image has too (the system's `/etc`, in a boot after one
that made a file in it: 150 files made by the shell and removed, the
two trees in turn, three boots each): with the walk alone by the handle
a change there was slower than before (`unlinkat` 54.5 k and 54.7 k
cycles against 45 to 52 k in the same rounds: it asked the top by the
path several times, and the walk had not left the path warm), so the
change is given the top's handle of the directory's copy too
(`Spot.top`: from `what` of the directory, and kept when a copy-up
makes it, `copyKnown`), asks and changes the top by it and the image
alone by the path, and does not look at the directory again (it is
kept, and not taken away, so it is the one at its path): `unlinkat`
45.4 k, 44.3 k, 44.0 k → 40.3 k, 38.7 k, 36.4 k (38.2 k, 41.8 k, 43.7 k →
30.8 k, 32.8 k, 32.3 k in the earlier rounds); `openat` (most of them
making a file) 63.4 k, 56.3 k, 60.0 k → 56.8 k, 62.6 k, 57.7 k, which is
within its spread.

The benchmark's overlay (`--only overlay --myos-only`, a ReleaseSafe
`-Dbench` kernel with its timing as it ships, 4 CPUs, the two trees in
turn, three runs each; ns a call, the runs' medians), whose files are in
a directory of the state alone, so what moved is the walk before each
change and the directory's group and mode:
- `overlay_create` 5346, 5419, 5458 → 3870, 3930, 3856 with one copy
  (0.72); 12639, 11994, 12201 → 10966, 11230, 10793 with 2; 32313,
  31999, 32038 → 28072, 27938, 27910 with 4;
- `overlay_link` 3885, 3869, 3805 → 2707, 2728, 2771 (0.71); 12998,
  12929, 12945 → 11168, 11297, 11155 with 4;
- `overlay_rename` 4796, 4800, 4768 → 3800, 3725, 3685 (0.78); 15570,
  16302, 15556 → 14397, 14467, 14425 with 4;
- `overlay_unlink` 2556, 2580, 2593 → 2137, 2145, 2134 (0.83); 13122,
  13913, 13076 → 12566, 12494, 12428 with 4;
- not moved: `overlay_stat` 363–382 → 367–372, `overlay_lookup` 943–966
  → 968–1071 (its first run after was beside Linux's, the others 975
  and 968), `overlay_tree_walk` 501–504 → 503–519, `overlay_ls_bin`
  411–414 → 408–429, `overlay_ls_lib` 556–578 → 549–568, and the cold
  listings within their spread (`overlay_ls_bin_cold` 4427–5843 →
  3871–5292, `overlay_ls_lib_cold` 5859–8829 → 5618–8297).

(Those runs were of the change before its last form, which asks the
same questions from smaller frames; one run of the code as it is:
`overlay_create` 3931, `overlay_link` 2717, `overlay_rename` 3649,
`overlay_unlink` 2126, `overlay_lookup` 951, `overlay_ls_bin` 409.)

The same on myfs alone (`--only native_ --myos-only`, in turn, three
runs each, 1 and 4 copies), where only the directory's group and mode
by the walk's handle applies: `native_create` 3980, 3999, 3984 → 5432,
3737, 3727 (0.94 without the first run after, which stands alone);
20644, 20634, 20202 → 20398, 20598, 20800 with 4 (not moved). Not
moved: `native_unlink` 1982–2025 → 1989–2058, `native_rename`
3280–3327 → 3280–3317, `native_link` 2470–2495 → 2480–2531,
`native_stat` 365–367 → 356–368, `native_tree_walk` 414–429 → 408–413.
`native_lookup` is 2% slower in every run, 394–399 → 403–405 (396 →
404–406 with 4), on a path the change does not touch (`stat` of a name
in the cache of names) and not found through the overlay
(`overlay_lookup` above); I have not found why.

Against Linux's overlayfs over ext4 in the first of those runs (1/2/4
copies): `overlay_create` 3871/10966/28072 against 5555/5441/5833
(0.70/2.02/4.81 times; 1.07/2.40/5.95 on 2026-12-13), `overlay_rename`
3800/7556/14397 against 5747/5212/5498 (0.66/1.45/2.62), `overlay_link`
2707/5527/11168 against 3293/3361/3419 (0.82/1.64/3.27),
`overlay_unlink` 2138/4858/12567 against 3034/3291/3870
(0.70/1.48/3.25).

The task's measure, a change in the install against the benchmark's
loops: `overlay_create`'s loop is 16.6 k cycles now and
`overlay_unlink`'s 9.2 k (22.9 k and 11.0 k before), so `rename` in the
install is 2.0 to 2.2 times a create's loop (1.9 to 2.0 before: the loop
came down more than the call in the install), `link` 1.7 to 1.8 times
(1.2 to 1.3) and `unlink` 1.8 to 2.1 times an unlink's (1.6 to 1.7).
Against the loops as they were when the aim was set (22 k and 14 k) all
three are within twice; against the loops as they are, `rename` is at
the line and `unlink` in one boot of three over it. What a `rename` in
the install is made of, counted before the change (49.4 k cycles in
that build): its two walks 26.6 k (the old name 10.2 k, the new
16.6 k), the checks 0.9 k, and the change 19.8 k, of which myfs's own
12.8 k (a directory of thousands of names) and the overlay's 4 k (its
lock, the two names looked at, the top given them). The walks are what
came down here; what is left is the walks' (FS-56, FS-57), myfs's
(FS-2) and the overlay's 4 k (FS-148), none of it a layer asked by a
path.

The kernel stack (the in-kernel suite under KVM, a Debug test kernel):
`MYOS_STACK_PEAK` 11320 before and after,
`MYOS_STACK_PEAK_GROWING` 11896 before and after (11392 and 11968 in
two runs of an earlier form of the change, with the by-handle
question and the held directory's `stat` in larger frames). No frame
a change of the top is made under grew (`overlay.create`, `link`,
`rename`, `mkdir`, `rmdir` as they were: the top's handle of a
directory is in the `Spot`'s own field for the directory, not a new
one). With
`-Dstack-probe` the deepest path of both trees is the same `open` that
makes a file on FAT32, and how deep it gets differs by what its last
calls meet (a read of the allocation table, or a write of it that
waits for a lock: 11752 and 12008 bytes in the two runs). The boots
of the `userland` scenario, with the seed and the archive: 11584 at
the highest of its six.

**`ls -l` of a userland's `/usr/bin` and `/usr/lib/x86_64-linux-gnu`
through the overlay** (2026-12-13, FS-54; `overlay_ls_bin`,
`overlay_ls_lib`, new: above, "Storage"). `tools/bench/run.sh --only
overlay_ls`, MyOS and Linux in one run, two runs of each build in turn
(main at bca383b with FS-105's change, then this one), the vCPUs on
cores of their own; the host had other work on it (load average 1.6 to
2.6 of 32 threads; no other QEMU running when the runs began). ns an
entry, MyOS's medians, before → after, Linux's beside:

| | 1 copy | 2 copies | 4 copies | Linux, 1/2/4 |
| --- | --- | --- | --- | --- |
| `ls_bin` | 455.7, 454.1 → 386.4, 387.0 | 505.8, 506.1 → 408.4, 409.9 | 565.0, 566.6 → 439.4, 439.2 | 341 – 345 / 225 – 227 / 229 – 231 |
| `ls_lib` | 767.9, 768.8 → 523.2, 525.3 | 874.3, 886.6 → 557.4, 558.5 | 1019.2, 1015.5 → 634.3, 636.0 | 383 – 387 / 270 – 276 / 283 – 289 |
| `ls_bin_cold` | 3506, 3241 → 3256, 4806 | | | 3897 – 3998 |
| `ls_lib_cold` | 32257, 32808 → 32747, 32830 | | | 5332 – 5598 |

So against Linux, with one copy: `ls_bin` 1.33 → 1.13, `ls_lib` 2.0 →
1.36; with 2 and 4 copies 2.2 and 2.5 → 1.8 and 1.9 (`bin`), 3.2 and 3.6
→ 2.1 and 2.2 (`lib`). (Linux's own is faster with 2 and 4 copies than
with one, in every run.) What it was: a link's and a directory's `lstat`
asked the overlay by the path (`meta_of`: the userland's tree joins the
path and myfs walks it from its root, twice, and for a directory the
image is asked too), where a file's goes by the handle the walk found;
`readlink` went by the handle already. Now the overlay says what `stat`
says of a link, a FIFO or a directory by the state's own handle
(`overlay.metaAt`, `Fs.meta_at`); a directory merged with the image's
and what the image has go by the path as before. And a `getdents64`
batch of a directory merged over the layers took 4 KiB from the heap
for a path (above its small blocks: the locked path), whether an entry
needed one or not; it takes it only for a batch that comes to one of
the image's names or a subdirectory (`overlay.Batch.room`). The second
is the smaller part (one batch of five of `/usr/bin` needs it); the two
were not measured apart. With more copies, what is left was not
profiled; `native_stat` with 4 copies is 3.0 times Linux's too
(above), and every `lstat` here goes into myfs.

From the disk, `ls_bin` is at or ahead of Linux's (0.8 and 1.2: the
cold runs move by a third from run to run here), and `ls_lib` 5.9 times,
not moved. Timed call by call in a build of the benchmark for it (one
run, MyOS only), of a listing's 14.6 million TSC cycles 11.6 million
were its 38 `readlink`s, some 75 µs each: one read of the disk each, for
the link's target, which myfs kept in a block of its own (in the tree
since 2026-12-14: the next entry). In
a run of `overlay_ls_lib_cold` alone (its tree the first thing made on
the volume) it was 9.8 µs an entry, `readlink` 13 000 cycles each.

The rest of the overlay's benchmarks, before → after, one run each
(`--only overlay --myos-only`), ns, one copy: `overlay_stat` 356 → 345,
`overlay_lookup` 945 → 933, `overlay_tree_walk` 499 → 489,
`overlay_create` 5583 → 5417, `overlay_unlink` 2675 → 2640,
`overlay_rename` 4814 → 4767, `overlay_link` 4086 → 4203 (its runs
4073 – 4131 and 4081 – 4240); with 4 copies none slower, the most
moved `overlay_unlink`, 14302 → 13226. (In that run the listings were made after the other
benchmarks' files, on a fuller volume: `ls_bin` 488 → 401, `ls_lib` 825
→ 560; from the disk `ls_bin` 7817 → 8575, `ls_lib` 29077 → 30672.)

**A link's target in myfs's tree: `ls -l` of a directory of links from
the disk** (2026-12-14, FS-127; `overlay_ls_*`, MyOS and Linux in one
run by `tools/bench/run.sh --only overlay_ls`, two runs of each build
in turn (main at a1014e6, then with the change), each vCPU on a core of
its own; the host had other work on it, load average about 2 of 32
threads, and other QEMUs now and then). A target of up to 255 bytes is
an item of the tree beside its link's inode
([filesystem](filesystem.md#file-data)), where it was a block of its
own: one read of the disk a `readlink`, some 75 µs each of the 38 of a
listing of `ls_lib`. ns an entry, medians, before → after, Linux's
(ext4 under overlayfs) in the same runs:

| | Before | After | Linux, the four runs |
| --- | --- | --- | --- |
| `ls_lib_cold` | 32388, 32199 | 4425, 4289 | 3776, 5490, 5775, 5532 |
| `ls_bin_cold` | 3754, 3138 | 4011, 2697 | 2952, 4066, 4250, 4189 |
| `ls_lib`, 1/2/4 copies | 533 / 569 / 656, 533 / 573 / 652 | 533 / 567 / 685, 537 / 573 / 655 | 385 – 390 / 271 – 275 / 281 – 290 |
| `ls_bin`, 1/2/4 copies | 393 / 421 / 454, 393 / 420 / 454 | 394 / 418 / 452, 396 / 418 / 452 | 343 – 347 / 225 – 230 / 229 – 233 |

`ls_lib` from the disk: 5.6 and 8.6 times Linux's in the two runs
before, 0.81 and 0.78 after (against all four of Linux's runs, 0.74 to
1.17: Linux's own moves by half between runs, and MyOS's by a few
percent). `ls_bin` from the disk (20 links of 257 names) is within its
spread from run to run, which is a third. The listings from memory are
not moved (most likely the cache of names keeps a link's target with
its name, so no `readlink` after the first comes to myfs: not looked
at). What a
listing from the disk still costs, 4.3 µs an entry or half a
millisecond for the 113 of `ls_lib`, was not taken apart: it is at
Linux's.

The rest of the native benchmarks (`--only native_`, one run of each
build): every one within 3% of before but these. `native_seq_write`
with one copy 69.7 → 131.4 µs: its five runs lie between 34 and 161 µs
in both builds (38.7 – 135.0 before, 34.1 – 161.2 after), and run
again alone twice each in turn its median was 148.2 and 86.2 before,
88.0 and 94.8 after: the benchmark's own spread, and it writes no
link. `native_seq_read` with 2 and 4 copies 1588 → 1409 and 1731 →
1511, `native_fsync_append` with 4 copies 3.80 → 3.09 ms, and
`native_rand_write` with 2 copies 13.4 → 14.6 µs: one run each, and
nothing in them reads or makes a link either. `native_lookup_cold` is
5.9 times ext4's in both (82 µs a name).

**Many small files made at once: a commit that lets changes in, a file
made with its mode, and locks that spin** (2026-12-10, FS-2; `native_create`
and `native_unlink`, MyOS and Linux run together by `tools/bench/run.sh
--only native_`, one run each step, a ReleaseSafe kernel; time per file,
MyOS ÷ Linux with 1/2/4 copies, Linux about 2.9/3.2/3.6 µs for `create`
and 2.5/2.8/3.3 µs for `unlink` in every run):

| Step | `create` | 4 copies | `unlink` | 4 copies |
| --- | --- | --- | --- | --- |
| Before (1c5305c) | 1.23 / 4.14 / 9.70 | 33.0 µs | 0.67 / 1.49 / 3.98 | 12.4 µs |
| A commit lets changes in while it waits for the device (two runs) | 1.23 / 3.81–3.83 / 8.88–9.07 | 31.4–31.7 µs | 0.66–0.68 / 1.55–1.72 / 3.82–4.15 | 12.5–13.0 µs |
| The mutex spins and is taken, not handed over | 1.28 / 3.96 / 9.59 | 32.7 µs | 0.75 / 1.74 / 4.03 | 12.7 µs |
| A file made with its mode in one change | 1.23 / 3.48 / 6.71 | 24.4 µs | 0.73 / 1.72 / 3.98 | 12.5 µs |
| The reader-writer lock spins too | 1.20 / 3.11 / 5.70 | 20.6 µs | 0.78 / 1.71 / 3.58 | 12.2 µs |

Where the time was, with 4 copies, in kernels built for it and not kept
(TSC cycles, about 4.3 a nanosecond):
- Before: each file was three changes of the volume (made; its mode set
  by the VFS after it; its pages written back), each holding `change`
  about 6.4 k cycles (1.5 µs); 187 k of 328 k changes found it held and
  waited 32 k cycles (7.4 µs) each, 6.0 G in all, against 2.1 G held:
  the mutex was handed to the thread that had waited longest, asleep,
  and idle until it was woken. The commit's two flushes (9.6 M cycles,
  2.2 ms, each of 41 commits) held `change` too; the commit now lets
  changes in for them, which alone moved little, since the waits were
  the mutex's.
- After the mutex spun: of the takes that found `change` held, 13.5 k
  were won spinning; 7.2 k spins ended because the holder was off its
  CPU (asleep in the tree's lock), 2.1 k because another thread spun,
  2.3 k for a thread waiting for the CPU; 11.7 k slept, 821 M cycles in
  all. The tree's readers (the walk to a name) slept 91 k times for its
  writers, 931 M cycles, and writers 27 k times for its readers, 146 M:
  the reader-writer lock was handed over and never spun. It spins now.
- The mutex's own case (`a mutex held across an I/O is handed to the
  next thread in microseconds`: its holder sleeps, so the next must be
  woken in any case) is 7.3–7.5 µs before and 7.4 µs after.
- `/proc/lockstat` showed `cached_pages` contended 1.5 M times and the
  scheduler's lock 1.9 M, all of them in the run's storage benchmarks,
  none in the boot (below, 2026-12-13).

What is left (FS-106): every change takes the whole tree, and readers
take turns with it; the 4-copy profile is a fifth idle and a fifth
spinning. The plan is in [filesystem](filesystem.md#locking-in-the-kernel).

`unlink` got slower with 1 and 2 copies over these steps, and nothing
above explains it: 0.67 → 0.78 times Linux's with one copy, 1.49 → 1.71
with two, where `create` and 4 copies of `unlink` got faster. It is
one run each step, but the steps go one way. Found or explained in
FS-117.

**What meets at the page cache's lock and the scheduler's** (2026-12-13;
`tools/bench/run.sh --only native_create --myos-only`, a ReleaseSafe
kernel, 4 CPUs; `/proc/lockstat` dumped at more points of the run, and
in a kernel built for it and not kept, each contended take's callers):
- The boot and the volumes' setup meet neither lock: 0 waits at
  `cached_pages` and 0 to 1 at the scheduler's before the first volume
  is mounted, 1 to 3 and 15 to 21 once myfs is. The 1.5 million and 1.9
  million of 2026-12-10 are the main run's own dump, taken after its
  storage benchmarks (all of `native_`'s); the "3 and 14" they were
  compared with are what the overlay's run added after that, which
  makes no file.
- So it is the program at work, making files: with 1, 2 and 4 copies,
  a run of 2000 files a copy met `cached_pages` some 5 000, 18 000 and
  22 000 times and the scheduler's lock 2 000, 13 000 and 50 000 times;
  the program's own preparing (removing the last run's files, `sync`)
  a few hundred to 5 000.
- Where (all of `native_create`, the counting kernel): a third of the
  waits at `cached_pages` were the syncers' queue, which was under the
  cache's lock: the releaser and the committer asking a syncer to write
  a file back (`syncAway`), the syncers taking work, and every sync done
  waking every asker, which took the lock only to sleep again; another
  tenth were `close` and a file's first `write` reading the count of
  the object's failed write-backs (`errorCount`) under it. The writer's
  three turns a `write` (`copyInDirty`, `markWritten`, `unpinAll`) were
  a fifth; the lists and counts the task had in mind (per-CPU counts and
  batches, as Linux's `percpu_counter` and `folio_batch`) were not where
  the waits were. Of the scheduler's, two fifths were the syncers and
  their askers sleeping and waking (one sync through a syncer for each
  file the volume lets go), most of the rest myfs's mutex and
  reader-writer lock (FS-106).
- The fix: the syncers' queue has a lock of its own, and a done sync
  wakes its asker only; the count of failed write-backs is read without
  the lock, as Linux reads its `errseq_t`. Before (3 runs) and after (2
  runs), the whole of `native_create`:

| | `cached_pages` waits | waited | scheduler waits | waited | `create`, 1 / 2 / 4 copies |
| --- | --- | --- | --- | --- | --- |
| Before | 277 034–289 497 | 56–60 ms | 509 152–524 265 | 89–90 ms | 3.95–3.96 / 9.39–10.14 / 20.8–21.0 µs |
| After | 104 704–107 341 | 20–21 ms | 457 084–464 938 | 75–77 ms | 3.73–3.76 / 9.24–9.34 / 20.4–20.8 µs |

  What is left of them is in IO-21 (the writer's turns) and IO-22 (a
  sync through a syncer for each file let go).

**What is left** (every gap above 1.5 times is a task in the roadmap;
the profiles are in `storage-ea27d6a-profile.txt`):
- **A cached read took the page cache's one lock twice a page** (done
  2026-12-01, and what one reader paid 2026-12-02: above; what is left
  of it is where the pages lie, a task)
  (`seq_read` 4.0–4.9 times Linux on all three filesystems, 6.7 µs a
  64 KiB call against 1.4–1.7 µs; `rand_read` 2.1–2.6 times; 4–7 times
  with 4 copies). `pagecache_core.readPlain` finds and pins each page
  under the cache's spinlock, copies it, and takes the lock again to
  unpin it: 32 turns at one lock for 64 KiB. The profile of
  `erofs_seq_read` is `readPlain` 26%, `memcpy` 16%, `lookAhead` 11%,
  `getPage` 5%; the lock (`cached_pages`) was contended 7.0 million times
  in that run, 3.4 s waited, and 2.4 million times (1.6 s) in
  `native_seq`'s. The same on every filesystem, so it is the cache, not
  them.
- **Names the cache of paths does not have** (done 2026-12-01: the VFS's
  cache of names, above; what a `stat` pays now is the next look)
  (`native_lookup` 9.8–9.9
  times, `native_stat` 11, `erofs_lookup` 6.6–7.5, `native_tree_walk` and
  `erofs_tree_walk` 17, `vfat_tree_walk` 9.4, `native_lookup_cold`
  6.1–6.8). `blockfs.Names` keeps 256 paths a volume and forgets them all
  at any change, so random names in a directory of 10 000, or the 4368
  entries of a tree, are mostly walked again, and the inode read again
  from the volume (`native_tree_walk`: `vfs.resolve` 8%,
  `resolveCached` 7%, `getInode` 6%, the tree's lookups 12%;
  `erofs_tree_walk`: `vfs.resolve` 13%, `findLocked` 5%). Linux's dentry
  and inode caches answer from memory.
- **One lock per volume, with several copies** (done 2026-12-01 for
  myfs: its locks, above; FAT32's page filled under its lock is a task)
  (with 4 copies
  `native_lookup` 126–128 times, `native_stat` 109–140, `native_create`
  12–17, `native_unlink` 6.7–7.5, `erofs_lookup` 73–84). In the profile of
  `native_lookup` `Mutex.lock` and `unlock` are 26% of the samples, and
  56% is idle (threads asleep on the volume's mutex). Reads from the disk
  of several threads wait for each other too (`rand_read_cold` with 4
  copies: myfs 4.1–5.2 times, FAT32 4.9–5.0, EROFS 1.9–2.2): myfs and
  FAT32 fill a file's page under the volume's lock (`objectRead`), held
  across the read from the disk.
- **FAT32's directories: a lookup the cache of paths does not have scans
  the directory from its start and decodes every entry** (done
  2026-12-02: the directory index, above) (`vfat_lookup`
  369 times, 1275–1293 with 4 copies; `vfat_stat` 95, 416–419;
  `vfat_unlink` 85–87, 101–104). The profile of `vfat_lookup`:
  `Volume.scan` 34%, `putShortChar` 20%, `shortName` 13%; of
  `vfat_unlink`: `scan` 26%, `readPlain` 11%, `putShortChar` 9%,
  `shortName` 7%, `clusterAt` 7%.
- **Writes go into the filesystem at once** (`native_seq_write` 3.0–3.1
  times, 4.8–5.0 with 4 copies; `native_create` 3.2–3.6; `native_rand_write`
  1.6, 2.8–2.9 with 4; `native_rand_write_cold` 2.65; `vfat_rand_write`
  1.8, 2.0–2.5 with 4): a `write` puts its bytes in the file's page and
  in the filesystem, under the volume's lock (the page cache's writing
  side is a task of the I/O core). `native_create`'s profile is 63%
  idle. Its tail is smaller: 10.2–10.7 µs on average against a 99th
  percentile of 9.9–10.0 µs (97 µs and 22 µs before).
- **`fsync`** (done 2026-12-09 for myfs: its superblock written with
  FUA, above; `native_fsync_append` 1.05 times ext4's, 0.6 with 2 and 4
  copies) (`vfat_fsync_append` 1.75, 1.4–1.5 with 4): on 2026-11-30 the
  time was the disk's.
- **EROFS from the disk in sequence** (`erofs_seq_read_cold` 4.1–4.3
  times, 63 µs against 15 µs, where myfs is 1.33): EROFS has no
  read-ahead by file (`filemap.Fs.ahead`, which myfs and FAT32 have),
  only the device's own look for sequences.
- **Two copies reading from the disk in sequence are slower than four**:
  `native_seq_read_cold` 374–379 µs a call with 2 copies against
  192–206 µs with 4 (Linux 70 µs and 71–121 µs), `vfat_seq_read_cold`
  199–234 µs against 171 µs, in both runs. Not looked at, nor
  `vfat_seq_read_cold` with one copy (1.8 times) and EROFS's random reads
  from the disk with 4 copies (1.9–2.2 times, though EROFS fills a page
  without its volume's lock).

**On 2026-11-30** nothing crashed or hung. Where MyOS was within 1.5 times of Linux: random
4 KiB reads from the disk with one thread (`rand_read_cold`, 1.3 to 1.4 on
all three filesystems: one request to the disk each, as on Linux),
`native_unlink` (1.5 to 1.6), `vfat_create` (1.44) and `vfat_fsync_append`
(1.4 to 1.6). Every other gap became a task (most done on 2026-12-01;
what is left is in the roadmap). What the profiles said about each:

- **myfs's data path: CPU per 4 KiB block** (`native_seq_read` 62–73×,
  `native_rand_read` 27–28×, `native_seq_write` 66×, `native_rand_write`
  16–17×). Read alone, 60% of the samples are `Volume.readFileBlock`
  (`native_seq`: 225 of 377), 57% with random reads: every 4 KiB block of
  every call looks up its extent in the tree (`findExtent`), is copied out
  of the page cache into a buffer of the volume (`readBlock`), its CRC-32C
  computed in software (`std.hash.crc`, inlined there) and compared, and
  copied again to the caller. A cached 64 KiB read costs 106 µs, 6.6 µs a
  block; Linux copies 64 KiB from its cache in 1.5 µs. Writing,
  `writeBlockOf` is 22% and the rest is waiting for the disk (below).
- **myfs and FAT32 on the disk: one 4 KiB request at a time**
  (`native_seq_read_cold` 39×, `vfat_seq_read_cold` 32–48×,
  `native_seq_write` 66×, `vfat_seq_write` 26–28×). A block the cache
  does not have is read by `blockfs`'s one reader thread, a block at a
  time, with no read-ahead: 64 KiB cold takes 1.4 ms, 16 round trips of
  some 85 µs, where Linux reads ahead in large requests (36 µs). Write-back
  (`pagecache` `sync`, so `fsync`) writes one dirty page at a time and
  waits for it (`writeOne`), so 64 MiB with its `fsync` is 16 384
  synchronous 4 KiB writes. Random reads from the disk scale the same way:
  with 4 threads 5–7 times Linux, as every miss of every thread waits in
  the one reader's line. (Since then: requests of many pages, read-ahead
  and write-back in batches; "After the requests of many pages"
  below.)
- **myfs with several threads: one lock per volume** (every `native_*`
  with 2 and 4 copies: the time per operation doubles with each doubling
  of copies; `native_lookup` 346–406× with 4, `native_stat` 142–148×,
  `native_create` 80–99×): each call into myfs holds the volume's mutex,
  across its reads from the disk too (the roadmap's task "Finer locking"
  under Storage and filesystems).
- **myfs's metadata** (`native_lookup` 69–72×, `native_stat` 14–19×,
  `native_create` 29–32×, `native_tree_walk` 52×, cold 4×,
  `native_lookup_cold` 7–8×). The lookup profile is `Tree.load` 21%,
  `heap.free` 17%, `heap.alloc` 6%, `trimBelow` 6%, `freeNode` 4%: the tree
  keeps 256 decoded nodes (`KEEP_NODES`): past that, every call
  (`Volume.readable`, `Tree.trim`) frees every clean node, so random names
  in a large directory have their nodes read, checked (CRC-32C) and
  decoded again on every call; there is no
  cache of names or inodes above the filesystem, and a path is walked by
  the VFS up to four times per call (`syscall.named`). `create` is 97 µs
  on average while its 99th percentile is 22 µs: a few creates take
  milliseconds (in the profile, `trimBelow` 14% and `writeBlockOf` 9%
  beside 49% idle, waiting for the disk), likely the committer's commit
  every 8 MiB or a write-back of the cache's dirty pages under the volume
  lock.
- **myfs's `fsync`** (`native_fsync_append` 2.0–2.2×, 2.4–2.8× with 4
  threads). The profile is idle: the time is the disk's. A commit writes
  the data and the changed tree, flushes, writes the superblock and
  flushes again, each page written and waited for in turn (above); ext4's
  `fsync` of an append writes the data and the journal together, then the
  commit block. Two threads' commits do not share a flush (no group
  commit), so 4 threads take 4.6 ms an append against Linux's 1.9.
- **FAT32's directories: a linear scan that decodes every entry**
  (`vfat_lookup` 1557–1654×, `vfat_stat` 400×, `vfat_unlink` 106–110×,
  `vfat_tree_walk` 55×). The profile of `stat` is `fatTime` 18%,
  `Volume.scan` 17%, `putShortChar` 9%, `findInto` 9%, `shortName` 4%;
  of `unlink`, `scan` 25%, `fatTime` 21%, `readCached` 9%,
  `putShortChar` 8%, `findInto` 6%, `shortName` 6%: every lookup reads the
  directory from its start, through the cache a block at a time, and
  turns each entry's date and short name into what a lookup would return
  before it compares the name. In a directory of 10 000 that is 688 µs a
  name; Linux's dentry cache answers in 0.4 µs. `vfat_lookup_cold` is
  1.6×: Linux too scans the directory once, then remembers.
- **FAT32's data** (`vfat_seq_read` 4.4–4.5× cached, `vfat_rand_read`
  65–66×, `vfat_rand_write` 11×): a 4 KiB `pread` before the last place
  read in the file walks the cluster chain (`fatEntry`, `step`) from the
  file's start, as the volume keeps one place in one chain (`clusterAt`'s
  hint), which random reads, and several files read at once, keep losing;
  and every call holds the volume's lock.
- **EROFS: no cache, and a path looked up again for each directory entry**
  (`erofs_seq_read` 902–925×, `erofs_rand_read` 465–486×,
  `erofs_lookup` 5468–8385×, `erofs_tree_walk` 23 479–23 648×). The reader
  reads the disk itself on every call (`blockfs.diskRead`; a 64 KiB read
  took 1.3 ms whether or not it was read before, 131 µs since a `read`
  calls into the volume once and not in 256-byte pieces, below), each
  lookup of a name
  in the directory of 10 000 reads its blocks again (3.2 ms), and `next`
  (`getdents64`) looks the directory's path up again for every entry it
  returns (4.9 ms an entry). The profile is all idle: the time is the
  disk's.
- **EROFS with two threads: 30 times slower per read than one**
  (`erofs_rand_read` 90 µs with one thread, 2.8 ms with two, 5.4 ms with
  four; the same for `seq_read`, 1.3 ms to 45 ms per 64 KiB). Two threads
  reading their own files take turns at the volume's mutex, which is held
  across the read from the disk; each turn costs about 1.4 ms instead of
  the 80 µs of the read, the CPUs are idle (profile: 6 samples in a
  minute), and the scheduler's lock is waited for 168 000 times but for
  only 0.13 s in all. Found and fixed later that day: not a late wake-up (a hand-over reached the next owner in about
  9 µs), but EROFS files not marked as on a disk, so that a 4 KiB `read`
  called into the volume 16 times, 256 bytes at a time, each call taking
  the mutex; with two threads taking turns every call found the other's
  block in the reader's one-block buffer and read the disk again.
  Afterwards, with one, two and four threads
  (`tools/bench/results/erofs-reads-idle-switch.csv`): `erofs_rand_read`
  89–99 µs, 199–217 µs and 410–437 µs (was 89 µs, 2.8 ms and
  5.5–5.9 ms), `erofs_seq_read` 131 µs, 283–289 µs and 539–553 µs (was
  1.3 ms, 45 ms and 86–94 ms). That several threads take N times as long
  is the volume's mutex held across each read of the disk (a roadmap
  task). (The mark itself came with the mapping of files on a disk the
  same day: the benchmark above was run on the tree before it.)

**After the requests of many pages** (2026-11-30). A read that misses
now reads the missing pages after it as one request (up to 128 KiB), and
sequential reads are read ahead (Linux's on-demand windows, 16 KiB
growing to 128 KiB). Write-back sends dirty neighbours as one request
(up to 512 KiB), with up to 16 in flight per `sync`. The I/O threads (two
per CPU, at most eight) do the requests, in place of the one reader
thread (`pagecache_core.zig`, `pagecache.zig`). MyOS alone was run twice
before (`tools/bench/results/disk-io-before-3065d6f.csv`) and twice after
(`disk-io-after.csv`); Linux and MyOS were run together once after
(`disk-io-after-linux.csv`). Times per call, one copy, the ratio with
four last:

| Benchmark | MyOS before | MyOS after | Linux | MyOS ÷ Linux | ÷ with 4 copies |
| --- | --- | --- | --- | --- | --- |
| `native_seq_read_cold` | 1382 µs – 1737 µs | 109 µs – 112 µs | 16.0 µs – 16.8 µs | 6.38 – 6.71 | 11.4 – 12.4 |
| `native_seq_write` | 1433 µs – 1710 µs | 159 µs – 166 µs | 21.3 µs | 7.80 | 11.9 |
| `native_rand_write_cold` | 110 µs – 111 µs | 38.5 µs – 40.1 µs | 9.54 µs | 4.09 | – |
| `native_fsync_append` | 1634 µs – 1671 µs | 1443 µs – 1487 µs | 865 µs | 2.10 | 1.40 |
| `native_rand_read_cold` | 85.9 µs | 88.7 µs – 91.7 µs | 67.2 µs | 1.32 | 6.06 |
| `vfat_seq_read_cold` | 1292 µs – 2050 µs | 44.3 µs – 49.8 µs | 24.8 µs – 27.0 µs | 1.58 – 1.78 | 1.11 – 3.99 |
| `vfat_seq_write` | 1281 µs – 1300 µs | 19.9 µs – 24.8 µs | 47.8 µs | 0.42 | 0.25 |
| `vfat_rand_write_cold` | 94.5 µs – 94.8 µs | 36.2 µs – 36.9 µs | 13.3 µs | 2.79 | – |
| `vfat_fsync_append` | 1557 µs – 1567 µs | 1430 µs – 1535 µs | 792 µs | 1.88 | 1.38 |
| `vfat_rand_read_cold` | 92.5 µs – 96.9 µs | 94.2 µs – 98.5 µs | 61.5 µs | 1.53 | 6.67 |

What is left:
- A cold sequential read on myfs now costs what a cached one does
  (`native_seq_read` 102 µs – 107 µs, 74×).
- The `native_seq` set is now myfs's CPU per block (above), no longer
  the disk. Its profile has 405 samples: `Volume.readFileBlock` 58%,
  `writeBlockOf` 26%, and 2 samples idle.
- With four threads, random reads from the disk still wait for each
  other. The I/O threads would have their requests in flight together
  (the kernel case `page cache: on the NVMe disk ...` shows it). But
  myfs and FAT32 held the volume's lock across the read (reads of
  cached data no longer take it; per-inode locks are a task).
- FAT32 now writes sequentially faster than Linux's `vfat` here, which
  is itself twice as slow as Linux's ext4. Why has not been looked at.
- `fsync_append` is the two flushes of a commit, not the writes.

No other benchmark moved: `http_aspnet` 6.53 µs – 6.71 µs before and
6.53 µs – 6.87 µs after, `mmap_churn` 685 ns – 771 ns and
754 ns – 767 ns, `fork_wait` 9.75 µs – 10.2 µs and 9.35 µs – 9.45 µs.
The before tree's `http_aspnet` was run again with the same fresh test
fixtures as the after tree. Every run in a column is given; the host was
a busy development machine.

A move of a directory seen between the two looks of `dirs.steady`, and
an insert into the cache of names that no longer takes the entry it puts
in (2026-12-11). `steady` looks at the flag before the count now: the
other way round, a whole rename between the two looks left a walk from a
held directory with an `ENOENT` from the path the directory had just
left (`dirobj`'s racers under TCG). The cache makes room before it links
a new entry, so in a full cache the clock's hand never takes the name
just asked for. Measured against f708952, one run each, one copy, ns
(median, min), main → the change: `native_stat` 377, 361 → 356, 356;
`native_lookup` 381, 377 → 377, 377; `native_tree_walk` 402, 399 →
404, 392; `erofs_lookup` 871, 695 → 864, 686; `overlay_lookup` 983, 795
→ 978, 737; `native_create` 3657, 3638 → 3675, 3666; `native_unlink`
2074, 2023 → 2031, 1993. Nothing moved beyond what two runs of one build
differ by.

A mount table for each view (2026-12-13): a walk goes into a mount only
if the caller's table holds it, asked once the slot is held, through
one word of the mounts every table holds (`mounttable.zig`). Measured
against 1b79304, `tools/bench/run.sh --myos-only --only lookup` and
`--only tree_walk`, two runs each, the trees taken in turn, median ns,
main → the change (two runs: first, second): `native_lookup` one copy
366, 396 → 375, 370; four copies 374, 402 → 382, 378;
`overlay_lookup` one copy 914, 980 → 1121, 928 (a third run after:
952); four copies 1833, 1843 → 1798, 1804; `native_tree_walk` 384, 388
→ 386, 390; `overlay_tree_walk` 463, 467 → 461, 468. Nothing moved
beyond what two runs of one build differ by (the one-copy
`overlay_lookup` is the noisiest line: its minimum was 682, 747 → 711,
697). The host was a busy development machine.

Binds, moves and remounts in the caller's table (2026-12-14): a bind is
a mount in a slot of its own (`vfs.bind`), so a walk reads what it read
before; what was added is on the calls that change a name (a look at
whether the mount's filesystem is mounted elsewhere too) and on
`mount` and `umount2`. Measured against the tree before it,
`tools/bench/run.sh --myos-only --only lookup` and `--only tree_walk`,
three runs each, the trees taken in turn, median ns of each run,
before → after: `native_lookup` one copy 379, 380, 376 → 385, 382,
380; two copies 375, 373, 375 → 380, 377, 380; four copies 386, 385,
385 → 392, 389, 390; `overlay_lookup` one copy 941, 936, 932 → 938,
939, 931; two copies 641, 641, 649 → 649, 638, 655; four copies 1861,
1808, 1850 → 1871, 1791, 1813; `native_tree_walk` 412, 409, 409 → 410,
409, 407; `overlay_tree_walk` 501, 494, 493 → 486, 486, 482;
`erofs_tree_walk` 447, 436, 441 → 432, 429, 428. `native_lookup` is
4 ns (1%) slower in every run and the tree walks of EROFS and the
overlay 2 to 3% faster; a `stat` takes no line that changed, so I
read both as where the code and the data came to lie (the change adds
2 KiB of counts to the kernel's data), not as work added or taken
away.

A root of its own and `pivot_root` on the caller's table (2026-12-14):
the pairs of a view that moved are gone, a view has one root
(`view.View.root`), and a walk in a view with none reads what it read
before (the walk looks at the root's length where it looked at the
pairs' count). `mount -t tmpfs` adds nothing to a walk: an instance's
lock where `/tmp`'s one lock was. Measured against the tree before it,
`tools/bench/run.sh --myos-only --only native_` and `--only overlay_`,
three runs each, the trees taken in turn, median ns of each run,
before → after: `native_stat` one copy 367, 369, 365 → 362, 362, 369;
two copies 381, 378, 377 → 381, 381, 379; four copies 407, 403, 404 →
408, 409, 403; `native_lookup` one copy 405, 404, 399 → 396, 396, 396;
two copies 394, 392, 392 → 389, 387, 384; four copies 406, 404, 402 →
399, 399, 396; `native_tree_walk` 422, 420, 418 → 416, 443, 413;
`overlay_lookup` one copy 942, 943, 934 → 938, 938, 948; two copies
660, 663, 653 → 650, 663, 647; four copies 1858, 1841, 1847 → 1850,
1868, 1900; `overlay_tree_walk` 505, 498, 498 → 502, 500, 499.
`native_lookup` is 6 to 8 ns (2%) faster in every run. The one
`native_tree_walk` of 443 was the machine (other work ran on it): two
more runs gave 413 and 409. `overlay_lookup` with four copies is not:
four more runs of the change gave 1871, 1879, 1847, 1856 and two more
of the tree before it 1827, 1827, so it is some 25 ns (1.5%) slower,
on the one line where four copies meet at a lock (two copies take 650
ns, four 1850). No line of that path changed and no view is in it, so
I read it as where the kernel's data came to lie, as the 2% the other
way; I have not found which data. The rest is within what the runs of
one tree differ by.

A path copied once (2026-12-14): a path is walked as the program gave
it (`vfs.walkGiven`), copied once where it was copied three times with
a pass that made it plain between ([decisions](decisions.md)). The
three buffers were and are one block of 12 KiB from the heap, kept for
each CPU between calls (`syscall.getPathBuffer`), never the kernel
stack: the copy saved is time, not stack. Counted for a `stat` of an
absolute path: before, the text copied from the program
(`Path.rawFromUser`), read and written by `vfs.normalize`, and copied
again by `Walker.begin`; now copied from the program and walked there.
A `rename` made that twice and makes two copies now; a relative path
also had the working directory's text copied twice and searched for
`..`, and has it copied once.

The profile, of `native_stat` looped 300 times in a local build of
`bench.zig` (as FS-55 was profiled; some 3900 samples, as root and as
user 1000 in turn): before, `vfs.normalize` 2.7%, `Path.plainOf` 1.2%,
`memcpy` 2.9%, `user_copy` 3.3%, `vfs.walk` 6.6%; after, no
`normalize` and no `plainOf`, `memcpy` 2.0%, `user_copy` 2.5%,
`vfs.walkGiven` 7.8% with `afterName` 1.0% and `prepareGiven` 1.8%.
Two things cost more than the copies saved until they were found:

- The first build was slower than before as root (348 → 354 ns) for
  one line: it stored the slash before each name it walked, which is
  already there in a plain path, and the hashes of the path
  (`mountpoints.keyOf`) and of the name read the words around that byte
  a moment later, a read the processor holds until the store is done
  (`mountAt` 4.7% → 6.4%, `hashOf` 1.4% → 1.9%). Written only where it
  is missing.
- `GivenWalker.next` in three functions (the name taken, the name made
  ready, a link taken), which made its Debug frame 240 bytes of 1256,
  was 2% slower than before as root in a release build, called or made
  part of it (`always_inline`) alike: what the parts hand each other
  went through the walker's fields. Only what is seldom gone through
  is a function of its own now (a link taken, a name too long, the
  names gone through again after `..`), which leaves the frame at 1056,
  what `Walker.next`'s is.

One boot's numbers are not another's: the same build's `native_stat`
was 356 ns in one boot and 376 in the next (where the kernel and its
data come to lie), so a difference of 2% is read from several boots.
`tools/bench/run.sh --myos-only --only native_stat` in a local build
of `bench.zig` that runs each benchmark as root and with
`setfsuid(1000)`, six boots of each tree taken in turn, two runs a
boot, one copy, median ns (lowest) of the twelve, before (55cc7b9) →
after: as root 351.8 (347.1) → 346.2 (344.4), as user 1000 411.8
(407.3) → 403.0 (399.5).

The stock benchmarks the same way, three boots of each tree taken in
turn; median ns of the six medians, with the lowest and highest of
them, and Linux's median from one run of the same build after. The
host was a busy development machine (load 3 to 4 of 32, another
benchmark running at times).

| Benchmark | Copies | User | Before | After | Change | Linux |
|---|---|---|---|---|---|---|
| `erofs_tree_walk` | 1 | 0 | 442 (437–515) | 433 (430–438) | -1.9% | 199 |
| `erofs_tree_walk` | 1 | 1000 | 463 (459–500) | 454 (451–460) | -2.0% | 199 |
| `native_create` | 1 | 0 | 3840 (3787–3860) | 3837 (3830–3980) | -0.1% | 2943 |
| `native_create` | 1 | 1000 | 3968 (3931–3986) | 3952 (3938–4892) | -0.4% | 2937 |
| `native_create` | 2 | 0 | 9743 (9548–9875) | 9856 (9747–10473) | +1.2% | 3165 |
| `native_create` | 2 | 1000 | 10030 (9792–10440) | 10125 (9854–10479) | +0.9% | 3139 |
| `native_create` | 4 | 0 | 20479 (20276–20609) | 20442 (20290–20483) | -0.2% | 3441 |
| `native_create` | 4 | 1000 | 21753 (21503–21803) | 21688 (21532–21863) | -0.3% | 3398 |
| `native_lookup` | 1 | 0 | 386 (383–390) | 380 (373–773) | -1.6% | 226 |
| `native_lookup` | 1 | 1000 | 444 (443–445) | 431 (429–829) | -2.9% | 224 |
| `native_lookup` | 2 | 0 | 381 (378–382) | 371 (369–511) | -2.5% | 215 |
| `native_lookup` | 2 | 1000 | 441 (440–442) | 426 (423–428) | -3.4% | 213 |
| `native_lookup` | 4 | 0 | 393 (391–395) | 384 (382–482) | -2.2% | 215 |
| `native_lookup` | 4 | 1000 | 454 (452–455) | 441 (438–571) | -3.0% | 215 |
| `native_stat` | 1 | 0 | 352 (345–353) | 350 (347–356) | -0.6% | 212 |
| `native_stat` | 1 | 1000 | 414 (407–416) | 406 (403–411) | -1.9% | 213 |
| `native_stat` | 2 | 0 | 371 (369–375) | 367 (364–372) | -1.0% | 205 |
| `native_stat` | 2 | 1000 | 430 (428–432) | 420 (418–424) | -2.4% | 207 |
| `native_stat` | 4 | 0 | 397 (394–399) | 391 (389–397) | -1.7% | 209 |
| `native_stat` | 4 | 1000 | 458 (457–459) | 448 (445–450) | -2.2% | 209 |
| `native_tree_walk` | 1 | 0 | 432 (430–435) | 430 (428–433) | -0.4% | 261 |
| `native_tree_walk` | 1 | 1000 | 456 (455–458) | 452 (448–502) | -0.9% | 262 |
| `native_unlink` | 1 | 0 | 1824 (1818–1829) | 1820 (1806–1892) | -0.2% | 2534 |
| `native_unlink` | 1 | 1000 | 1909 (1901–1914) | 1925 (1910–2026) | +0.8% | 2537 |
| `native_unlink` | 2 | 0 | 4361 (4330–4417) | 4320 (4289–4387) | -0.9% | 2751 |
| `native_unlink` | 2 | 1000 | 4187 (4133–4304) | 4183 (4113–4216) | -0.1% | 2752 |
| `native_unlink` | 4 | 0 | 11120 (11104–11154) | 11105 (11053–12109) | -0.1% | 3145 |
| `native_unlink` | 4 | 1000 | 12577 (12405–12628) | 12550 (12420–16976) | -0.2% | 3143 |
| `overlay_lookup` | 1 | 0 | 750 (550–983) | 736 (535–945) | -1.8% | 452 |
| `overlay_lookup` | 1 | 1000 | 624 (603–646) | 604 (584–626) | -3.2% | 350 |
| `overlay_lookup` | 2 | 0 | 635 (629–642) | 617 (616–619) | -2.9% | 302 |
| `overlay_lookup` | 2 | 1000 | 686 (682–694) | 670 (669–674) | -2.3% | 330 |
| `overlay_lookup` | 4 | 0 | 1854 (1766–2032) | 1845 (1823–1869) | -0.5% | 300 |
| `overlay_lookup` | 4 | 1000 | 1790 (1711–1842) | 1779 (1768–1802) | -0.6% | 330 |
| `overlay_tree_walk` | 1 | 0 | 495 (490–503) | 481 (479–484) | -2.7% | 285 |
| `overlay_tree_walk` | 1 | 1000 | 527 (524–539) | 515 (511–516) | -2.3% | 297 |
| `vfat_lookup` | 1 | 0 | 704 (669–745) | 694 (655–747) | -1.4% | 356 |
| `vfat_lookup` | 1 | 1000 | 726 (718–736) | 717 (704–727) | -1.2% | 354 |
| `vfat_lookup` | 2 | 0 | 1560 (1523–1616) | 1504 (1476–1514) | -3.6% | 419 |
| `vfat_lookup` | 2 | 1000 | 1526 (1450–1618) | 1475 (1442–1548) | -3.3% | 418 |
| `vfat_lookup` | 4 | 0 | 5425 (5301–5707) | 5654 (5449–5852) | +4.2% | 550 |
| `vfat_lookup` | 4 | 1000 | 5259 (5253–5703) | 5662 (5366–5812) | +7.7% | 550 |

Faster by 1 to 3% where a path is most of the call (`native_lookup` 2
to 3%, `native_stat` 1 to 2%, the tree walks up to 3%, the lookups
through the overlay 2 to 3% with one and two copies), and nothing
slower beyond what the boots of one build differ by. The line that
looks it, `vfat_lookup` with four copies (the copies take turns at
FAT32's lock, ten times Linux's time; its runs overlap), run alone
over six boots of each tree: as root 5574 → 5545, as user 1000 5546 →
5464.

The changes of 2026-12-14 taken together (measured the same day): five
of them each measured a line or two some 2% slower that ran nothing of
the change (`native_lookup`, `native_stat`, `overlay_lookup`,
`native_create` with four copies), and a build that differed only in
code no benchmark reaches moved the same lines as much each time. To
see whether those add up, the tree before them (81f8cf3) and the tree
after the last (07744f1's content) were booted in turn,
`tools/bench/run.sh --myos-only --only native_` and `--only overlay_`,
five boots a side, the first of each left out; median ns of four
(lowest–highest), before → after:

| Benchmark | Copies | Before | After | Change |
| --- | --- | --- | --- | --- |
| `native_stat` | 1 | 366 (362–372) | 348 (346–352) | -4.7% |
| `native_stat` | 2 | 382 (381–391) | 364 (362–365) | -4.9% |
| `native_stat` | 4 | 407 (407–415) | 388 (387–389) | -4.9% |
| `native_lookup` | 1 | 401 (399–409) | 390 (384–421) | -2.7% |
| `native_lookup` | 2 | 390 (390–399) | 378 (376–380) | -3.1% |
| `native_lookup` | 4 | 401 (400–410) | 390 (388–390) | -2.8% |
| `native_tree_walk` | 1 | 416 (412–424) | 405 (401–409) | -2.6% |
| `native_create` | 1 | 3990 (3953–3999) | 3740 (3707–3754) | -6.3% |
| `native_create` | 4 | 20342 (20265–20387) | 20370 (20207–20385) | +0.1% |
| `native_unlink` | 1 | 2009 (1975–2053) | 1985 (1967–1994) | -1.2% |
| `native_rename` | 1 | 3304 (3237–3313) | 3272 (3265–3288) | -1.0% |
| `overlay_stat` | 1 | 372 (370–373) | 359 (357–367) | -3.4% |
| `overlay_stat` | 4 | 417 (417–418) | 400 (398–403) | -4.2% |
| `overlay_lookup` | 1 | 944 (936–954) | 949 (948–956) | +0.5% |
| `overlay_lookup` | 4 | 1838 (1803–1865) | 1836 (1812–1857) | -0.1% |
| `overlay_tree_walk` | 1 | 496 (492–497) | 496 (493–504) | 0.0% |
| `overlay_create` | 1 | 5597 (5559–5621) | 3675 (3648–3694) | -34.3% |
| `overlay_create` | 4 | 31650 (31293–32289) | 26009 (25531–26432) | -17.8% |
| `overlay_unlink` | 1 | 2616 (2612–2630) | 2112 (2110–2129) | -19.3% |
| `overlay_rename` | 1 | 4920 (4893–4952) | 3647 (3636–3685) | -25.9% |
| `overlay_link` | 1 | 4141 (4098–4173) | 2716 (2701–2737) | -34.4% |
| `overlay_ls_bin` | 1 | 399 (398–408) | 401 (396–409) | +0.6% |

Nothing is slower than it was: the 2% lines did not add up, which fits
where the kernel's code came to lie from one build to the next. A
difference of 2% on one line between two builds says little by itself;
what a change costs is seen over several changes, or with a third
build that differs only in code not run.

A view, a working directory and a mask of one thread's own (2026-12-14,
VIEW-48; [decisions](decisions.md#after-010)): a thread can have them
for itself (`process.ThreadFs`), so the walk asks the calling thread
whether it has, before it reads the process's: one test of a field of
the thread's structure where a path is relative to the working
directory, where the view is read, and once for each mount a walk
crosses outside the table all share. The benchmark's paths are relative
to its working directory. Main (fcb8fbf) and the change booted in turn,
`tools/bench/run.sh --myos-only --only native_`, eight boots a side, the
first of each left out, the vCPUs on four cores of their own while
other work ran on the rest of the machine; median ns of seven
(lowest–highest), before → after:

| Benchmark | Copies | Before | After | Change |
| --- | --- | --- | --- | --- |
| `native_stat` | 1 | 344 (343–362) | 344 (342–558) | -0.2% |
| `native_stat` | 2 | 358 (356–502) | 361 (355–402) | +0.8% |
| `native_stat` | 4 | 383 (381–385) | 384 (381–394) | +0.3% |
| `native_lookup` | 1 | 386 (379–412) | 396 (383–434) | +2.4% |
| `native_lookup` | 2 | 372 (371–376) | 372 (371–384) | +0.1% |
| `native_lookup` | 4 | 383 (382–388) | 382 (380–388) | -0.3% |
| `native_tree_walk` | 1 | 401 (396–409) | 398 (391–403) | -0.8% |
| `native_create` | 1 | 3761 (3701–4051) | 3797 (3723–5125) | +1.0% |
| `native_unlink` | 1 | 1994 (1969–2606) | 2015 (1916–2366) | +1.1% |
| `native_rename` | 1 | 3230 (3196–3536) | 3226 (3172–4967) | -0.1% |

Nothing is slower by more than two builds of the same code differ
(above). `native_lookup` with one copy is the line that moves most from
boot to boot (379 to 434 here), and it went the other way in the two
runs before this one, six boots a side each, the same day: 406 → 392
and 398 → 411; over the seventeen boots a side of the three runs its
median is 398 → 397. The highest of a line is a boot that the other
work on the machine reached, on either side. A thread's structure is 8
bytes longer (632 → 640); a process's is as it was (1328). The
in-kernel suite's deepest stack is 11304 bytes (11880 while growing),
16 less than before: `/proc/self/mountinfo`'s text is on that path, and
holds its view in the structure it had.

`pivot_root` for every process of the mount table (2026-12-14;
[decisions](decisions.md#after-010)): a pivot gives the other processes
of its table their views, so a walk that began with the old root can
come out with nothing once the old root's mounts have left, and is made
again. That is asked where a walk failed, and where a walk in a view
ended in no mount (`syscall.zig`'s `Reach.atEnd`, in the place of the
last look at the view's paths); a process with no view, as the
benchmark is, is asked nothing. The tree before (e7468e0) and the
change booted in turn, `tools/bench/run.sh --myos-only --only native_`,
nine boots a side, the first of each left out, the vCPUs on four cores
of their own (8 to 11) and QEMU's other threads on a fifth; median ns of
eight (lowest–highest), before → after:

| Benchmark | Copies | Before | After | Change |
| --- | --- | --- | --- | --- |
| `native_stat` | 1 | 352 (349–362) | 345 (336–459) | -2.1% |
| `native_stat` | 2 | 371 (366–384) | 363 (361–371) | -2.3% |
| `native_stat` | 4 | 396 (390–407) | 388 (387–405) | -2.1% |
| `native_lookup` | 1 | 399 (392–430) | 396 (387–412) | -0.6% |
| `native_lookup` | 2 | 383 (379–400) | 378 (375–383) | -1.4% |
| `native_lookup` | 4 | 397 (390–434) | 387 (384–393) | -2.6% |
| `native_tree_walk` | 1 | 322 (320–459) | 322 (320–327) | +0.1% |
| `native_stat_up` | 1 | 299 (295–456) | 298 (296–301) | -0.3% |
| `native_create` | 1 | 3800 (3767–3910) | 3775 (3734–4185) | -0.7% |
| `native_unlink` | 1 | 2036 (1971–2091) | 2042 (1974–2378) | +0.3% |
| `native_rename` | 1 | 3223 (3189–3300) | 3236 (3214–3690) | +0.4% |

Nothing is slower; the 2% the other way I read as where the code came
to lie (a walk of a process without a view runs one call less, the
look at no view's paths, a few instructions). The
first form of the change asked every walk on its way out, one test of
where it had ended (`fromWalk`, `fromWalkInto`: a compare and a branch
never taken in the benchmark, shown so by a build that panics there):
the same nine boots a side gave `native_stat` 351 → 361, 369 → 379, 390
→ 404 (+2.7%, +2.7%, +3.6%) and `native_stat_up` 296 → 307 (+3.5%),
`native_lookup` and `native_tree_walk` within 1%; with what it calls out
of line 352 → 357, 367 → 375, 391 → 400 and 295 → 307; with it asked
of a failed walk only, five boots of `--only native_stat` a side,
351 → 345 and 302 → 301. So it was that test, in that function, and
it is not there now. No field was added to a thread's or a process's
structure; a view has two flags more. The in-kernel suite's deepest
stack is 11304 bytes (11880 while growing), as it was.

Room on the kernel stack (2026-12-14). The in-kernel suite's deepest
path took 11304 bytes of the 16 KiB stack on my machine and 11880 had
its deepest allocation grown the heap, CI's emulator measures some 500
more, and the tests allow 12288: an ordinary change could fail the
check. The frames on the deepest paths were made smaller, in a Debug
build, where every value a function works out has a place of its own in
its frame: what is done before or after the deep call moved into a
function that has returned by then, results through out-pointers, and
two leaves of the standard library that are large only in Debug
replaced there alone (below). No limit moved, no check dropped, no
structure grew (a thread's and a process's are as they were), no
buffer went to a thread or a CPU. A whole run under KVM
(281 cases): `MYOS_STACK_PEAK` 11304 → 10352, `MYOS_STACK_PEAK_GROWING`
11880 → 10928. The boots of the `userland` scenario, with the seed and
the archive: the boot into Debian (`userland_debian`) 11536 → 10840,
and the others that measure 10056 (`userland_dpkg`, `userland_alone`,
`userland_removed`) and 10688 (`userland_restart`, `userland_again`).
With `pivot_root` for every process of the table under it (282 cases)
the same three are 10384, 10960 and 10872.

The chains were found with the probe (`zig build test-kernel
-Dstack-probe=true`, then `scripts/test-qemu.sh tests_kvm`, and the
`userland` scenario for the boots into Debian: `MYOS_STACK_PROBE` at
the end of each boot's output; the probe's frames are a little larger
than a plain build's, and a peak with it some 850 bytes higher). The
deepest five of the suite before, each frame from the deepest up, with
how deep the stack is at it and the frame's own size, bytes:

```
11672 bytes: open
 11672    24  arch.x86_64.cpu.restoreInterrupts
 11648   112  kernel.heap.ListHooks.counted
 11536   240  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).checkIn
 11296    80  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).checkPoison
 11216    48  kernel.heap.checkPoison
 11168   304  kernel.heap.allocSmall
 10864   176  kernel.heap.alloc
 10688   544  Io.Writer.Allocating.ensureTotalCapacityPrecise
 10144    64  Io.Writer.Allocating.ensureTotalCapacity
 10080    96  Io.Writer.Allocating.ensureUnusedCapacity
  9984   624  Io.Writer.Allocating.drain
  9360   240  Io.Writer.write
  9120   176  Io.Writer.writeAll
  8944   240  Io.Writer.alignBuffer
  8704   192  Io.Writer.alignBufferOptions
  8512   176  Io.Writer.printValue
  8336   320  Io.Writer.print
  8016   256  array_list.Aligned(u8,null).print
  7760   816  kernel.procfs.mountsText.Out.mount
  6944  1328  kernel.vfs.eachMountIn
  5616   176  kernel.procfs.mountsText
  5440  1936  kernel.procfs.smallText
  3504   416  kernel.procfs.generateArg
  3088   976  kernel.syscall.openGenerated
  2112  1088  kernel.syscall.openNamed
  1024   352  kernel.syscall.openAtOnce
   672   144  kernel.syscall.openAtByText
   528    96  kernel.syscall.dispatchOne
   432    48  kernel.syscall.dispatchCall
   384   112  kernel.syscall.dispatch
   272    96  syscall_handler_c
   176   176  syscall_entry
11224 bytes: (a kernel thread)
 11224   264  kernel.heap.ListHooks.overlaps
 10960   672  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).insertRaw
 10288   352  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).take
  9936   192  kernel.heap.takeChunk
  9744   128  kernel.heap.allocLarge
  9616   176  kernel.heap.alloc
  9440   224  mem.Allocator.allocBytesAligned
  9216   160  mem.Allocator.allocWithSizeAndAlignment
  9056   240  mem.Allocator.alignedAlloc
  8816   368  array_list.Aligned(tree.Item,null).ensureTotalCapacityPrecise
  8448    80  array_list.Aligned(tree.Item,null).ensureTotalCapacity
  8368    96  array_list.Aligned(tree.Item,null).ensureUnusedCapacity
  8272   128  array_list.Aligned(tree.Item,null).appendSlice
  8144   480  tree.Tree.splitNode
  7664   688  tree.Tree.splitUp
  6976   448  tree.Tree.putIn
  6528   272  tree.Tree.put
  6256   576  volume.Volume.putEntry
  5680   432  volume.Volume.addNew
  5248   608  volume.Volume.create
  4640   336  kernel.fs.myfsfs.createWith
  4304   112  kernel.fs.myfsfs.create
  4192   960  kernel.vfs.createOnce
  3232   352  kernel.vfs.createWalked
  2880   272  kernel.vfs.create
  2608   400  myfs_cases.manyListed
  2208  1984  myfs_cases.memoryMounted
   224    96  myfs_cases.memory
   128    48  myfs_cases.runner
    80    64  kernel.thread.firstRun
    16    16  thread_trampoline
11096 bytes: getdents64
 11096    56  fmt.charToDigit
 11040   400  fmt.parseIntWithSign
 10640   208  fmt.parseIntWithGenericCharacter
 10432    80  fmt.parseInt
 10352   272  kernel.input.evdev_core.indexIn
 10080    96  kernel.input.evdev_core.isEvent
  9984  1088  kernel.input.evdev_core.sysFind
  8896   176  kernel.input.evdev.sysFind
  8720   528  kernel.fs.sysfs.whatFull
  8192   656  kernel.fs.sysfs.dynamicEntry
  7536  1520  kernel.fs.sysfs.nextFull
  6016   640  kernel.fs.sysfs.search
  5376   480  kernel.fs.sysfs.dirPath
  4896   320  kernel.fs.sysfs.metaAt
  4576   288  kernel.vfs.metaAtFound
  4288   272  kernel.vfs.metaAtWalked
  4016   448  kernel.syscall.directoryStat
  3568   496  kernel.syscall.heldStat
  3072   752  kernel.syscall.entryIno
  2320   384  kernel.syscall.Records.batch
  1936  1168  kernel.syscall.sysGetdents64
   768    96  kernel.syscall.dispatchOne
   672    48  kernel.syscall.dispatchCall
   624   112  kernel.syscall.dispatch
   512   240  drm_cases.screenHook
   272    96  syscall_handler_c
   176   176  syscall_entry
10872 bytes: openat
 10872    24  __zig_is_named_enum_value_kernel.sync.lock_order.Rank
 10848    96  kernel.sync.lock_order.Stack.innermost
 10752    80  kernel.sync.lock_order.Stack.pop
 10672    96  kernel.sync.spinlock.SpinLock.noteDroppedAs
 10576    48  kernel.sync.spinlock.SpinLock.drop
 10528   272  kernel.pmm.takeCached
 10256   224  kernel.pmm.take
 10032   272  kernel.pmm.alloc
  9760    64  kernel.pagecache.Env.allocPage
  9696   352  kernel.pagecache_core.Cache(kernel.pagecache.Env).claimRead
  9344   256  kernel.pagecache_core.Cache(kernel.pagecache.Env).readRun
  9088   320  kernel.pagecache_core.Cache(kernel.pagecache.Env).getPage
  8768   144  kernel.pagecache_core.Cache(kernel.pagecache.Env).pinMissing
  8624   464  kernel.pagecache_core.Cache(kernel.pagecache.Env).readPlain
  8160   336  kernel.fs.blockfs.Cached.devRead
  7824   256  volume.Volume.storeRead
  7568   464  tree.Tree.load
  7104   400  tree.Tree.walkDirty
  6704   272  tree.Tree.put
  6432   432  volume.Volume.putInode
  6000   432  volume.Volume.addNew
  5568   608  volume.Volume.create
  4960   336  kernel.fs.myfsfs.createWith
  4624   160  kernel.fs.myfsfs.createAs
  4464   208  kernel.fs.subtree.createAs
  4256   256  kernel.fs.overlay.createAs
  4000   960  kernel.vfs.createOnce
  3040   496  kernel.vfs.createAs
  2544   432  kernel.syscall.openCreated
  2112  1088  kernel.syscall.openNamed
  1024   352  kernel.syscall.openAtOnce
   672   144  kernel.syscall.openAtByText
   528    96  kernel.syscall.dispatchOne
   432    48  kernel.syscall.dispatchCall
   384   112  kernel.syscall.dispatch
   272    96  syscall_handler_c
   176   176  syscall_entry
10872 bytes: faccessat
 10872    24  __zig_is_named_enum_value_kernel.sync.lock_order.Rank
 10848    96  kernel.sync.lock_order.Stack.innermost
 10752    80  kernel.sync.lock_order.Stack.pop
 10672    96  kernel.sync.spinlock.SpinLock.noteDroppedAs
 10576    48  kernel.sync.spinlock.SpinLock.drop
 10528   272  kernel.pmm.takeCached
 10256   224  kernel.pmm.take
 10032   272  kernel.pmm.alloc
  9760    64  kernel.pagecache.Env.allocPage
  9696   352  kernel.pagecache_core.Cache(kernel.pagecache.Env).claimRead
  9344   256  kernel.pagecache_core.Cache(kernel.pagecache.Env).readRun
  9088   320  kernel.pagecache_core.Cache(kernel.pagecache.Env).getPage
  8768   144  kernel.pagecache_core.Cache(kernel.pagecache.Env).pinMissing
  8624   464  kernel.pagecache_core.Cache(kernel.pagecache.Env).readPlain
  8160   336  kernel.fs.blockfs.Cached.devRead
  7824   256  volume.Volume.storeRead
  7568   464  tree.Tree.load
  7104   416  tree.Tree.leafFor
  6688   272  tree.Tree.findInto
  6416   384  volume.Volume.findExtent
  6032   416  volume.Volume.readFileBlock
  5616   240  volume.Volume.readBlockOfFile
  5376   656  kernel.fs.myfsfs.objectRead
  4720   112  kernel.filemap.readPage
  4608   176  kernel.pagecache_core.Cache(kernel.pagecache.Env).readMade
  4432   192  kernel.pagecache_core.Cache(kernel.pagecache.Env).fill
  4240    48  kernel.pagecache.fill
  4192    96  kernel.filemap.fill
  4096    64  kernel.user_memory.fillObject
  4032   304  kernel.user_memory.handleFault
  3728   112  arch.x86_64.idt.userPageFault
  3616    96  arch.x86_64.idt.exception
  3520    64  interruptHandler
  3456   256  isr_common_fence
  3200    80  kernel.uaccess.copyFromUser
  3120   320  kernel.uaccess.copyStringFromUser
  2800   272  kernel.syscall.Path.rawFromUser
  2528   288  kernel.syscall.Path.Walking.prepareGiven
  2240   400  kernel.syscall.Path.Walking.prepare
  1840   816  kernel.syscall.Path.fromWalkInto
  1024   416  kernel.syscall.accessChecked
   608    80  kernel.syscall.sysAccess
   528    96  kernel.syscall.dispatchOne
   432    48  kernel.syscall.dispatchCall
   384   112  kernel.syscall.dispatch
   272    96  syscall_handler_c
   176   176  syscall_entry
```

And after:

```
10744 bytes: faccessat
 10744    24  __zig_is_named_enum_value_kernel.sync.lock_order.Rank
 10720    96  kernel.sync.lock_order.Stack.innermost
 10624    80  kernel.sync.lock_order.Stack.pop
 10544    96  kernel.sync.spinlock.SpinLock.noteDroppedAs
 10448    48  kernel.sync.spinlock.SpinLock.drop
 10400   272  kernel.pmm.takeCached
 10128   224  kernel.pmm.take
  9904   272  kernel.pmm.alloc
  9632    64  kernel.pagecache.Env.allocPage
  9568   336  kernel.pagecache_core.Cache(kernel.pagecache.Env).claimRead
  9232   272  kernel.pagecache_core.Cache(kernel.pagecache.Env).readRun
  8960   320  kernel.pagecache_core.Cache(kernel.pagecache.Env).getPage
  8640   144  kernel.pagecache_core.Cache(kernel.pagecache.Env).pinMissing
  8496   464  kernel.pagecache_core.Cache(kernel.pagecache.Env).readPlain
  8032   336  kernel.fs.blockfs.Cached.devRead
  7696   256  volume.Volume.storeRead
  7440   464  tree.Tree.load
  6976   416  tree.Tree.leafFor
  6560   272  tree.Tree.findInto
  6288   384  volume.Volume.findExtent
  5904   416  volume.Volume.readFileBlock
  5488   240  volume.Volume.readBlockOfFile
  5248   576  kernel.fs.myfsfs.objectRead
  4672   112  kernel.filemap.readPage
  4560   176  kernel.pagecache_core.Cache(kernel.pagecache.Env).readMade
  4384   192  kernel.pagecache_core.Cache(kernel.pagecache.Env).fill
  4192    48  kernel.pagecache.fill
  4144    96  kernel.filemap.fill
  4048    64  kernel.user_memory.fillObject
  3984   304  kernel.user_memory.handleFault
  3680   112  arch.x86_64.idt.userPageFault
  3568    96  arch.x86_64.idt.exception
  3472    64  interruptHandler
  3408   256  isr_common_fence
  3152    80  kernel.uaccess.copyFromUser
  3072   320  kernel.uaccess.copyStringFromUser
  2752   272  kernel.syscall.Path.rawFromUser
  2480   288  kernel.syscall.Path.Walking.prepareGiven
  2192   400  kernel.syscall.Path.Walking.prepare
  1792   752  kernel.syscall.Path.fromWalkInto
  1040   432  kernel.syscall.accessChecked
   608    80  kernel.syscall.sysAccess
   528    96  kernel.syscall.dispatchOne
   432    48  kernel.syscall.dispatchCall
   384   112  kernel.syscall.dispatch
   272    96  syscall_handler_c
   176   176  syscall_entry
10568 bytes: open
 10568    24  arch.x86_64.cpu.restoreInterrupts
 10544   112  kernel.heap.ListHooks.counted
 10432   240  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).checkIn
 10192   256  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).checkWindow
  9936   176  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).checkTaken
  9760   352  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).take
  9408   192  kernel.heap.takeChunk
  9216   128  kernel.heap.allocLarge
  9088   176  kernel.heap.alloc
  8912   544  Io.Writer.Allocating.ensureTotalCapacityPrecise
  8368    64  Io.Writer.Allocating.ensureTotalCapacity
  8304    96  Io.Writer.Allocating.ensureUnusedCapacity
  8208   624  Io.Writer.Allocating.drain
  7584   240  Io.Writer.write
  7344   176  Io.Writer.writeAll
  7168   240  Io.Writer.alignBuffer
  6928   192  Io.Writer.alignBufferOptions
  6736   176  Io.Writer.printValue
  6560   768  Io.Writer.print
  5792   288  mem.Allocator.print
  5504   112  fmt.allocPrint
  5392  2064  kernel.procfs.statusText
  3328   464  kernel.procfs.generateArg
  2864   976  kernel.syscall.openGenerated
  1888   560  kernel.syscall.openAs
  1328   288  kernel.syscall.openNamed
  1040   368  kernel.syscall.openAtOnce
   672   144  kernel.syscall.openAtByText
   528    96  kernel.syscall.dispatchOne
   432    48  kernel.syscall.dispatchCall
   384   112  kernel.syscall.dispatch
   272    96  syscall_handler_c
   176   176  syscall_entry
10440 bytes: EROFS: the test disk's volume mounted at /mnt and read through the VFS
 10440    24  __zig_is_named_enum_value_kernel.sync.lock_order.Rank
 10416    96  kernel.sync.lock_order.Stack.innermost
 10320    80  kernel.sync.lock_order.Stack.pop
 10240    96  kernel.sync.spinlock.SpinLock.noteDroppedAs
 10144    48  kernel.sync.spinlock.SpinLock.drop
 10096   272  kernel.pmm.takeCached
  9824   224  kernel.pmm.take
  9600   272  kernel.pmm.alloc
  9328    64  kernel.pagecache.Env.allocPage
  9264   336  kernel.pagecache_core.Cache(kernel.pagecache.Env).claimRead
  8928   272  kernel.pagecache_core.Cache(kernel.pagecache.Env).readRun
  8656   320  kernel.pagecache_core.Cache(kernel.pagecache.Env).getPage
  8336   144  kernel.pagecache_core.Cache(kernel.pagecache.Env).pinMissing
  8192   464  kernel.pagecache_core.Cache(kernel.pagecache.Env).readPlain
  7728   336  kernel.fs.blockfs.Cached.devRead
  7392   208  kernel.fs.blockfs.diskRead
  7184   144  kernel.fs.erofs.Volume.readBlocks
  7040   240  kernel.fs.erofs.Volume.block
  6800   288  kernel.fs.erofs.Volume.bytesAt
  6512   656  kernel.fs.erofs.Volume.inode
  5856   128  kernel.fs.erofs.Volume.find
  5728   272  kernel.fs.erofsfs.whatInLocked
  5456   192  kernel.fs.erofsfs.whatIn
  5264   368  kernel.vfs.Walk.stepIn
  4896   560  kernel.vfs.whatAt
  4336   544  kernel.vfs.lookupFile
  3792   224  kernel.vfs.lookup
  3568   400  helpers.vfsContents
  3168  2608  main.erofsVolume
   560    80  main.runCase
   480   432  main.runCases
    48    16  main.run
    32    16  main.kmainOnStack
    16    16  arch.x86_64.context.runOnStack
10424 bytes: (a kernel thread)
 10424    24  arch.x86_64.cpu.restoreInterrupts
 10400   112  kernel.heap.ListHooks.counted
 10288   240  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).checkIn
 10048   256  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).checkWindow
  9792   176  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).checkTaken
  9616   352  kernel.heap_free.FreeList(true,kernel.heap.ListHooks).take
  9264   192  kernel.heap.takeChunk
  9072   128  kernel.heap.allocLarge
  8944   176  kernel.heap.alloc
  8768   224  mem.Allocator.allocBytesAligned
  8544   160  mem.Allocator.allocWithSizeAndAlignment
  8384   240  mem.Allocator.alignedAlloc
  8144   368  array_list.Aligned(tree.Item,null).ensureTotalCapacityPrecise
  7776    80  array_list.Aligned(tree.Item,null).ensureTotalCapacity
  7696    96  array_list.Aligned(tree.Item,null).ensureUnusedCapacity
  7600   128  array_list.Aligned(tree.Item,null).appendSlice
  7472   480  tree.Tree.splitNode
  6992   688  tree.Tree.splitUp
  6304   448  tree.Tree.putIn
  5856   272  tree.Tree.put
  5584   448  volume.Volume.putExtent
  5136   768  volume.Volume.joinBlock
  4368   160  volume.Volume.mapBlock
  4208   368  volume.Volume.writeBlockOf
  3840   800  volume.Volume.writeData
  3040   272  volume.Volume.writeBlocks
  2768   576  kernel.fs.myfsfs.objectWritePages
  2192   320  kernel.filemap.writePages
  1872   352  kernel.pagecache_core.Cache(kernel.pagecache.Env).writePages
  1520   576  kernel.pagecache_core.Cache(kernel.pagecache.Env).performUpTo
   944   128  kernel.pagecache_core.Cache(kernel.pagecache.Env).startRun
   816   192  kernel.pagecache_core.Cache(kernel.pagecache.Env).batchWriteFua
   624   384  kernel.pagecache_core.Cache(kernel.pagecache.Env).syncWith
   240    64  kernel.pagecache_core.Cache(kernel.pagecache.Env).sync
   176    96  kernel.pagecache.syncer
    80    64  kernel.thread.firstRun
    16    16  thread_trampoline
10328 bytes: (a call of MyOS's own)
 10328   632  name_hash.hashOf
  9696    96  kernel.names_core.hashOf
  9600   640  kernel.names_core.Cache(kernel.names.Env).find
  8960   256  kernel.names_core.Cache(kernel.names.Env).findOpaque
  8704   640  kernel.vfs.Walk.kept
  8064   256  kernel.vfs.Walk.beforeAsking
  7808   368  kernel.vfs.Walk.stepIn
  7440   560  kernel.vfs.whatAt
  6880   384  kernel.vfs.holdPlace
  6496   848  kernel.vfs.holdDir
  5648   144  kernel.vfs.holdDirAt
  5504  1408  kernel.vfs.newBound
  4096   864  kernel.vfs.bindAt
  3232   336  kernel.vfs.bind
  2896   176  kernel.syscall.bindShown
  2720   800  kernel.syscall.viewMoved
  1920  1392  kernel.syscall.sysViewMove
   528    96  kernel.syscall.dispatchOne
   432    48  kernel.syscall.dispatchCall
   384   112  kernel.syscall.dispatch
   272    96  syscall_handler_c
   176   176  syscall_entry
```

The deepest now is one the cuts of 2026-12-10 and 2026-12-14 had made
as small as they could without changing a hot path's shape
([testing](testing.md#stack-frame-check)): a page of a file read from
myfs under a path's copy from user memory. The others by system call,
with the probe, before → after: `open` 11672 → 10568 (the text of
`/proc/mounts` then, of `/proc/<pid>/status` now), `getdents64` 11096 →
9608, `openat` 10872 → 10296, a view's move 10808 → 10328, `mount`
10648 → 9960, `stat` 10456 → 9416, `unlinkat` 10168 → 9224, `sendmsg`
9928 → 9128, `readlink` 9864 → 9128, the deepest kernel thread 11224 →
10424 (a test's own frame under a file made on myfs then, the page
cache's syncer writing a file's pages now). In the boot into Debian
with the probe before: `getdents64` through the overlay 12200 (a page
dropped to make room under a read of myfs's tree, for an entry's
number), `execve`
11768, `connect` to a socket by its path 11688, `openat` that makes a
file 11544, `rmdir` 11256, `write` 11160, `newfstatat` 11016.

What was done, each function that was there before with its frame in
a plain Debug build, bytes before → after:

- The text of `/proc/mounts` and `mountinfo` is made by
  `procfs.generateArg` itself, not under `smallText` (1896 → 1848;
  `generateArg` 400 → 448), each line's room taken once before it is
  written (`mountsText.Out.mount` 744 → 680), and `vfs.eachMountIn`
  holds the mounts, makes a line and lets them go in functions of their
  own (1272 → 464).
- A directory of `/sys`: the listing that finds an entry has returned
  when the entry is asked what it is (`sysfs.nextFull` 1472 → 272, in
  parts), and the input devices' names are found and written in parts
  (`evdev_core.sysFind` 1056 → 320, `sysNext` 1024 → 216).
- `getdents64`: its setup in a frame of its own (`sysGetdents64` 1152 →
  736), and an entry read out of the stage before it is handed on
  (`vfs.Gathered.handOver` 512 → 96: an overlay asks its other layers
  about each one from under it).
- `open`: the checks, the empty file and the opening itself apart
  (`openNamed` 1072 → 272); a file made has its node written once,
  where it is kept (`vfs.createAsInto`: `openCreated` 416 → 336,
  `createAs` 448 → 272, `createOnce` 928 → 672, `createWalked` 320 →
  288).
- The walk: a link found is taken from `vfs.walk`'s frame, not from
  `Walker.next`'s, so the filesystem asked whether it may be followed
  is not under `next` (1008 → 832; `walk` 656 → 688, the one frame on
  a hot path that grew), and a path is made in its `Path` after the
  walk (`Path.fromWalkInto` 800 → 720; its callers 16 bytes more each
  for an argument: `accessChecked`, `statPath`, `openAtOnce`,
  `openPathOnce`, `sysReadlink`, `renameTry`).
- `unlink` and `rmdir` by `pathInto`, what the name is looked at in a
  function of its own (`unlinkTry` 1024 → 368); a socket's address made
  a target through an out-pointer and in parts (`unixTarget` 1168 →
  512, `sysConnect` 608 → 576, `sendMsgDatagram` 1264 → 1232,
  `sendWithParcel` 1392 → 1360, `unixSendTo` 752 → 736); `mount`'s
  arguments but the target checked before the target is walked, and a
  kernel filesystem's table not in its frame (`sysMount` 1600 → 880).
- A directory held: its place worked out in a frame that has returned
  when it is held (`vfs.holdDir` 992 → 832).
- myfs: what an inode is, taken before a link's target is read
  (`myfsfs.whatOf` 432 → 256), the target kept in the tree found
  through an out-pointer (`Volume.readlink` 736 → 528), the extent hint
  of a page's read chosen in a function of its own (`objectRead` 624 →
  544).
- FAT32: what is known of a name and what is kept of it in frames of
  their own (`fatfs.lookupCached` 672 → 96).
- The page cache: room for the first page of a read is made by
  `readRun`, not by `claimRead` under it (the same order of steps; a
  page dropped goes as deep as one taken: `claimRead` 336 → 320,
  `readRun` 224 → 240, `readAhead` 208 → 192).
- The heap's free list: a block put back finds its place, joins its
  neighbours and is linked in functions of their own
  (`heap_free.insertRaw` 656 → 80, under every large allocation that
  splits a block).
- Leaves of the standard library that are large in a Debug build only,
  replaced in a Debug build only, a release build compiling what it
  did: `std.mem.eql` (1040 bytes: its vectors kept in memory) by a loop
  where the cache of names compares a name (`names_core.sameBytes`) and
  where a tar archive's names are compared (`tar.same`, `begins`), as
  `/sys` already did; Wyhash (3600 bytes) by a multiplication for the
  three tables FAT32 keeps its directories' numbers in
  (`fatfs.NumberMap`).
- Two tests whose own frames were under the deepest paths do their
  parts in functions of their own (`myfs_cases.memoryMounted` 1968 →
  32, `main.scenarioSeed` 1648 → 752).

Left as they are: the page fault's path into myfs and the copy of a
path above it (cut twice before; both are hot, and what is left of
them is their loops and the locks' checks), `Path.fromWalk` (a helper
for its result made it 80 bytes larger), `open`'s arms taken apart
further (32 more), and the file made by the filesystem in a function
of its own under `createOnce` (48 bytes for three more functions).
`evdev_core.indexIn` still reads its number with `std.fmt.parseInt`,
740 bytes deep: one written by hand would take other texts than it
does. What is large and not on the deepest path now is MEM-15.
Two guards keep the room: the frames cut here have ceilings in
`check-frames` (`scripts/frame-ceilings.txt`, a Debug build), and
`tests_kvm` notes a peak over 11300 bytes
([testing](testing.md#stack-frame-check)).

The names' benchmarks, the tree before (05b527f) and the tree after
booted in turn, `tools/bench/run.sh --myos-only --only native_` and
`--only overlay_`, six boots a side, the vCPUs on four cores of their
own (5, 6, 7 and 13, QEMU's other threads on 14) while other work ran
on the rest of the machine; median ns of the six boots'
(lowest–highest), before → after:

| Benchmark | Copies | Before | After | Change |
| --- | --- | --- | --- | --- |
| `native_create` | 1 | 5259 (5037–6677) | 5240 (5008–6476) | -0.4% |
| `native_stat` | 1 | 365 (358–369) | 360 (354–362) | -1.4% |
| `native_unlink` | 1 | 2178 (2075–2718) | 2212 (2065–2746) | +1.6% |
| `native_rename` | 1 | 3310 (3298–3327) | 3470 (3330–3624) | +4.8% |
| `native_link` | 1 | 2540 (2494–2972) | 2542 (2487–2730) | +0.1% |
| `native_create` | 4 | 37170 (36912–37852) | 37295 (36901–37559) | +0.3% |
| `native_stat` | 4 | 447 (439–488) | 442 (436–454) | -1.1% |
| `native_unlink` | 4 | 19358 (19256–19609) | 19314 (19112–19492) | -0.2% |
| `native_rename` | 4 | 20535 (20460–20607) | 20316 (19939–20663) | -1.1% |
| `native_link` | 4 | 16890 (16600–17013) | 16792 (16570–16846) | -0.6% |
| `native_lookup` | 1 | 406 (401–492) | 393 (389–418) | -3.2% |
| `native_lookup` | 4 | 432 (428–436) | 424 (421–432) | -1.9% |
| `native_lookup_cold` | 1 | 82508 (81471–123632) | 82218 (80504–83631) | -0.4% |
| `native_tree_walk_cold` | 1 | 7476 (7360–10580) | 7524 (7374–7756) | +0.6% |
| `native_tree_walk` | 1 | 332 (320–334) | 330 (323–333) | -0.6% |
| `native_stat_up` | 1 | 301 (295–304) | 296 (291–297) | -1.7% |
| `native_stat_cwd` | 1 | 272 (266–274) | 258 (254–261) | -5.1% |
| `native_stat_cwd` | 4 | 558 (549–568) | 538 (531–546) | -3.6% |
| `overlay_create` | 1 | 5542 (5468–6086) | 5498 (5337–7752) | -0.8% |
| `overlay_stat` | 1 | 377 (370–385) | 370 (363–509) | -1.9% |
| `overlay_unlink` | 1 | 2370 (2309–3050) | 2974 (2363–3101) | +25.5% |
| `overlay_rename` | 1 | 3705 (3657–4063) | 3676 (3661–3695) | -0.8% |
| `overlay_link` | 1 | 2722 (2687–2776) | 2716 (2683–2753) | -0.2% |
| `overlay_create` | 4 | 49245 (48149–50710) | 48726 (48350–52085) | -1.1% |
| `overlay_stat` | 4 | 462 (446–503) | 465 (447–521) | +0.6% |
| `overlay_unlink` | 4 | 19618 (19084–20733) | 19292 (18450–19585) | -1.7% |
| `overlay_rename` | 4 | 21470 (21036–21610) | 21213 (21150–21405) | -1.2% |
| `overlay_link` | 4 | 17329 (17057–17934) | 17181 (17055–17628) | -0.9% |
| `overlay_lookup` | 1 | 966 (956–972) | 963 (955–970) | -0.3% |
| `overlay_lookup` | 4 | 3590 (3469–3843) | 3638 (3333–3756) | +1.3% |
| `overlay_tree_walk` | 1 | 429 (418–435) | 425 (416–432) | -0.9% |
| `overlay_stat_cwd` | 1 | 291 (284–301) | 278 (269–284) | -4.5% |
| `overlay_stat_cwd` | 4 | 1584 (1449–1643) | 1562 (1465–1671) | -1.4% |
| `overlay_ls_bin` | 1 | 352 (340–357) | 346 (330–354) | -1.7% |
| `overlay_ls_lib` | 1 | 550 (540–559) | 542 (530–570) | -1.5% |
| `overlay_ls_bin` | 4 | 639 (637–654) | 634 (616–673) | -0.8% |
| `overlay_ls_lib` | 4 | 938 (917–955) | 943 (928–976) | +0.5% |
| `overlay_ls_bin_cold` | 1 | 4535 (4301–5989) | 4361 (4058–5900) | -3.8% |
| `overlay_ls_lib_cold` | 1 | 6084 (5955–7634) | 6756 (6182–8644) | +11.0% |

Nothing is slower by more than two boots of one build differ. Three
lines have two speeds, on both sides: `native_unlink` and
`overlay_unlink` with one copy (2080 or 2720, 2330 or 3030), by which
the six boots' median falls on one or the other (two of the six before
and four after were the slow one for the overlay's), and
`native_rename` with one copy (3300 or 3590: none of the six before,
three after). Each alone, six more boots a side in turn (`--only
native_rename`, `--only overlay_unlink`): `native_rename` 3231
(3185–3521) → 3277 (3233–3474), the slow one once on each side;
`overlay_unlink` 2460, 3052, 2311, 3033, 2401, 3051 → 3966, 2331, 2346,
2424, 2449, 2340, the slow one three times before and once after.
A cold listing through the overlay has two speeds too, the disk's
(`overlay_ls_lib_cold` alone, six boots a side: 3954, 3878, 4273, 6709,
6467, 3874 → 3968, 6417, 4083, 6793, 6578, 4156). `stat` of a name in
the working directory is the one line that moved, 5% faster with one
copy (`native_stat_cwd` 272 → 258, `overlay_stat_cwd` 291 → 278), and
`native_lookup` 3% (406 → 393), which I take to be the walk's loop,
shorter where no link is found.

## The framebuffer, write-combining

Since 2026-12-13 the kernel maps the framebuffer write-combining through
the PAT (`src/arch/x86_64/pat.zig`), and the console scrolls by drawing
again, from the characters it keeps, each cell that changes, instead of
copying the screen onto itself: reading a write-combining framebuffer is
not cached. The test kernel's case "framebuffer: time to fill and to
scroll the screen" (`tests/kernel/fb_cases.zig`) measures it: a line as
wide as the screen printed at its bottom, which scrolls it; a scroll
alone; and a fill of the whole screen, 32 of each, the median (and the
fastest) in µs. Its lines differ in every cell, the most a scroll can
have to draw; real output, with blank cells left blank, draws less. The
screen is 1280 by 800 at 32 bits (4000 KiB), the kernel the Debug test
kernel, run with `MYOS_TEST_CASES=framebuffer scripts/test-qemu.sh
<scenario>` on the AMD Zen 5 development machine, three runs each under
KVM and one under TCG, 2026-12-13:

| | A line and its scroll | A scroll | A fill |
| --- | --- | --- | --- |
| KVM, before: write-back, the screen copied | 111 (110) | 51 (50) | 283 (279) |
| KVM, write-combining, the screen copied | 11 339 – 11 396 | 11 275 – 11 333 | 285 – 288 |
| KVM, write-combining, the cells drawn again | 331 (318) | 322 (308) | 286 (282) |
| TCG, before | 1621 (1612) | 1216 (1213) | 3009 (3000) |
| TCG, write-combining, the cells drawn again | 2681 (2588) | 2575 (2487) | 3015 (3011) |

What QEMU can and cannot show here:

- Under KVM on this AMD host the guest's PAT counts (nested paging
  combines the guest's memory type with the host's), so write-combining
  is real: reading the screen back cost 220 times as much, which is why
  the console no longer does. The first way of drawing the cells again,
  a cell at a time, took 490 µs a scroll; a line of pixels at a time,
  as now, 320 µs.
- Writing gained nothing measurable (a fill 283 µs before, 286 after):
  the framebuffer is the host's ordinary memory, as fast written back as
  combined. And "before" here was write-back: KVM does not apply the
  guest's MTRRs, which make the PCI hole uncached (the boot log:
  `info(pat): framebuffer at 0xfd000000, 4000 KiB: mapped
  write-combining; the MTRRs say uncached there; so it is
  write-combining`). On a real machine with such MTRRs, before was
  uncached for reads and writes, and a scroll read and wrote the whole
  screen uncached. What that cost there and what write-combining gains
  is HW-15 in the [roadmap](todo.md), on the test machine.
- TCG ignores memory types: its numbers are the code's own cost. The
  drawing costs twice the copy there (2.6 ms a scroll against 1.2 ms,
  in a Debug kernel), the price of a way of scrolling that does not
  read the screen.

A held directory as a node of a tree of the held directories, told of a
move by the object, with `..` from it walked from its parent
(2026-12-13). Measured against d31df7a, each benchmark alone and the two
trees taken in turn, one copy, ns (medians of the runs):
`native_tree_walk` 394, 394, 394, 393, 394 → 412, 417, 416, 411, 410
(+4–5%); `overlay_tree_walk` 471, 474, 476, 472, 473 → 503, 509, 492,
496, 493 (+4–7%); `native_lookup` 543, 533, 372 → 542, 543, 380 (no
change: a lookup by an absolute path holds no directory). The tree walk
opens 273 directories a pass, each now a node put in the tree and taken
out again on `close` (a node keeps a short name in itself, so it is one
block of memory). No benchmark walks a relative path from a deep
directory; what such a walk asks of its filesystem is counted in
`walk_test` (`..` from a directory twelve deep: one name asked). The
host was a busy development machine: about one run in three of either
tree, `overlay_tree_walk` and `erofs_tree_walk` above all, came out 15
to 20 times slower, the before tree's as often as the after's (two of
five each, alone); those runs are left out above.

### Permissions

The walk searches each directory by permission, and the calls check
what they act on (2026-12-13; [decisions](decisions.md#after-010),
"Permissions are checked where each kind of call goes through"). User 0
with its capabilities is not checked: a walk asks once whether its
caller is, and keeps the answer in a flag it looks at for each name.
The benchmark runs as user 0. Main at 720084d (built beside it) against
the change, two rounds in turn, `run.sh --only <name> --myos-only`,
another guest running on the machine meanwhile, one copy unless said,
median ns, main → the change: `native_lookup` 374 → 368, 370 (with 2
copies 367 → 366, 365; with 4, 421 → 376, 375); `native_tree_walk`
383, 382 → 388, 391; `overlay_lookup` 922 → 928, 942;
`overlay_tree_walk` 462, 459 → 465, 467 (main's second `lookup` run
met the other guest's load, 1823, and is left out). The walks are some
5 ns (1 to 2%) slower, the flag and the question at the walk's start.

As user 1000 (a local build of `bench.zig` that sets the filesystem
user to 1000 around the timed part, not kept), the change, two rounds:
`native_lookup` 570, 566 (2 copies 640, 633; 4 copies 882, 891);
`native_tree_walk` 455, 451; `erofs_lookup` 1126, 1120 (4 copies 6926,
7349); `overlay_lookup` 1829, 1824 (2 copies 2056, 2078; 4 copies
10282, 10960); `overlay_tree_walk` 642, 639; `vfat_lookup` 1076, 1072
(4 copies 16361, 16787). That is the cost of the cache of names
keeping no modes: each directory of the path asks its filesystem for
its bits (`Fs.meta_at` by its handle, else `meta_of` by its path),
some 50 ns a directory alone, and much more with copies on other
CPUs, where those calls take the filesystem's locks (the overlay asks
its layers, and with 4 copies is five times what user 0 takes).

Since 2026-12-14 a directory's bits and owner are kept with its entry
in the cache of names, and for a mount's own directory and a held one
in a cell ([decisions](decisions.md#storage), "A directory's permission
bits and owner are kept with its name"): the walk of a user who is
checked reads them and asks no filesystem. Measured with the same
local build of `bench.zig`, which here ran each benchmark as user 0
and as user 1000 in turn, twice in one boot; the commit before against
the change, built beside each other and booted in turn, twice each,
4 CPUs under KVM, pinned; another guest of mine ran tests on the
machine's other cores during the first pair (load 0.5 to 1.7). Median
ns, the range over the two boots, before → the change:

| | user 0 | user 1000 |
| --- | --- | --- |
| `native_lookup` | 363 to 370 → 364 to 372 | 554 to 567 → 419 to 420 |
| `native_lookup`, 4 copies | 371 to 373 → 370 to 373 | 748 to 818 → 427 to 428 |
| `native_stat` | 340 to 342 → 338 to 344 | 534 to 536 → 395 to 398 |
| `native_stat`, 4 copies | 378 to 381 → 374 to 379 | 758 to 834 → 430 to 434 |
| `native_tree_walk` | 420 to 427 → 428 to 431 | 485 to 489 → 449 to 452 |
| `erofs_lookup` | 528 to 530 → 527 to 528 | 820 to 822 → 574 to 576 |
| `erofs_lookup`, 4 copies | 1813 to 1864 → 1781 to 1817 | 7108 to 7215 → 1736 to 1757 |
| `overlay_lookup` | 536 to 548 → 532 to 533 | 1409 to 1462 → 582 to 585 |
| `overlay_lookup`, 4 copies | 1830 to 2069 → 1780 to 1828 | 10557 to 11557 → 1726 to 1762 |
| `overlay_tree_walk` | 474 to 480 → 480 to 482 | 650 to 653 → 514 to 515 |

(`erofs_lookup` and `overlay_lookup` with one copy: the second pass
of each boot; the first, 815 to 1170, is the volume read in.)

User 1000 is now 50 to 55 ns from user 0 on a path of four
directories, the four decisions (`permission.zig`, a call each), and
with 4 copies no slower than user 0: nothing shared is taken. Through
the overlay with 4 copies it is a sixth of what it was.

User 0 reads nothing of this and does the same work a name as before.
`native_lookup` and `native_stat` are where they were (over six boots
of the commit before: 362 to 370 and 333 to 342); `native_tree_walk`
is 4 to 6 ns (1%) slower than its 420 to 427, and `overlay_tree_walk`
2 ns. How the walk's check is written moved user 0 by more than that
though it runs none of it: with the walk's frame 16 bytes smaller in a
debug build (one flag less in it) the three on myfs were 8 to 10 ns
slower, and with the looks at what is kept taken out of the walk
altogether, slower still (`native_lookup` 376 to 380); so it is where
the code and the frame come to lie. The first build of the change was
15 to 25 ns slower for a reason that was work: the entry no longer
kept its name's hash, and a lookup among 10,000 names of one directory
compared the bytes of the other names of its chain; 16 bits of the
hash are kept again.

The directory a name is made or removed in, checked by what the walk
read of it (2026-12-14; [decisions](decisions.md#storage)). Until
then `open` with `O_CREAT` as user 1000 asked the filesystem twice for
the bits of the directory the name is in (who may make a name there,
and the new file's group), `unlink` once, and user 0 once a file made
(the group). The walk hands the two words out and the check reads
them: counted in a host test, user 1000's two calls ask nothing after
the walk (`walk_test.zig`, "the directory a name is made or removed
in"). User 0's walk reads nothing kept, and its one asking is as it
was (FS-152).

Measured with a local build of `bench.zig` (not kept) that runs each
storage benchmark as user 0 and with `setfsuid(1000)` in turn, twice a
boot, the benchmark's directories made 0777: the tree before (e02bbd0)
and the change, built beside each other, six boots of each taken in
turn (`run.sh --myos-only`, 4 CPUs under KVM, pinned; other work on
the machine's other cores, load 2.5 to 3.3). Median ns of the twelve
medians, with the lowest and highest:

| Benchmark | Copies | User | Before | After | Change |
|---|---|---|---|---|---|
| `native_create` | 1 | 0 | 3572 (3549–3591) | 3572 (3538–3657) | 0.0% |
| `native_create` | 1 | 1000 | 3688 (3662–3720) | 3571 (3540–3632) | -3.2% |
| `native_create` | 2 | 0 | 9370 (9078–10208) | 9507 (9186–9793) | +1.5% |
| `native_create` | 2 | 1000 | 9540 (9374–9943) | 9787 (9448–10152) | +2.6% |
| `native_create` | 4 | 0 | 20072 (19708–20268) | 20163 (20025–20432) | +0.5% |
| `native_create` | 4 | 1000 | 21262 (20996–21504) | 21808 (21580–22043) | +2.6% |
| `native_unlink` | 1 | 0 | 1814 (1804–1818) | 1808 (1799–1820) | -0.3% |
| `native_unlink` | 1 | 1000 | 1905 (1892–1912) | 1864 (1858–1874) | -2.1% |
| `native_unlink` | 2 | 0 | 4296 (4259–4333) | 4292 (4273–4357) | -0.1% |
| `native_unlink` | 2 | 1000 | 4192 (4160–4275) | 4153 (4088–4200) | -0.9% |
| `native_unlink` | 4 | 0 | 11076 (10994–11176) | 11096 (11040–11160) | +0.2% |
| `native_unlink` | 4 | 1000 | 12482 (12395–12658) | 12569 (12433–12648) | +0.7% |
| `native_stat` | 1 | 0 | 361 (358–373) | 353 (350–356) | -2.2% |
| `native_stat` | 1 | 1000 | 419 (415–428) | 414 (412–418) | -1.2% |
| `native_stat` | 4 | 0 | 407 (403–418) | 399 (393–400) | -2.1% |
| `native_stat` | 4 | 1000 | 465 (462–474) | 459 (457–460) | -1.3% |
| `native_lookup` | 1 | 0 | 390 (384–400) | 384 (379–390) | -1.5% |
| `native_lookup` | 1 | 1000 | 442 (440–454) | 441 (434–444) | -0.2% |
| `native_lookup` | 4 | 0 | 397 (396–404) | 390 (389–391) | -1.8% |
| `native_lookup` | 4 | 1000 | 453 (450–463) | 449 (447–450) | -0.9% |
| `overlay_create` | 1 | 0 | 3948 (3910–4007) | 3959 (3930–4031) | +0.3% |
| `overlay_create` | 1 | 1000 | 6522 (6471–6572) | 6371 (6320–6444) | -2.3% |
| `overlay_create` | 2 | 0 | 10828 (10260–11421) | 10799 (10409–11246) | -0.3% |
| `overlay_create` | 2 | 1000 | 14747 (14516–14931) | 14645 (14295–14799) | -0.7% |
| `overlay_create` | 4 | 0 | 28204 (28001–28552) | 28069 (27612–28556) | -0.5% |
| `overlay_create` | 4 | 1000 | 39441 (39110–40770) | 39423 (39031–39900) | 0.0% |

With one copy user 1000 makes a file in what user 0 takes (117 ns
less, the two askings) and removes one 41 ns sooner; user 0 is where
it was, and `stat` and the lookups are not slower (1 to 2% faster, the
walk's own code being the same but for where it lies: `next` hands the
last name's directory to a function of the walk's).

One line is worse, and I have not found why: `native_create` as user
1000 with 4 copies, 2.6% (all twelve medians of the change above all
twelve of the tree before), and with 2 copies by as much within the
boots' spread. What was tried: a wait of the askings' length put where
they were (200 cycles in `parentRead`, a third tree) gives one copy
back its 3687 ns and leaves 4 copies at 21750, so it is not that a
copy now comes to myfs's lock sooner; the same source with user 1000
measured before user 0 in each pair gives 21400 to 22600 over three
boots (a busier machine), so it is not what user 0's run leaves
behind; and a third build in which only user 0's path differs (its
one asking left out) measured user 1000 with 4 copies at 20977 to
21266 over three boots, with the change's own tree at 21547 to 21777
in the same turns: the number moves by as much between two builds
that run the same instructions for user 1000. So it is not what that
path does; whether it is where the code lies or how four copies take
turns at myfs's change lock (20 µs a file against 3.6 alone: the
copies wait for one another), I cannot say. The locks'
counts of the two trees, `native_create` alone, three boots each:
`cached_pages` contended 461 to 466 thousand times before and 484 to
496 thousand after, the condition's lock 1.92 to 2.00 million and 1.81
to 1.90 million.

`overlay_create` as user 1000 stays 1.6 times user 0's, and the
askings were 150 ns of that: the rest is the new file's owner, given
by its path in a second change that also counts as a change of a
directory's bits (done since: below).

Stack, Debug frames against the tree before: `GivenWalker.next` and
`Walker.next` 32 bytes less (1056 to 1024, 1040 to 1008), `Walk.keep`
56 less, `linkAllowed` and `linkDir` 16 more, `Walk.enter` 24 and
`cellSays` 48 more (neither is under a filesystem), `parentAttrs` 32
more (352 to 384: under the filesystem when it asks, a chain that
is, by its frames, some 1400 bytes shorter than the walk's to the same
call). `walk`,
`walkGiven` and every caller's frame are as they were: `Walk` and
`Walked` did not grow. The in-kernel suite's peaks are unchanged
(11320, 11896 while growing); the highest of the boots that install
Debian is 11584.

A new file's owner, given with the file or through its node, never by
its path (2026-12-14; [decisions](decisions.md#storage)). Only myfs
made a file with its mode and owner in one change; through a
filesystem laid over others and in a filesystem in memory the VFS made
the file, set its mode through the node, and gave it its owner by its
path: a second walk and a third change, and a change that counted as
one of a directory's bits (no walk's answer said the name was a file),
so each file a user other than 0 made there had every checked walk on
the machine ask each directory of its path once again. Confirmed by a
host test before anything was changed: the count went up by one for a
file made as user 1000 through the overlay (`overlay_test.zig`, "a
file made with its mode and owner through the overlay"). Now the
overlay hands the mode and owner on to its top (`vfs.Fs.create_as`:
one change of myfs), the filesystem in memory sets them under the hold
of its lock that makes the file, and where a filesystem cannot (FAT32,
`/dev`) the VFS gives both through the node (`vfs.madeAs`). The count
stays where it was (host tests for the overlay and for a filesystem
that makes a file with neither, a kernel case for `/tmp`).
Directories, links, FIFOs, device nodes and sockets' names were never
made that way: each is made with its owner in the one call.

Measured as the directory a name is made in was (above: the local
build of `bench.zig` that runs each storage benchmark as user 0 and
with `setfsuid(1000)` in turn, twice a boot), the tree before
(1db1680) and the change built beside each other, six boots of each
taken in turn (`run.sh --myos-only`, 4 CPUs under KVM, pinned to the
machine's cores 8 to 11, since another measurement had cores 0 to 3:
the figures are not to be compared with the table above; load 4.7 to
6.5). Median ns of the twelve medians, with the lowest and highest:

| Benchmark | Copies | User | Before | After | Change |
|---|---|---|---|---|---|
| `overlay_create` | 1 | 0 | 3977 (3918–4332) | 3748 (3708–3859) | -5.8% |
| `overlay_create` | 1 | 1000 | 6406 (6287–6800) | 3753 (3702–3816) | -41.4% |
| `overlay_create` | 2 | 0 | 11296 (10591–11643) | 10443 (9932–11091) | -7.6% |
| `overlay_create` | 2 | 1000 | 15116 (14803–15546) | 10675 (10492–11078) | -29.4% |
| `overlay_create` | 4 | 0 | 29040 (28452–30222) | 27571 (26989–28614) | -5.1% |
| `overlay_create` | 4 | 1000 | 40226 (39391–41870) | 31333 (30506–32090) | -22.1% |
| `native_create` | 1 | 0 | 3578 (3521–3615) | 3566 (3522–3711) | -0.3% |
| `native_create` | 1 | 1000 | 3592 (3509–3641) | 3585 (3540–3711) | -0.2% |
| `native_create` | 2 | 0 | 9619 (9178–10020) | 9618 (9307–10302) | 0.0% |
| `native_create` | 2 | 1000 | 9957 (9720–10218) | 10017 (9773–10333) | +0.6% |
| `native_create` | 4 | 0 | 20991 (20817–21515) | 21061 (20805–21702) | +0.3% |
| `native_create` | 4 | 1000 | 22589 (22343–22811) | 22665 (22397–23317) | +0.3% |
| `native_stat` | 1 | 0 | 349 (345–355) | 350 (345–364) | +0.5% |
| `native_stat` | 1 | 1000 | 410 (406–418) | 410 (407–427) | 0.0% |
| `native_stat` | 2 | 0 | 365 (360–369) | 371 (368–380) | +1.5% |
| `native_stat` | 2 | 1000 | 426 (421–441) | 433 (430–440) | +1.6% |
| `native_stat` | 4 | 0 | 391 (387–395) | 394 (391–407) | +1.0% |
| `native_stat` | 4 | 1000 | 451 (450–473) | 459 (453–467) | +1.8% |
| `overlay_lookup` | 1 | 0 | 752 (530–987) | 780 (545–1452) | +3.8% |
| `overlay_lookup` | 1 | 1000 | 617 (579–656) | 628 (597–876) | +1.9% |
| `overlay_lookup` | 2 | 0 | 611 (602–634) | 627 (615–860) | +2.6% |
| `overlay_lookup` | 2 | 1000 | 664 (653–689) | 678 (666–717) | +2.1% |
| `overlay_lookup` | 4 | 0 | 1819 (1803–1866) | 1819 (1801–1871) | 0.0% |
| `overlay_lookup` | 4 | 1000 | 1746 (1716–1786) | 1743 (1716–1790) | -0.2% |

With one copy user 1000 makes a file through the overlay in what user
0 takes, 2650 ns less than before: two changes of myfs and a walk
fewer. User 0 gains too (230 ns): its file's mode was a second change
of myfs, and is now given with the file. With 4 copies user 1000 is
22% faster and still 14% above user 0, about what it is above it in
`native_create` (8%), where nothing of this applies: the copies wait
for one another at myfs's change lock. `native_create` did not move.

`native_stat` and `overlay_lookup` run no instruction of the change
and are 1 to 2.6% slower in this table with 2 copies (`native_stat`
with 4 too), which is more than I would let pass unexplained, so a
third tree was built: the change with the filesystem in memory not
offering its `create_as` (one line; no benchmark here touches a
filesystem in memory, so the three run the same instructions for
these two). Six boots of each of the three in turn, these two
benchmarks alone, medians: `native_stat` as user 0 with 1, 2 and 4
copies 347, 360, 383 before, 348, 365, 387 after and 354, 370, 393 for
the third tree; as user 1000 407, 421, 443, then 410, 424, 447 and
411, 425, 448; `overlay_lookup` with 2 copies 605 and 655 (user 0,
user 1000) before, 615 and 667 after, 607 and 659 for the third. Two
builds that differ in a line neither benchmark comes to are as far
apart (1.7% in `native_stat` as user 0 with one copy: 348, from 345
to 351, and 354, from 350 to 359) as the change is from the tree before: it
is where the code lies, not what it does. (`overlay_lookup` with one
copy has two values a boot, near 530 and near 950 as user 0, in every
tree: its median says which of them a boot had more of.)

Stack, Debug frames against the tree before: `vfs.createAs` 128 bytes
less (576 to 448: the file's node is kept as the one value it is
returned as), `vfs.madeAs` 32 less; a file made through the overlay
now goes by `overlay.createAs` (240, where `overlay.create` is 224),
`subtree.createAs` (192 for 176) and myfs's `createAs` (144 for 96),
80 bytes more: the frames under myfs while it makes a file through
the overlay's tree are 48 bytes fewer than before. The filesystem in
memory's `create` is 32 more (464 to 496; nothing is under it but its
own table) and its `createAs` 528, under a `vfs.createAs` 128 smaller.
The in-kernel suite's peaks are unchanged (11320, 11896 while
growing); the highest of the boots that install Debian is 11280 (the
tree before gave 11584 in its own run, above; I did not run it again).

The directory a `..` from a held one leads to, searched by what its
entry in the cache of names keeps (2026-12-14;
[decisions](decisions.md#storage)). A path that leaves a working
directory or a descriptor's by `..` starts at the directory above, by
its handle, and a checked walk asked the filesystem for that
directory's bits every time: it came to it by no name, so nothing kept
them. It now looks in the entry the directory has under the one above
it, and keeps there what it asks: counted in a host test, user 2's
second `stat("../x")` asks no filesystem, and a `chmod` of the
directory is asked for once more and seen (`walk_test.zig`, "the
directory a `..` from a held one leads to"). User 0's walk is not
checked and reads nothing.

`tools/bench` has `stat_up` for it (`stat("../x")` from an open
directory of the tree `tree_walk` walks). Measured with the local
build of `bench.zig` described above (each storage benchmark as user 0
and with `setfsuid(1000)` in turn, twice a boot): the tree before
(1db1680) and the change, built beside each other, five boots of each
taken in turn (`run.sh --myos-only`, the whole set, 4 CPUs under KVM
on cores of their own; other work on the machine's other cores, load
2.6 to 4.5). Median ns of the ten medians, with the lowest and highest:

| Benchmark | Copies | User | Before | After | Change |
|---|---|---|---|---|---|
| `erofs_stat_up` | 1 | 0 | 422 (419–428) | 416 (411–422) | -1.5% |
| `erofs_stat_up` | 1 | 1000 | 490 (488–494) | 485 (484–491) | -1.1% |
| `native_lookup` | 1 | 0 | 381 (378–387) | 385 (382–389) | +1.0% |
| `native_lookup` | 2 | 0 | 375 (374–380) | 380 (377–381) | +1.3% |
| `native_lookup` | 4 | 0 | 387 (386–392) | 391 (390–392) | +1.1% |
| `native_lookup` | 1 | 1000 | 440 (438–443) | 441 (439–443) | +0.3% |
| `native_lookup` | 2 | 1000 | 435 (434–439) | 436 (435–439) | +0.4% |
| `native_lookup` | 4 | 1000 | 448 (446–452) | 449 (447–450) | +0.3% |
| `native_stat` | 1 | 0 | 348 (345–358) | 355 (352–359) | +1.9% |
| `native_stat` | 2 | 0 | 367 (365–375) | 369 (367–372) | +0.7% |
| `native_stat` | 4 | 0 | 394 (390–398) | 397 (393–399) | +0.7% |
| `native_stat` | 1 | 1000 | 408 (406–416) | 416 (412–421) | +2.1% |
| `native_stat` | 2 | 1000 | 427 (422–431) | 428 (426–431) | +0.4% |
| `native_stat` | 4 | 1000 | 454 (450–458) | 457 (452–458) | +0.8% |
| `native_stat_up` | 1 | 0 | 290 (287–292) | 288 (286–290) | -0.6% |
| `native_stat_up` | 1 | 1000 | 348 (346–350) | 319 (318–321) | -8.4% |
| `native_tree_walk` | 1 | 0 | 409 (406–412) | 408 (404–412) | -0.4% |
| `native_tree_walk` | 1 | 1000 | 429 (427–432) | 428 (426–431) | -0.3% |
| `overlay_lookup` | 1 | 0 | 765 (534–992) | 757 (543–971) | -1.1% |
| `overlay_lookup` | 2 | 0 | 618 (617–622) | 620 (617–626) | +0.3% |
| `overlay_lookup` | 4 | 0 | 1839 (1822–1851) | 1839 (1823–1880) | -0.0% |
| `overlay_lookup` | 1 | 1000 | 630 (587–677) | 619 (591–652) | -1.7% |
| `overlay_lookup` | 2 | 1000 | 670 (669–674) | 667 (666–675) | -0.5% |
| `overlay_lookup` | 4 | 1000 | 1771 (1755–1798) | 1768 (1751–1812) | -0.2% |
| `overlay_stat` | 1 | 0 | 365 (363–390) | 369 (365–375) | +0.9% |
| `overlay_stat` | 2 | 0 | 387 (384–391) | 385 (383–389) | -0.5% |
| `overlay_stat` | 4 | 0 | 415 (410–420) | 414 (410–417) | -0.3% |
| `overlay_stat` | 1 | 1000 | 428 (424–450) | 433 (431–436) | +1.1% |
| `overlay_stat` | 2 | 1000 | 446 (442–449) | 449 (442–450) | +0.7% |
| `overlay_stat` | 4 | 1000 | 473 (471–478) | 476 (475–480) | +0.7% |
| `overlay_tree_walk` | 1 | 0 | 493 (488–499) | 495 (491–504) | +0.3% |
| `overlay_tree_walk` | 1 | 1000 | 527 (524–531) | 529 (527–533) | +0.3% |
| `vfat_stat_up` | 1 | 0 | 399 (396–401) | 404 (400–406) | +1.2% |
| `vfat_stat_up` | 1 | 1000 | 515 (513–518) | 439 (436–442) | -14.8% |

As user 1000 a `stat("../x")` on myfs is 29 ns sooner (the asking by
the handle, less the look in the cache that replaces it) and on FAT32
76 ns; user 0's is where it was. On EROFS nothing is gained: a
directory of an EROFS volume mounted alone is not in the tree of held
directories, so `..` from it is walked from the root, by names
(FS-158). The overlay's lines and `tree_walk` did not move.

`native_stat` and `native_lookup` are 1 to 2% slower in this build
(`native_stat` with one copy 7 ns, as either user, the two sets of ten
medians overlapping at their ends only), and I have not found a cause
in what they run. Their paths begin with a slash: such a walk
has no start at a held directory and, as user 0, searches nothing, so
none of the lines changed is on its way. Of the functions it goes
through, the release kernels differ in `walkGiven` alone, by one byte
(the length of a start read as 32 bits, where a `..` is taken). The
rest of the kernel lies 448 bytes further on. A third tree, the change
with one instruction more that leaves the new look unused (the id the
entry is under made 0 in `Above.of`), so that every walk does what it
did before, was booted in turn with the two, four boots each, these
benchmarks alone (median ns of the eight medians, before / that tree /
the change): `native_stat` with one copy 347 / 351 / 354 as user 0 and
407 / 410 / 416 as user 1000, with 4 copies 383 / 385 / 388 and 440 /
440 / 448; `native_lookup` with one copy 374 / 378 / 381 and 431 / 433
/ 438; `native_stat_up` 298 / 303 / 299 as user 0 and 361 / 366 / 331
as user 1000. A build that runs what the tree before runs is so 1%
slower than it on these lines and 2% on `stat_up`, and the change
another 1% on the first and 1% faster on the second as user 0: two
builds that differ by one instruction neither benchmark comes to are
as far apart as the change is from either. That is the size of what
was measured for where the code lies when the directory a name is
made in was done (above: 2% the other way, on the same lines), and I
cannot tell the 7 ns from it; nor can I show that it is nothing else.

Stack, Debug frames against the tree before: `walk`, `walkGiven`,
`Walker.next`, `GivenWalker.next`, `Walk.stepIn`, `searchable`,
`Walker.startAt` and `Walk.beginFrom` are as they were, and `Walk`,
`Walked` and `From` did not grow (`From` is 56 bytes, checked when the
kernel is built). `cellSays` is 64 bytes more (192 to 256) and
`keepAttrs` 48 (408 to 456), and the new look, `aboveWords`, is 512:
`searchable` calls them before and after it asks a filesystem, never
under one. `Above.of` (544 to 656), `From.of` (48 to 96) and
`Path.heldGiven` (1360 to 1376) have returned before the walk begins.
The in-kernel suite's peaks are unchanged (11320, 11896 while
growing); the highest of the boots that install Debian is 11280.

A walk that starts at a held directory has nothing of the directory's
object but values (2026-12-14; [decisions](decisions.md#storage)). The
walk's start had a pointer to the cell in the object that keeps the
directory's permission bits, and a path is walked after its caller let
the directory go: a thread that changed the working directory or
closed the descriptor beside the walk freed the object under it. A
host test shows it with an allocator that keeps the freed object as it
is and puts words in its cell: the tree before lets user 2 into a
directory of mode 0700 by what the freed memory says, and writes what
it asked to the freed object (`walk_test.zig`, "a walk by the text
reads and writes nothing of the object it started from"). The start
now has the cell's two words, read while the caller has the object,
and what a walk asked is written to the cell by the caller when the
walk is over, with the directory taken again, if what it then has is
an object of the same directory.

It is reached from ring 3: `/test/perms` has one thread change the
working directory among three directories, and open and close them in
turn at one descriptor, while three threads that are user 1000 ask for
a name that is in the one of the three they may not search, from the
working directory and from the descriptor (3000 rounds a run of the
program, which the suite runs seven times). On the tree before, of
three runs of the in-kernel suite under KVM one passed, one ended in
the heap's panic (`freed memory at ... was written to (0x4 at offset
64 of a 384-byte block)`: the walk keeping what it asked in a freed
object) and one with user 1000 finding the name (the bits of another
directory, read from memory that was the closed one's object). With
the change three runs passed.

`tools/bench` has `stat_cwd` for it: no line measured a path from the
working directory (`tree_walk`'s names go by the directory's object,
which the open file holds, and `stat_up` starts at the directory
above, which has no cell). Measured with the local build of `bench.zig`
described above (user 0 and `setfsuid(1000)` in turn, twice a boot):
the tree before (9773207) and the change, built beside each other,
eight boots of each taken in turn (`run.sh --myos-only`, these
benchmarks alone, 4 CPUs under KVM on cores of their own; other work
on the machine's other cores, load 2 to 3). Median ns of the sixteen
medians, with the lowest and highest:

| Benchmark | Copies | User | Before | After | Change |
|---|---|---|---|---|---|
| `erofs_stat_cwd` | 1 | 0 | 275 (274–276) | 278 (276–279) | +0.9% |
| `erofs_stat_cwd` | 2 | 0 | 305 (302–306) | 310 (308–314) | +1.5% |
| `erofs_stat_cwd` | 4 | 0 | 553 (470–723) | 592 (496–724) | +6.9% |
| `erofs_stat_cwd` | 1 | 1000 | 294 (293–296) | 290 (289–292) | -1.5% |
| `erofs_stat_cwd` | 2 | 1000 | 323 (321–326) | 321 (319–325) | -0.5% |
| `erofs_stat_cwd` | 4 | 1000 | 477 (433–531) | 530 (471–686) | +11.1% |
| `native_lookup` | 1 | 0 | 382 (377–392) | 381 (375–385) | -0.1% |
| `native_lookup` | 4 | 0 | 388 (387–390) | 388 (386–389) | -0.2% |
| `native_lookup` | 1 | 1000 | 437 (435–439) | 434 (431–438) | -0.7% |
| `native_lookup` | 4 | 1000 | 446 (445–448) | 443 (441–445) | -0.8% |
| `native_stat` | 1 | 0 | 351 (348–356) | 353 (351–356) | +0.5% |
| `native_stat` | 4 | 0 | 388 (383–393) | 391 (385–394) | +0.7% |
| `native_stat` | 1 | 1000 | 409 (406–414) | 410 (408–414) | +0.2% |
| `native_stat` | 4 | 1000 | 448 (443–449) | 445 (443–448) | -0.6% |
| `native_stat_cwd` | 1 | 0 | 250 (249–252) | 261 (258–263) | +4.5% |
| `native_stat_cwd` | 2 | 0 | 272 (270–276) | 284 (282–285) | +4.6% |
| `native_stat_cwd` | 4 | 0 | 316 (315–319) | 325 (324–326) | +2.8% |
| `native_stat_cwd` | 1 | 1000 | 270 (269–273) | 274 (270–276) | +1.7% |
| `native_stat_cwd` | 2 | 1000 | 293 (291–295) | 299 (294–301) | +2.2% |
| `native_stat_cwd` | 4 | 1000 | 331 (330–334) | 334 (333–336) | +0.8% |
| `native_stat_up` | 1 | 0 | 288 (287–291) | 300 (297–309) | +4.2% |
| `native_stat_up` | 1 | 1000 | 320 (319–323) | 332 (328–341) | +3.7% |
| `native_tree_walk` | 1 | 0 | 333 (330–338) | 330 (326–333) | -1.1% |
| `native_tree_walk` | 1 | 1000 | 373 (369–376) | 370 (367–374) | -1.0% |
| `overlay_stat_cwd` | 1 | 0 | 282 (277–284) | 285 (282–287) | +1.0% |
| `overlay_stat_cwd` | 2 | 0 | 312 (309–315) | 316 (313–320) | +1.5% |
| `overlay_stat_cwd` | 4 | 0 | 495 (470–540) | 544 (497–582) | +10.0% |
| `overlay_stat_cwd` | 1 | 1000 | 302 (294–303) | 297 (295–299) | -1.6% |
| `overlay_stat_cwd` | 2 | 1000 | 329 (328–334) | 330 (326–332) | +0.3% |
| `overlay_stat_cwd` | 4 | 1000 | 454 (435–484) | 489 (454–548) | +7.6% |
| `overlay_tree_walk` | 1 | 0 | 424 (421–430) | 424 (422–429) | -0.2% |
| `overlay_tree_walk` | 1 | 1000 | 489 (486–495) | 488 (486–491) | -0.1% |
| `vfat_stat_cwd` | 1 | 0 | 430 (428–432) | 433 (430–435) | +0.8% |
| `vfat_stat_cwd` | 2 | 0 | 849 (804–959) | 838 (744–905) | -1.3% |
| `vfat_stat_cwd` | 4 | 0 | 5326 (5230–5354) | 5341 (5278–5411) | +0.3% |
| `vfat_stat_cwd` | 1 | 1000 | 448 (446–452) | 454 (452–456) | +1.3% |
| `vfat_stat_cwd` | 2 | 1000 | 820 (754–917) | 774 (696–886) | -5.6% |
| `vfat_stat_cwd` | 4 | 1000 | 5329 (5260–5399) | 5341 (5287–5384) | +0.2% |

A `stat` from the working directory on EROFS and through the overlay
is where it was with one and two copies (3 to 5 ns slower as user 0,
between 5 ns sooner and 1 slower as user 1000: what the boots differ by); with
four copies their boots spread by a half in both trees (470 to 724)
and say nothing. On myfs it is 11 ns slower as user 0 with one and two
copies and 9 with four, 3 to 6 as user 1000, and `native_stat_up` 12.
The three run the same instructions of the VFS and the system call
layer for such a path, and only the one moved, so I take it for where
the code lies, which these lines have shown twice before (above); I
cannot show that it is nothing else. A third tree, the change with the
cell left unread (as user 0 it runs what the change runs, less four
loads), booted in turn with the two, six boots: `native_stat_cwd` 251
/ 262 / 262 with one copy (before / the change / that tree), 273 / 285
/ 285 with two, 316 / 324 / 324 with four, `native_stat_up` 288 / 300
/ 299, `erofs_stat_cwd` 275 / 276 / 272. That tree as user 1000 is
what the cell is worth: 270 → 328 on myfs, 295 → 582 on EROFS, 302 →
459 through the overlay, and 332 → 734 on myfs with four copies.

The first fix I measured held the directory for the walk instead (a
count up in the object while the path is made, down when the walk is
over). The same eight boots a tree: `native_stat_cwd` as user 0 251 →
266 with one copy, 272 → 305 with two and 317 → 396 with four (as
user 1000 273 → 279, 295 → 317, 333 → 390); `erofs_stat_cwd` 306 →
338 and `overlay_stat_cwd` 313 → 345 with two. One thread pays a few
ns; with more, every path from that directory writes one line, and
so would every process that has the directory as its working
directory after a `fork`, which until now wrote nothing they share.
Holding only for a caller whose walk is checked was no better (five
boots: 260 → 268 as user 0, who then holds nothing, and 280 → 288 as
user 1000; holding always, in the same boots, 263 and 280): asking
whether the caller is checked costs what the count does. The other way
without a pointer, the directory's own entry in the cache of names as
for `..`, measured for the walk by the text alone (five boots):
`native_stat_cwd` as user 1000 280 → 297, a look in the cache for
every relative path, user 0 as before; and a directory the tree of
held directories does not know keeps nothing at all
(`erofs_stat_cwd` as user 1000 299 → 576, FS-158).

Stack, Debug frames against the tree before: `From` is 56 bytes still
(checked when the kernel is built), and `Walk`, `Walked` and the system
call layer's `Walking` are as they were; so is every frame under a
walk (`walk`, `walkGiven`, `Walker.next`, `GivenWalker.next`,
`searchable`, `Path.fromWalk`, `fromWalkInto`, `Walking.walk`,
`walkGiven`, `Path.heldGiven`, `fromHeld`). `cellSays` is 48 bytes
more (256 to 304) and `keepAttrs` 16 less (456 to 440), both called
by `searchable` before and after it asks a filesystem, never under
one; `From.of` 32 more (96 to 128), returned before the walk begins.
New: `atHeld` 88, `From.words` 48, `Cell.raw` 208, and after the walk
`Walking.over` 16, `Walking.keepStart` 144 and `From.keep` 80. The
in-kernel suite's peaks are unchanged (11320, 11896 while growing).

The filesystems the kernel makes up (`/proc`, `/sys`, `/dev/pts`) with
handles that last, a name found by the directory's handle, and `/dev`
asked by handle as `/tmp` is (2026-12-13). Measured against a6413cd,
the two trees run in turn, one copy, ns (medians): `native_tree_walk`
397.8, 397.8 → 395.9, 397.4; `erofs_tree_walk` 425.5, 425.8 → 421.7,
420.0; `overlay_tree_walk` 475.6, 476.8 → 473.8, 468.8;
`native_lookup` 396.0 → 387.7 (no change beyond the runs' spread: none
of these walks goes through those filesystems; `getdents64` asks one
more thing of a held directory only where its id is its mount's,
`vfs.heldLost`). No benchmark walks `/proc` or `/sys`. A first
`native_lookup` run of the before tree gave 1835, with other work on
the machine; it is left out.

No filesystem is given a path to change any more: FAT32 numbers its
directories and is asked by a directory's number and a name, and the
overlay keeps the path of each directory a lower layer has a part of
by its handle (2026-12-14). Measured against the tree before (77da76a,
with the overlay's changes by handle in directories of the state alone
and the directories' kept modes), the two trees
run in turn, one boot each (`run.sh --cpus 4 --only <name>
--myos-only`), both from a tmpfs, median ns, before → after, with the
copies (1, 2, 4) where there are, two runs each (a third of FAT32's,
one of whose after runs was slower in everything, `vfat_stat` too):
`vfat_tree_walk` 847 → 702 (−17%), `vfat_tree_walk_cold` 2850 → 1226
(−57%: a walk asks FAT32 a name at a time in the directory it found,
not the whole path from the root); `vfat_lookup` 898, 1550, 5670 →
734, 1533, 5780; `vfat_lookup_cold` 3430 → 2785; `vfat_create` 14300,
39100, 100000 → 12920, 36550, 94670; `vfat_unlink` 5700, 14550, 36700
→ 4030, 10820, 30000 (−29%, −26%, −18%); `vfat_stat` as it was (507,
1200, 5280 → 506, 1250, 5030). The overlay: `overlay_create` 5520,
12530, 32260 → 5310, 11850, 31590; `overlay_unlink` 2600, 5560, 14010
→ 2485, 5290, 12980; `overlay_link` 4100, 7410, 14160 → 3800, 6330,
12700 (−7%, −15%, −10%); `overlay_rename` 4880, 9310, 16970 → 4720,
8560, 15890 (−3%, −8%, −6%: a change in a merged directory finds its
path kept by the directory's handle, with no layer walked from the
root); `overlay_lookup` 940, 639, 1819 → 935, 640, 1824;
`overlay_tree_walk` 506 → 491; `overlay_stat` 370, 384, 411 → 358,
376, 408; `overlay_ls_bin` 422, 439, 466 → 403, 428, 456,
`overlay_ls_lib` 583, 610, 676 → 563, 591, 664. Paths that go through
neither are where they were (one run each): `native_tree_walk` 414.5
→ 411.9, `native_lookup` 390.0 → 394.6, `native_create` 3943 → 3956,
`native_unlink` 1949 → 1975, `native_rename` 3236 → 3296. The trees
are only compared from the same filesystem: the benchmark's disk image
is a file in `zig-out/bench`, and each flush of the guest's disk is an
`fdatasync` of it (0.75 ms a flush from btrfs against 0.2 ms from a
tmpfs, counted in the guest), which made `vfat_unlink` from a tree on
btrfs twice as slow in a first set of runs.

A `stat` and an `open` for reading of plain names given from a
directory's descriptor go by the directory's object, with no path
made, where its filesystem says a file by its handle and no mount
lies below; and the overlay keeps a read-only layer's open file by
the directory it was found in and its name
(2026-12-14; [decisions](decisions.md)). Measured against the tree
before (9729d97), the trees run in turn, one boot each (`run.sh
--cpus 4 --only <name> --myos-only`), from the same disk, three
rounds, median ns, before → after, each the three boots' range, of
one copy where nothing else is said. `native_tree_walk` 401–405 →
334–336 (−17%), `overlay_tree_walk` 476 → 419–420 (−12%): the walk's
`fstatat` and `openat` from each directory's descriptor copy no
directory's text and ask no filesystem for a name.
`native_tree_walk_cold` 1452–1460 → 1464–1472 (a first walk has its
names in no cache, so the object is tried once in a while and the
text walked after).

A call that names no directory runs nothing of it but one compare of
the descriptor argument in the system call. A `stat` of a whole path:
`native_stat` 346–353, 359–367, 384–391 (1, 2, 4 copies) → 353–364,
365–380, 391–402; `overlay_stat` 354–368, 371–376, 394–403 →
365–376, 377–390, 399–415; `vfat_stat` 509–518 → 497–510. One boot
of the three after was 10 ns slower in every one of them, the other
two are within 3 ns of the boots before: a boot's own spread is as
large as what is looked for. An `open` of a whole path:
`native_lookup` 380–396, 371–376, 385 → 387–389, 380–382, 393–394
(the same with one copy, 2% slower with two and four, which I have
not found the reason of: FS-150); `overlay_lookup` 940–949 → 935–952,
`vfat_lookup` 708–712 → 703–706, `erofs_lookup` 821–835 → 819–826. A
tree walk on a filesystem that is not walked by the object pays for
the try that is not made (a hint read for each call from the
directory's descriptor): `vfat_tree_walk` 668–674 → 675–686 (+1.5%),
`erofs_tree_walk` 426–430 → 447–448 (+4.5%), until those are walked
so (FS-136).

The overlay's part alone, on the same base and in the same rounds:
`native_stat` 351–356, 370–373, 392–396; `overlay_stat` 366–368,
377–381, 400–403; `native_lookup` 378–384, 373–376, 385–386;
`overlay_lookup` 943–956; `native_tree_walk` 410–413,
`overlay_tree_walk` 484 (two rounds: the third was disturbed).

`O_PATH` (2026-12-14): an `open` asks one more thing before anything
else, whether the flag is there, and a descriptor is looked at once
more where it is taken from the table (whether it is of a name only).
Measured against the tree before (7391af4), the trees run in turn, one
boot each (`run.sh --myos-only --only native_`, 4 CPUs under KVM,
pinned), three rounds, median ns, before → after, each the three
boots' range, 1, 2 and 4 copies: `native_lookup` (an `open` and a
`close` of a whole path) 392–435, 389–397, 424–548 → 386–391,
381–383, 414–503; `native_stat` 357–374, 381–392, 439–456 → 350–357,
373–375, 430–438; `native_create` (an `open` that makes a file, a
`write`, a `close`) 5171–5367 → 5078–5237 with one copy;
`native_tree_walk` 332–407 → 330–334; `native_stat_up` 302–384 →
309–310. The first boot before was disturbed (its `native_tree_walk`
407 and `native_stat_up` 384, the two others 332–333 and 302–303); no
call is slower by more than a boot differs from the next.

What was tried before this form, on the tree before that one
(55cc7b9): the try made before every path, with a word kept a CPU
that said whether the process's last path with no directory named was
from the working directory, cost a `stat` from the root 4% to 8%
(`native_stat` 344–355 → 365–376), wherever it was asked (in `statAt`
before its walk, inlined there, in the system call, or with the hints
kept in `Thread`, which was worst: 375–385); and a read-only layer's
file given with its directory through `lookupFile`, `foundBy` and
`nodeByHandle`, the chain a `stat` goes through, cost a `stat` 2% to
3% though no `stat` of a file on myfs runs it. Both are out of that
path now: the first by the system call's compare, the second in
`fileWalked` (`nodeWalked`), which only an `open` comes to.

## Project layout

| Path | Contents |
| --- | --- |
| `src/main.zig` | Kernel entry (`kmain`), boot order, `print`/`log`/panic handling |
| `src/abi/linux.zig` | The user/kernel ABI (Linux's syscall numbers, error values and flags), imported by the kernel and by user programs (see [syscalls](syscalls.md)) |
| `src/arch/x86_64/` | GDT/TSS with the double-fault, NMI, debug and machine-check emergency stacks, IDT and interrupt entry, APIC, paging (`vmm`), context switch, syscall entry and the `sysretq`/`iretq` choice (`syscall`, `sysret`), per-CPU data behind the GS base (`percpu`), starting the other CPUs (`smp`), requests between CPUs (`ipi`), x87/SSE/AVX state (`fpu`), fault-tolerant user copies and UMIP/SMEP/SMAP (`usercopy`), speculation guards (`nospec`), the Meltdown check (`meltdown`), port I/O |
| `src/boot/limine.zig` | Limine boot protocol requests and responses |
| `src/drivers/` | Serial, PS/2 keyboard, HPET, the RTC, PCI with MSI-X and the registry that binds drivers to the devices found, the driver interface (`driver.zig`) the e1000e is written against, NVMe (`nvme`, its commands `nvme_cmd`, and the block device `nvme_block`), virtio-net, the e1000e (and `e1000e_bin`, the entry point the kernel loads
it from as a binary of its own), USB (`xhci`, `hid`) |
| `src/firmware/acpi.zig` | ACPI table discovery and MADT parsing |
| `src/kernel/` | Physical memory (`pmm`, `page_bitmap`), heap, guarded kernel stacks (`kstack`), user memory (`vm_regions`, `user_memory`), threads and the scheduler, processes and their limits, signals, futexes, the random-number generator, ELF loading (`elf_image`, `elf`, `elf_reloc`) and loading a driver that is
a binary of its own (`driver_load`), the system calls (`syscall`, `uaccess`), the VFS, `/proc` (`procfs`), pipes, epoll and readiness, sockets (`socket`, `unix`, `netlink`), views and the network grant (`view`, `viewids`, `netgrant`), the page cache (`pagecache_core`, `pagecache`, `filemap`), the terminal, the vDSO's data (`vdso`), counters and the profiler (`stats`, `profile`) |
| `src/kernel/block/` | The block layer: devices and their registry, GPT partitions, nodes in `/dev`, a disk in memory, the recorder of writes for the crash replay |
| `src/kernel/net/` | The network stack (`stack`), TCP (`tcp`), packets, DHCP, fragment reassembly, route netlink's messages |
| `src/kernel/sync/` | Spinlocks, wait queues, mutexes and the timer queue; `src/kernel/timer.zig` drives the timers and provides sleep |
| `src/kernel/fs/` | Filesystems: `tarfs` (the initrd), `tmpfs` on `ramfs` (`/tmp`), FAT32 (`fat32`, mounted by `fatfs`), EROFS (`erofs`, `erofsfs`), myfs (`myfs/`, mounted by `myfsfs`), what volumes on disks share (`blockfs`), the system on a disk (`sysdisk`), the state laid over it (`overlay`) |
| `src/vdso/` | The vDSO image every process maps |
| `src/kernel/debug/` | Assertions, small-buffer panic formatting, backtraces, ELF symbol lookup, log formatting |
| `src/assets/` | Console font (fetched, not committed) |
| `app/` | The system's programs, in Zig with the standard library: `bin/<name>.zig` (the shell, `init`, the commands), `util.zig` (system calls and helpers they share), `sh_words.zig` (the shell's parsing), `env_file.zig` (`/etc/environment` as `init` reads it), `untar.zig` (the tar archive `seed` unpacks), `deb.zig` (Debian's packages and the list of them `userland` fetches) and `http_get.zig` (its HTTP client), tested on the host; `userlands/debian.list`, that list |
| `tests/host/` | Host unit tests |
| `tests/kernel/` | In-kernel test suite, its kernel-side helpers, the crash scenarios and the QEMU fw_cfg reader |
| `tests/user/` | Ring 3 test programs, packaged as `/test/<name>` in the test initrd; their small runtime `lib.zig` (system calls, no standard library) and `linker.ld` |
| `tests/support/` | QEMU exit device helper for the test kernel |
| `tests/models/` | Models of the blocking protocols, checked in every order of their steps (see [testing](testing.md#model-checks)) |
| `tools/` | Tools that are not part of the OS. `tools/modelcheck/` is the model checker; `tools/syscall-survey/` measures which system calls a Linux program needs (`docs/linux-programs.md`); `tools/bench/` compares speed with Linux; `tools/mkgpt/` writes a GPT; `tools/mkfat/` and `tools/mkerofs/` make FAT32 and EROFS volumes; `tools/mkfs-myfs/` and `tools/fsck-myfs/` make and check [myfs](filesystem.md) volumes; `tools/crash-replay/` replays a recorded run at every crash point; `tools/net-peer/` is the host's end of the network tests (and, with `--serve`, the "userland" scenario's copy of an archive); `tools/seed/` makes the seed (CI only) and pins it; `tools/archive/` makes the archive CI's `apt` installs from (CI only) and pins it; `tools/userland-list/` makes the list of packages `userland install debian` fetches, and the archive's; `tools/seed-debs/` makes the seed's packages into `.deb` files again, for the "userland" scenario to serve; `tools/screen-check/` holds QEMU's picture of the screen to libdrm's `modetest` patterns, for the "modetest" scenario |
| `scripts/` | Build, run, test, release, CI install scripts and the GDB setup |
| `VERSION` | `<major>.<minor>` of the next release (see [releases](#releases)) |
| `linker.ld`, `limine.conf` | Kernel link layout (a position-independent executable linked at 0xffffffff80000000) and boot menu, which turns on KASLR |
| `.github/workflows/ci.yml`, `.github/actions/tools/` | CI, and the keys of its tool caches (see [testing](testing.md#ci)) |
| `.github/workflows/seed.yml` | The workflow that makes the seed and keeps it as an artifact for CI ([below](#the-seed-debians-first-tree)) |

How the parts work together, the boot order and the layout of the address
space are in [architecture](architecture.md).

## Making changes

### Adding a user program

The system's programs are written in Zig, as ordinary Linux programs with
Zig's standard library (no C, and no other language: what cannot be Zig
for some reason is a shell script).

1. Create `app/bin/<name>.zig` with `pub fn main(init: std.process.Init.Minimal) u8`
   (see `app/bin/cat.zig`); `app/util.zig` has the system calls and the
   small helpers the commands share.
2. Add its name to the list in `build.zig` (next to `"cat"`). It is built
   for `x86_64-linux`, stripped, and installed as `zig-out/bin/bin-<name>`;
   `scripts/build.sh` puts every `bin-*` at `/usr/bin/<name>`.

A test program (`/test/<name>`, in the test image only) is
`tests/user/<name>.zig` with MyOS's own small runtime (`tests/user/lib.zig`): see
`tests/user/hello.zig`, and add its name to the test programs' list in
`build.zig`.

### A driver that is a binary of its own

The e1000e is the first driver shipped this way: `drivers/e1000e_bin.zig`
wraps it, `scripts/build.sh` builds it and the kernel loads it in
`kernel/driver_load.zig` before the root is mounted. To build one:

1. Write the driver against the driver interface (`drivers/driver.zig`) --
   reach nothing of the kernel but the interface -- with a single
   `callconv(.c)` entry point taking the interface, the matched device and
   the machine.
2. Export a descriptor in `.myos_driver` (`driver.Descriptor`, built with
   `driver.descriptor` from the driver's `Match`). The kernel reads it to
   check the interface version and find the card, before calling the entry
   point.
3. Build it position-independent with a single entry point, and keep the
   descriptor with `-rdynamic` -- the linker the build step uses does not
   offer it, so `scripts/build.sh` builds the driver rather than `zig
   build`:

   ```bash
   zig build-exe <src>.zig -fPIE -fPIC -fentry=<entry> -rdynamic \
       -O ReleaseSmall -target x86_64-freestanding-none \
       -femit-bin=initrd/drivers/<name>.elf
   ```

4. Load it with `driver_load.load` and register the match it returns with
   the PCI core (`main.zig`).

The kernel maps the image into a window of its own under the kernel image's
W^X rules, applies its `R_X86_64_RELATIVE` relocations and calls the entry
point; nothing is resolved by name, so the driver must not need a symbol
resolved by name or a copy relocation. The relocation code (`elf_reloc.zig`)
has no kernel dependencies and is tested on the host.

### Waiting, locking and time in kernel code

- **Short critical section, or data an interrupt handler touches:** a
  `SpinLock` (`sync/spinlock.zig`). `acquire` turns interrupts off and
  returns what `release` needs to restore them. Never block while holding
  one. Give it the rank of what it protects (`sync/lock_order.zig`); locks
  are taken in the order of their ranks, and the kernel panics when they
  are not ([locking](locking.md)).
- **Waiting for something to happen:** a `WaitQueue` (`sync/wait_queue.zig`)
  that belongs to the thing waited for, and a spinlock that protects both.
  Holding the lock, the waiter runs `while (!condition) queue.wait(&lock);`
  and the other side, holding it too, sets the condition and calls
  `wakeOne` or `wakeAll`. `waitTimeout` gives up after a number of ticks.
- **A longer section that may block:** a `Mutex` (`sync/mutex.zig`); one
  that many readers may hold at once and a writer alone, an `RwLock`
  (`sync/rwlock.zig`, fair both ways).
- **Later, or after a delay:** `timer.sleepTicks`/`sleepMs` for a thread;
  `timer.add` with a callback (run in the timer interrupt: keep it short)
  for anything else. A timer that lives on a waiting thread's stack must be
  a `timer.WakeTimer`: its callback can be running on another CPU when the
  thread stops waiting.
- **A process someone else started:** `process.spawn` gives the caller a
  reference, which it must hand back with `process.wait` (to get the exit
  status) or `process.release`. The rules for who owns what are at the top
  of `src/kernel/process.zig`; the thread states at the top of
  `src/kernel/thread.zig`.

`thread.block` and `thread.wake` are the mechanism underneath; use a wait
queue instead. Turning interrupts off without a lock protects only what
belongs to the running CPU.

### Adding a syscall

The ABI is Linux's ([syscalls](syscalls.md)), so a new call takes Linux's
number, arguments, result and error values. Only something Linux has no call
for gets a private number.

1. Add the number to `src/abi/linux.zig` (and any error value or flag it
   needs, with Linux's values), an implementation to `src/kernel/syscall.zig`
   and a case in `dispatch`. Never dereference a user pointer: copy the data
   into a kernel buffer with `uaccess.copyFromUser` (or
   `copyStringFromUser` for a path), or out with `uaccess.copyToUser`, and
   return `err(.FAULT)` when they fail with `error.Fault` (with SMAP on, a
   direct access is a kernel page fault). Return a specific error for every
   failure.
2. Add a wrapper to `tests/user/lib.zig`.
3. Describe it in `docs/syscalls.md`, including what differs from Linux.
4. Test it from ring 3: each error in `tests/user/syscalls.zig`, its pointer
   arguments in `tests/user/user_pointers.zig`, and add its number to
   `implemented` in `tests/user/fuzz.zig` (see [testing](testing.md)).

### Releases

Every push to `main` is released automatically by the `release` job in
`.github/workflows/ci.yml`. Changes to code reach `main` through pull
requests, whose checks are the host, build and QEMU jobs ([CI](testing.md#ci)); a change of
documentation alone may be pushed directly, and is released all the same.
Nothing is tagged by hand.

- **Version**: `<major>.<minor>.<patch>`. `<major>.<minor>` is the contents of
  the `VERSION` file; `<patch>` is one more than the highest existing tag
  `v<major>.<minor>.*`, starting at 0 (`scripts/next-version.sh`, tested by
  `scripts/test-next-version.sh`).
- **Automatic part**: the patch number. With `VERSION` at `0.1`, releases are
  `0.1.0`, `0.1.1`, `0.1.2`, ... with no manual step.
- **Bumping the minor or major number**: change the one line in `VERSION`
  (for example from `0.1` to `0.2`) and push it to `main` like any other
  change. That push is released as `0.2.0`, and the patch number counts up
  from there. (`0.1` since 2026-12-01: the first in which stock .NET
  programs run, serve over the network and keep their data. `0.2` since
  2026-12-09: the ISO is MyOS alone and installs it onto a disk, Debian
  is installed from its prompt, and `apt` installs the rest.) Versions below 1.0 are published as pre-releases.
- **Contents**: `myos-<version>.iso` (BIOS and UEFI, built with
  `-Doptimize=ReleaseSafe`), `myos-<version>-kernel.elf` (the same kernel
  with symbols, for backtraces) and `SHA256SUMS`, and no other file
  (`scripts/build.sh` fails if the release's directory holds one). The
  ISO is the one ISO there is: MyOS alone, in the form MyOS is
  installed from
  ([architecture](architecture.md#the-iso-myos-is-installed-from-and-the-installed-disk)),
  24 MiB (25 292 800 bytes, 2026-12-09): the kernel 10.9 MiB, the
  system's image 9.1 MiB, Limine and the drivers the rest. Nothing of
  Debian's is published: not on the ISO (no C library, no package, no
  seed), and not beside it. The seed and the archive are artifacts of the "Seed"
  workflow that only CI's jobs fetch, and the tests' C library
  (`sysroot/`) stays in CI's cache and its test images. The release
  notes say how the ISO is used and list the commits since the previous
  release.
- **Version in the kernel**: `-Dversion=<v>` sets the name in the boot banner
  (`MyOS <v> booting`); ordinary builds say `dev`.
- **Locally**: `scripts/build.sh --release <version>` writes the same files to
  `zig-out/release/`. It rebuilds `zig-out/bin` in ReleaseSafe mode, so run
  `zig build` afterwards to get the Debug binaries back.
  `scripts/test-release.sh` builds one, boots its ISO, installs MyOS
  onto a disk and, with the seed, Debian onto that, to a package `apt`
  installed ([testing](testing.md#ci)).
- Pushes to other branches and pull requests run the tests but never release.
  Re-running the workflow on a commit that already has a version tag does
  nothing.
- **In the order of `main`**: the jobs of different pushes finish in any
  order, so a commit is released only if the newest release's commit is an
  ancestor of it. One that finishes after a newer commit was released is
  skipped: versions always go up along the history, and the release for
  the newer commit contains its changes too.

### The seed, Debian's first tree

The image holds nothing of Debian's, and neither does a release. The
seed is what CI's cases run Debian on: the smallest tree `apt` runs in
(`mmdebstrap`'s `apt` variant: the packages marked Essential, what they
need, and `apt`) of Debian 13 "trixie" for amd64, as a plain tar
archive, which the boot loader puts in memory beside the test image (a
module, `seed.tar`, as the initrd is). That image's command line names
the userland (`userland=debian`) and asks `init` to unpack it
(`-- seed`); MyOS's `seed` then unpacks it at the first boot into the
userland tree `/var/lib/myos/userlands/debian` of an empty state volume,
which the kernel has laid over the root
([architecture](architecture.md#boot)). From then on the tree is dpkg's
and apt's. An image without those words comes to MyOS's own prompt and
unpacks nothing, whatever the boot loader brought.

- **Made** by `tools/seed/make.sh` with `mmdebstrap`, from the archive as
  `snapshot.debian.org` kept it at one moment (20261120T000000Z, as
  the tests' C library, `scripts/fetch-sysroot.sh`), with the times in it clamped to that
  moment, without device nodes (MyOS's `/dev` is the kernel's), without
  `/etc/resolv.conf` and `/etc/hostname` (`mmdebstrap` copies them from
  the machine it runs on: the name server of where the seed was made
  is not the one of where it runs, and the kernel stands in with the
  one the network was told until a real file is made), and
  without manuals, documentation other than the copyright files and
  translations (dpkg's `path-exclude`, kept in the tree, so later
  installs leave them out too). Only the "Seed" workflow
  (`.github/workflows/seed.yml`) runs it, on a pull request that changes
  the script and when started by hand. It is not published: the
  workflow keeps what it made as its run's artifact `seed-<the first 12
  digits of its SHA-256>` (`seed.tar.zst`, compressed for the download,
  `packages.txt` and `SHA256SUMS`) for 90 days, the most GitHub keeps
  one for a public repository, and its summary shows the checksum and
  the packages. The workflow needs no permission but to read the
  repository.
- **Pinned** by its SHA-256 in `tools/seed/seed.sha256`, with its
  packages and their versions in `tools/seed/packages.txt`: both are
  copied from the summary of a run on `main` by a commit. A seed made
  again that differs by a byte changes nothing until that commit.
- **Fetched** by `scripts/fetch-seed.sh` into `zig-out/seed/seed.tar` and
  checked against the pinned checksum: from the newest artifact of that
  name made on `main` that is not expired, with GitHub's `gh` (logged
  in, or `GH_TOKEN` set). In CI the setup job does it (with the job's
  token and `actions: read`) when its cache, keyed on the checksum, does
  not have the seed, and saves it there; the other jobs restore it from
  the cache. `scripts/build.sh --package-test` then makes
  `zig-out/test/os-seed.iso` beside the test image, which the QEMU
  scenario `seed` boots ([testing](testing.md)); without a seed there is
  no such image and the scenario is skipped (a failure with
  `MYOS_SEED_REQUIRED=1`). `MYOS_SEED=<archive>` makes it with another
  tar archive, a stand-in to try the scenario with; on a host without
  `gh`, `tools/seed/make.sh` (which needs `mmdebstrap`) makes the real
  one.
- **When it is gone.** The artifact lasts 90 days and the cache is
  dropped after a week without use, so both can be gone; `fetch-seed.sh`
  then fails (with `MYOS_SEED_REQUIRED=1`) and says what to do: start
  "Seed" by hand on `main` (Actions, Seed, Run workflow), which makes it
  again from the pinned snapshot; if the checksum in its summary is the
  pinned one, nothing else is to be done, and if it differs, the new
  checksum and `packages.txt` are pinned by a commit.
- **Its size** (the seed pinned 2026-12-09, `d508db8363ea`): 69
  packages; `seed.tar` is 71.7 MiB (75,182,080 bytes), and 18.3 MiB as
  the artifact's `seed.tar.zst`; 2,620 members: 2,118 files (69.8 MiB
  in them) and one hard link, 392 directories, 109 symbolic links. It
  has no `/etc/resolv.conf` and no `/etc/hostname`. MyOS unpacks it in
  the `seed` scenario (QEMU without KVM, two CPUs) in 39.7 s in Debug,
  1.8 MiB/s, and in 3.9 s in ReleaseFast; the scenario's three boots
  take 51 s and 10 s here.

`seed ARCHIVE ROOT` (`zig-out/bin/bin-seed`, a static Linux program)
unpacks an archive onto a directory the way the first boot does, on MyOS
or on the host, for trying a seed.

### The archive, Debian's own packages for CI's `apt`

CI's cases must not need Debian's archive, and `apt` is only tested for
real against Debian's own files. So a part of that archive is kept
beside the seed, in the same way: the archive, one tar file that the
QEMU scenario `userland` unpacks on the host and serves to the Debian
it installed ([testing](testing.md)). It is not published, and no image
holds it.

- **What is in it**, below `debian/`, each file as
  `snapshot.debian.org` has it at the seed's moment:
  `dists/trixie/InRelease`, Debian's own with its signature (140 KiB);
  `dists/trixie/main/binary-amd64/Packages.xz`, Debian's own index, all
  of it (9.7 MiB, some 70,000 packages), also under the name `apt` asks
  for (`by-hash/SHA256/<its checksum>`, a hard link); and in `pool/` the
  `.deb` files of `tools/archive/packages.list`, byte for byte. Below
  `debian-later/` (since 2026-12-13) the same of trixie at a later
  snapshot, `20261121T093758Z`, with the `.deb` files of
  `tools/archive/updates.list`: the newer `libc6` and `libc-bin` the
  scenario upgrades to. 97 packages, 53.3 MiB, and two indexes. The
  seed's own 69 packages are not in it: the scenario installs those
  from `.deb` files `tools/seed-debs` makes again ([below](#debian-from-the-prompt)).
- **The whole index, not a part of it.** `InRelease` is signed and names
  the index by its checksum, and that is the chain `apt` checks with
  the keys the seed's `debian-archive-keyring` brought: the scenario's
  sources line has no `trusted=yes`. An index cut down to the 64
  packages would be a tenth of the size and quicker for `apt` to read
  under the emulator, but it would be an index of my own, which no
  signature of Debian's covers.
- **Which packages**: `tools/archive/names.txt` names what `apt` is
  asked for (`curl`, `ca-certificates`, `man-db`, `python3-minimal`,
  `openssh-client`, `vim-tiny`, and since 2026-12-10 `sudo`,
  `dbus-daemon`, `dbus-tests` and `libglib2.0-0t64`, which the
  `userland` scenario runs `sudo` and D-Bus's own tests with, and since
  2026-12-13 `openssh-server`, a package with a service, which brings
  `systemd`, and `git`, one with many files, and since 2026-12-14
  `libdrm-tests`, libdrm's own `modetest` and `drmdevice`, which the
  scenario `modetest` runs on the display, with `libdrm2`,
  `libdrm-amdgpu1` and `libdrm-common` it needs, and `udev`, whose
  `udevadm info` the same scenario asks about the card, with `libkmod2`
  it needs, 1.4 MiB the two), and `tools/archive/packages.list` is
  what those need beyond the seed's packages, themselves included: made,
  never edited, by `tools/userland-list --needed-by`, which follows
  `Depends` and `Pre-Depends` through the index (not `Recommends`: the
  scenario installs with `--no-install-recommends`):

  ```bash
  snap=http://snapshot.debian.org/archive/debian/20261120T000000Z
  curl -fsSLO "$snap/dists/trixie/main/binary-amd64/Packages.xz"   # checked as for the image's list
  zig build && zig-out/bin/userland-list --comment "..." --needed-by tools/archive/names.txt \
      "$snap" Packages.xz tools/seed/packages.txt >tools/archive/packages.list
  ```

  Where a dependency leaves a choice (`a | b`, or a name several
  packages provide) the tool takes what is installed, else the first,
  which is a guess at what `apt` does. The scenario settles it: `apt`
  there must fetch every package of the archive once and ask for no
  other, so a list that is not `apt`'s own choice fails the case.
- **The newer versions** (since 2026-12-13): `tools/archive/updates.txt`
  names, with their versions, the packages of the seed's that the
  scenario upgrades (`libc6` and `libc-bin`, the C library under what
  runs), and `tools/archive/updates.list` is made from it, never
  edited, by `tools/userland-list` from the index of trixie at the
  first snapshot after the point release 13.8 (its `InRelease` checked
  against the checksum `tools/archive/make.sh` has for it, and its
  signature with `gpgv` as for the image's list):

  ```bash
  later=http://snapshot.debian.org/archive/debian/20261121T093758Z
  curl -fsSLO "$later/dists/trixie/main/binary-amd64/Packages.xz"
  zig-out/bin/userland-list --comment "..." "$later" Packages.xz tools/archive/updates.txt \
      >tools/archive/updates.list
  ```

  It is trixie's own, not trixie-proposed-updates' (where the version
  was earlier, and trixie-updates and trixie-security had none newer):
  trixie's `Release` has no Valid-Until, so `apt` checks it as it
  checks the seed's, with nothing told to it ([decisions](decisions.md)).
  What they need is the seed's already. The scenario adds that
  snapshot to `apt`'s sources only after it has installed the rest, and
  upgrades the two by name (`--only-upgrade`): the snapshot has newer
  versions of other packages too, which are not in the archive.
- **Made** by `tools/archive/make.sh`: each snapshot's `InRelease` fetched
  and held to the checksum the script has for it, its index to the
  checksum `InRelease` has for it, each package to its size and
  checksum in its list; then packed in name order with one time and no owner, so the
  same bytes come every time (8 s here, 2026-12-13; it needs `curl`, `sha256sum`
  and GNU `tar`, and asks the snapshot archive for nothing but those
  files, as plain `curl`). The "Seed" workflow runs it after the seed
  and keeps `archive.tar` as its run's artifact `archive-<the first 12
  digits of its SHA-256>` for 90 days.
- **Pinned** by its SHA-256 in `tools/archive/archive.sha256`, copied
  from the summary of a run on `main` by a commit. While that file says
  `none` no archive is pinned: nothing is fetched and the scenario
  leaves out what it does with it, saying so, which is no failure
  anywhere.
- **Fetched** by `scripts/fetch-seed.sh archive` into
  `zig-out/archive/archive.tar`, as the seed is: by CI's setup job into a
  cache of its own (keyed on the checksum), which one QEMU job
  restores: `others` of ReleaseSafe, the build a release is made with
  (the Debug and ReleaseFast `others` boot into the installed Debian
  too, and leave `apt` against the archive out: `MYOS_USERLAND_APT=0`).
  Once one is pinned, its absence there is a failure
  (`MYOS_SEED_REQUIRED=1`), and what to do is what the seed's absence
  asks for: start "Seed" by hand on `main`. `MYOS_ARCHIVE=<tar>` names
  another, and `tools/archive/make.sh zig-out/archive` makes the real
  one on any host.
- **Its size** (2026-12-14): `archive.tar` is 72.2 MiB (75,683,840
  bytes), 97 packages and two indexes, its SHA-256 `95e74693c270...`
  when it was made here (70.8 MiB and 95 packages before, 70.6 MiB and 91 before that, 32.5 MiB and 64 before that,
  25.9 MiB and 48 before that).

### Debian from the prompt

Outside CI, Debian comes from Debian's own archive, fetched at MyOS's
prompt by `userland install debian` (`app/bin/userland.zig`, at
`/usr/lib/myos/userland` with `/usr/bin/userland` naming it; Debian has
no program of that name, so it is found under Debian's tree too). It
fetches the packages of a list built into the image, at the snapshot
the seed is pinned to, from `snapshot.debian.org` over plain HTTP, and
checks each against the SHA-256 the list has; it unpacks them into the
userland tree `/var/lib/myos/userlands/debian` as `debootstrap`'s first
stage does; Debian's own `dpkg` then installs and configures every one
of them inside the tree, as `debootstrap`'s second stage; it writes the
tree's `apt` sources, makes the volume's link that names the tree
the userland, and takes the packages out of the cache with Debian's own
`apt-get clean`. The next boot is Debian's
([decisions](decisions.md) has why not at once, and why those sources).

```
$ userland install debian
...
userland: setting up libc6:amd64 (2.41-12+deb13u4)
...
userland: dpkg installed and configured 69 packages in 4.709 s
userland: what dpkg said, 604 lines (72 of them warnings, 69 packages set up), is in /var/lib/myos/userlands/debian/var/log/bootstrap.log
userland: apt-get clean: the installed packages taken out of var/cache/apt/archives
userland: Debian is installed: 69 packages, by its own dpkg, in /var/lib/myos/userlands/debian. It is the userland from the next boot on (/var/lib/myos/userland -> userlands/debian): what runs now, this prompt too, stays MyOS's own until then. `reboot` starts it.
$ reboot
```

(The numbers are those of the scenario `userland` with KVM, the
seed's packages made again, 2026-12-13.)

- **The list**, `app/userlands/debian.list`: comment lines, one
  `archive <URL>` line, then a line for each package, in the order they
  are unpacked: `<name> <version> <size> <sha256> <path below the
  archive>`. Made, never edited, by `tools/userland-list` from the
  archive's `Packages` index and a file of `<name> <version>` lines (the
  form of `tools/seed/packages.txt`):

  ```bash
  snap=http://snapshot.debian.org/archive/debian/20261120T000000Z
  curl -fsSLO "$snap/dists/trixie/main/binary-amd64/Packages.xz"
  curl -fsSLO "$snap/dists/trixie/InRelease"
  gpgv --keyring /usr/share/keyrings/debian-archive-keyring.gpg InRelease
  grep -A99999 '^SHA256:' InRelease | grep 'main/binary-amd64/Packages.xz$'
  sha256sum Packages.xz     # the same as the line InRelease has
  zig build && zig-out/bin/userland-list --comment "..." "$snap" Packages.xz \
      tools/seed/packages.txt >app/userlands/debian.list
  ```

  It names each package missing at its version and writes nothing then.
  The index's checksum is what ties the list to Debian's signature: the
  list's checksums are only as good as the index they came from. (On a
  host without Debian's keyring, the pinned seed has it: `tar -xf
  zig-out/seed/seed.tar ./usr/share/keyrings`.) The list committed is
  the pinned seed's 69 packages at their versions, 28.9 MiB of `.deb`
  files, in the order of `tools/seed/packages.txt` (by name: the order
  does not matter while nothing is configured as it is unpacked); a host
  test holds the two files against each other
  (`tests/host/deb_test.zig`). It is made again, with the snapshot of
  `tools/seed/make.sh`, in the commit that pins another seed. The QEMU
  scenario `userland` holds it against the index in the pinned archive
  (`zig-out/bin/userland-list --check app/userlands/debian.list
  Packages.xz`), whose InRelease `tools/archive/make.sh` checked: each
  package the index has at its version must have the index's path, size
  and SHA-256, and all 69 must be there (the two are of one snapshot,
  and are pinned again together).
- **Fetched** into the tree's `var/cache/apt/archives/` (where `apt`
  keeps what it fetched and `dpkg` will take it from), through
  `partial/` under the same name until its size and checksum are right,
  then renamed. The client (`app/http_get.zig`) asks with HTTP/1.0 and
  no `User-Agent`, reads a body by its `Content-Length` or to the close,
  refuses one in chunks, and follows up to five redirects: the archive
  answers a path below `pool/` with `302 FOUND` and a `location:` of
  `/file/<sha1>/<name>` on the same server, which answers `200` with a
  `Content-Length`. A read that waits 30 s fails. Each package is tried
  three times. A package whose length or checksum differs is removed,
  and nothing is unpacked; a network that stays down leaves what was
  fetched, and a second run checks what is there and fetches the rest.
  All of it is fetched before any of it is unpacked.
- **Unpacked**: first the links of merged `/usr` (`bin`, `sbin`, `lib`,
  `lib32`, `lib64`, `libx32` -> `usr/...`, as `debootstrap` makes them
  for amd64; trixie's `base-files` does not ship them), then each
  package's `data.tar` (`ar`, then xz, zstd or gzip by the standard
  library's decoders, `app/deb.zig`; then `app/untar.zig`, which keeps
  owners, modes, links and times and never writes through a link: names
  below those six are given below `usr/` instead, as `dpkg` would reach
  them through the links), then `dpkg`'s empty database
  (`var/lib/dpkg/status`, `available`, `arch`, `info/`) and the
  `etc/fstab` that says it is not configured (`# UNCONFIGURED FSTAB FOR
  BASE SYSTEM`; one that is there is kept), what `debootstrap`'s first
  stage leaves for its second. Neither it nor this writes a time zone
  (`/etc/localtime` is `tzdata`'s, which is not among the packages: the
  C library takes UTC without it). Once: a tree that
  has `var/lib/dpkg/status` was unpacked whole and is `dpkg`'s from then
  on, and is not unpacked again (that would undo what its scripts did).
- **Installed**, by Debian's own `dpkg` in the tree, so that its
  database and every maintainer script are `dpkg`'s own work and nothing
  is taken on trust from the unpacking. `userland` mounts `proc` at the
  tree's `/proc`, `sysfs` at `/sys`, `devtmpfs` at `/dev` and `devpts`
  at `/dev/pts` (four of the mount table's 24, taken away again at the
  end, also when a step fails), and runs each program as a child that
  enters the tree with `chroot`, its input `/dev/null`, with Debian's
  `PATH`, `DEBIAN_FRONTEND=noninteractive` and
  `DEBCONF_NONINTERACTIVE_SEEN=true`. In `debootstrap`'s order
  (`second_stage_install`):
  1. `ldconfig`.
  2. `dpkg` written into its own empty database as installed, with an
     empty list of files (`x_feign_install`): the first packages' scripts
     ask which `dpkg` is there. It says so itself in warnings (an entry
     without a description or architecture) until it has installed
     itself.
  3. `dpkg --force-depends --install`, one run each: `base-passwd`,
     `base-files`, `dpkg`, `libc6`, `perl-base`, `mawk`, `debconf`
     (`deb.CORE`), with `usr/bin/awk` a link to `mawk` until `mawk`'s
     own script names it.
  4. `dpkg --force-depends --skip-same-version --unpack` with every
     package of the list, by its path in the cache (those of step 3
     are passed over).
  5. `usr/sbin/policy-rc.d` that answers 101 (no service is started),
     and `usr/sbin/start-stop-daemon` set aside for one that does
     nothing; then `dpkg --configure --pending --force-configure-any
     --force-depends`; then both as they were.

  What the programs of the tree say (`dpkg`'s own lines, some 700 of
  them for Debian's own packages and 604 for the seed's made again, 72
  of those warnings of the forced order, 2026-12-13)
  goes to the tree's `var/log/bootstrap.log`, where `debootstrap` leaves
  its own log, read by `userland` through a pipe: the terminal gets
  `userland`'s own lines (which go into the file too, to say which run
  each part of it is of), a line for each package `dpkg` unpacks and
  sets up (`userland: setting up libc6:amd64 (2.41-12+deb13u4)`), and at
  the end how many lines were said, how many of them warnings, and
  where. A program of the tree that fails is named with its status, and
  so is the file, with its last twelve lines. The file is added to by
  each run, so a run cut off and the one that goes on are both in it.

  It needs user 0 (`chroot`, `mount`); without, it is left out and said
  (a tree made on the host with `--root`).
- **`apt`'s sources**: `etc/apt/sources.list` in the tree, naming the
  list's archive (the snapshot) as `trixie main`, with Debian's current
  archive, its updates and its security suite as comments below it and
  what to do to follow them. One that is there is kept.
- **The link**, last: `/var/lib/myos/userland` -> `userlands/debian` on
  the volume, made as `userland.new` and renamed, so it is never there
  half-made; the kernel reads it at the next boot
  (`src/kernel/fs/sysdisk.zig`). Only for the tree at its own place, not
  with `--root`.
- **The cache emptied**, after the link: Debian's own `apt-get clean` in
  the tree (told not to take its locks, `Debug::NoLocking`: `userland`
  holds the cache's for it), which takes the `.deb` files `dpkg`
  installed from (29 MiB of the seed's) out of `var/cache/apt/archives`.
  Not before the link, so that a run that stops before it goes on from
  what was fetched. One that fails says so and leaves them there, for
  `apt clean` to remove; nothing else changes.
- **What a failure leaves, and a second run.** Each step leaves
  something the next run takes up, and the link is made only when all
  of them are done, so until then MyOS boots as it did:

  | It stops in | What is left | The next run |
  |---|---|---|
  | the fetch (the network, a wrong package) | the packages fetched and checked, in the cache; nothing unpacked | checks those, fetches the rest |
  | the unpacking | a tree without `var/lib/dpkg/status` | unpacks all of it again, over what is there |
  | a run of `dpkg`: a script that fails (said, with the last lines of `var/log/bootstrap.log`) | the tree, with what `dpkg` installed in its database; nothing mounted in it, `policy-rc.d` gone and the real `start-stop-daemon` back | installs the first seven again, lets `dpkg` pass over what is installed and configure what is not |
  | a run of `dpkg`: Ctrl+C, `kill`, the terminal gone (SIGINT, SIGTERM, SIGHUP) | the same, and no process of it: `dpkg` and what it started are ended and waited for before the prompt is back (status 130, 143, 129); the package `dpkg` was at is half done in its database | the same; `dpkg` does that package again |
  | a run of `dpkg`: the power, SIGKILL to `userland` | the tree as above, perhaps with the four mounts, `policy-rc.d` and the `start-stop-daemon` that does nothing; after SIGKILL, `dpkg` still running until it is done | takes the mounts as they are, and puts the two files back at its end |
  | the sources, the link | Debian installed, not yet the userland | does those two |
  | `apt-get clean` | Debian installed and the userland; the packages in the cache | says there is nothing to do (`apt clean` removes them) |
  | nothing | the link | says there is nothing to do |

  **Cut off.** `dpkg` ignores SIGINT while it waits for a package's
  script, takes the script's end for that one package's failure and
  goes on with the next, so a Ctrl+C that reached it would leave it
  running after `userland` had ended. Each program run in the tree is
  therefore the first of a process group of its own, which is not the
  terminal's foreground group: Ctrl+C reaches `userland` alone. Its
  handler (there for the `dpkg` step only) sends the group SIGTERM,
  SIGKILL follows after 5 s, and `userland` waits until `kill` finds
  no process in the group any more. That covers a process whose
  parent has ended, which is still in its group. One that left the
  group (`setsid`, which `policy-rc.d` and the `start-stop-daemon`
  that does nothing keep the scripts from doing for a service) is
  found too: `userland` is a subreaper for the step
  (`PR_SET_CHILD_SUBREAPER`), so once its parent has ended it is
  `userland`'s child, and it is ended (SIGTERM, then SIGKILL) and
  collected, and so is what it leaves, until `userland` has no child;
  also when the step ends without a cut, saying so. Only then are the
  mounts taken away and the two files put back. The tree's programs
  write to the terminal as before; their input is empty, and SIGTTIN
  and SIGTTOU are ignored in them, so a read from the terminal fails
  and a change of its settings is done where either would stop a
  background group. Ctrl+Z stops them with `userland` (SIGSTOP to their
  group, then to itself), and `fg` or `bg` lets both go on.

  **Two at once.** `userland install` holds apt's own lock on the
  tree's cache (`var/cache/apt/archives/lock`, a record lock) from its
  start to its end. A second one in the same tree says that another
  works there and ends with status 1, having done nothing; so does a
  `userland remove` beside it, which takes the same lock
  ([below](#debian-taken-away-again)). An install is also refused
  while a removal is not finished (`debian.removing` is there, or the
  tree has the mark of one asked for under Debian).

  Under Debian itself (its `dpkg` at `/usr/bin/dpkg`) it says that
  Debian is the userland already, and does nothing: the volume's own
  root, with the tree and the link, is not seen from there.
- **Trying it** on the host (the program is a static Linux program):

  ```bash
  zig build
  zig-out/bin/bin-userland install debian --root /tmp/debian
  ```

  `--archive URL` fetches from another copy of the archive, `--list
  FILE` by another list (`--list URL --sha256 HEX` fetches it first, as
  the packages are fetched, and takes it only if its SHA-256 is the one
  given: it holds the checksums the packages are checked against, and
  comes over plain HTTP; the tests' lists come so, with the SHA-256 the
  host computes of the file it serves). With the image's
  list, from this host (2026-12-09): the 69 packages (29,549 KiB) fetched in 4.2 s, and
  3,101 files (103 MiB), 2,036 directories and 156 symbolic links
  unpacked in 1.4 s. That is more than the seed's tree, which was made
  with `dpkg`'s `path-exclude` (no manuals, documentation or
  translations): the unpacking leaves nothing out. With an earlier list
  of six packages (2026-12-08) the tree was the one GNU tar makes of
  the same packages with `--keep-directory-symlink` over the same
  links, but for `/dev`, `/proc` and `/sys` (not made, as `seed` does
  not) and the times of directories. Without user 0 the step with
  `dpkg` is left out there.
- **On MyOS** ([testing](testing.md)), measured 2026-12-09 in Debug
  with two CPUs and 1 GiB of memory, on an empty state volume of
  1 GiB:

  | | fetched | unpacked | `dpkg` | the volume after |
  |---|---|---|---|---|
  | Debian's archive, KVM (`debian`) | 69 packages, 28.9 MiB, 3.9 s | 3,101 files, 103 MiB, 11.9 s | 26.9 s | 147 MiB used |
  | the seed's packages from the host, KVM (`userland`) | 69, 27.7 MiB, 0.6 s | 1,731 files, 66 MiB, 4.3 s | 18.6 s | 108 MiB |
  | the same under the emulator | 3.2 s | 47.6 s | 196 s | 108 MiB |

  The three steps together are 43 s for Debian's own packages with KVM
  here (not measured against `debootstrap` on Linux). The scenario
  `debian` (two
  boots: the install from `snapshot.debian.org`, then Debian with
  `apt-get update` and one package installed, after which 325 MiB are
  used) takes 88 s; `userland`'s first four boots, where the two runs that are cut
  off and the one that goes on are all paid for, took 59 s with KVM
  in Debug, and under the emulator 1 min 56 s in ReleaseSafe and
  1 min 51 s in ReleaseFast (about 3 min with QEMU held to one of the
  host's CPUs), before the removal was in them. The first two of them, with three
  tiny packages on the test disk, take 7 s. With the removal
  ([below](#debian-taken-away-again)) the scenario takes 1 min 59 s
  under the emulator in ReleaseSafe: its fifth boot, which removes
  Debian and installs the three tiny packages, is 5 s of that. With
  KVM, where that boot installs all of Debian again and a sixth goes
  into it, it takes 1 min 30 s in Debug. With the archive
  ([above](#the-archive-debians-own-packages-for-cis-apt)), where the
  fourth boot has `apt` update from Debian's signed index and install
  48 of Debian's own packages, the scenario takes 4 min 34 s under the
  emulator in ReleaseSafe (270, 274 and 276 s; 134, 136 and 142 s
  without, the same day: 2 min 17 s more, all of it in that boot, 20 s
  before and 2 min 35 s now), and 2 min 9 s with KVM in Debug
  (2026-12-09).
- **The seed's packages as `.deb` files** (`tools/seed-debs`, for the
  scenario `userland` only): CI does not reach Debian's archive, and
  the seed is an installed tree with no `.deb` in it. `seed-debs SEED
  OUTDIR` makes each installed package of the seed's `dpkg` database
  into a `.deb` again: `control` from its paragraph of
  `var/lib/dpkg/status` (without `Status`, `Conffiles` and
  `Config-Version`), the rest of `control.tar` from its files of
  `var/lib/dpkg/info/` (Debian's own `preinst`, `postinst`, `prerm`,
  `postrm`, `conffiles`, `md5sums`, `triggers`, ...), and `data.tar`
  from the seed's own members that its `.list` names, headers and all;
  both gzip'ed. With them it writes `seed.list`, the list `userland
  install debian --list` takes. They are not Debian's files byte for
  byte: what the seed was made without (manuals, documentation,
  translations: 2,647 names) is missing, and a configuration file a
  script changed is there as changed. The 69 are 27.7 MiB, made in
  0.9 s. Nothing of it is kept or published.

### Debian taken away again

`userland remove debian` (`app/bin/userland.zig`, `remove`) takes the
link away and deletes the tree, and the volume has its room back. What
is not the tree's stays: `/root` and `/home`, which are the volume's own
and only mounted over the tree's, and all that MyOS's own root has on
the volume. It says what it deletes and what stays, and asks (`y` or
`yes` does it, anything else does nothing and ends with status 1);
`--yes` asks nothing, for a script.

```
$ userland remove debian
userland: this deletes Debian's tree, /var/lib/myos/userlands/debian, with everything in it: Debian's programs and packages, and all that was written under Debian outside /root and /home (its /etc, /var, /usr, /opt, /srv). /var/lib/myos/userland, which names it the userland, is removed, and MyOS starts with its own prompt. What stays: /root and /home, which are the volume's own, and MyOS's own files.
Delete it? [y/N] y
userland: Debian's tree is deleted: 2311 files and links, 397 directories, in 2.471 s
userland: the volume has 1046432 KiB free, 110536 KiB more than before
userland: Debian is removed. /root, /home and MyOS's own files are as they were; `userland install debian` brings Debian in again.
```

- **Where it is done**: always from MyOS's own root, where the tree is
  a directory nothing runs from ([decisions](decisions.md) has why).
  - At MyOS's prompt (no userland laid over the root, or an install
    that has not been restarted into): at once, in the steps below.
  - Under Debian (the tree is the root): for the next boot. After the
    question it writes the mark `/var/lib/myos/userland.remove`, which
    is a file of the tree, and says so; nothing else changes, and `rm
    /var/lib/myos/userland.remove` before the restart keeps Debian.
    At the next boot the kernel finds the mark in the tree the link
    names and lays the volume's root over the image instead (`info(boot):
    the userland debian is marked to be removed ...`), and `init` runs
    `userland remove --pending` before the first shell, which does the
    steps below without a question. The prompt that follows is MyOS's
    own. Where the kernel's command line names the userland
    (`userland=`), the command refuses: the tree would be made again,
    empty, at the next boot.
- **The steps**, in an order that leaves something whole whatever
  cuts it off:
  1. The tree's lock, the one an install holds
     (`var/cache/apt/archives/lock`): a removal beside an install, an
     `apt` in the tree or another removal says that another works
     there and ends with status 1, and so does an install beside a
     removal. Then the question. Then what an install that was killed
     left mounted in the tree (`proc`, `sys`, `dev`, `dev/pts`) is
     taken away; if one of them is in use, it stops with nothing
     deleted.
  2. The link `/var/lib/myos/userland` removed, if it names the tree,
     and synced: the next boot is MyOS's own from here on.
  3. The tree renamed to `/var/lib/myos/userlands/debian.removing`.
     There is no Debian tree from here on, so no boot and no install
     can take a tree half deleted for one to go on with.
  4. Everything in it deleted, by the directories' own descriptors:
     a symbolic link is deleted and never followed, and a directory
     of another device (something still mounted on it) is not gone
     into, said, and stops it. The lock's file and its directories go
     last, so the lock is held for as long as anything is left. Then
     the directory itself, a sync, and the volume's free room with
     how much of it came back (`statfs`, before and after).
- **Cut off** (Ctrl+C, the power), it leaves one of these, and the
  same command goes on from each; `init` does the last two at the next
  boot by itself:

  | It stops | What is left | The next run |
  |---|---|---|
  | before the link is removed | Debian as it was | asks again, does it all |
  | after the link, before the rename | the tree whole, not the userland (as an install leaves it before its last step) | asks again, renames and deletes; `userland install debian` instead makes the link again |
  | in the deleting | `debian.removing`, with what was not deleted yet | goes on deleting, without a question; an install is refused until it is done |
  | under Debian, after the mark | Debian, marked | the next boot removes it; a boot cut off in that is one of the rows above, and the mark is in the tree, so the kernel keeps to MyOS's own root until the tree is gone |

- **An install after it** begins a new tree: nothing is in a cache,
  nothing was unpacked before. `userland install debian` also says the
  volume's free room before it fetches.
- **On MyOS**, measured 2026-12-09 in Debug with two CPUs on the 1 GiB
  volume of the scenario `userland`: the tree of the seed's 69
  packages with one more installed by `apt` (2,311 files and links,
  397 directories, 108 MiB) is deleted in 2.5 s with KVM, and in 2.5 s
  under the emulator in ReleaseSafe; the volume, which had
  1,046,440 KiB free when it was empty, has 1,046,432 KiB free after
  it (what is left are the directories the volume keeps and the three
  small files of the test).

### `dpkg --root` into a tree of its own

Debian's own `dpkg`, run from outside a tree with `--root=<tree>` (as
`debootstrap` and `mmdebstrap` run it, and a chroot builder), works on
MyOS as it is. What it does differs from `userland install debian`,
which enters the tree with `chroot` itself and runs `dpkg` there with
`/proc`, `/sys`, `/dev` and `/dev/pts` mounted in it:

- `dpkg` is the outer system's, its database the tree's
  (`<tree>/var/lib/dpkg`, its locks there too), and it unpacks every
  file by its path from the outer root (`<tree>/usr/...`): through
  whatever the path crosses, a bind or a `tmpfs` mounted for the tree.
- Each maintainer script is a child of its own (`fork`) that calls
  `chroot(<tree>)` with the path as it was given, then `chdir("/")`,
  then `execve` of `/var/lib/dpkg/info/<package>.<script>` as the tree
  names it, so `#!/bin/sh` is the tree's shell. Its environment is
  `dpkg`'s with `DPKG_ROOT` empty, `DPKG_ADMINDIR=/var/lib/dpkg`, and
  `DPKG_MAINTSCRIPT_PACKAGE`, `_PACKAGE_REFCOUNT`, `_ARCH`, `_NAME`,
  `_DEBUG` and `DPKG_RUNNING_VERSION` (`maint_script_pre_exec` and
  `maintscript_exec`, `src/main/script.c`). No `chroot` with a relative
  path, no `fchdir` back out: the parent never leaves the outer root.
  With `--force-script-chrootless` there is no `chroot`, and the script
  is run from the outer root with `DPKG_ROOT=<tree>` (only for packages
  that say they can be).
- Nothing is mounted in the tree by `dpkg`: a script sees `/proc`,
  `/sys` and `/dev` only if the caller put them there. `debootstrap`
  makes the device nodes itself (`mknod`), which the scenario does too;
  the seed's scripts and vim's need neither `/proc` nor `/sys`.

The scenario `userland` does it in its boot into Debian with the
archive ([testing](testing.md), `tests/shell/session-userland-apt.txt`):
`debootstrap`'s first stage by hand (the links of merged `/usr`, each
package's files with `dpkg-deb -x`, the device nodes, `dpkg`'s empty
database with `dpkg` written in), then `dpkg --root` installing the
seed's 69 packages in `debootstrap`'s order, then `vim-common` and
`vim-tiny` from the archive (picked for a script that does something
in the tree: `update-alternatives` for `vi`, `ex`, `view` and the
rest, and a `prerm` that takes them away again), removed and purged:
into a tree on the volume; and, when asked for
(`MYOS_USERLAND_ROOT=all`, `tests/shell/session-userland-root-more.txt`),
into one on a `tmpfs` mounted for it, and then `vim` alone again into
the first through a bind of it. CI has the volume's alone: the other
two took about a minute and a half of its ReleaseSafe "others" job
under the emulator.

What it found on MyOS and was mended: `utimensat`, `fchownat` and `fchmodat` of a `tmpfs`'s own directory (`.` as the
working directory: GNU `tar` under `dpkg-deb -x` sets each directory's
times, owner and mode last) were `ENOENT`; and glibc's `creat` (the
`creat` call, 85, which GNU `tar` uses for the archive it writes) was
`ENOSYS`.

Measured 2026-12-14 in Debug with two CPUs, on the 1 GiB volume: the
69 packages and vim took 6.2 s into the tree on the volume and 5.6 s
into the `tmpfs` with KVM, and the whole of it (the fetch from the
host, both trees, vim through the bind, the checks) 13.5 s; under the
emulator 39.5 s, 55.8 s and 103 s (the `tmpfs` looks through all of
its names for each, FS-16).

Measured again 2026-12-14 after the `tmpfs` and the bind were made a
local choice, in Debug with KVM: the 69 packages and vim took 5.6 s
into the tree on the volume, and the whole (the fetch, the volume's
tree, its checks and removal) 6.4 s; with `MYOS_USERLAND_ROOT=all` the
`tmpfs` took 5.3 s and the whole 12.4 s, so the `tmpfs` and the bind
are 6.0 s of it together.

### .NET on the installed Debian

The .NET programs of the tests run in the test image, against the
tests' own copy of Debian's C library (`sysroot/`, libc6
2.41-12+deb13u5). Tried 2026-12-09 on the Debian that `userland install
debian` installs from Debian's archive (the scenario `debian`'s disk,
booted again and typed at over the serial line; KVM, 4 CPUs, 1 GiB), as
a person would: the self-contained linux-x64 programs fetched from the
host with `curl`, unpacked with Debian's `tar` into `/root`, and run
under Debian's own libc6 (2.41-12+deb13u4), libstdc++6 and libgcc-s1.

- **As they are, with nothing installed for them**: the fixtures
  `dotnet-hello-app` (threads, collections around a spinning thread,
  the faults; 0.1 s), `dotnet-realapp` (all correct, 1.0 s) and
  `dotnet-webapi` (ASP.NET Core, asked by the host through a forwarded
  port and by Debian's `curl` over loopback, ended by `/quit` with
  status 0), and `tools/bench/dotnet` published the same way (CoreCLR
  with its JIT, 21 s). The 69 packages have what the runtime loads:
  libstdc++6, libgcc-s1, zlib1g, libssl3t64. Two hellos at once, ten
  times over: all end with 0. With every failing call traced
  (`opt/myos/trace`, `unknown+errors`) no call was answered `ENOSYS`.
- **With real ICU**: a program published without
  `InvariantGlobalization` (the fixtures have it, so they never load
  ICU) ends as on Linux while there is no ICU (`Couldn't find a valid
  ICU package`, status 134). After `apt-get install libicu76 tzdata
  ca-certificates curl` (32 packages; `tzdata` asks for the time zone
  at the terminal, as on Debian) it gives what it gives on Linux:
  Swedish and German dates, numbers and sort orders, Turkish casing,
  normalization, IDN, the time zone's rules, gzip, SHA-256 and an RSA
  key through OpenSSL, and `HttpClient` over HTTP and over TLS to
  Debian's archive.
- **The C library replaced under running programs**: `apt-get install
  --reinstall libc6 libc-bin libstdc++6 libgcc-s1` (3.5 s) with the
  ASP.NET Core server running: it answers after it as before and ends
  with 0, and every program starts again. Then, on a copy of the disk,
  the sources changed as the comment in `/etc/apt/sources.list` says
  and `apt-get upgrade`: 23 packages, libc6 to 2.41-12+deb13u6,
  libssl3t64, zlib1g and `apt` itself among them (20 s), the server
  running through it; and on a copy of that, libc6 2.43-8 from
  Debian's testing suite. After each: the server answers, all the
  programs run, also after a restart, `dpkg --audit` and `apt-get
  check` are clean, and `fsck-myfs` finds the volume clean.
- **What does not work**: a dump of a process (`createdump`; PROG-36).
  A .NET server that is sent SIGABRT or SIGSEGV from outside does not
  end: nor does it on Linux.
- **The time**, Debug kernel: ten starts of the hello take 1.03 s here
  and 1.02 to 1.04 s in the test image.
- **In CI**: the scenario `userland` runs `dotnet-hello-app` in its boot
  into the installed Debian, in every mode's `others` job: the fixture
  CI already builds and caches (the setup job's `tests/fixtures/bin`,
  in the test image at `/fixtures`, which Debian's tree does not hide),
  under Debian's own libc6, whose package `dpkg -S` names as the owner
  of the dynamic loader. Nothing is fetched for it.

Against Linux, the same files on both: MyOS ReleaseSafe (the test
kernel built with `-Dbench`, as `tools/bench/run.sh` builds it) booted
into the installed Debian, and the host's Linux (7.3.8, its default
mitigations, `cpuidle-haltpoll` loaded) with the same 69 packages,
unpacked by `bin-userland install debian --root`, as its root in
memory. KVM, 4 CPUs, 1 GiB, three boots each: the median of the three,
and the lowest and highest of them. The server is measured by
`bin-bench http_aspnet` (a request over loopback on a connection that
stays open).

| | Linux | MyOS | MyOS ÷ Linux |
| --- | --- | --- | --- |
| The hello, ten starts | 758 ms (748 – 769) | 809 ms (798 – 838) | 1.07 |
| `dotnet-realapp` | 985 ms (979 – 992) | 1009 ms (999 – 1010) | 1.02 |
| Allocation, 1 thread | 3.8 ns (3.8 – 3.9) | 3.7 ns (3.7 – 3.7) | 0.97 |
| Allocation, 2 threads | 4.5 ns (4.4 – 4.5) | 4.3 ns (4.3 – 4.4) | 0.96 |
| Allocation, 4 threads | 4.5 ns (4.5 – 4.7) | 4.5 ns (4.5 – 4.5) | 1.00 |
| Arithmetic, 1, 2 and 4 threads | 1.1 ns | 1.1 ns | 1.00 |
| A thread-pool work item, 1 thread | 74.7 ns (71.0 – 81.0) | 61.9 ns (59.7 – 64.4) | 0.83 |
| The same, 2 threads | 97.0 ns (87.7 – 104.7) | 101.7 ns (100.2 – 104.5) | 1.05 |
| The same, 4 threads | 214.7 ns (211.2 – 245.8) | 193.6 ns (185.5 – 213.3) | 0.90 |
| ASP.NET Core, a request, 1 connection | 10.4 µs (10.3 – 10.8) | 8.6 µs (8.5 – 8.8) | 0.83 |
| The same, 2 connections | 26.0 µs (25.5 – 26.5) | 11.9 µs (11.2 – 12.0) | 0.46 |
| The same, 4 connections | 30.9 µs (26.5 – 32.4) | 14.8 µs (14.2 – 15.1) | 0.48 |

Another benchmark ran on the machine's other cores meanwhile. Of
`tools/bench`'s own rows, `dotnet_alloc`, `dotnet_cpu` and
`dotnet_threadpool` are of a program compiled ahead of time and linked
statically against musl, so no C library of Debian's is in them (their
ratios are the same as above; an allocation is 2.2 ns there, on both);
`http_aspnet` is the fixture above with the JIT, against the libc6 of
`sysroot/`, which is Debian's package one patch level on.

### Memory of Debian's programs

What N processes of one Debian program take, measured 2026-12-09
before and after IO-9 (private mappings of a file and `execve` map the
page cache's pages until a page is written). MyOS: the scenario `seed`'s
third boot (the seed's tree on the state volume, myfs under the
overlay; the Debug test kernel under TCG, 1 GiB), `MemFree` of
`/proc/meminfo` before and after starting them from Debian's `dash`
(eight `sleep 60 &`, then eight `bash -c 'sleep 60; true' &`, a
`sleep 8` or `sleep 10` in front, each run once before so their files
are in the cache). Linux (the host's 7.3.8): the same eight in a
`chroot` of the seed's tree, `Private_Clean` + `Private_Dirty` of
`smaps_rollup` and `VmPTE` summed over them (what they take of their
own; Linux's kernel stacks and task structures are not in it, MyOS's
are).

| Eight at once | MyOS before | MyOS after | Linux |
| --- | --- | --- | --- |
| `sleep`, each | 800 kB (6.4 MB for nine) | 138 kB (1.2 MB for nine) | 151 kB (107 + 44 of page tables) |
| `bash -c`, each (less its `sleep`) | 2.6 MB | 615 kB | 320 kB |
| `sleep`'s pages mapped (`statm`) | 196 | 182 | 436 (`Rss`, shared counted) |

Before, every page a process touched of `libc.so.6` and the rest was a
copy of its own, and `execve` copied the program and `ld.so` whole
(`bash` is 1.2 MiB). The tests show the same at a smaller scale
(`tests/user/filemap.zig`, under KVM): eight processes mapping one 1 MiB
file and reading all of it took 84 pages (a copy each is 2 048);
eight `execve`s of an 84-page program took 16 pages each. What is left
between `bash` and Linux is not looked into yet: MyOS's figure has the
kernel's own pages for each process in it (16 KiB of kernel stack, the
`Process`), Linux's does not.

`tools/bench/run.sh --myos-only`, three runs before (c2719cf, the same
kernel as the change's base) and three after, medians of each run
(4 CPUs, KVM): nothing moved beyond the runs' own spread. Its programs
run from the image in memory, whose files are still copied (IO-18), so
this is the cost of the new paths where they are not taken.

| | Before | After |
| --- | --- | --- |
| `fork_wait` | 10.0 – 10.4 µs | 9.9 – 10.0 µs |
| `page_fault`, 1 / 4 threads | 33.5 – 34.2 / 53.3 – 55.9 ns | 33.6 – 33.8 / 55.1 – 55.7 ns |
| `mmap_churn`, 1 thread | 772 – 829 ns | 682 – 794 ns |
| `thread_create` | 27.6 – 28.1 µs | 26.9 – 27.1 µs |
| `dotnet_alloc`, `dotnet_cpu`, `dotnet_threadpool` (1 thread) | 2.2, 1.1, 60.6 – 62.0 ns | 2.2, 1.1, 60.2 – 62.0 ns |
| `http_aspnet`, 1 connection | 8.0 – 8.6 µs | 7.8 – 8.7 µs |
| `native_seq_read` / `erofs_seq_read`, 1 copy | 1.43 – 1.58 / 1.22 – 1.28 µs | 1.40 – 1.68 / 1.17 – 1.27 µs |

### Conventions

- **Tests with every change.** A task is done when its tests are. Where
  tests go: [testing](testing.md).
- **Keep [the roadmap](todo.md) current**: it holds open work only. A task
  that is done is removed in the commit that does it; what is worth keeping
  from it goes into the documents (a decision into
  [decisions](decisions.md), a measurement into the tables above, how a
  part works into the comment at the top of its file), and the commit says
  what was done. Work found on the way becomes a task in its area.
- **Doc comments**: `//!` at the top of every file, `///` on declarations. They
  become the generated docs; check them with `zig build docs`. Plain `//` is for
  implementation notes (and is required above `comptime` blocks).
  A comment says what the code does and why; it never names a task of
  the roadmap (those are for [the roadmap](todo.md), the documents and
  commits) and has no lines or frames of dashes: a heading is a plain
  comment line.
- **Formatting**: run `zig fmt src app tests tools build.zig`; `zig fmt --check`
  on the same paths reports nothing, and CI checks it. (`zig fmt` also
  brings built-ins up to date, `@intFromEnum` to `@backingInt`: keep a
  formatting change in a commit of its own.)
- **Logging**: use `std.log.scoped(.subsystem)` for diagnostics; `root.print` only
  for real console output. Use `assert.check(.subsystem, ok, fmt, args)` for
  invariants, not `std.debug.assert`.
- **Never trust user input**: pointers, lengths and executables from user space
  are validated before use; use overflow-checked arithmetic on their values.
- **Architecture-specific code** goes in `src/arch/x86_64/`.
- **New modules in the docs**: the API docs only show what `src/main.zig`
  exposes. Add new kernel files to the matching namespace (`arch`, `boot`,
  `drivers`, `firmware`, `kernel`) there.

## Editor setup

VS Code with the Zig extension and ZLS works out of the box: open the
repository folder (`.vscode/settings.json`) or the workspace file
`MyOS.code-workspace`, which repeats the same settings because VS Code ignores
the folder's Zig settings in a workspace window. Avoid an "Untitled
(Workspace)" window: its settings live outside the repository and override
these. `.vscode/tasks.json` has tasks for the host tests,
the QEMU tests and all tests ("Run Test Task"); the test explorer runs single
host tests through `zig build test-host -Dtest-filter=<name>`. "Debug Test"
builds them with `zig build debug-test-host -Dtest-filter=<name>`, which puts the
binary at `zig-out/bin/debug-unit-tests` for the debugger. The launch
configurations "MyOS: Debug kernel (QEMU)" and "MyOS: Debug kernel + user
programs (QEMU)" boot the OS in QEMU under the
debugger; see [debugging.md](debugging.md#debugging-in-vs-code).

## Troubleshooting

| Problem | Fix |
| --- | --- |
| Build fails on `@embedFile("../assets/font.psf")` | Run `scripts/fetch-font.sh`. |
| `limine: command not found` or missing `limine-bios.sys` | Install Limine, or set `LIMINE` and `PATH` as in [Prerequisites](#prerequisites). |
| `OVMF firmware not found` | Install OVMF (`edk2-ovmf` / `ovmf`) or use `scripts/run-qemu.sh --bios`. |
| QEMU is slow / no KVM | Check that you can write `/dev/kvm` (usually: be in the `kvm` group). Tests do not need KVM. |
| Compile errors in `std` or the build script | Check `zig version`; MyOS tracks Zig 0.17.1 and its standard library changes between versions. |
| QEMU test timed out | Look at `zig-out/test/<scenario>/serial.log`; raise the limit with `MYOS_QEMU_TIMEOUT=<seconds>`. |
| Machine reboots or freezes early | Triple fault: run with `-- -d int,cpu_reset -D qemu.log` (see [debugging](debugging.md)). |
| `disk.img` has old contents | Its `state` partition (`/var`, `/home`, `/root`, changes to `/etc`) is kept between builds on purpose; delete `disk.img` and run `scripts/build.sh` for a fresh one. A `disk.img` from before the partitions (64 MiB, empty) is left alone, and the system then runs from the initrd: delete it too. |
