# MyOS

An operating system written from scratch in Zig that runs unmodified
Linux programs. The kernel is my own; the system-call interface is
Linux's, so a stock .NET, Go, Rust or C binary built for `linux-x64`
starts and runs without being recompiled.

Version 0.2: the ISO is MyOS alone. It boots to MyOS's prompt and
installs MyOS onto a disk; from there `userland install debian` brings
Debian in from Debian's own archive, and Debian's unmodified `dpkg` and
`apt` install the rest. Version 0.1 was an ASP.NET Core API serving
requests over a TCP stack of MyOS's own and keeping its data on a
copy-on-write filesystem of MyOS's own, on every CPU of the machine.
Next: Linux's permissions enforced, then a Wayland desktop.

## What runs today

| Program | |
| --- | --- |
| .NET, as `dotnet publish --self-contained` builds it | The runtime, the JIT, the garbage collector, the thread pool; ASP.NET Core on Kestrel answering over the network |
| .NET Native AOT | Static and dynamically linked |
| Go | The runtime's threads and preemption, `net/http` serving pages |
| Rust and C | Static (musl) and dynamically linked against Debian's glibc, unchanged |
| Debian 13's userland | Installed from MyOS's prompt (`userland install debian`), by Debian's own `dpkg`; `apt install` from Debian's archive after that |
| A shell and its tools | `sh` with pipelines and redirection, `ls`, `cat`, `ps`, `nc`, `ping`, `curl` and the rest, all in Zig |

The full list, and what each asks of the kernel, is in
[what Linux programs ask of the kernel](docs/linux-programs.md).

## What is inside

- **A kernel for x86-64**, booted by Limine: preemptive threads on every
  CPU with a run queue each, copy-on-write `fork`, 2 MiB pages, signals,
  futexes, a vDSO, and about 200 of Linux's system calls.
- **A TCP/IP stack of its own**: TCP with SACK, RACK and SYN cookies,
  UDP, ICMP, DHCP, Unix-domain sockets and route netlink, tested with
  packetdrill-style scripts and a fuzzer.
- **myfs, a copy-on-write filesystem of its own**, with checksums on
  every block and commits that are whole or not there. Every promise
  about `fsync`, `rename` and crashes is written down and tested by
  replaying each prefix of the writes a run made.
- **EROFS and FAT32** beside it: the system is a read-only EROFS image
  with a myfs volume laid over the whole tree, as overlayfs does it.
- **One page cache and a completion-based I/O core**: every wait on a
  socket, a pipe or the disk is a request that ends in a callback, with
  `epoll` and `poll` on top.
- **Drivers**: NVMe, virtio-net, Intel e1000e (loaded as a binary of its
  own), xHCI with USB keyboards and mice, PS/2, the framebuffer.
- **Confinement built in**: a process sees only the part of the
  filesystem and the network its view and grants give it, and each open
  file carries what may be done through it.
- **Hardening**: SMEP, SMAP, UMIP, W^X for the kernel itself, KASLR,
  guard pages, Spectre v1 clamps on every user pointer and index.

About 78 000 lines of kernel and 64 000 lines of tests: unit tests on
the host, tests inside the running kernel, whole-system scenarios under
QEMU (some of them meant to crash), model checks of the lock-free parts,
and a crash replay of the filesystems.

## Compared to Linux

The same static benchmark binary in a Linux guest and a MyOS guest, under
the same QEMU and KVM on the same machine, 4 CPUs:

| Operation | MyOS | Linux |
| --- | --- | --- |
| Pipe round trip between two processes | 0.91 µs | 1.36 µs |
| Futex round trip | 568 ns | 981 ns |
| `mmap`, touch and `munmap` of a page | 0.9 µs | 1.2 µs |
| Page faults, 8 threads | 0.47 × Linux's time | |
| `clock_gettime` | 17 ns | 15 ns |
| `fork` and `wait4` | 17 µs | 14 µs |
| An HTTP request to ASP.NET Core, keep-alive | 12.1 µs | 12.0 µs |
| An HTTP request to Go's `net/http`, keep-alive | 16.8 µs | 14.3 µs |

