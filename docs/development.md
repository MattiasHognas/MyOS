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
| podman | any | building niri for the scenario `desktop_niri` (`tools/niri/build.sh`, optional) |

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
scripts/install-qemu.sh ~/.local/qemu            # optional: builds 11.1.3 with virglrenderer 1.3.0, the versions CI uses (the packaged one is older)
export PATH=~/.local/qemu/bin:$PATH
scripts/install-mesa.sh ~/.local/mesa            # optional: CI's Mesa 26.3.2 (llvmpipe, lavapipe; needs llvm-20-dev, glslang-tools, python3-mako); MYOS_MESA=~/.local/mesa runs the GPU scenarios on it
scripts/install-kcov.sh ~/.local                 # optional, for coverage
```

`scripts/install-xorriso.sh <prefix>` builds the pinned xorriso the same
way, where the packaged one will not do.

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

`scripts/fetch-firmware.sh` downloads the device firmware MyOS's
drivers load from upstream `linux-firmware` at a pinned commit, each
file's checksum verified, with its licence, into `firmware/`, which is
not in the repository: the RTL8922AE's (`rtw89/`, 1.8 MiB) and the
NVIDIA GB20x's GSP firmware (`nvidia/`, 61 MiB). `scripts/build.sh` runs
it and puts the RTL8922AE's into `/usr/lib/firmware/` (not in the
`--package-test` image); offline it builds without it, with a warning.
NVIDIA's goes into no image: a machine with the card fetches it with
`firmware fetch` ([using](using.md#an-nvidia-card)), whose table
(`app/firmware.list`) pins the same files. `MYOS_NVIDIA_FIRMWARE=1
scripts/build.sh` puts it into the plain build's ISO all the same
(never a release's), for trying the driver on a card given to QEMU
without an installation first. The host tests that read the real
firmware files run when `firmware/` has them and are skipped otherwise;
CI fetches them once in its tools job (cached on the script), so they
run there, and the release's ISO is checked to hold the RTL8922AE's
with its licence and not NVIDIA's.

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
| `zig build fuzz-host --fuzz=<iterations>` | The host tests run for fuzzing ([testing](testing.md#fuzzing)). |
| `zig build debug-test-host` | Build the host tests for a debugger (`zig-out/bin/debug-unit-tests`). |
| `zig build test-kernel` | Compile the test kernel only (no QEMU). |
| `zig build check-frames` | Check that no kernel function has a stack frame near the size of a stack guard page, and in a Debug build that the functions on the deepest paths stay under their ceilings (see [testing](testing.md#stack-frame-check)). |
| `zig build check-models` | Model-check the kernel's blocking protocols (see [testing](testing.md#model-checks)). |
| `zig build check-dispatch` | Check that the normal kernel calls its syscall dispatcher directly (see [testing](testing.md#syscall-dispatch-check)). |
| `zig build test-qemu` | Package a test ISO and run the QEMU scenarios (listed in [testing](testing.md#qemu-integration-test-scenarios)). |
| `zig build test` | Host tests, the model checks, the stack frame and syscall dispatch checks and QEMU scenarios. |
| `zig build coverage` | Host tests under kcov; report in `zig-out/coverage/`. |
| `scripts/fetch-seed.sh` | Fetch the seed (Debian's first tree, [below](#the-seed-debians-first-tree)) into `zig-out/seed/seed.tar` from the "Seed" workflow's artifact (with `gh`) and check it against `tools/seed/seed.sha256`; does nothing when it is there, or when none is pinned; says what to do when there is none to fetch. `scripts/build.sh --package-test` then also makes `zig-out/test/os-seed.iso`, which the QEMU scenario `seed` boots. |
| `scripts/test-release.sh` | Build a release (`scripts/build.sh --release 0.0.0-test`), check its files (one ISO, the kernel with symbols, `SHA256SUMS`; nothing of Debian's on the ISO) and boot that ISO with the release kernel and an empty disk: the prompt from memory, `myos-install`, then the disk alone; and with the seed (`scripts/fetch-seed.sh`), Debian installed from that prompt, the boot into it, and a package `apt` installs ([testing](testing.md#ci)). |
| `tools/bench/run.sh [--cpus N] [--save] [--only NAME] [--myos-only] [--busy N]` | The benchmark (`tools/bench/bench.zig`) in a Linux guest and a MyOS guest under the same QEMU and KVM, the medians side by side ([below](#how-it-is-measured)). Needs KVM. |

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

`scripts/build.sh` runs `zig build` with the defaults before it packages.
`MYOS_KASLR=no scripts/build.sh` makes an ISO that loads the kernel at
its link address instead of a random one (for debuggers). An optimized
ISO is made by `scripts/build.sh --release <version>` (ReleaseSafe,
[below](#releases)).

`scripts/build.sh` and CI compare the tools on `PATH` with
`tools.versions` (`scripts/check-tools.sh [tool...]`): a difference is
a warning on a development machine and a failure in CI or with
`MYOS_STRICT_TOOLS=1`.

### Build outputs

| Path | Contents |
| --- | --- |
| `zig-out/bin/` | `kernel.elf`, `kernel-test.elf`, the system's programs (`bin-*`, put at `/usr/bin/<name>`), test programs (`test-*.elf`, at `/test/<name>` in the test image), the drivers that are processes (`driver-<name>.elf`, at `/usr/lib/myos/drivers/<name>`), `net-peer` (the host's end of the network tests), `mkgpt` (writes a GPT onto a disk image), `mkfat` (makes a FAT32 volume), `mkerofs` (makes an EROFS image), `mkfs-myfs` and `fsck-myfs` (make and check a [myfs](persistence.md#the-tools-mkfs-myfs-and-fsck-myfs) volume), `crash-replay` (replays a recorded run's block writes at every crash point: `docs/persistence.md`) |
| `zig-out/disk/nvme-test.img` | The QEMU tests' NVMe disk, 96 MiB with a GPT of four partitions (FAT32, EROFS and myfs volumes on three of them: [testing](testing.md#qemu-integration-test-scenarios)); `scripts/test-qemu.sh` boots each scenario with a copy of it |
| `os.iso`, `iso_root/`, `initrd/` | Bootable image and the files packed into it (from `scripts/build.sh`) |
| `disk.img` | The NVMe disk for `scripts/run-qemu.sh` (256 MiB, sparse; a new one is `MYOS_DISK_GIB` GiB where that is set, its `state` with the room, as for a Debian userland): a partition `root` holding the system's image (EROFS, the same tree as the initrd; written again by every build) and a partition `state` holding what the machine wrote (myfs; made once and kept: delete `disk.img` to start afresh). The command line in `limine.conf` names both (`root=LABEL=root state=LABEL=state`): the image is the root, and the state's directories are `/var`, `/home`, `/root` and, over the image's, `/etc` (`src/kernel/fs/sysdisk.zig`). Without the disk, or with one that has no such partitions, the system runs from the initrd and keeps nothing. |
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
| `--vfio ADDR` | Give the machine the host's PCI device `ADDR` (`01:00.0`), which the host has bound to `vfio-pci`: a real card for its driver process ([using](using.md#an-nvidia-card)). The machine has 4 GiB then, room for large BARs, and an IOMMU that shadows the card's mappings; the card's option ROM is not run. May be given more than once |
| `-- <args>` | Extra QEMU arguments |

It runs roughly:

```bash
qemu-system-x86_64 -M q35 -m 2G -cdrom os.iso \
  -bios /usr/share/edk2/x64/OVMF.4m.fd \
  -serial stdio -no-reboot -no-shutdown -enable-kvm -cpu host \
  -device intel-iommu,intremap=off \
  -drive file=disk.img,if=none,id=nvm,format=raw \
  -device nvme,serial=myos0001,drive=nvm
```

Kernel output goes to both the serial port (your terminal) and the QEMU
window. Keys come from the QEMU window (PS/2 keyboard) and from the serial
line (your terminal). `init` starts MyOS's `login` on the console; the
first login of a disk whose root has no password has one chosen, and
then it asks for it. After it, the shell (`/bin/sh`): pipelines,
redirection, `;`, `&&`, `||`, quotes and `$VARIABLES`; `cd`, `pwd`,
`export` and `exit` built in, and `ls`, `cat`, `echo`, `mkdir`, `rm`,
`ps`, `wc`, `head`, `nc`, `ping` and the rest in `/usr/bin` (`app/bin/`). When
the shell ends, the session ends and `init` starts `login` again.
Variables that last go in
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
either, MyOS runs from memory and says so before the first prompt, and
its console logs root in without a password: nothing written is kept
until it is installed.
Try it on an image file, never a disk of your own machine:

```bash
scripts/build.sh                      # makes os-install.iso
truncate -s 8G target.img             # 3.3 GiB at least, sparse
qemu-system-x86_64 -M q35 -m 1G -enable-kvm -cpu host -serial stdio \
  -cdrom os-install.iso -boot d \
  -drive file=target.img,if=none,id=t,format=raw -device nvme,serial=t1,drive=t \
  -device intel-iommu -netdev user,id=n \
  -device virtio-net-pci,netdev=n,disable-legacy=on,iommu_platform=on
```

At the prompt, `myos-install` lists the disks (size and model). It asks
which one, shows what is on it, and installs only when its name is
typed again; then it asks for root's password on the installed system,
typed twice (nothing typed: chosen at its first login).
`myos-install --list` lists them and stops.
`myos-install --disk nvme0n1 --yes-erase` asks nothing, which is for
tests, and `--root-password-file FILE` gives root's password. It
refuses a disk that is read-only, too small, or in use by the
running system. Then restart without the ISO, under UEFI or with
`-bios` left out for SeaBIOS:

```bash
qemu-system-x86_64 -M q35 -m 1G -enable-kvm -cpu host -serial stdio \
  -drive file=target.img,if=none,id=t,format=raw -device nvme,serial=t1,drive=t,bootindex=1 \
  -device intel-iommu -netdev user,id=n \
  -device virtio-net-pci,netdev=n,disable-legacy=on,iommu_platform=on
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

Only NVMe disks can be installed onto, and only the first NVMe
controller is used.

## Measured against Linux

