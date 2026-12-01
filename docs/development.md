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
scripts/fetch-sysroot.sh   # done by scripts/build.sh when needed: the C library for dynamically linked programs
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
it says it was skipped.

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
expect (`/lib64/ld-linux-x86-64.so.2`, `/lib/x86_64-linux-gnu/`). `scripts/build.sh` runs it the first time; offline,
everything still builds and statically linked programs run, dynamically
linked ones do not start, and the kernel tests for them report that they
were skipped. Release images are built without them: they are other projects'
binaries under the LGPL, and passing them on has terms of its own. A user
adds them to a release image with the tool released beside it:

```sh
tar -xzf myos-<version>-add-glibc.tar.gz
add-glibc/add-glibc.sh myos-<version>.iso       # writes myos-<version>-glibc.iso
```

It is `tools/add-glibc/` (the pinned packages are in its `packages.txt`,
which `scripts/fetch-sysroot.sh` uses too); `tools/add-glibc/test.sh`
checks it on a release image with a dynamically linked program in it.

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
| `zig build check-frames` | Check that no kernel function has a stack frame near the size of a stack guard page (see [testing](testing.md#stack-frame-check)). |
| `zig build check-models` | Model-check the kernel's blocking protocols (see [testing](testing.md#model-checks)). |
| `zig build check-dispatch` | Check that the normal kernel calls its syscall dispatcher directly (see [testing](testing.md#syscall-dispatch-check)). |
| `zig build test-qemu` | Package a test ISO and run the QEMU scenarios (listed in [testing](testing.md#qemu-integration-test-scenarios)). |
| `zig build test` | Host tests, the model checks, the stack frame and syscall dispatch checks and QEMU scenarios. |
| `zig build coverage` | Host tests under kcov; report in `zig-out/coverage/`. |
| `tools/add-glibc/test.sh` | Build a release image, add the C library to it with `tools/add-glibc/add-glibc.sh` and boot both: a dynamically linked program must run in the second only. |
| `tools/bench/run.sh [--cpus N] [--save]` | The benchmark (`tools/bench/bench.zig`) in a Linux guest (the host's kernel, with and without mitigations) and a MyOS guest under the same QEMU and KVM; prints the medians side by side. `--save` keeps them in `tools/bench/results/<commit>.csv`; every run is compared with the newest kept results for the same CPU count and names what is more than 10% worse, as MyOS / Linux (a commit that changes speed keeps its results, so the next one is compared with it). The results say what MyOS ran with (ReleaseSafe, UMIP, SMEP, SMAP, guard pages, user-copy checks, KASLR). It also measures storage on an NVMe disk both guests get alike ([below](#storage-against-linux)). Needs KVM. |

Build options (they apply to the test commands too):

| Option | Values | Default |
| --- | --- | --- |
| `-Doptimize` | `Debug`, `ReleaseSafe`, `ReleaseFast` | `Debug` |
| `-Dlog-level` | `err`, `warn`, `info`, `debug` | `debug` in Debug, `info` otherwise |
| `-Dassertions` | `true`, `false` | `true` |
| `-Dalloc-debug` | `true`, `false` (log every heap allocation) | `false` |
| `-Dstack-usage` | `true`, `false` (measure kernel stack high-water marks) | `true` for Debug, else `false` |
| `-Dpoison` | `true`, `false` (fill freed heap memory and pages with a pattern, and check it when heap memory is reused) | `true` for Debug, else `false` |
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
| `zig-out/test/` | Test ISO and per-scenario serial logs (`<scenario>/serial.log`) |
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
`ps`, `wc`, `head`, `nc`, `curl`, `ping` and the rest in `/usr/bin` (`app/bin/`). When
the shell ends, `init` starts a new one. Quit QEMU by closing the window,
or with Ctrl+A X on the serial line.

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

Measured 2026-11-30, before the page cache of files, the caches of paths
and the read-ahead by file of 2026-12-01; running the set again is a task
in the roadmap.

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
and ext4 are compared as `native_*`, a system's own filesystem.

**The benchmarks**, each a fixed amount of work per run (a warm-up and five
runs, each after an untimed preparation; reads stop after 2 s of a run):
`seq_write` (a 64 MiB file written in 64 KiB calls, then `fsync`; ns per
call), `seq_read` (64 MiB read back in 64 KiB calls), `rand_read` (4 KiB
`pread`s at random in a 32 MiB file), `rand_write` (4096 4 KiB `pwrite`s
over a 32 MiB file, then `fsync`, per write), `fsync_append` (512 bytes
appended and `fsync`ed, 128 times: a database's log), `create`, `stat` and
`unlink` (2000 files of 1 KiB in one directory), `lookup` (`stat` of
random names in a directory of 10 000) and `tree_walk` (`getdents64` and
`stat` of each of the 4368 entries of a tree three deep, per entry). The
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
on both. MyOS's EROFS had no cache then (it read the disk on every
call; files' pages are in the page cache since 2026-12-01), so its cached
and cold numbers are the same. The
host is a busy development machine: the numbers are two full runs on
2026-11-30 (`tools/bench/results/storage-338eac8-1.csv` and `-2.csv`),
and each cell gives both; the profiles of each family run alone are in
`storage-338eac8-profile.txt`.

**Results** (Linux with its default mitigations; one copy, and the ratio
with four):

| Benchmark | Linux | MyOS | MyOS ÷ Linux | ÷ with 4 copies |
| --- | --- | --- | --- | --- |
| `erofs_lookup` | 382 ns – 581 ns | 3175 µs – 3200 µs | 5468 – 8385 | 54377 – 55546 |
| `erofs_lookup_cold` | 14.2 µs – 14.4 µs | 3193 µs – 3199 µs | 222 – 224 | – |
| `erofs_rand_read` | 186 ns – 203 ns | 90.5 µs – 94.6 µs | 465 – 486 | 14705 – 14782 |
| `erofs_rand_read_cold` | 62.6 µs – 67.1 µs | 89.1 µs – 91.4 µs | 1.36 – 1.42 | 34.4 – 85.6 |
| `erofs_seq_read` | 1.42 µs – 1.45 µs | 1312 µs – 1314 µs | 902 – 925 | 27630 – 30618 |
| `erofs_seq_read_cold` | 15.4 µs – 38.5 µs | 1309 µs | 34.0 – 84.9 | 1200 – 2117 |
| `erofs_tree_walk` | 209 ns | 4905 µs – 4935 µs | 23479 – 23648 | – |
| `erofs_tree_walk_cold` | 1.32 µs – 1.39 µs | 4913 µs – 4928 µs | 3534 – 3732 | – |
| `native_create` | 2.99 µs – 3.30 µs | 95.8 µs – 96.8 µs | 29.0 – 32.4 | 80.0 – 99.3 |
| `native_fsync_append` | 900 µs – 933 µs | 1906 µs – 2007 µs | 2.04 – 2.23 | 2.42 – 2.75 |
| `native_lookup` | 256 ns – 272 ns | 18.5 µs – 18.7 µs | 68.7 – 72.3 | 346 – 406 |
| `native_lookup_cold` | 14.6 µs – 16.2 µs | 112 µs | 6.90 – 7.66 | – |
| `native_rand_read` | 248 ns – 252 ns | 6.73 µs – 7.01 µs | 27.2 – 27.9 | 256 – 366 |
| `native_rand_read_cold` | 66.8 µs – 67.5 µs | 84.7 µs – 86.4 µs | 1.26 – 1.29 | 5.08 – 6.57 |
| `native_rand_write` | 6.05 µs – 6.15 µs | 101 µs | 16.5 – 16.6 | 23.1 – 25.1 |
| `native_rand_write_cold` | 9.88 µs – 11.6 µs | 118 µs – 119 µs | 10.3 – 11.9 | – |
| `native_seq_read` | 1.47 µs – 1.70 µs | 106 µs – 108 µs | 62.3 – 73.1 | 145 – 180 |
| `native_seq_read_cold` | 35.5 µs – 35.9 µs | 1403 µs – 1407 µs | 39.1 – 39.6 | 83.3 – 90.1 |
| `native_seq_write` | 21.7 µs – 21.9 µs | 1442 µs – 1453 µs | 66.4 | 88.5 – 89.3 |
| `native_stat` | 217 ns – 289 ns | 4.08 µs – 4.14 µs | 14.1 – 19.0 | 142 – 148 |
| `native_tree_walk` | 267 ns – 273 ns | 14.1 µs – 14.2 µs | 52.1 – 52.7 | – |
| `native_tree_walk_cold` | 5.42 µs – 5.62 µs | 22.5 µs – 22.6 µs | 4.01 – 4.17 | – |
| `native_unlink` | 2.64 µs – 3.00 µs | 4.29 µs – 4.36 µs | 1.45 – 1.63 | 5.76 – 6.43 |
| `vfat_create` | 120 µs – 122 µs | 174 µs – 176 µs | 1.44 – 1.45 | 2.39 – 2.43 |
| `vfat_fsync_append` | 854 µs – 921 µs | 1395 µs – 1403 µs | 1.52 – 1.63 | 1.41 – 1.53 |
| `vfat_lookup` | 417 ns – 442 ns | 688 µs – 689 µs | 1557 – 1654 | 5558 – 5586 |
| `vfat_lookup_cold` | 445 µs – 446 µs | 701 µs – 716 µs | 1.57 – 1.61 | – |
| `vfat_rand_read` | 238 ns | 15.4 µs – 15.7 µs | 64.6 – 66.1 | 348 – 405 |
| `vfat_rand_read_cold` | 70.2 µs – 71.2 µs | 92.3 µs – 94.1 µs | 1.30 – 1.34 | 6.92 – 7.26 |
| `vfat_rand_write` | 7.11 µs – 7.23 µs | 79.5 µs – 80.0 µs | 11.0 – 11.2 | 15.7 – 16.2 |
| `vfat_rand_write_cold` | 14.1 µs – 14.5 µs | 94.1 µs – 94.2 µs | 6.49 – 6.69 | – |
| `vfat_seq_read` | 1.65 µs – 1.79 µs | 7.46 µs – 7.93 µs | 4.43 – 4.52 | 31.7 – 36.1 |
| `vfat_seq_read_cold` | 26.4 µs – 45.6 µs | 1276 µs – 1441 µs | 31.6 – 48.4 | 33.3 – 55.5 |
| `vfat_seq_write` | 46.7 µs – 49.5 µs | 1273 µs – 1284 µs | 25.7 – 27.5 | 6.61 – 7.70 |
| `vfat_stat` | 352 ns – 357 ns | 141 µs – 143 µs | 400 – 401 | 1188 – 1714 |
| `vfat_tree_walk` | 417 ns – 422 ns | 22.9 µs – 23.1 µs | 54.6 – 54.9 | – |
| `vfat_tree_walk_cold` | 11.2 µs | 29.3 µs – 29.8 µs | 2.60 – 2.66 | – |
| `vfat_unlink` | 8.60 µs – 9.00 µs | 944 µs – 955 µs | 106 – 110 | 124 – 126 |

Nothing crashed or hung. Where MyOS is within 1.5 times of Linux: random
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

## Project layout

| Path | Contents |
| --- | --- |
| `src/main.zig` | Kernel entry (`kmain`), boot order, `print`/`log`/panic handling |
| `src/abi/linux.zig` | The user/kernel ABI (Linux's syscall numbers, error values and flags), imported by the kernel and by user programs (see [syscalls](syscalls.md)) |
| `src/arch/x86_64/` | GDT/TSS with the double-fault, NMI, debug and machine-check emergency stacks, IDT and interrupt entry, APIC, paging (`vmm`), context switch, syscall entry and the `sysretq`/`iretq` choice (`syscall`, `sysret`), per-CPU data behind the GS base (`percpu`), starting the other CPUs (`smp`), requests between CPUs (`ipi`), x87/SSE/AVX state (`fpu`), fault-tolerant user copies and UMIP/SMEP/SMAP (`usercopy`), speculation guards (`nospec`), the Meltdown check (`meltdown`), port I/O |
| `src/boot/limine.zig` | Limine boot protocol requests and responses |
| `src/drivers/` | Serial, PS/2 keyboard, HPET, the RTC, PCI with MSI-X, NVMe (`nvme`, its commands `nvme_cmd`, and the block device `nvme_block`), virtio-net |
| `src/firmware/acpi.zig` | ACPI table discovery and MADT parsing |
| `src/kernel/` | Physical memory (`pmm`, `page_bitmap`), heap, guarded kernel stacks (`kstack`), user memory (`vm_regions`, `user_memory`), threads and the scheduler, processes and their limits, signals, futexes, the random-number generator, ELF loading (`elf_image`, `elf`), the system calls (`syscall`, `uaccess`), the VFS, `/proc` (`procfs`), pipes, epoll and readiness, sockets (`socket`, `unix`, `netlink`), views and the network grant (`view`, `viewids`, `netgrant`), the page cache (`pagecache_core`, `pagecache`, `filemap`), the terminal, the vDSO's data (`vdso`), counters and the profiler (`stats`, `profile`) |
| `src/kernel/block/` | The block layer: devices and their registry, GPT partitions, nodes in `/dev`, a disk in memory, the recorder of writes for the crash replay |
| `src/kernel/net/` | The network stack (`stack`), TCP (`tcp`), packets, DHCP, fragment reassembly, route netlink's messages |
| `src/kernel/sync/` | Spinlocks, wait queues, mutexes and the timer queue; `src/kernel/timer.zig` drives the timers and provides sleep |
| `src/kernel/fs/` | Filesystems: `tarfs` (the initrd), `tmpfs` on `ramfs` (`/tmp`), FAT32 (`fat32`, mounted by `fatfs`), EROFS (`erofs`, `erofsfs`), myfs (`myfs/`, mounted by `myfsfs`), what volumes on disks share (`blockfs`), the system on a disk (`sysdisk`, `subtree`) |
| `src/vdso/` | The vDSO image every process maps |
| `src/kernel/debug/` | Assertions, small-buffer panic formatting, backtraces, ELF symbol lookup, log formatting |
| `src/assets/` | Console font (fetched, not committed) |
| `app/` | The system's programs, in Zig with the standard library: `bin/<name>.zig` (the shell, `init`, the commands), `util.zig` (system calls and helpers they share), `sh_words.zig` (the shell's parsing, tested on the host) |
| `tests/host/` | Host unit tests |
| `tests/kernel/` | In-kernel test suite, its kernel-side helpers, the crash scenarios and the QEMU fw_cfg reader |
| `tests/user/` | Ring 3 test programs, packaged as `/test/<name>` in the test initrd; their small runtime `lib.zig` (system calls, no standard library) and `linker.ld` |
| `tests/support/` | QEMU exit device helper for the test kernel |
| `tests/models/` | Models of the blocking protocols, checked in every order of their steps (see [testing](testing.md#model-checks)) |
| `tools/` | Tools that are not part of the OS. `tools/modelcheck/` is the model checker; `tools/syscall-survey/` measures which system calls a Linux program needs (`docs/linux-programs.md`); `tools/add-glibc/` adds the C library to a release image; `tools/bench/` compares speed with Linux; `tools/mkgpt/` writes a GPT; `tools/mkfat/` and `tools/mkerofs/` make FAT32 and EROFS volumes; `tools/mkfs-myfs/` and `tools/fsck-myfs/` make and check [myfs](filesystem.md) volumes; `tools/crash-replay/` replays a recorded run at every crash point; `tools/net-peer/` is the host's end of the network tests |
| `scripts/` | Build, run, test, release, CI install scripts and the GDB setup |
| `VERSION` | `<major>.<minor>` of the next release (see [releases](#releases)) |
| `linker.ld`, `limine.conf` | Kernel link layout (a position-independent executable linked at 0xffffffff80000000) and boot menu, which turns on KASLR |
| `.github/workflows/ci.yml` | CI (see [testing](testing.md#ci)) |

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
- **A longer section that may block:** a `Mutex` (`sync/mutex.zig`).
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
requests, whose checks are the three build-and-test jobs; a change of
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
  programs run, serve over the network and keep their data.) Versions below 1.0 are published as pre-releases.
- **Contents**: `myos-<version>.iso` (BIOS and UEFI, built with
  `-Doptimize=ReleaseSafe`), `myos-<version>-kernel.elf` (the same kernel
  with symbols, for backtraces) and `SHA256SUMS`. The release notes list the
  commits since the previous release.
- **Version in the kernel**: `-Dversion=<v>` sets the name in the boot banner
  (`MyOS <v> booting`); ordinary builds say `dev`.
- **Locally**: `scripts/build.sh --release <version>` writes the same files to
  `zig-out/release/`. It rebuilds `zig-out/bin` in ReleaseSafe mode, so run
  `zig build` afterwards to get the Debug binaries back.
- Pushes to other branches and pull requests run the tests but never release.
  Re-running the workflow on a commit that already has a version tag does
  nothing.
- **In the order of `main`**: the jobs of different pushes finish in any
  order, so a commit is released only if the newest release's commit is an
  ancestor of it. One that finishes after a newer commit was released is
  skipped: versions always go up along the history, and the release for
  the newer commit contains its changes too.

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
- **Formatting**: run `zig fmt src app tests build.zig`; `zig fmt --check` on the
  same paths should report nothing.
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