Storage has the most left to do: one to four times ext4's time for
most file operations with one thread, and more with several. Every gap
is a task in the [roadmap](docs/todo.md); every number, how it was
measured and where it is not a fair comparison is in
[development](docs/development.md#measured-against-linux).

## Where it is going

1. What a Debian userland makes dear: a library's pages shared between
   programs, and installs as fast as on ext4.
2. Linux's users, permissions and capabilities enforced as Linux has
   them, with MyOS's views as a boundary around them.
3. A Wayland desktop: Debian's compositors first (sway, labwc), then a
   compositor of MyOS's own.
4. Real hardware: more disks and network cards, Wi-Fi, a GPU.

The order, and every open task, is in the [roadmap](docs/todo.md); why
things are as they are is in [decisions](docs/decisions.md).

## Try it

A [release](https://github.com/MattiasHognas/MyOS/releases) is one
ISO, `myos-<version>.iso`: MyOS alone, with nothing of Debian's on it.
In QEMU, with an empty disk image and the network:

```bash
truncate -s 8G disk.img
qemu-system-x86_64 -machine q35 -cpu max -m 1G -serial stdio \
  -cdrom myos-<version>.iso -boot d \
  -drive file=disk.img,if=none,id=d,format=raw -device nvme,serial=d1,drive=d \
  -netdev user,id=n -device virtio-net-pci,netdev=n
```

1. It boots to MyOS's prompt, running from memory (it says so).
   `myos-install` installs MyOS onto the disk, all of which is erased.
2. Start again without `-cdrom myos-<version>.iso -boot d`: MyOS from
   the disk, keeping what is written.
3. `userland install debian` fetches Debian's smallest tree from
   Debian's archive, checks every package and installs it with Debian's
   own `dpkg`. `reboot`, and the prompt is Debian's.
4. `apt install <package>` brings in the rest. `userland remove debian`
   takes Debian away again.

To build it:

```bash
scripts/fetch-font.sh   # once: the console font
scripts/build.sh        # the kernel, the programs and os.iso
scripts/run-qemu.sh     # boot it in QEMU, with a shell on your terminal
zig build test          # host tests and the QEMU scenarios
```

It needs Zig 0.17.1, Limine, xorriso and QEMU; versions, build options
and the project layout are in [development](docs/development.md).
`scripts/build.sh` fetches Debian's glibc the first time, for the
dynamically linked programs of the tests; a release carries none.

## Documentation

How it works:
- [Architecture](docs/architecture.md): the map of the kernel, and where each part is explained
- [Syscall ABI](docs/syscalls.md): Linux's x86-64 ABI as MyOS implements it
- [Concurrency and locking](docs/locking.md): locks, their order, sleeping and waking, the TLB
- [myfs](docs/filesystem.md): the on-disk format, its commit and recovery, its tools
- [Persistence](docs/persistence.md): what a program is promised about its data

Why, and what next:
- [Decisions](docs/decisions.md): what was decided while building it, and why
- [Beyond Linux](docs/design-beyond-linux.md): where MyOS means to differ from Linux behind the same interface
- [Research notes](docs/research.md): papers and techniques, and what came of each
- [Roadmap](docs/todo.md): open work by area, and the order of it

Working on it:
- [Development](docs/development.md): setup, building, running, benchmarks, conventions
- [Testing](docs/testing.md): the four layers of tests, coverage, CI
- [Debugging](docs/debugging.md): logging, backtraces, QEMU with GDB
- [What Linux programs ask of the kernel](docs/linux-programs.md): the system calls runtimes make, measured
- [x86-64 cheat sheet](docs/specs-x86_64.md): the hardware facts the code relies on

## License

MIT. See [LICENSE](LICENSE).
