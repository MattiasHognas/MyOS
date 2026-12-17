# MyOS

An operating system written from scratch in Zig that runs unmodified
Linux programs. The kernel is my own; the system-call interface is
Linux's, so a stock .NET, Go, Rust or C binary built for `linux-x64`
starts and runs without being recompiled.

Version 0.3: the ISO is MyOS alone. It boots to MyOS's prompt and
installs MyOS onto a disk; from there `userland install debian` brings
Debian in from Debian's own archive, and Debian's unmodified `dpkg` and
`apt` install the rest. Linux's users, permissions and capabilities are
enforced as Linux has them.

**[Using MyOS](docs/using.md)** describes how to install and run MyOS:
in an emulator or on a real machine, and Debian brought in from its
prompt.

## What runs today

| Program | |
| --- | --- |
| .NET, as `dotnet publish --self-contained` builds it | The runtime, the JIT, the garbage collector, the thread pool; ASP.NET Core on Kestrel answering over the network |
| .NET Native AOT | Static and dynamically linked |
| Go | The runtime's threads and preemption, `net/http` serving pages |
| Rust and C | Static (musl) and dynamically linked against Debian's glibc, unchanged |
| Debian 13's userland | Installed from MyOS's prompt (`userland install debian`), by Debian's own `dpkg`; `apt install` from Debian's archive after that |
| A shell and its tools | `sh` with pipelines and redirection, `ls`, `cat`, `ps`, `nc`, `ping` and the rest, all in Zig |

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
- **Drivers**: NVMe, xHCI with USB keyboards and mice, virtio-net and
  Intel e1000e as processes, their DMA held by the IOMMU and started
  again when they fail; PS/2 and the framebuffer in the kernel.
- **Confinement built in**: a process sees only the part of the
  filesystem and the network its view and grants give it, and each open
  file carries what may be done through it.
- **Hardening**: SMEP, SMAP, UMIP, W^X for the kernel itself, KASLR,
  guard pages, Spectre v1 clamps on every user pointer and index.

About 97 000 lines of kernel and 100 000 lines of tests: unit tests on
the host, tests inside the running kernel, whole-system scenarios under
QEMU (some of them meant to crash), model checks of the lock-free parts,
and a crash replay of the filesystems.

## Compared to Linux

The same static benchmark binary in a Linux guest and a MyOS guest, under
the same QEMU and KVM on the same machine, 4 CPUs:

| Operation | MyOS | Linux |
| --- | --- | --- |
| Pipe round trip between two processes | 0.48 µs | 1.08 µs |
| Futex round trip | 615 ns | 1.02 µs |
| `mmap`, touch and `munmap` of a page | 0.8 µs | 1.1 µs |
| Page faults, 8 threads on 8 CPUs | 0.51 × Linux's time | |
| `clock_gettime` | 17 ns | 15 ns |
| `fork` and `wait4` | 9.7 µs | 13.4 µs |
| An HTTP request to ASP.NET Core, keep-alive | 8.9 µs | 12.5 µs |
| An HTTP request to Go's `net/http`, keep-alive | 6.0 µs | 11.1 µs |

Storage has the most left to do: one to four times ext4's time for
most file operations with one thread, and more with several. Every gap
is a task in the [roadmap](docs/todo.md); every number, how it was
measured and where it is not a fair comparison is in
[development](docs/development.md#measured-against-linux).

## Where it is going

The target, none of it built yet:

1. Every program of a desktop session confined: a view for the
   session, and the profiles of its programs corrected against it.
2. Changes in myfs side by side, and reads and writes of large files
   as fast as on ext4.
3. A Wayland desktop: Debian's compositors first (sway, labwc), then a
   compositor of MyOS's own.
4. Every driver a process, with only the device it was given.
5. What a Debian userland makes dear: installs, names and listings as
   fast as on ext4.
6. Real hardware: more disks and network cards, Wi-Fi, a GPU.

The order, and every open task, is in the [roadmap](docs/todo.md); why
things are as they are is in [decisions](docs/decisions.md).

## Try it

How to install and run a release, in an emulator or on a real machine,
and bring Debian in, is in [Using MyOS](docs/using.md).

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

Using it:
- [Using MyOS](docs/using.md): installing and running MyOS, in an emulator or on a real machine, and Debian brought in

How it works:
- [Architecture](docs/architecture.md): the map of the kernel, and where each part is explained
- [Syscall ABI](docs/syscalls.md): Linux's x86-64 ABI as MyOS implements it
- [Concurrency and locking](docs/locking.md): locks, their order, sleeping and waking, the TLB
- [Persistence](docs/persistence.md): what a program is promised about its data, the on-disk format of myfs, its commit and recovery, its tools

Why, and what next:
- [Decisions](docs/decisions.md): the decisions MyOS stands on, by subject, and why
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