Performance is measured under KVM against Linux on the same machine
([decisions](decisions.md#performance-is-measured-against-linux-on-the-same-machine);
the rules for a fair comparison are in
[research](research.md#measuring-fairly)). This section says how, and
where things stand.

### How it is measured

`tools/bench/run.sh [--cpus N] [--save] [--only NAME] [--myos-only] [--busy N]`
runs one static program (`tools/bench/bench.zig`) in a Linux guest and
a MyOS guest under the same QEMU and KVM, with the same CPUs (4 unless
`--cpus` says otherwise) and 1 GiB of memory, and prints the medians
side by side. It needs KVM.

What runs:

- **MyOS** is the test kernel's scenario "bench", built `-Doptimize=ReleaseSafe
  -Dbench=true`: optimized, with safety checks, assertions, UMIP, SMEP,
  SMAP, guard pages, user-copy checks and KASLR on, without the test
  kernel's poisoning and stack measuring, and with the sampling
  profiler. `BENCH_KERNEL_FLAGS` adds build options to it.
- **Linux** is the host's own kernel image
  (`/usr/lib/modules/$(uname -r)/vmlinuz`, or `$BENCH_LINUX_KERNEL`)
  with the benchmark as its `/init`, booted twice: with its default
  mitigations and with `mitigations=off`. It loads `cpuidle-haltpoll`,
  as MyOS polls before it halts, so wake-ups are compared like for
  like.
- The .NET workload (`tools/bench/dotnet`, compiled ahead of time and
  linked statically against musl) runs where the host has a .NET SDK,
  and the web servers of the test fixtures where they were built.
- The script builds ReleaseSafe into `zig-out/bin` and builds the
  ordinary Debug binaries again when it ends.

Each benchmark has a warm-up and five runs and reports their median,
lowest and highest; some also run as 2 and 4 copies at once, where the
time is per operation of one copy, so flat is perfect scaling.

Each virtual CPU is pinned to the first logical CPU of a physical core
of its own, and QEMU's other threads to the core after the last, for
both guests alike. Two virtual CPUs on the two threads of one core run
some 1.4 times slower, on and off from run to run. The pinning is left
out, with a message, without `taskset` or with fewer physical cores
than CPUs plus one.

What it writes, in `zig-out/bench/`:

| File | Contents |
| --- | --- |
| `compare.csv` | The table it prints: Linux, Linux without mitigations, MyOS, the ratio, and the 99th percentile of one call where a benchmark has one |
| `myos-profile.txt` | Where MyOS's time went (`/proc/profile`) |
| `myos-lockstat.txt` | MyOS's lock contention (`/proc/lockstat`) |
| `myos-syscalls.txt` | MyOS's system calls, counted and timed (`/proc/syscalls`) |
| `linux.log`, `linux-nomit.log`, `myos.log` | Each guest's output |

`--save` copies `compare.csv` to `tools/bench/results/<commit>.csv`.
Every run is compared with the newest kept results for the same CPU
count, as MyOS ÷ Linux so that the host's own drift cancels, and names
what is more than 10% worse. A commit that changes speed keeps its
results, so the next one is compared with it.

`--only NAME` runs the benchmarks whose name contains NAME, and
`--myos-only` leaves Linux out. `--busy N` keeps N threads of the
benchmark's own busy in plain loops, at the same priority, while it
runs: what a disk or a card gives with the CPUs taken. The profile
samples at 100 Hz, so one short benchmark gets about a dozen samples:
to profile one, loop it in
a local build of `bench.zig`.

What spread to expect, on the AMD Zen 5 development machine:

- Pinned, ten runs of `native_lookup` one after another gave medians
  within 2.5% of each other at each number of copies.
- One boot is not another: the same build gave `native_stat` 356 ns in
  one boot and 376 ns in the next. Two builds that differ only in code
  no benchmark runs differ by 1 to 2% on the names' benchmarks, by
  where the kernel's code and data come to lie.
- So a difference under about 3% between two trees says nothing from
  one boot. Build the two trees beside each other, boot them in turn,
  five or six boots a side, leave the first of each out, and compare
  the median of the boots' medians with the lowest and highest. Where
  a line still moves by 1 to 2% and runs none of the change, a third
  build that differs only in code not run tells layout from work.
- Linux's own times move by 1 to 3% between runs on an idle machine,
  and its cached lookups by up to 10%. On a busy machine everything
  moves by about 10%, which is why the comparison with the kept
  results flags only more than that.
- The benchmarks read from the disk (`_cold`) move by a third from run
  to run. `native_seq_write` is not comparable at any precision (one
  boot's five runs lie between 34 and 161 µs, and two runs' medians on
  one tree were 79 and 137 µs).
- `unlink` and `rename` with one copy come out at one of two values
  from boot to boot (`native_unlink` near 2080 or 2720 ns,
  `overlay_unlink` 2330 or 3030, `native_rename` 3300 or 3590), on the
  same build.
- For numbers that mean something: an idle host, the performance CPU
  governor and no turbo where they can be set.

A performance change is measured before and after, and the figures go
into the table below and into the pull request.

### Storage against Linux

Both guests get the same NVMe disk: a raw file
(`zig-out/bench/disk.img`) copied afresh from a template for every
boot, so every run starts with fresh filesystems. The template has four
partitions:

| Partition | Made by | Measured by |
| --- | --- | --- |
| myfs | `tools/mkfs-myfs` | MyOS, as `native_*` |
| ext4 | the host's `mkfs.ext4`, its tables written at once so that no lazy initialization runs while Linux is measured | Linux, as `native_*` |
| FAT32 | `tools/mkfat` | both, as `vfat_*` |
| EROFS | `tools/mkerofs`, holding the files the read benchmarks read | both, as `erofs_*` |

- The disk is `cache=none,aio=native`: QEMU opens the file with
  `O_DIRECT`, so the host's page cache is not a second cache under
  either guest and a cold read comes from the host's disk. The emulated
  disk reports a volatile write cache, so a guest's Flush becomes an
  `fdatasync` of the file on the host; both kernels send Flush for
  `fsync`, so `fsync` means "on the host's disk" in both.
  (`cache=writeback` would serve cold reads from the host's memory,
  `cache=unsafe` would make Flush free, `writethrough` and `directsync`
  would make every write synchronous.)
- Because a flush is an `fdatasync` of the image, the filesystem
  `zig-out/bench` lies on is part of the result: a flush took 0.75 ms
  from btrfs and 0.2 ms from a tmpfs, and a cold walk of a tree
  (`native_tree_walk_cold`, the same kernel) 1.46 ms from btrfs and
  1.30 ms from a tmpfs. Compare two trees only from the same
  filesystem.
- Linux's NVMe driver, FAT, EROFS and overlayfs are modules of the
  host's kernel, which `run.sh` puts into its initramfs; ext4 is built
  in.
- `overlay_*` is an overlay as an installed system's root is one: a
  new, empty directory of the native volume laid over the EROFS volume.
  Linux mounts overlayfs for it. MyOS's `mount` makes no overlay, so
  the test kernel lays it (`image_cases.benchOverlay`) and runs the
  program a second time for those benchmarks alone.
- The `_cold` benchmarks are measured after the volume was unmounted
  and mounted again, which drops its cached pages on both kernels
  (MyOS has no `drop_caches`). The overlay's cold listings are made by
  the test kernel laying the overlay afresh and starting the program
  again for each run.

The benchmarks, each a fixed amount of work per run (reads stop after
2 s of a run):

| Benchmark | What it does |
| --- | --- |
| `seq_write` | A 64 MiB file written in 64 KiB calls, then `fsync`; per call |
| `seq_read` | 64 MiB read back in 64 KiB calls |
| `rand_read` | 4 KiB `pread`s at random in a 32 MiB file |
| `rand_write` | 4096 `pwrite`s of 4 KiB over a 32 MiB file, then `fsync`; per write |
| `fsync_append` | 512 bytes appended and `fsync`ed, 128 times: a database's log |
| `create`, `stat`, `unlink` | 2000 files of 1 KiB in one directory |
| `rename`, `link` | Each of those files renamed in its directory, as `dpkg` puts what it unpacked in place; each given a second name there |
| `lookup` | `stat` of random names in a directory of 10 000 |
| `readlink`, `fstat`, `stat_noent` | The parts of that `stat`: `readlinkat` of its random names (the walk, refused with EINVAL), `fstat` of one of its files (the answer without the walk), `stat` of random names not there; every name asked for once beforehand |
| `tree_walk` | `getdents64` and `stat` of each of the 4368 entries of a tree three deep, each name from its directory's descriptor; per entry |
| `stat_up` | `stat("../x")` from an open directory of that tree, 4096 times |
| `stat_cwd` | `stat("x")` of the names in the working directory, a directory of that tree; with 2 and 4 copies the threads share it |
| `ls_bin`, `ls_lib` (overlay only) | What `ls -l` asks of the kernel (`getdents64` in a buffer of 32 KiB, `lstat` of each name, `readlink` of each link) for two directories of the upper layer merged with the image's, in the shape of a Debian userland's `/usr/bin` (227 files, 20 links) and `/usr/lib/x86_64-linux-gnu` (62 files, 38 links, 5 directories); per entry |

With 2 and 4 copies each thread has its own files or directory (the
large directory is shared).

Where it is not fair:

- ext4 is mounted with its defaults (`data=ordered`, barriers,
  `relatime`): it journals metadata only, and an `fsync` commits the
  journal. myfs copies data and metadata on write and checksums every
  block, and its `fsync` is a commit of the whole volume
  ([persistence](persistence.md#fsync)), so `fsync_append` and
  `rand_write` compare different promises; myfs's is the stronger.
- MyOS's page cache holds at most a quarter of the memory (256 MiB
  here), Linux's most of it. The files are sized so that what a cached
  benchmark reads fits in both, but Linux reads ahead and keeps more.
- The FAT32 and EROFS volumes are the very same bytes on both.

### Where things stand

MyOS ReleaseSafe with every protection on against Linux 7.3.8 with its
default mitigations, 4 CPUs and 1 GiB under KVM on the AMD Zen 5
development machine (Ryzen 9 9950X3D). Times are for one operation;
"÷" is MyOS's time divided by Linux's, so below 1 is faster than Linux.
Every figure with 4 CPUs in the tables below is from one full run of both systems
on one commit, with nothing else measuring on the machine: 2026-12-14,
commit dac3283 with the three probes `readlink`, `fstat` and
`stat_noent` added to `bench.zig`, `tools/bench/results/dac3283.csv`.
A row is a measurement of that run, not a promise about today: run the
benchmark before relying on one. A second full run on the same tree an
hour earlier agreed with it to within 10% on most rows; it differed by
more on `native_seq_write` with one copy (79 against 137 µs), the
overlay's cold listings (4.36 and 6.32 against 5.62 and 8.70 µs), and
`mmap_churn` with two copies (5.9 against 11.0 µs).

System calls, processes, memory and the network:

| Benchmark | MyOS | Linux | ÷ | MyOS, 4 copies | Linux, 4 copies | ÷ |
| --- | --- | --- | --- | --- | --- | --- |
| `clock_gettime` (through the vDSO) | 16.5 ns | 15.3 ns | 1.08 | | | |
| `clock_gettime_syscall` | 47 ns | 54 ns | 0.86 | | | |
| `getppid` | 33 ns | 30 ns | 1.10 | 33 ns | 31 ns | 1.08 |
| `signal_roundtrip` (a signal to oneself and back) | 529 ns | 502 ns | 1.05 | | | |
| `futex_pingpong` (two threads kept to one CPU) | 615 ns | 1.02 µs | 0.60 | | | |
| `pipe_pingpong` (between two processes) | 483 ns | 1.08 µs | 0.45 | | | |
| `fork_wait` | 9.74 µs | 13.4 µs | 0.73 | | | |
| `thread_create` (a thread started and joined) | 29.8 µs | 32.7 µs | 0.91 | | | |
| `page_fault` | 34 ns | 37 ns | 0.91 | 56 ns | 108 ns | 0.51 |
| `mmap_churn` (`mmap`, touch and `munmap` of a page) | 813 ns | 1.10 µs | 0.74 | 20.7 µs | 29.3 µs | 0.71 |
| `madv_dontneed` | 34 ns | 36 ns | 0.92 | 58 ns | 54 ns | 1.09 |
| `tcp_connect` (loopback) | 5.12 µs | 11.3 µs | 0.45 | 14.8 µs | 21.4 µs | 0.69 |
| `http_go` (one keep-alive connection on loopback, Go `net/http`) | 6.00 µs | 11.1 µs | 0.54 | 11.8 µs | 21.9 µs | 0.54 |
| `http_aspnet` (the same, ASP.NET Core) | 8.86 µs | 12.5 µs | 0.71 | 13.4 µs | 30.6 µs | 0.44 |
| `dotnet_alloc` | 2.2 ns | 2.2 ns | 1.00 | 3.7 ns | 3.7 ns | 1.00 |
| `dotnet_cpu` | 1.1 ns | 1.1 ns | 1.00 | 1.1 ns | 1.1 ns | 1.00 |
| `dotnet_threadpool` (a work item) | 61 ns | 73 ns | 0.84 | 209 ns | 194 ns | 1.08 |

How late a sleep ends (`sleep_late_*`: `clock_nanosleep` of 100 µs,
1 ms and 5 ms, the time past what was asked; 2026-12-15, one CPU's
run of 1000, 300 and 100 sleeps, the median and the 99th percentile):

| Sleep | MyOS | Linux |
| --- | --- | --- |
| 100 µs | 66 µs (p99 68) | 56 µs (p99 66) |
| 1 ms | 56 µs (p99 66) | 57 µs (p99 66) |
| 5 ms | 381 µs (p99 520) | 71 µs (p99 75) |

Both wait their timer slack, 50 µs, past the time asked. MyOS's sleeps
of a few milliseconds and more end some 300 µs later than Linux's, and
the time is not lost in MyOS. The kernel sets the TSC deadline for the
sleep's deadline exactly; from the timer interrupt to the thread back
in its system call takes MyOS about 7 µs. The interrupt itself comes
late: in most 5 ms sleeps some 325 µs after the deadline, in the rest
about 45 µs. That is the host waking up. The host core of the sleeping
virtual CPU goes to its deepest idle state on every 5 ms sleep under
both guests alike (the host's C3, which says 350 µs to leave it), but
under MyOS the other virtual CPUs sleep too, with no tick (CPU 0 wakes
once a second), and the whole host package goes deep; under Linux the
other virtual CPUs wake some 50 to 100 times a second each, which keeps
the package from it. With one idle MyOS CPU, not the sleeper's, woken
every 2 ms (an experiment, not how MyOS runs), `sleep_late_5ms` is 72
to 105 µs. It is the same without `cpuidle-haltpoll` in Linux's guest
(74 µs), and with KVM's own halt polling turned off for MyOS's virtual
CPUs (379 µs). A sleep of 1 ms or less is too short for the host to go
that deep. On a host whose idle states are shallower, or that is busy,
the two kernels come out alike.

`futex_pingpong` keeps both threads to one CPU, so that each hand-off
is a sleep, a wake-up and a switch on both kernels. Left free on two
CPUs, the two compared different work: Linux slept at every wait
(1.04 µs a round), MyOS almost never (77 ns a round, 99% of the waits
found the word changed before they were made, and the `futex` wakes
found nobody to wake). With the waiter surely asleep on another CPU,
the time from the word's change to the waiter running again is 177 ns
on MyOS and 500 ns on Linux, whose CPU leaves its polling idle task
through the scheduler.

Where the network's time goes with several copies (2026-12-14, commit
cf217fa, 8 CPUs, each case a loop of 15 s with `/proc/lockstat` and
`/proc/profile` read before and after): `tcp_connect` spends its time
spinning for the stack's one lock. That wait is 3% of the CPUs' busy
time with one copy, 57% with four and 69% with eight, and MyOS makes
about 180,000 to 220,000 connections a second however many copies
there are (Linux: 94,000 with one, 211,000 with four, 277,000 with
eight). The work done under that lock, some 5 µs a connection, is the
ceiling: one copy takes 5.4 µs a connection against Linux's 10.7, eight
44 µs against 29. `http_go` and `http_aspnet`, each copy on one
connection kept open, hardly take that lock (under 0.1% of the time);
what they wait for is the scheduler's lock, 17 to 21% of the CPUs' time
for `http_go` with four and eight copies.

With 8 CPUs and 8 copies (the same tree, the run after it,
`tools/bench/results/dac3283-8cpus.csv`):

| Benchmark | MyOS, 8 copies | Linux, 8 copies | ÷ |
| --- | --- | --- | --- |
| `getppid` | 34 ns | 32 ns | 1.06 |
| `page_fault` | 81 ns | 157 ns | 0.51 |
| `mmap_churn` | 30.4 µs | 62.7 µs | 0.49 |
| `madv_dontneed` | 81 ns | 67 ns | 1.22 |
| `tcp_connect` | 32.8 µs | 25.7 µs | 1.27 |
| `http_go` | 17.3 µs | 23.6 µs | 0.73 |
| `http_aspnet` | 17.3 µs | 32.1 µs | 0.54 |

Reads and writes:

| Benchmark | MyOS | Linux | ÷ | MyOS, 4 copies | Linux, 4 copies | ÷ |
| --- | --- | --- | --- | --- | --- | --- |
| `native_seq_read` | 1.39 µs | 926 ns | 1.50 | 1.57 µs | 930 ns | 1.69 |
| `native_seq_read_cold` | 37.4 µs | 15.8 µs | 2.37 | 59.3 µs | 23.2 µs | 2.55 |
| `native_rand_read` | 210 ns | 172 ns | 1.22 | 430 ns | 262 ns | 1.64 |
| `native_rand_read_cold` | 76.3 µs | 66.5 µs | 1.15 | 94.4 µs | 60.7 µs | 1.55 |
| `native_seq_write` | 137 µs | 12.2 µs | 11.21 | 156 µs | 29.8 µs | 5.22 |
| `native_rand_write` | 4.91 µs | 5.17 µs | 0.95 | 28.7 µs | 20.5 µs | 1.40 |
| `native_rand_write_cold` | 19.7 µs | 8.61 µs | 2.29 | | | |
| `native_fsync_append` (four copies after `fsync`s came to share a commit, on a42e8ab) | 707 µs | 661 µs | 1.07 | 1.36 ms | 1.22 ms | 1.11 |
| `erofs_seq_read` | 1.24 µs | 1.01 µs | 1.23 | 1.41 µs | 931 ns | 1.52 |
| `erofs_seq_read_cold` | 27.6 µs | 9.91 µs | 2.78 | 56.0 µs | 22.3 µs | 2.51 |
| `erofs_rand_read` | 206 ns | 184 ns | 1.12 | 413 ns | 248 ns | 1.66 |
| `erofs_rand_read_cold` | 73.3 µs | 66.1 µs | 1.11 | 82.7 µs | 60.1 µs | 1.38 |
| `vfat_seq_read` | 1.26 µs | 1.20 µs | 1.05 | 1.75 µs | 1.23 µs | 1.42 |
| `vfat_seq_read_cold` | 35.2 µs | 25.3 µs | 1.39 | 143 µs | 66.1 µs | 2.17 |
| `vfat_rand_read` | 236 ns | 184 ns | 1.28 | 501 ns | 283 ns | 1.77 |
| `vfat_rand_read_cold` | 74.7 µs | 70.5 µs | 1.06 | 291 µs | 64.7 µs | 4.49 |
| `vfat_seq_write` | 25.9 µs | 36.3 µs | 0.71 | 88.8 µs | 526 µs | 0.17 |
| `vfat_rand_write` | 8.35 µs | 5.57 µs | 1.50 | 28.3 µs | 20.3 µs | 1.39 |
| `vfat_rand_write_cold` | 14.3 µs | 12.0 µs | 1.19 | | | |
| `vfat_fsync_append` | 1.05 ms | 665 µs | 1.59 | 3.32 ms | 2.35 ms | 1.41 |

Names, in ns:

| Benchmark | MyOS | Linux | ÷ | MyOS, 4 copies | Linux, 4 copies | ÷ |
| --- | --- | --- | --- | --- | --- | --- |
| `native_stat` | 360 | 213 | 1.70 | 402 | 207 | 1.94 |
| `native_stat_up` | 295 | 167 | 1.77 | | | |
| `native_stat_cwd` | 261 | 152 | 1.72 | 321 | 162 | 1.98 |
| `native_lookup` | 392 | 230 | 1.70 | 393 | 213 | 1.84 |
| `native_lookup_cold` | 79 163 | 14 595 | 5.42 | | | |
| `native_readlink` | 276 | 184 | 1.50 | | | |
| `native_fstat` | 141 | 91 | 1.55 | | | |
| `native_stat_noent` | 338 | 169 | 2.00 | | | |
| `native_tree_walk` | 329 | 267 | 1.23 | | | |
| `native_tree_walk_cold` | 7422 | 5033 | 1.47 | | | |
| `native_create` | 3725 | 2826 | 1.32 | 20 332 | 3191 | 6.37 |
| `native_unlink` | 2018 | 2521 | 0.80 | 11 390 | 3190 | 3.57 |
| `native_rename` | 3270 | 4092 | 0.80 | 13 047 | 3779 | 3.45 |
| `native_link` | 2478 | 1881 | 1.32 | 10 038 | 1934 | 5.19 |
| `overlay_stat` | 368 | 286 | 1.28 | 423 | 286 | 1.48 |
| `overlay_stat_cwd` | 280 | 184 | 1.52 | 487 | 198 | 2.47 |
| `overlay_lookup` | 967 | 617 | 1.57 | 1825 | 303 | 6.02 |
| `overlay_readlink` | 277 | 220 | 1.26 | | | |
| `overlay_fstat` | 116 | 113 | 1.03 | | | |
| `overlay_stat_noent` | 343 | 206 | 1.67 | | | |
| `overlay_tree_walk` | 425 | 296 | 1.44 | | | |
| `overlay_create` | 3791 | 5183 | 0.73 | 28 040 | 5510 | 5.09 |
| `overlay_unlink` | 2392 | 3020 | 0.79 | 12 712 | 3812 | 3.33 |
| `overlay_rename` | 3788 | 5542 | 0.68 | 14 692 | 5250 | 2.80 |
| `overlay_link` | 2843 | 3245 | 0.88 | 11 534 | 3325 | 3.47 |
| `overlay_ls_bin` | 341 | 354 | 0.96 | 420 | 230 | 1.82 |
| `overlay_ls_lib` | 535 | 398 | 1.34 | 668 | 288 | 2.32 |
| `overlay_ls_bin_cold` | 5619 | 4534 | 1.24 | | | |
| `overlay_ls_lib_cold` | 8696 | 6962 | 1.25 | | | |
| `erofs_lookup` | 960 | 372 | 2.58 | 1843 | 215 | 8.59 |
| `erofs_lookup_cold` | 17 819 | 13 199 | 1.35 | | | |
| `erofs_readlink` | 367 | 184 | 2.00 | | | |
| `erofs_fstat` | 101 | 89 | 1.13 | | | |
| `erofs_stat_noent` | 404 | 170 | 2.37 | | | |
| `erofs_tree_walk` | 457 | 206 | 2.22 | | | |
| `erofs_tree_walk_cold` | 1109 | 1312 | 0.85 | | | |
| `erofs_stat_up` | 421 | 167 | 2.52 | | | |
| `erofs_stat_cwd` | 281 | 152 | 1.84 | 597 | 161 | 3.71 |
| `vfat_stat` | 507 | 343 | 1.48 | 5237 | 420 | 12.48 |
| `vfat_stat_up` | 403 | 219 | 1.83 | | | |
| `vfat_stat_cwd` | 441 | 193 | 2.29 | 5358 | 223 | 24.04 |
| `vfat_lookup` | 739 | 359 | 2.06 | 5796 | 539 | 10.76 |
| `vfat_lookup_cold` | 3375 | 432 336 | 0.01 | | | |
| `vfat_readlink` | 291 | 319 | 0.91 | | | |
| `vfat_fstat` | 137 | 90 | 1.53 | | | |
| `vfat_stat_noent` | 352 | 816 586 | 0.00 | | | |
| `vfat_tree_walk` | 714 | 415 | 1.72 | | | |
| `vfat_tree_walk_cold` | 1303 | 12 060 | 0.11 | | | |
| `vfat_create` | 12 817 | 116 281 | 0.11 | 93 778 | 455 616 | 0.21 |
| `vfat_unlink` | 10 952 | 7976 | 1.37 | 64 348 | 27 254 | 2.36 |

Notes on the names' table:

- `readlink`, `fstat` and `stat_noent` take apart a `stat` of the
  large directory: `readlinkat` of its names at random, which walks the
  path and is refused with EINVAL (the walk alone); `fstat` of one open
  file (the answer alone, without a walk); and `stat` of names at
  random that are not there. Every one of those names was asked for
  once, untimed, before them.
- With several copies the changes of names take turns at myfs's change
  lock, and lookups on EROFS and FAT32 at the volume's mutex; that is
  what the four-copy columns show ([locking](locking.md)).
- `overlay_lookup` with one copy has two values in a boot, near 530
  and near 950.
- Linux's FAT takes some 0.8 ms for each name that is not in the
  directory of 10,000, as much the hundredth time as the first.

Where a `stat` of a cached name spends its time, in ns, one copy, as
user 0: `newfstatat` of `/mnt/bench/c0/C0000000` and the 1999 files
beside it in turn, a path of four names with a mount at the first, myfs
against ext4 (2026-12-14, commit cf217fa, the median of three boots and
their range). The loop measured has its paths made beforehand and reads
no clock, so its call is 25 to 40 ns under `native_stat`'s in the table
above, on both systems alike.

| Part of the call | MyOS | Linux |
| --- | --- | --- |
| Into the kernel and out again (what `getppid` takes) | 33 | 32 |
| The path copied in | 31 | 24 |
| The walk: its start, the four names, its end | 146 | 77 |
| What the walk held let go | 1 | 9 |
| The attributes asked for, filled in and copied out | 104 | 49 |
| The whole call | 320 (320 to 389) | 182 (178 to 184) |

- MyOS's walk is its start, 35 (the root's mount held, whether the
  caller is checked), and the names, 111: 28 a name, 24 by the
  difference between a path of four names and a path of one, where
  Linux's is 10.
- MyOS's attributes are: what the walk found made a kind 12, the mount
  held again for the question 21, myfs's answer by the inode's number
  40 (49 for 10,000 names at random), the checks after it and the
  structure filled in 21, the copy out 9. Linux's are ext4's answer
  18, two structures cleared 21, the fill and the copy out 10.
- MyOS's parts are from the time-stamp counter read at each part's end
  in a local build, looped 48 million times (18 reads a call, 51 ns
  together, taken out again: a part is right to about 5 ns). Linux's
  are from `perf` in the guest (`cpu-clock` at 5 kHz with call chains,
  49,000 samples of the same loop, its shares times the loop's 188 ns),
  and agree to 10 ns with differences between calls timed without it:
  `getppid`, `readlinkat` of the same files (which walks the path and
  then refuses) and the same `stat` from the files' own directory.

What an object held with the name, saying the file's attributes, would
take out of MyOS's call: the filesystem's answer, 35 of its 40 ns, for
certain, and with it the second hold of the mount and the checks after
the answer, 60 at most: a quarter to under a half of the 139 ns between
the two systems. The walk, 69 ns of them, is not shortened by it.

The same loops on the other volumes, and the calls beside them, MyOS
before Linux in each cell:

| Call | myfs; ext4 | The overlay | EROFS |
| --- | --- | --- | --- |
| `stat`, 2000 files in turn (the overlay's are of its upper layer) | 320; 182 | 332; 263 | 324; 178 |
| `stat` of 10,000 names at random, the path made each time | 367; 194 | 509; 283 | 506; 192 |
| The walk alone (`readlinkat` of the files in turn) | 227; 134 | 226; 175 | 229; 135 |
| `fstat` | 120; 71 | 121; 89 | 82; 69 |
| `stat` of a name that is not there | 278; 119 | 290; 154 | 287; 119 |

- On the overlay Linux pays for its two layers in the walk and in the
  attributes, and MyOS's walk costs what it costs on myfs: the 70 ns
  between the two for a file of the upper layer are in the walk and in
  myfs's answer (50 there).
- On EROFS a `stat` of files in turn is as on myfs, but the answer for
  an inode at random is 185 ns of the 506: it is read from the volume's
  cached pages under the volume's mutex each time. There the object
  would take out some 200 of the 314 ns between the two.
- A name that is not there costs MyOS 50 to 60 ns more than the walk
  alone; on Linux it costs less than the walk of a name that is there.

Other things measured:

| What | MyOS | Linux | When |
| --- | --- | --- | --- |
| `dpkg`'s part of `userland install debian` (69 packages; KVM, 2 CPUs, 1 GiB, a ReleaseSafe test kernel) | 2.76 to 2.90 s | 2.50 to 2.54 s (the same packages by the same program over ext4, measured 2026-12-09) | 2026-12-14, 6f53a74 |
| A process of Debian's `sleep`, of eight at once | 138 kB | 151 kB (107 and 44 of page tables) | 2026-12-09 |
| A process of Debian's `bash -c`, of eight (less its `sleep`) | 615 kB | 320 kB | 2026-12-09 |

The install is measured in the scenario `userland`, its session cut to
one plain install, with `/proc/syscalls` read before and after (it
times one call in 64). The memory is `MemFree` of `/proc/meminfo`
before and after starting the eight from Debian's `dash` in the
scenario `seed` (a Debug test kernel under TCG, 1 GiB); Linux's is
`Private_Clean` + `Private_Dirty` of `smaps_rollup` and `VmPTE` summed
over the same eight in a `chroot` of the seed's tree. MyOS's figure has
the kernel's own pages for each process in it (16 KiB of kernel stack,
the `Process`), Linux's has not.

The .NET programs on the installed Debian are measured
[below](#net-on-the-installed-debian).

### Permissions

User 0 with its capabilities is not checked: a walk asks once whether
its caller is, and reads nothing kept. Another user's walk reads each
directory's permission bits and owner from its entry in the cache of
names and asks no filesystem
([decisions](decisions.md#a-directorys-permission-bits-and-owner-are-kept-with-its-name)).
`tools/bench` runs as user 0. The figures for a checked user are from a
local build of `bench.zig` that runs each storage benchmark as user 0
and with `setfsuid(1000)` in turn, twice a boot; it is not in the tree.

What user 1000 pays beside user 0, in ns, MyOS alone, medians over
several boots (2026-12-14):

| Benchmark | User 0 | User 1000 | Commit |
| --- | --- | --- | --- |
| `native_stat` | 353 | 410 | 21914c2 |
| `native_stat`, 4 copies | 391 | 445 | 21914c2 |
| `native_lookup` | 381 | 434 | 21914c2 |
| `native_lookup`, 4 copies | 388 | 443 | 21914c2 |
| `native_stat_cwd` | 261 | 274 | 21914c2 |
| `native_stat_up` | 300 | 332 | 21914c2 |
| `native_tree_walk` | 330 | 370 | 21914c2 |
| `native_create` | 3566 | 3585 | 07744f1 |
| `native_create`, 4 copies | 21 061 | 22 665 | 07744f1 |
| `native_unlink` | 1808 | 1864 | 5d9eb28 |
| `overlay_stat` | 369 | 433 | 6653e2f |
| `overlay_stat_cwd` | 285 | 297 | 21914c2 |
| `overlay_lookup`, 4 copies | 1839 | 1768 | 6653e2f |
| `overlay_tree_walk` | 424 | 488 | 21914c2 |
| `overlay_create` | 3748 | 3753 | 07744f1 |
| `overlay_create`, 4 copies | 27 571 | 31 333 | 07744f1 |
| `erofs_stat_up` | 416 | 485 | 6653e2f |
| `erofs_stat_cwd` | 278 | 290 | 21914c2 |
| `vfat_stat_up` | 404 | 439 | 6653e2f |
| `vfat_stat_cwd` | 433 | 454 | 21914c2 |

On a path of four directories user 1000 is 50 to 60 ns from user 0, the
four decisions (`permission.zig`), and with four copies no further:
nothing shared is taken. A directory of an EROFS volume mounted alone
is not in the tree of held directories, so `..` from it is walked from
the root by names, which is why `erofs_stat_up` gains nothing from what
is kept.

### The framebuffer, write-combining

The kernel maps the framebuffer write-combining through the PAT
(`src/arch/x86_64/pat.zig`), and the console scrolls by drawing again,
from the characters it keeps, each cell that changes
([decisions](decisions.md#linuxs-pat-the-framebuffer-write-combining-and-a-console-that-does-not-read-the-screen)).

The test kernel's case "framebuffer: time to fill and to scroll the
screen" (`tests/kernel/fb_cases.zig`) measures it and checks nothing of
the time: a line as wide as the screen printed at its bottom, which
scrolls it; a scroll alone; and a fill of the whole screen, 32 of each,
the median and the fastest in µs. Its lines differ in every cell, the
most a scroll can have to draw. Run it with:

```bash
MYOS_TEST_CASES=framebuffer scripts/test-qemu.sh tests_kvm
```

A screen of 1280 by 800 at 32 bits (4000 KiB), the Debug test kernel,
the AMD Zen 5 development machine, 2026-12-13, median (fastest) in µs:

| | A line and its scroll | A scroll | A fill |
| --- | --- | --- | --- |
| KVM | 331 (318) | 322 (308) | 286 (282) |
| TCG | 2681 (2588) | 2575 (2487) | 3015 (3011) |

What QEMU can and cannot show here:

- Under KVM on an AMD host the guest's PAT counts, so write-combining
  is real. A scroll that copied the write-combining screen onto itself
  took 11.3 ms, 220 times the 51 µs of the same copy in cached memory,
  which is why the console does not read the screen.
- Writing gains nothing measurable there: the framebuffer is the host's
  ordinary memory. KVM does not apply the guest's MTRRs, which make the
  PCI hole uncached on a real machine (the boot log says so:
  `info(pat): framebuffer at 0xfd000000, 4000 KiB: mapped
  write-combining; the MTRRs say uncached there; so it is
  write-combining`), so what write-combining gains on real hardware is
  not measured.
- TCG ignores memory types: its numbers are the code's own cost.

### A network card whose driver is a process

The HTTP benchmarks (`http_go`, `http_aspnet`) run on loopback and never
reach a card, so two benchmarks cross one: `tcp_rx_host`, nanoseconds
per 64 KiB the host's `net-peer` sends on one connection, and
`udp_rtt_host`, a 64-byte datagram to `net-peer`'s echo and back. With
`BENCH_NIC=e1000e`, `tools/bench/run.sh` gives the machine an e1000e
instead of a virtio-net card, and Intel's IOMMU (`-device
intel-iommu,intremap=on`, `kernel-irqchip=split`) without which the
driver is not started. Under KVM, `--myos-only`, medians of five
rounds; "ring 0" is the tree before the move (85818b0), with the same
IOMMU on the machine:

| Benchmark | Ring 0, 4 CPUs | Ring 3, 4 CPUs | ÷ | Ring 0, 1 CPU | Ring 3, 1 CPU | ÷ |
| --- | --- | --- | --- | --- | --- | --- |
| `udp_rtt_host` | 25.2 µs | 29.5 µs | 1.17 | 83.9 µs | 29.7 µs | 0.35 |
| `tcp_rx_host` | 637 µs | 592 µs | 0.93 | 793 µs | 593 µs | 0.75 |

(Of three 4-CPU runs of ring 3, one gave 34.0 µs and 620 µs.)

- Throughput is not lost: frames come in batches (in one 4-CPU run,
  224,040 frames received in 84,562 `NET_KICK`s, and the ring never
  full), and the driver's thread does the stack's work for them.
- A packet's time is about 4 µs more with four CPUs: the wake of the
  driver's thread and the two copies. An MMIO access costs the same
  from either ring (about 5.4 µs, a VM exit: 1,000 reads of `STATUS`
  took 21.3 M cycles from ring 0, 24.0 M from ring 3).
- What decides a packet's time under QEMU is whether its answer waits
  for the card's interrupt. Timed in the driver, the answer is in the
  receive ring 1.6 µs after the frame went out (the tail register
  written), but its interrupt comes about 55 µs after that, as late
  with every CPU kept polling as with them halted: not a CPU's wake-up
  but QEMU's e1000e holds back an interrupt
  that follows the last one closely (its interrupt moderation). Ring 0
  with four CPUs mostly did without it (60,000 frames in 13,472
  interrupts): the card's thread gave a frame to the stack before it
  wrote the ring's tail and looked once more, and by then the program
  on another CPU had sent the next frame and its answer was in. With
  one CPU that overlap cannot happen, and ring 0 takes 83.9 µs. So the
  driver in a process looks at its receive ring once after it sends
  and tells the kernel at once of what it found (`answerSoon` in
  `drivers/driver_proc.zig`): before that, it took 85.7 µs with four
  CPUs and 85.2 µs with one. Linux does the like with NAPI (a card's
  queue polled until empty, its interrupt off meanwhile) and with
  busy polling (`SO_BUSY_POLL`, the card's queue polled from the
  waiting socket); DPDK polls and takes no interrupt at all.

The virtio-net card's driver is a process the same way. Since that
needs an IOMMU, `tools/bench/run.sh` gives MyOS's machine Intel's
(`-device intel-iommu,intremap=off`) and the card
`disable-legacy=on,iommu_platform=on`; Linux's machine has neither.
Under KVM, `--myos-only`; "ring 0" is the tree before the move,
without an IOMMU (medians of three runs):

| Benchmark | Ring 0, 4 CPUs | Ring 3, 4 CPUs | ÷ | Ring 0, 1 CPU | Ring 3, 1 CPU | ÷ |
| --- | --- | --- | --- | --- | --- | --- |
| `udp_rtt_host` | 58.5 µs | 70.8 µs | 1.21 | 68.3 µs | 69.9 µs | 1.02 |
| `tcp_rx_host` | 197 µs | 184 µs | 0.93 | 215 µs | 207 µs | 0.96 |
| `http_go`, 1 / 2 / 4 threads | 6448 / 8702 / 11646 | 6428 / 9930 / 11655 | | | | |
| `http_aspnet`, 1 / 2 / 4 threads | 8671 / 11569 / 13480 | 9273 / 11128 / 13876 | | | | |

(The 1-CPU columns and the experiments below are single runs; the
1-CPU ring 3 run was before the change below that leaves the device
untold.)

- The HTTP benchmarks run on loopback and do not cross the card; they
  are unchanged within the runs' spread.
- Throughput is not lost: frames come in batches (in one run, 399,693
  frames in 40,509 `NET_KICK`s, the ring never full).
- On one CPU the move costs 1.6 µs a round trip.
- The link is read only on the configuration's own interrupt (MSI-X
  entry 1). Read on every interrupt, it cost 5.5 µs a round trip
  (79.3 µs): a read of the device's configuration is a VM exit.
- The device is not told of buffers when it says it needs no telling
  (`VIRTQ_USED_F_NO_NOTIFY`): 73.8 µs and 193 µs before that.
- Where a round trip's time goes, timed at each step with the TSC
  (means over some 25,000 round trips at four CPUs, in µs after the
  stack handed the frame on):

  | Step | Ring 0 | Ring 3 |
  | --- | --- | --- |
  | the driver has the frame | 0 | 0.5 |
  | the device told (its queue's register written) | 3.2 | 3.6 |
  | the answer's interrupt | 53.6 | 60.1 |
  | the card's thread runs | 55.3 | 62.0 |
  | the frame delivered to the stack, its reader woken | 57.0 | 64.7 |
  | the round trip, as the program saw it | 62.9 | 70.8 |

  Ours is 1.7 µs: the driver's wake, the copies and its system calls.
  The other 6 µs are the device's, between being told and the
  interrupt (one run each, so ring 0 here is 62.9 µs, not the median
  58.5): with translation on, QEMU takes each of the device's accesses
  to its queues and buffers through its emulated IOMMU. With the IOMMU on the machine but not
  translating (ring 0, the card with `iommu_platform=on`), the
  interrupt comes at 53.6 µs and the round trip takes 62.9 µs, as
  without one. A hardware IOMMU caches translations; this is a cost of
  the emulated one. Nor is it where the threads run: with the program
  and the driver both kept to CPU 0, 70.1 µs. Ringing the device's
  doorbell from the sender's system call would save the 0.5 µs of the
  driver's wake, and would put the device's queues in the kernel.

### An input device whose driver is a process

The `input` scenario times keys from the device's interrupt to the
program's read: `/test/evdev` asks for the monotonic clock's stamps
(`EVIOCSCLOCKID`), the host presses and lets go of a key 20 times
(0.03 s apart) on the PS/2 keyboard and then on the virtio keyboard,
and for each of the 40 events the program takes its stamp from the
time it read it. Under KVM (`MYOS_INPUT_CPU=host MYOS_INPUT_CPUS=1
scripts/test-qemu.sh input`), one CPU, three runs each; "ring 0" is
the tree before the move, whose virtio keyboard is not behind the
IOMMU:

| Keyboard | Ring 0: least / median / most | Ring 3: least / median / most |
| --- | --- | --- |
| virtio, run 1 | 22 / 26 / 55 µs | 29 / 37 / 73 µs |
| virtio, run 2 | 21 / 27 / 56 µs | 33 / 59 / 83 µs |
| virtio, run 3 | 22 / 29 / 57 µs | 28 / 38 / 76 µs |
| PS/2 (in the kernel in both) | 14 / 28 to 31 / 61 µs | 12 / 31 to 36 / 67 µs |

A key takes some 11 µs more, well below what a person notices (a frame
at 60 Hz is 16,700 µs). Where they go, timed in one run with stamps
in the kernel and in the driver (medians of 40 interrupts):

- The interrupt to the driver's thread back from its wait: 13 µs. In
  ring 0 the handler read the ring at once; here the kernel wakes the
  thread and switches to the process.
- The used ring read and the events put in the shared ring: 0.8 µs.
- The device told of the buffers given back (its queue's notify
  register written): 9.3 µs, a VM exit in which QEMU reads the queue
  through its emulated IOMMU. Ring 0 wrote it too, without the IOMMU.
- With one CPU the program reads only once the driver's thread has
  gone back to waiting, so the notify is on the way. Telling the
  kernel at the packet's end, before the notify, brought the driver's
  part from 13 to 3.6 µs but the key's time stayed at 38 µs.

The USB keyboard is timed the same way in the `usb` scenario: once the
xHCI driver has been killed and started again, `/test/evdev
usb-latency` has the keyboard open and the host presses and lets go of
a key 20 times, 0.03 s apart. Under KVM (`MYOS_USB_CPU=host
scripts/test-qemu.sh usb`), one CPU, four runs of each taken in turn;
"ring 0" is the tree before the move, with the same test:

| USB keyboard | Ring 0: least / median / most | Ring 3: least / median / most |
| --- | --- | --- |
| run 1 | 35 / 58 / 78 µs | 49 / 86 / 127 µs |
| run 2 | 32 / 45 / 69 µs | 37 / 84 / 101 µs |
| run 3 | 32 / 42 / 63 µs | 35 / 52 / 112 µs |
| run 4 | 38 / 48 / 60 µs | 51 / 66 / 100 µs |

A key takes some 28 µs more. The runs vary more than the difference
between the two at times: the machine ran other work beside them.
Where it goes, timed in two runs with stamps in the kernel and in the
driver (medians of 20 to 40 interrupts):

- The interrupt to the driver's thread back from its wait: 13 to 20 µs.
- The events read off the event ring and put in the shared ring: 1 to
  1.7 µs.
- The endpoint armed again, its doorbell written: 17 to 23 µs. QEMU
  reads the new request then, through its emulated IOMMU; the
  controller in ring 0 was passed through it untranslated.
- The event ring handed back (its dequeue pointer written): 8.5 to 8.8
  µs. The pointer's upper half is written only when it changes, which
  saved one write of this on every key.
- The kernel told (`INPUT_KICK`), the events given to evdev: 5 to 7 µs.

With one CPU the program reads only once the driver's thread waits
again, so everything the driver does for a key comes before it; in
ring 0 the interrupt handler wrote the same two registers (and the
pointer's upper half besides) before the program ran.
### IP over a second device

The stack keeps addresses, routes and an ARP table for each interface
(`eth0` and `wlan0` alike), and every datagram it sends is routed:
longest prefix, then the default route of the lowest metric. Under
KVM, `--myos-only`, four CPUs, the virtio-net card; "before" is the
tree with one interface (6cf6152). The card's benchmarks are single
runs; the HTTP ones medians of three runs of each tree, taken in turn:

| Benchmark | Before | After |
| --- | --- | --- |
| `udp_rtt_host` | 70.9 µs | 71.0 µs |
| `tcp_rx_host` | 186 µs | 181 µs |
| `http_go`, 1 / 2 / 4 threads | 6850 / 10034 / 11899 | 6598 / 8497 / 11362 |
| `http_aspnet`, 1 / 2 / 4 threads | 8696 / 12346 / 15250 | 9179 / 11577 / 15167 |

- Through the card nothing changed: the route is looked up in a few
  interfaces' entries, and loopback before any of them.
- The HTTP benchmarks run on loopback; their runs spread as widely as
  the two trees differ. `http_go` with two threads falls in two groups
  in both trees (about 8,400 and about 10,100 requests a second):
  before, one run of three gave 9,142; after, two of three gave about
  8,450. A first run of the tree before gave 7,638 / 9,142 / 13,812
  and 11,047 / 12,377 / 15,844, well above every later run of either.

### Mappings made one request at a time

What a driver in a process given the page cache's own pages costs on
the IOMMU's side: a mapping (`iommu.Window.map`: bus addresses taken,
each page held, the entries written) and its unmapping (the entries
made not present, one range invalidation waited for, each page let go
of). `tests/kernel/iommu_cases.zig` times 200 of each with the TSC, in
the `userdriver` scenarios under KVM with a ReleaseFast test kernel
(`zig build test-kernel -Doptimize=ReleaseFast`, then
`MYOS_USERDRIVER_CPU=host,+invtsc scripts/test-qemu.sh userdriver`, and
`userdriver_amd`); QEMU 11.1, medians of three runs, in µs:

| Pages | VT-d: map / unmap | AMD-Vi: map / unmap |
| --- | --- | --- |
| 1 | 0.18 / 6.3 | 5.9 / 5.9 |
| 16 | 0.28 / 6.4 | 5.7 / 5.7 |
| 512, apart | 2.5 / 9.3 | 7.6 / 7.7 |
| 512, one run as a 2 MiB leaf | 2.2 / 8.1 | 7.5 / 7.4 |
| 16 maps of a page, unmapped as one batch | 15.7 in all | 95 in all |

- An invalidation costs one exit to QEMU, about 6 µs, whatever its
  size: VT-d's goes through its invalidation queue (the descriptor and
  an invalidation wait, the tail register written once, the wait's
  word in memory spun on), AMD-Vi's through its command buffer (the
  command and a COMPLETION_WAIT, the tail written once). Through
  VT-d's registers (what a unit without a queue uses) a page-selective
  invalidation costs 14.2 µs, three exits; an AMD-Vi command and its
  wait each told with a read of the head and a write of the tail, 19.5
  µs.
- QEMU's `amd-iommu` says it caches entries that are not present
  (NpCache), so each mapping is invalidated too: AMD-Vi's map is an
  invalidation. AMD's own IOMMUs do not say so.
- Past the invalidation, the time goes on the pages held and let go
  of (`pmm.share`, `pmm.release`: an atomic operation each, some 4 ns),
  which a 2 MiB leaf does not save; its gain is QEMU's, which
  translates the device's accesses to it with one cached entry.
- On hardware an invalidation through the queue is of the order of a
  microsecond, so the cost there is the pages' and the entries'.

## Room on the kernel stack

A kernel stack is 16 KiB
([decisions](decisions.md#the-kernel-stack-is-16-kib)). What holds a
deep path under it:

| Guard | Limit | Where |
| --- | --- | --- |
| A test run's deepest stack use | 12 288 bytes fails the run | `MYOS_STACK_PEAK`, `MYOS_STACK_PEAK_GROWING` and `MYOS_IRQ_STACK_PEAK` in a scenario's output, checked by `scripts/test-qemu.sh` |
| The same, as a note before it is a failure | over 11 300 bytes in `tests_kvm` prints a note (`MYOS_STACK_NOTE_AT`) | `scripts/test-qemu.sh` |
| One frame of the kernel's own code | over 2048 bytes fails (`MYOS_FRAME_KERNEL_LIMIT`); any frame over 4088 fails (`MYOS_FRAME_HARD_LIMIT`), over 2048 warns (`MYOS_FRAME_SOFT_LIMIT`) | `zig build check-frames` (`scripts/check-frames.sh`) |
| Each function on the deepest paths | a ceiling of its own, in a plain Debug build | `scripts/frame-ceilings.txt`, read by `check-frames` |

How each is checked is in [testing](testing.md#stack-frame-check).

How the peak and the frames are measured:

- **The peak.** The test kernel measures how much of each kernel stack
  was used (`-Dstack-usage`, always on in the test kernel) and prints
  the deepest at the end of a run. `MYOS_STACK_PEAK_GROWING` is the
  same with the deepest allocation having grown the heap. Frames are
  largest in a Debug build, where every value has a place of its own
  in its function's frame, so Debug is where the peak is watched.
- **The chains.** `zig build test-kernel -Dstack-probe=true`, then
  `scripts/test-qemu.sh tests_kvm` (and the scenario `userland` for
  the boots into Debian): every function measures how deep the stack
  is, and `MYOS_STACK_PROBE` at the end of each boot's output lists the
  deepest paths by system call, test case and kernel thread, each frame
  with its depth and size ([debugging](debugging.md)). The probe's
  frames are a little larger than a plain build's, and a peak with it
  some 850 bytes higher.
- **One frame.** `objdump -d zig-out/bin/kernel.elf`, the function's
  largest `sub $N,%rsp`. A ceiling in `scripts/frame-ceilings.txt` is
  the frame as measured plus about 10% (at least 32 bytes), rounded up
  to a multiple of 16; a frame that grew without a reason is split, not
  given a higher ceiling.

Where the peaks stand (2026-12-15, a Debug test kernel
under KVM on my machine; CI's emulator measures some 500 bytes more):

| Run | Deepest stack use, bytes |
| --- | --- |
| The in-kernel suite (`tests_kvm`, 303 cases), `MYOS_STACK_PEAK` | 10 696 |
| The same, `MYOS_STACK_PEAK_GROWING` | 11 272 |
| The scenario `userland`, the boot into Debian (`userland_debian`) | 11 152 |

The deepest chain today, with the probe (10 712 bytes), is a page of a
file read from myfs under a path's copy from user memory, in
`faccessat`:

1. The system call copies the path from the program
   (`syscall.accessChecked`, `Path.fromWalkInto`,
   `uaccess.copyStringFromUser`): 3150 bytes deep.
2. The copy faults on a page of a mapped file, and the fault is
   resolved on the same stack (`idt.userPageFault`,
   `user_memory.handleFault`, `filemap.fill`): 4650.
3. myfs reads the file's block (`myfsfs.objectRead`,
   `Volume.findExtent`, `Tree.load`): 7650.
4. The tree's node is read through the page cache
   (`blockfs.Cached.devRead`, `pagecache_core` `readPlain`, `getPage`,
   `claimRead`), which takes a page (`pmm.alloc`) and drops a spinlock
   with the lock order's check on: 10 712.

The next ones with the probe: an `open` of `/proc/<pid>/status` (10 568,
the text formatted under an allocation that grows the heap), a lookup
in EROFS read cold on a test's own thread (10 440), the page cache's
syncer writing a file's pages into myfs's tree (10 424), a `utimensat`
that copies a link of the image up through the overlay into myfs
(10 376), and a view's move that binds a directory (10 328).

## Project layout

| Path | Contents |
| --- | --- |
| `src/main.zig` | Kernel entry (`kmain`), boot order, `print`/`log`/panic handling |
| `src/abi/linux.zig` | The user/kernel ABI (Linux's syscall numbers, error values and flags), imported by the kernel and by user programs (see [syscalls](syscalls.md)) |
| `src/arch/x86_64/` | GDT/TSS with the double-fault, NMI, debug and machine-check emergency stacks, IDT and interrupt entry, APIC, paging (`vmm`), context switch, syscall entry and the `sysretq`/`iretq` choice (`syscall`, `sysret`), per-CPU data behind the GS base (`percpu`), starting the other CPUs (`smp`), requests between CPUs (`ipi`), x87/SSE/AVX state (`fpu`), fault-tolerant user copies and UMIP/SMEP/SMAP (`usercopy`), speculation guards (`nospec`), the Meltdown check (`meltdown`), port I/O |
| `src/boot/limine.zig` | Limine boot protocol requests and responses |
| `src/drivers/` | Serial, PS/2 keyboard, HPET, the RTC, PCI with MSI (`msi`) and MSI-X and the registry that binds drivers to the devices found, the driver interface (`driver.zig`) the e1000e is written against and the same interface for a driver that runs as a process (`driver_proc`, over the calls of `pcidev_uapi`), the IOMMU (`iommu`, over Intel's `vtd`, its tables and registers `vtd_core`, and AMD's `amdvi`, its tables, commands and events `amdvi_core`), NVMe (`nvme_driver`, and `nvme_main`, its program: it runs as a process; its commands `nvme_cmd`), virtio-net, the e1000e (and `e1000e_main`, its program: it runs as a process), virtio-input (and `virtio_input_main`: likewise), USB (`xhci`, `hid`, and `xhci_main`: likewise), the keyboards' key codes (`keymap`) |
| `src/firmware/acpi.zig` | ACPI table discovery and MADT parsing |
| `src/kernel/` | Physical memory (`pmm`, `page_bitmap`), heap, guarded kernel stacks (`kstack`), user memory (`vm_regions`, `user_memory`), threads and the scheduler, processes and their limits, signals, futexes, the random-number generator, ELF loading (`elf_image`, `elf`), the drivers that are processes, started and started again (`driver_programs`), a PCI device handed to a process (`pcidev`), a network card whose driver is one (`pcinet`) and the input devices whose driver is one (`pcinput`), the system calls (`syscall`, `uaccess`), the VFS, `/proc` (`procfs`), pipes, epoll and readiness, sockets (`socket`, `unix`, `netlink`), views and the network grant (`view`, `viewids`, `netgrant`), the page cache (`pagecache_core`, `pagecache`, `filemap`), the terminal, the vDSO's data (`vdso`), counters and the profiler (`stats`, `profile`) |
| `src/kernel/block/` | The block layer: devices and their registry, GPT partitions, nodes in `/dev`, a disk in memory, the recorder of writes for the crash replay |
| `src/kernel/net/` | The network stack (`stack`), TCP (`tcp`), packets, DHCP, fragment reassembly, route netlink's messages |
| `src/kernel/sync/` | Spinlocks, wait queues, mutexes and the timer queue; `src/kernel/timer.zig` drives the timers and provides sleep |
| `src/kernel/fs/` | Filesystems: `tarfs` (the initrd), `tmpfs` on `ramfs` (`/tmp`), FAT32 (`fat32`, mounted by `fatfs`), EROFS (`erofs`, `erofsfs`), myfs (`myfs/`, mounted by `myfsfs`), what volumes on disks share (`blockfs`), the system on a disk (`sysdisk`), the state laid over it (`overlay`) |
| `src/vdso/` | The vDSO image every process maps |
| `src/kernel/debug/` | Assertions, small-buffer panic formatting, backtraces, ELF symbol lookup, log formatting |
| `src/assets/` | Console font (fetched, not committed) |
| `app/` | The system's programs, in Zig with the standard library: `bin/<name>.zig` (the shell, `init`, the commands), `util.zig` (system calls and helpers they share), `sh_words.zig` (the shell's parsing), `env_file.zig` (`/etc/environment` as `login` reads it), `pwhash.zig` (password hashes and the account files, as `login` reads and writes them), `accounts.zig` (those files read and written in a system's `etc`), `untar.zig` (the tar archive `seed` unpacks), `deb.zig` (Debian's packages and the list of them `userland` fetches) and `http_get.zig` (its HTTP client), tested on the host; `userlands/debian.list`, that list |
| `tests/host/` | Host unit tests |
| `tests/kernel/` | In-kernel test suite, its kernel-side helpers, the crash scenarios and the QEMU fw_cfg reader |
| `tests/user/` | Ring 3 test programs, packaged as `/test/<name>` in the test initrd; their small runtime `lib.zig` (system calls, no standard library) and `linker.ld` |
| `tests/support/` | QEMU exit device helper for the test kernel |
| `tests/models/` | Models of the blocking protocols, checked in every order of their steps (see [testing](testing.md#model-checks)) |
| `tools/` | Tools that are not part of the OS. `tools/modelcheck/` is the model checker; `tools/syscall-survey/` measures which system calls a Linux program needs (`docs/linux-programs.md`); `tools/bench/` compares speed with Linux; `tools/mkgpt/` writes a GPT; `tools/mkfat/` and `tools/mkerofs/` make FAT32 and EROFS volumes; `tools/mkfs-myfs/` and `tools/fsck-myfs/` make and check [myfs](persistence.md#the-tools-mkfs-myfs-and-fsck-myfs) volumes; `tools/crash-replay/` replays a recorded run at every crash point; `tools/net-peer/` is the host's end of the network tests (and, with `--serve`, the "userland" scenario's copy of an archive); `tools/seed/` makes the seed (CI only) and pins it; `tools/archive/` makes the archive CI's `apt` installs from (CI only) and pins it; `tools/userland-list/` makes the list of packages `userland install debian` fetches, and the archive's; `tools/seed-debs/` makes the seed's packages into `.deb` files again, for the "userland" scenario to serve; `tools/screen-check/` holds QEMU's picture of the screen to libdrm's `modetest` patterns, for the "modetest" scenario; `tools/regdb/` holds wireless-regdb's `db.txt` (a pinned release, its SHA-256 checked, ISC licence) and makes it into the table of countries the kernel builds in, at build time |
| `scripts/` | Build, run, test, release, CI install scripts and the GDB setup |
| `VERSION` | `<major>.<minor>` of the next release (see [releases](#releases)) |
| `linker.ld`, `limine.conf` | Kernel link layout (a position-independent executable linked at 0xffffffff80000000) and boot menu, which turns on KASLR |
| `.github/workflows/ci.yml`, `.github/actions/tools/` | CI, and the keys of its tool caches (see [testing](testing.md#ci)) |
| `.github/workflows/seed.yml` | The workflow that makes the seed and the archive and keeps them as artifacts for CI ([below](#the-seed-debians-first-tree)) |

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

### A disk whose driver is a process

The NVMe driver runs as a process (`/usr/lib/myos/drivers/nvme`). Its
cost was measured against an NVMe driver in ring 0 (the kernel's own,
its device passed through by the IOMMU) on the same disk, with the
storage benchmarks of `tools/bench/run.sh` (KVM, 4 CPUs, `--myos-only`,
QEMU's `intel-iommu` on the machine either way): medians of three runs
each, ns an operation, and how many of the 152 storage benchmarks are
more than 10% slower than through the driver in ring 0. Where QEMU's
disk image lies matters more than the driver: on a btrfs volume the
`fsync`s take 3 to 4 times what they take on tmpfs, so each set is
measured against ring 0 with its image in the same place.

As it ships (requests of up to 32 pages copied through the disk's pool
of 2 MiB, larger ones mapped for the device, the driver looking for its
ends before it waits), and three other ways: the pool used for every
request up to 512 KiB, at 4 MiB and at 8 MiB a disk; and the ends of
mapped requests held while any other mapped request is out, so that one
invalidation unmaps several (batching):

| Benchmark | Ring 0 | As it ships | Pool 4 MiB | Pool 8 MiB | Batching |
| --- | --- | --- | --- | --- | --- |
| Over 10%, image on btrfs | | 6 of 152 | 2 | 1 | 3 |
| `vfat_seq_write`, 1 / 2 | 24,538 / 47,050 | 27,377 / 53,776 | 25,258 / 47,951 | 22,252 / 42,982 | 28,054 / 54,418 |
| `vfat_rand_write` (cached), 1 | 8,689 | 7,269 | 7,976 | 7,404 | 7,499 |
| `overlay_ls_lib_cold` | 8,481 | 9,433 | 9,354 | 8,470 | 9,090 |
| `native_seq_write`, 4 | 151,278 | 164,000 | 158,278 | 148,593 | 167,868 |
| Over 10%, image on tmpfs | | 5 of 152 | | 2 | 5 |
| `vfat_seq_write`, 1 / 2 | 23,061 / 43,026 | 26,029 / 48,069 | | 20,916 / 38,199 | 25,952 / 47,867 |
| `vfat_rand_write` (cached), 1 | 3,968 | 2,477 | | 2,467 | 2,532 |
| `overlay_ls_lib_cold` | 7,291 | 7,318 | | 6,915 | 7,147 |
| `erofs_seq_read_cold`, 4 | 50,157 | 67,963 | | 69,980 | 71,468 |
| `native_seq_read_cold`, 4 | 51,551 | 59,847 | | 57,314 | 59,898 |

Over 10% as it ships: FAT32's sequential writes with 1 and 2 threads
(12 to 14%), on both; the cold overlay listing of `/lib` on btrfs (11%,
none on tmpfs); and on tmpfs the cold sequential reads with 4 threads,
which a pool as large as every request does not change either. The
rest of the rows over 10% in a set move from run to run more than
between the drivers: `native_seq_write` with 1 thread takes 38 to 143
µs a write in the runs of either driver, and is over in one set and
under in the next. The pool of 4 MiB is full about 3,300 times a run
(the request then mapped instead); the one of 8 MiB never is, and then
nothing is unmapped at all.

Where a request's time goes, from the disk's own stamps (the TSC's
`clock.nanos`, `bench,note,nvme0n1`):

- To the ring: 48 to 57 ns a request, nothing.
- The driver's wake-up, without the look: 7.9 µs (tmpfs) to 11.7 µs
  (btrfs) from its device's interrupt to its read of it, of which 0.1
  to 0.3 µs ready but not running, so not the run queue: a halted CPU
  woken under KVM, the return from `ppoll` and the `read`; then 8.2 to
  9 µs from that read to its `BLOCK_KICK` (its completions taken in,
  the doorbells, each an exit to QEMU).
- Unmapping: one waited invalidation for all the ends a `BLOCK_KICK`
  tells of (about 3.3 requests), 8 µs when it unmaps a page or a few,
  about 180 µs when it unmaps a request of 512 KiB, with the pool or
  without it. Nearly all of it is the one write of VT-d's queue tail
  register: QEMU handles the IOMMU's registers under its global lock,
  which its main loop holds while the emulated controller translates
  the DMA of the other requests out, page by page through the IOMMU,
  and a request of 128 pages at bus addresses new to it is 128
  translations. The page tables and the IOMMU's lock take under 1% of
  it. Hardware's VT-d has no such lock: there the invalidation is the
  IOMMU's own time. Batching cuts it to 23 µs, the write then coming
  while the controller has nothing of the window's out, but the
  requests wait for each other's ends and the writes are no faster.
  The kick ends them itself only when the driver has nothing else in
  flight; otherwise a thread of the kernel's does, so the driver goes
  on with its device in the meantime.
- No IOMMU invalidation for a mapping: QEMU's `intel-iommu` reports no
  caching of entries that are not present unless it has
  `caching-mode=on`, so a new mapping needs none (its `amd-iommu` does
  report it, and pays about 6 µs a batch).
- The look: 6.6 µs of the driver's CPU a request with the image on
  tmpfs, 23 µs on btrfs, whose device is slower; with nothing in flight
  it does not run at all. It takes 93 to 99.5% of the completions,
  without an interrupt's wake-up.

So FAT32's sequential writes, whose requests are 512 KiB, pay QEMU's
lock for each one's unmapping, which a driver in ring 0 whose device is
passed through does not, and a pool large enough to copy them does not
either. Linux's NVMe driver keeps no such pool behind an IOMMU: its
queues (64 KiB of commands and 16 KiB of completions a CPU, at its
depth of 1,024) and its requests come to 1 to 2 MiB a controller on 4
CPUs, so a pool of 8 MiB is 4 to 8 times what Linux keeps. A cold read
at a depth of one, or an `fsync`, pays the wake-up, which the look
takes out; with it those are as fast as through ring 0 or faster.

The HTTP and .NET benchmarks (`--only "http_|dotnet"`) hardly reach the
disk (91 requests a run, all at boot): the look spends about 2 ms a
run, and their medians without and with it differ only as much as run
to run (`http_go` 6.6 / 8.6 / 11.4 µs a request and 6.5 / 10.0 / 11.8
µs with 1, 2 and 4 threads; `http_aspnet` 8.9 / 11.4 / 14.3 and 8.7 /
11.8 / 13.4 µs; `dotnet_threadpool` 62 / 106 / 205 and 61 / 86 / 202).

Under CPU load (`--busy 4`: four threads of the benchmark's own in
plain loops beside it on the 4 CPUs; KVM, `intel-iommu`, the image on
btrfs), µs an operation with one thread, medians of three runs: the
driver with a `sched_yield` between its looks, as it ships (it keeps
its CPU while it looks, up to 100 µs), and two scheduler variants
measured once each and not in the kernel, in which a woken thread may
take a CPU from a thread that has run 1 ms or 3 ms since it got it
(the kernel waits for that thread's first tick, up to 10 ms); a quiet
machine for comparison:

| Benchmark | Yield | As it ships | And 1 ms | And 3 ms | Quiet |
| --- | --- | --- | --- | --- | --- |
| `native_rand_read_cold` | 17,217 | 11,818 | 7,130 | 9,516 | 69 |
| `native_seq_read_cold` | 4,512 | 1,466 | 684 | 334 | 36 |
| `native_rand_write_cold` | 1,942 | 1,485 | 1,018 | 1,144 | 17 |
| `native_fsync_append` | 77,584 | 64,784 | 44,415 | 52,906 | 655 |
| `native_seq_write` | 342 | 313 | 234 | 283 | 55 |
| `native_tree_walk_cold` | 1,349 | 878 | 557 | 712 | 5.4 |
| `native_lookup_cold` | 29,529 | 66 | 9,685 | 13,432 | 70 |

(`native_lookup_cold` as it ships: 63 and 66 µs in two runs, 19,259 in
the third; under load the runs of one build part that way now and
then.) With the yield, the driver's notes say why: 6.1 ms from its
device's interrupt to its read, nearly all of it ready but not
running, and 2 ms of looking a request, most of it the time slice of
the busy thread it yielded to. As it ships the look is 22 µs a
request, as on a quiet machine, and the wait from the interrupt
1.1 ms; what is left is the scheduler's: once the look is over the
driver waits for its interrupt, and when that wakes it, and when the
driver's kick wakes the benchmark's thread, each waits for a CPU
whose busy thread has had its first tick (0.84 ms from the interrupt
with the 1 ms variant, 0.76 ms with 3 ms). On a quiet machine the
storage set is as it was with the yield: of the 152 storage
benchmarks one is more than 10% slower (`native_rand_write` with 2
threads, 12%, within run to run), four are more than 10% faster, and
the look takes 23 µs a request either way. The look costs the
other programs at most 100 µs of a CPU each time the driver waits
with requests out, and nothing with none.

The kernel no longer waits for that first tick: a woken thread takes
the CPU once the busy thread has run the preempt window
([decisions](decisions.md#a-woken-thread-takes-the-cpu-after-a-short-preempt-window),
2.25 ms on 4 CPUs). Under the same load, µs an operation with one
thread, medians of three runs each, the two builds run in turn (the
host was not idle: another build ran beside them, at a low priority);
the window as it ships measured once more after the change below, in
parentheses:

| Benchmark | First tick | Preempt window |
| --- | --- | --- |
| `native_rand_read_cold` | 11,962 | 2,051 (1,681) |
| `native_seq_read_cold` | 3,017 | 489 (773) |
| `native_rand_write_cold` | 1,397 | 267 |
| `native_fsync_append` | 66,025 | 11,771 (13,140) |
| `native_seq_write` | 322 | 127 |
| `native_tree_walk_cold` | 913 | 136 (137) |
| `native_lookup_cold` | 16,823 | 1,679 (1,788) |

A wake writes the CPU's timer for the window's end only where it is set
for later: threads waking each other on one CPU (`futex_pingpong`) took
5.25 to 5.33 µs a round when every wake wrote it (an exit to the host
under KVM each), against 0.64 to 0.80 µs with the first tick, and take
0.71 to 0.74 µs now.

`BENCH_BLOCK_ZERO_COPY=1 tools/bench/run.sh --myos-only` maps every
request for the device instead of copying the small ones; `--only`
takes several names apart by `|`.

### A display whose driver is a process

A commit's time, from the call to its end (`/test/drm_virtio` in the
`virtio_gpu` scenario, `MYOS_VIRTIO_GPU_CPU=host`, KVM, one CPU): 64
page flips of a 1280x800 picture, each a scanout, a transfer of the
whole picture and a flush, and 64 `DIRTYFB`s of 64x64; medians, µs,
of three runs each, the 90th percentile after the slash:

| | Flip | `DIRTYFB` |
| --- | --- | --- |
| The driver in the kernel | 84 / 86 | 22 / 22 |
| The driver in the kernel, the device behind the IOMMU (its domain passed through) | 83 / 85 | 22 / 22 |
| The driver a process, behind the IOMMU | 87 / 90 | 31 / 33 |

The process adds 4 µs to a flip and 9 µs to a `DIRTYFB`: the
kernel's request wakes the driver, and the driver's end wakes the
caller. Looking for the answer before the driver waits (`GPU_POLL_NS`)
is 150 µs: at 50 µs a flip was 121 µs (one run). The driver tells the
device of its queue again when a command has gone 50 ms unanswered:
QEMU 11.1's `virtio-gpu-gl`, reset while a blob of the host's was
still being unmapped, puts off its first look at the queue and does
not look again until it is told, and the next driver would wait for
ever.

glmark2 and vkcube under sway (`desktop_virgl`, KVM, two CPUs, the
host's GPU through virgl and Venus, vkcube with Venus's fence feedback
on): medians of three runs each,
the two kernels run in turn:

| | glmark2 score | `build` fps | `texture` fps | vkcube, 600 frames |
| --- | --- | --- | --- | --- |
| The driver in the kernel (its domain passed through) | 4063 | 3923 | 4207 | 167 ms |
| The driver a process, behind the IOMMU | 3629 | 3715 | 3559 | 188 ms |

QEMU's part of the difference is close to nothing: its trace
(`virtio_gpu_*`, `vtd_*`) shows a frame's three command streams, its
scanout and its flush answered within 0.11 ms, no command held back,
no IOMMU invalidation while a scene runs, and some 11,000 IOTLB misses
in a whole run. What is left is the round trip through the process:
the request ring, the driver's wake-up and its kick. While it looks for
answers (`pollGpu`) the driver does not give its CPU away: with a
`sched_yield` between looks, the `texture` scene ran at 1448 fps, every
answer about a millisecond late, as the driver waited, ready, behind
glmark2 or sway, with its device's interrupt waking nothing.


Run `MYOS_VIRTIO_GPU_CPU=host scripts/test-qemu.sh virtio_gpu` three
times and take the `MYOS_DRM_COMMIT_US` lines; `MYOS_VENUS_REQUIRED=1
scripts/test-qemu.sh desktop_virgl` for glmark2's score and vkcube's
time.

GPU memory charged to the process that made it, and the streams
watched for a context that hangs
([decisions](decisions.md#the-gpus-memory-charged-to-its-maker-and-a-hung-context-reset-alone)),
cost a frame no wake-up and no scan: a stream sent and answered each
write one time, the kernel's thread looks at the streams once a
`hangNs` while they come and go, and a DRM call reads a count of resets
with no lock. `desktop_virgl` as above (test kernel, KVM, two CPUs, the
host's GPU, Mesa 26.1 in the guest), five runs each, the two kernels in
turn with the first of each pair alternating, medians with the range.
The host was busy with other work (load average 8 to 19) and the spread
is larger than the difference; in the two quietest pairs (load 8 to
11) the charged kernel scored the higher:

| | glmark2 score | vkcube, 600 frames |
| --- | --- | --- |
| Before | 2643 (1712 to 2950) | 176 ms (151 to 256) |
| Charged and watched | 1741 (1273 to 3037) | 165 ms (114 to 236) |

The same kernel with the watch turned off (its thread never looking)
ran no closer: 2407 (2059 to 2586) against 2621 (1622 to 2682) before,
three runs each. Waking the thread at every stream sent with none
out (once a frame) and taking the resources' lock at every DRM call
cost more than the spread: 1044 to 1666 against 1696 to 2534.

### The clock where the TSC is not invariant

Where the CPU does not say its TSC is invariant, the TSC is the clock
where Linux makes it one, watched against the HPET
([decisions](decisions.md#the-tsc-is-the-clock-where-linux-makes-it-one-and-watched-where-linux-watches-it)).
`clock_gettime(CLOCK_MONOTONIC)` from ring 3, ReleaseSafe, 2 CPUs on the
Zen 5 machine, medians in ns, with the clock each machine has now and
the one it had before the TSC was taken where it is not invariant:

| QEMU's CPU | Clock | vDSO | System call | Before: clock, vDSO |
| --- | --- | --- | --- | --- |
| `-cpu max`, no KVM (AuthenticAMD family 6, one socket) | TSC, watched | 42.3 | 232 | HPET, 578 |
| `-cpu host`, KVM | kvmclock | 54.0 | 52.5 | kvmclock, 53.8 |
| `-cpu host,-kvmclock`, KVM | TSC, watched | 16.5 | 46.9 | HPET, 5061 |

Linux 7.3.8 on the same `-cpu max -smp 2` reads the TSC through its
vDSO too: 28.4 ns, its system call 337 ns.

`desktop_virgl` as CI's gpu job runs it (ReleaseSafe, `-cpu max`
without KVM, `/dev/udmabuf` hidden from QEMU), two runs each, the two
kernels in turn: glmark2's score 1118 and 1122 against 1085 and 1020
with the HPET; `build` 1198 and 1213 fps against 1186 and 1083;
`texture` 1040 and 1033 against 987 and 959; vkcube's 600 frames 306
and 293 ms against 324 and 328.

`tools/bench/run.sh` runs KVM with `-cpu host,+invtsc`; for the rows
above its QEMU line was given the CPU of each row, with `--myos-only
--cpus 2 --only clock_gettime`.

### A driver that is a process

The e1000e is one: `drivers/e1000e_main.zig` is its program, built by
`zig build` as `zig-out/bin/driver-e1000e.elf` and put in the initrd at
`/usr/lib/myos/drivers/e1000e` by `scripts/build.sh`; the kernel starts
it for each card it matches (`kernel/driver_programs.zig`). To make
another:

1. Write the driver against the driver interface (`drivers/driver.zig`),
   reaching nothing of the kernel but the interface, with the match it
   is found by (`MATCH`).
2. Write its program, as `drivers/<name>_main.zig`: its own `_start`,
   the interface with system calls behind it (`drivers/driver_proc.zig`:
   `openWaiting` the node it is given as its first argument, the probe
   with `&driver_proc.api`, then `driver_proc.run()`), and its
   descriptor exported in `.myos_driver` (`driver.descriptor(MATCH)`),
   referred to from the code so the linker keeps it.
3. Add its name to the drivers' list in `build.zig` (beside `"e1000e"`)
   and to `programs` in `kernel/driver_programs.zig`.

The kernel reads the descriptor from the initrd's file before it starts
the program, and refuses one written for another interface version. A
network card's driver registers its card through the interface
(`netdev_register`) and is the kernel's card for the device from then
on, across the memory the two share. An input device's driver registers
its device (`input_register`, with what it is) and reports its events
(`input_report`), which reach the kernel's event device for it in a
page the two share.
A display's driver registers its display (`gpu_register`, with its
outputs, features and capability sets, and the function the kernel's
requests are handed to), ends each request (`gpu_complete`), and tells
the kernel what its outputs are (`gpu_outputs`, with their EDIDs as
bytes); a capability set's data goes in the page `gpu_data` gives.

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
- **Later, or after a delay:** `timer.sleepUntil` (a deadline in
  nanoseconds of `clock.nanos`) or `sleepTicks`/`sleepMs` for a thread;
  `timer.addAt` (a deadline in nanoseconds) or `timer.add` (in ticks)
  with a callback for anything else. The callback runs in the timer
  interrupt of the CPU that armed the timer: keep it short. A
  program's deadline gets its timer slack (`timer.userDeadline`). A
  timer that lives on a waiting thread's stack must be a
  `timer.WakeTimer`: its callback can be running on another CPU when
  the thread stops waiting.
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
  from there. What each version stands for is in
  [decisions](decisions.md#versions). Versions below 1.0 are published
  as pre-releases.
- **Contents**: `myos-<version>.iso` (BIOS and UEFI, built with
  `-Doptimize=ReleaseSafe`), `myos-<version>-kernel.elf` (the same kernel
  with symbols, for backtraces) and `SHA256SUMS`, and no other file
  (`scripts/build.sh` fails if the release's directory holds one). The
  ISO is the one ISO there is: MyOS alone, in the form MyOS is
  installed from
  ([architecture](architecture.md#the-iso-myos-is-installed-from-and-the-installed-disk)),
  about 26 MiB: the kernel 11 MiB, the system's image 9 MiB, the device
  firmware in it 1.8 MiB more (upstream `linux-firmware`'s, with its
  licence), Limine and the drivers the rest. Nothing of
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

### Conventions

- **Tests with every change.** A task is done when its tests are. Where
  tests go: [testing](testing.md).
- **Keep [the roadmap](todo.md) current**: it holds open work only. A task
  that is done is removed in the commit that does it; what is worth keeping
  from it goes into the documents (a decision into
  [decisions](decisions.md), a measurement into the tables of
  [Measured against Linux](#measured-against-linux), how a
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

## Debian

Debian is a temporary userland that comes off whole, and nothing of
MyOS's own depends on it
([decisions](decisions.md#debian-as-a-temporary-userland)). Nothing of
Debian's is in the image or in a release. A person installs it from
MyOS's prompt, from Debian's own archive; CI, which must not need the
network, uses two pinned artifacts instead, the seed and the archive.

| | What it is | Made by | Pinned in | Fetched to |
| --- | --- | --- | --- | --- |
| The seed | Debian's smallest tree that `apt` runs in, as one tar archive | `tools/seed/make.sh` | `tools/seed/seed.sha256`, `tools/seed/packages.txt` | `zig-out/seed/seed.tar` |
| The archive | A part of Debian's own archive for CI's `apt` | `tools/archive/make.sh` | `tools/archive/archive.sha256` | `zig-out/archive/archive.tar` |
| The list | The packages `userland install debian` fetches, with their checksums | `tools/userland-list` | `app/userlands/debian.list`, built into the image | |

All three are of one snapshot of Debian 13 "trixie" for amd64,
`snapshot.debian.org` at 20261120T000000Z, which the tests' C library
(`scripts/fetch-sysroot.sh`) is of too. They are pinned again together.

### The seed, Debian's first tree

The seed is what CI's cases run Debian on: `mmdebstrap`'s `apt` variant
(the packages marked Essential, what they need, and `apt`), 69
packages. The boot loader puts it in memory beside the test image (a
module, `seed.tar`, as the initrd is). That image's command line names
the userland (`userland=debian`) and asks `init` to unpack it
(`-- seed`); MyOS's `seed` then unpacks it at the first boot into the
userland tree `/var/lib/myos/userlands/debian` of an empty state volume,
which the kernel has laid over the root
([architecture](architecture.md#boot)). From then on the tree is dpkg's
and apt's. An image without those words comes to MyOS's own prompt and
unpacks nothing, whatever the boot loader brought.

- **Made** by `tools/seed/make.sh` with `mmdebstrap`, with the times in
  it clamped to the snapshot's moment, and without:
  - device nodes (MyOS's `/dev` is the kernel's);
  - `/etc/resolv.conf` and `/etc/hostname`, which `mmdebstrap` copies
    from the machine it runs on (the kernel stands in with the name
    server the network was told until a real file is made);
  - manuals, documentation other than the copyright files, and
    translations (dpkg's `path-exclude`, kept in the tree, so later
    installs leave them out too).

  Only the "Seed" workflow (`.github/workflows/seed.yml`) runs it: on a
  pull request that changes `tools/seed/make.sh`,
  `tools/archive/make.sh`, `tools/archive/packages.list`,
  `tools/archive/updates.list` or `tools/archive/backports.list`, and
  when started by hand. It is not
  published: the workflow keeps what it made as its run's artifact
  `seed-<the first 12 digits of its SHA-256>` (`seed.tar.zst`,
  `packages.txt` and `SHA256SUMS`) for 90 days, and its summary shows
  the checksum and the packages. The workflow needs no permission but
  to read the repository.
- **Pinned** by its SHA-256 in `tools/seed/seed.sha256`, with its
  packages and their versions in `tools/seed/packages.txt`: both are
  copied from the summary of a run on `main` by a commit. A seed made
  again that differs by a byte changes nothing until that commit.
- **Fetched** by `scripts/fetch-seed.sh` into `zig-out/seed/seed.tar`
  and checked against the pinned checksum: from the newest artifact of
  that name made on `main` that is not expired, with GitHub's `gh`
  (logged in, or `GH_TOKEN` set). `MYOS_SEED_REPO=<owner>/<name>`
  fetches from another copy of the repository. It does nothing when the
  file is there and right. In CI the `tools` job does it (with the
  job's token and `actions: read`) when its cache, keyed on the
  checksum, does not have the seed, and saves it there; the other jobs
  restore it from the cache.
- **Used**: `scripts/build.sh --package-test` makes
  `zig-out/test/os-seed.iso` beside the test image, which the QEMU
  scenario `seed` boots ([testing](testing.md)). Without a seed there
  is no such image and the scenario is skipped, which is a failure with
  `MYOS_SEED_REQUIRED=1`. `MYOS_SEED=<archive>` makes the image with
  another tar archive, a stand-in to try the scenario with.
- **When it is gone.** The artifact lasts 90 days and the cache is
  dropped after a week without use, so both can be gone;
  `fetch-seed.sh` then says what to do: start "Seed" by hand on `main`
  (Actions, Seed, Run workflow), which makes it again from the pinned
  snapshot. If the checksum in its summary is the pinned one, nothing
  else is to be done; if it differs, the new checksum and
  `packages.txt` are pinned by a commit. On a host with `mmdebstrap`,
  `tools/seed/make.sh` makes the real one.
- **Its size** (the seed `d508db8363ea`, pinned 2026-12-09): 69
  packages; `seed.tar` is 71.7 MiB (75,182,080 bytes), and 18.3 MiB as
  the artifact's `seed.tar.zst`; 2,620 members: 2,118 files, one hard
  link, 392 directories, 109 symbolic links.

`seed ARCHIVE ROOT` (`zig-out/bin/bin-seed`, a static Linux program)
unpacks an archive onto a directory the way the first boot does, on MyOS
or on the host, for trying a seed.

### The archive, Debian's own packages for CI's `apt`

`apt` is only tested for real against Debian's own files, so a part of
Debian's archive is kept beside the seed, in the same way: one tar file
that the QEMU scenario `userland` unpacks on the host and serves to the
Debian it installed ([testing](testing.md)). It is not published, and
no image holds it. Its list changes only with my yes, package by
package
([decisions](decisions.md#cis-apt-installs-from-debians-own-files-and-the-list-is-approved-package-by-package)).

- **What is in it.** Below `debian/`, each file as
  `snapshot.debian.org` has it at the seed's moment:
  - `dists/trixie/InRelease`, Debian's own with its signature;
  - `dists/trixie/main/binary-amd64/Packages.xz`, Debian's own index,
    all of it (some 70,000 packages), also under the name `apt` asks
    for (`by-hash/SHA256/<its checksum>`, a hard link);
  - in `pool/`, the `.deb` files of `tools/archive/packages.list`,
    byte for byte.

  Below `debian-later/`, the same of trixie at a later snapshot,
  20261121T093758Z, with the `.deb` files of
  `tools/archive/updates.list`: the newer `libc6` and `libc-bin` the
  scenario upgrades to. And below `debian/` beside `dists/trixie/`,
  `dists/trixie-backports/`, the same of trixie-backports at the
  snapshot 20261217T000000Z, its `.deb` files those of
  `tools/archive/backports.list` in the one `pool/`, as Debian's own
  archive has it: Mesa 26.1, which the desktop scenarios install.
  The seed's own 69 packages are not in it: the
  scenario installs those from `.deb` files `tools/seed-debs` makes
  again ([below](#debian-from-the-prompt)).
- **The whole index, not a part of it.** `InRelease` is signed and
  names the index by its checksum, and that is the chain `apt` checks
  with the keys the seed's `debian-archive-keyring` brought: the
  scenario's sources line has no `trusted=yes`.
- **Which packages.** `tools/archive/names.txt` names what `apt` is
  asked for: `curl`, `ca-certificates`, `man-db`, `python3-minimal`,
  `openssh-client`, `vim-tiny`, `sudo`, `dbus-daemon`, `dbus-tests`,
  `libglib2.0-0t64`, `openssh-server`, `git`, `libdrm-tests`, `udev`,
  and the first desktop's `sway`, `foot`, `seatd`, `wayland-utils`,
  `wlr-randr`, `grim`, `wtype` and `evtest`. The desktop's bring Mesa's
  drivers and LLVM (`mesa-libgallium`, `libllvm19`, `libz3-4`, some
  42 MiB of the 55.5 MiB its 92 packages are), since wlroots links EGL
  and GBM; rendering with pixman loads none of them. Then Mesa's
  drivers for clients that draw with the CPU, `libgl1-mesa-dri`,
  `libegl-mesa0`, `libegl1`, `libgles2`, `mesa-vulkan-drivers` (lavapipe)
  and `libvulkan1`, with `glmark2-es2-wayland` and `vulkan-tools`
  (`vkcube`): of these only `mesa-vulkan-drivers`, `glmark2-es2-wayland`,
  `glmark2-data`, `libwayland-egl1` and `vulkan-tools` were not already
  there, 5 packages and 20.4 MiB. And `wpasupplicant` (wlan0's address
  is the kernel's DHCP's): 7 packages, 1.9 MiB (`libnl-3-200`,
  `libnl-genl-3-200`, `libnl-route-3-200`, `libpcsclite1`,
  `libreadline8t64` and `readline-common` with it). And what `desktop
  install niri` brings beyond those: `waybar`, `fuzzel`, `dbus-bin`,
  `adwaita-icon-theme`, `fonts-dejavu-core` and `fonts-font-awesome`
  (79 packages, 25.2 MB, GTK 3 and the libraries waybar links among
  them).
  `tools/archive/packages.list` is what those need beyond the
  seed's packages, themselves included: made, never edited, by
  `tools/userland-list --needed-by`, which follows `Depends` and
  `Pre-Depends` through the index (not `Recommends`: the scenario
  installs with `--no-install-recommends`):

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
- **The newer versions.** `tools/archive/updates.txt` names, with their
  versions, the packages of the seed's that the scenario upgrades
  (`libc6` and `libc-bin`), and `tools/archive/updates.list` is made
  from it, never edited, from the index of trixie at the later
  snapshot (its `InRelease` checked against the checksum
  `tools/archive/make.sh` has for it, and its signature with `gpgv` as
  for the image's list):

  ```bash
  later=http://snapshot.debian.org/archive/debian/20261121T093758Z
  curl -fsSLO "$later/dists/trixie/main/binary-amd64/Packages.xz"
  zig-out/bin/userland-list --comment "..." "$later" Packages.xz tools/archive/updates.txt \
      >tools/archive/updates.list
  ```

  It is trixie's own, the first snapshot after the point release 13.8:
  trixie's `Release` has no Valid-Until, so `apt` checks it as it
  checks the seed's, with nothing told to it. The scenario adds that
  snapshot to `apt`'s sources only after it has installed the rest, and
  upgrades the two by name (`--only-upgrade`): the snapshot has newer
  versions of other packages too, which are not in the archive.
- **Mesa from trixie-backports.** `tools/archive/backports.txt` names,
  with their version, Mesa's five packages the desktops install
  (`mesa-libgallium`, `libgbm1`, `libegl-mesa0`, `libgl1-mesa-dri`,
  `mesa-vulkan-drivers`, 26.1.6-1~bpo13+1, 31.0 MB against 24.0 MB of
  trixie's 25.0.7), and `tools/archive/backports.list` is made from it,
  never edited, from trixie-backports' index (its `InRelease` checked
  against the checksum in `tools/archive/make.sh`, and its signature
  with `gpgv` and the seed's `debian-archive-keyring`):

  ```bash
  bpo=http://snapshot.debian.org/archive/debian/20261217T000000Z
  curl -fsSLO "$bpo/dists/trixie-backports/main/binary-amd64/Packages.xz"
  zig-out/bin/userland-list --comment "..." "$bpo" Packages.xz tools/archive/backports.txt \
      >tools/archive/backports.list
  ```

  What they need is in `packages.list` already, at versions that
  satisfy them: they are built against trixie's `libllvm19` and
  `libdrm`. All five move together: Mesa's packages depend on each
  other at exactly their own version (a host test holds every Mesa
  package of `packages.list` to having its backport). Backports'
  `Release` has a Valid-Until a week after its date and is marked
  `NotAutomatic`: the desktop sessions add it to `apt`'s sources with
  `check-valid-until=no` and ask for each of the five by name with
  `/trixie-backports`. The `userland` scenario does not add it, and
  installs trixie's 25.0.7 with the rest of `names.txt`.
  The desktops need 26.1 for Venus: with 25.0.7, vkcube on Venus at
  times stopped drawing for good under host load with QEMU without KVM
  (about 1 run of CI's gpu job in 5), its thread polling a fence for
  ever ("stuck in fence wait") while the host's ring thread
  (virglrenderer's `vkr_ring_thread`) slept, waiting to be woken
  (`vkNotifyRingMESA`). The cause was in the guest's driver, where it
  wakes that thread (`vn_ring_submit_internal` in
  `src/virtio/vulkan/vn_ring.c`): 25.0.7 stores the ring's tail with
  release order before it loads the ring's idle flag, the two can pass
  each other, and the wake-up is then never sent. Mesa fixed the order
  in 26.0, and with 26.1 vkcube has not hung in the gpu job, which
  runs it with nothing set in `VN_PERF`. With 25.0.7,
  `VN_PERF=no_fence_feedback` kept the hang away. One more way to
  leave the ring asleep is in every version of the driver, Mesa's main
  included: it sends a wake-up at most once a millisecond, timed after
  it has read the flag, and can skip one that is needed. It has not
  shown itself here.
- **Made** by `tools/archive/make.sh [OUTDIR]`: each snapshot's
  `InRelease` fetched and held to the checksum the script has for it,
  its index to the checksum `InRelease` has for it, each package to its
  size and checksum in its list; then packed in name order with one
  time and no owner, so the same bytes come every time. It needs
  `curl`, `sha256sum` and GNU `tar`. The "Seed" workflow runs it after
  the seed and keeps `archive.tar` as its run's artifact
  `archive-<the first 12 digits of its SHA-256>` for 90 days.
- **Pinned** by its SHA-256 in `tools/archive/archive.sha256`, copied
  from the summary of a run on `main` by a commit. If that file says
  `none`, no archive is pinned: nothing is fetched and the scenario
  leaves out what it does with it, saying so, which is no failure
  anywhere.
- **Fetched** by `scripts/fetch-seed.sh archive` into
  `zig-out/archive/archive.tar`, as the seed is: by CI's `tools` job
  into a cache of its own (keyed on the checksum), which the QEMU jobs
  of ReleaseSafe, the build a release is made with, that run `apt`
  restore: `userland`, `desktop` and `gpu`. The Debug and ReleaseFast
  `others` boot into the installed Debian too, and leave `apt` against
  the archive out (`MYOS_USERLAND_APT=0`). With an archive pinned, its
  absence in those jobs is a failure (`MYOS_SEED_REQUIRED=1`), and what to do is what the
  seed's absence asks for. `MYOS_ARCHIVE=<tar>` names another, and
  `tools/archive/make.sh zig-out/archive` makes the real one on any
  host.
- **Its size** (as `tools/archive/make.sh` makes it from the lists):
  `archive.tar` is 204.2 MiB (214,169,600 bytes), 285 packages (278 of
  `packages.list`, the 2 of `updates.list` and the 5 of
  `backports.list`) and three indexes.

### niri, the second desktop's compositor

niri is in no Debian release, so MyOS builds it from its source,
unmodified; the binary is published as a release of MyOS's own
repository, `niri-<version>`, which `desktop install niri` fetches
([using](using.md#niri)). The QEMU scenario `desktop_niri`
runs one built here, served to the machine under test beside the
archive. Nothing of MyOS's own needs it.

- **Built** by `tools/niri/build.sh <dir>` into `<dir>/niri` (CI and
  the scenario use `zig-out/niri`): niri's source (GitHub's archive of
  the release's tag) and the crates it is built with (niri's own
  `vendored-dependencies` archive beside that release, Smithay's git
  revision among them), each checked against its SHA-256 in
  `tools.versions`, built in Debian 13's container image, named there by
  its digest, with podman. Rust, the C compiler and the libraries'
  headers come from the archive's two Debian snapshots
  (`tools/archive/packages.list` and `updates.list`), so niri is linked
  against the libraries the machine under test installs. The build
  itself has no network (`cargo build --release --locked --offline
  --no-default-features`: no D-Bus, systemd or PipeWire) and is
  stripped: 20.9 MB for 26.04, a few minutes on a fast host. Every
  library it loads is in the archive.
- **Published** by the "niri" workflow (`.github/workflows/niri.yml`),
  in two jobs. `build`, on a pull request that changes what niri is
  built from and when started by hand: built, its checksum shown, kept
  as the run's artifact; it runs the tree's own script, so it can only
  read the repository. `publish`, only when started by hand on main:
  the artifact put into the release `niri-<version>` (made where it is
  not there, never marked the latest) as the file `niri`, with
  `SHA256SUMS`; it alone may write releases, and runs nothing of the
  tree. The build's summary says the `binary` line of
  `app/desktops/niri.list`, the list built into `desktop`, which is
  changed by a commit. A release's binary is never replaced: every MyOS
  whose list names it has its SHA-256 and would refuse another. Where
  the release has `niri` already, a build that comes out the same
  uploads nothing, and one that differs fails without uploading; it is
  published only under a new `NIRI_VERSION`, or after the release is
  deleted by hand, with the list changed to match.
- **Its default configuration**: the list also has the size and
  SHA-256 of niri's `resources/default-config.kdl` at the tag, which
  the binary carries; `desktop` takes it out of the binary by those,
  makes foot its terminal and writes it to `/etc/niri/config.kdl`. A
  binary given with `--sha256` may be another version: there the
  configuration is found by how it begins and where its braces close,
  and without one none is written.
- **In the guest** (the scenario): `desktop install niri --from
  <the host's server>/niri --sha256 <its SHA-256>` against the
  archive (`--archive`), as a person types it with nothing else (once
  with an archive that is not there, which stops it, then going on);
  then a boot whose `desktop boot` starts udev and seatd, `desktop
  start niri` as a person, `desktop remove niri`, and a boot that
  starts neither.
- **In CI** the `tools` job builds it on a cache miss and saves
  `zig-out/niri` under a key of niri's pins, the script and the
  archive's lists; the ReleaseSafe `gpu` part restores it. A missing
  niri fails `desktop_niri` in CI (and with `MYOS_NIRI_REQUIRED=1`),
  and is a skip elsewhere; `MYOS_NIRI=<file>` names another binary.
- **To move to a new release**: its version and the two checksums in
  `tools.versions`, and Smithay's revision in `tools/niri/build.sh` if
  its `Cargo.lock` names another (the script stops, saying so); then
  the workflow run on main, and the list's `desktop`, `binary` and
  `config` lines (the configuration's size and SHA-256 from the new
  tag's `resources/default-config.kdl`).

### Debian from the prompt

Outside CI, Debian comes from Debian's own archive, fetched at MyOS's
prompt by `userland install debian` (`app/bin/userland.zig`, at
`/usr/lib/myos/userland` with `/usr/bin/userland` naming it; Debian has
no program of that name, so it is found under Debian's tree too). The
tree is the userland from the next boot, and its `apt` fetches from the
pinned snapshot only ([decisions](decisions.md#the-tree-is-the-userland-from-the-next-boot-not-at-once),
[what an install trusts](decisions.md#what-an-install-trusts-fetches-from-and-leaves-behind)).

What it does, in order:

1. **Fetches** the packages of the list built into the image from
   `snapshot.debian.org` over plain HTTP, into the tree's
   `var/cache/apt/archives/` (through `partial/` until a package's
   size and SHA-256 are the list's, then renamed). All of it is fetched
   before any of it is unpacked. Each package is tried three times; a
   read that waits 30 s fails. A package whose length or checksum
   differs is removed, and nothing is unpacked. The client
   (`app/http_get.zig`) asks with HTTP/1.0 and `User-Agent: MyOS`, reads a
   body by its `Content-Length` or to the close, refuses one in chunks,
   and follows up to five redirects (the archive answers a path below
   `pool/` with a 302 to `/file/<sha1>/<name>`), from `http://` to
   `https://` but never back. An archive or a list at an `https://`
   address is fetched over TLS, checked against the CA bundle
   ([decisions](decisions.md#myoss-own-fetcher-speaks-https-against-mozillas-roots)).
2. **Unpacks** them into the userland tree
   `/var/lib/myos/userlands/debian`, as `debootstrap`'s first stage
   does: the links of merged `/usr` (`bin`, `sbin`, `lib`, `lib32`,
   `lib64`, `libx32` -> `usr/...`), then each package's `data.tar`
   (`app/deb.zig`: `ar`, then xz, zstd or gzip; `app/untar.zig`, which
   keeps owners, modes, links and times and never writes through a
   link), then `dpkg`'s empty database and the `etc/fstab` that says it
   is not configured. Once: a tree that has `var/lib/dpkg/status` is
   `dpkg`'s from then on and is not unpacked again.
3. **Installs** them with Debian's own `dpkg` inside the tree, as
   `debootstrap`'s second stage, so that the database and every
   maintainer script are `dpkg`'s own work. `userland` mounts `proc`,
   `sysfs`, `devtmpfs` and `devpts` in the tree (taken away again at
   the end, also when a step fails) and runs each program as a child
   that enters the tree with `chroot`, its input `/dev/null`, with
   Debian's `PATH`, `DEBIAN_FRONTEND=noninteractive` and
   `DEBCONF_NONINTERACTIVE_SEEN=true`:
   1. `ldconfig`.
   2. `dpkg` written into its own empty database as installed, with an
      empty list of files: the first packages' scripts ask which `dpkg`
      is there.
   3. `dpkg --force-depends --install`, one run each: `base-passwd`,
      `base-files`, `dpkg`, `libc6`, `perl-base`, `mawk`, `debconf`
      (`deb.CORE`), with `usr/bin/awk` a link to `mawk` until `mawk`'s
      own script names it.
   4. `dpkg --force-depends --skip-same-version --unpack` with every
      package of the list.
   5. `usr/sbin/policy-rc.d` that answers 101 (no service is started),
      and `usr/sbin/start-stop-daemon` set aside for one that does
      nothing; then `dpkg --configure --pending --force-configure-any
      --force-depends`; then both as they were.

   This step needs user 0 (`chroot`, `mount`); without, it is left out
   and said.
4. **Writes `apt`'s sources**: `etc/apt/sources.list` in the tree,
   naming the list's archive (the snapshot) as `trixie main`, with
   Debian's current archive, its updates and its security suite as
   comments below it and what to do to follow them. One that is there
   is kept.
   Then MyOS's accounts are carried into the tree's `etc/passwd`,
   `etc/shadow` and `etc/group` (`app/accounts.zig`, `pwhash.carry`):
   the accounts and groups Debian's lack, and root's password where
   Debian's `root:*` was never set, so root logs in on Debian with the
   password it had on MyOS
   ([decisions](decisions.md#a-login-on-the-console)).
5. **Makes the link** `/var/lib/myos/userland` -> `userlands/debian` on
   the volume, as `userland.new` renamed, so it is never there
   half-made; the kernel reads it at the next boot
   (`src/kernel/fs/sysdisk.zig`).
6. **Empties the cache** with Debian's own `apt-get clean` in the tree.
   Not before the link, so that a run that stops before it goes on from
   what was fetched. One that fails says so and leaves the packages
   there, for `apt clean` to remove.

Then `reboot` starts Debian.

What it says and where:

- The terminal gets `userland`'s own lines, a line for each package
  `dpkg` unpacks and sets up, and at the end how many lines `dpkg`
  said, how many of them warnings, and where.
- What the programs of the tree say goes to the tree's
  `var/log/bootstrap.log`, where `debootstrap` leaves its own log. The
  file is added to by each run. A program of the tree that fails is
  named with its status and the file's last twelve lines.
- On the ISO itself the command refuses: there is no state volume.
  Under Debian it says that Debian is the userland already, and does
  nothing.

What a failure leaves, and what a second run does. The link is made
only when every step is done, so until then MyOS boots as it did:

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

- **Cut off.** `dpkg` ignores SIGINT while it waits for a package's
  script, so each program run in the tree is the first of a process
  group of its own, which is not the terminal's foreground group:
  Ctrl+C reaches `userland` alone. Its handler sends the group SIGTERM,
  SIGKILL follows after 5 s, and `userland` waits until no process of
  the group is left. A process that left the group (`setsid`) is found
  too: `userland` is a subreaper for the step
  (`PR_SET_CHILD_SUBREAPER`), so it becomes `userland`'s child and is
  ended and collected. Only then are the mounts taken away and the two
  files put back. Ctrl+Z stops the tree's programs with `userland`,
  and `fg` or `bg` lets both go on.
- **Two at once.** `userland install` holds apt's own lock on the
  tree's cache (`var/cache/apt/archives/lock`, a record lock) from its
  start to its end. A second one in the same tree says that another
  works there and ends with status 1; so does a `userland remove`
  beside it. An install is also refused while a removal is not
  finished.

**The list**, `app/userlands/debian.list`: comment lines, one `archive
<URL>` line, then a line for each package, in the order they are
unpacked: `<name> <version> <size> <sha256> <path below the archive>`.
Made, never edited, by `tools/userland-list` from the archive's
`Packages` index and a file of `<name> <version>` lines (the form of
`tools/seed/packages.txt`):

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

- It names each package missing at its version and writes nothing then.
- The index's checksum is what ties the list to Debian's signature: the
  list's checksums are only as good as the index they came from. On a
  host without Debian's keyring, the pinned seed has it: `tar -xf
  zig-out/seed/seed.tar ./usr/share/keyrings`.
- The list committed is the pinned seed's 69 packages at their
  versions, 28.9 MiB of `.deb` files, in the order of
  `tools/seed/packages.txt`. A host test holds the two files against
  each other (`tests/host/deb_test.zig`). It is made again, with the
  snapshot of `tools/seed/make.sh`, in the commit that pins another
  seed.
- The QEMU scenario `userland` holds it against the index in the pinned
  archive (`zig-out/bin/userland-list --check app/userlands/debian.list
  Packages.xz`): each package must have the index's path, size and
  SHA-256, and all 69 must be there.

**Trying it** on the host (the program is a static Linux program):

```bash
zig build
zig-out/bin/bin-userland install debian --root /tmp/debian
```

- `--root DIR` installs into a tree elsewhere; no link is made, and
  without user 0 the step with `dpkg` is left out.
- `--archive URL` fetches from another copy of the archive.
- `--list FILE` goes by another list. `--list URL --sha256 HEX` fetches
  it first and takes it only if its SHA-256 is the one given: it holds
  the checksums the packages are checked against, and comes over plain
  HTTP.

The unpacked tree is larger than the seed's (3,101 files and 103 MiB
against 2,118 and 70 MiB): the seed was made with `dpkg`'s
`path-exclude`, and the unpacking leaves nothing out. What `dpkg`'s
part of the install takes is [measured against Linux](#where-things-stand).

**The seed's packages as `.deb` files** (`tools/seed-debs`, for the
scenario `userland` only): CI does not reach Debian's archive, and the
seed is an installed tree with no `.deb` in it. `seed-debs SEED OUTDIR`
makes each installed package of the seed's `dpkg` database into a
`.deb` again: `control` from its paragraph of `var/lib/dpkg/status`
(without `Status`, `Conffiles` and `Config-Version`), the rest of
`control.tar` from its files of `var/lib/dpkg/info/`, and `data.tar`
from the seed's own members that its `.list` names; both gzip'ed. With
them it writes `seed.list`, the list `userland install debian --list`
takes. They are not Debian's files byte for byte: what the seed was
made without is missing, and a configuration file a script changed is
there as changed. Nothing of it is kept or published.

### Debian taken away again

`userland remove debian` takes the link away and deletes the tree, and
the volume has its room back. What is not the tree's stays: `/root` and
`/home`, which are the volume's own and only mounted over the tree's,
and all that MyOS's own root has on the volume. It says what it deletes
and what stays, and asks (`y` or `yes` does it, anything else does
nothing and ends with status 1); `--yes` asks nothing, for a script.

It is always done from MyOS's own root, where the tree is a directory
nothing runs from
([decisions](decisions.md#a-userland-is-removed-from-myoss-own-root)):

- **At MyOS's prompt** (no userland laid over the root, or an install
  that has not been restarted into): at once, in the steps below.
- **Under Debian** (the tree is the root): for the next boot. After the
  question it writes the mark `/var/lib/myos/userland.remove`, which is
  a file of the tree, and says so; `rm /var/lib/myos/userland.remove`
  before the restart keeps Debian. At the next boot the kernel finds
  the mark in the tree the link names and lays the volume's root over
  the image instead, and `init` runs `userland remove --pending` before
  the first shell, which does the steps below without a question.
  Where the kernel's command line names the userland (`userland=`), the
  command refuses: the tree would be made again, empty, at the next
  boot.

The steps, in an order that leaves something whole whatever cuts it
off:

1. The tree's lock, the one an install holds
   (`var/cache/apt/archives/lock`): a removal beside an install, an
   `apt` in the tree or another removal says that another works there
   and ends with status 1. Then the question. Then what an install that
   was killed left mounted in the tree (`proc`, `sys`, `dev`,
   `dev/pts`) is taken away; if one of them is in use, it stops with
   nothing deleted.
2. The link `/var/lib/myos/userland` removed, if it names the tree, and
   synced: the next boot is MyOS's own from here on.
3. The tree renamed to `/var/lib/myos/userlands/debian.removing`. There
   is no Debian tree from here on, so no boot and no install can take a
   tree half deleted for one to go on with.
4. Everything in it deleted, by the directories' own descriptors: a
   symbolic link is deleted and never followed, and a directory of
   another device (something still mounted on it) is not gone into,
   said, and stops it. The lock's file and its directories go last, so
   the lock is held for as long as anything is left. Then the directory
   itself, a sync, and the volume's free room with how much of it came
   back.

Cut off (Ctrl+C, the power), it leaves one of these, and the same
command goes on from each; `init` does the last two at the next boot by
itself:

| It stops | What is left | The next run |
|---|---|---|
| before the link is removed | Debian as it was | asks again, does it all |
| after the link, before the rename | the tree whole, not the userland (as an install leaves it before its last step) | asks again, renames and deletes; `userland install debian` instead makes the link again |
| in the deleting | `debian.removing`, with what was not deleted yet | goes on deleting, without a question; an install is refused until it is done |
| under Debian, after the mark | Debian, marked | the next boot removes it; a boot cut off in that is one of the rows above, and the mark is in the tree, so the kernel keeps to MyOS's own root until the tree is gone |

An install after it begins a new tree: nothing is in a cache, nothing
was unpacked before. The tree of the seed's 69 packages with one more
installed (2,311 files and links, 397 directories, 108 MiB) is deleted
in 2.5 s.

### `dpkg --root` into a tree of its own

Debian's own `dpkg`, run from outside a tree with `--root=<tree>` (as
`debootstrap`, `mmdebstrap` and a chroot builder run it), works on
MyOS. What it does differs from `userland install debian`, which enters
the tree with `chroot` itself and runs `dpkg` there with `/proc`,
`/sys`, `/dev` and `/dev/pts` mounted in it:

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
  `_DEBUG` and `DPKG_RUNNING_VERSION`. No `chroot` with a relative
  path, no `fchdir` back out: the parent never leaves the outer root.
  With `--force-script-chrootless` there is no `chroot`, and the script
  is run from the outer root with `DPKG_ROOT=<tree>`.
- Nothing is mounted in the tree by `dpkg`: a script sees `/proc`,
  `/sys` and `/dev` only if the caller put them there.

The scenario `userland` does it in its boot into Debian with the
archive ([testing](testing.md), `tests/shell/session-userland-apt.txt`):
`debootstrap`'s first stage by hand (the links of merged `/usr`, each
package's files with `dpkg-deb -x`, the device nodes with `mknod`,
`dpkg`'s empty database with `dpkg` written in), then `dpkg --root`
installing the seed's 69 packages in `debootstrap`'s order, then
`vim-common` and `vim-tiny` from the archive (picked for a script that
does something in the tree: `update-alternatives`, and a `prerm` that
takes them away again), removed and purged. CI does it into a tree on
the volume. `MYOS_USERLAND_ROOT=all`
(`tests/shell/session-userland-root-more.txt`) also does it into a
tree on a `tmpfs` mounted for it, and then `vim` alone again into the
first through a bind of it. In Debug with KVM the 69 packages and vim
take 5.6 s into the tree on the volume and 5.3 s into the `tmpfs`.

### .NET on the installed Debian

The .NET programs of the tests run in the test image, against the
tests' own copy of Debian's C library (`sysroot/`). On the Debian that
`userland install debian` installs, self-contained linux-x64 programs
run as they are, under Debian's own libc6, libstdc++6 and libgcc-s1:

- **With nothing installed for them**: the fixtures `dotnet-hello-app`,
  `dotnet-realapp` and `dotnet-webapi` (ASP.NET Core), and
  `tools/bench/dotnet` published the same way (CoreCLR with its JIT).
  The 69 packages have what the runtime loads: libstdc++6, libgcc-s1,
  zlib1g, libssl3t64.
- **With real ICU**: a program published without
  `InvariantGlobalization` ends as on Linux while there is no ICU
  (`Couldn't find a valid ICU package`, status 134). After `apt-get
  install libicu76 tzdata ca-certificates curl` it gives what it gives
  on Linux: dates, numbers and sort orders by culture, normalization,
  IDN, the time zone's rules, gzip, SHA-256 and an RSA key through
  OpenSSL, and `HttpClient` over HTTP and over TLS.
- **The C library replaced under running programs**: `apt-get install
  --reinstall libc6 libc-bin libstdc++6 libgcc-s1`, an `apt-get
  upgrade` to a newer libc6, and libc6 from Debian's testing suite,
  each with an ASP.NET Core server running: it answers after it as
  before, every program starts again, `dpkg --audit` and `apt-get
  check` are clean, and `fsck-myfs` finds the volume clean.
- **What does not work**: a dump of a process (`createdump`). A .NET
  server that is sent SIGABRT or SIGSEGV from outside does not end, as
  on Linux.
- **In CI**: the scenario `userland` runs `dotnet-hello-app` in its
  boot into the installed Debian, in every mode (the Debug and
  ReleaseFast `others` jobs, ReleaseSafe's `userland`): the
  fixture CI already builds and caches (in the test image at
  `/fixtures`, which Debian's tree does not hide), under Debian's own
  libc6, whose package `dpkg -S` names as the owner of the dynamic
  loader.

Against Linux, the same files on both (2026-12-09): MyOS ReleaseSafe
(the test kernel built with `-Dbench`) booted into the installed
Debian, and the host's Linux (7.3.8, its default mitigations,
`cpuidle-haltpoll` loaded) with the same 69 packages, unpacked by
`bin-userland install debian --root`, as its root in memory. KVM, 4
CPUs, 1 GiB, three boots each: the median of the three, and the lowest
and highest of them. The server is measured by `bin-bench http_aspnet`
(a request over loopback on a connection that stays open).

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

Of `tools/bench`'s own rows, `dotnet_alloc`, `dotnet_cpu` and
`dotnet_threadpool` are of a program compiled ahead of time and linked
statically against musl, so no C library of Debian's is in them;
`http_aspnet` is the fixture above with the JIT, against the libc6 of
`sysroot/`.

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
