# MyOS

My own operating system: a small kernel in Zig with preemptive
threads on every CPU, ring 3 user programs on Linux's system-call ABI
(unmodified C, Rust, Go and .NET programs run), filesystems on an NVMe disk
and a network stack of its own, booted by Limine. Currently on x86-64, will add arm later.

## Quick start

```bash
zig build test          # host tests + QEMU integration tests
scripts/fetch-font.sh   # once: console font
# (scripts/build.sh fetches glibc the first time, for dynamically linked programs)
scripts/build.sh        # build kernel, apps and os.iso
scripts/run-qemu.sh     # boot it in QEMU
```

Prerequisites (Zig 0.17.1, Limine, xorriso, QEMU), build options and the
project layout are in [docs/development.md](docs/development.md).

## Documentation

- [Architecture](docs/architecture.md): how the kernel works inside, and where each part is explained
- [Development](docs/development.md): setup, building, running, project layout, conventions
- [Testing](docs/testing.md): host tests, in-kernel tests, QEMU scenarios, coverage, CI
- [Syscall ABI](docs/syscalls.md): Linux's x86-64 ABI as MyOS implements it
- [Debugging](docs/debugging.md): logging, backtraces, QEMU + GDB
- [Concurrency and locking](docs/locking.md): locks, their order, sleeping and waking, the TLB
- [Persistence](docs/persistence.md): what a program is promised about its data on the disk
- [myfs](docs/filesystem.md): the on-disk format of MyOS's own filesystem, its commit and recovery, and its tools
- [Decisions](docs/decisions.md): what was decided while building it, and why
- [Beyond Linux](docs/design-beyond-linux.md): where MyOS means to differ from Linux
- [What Linux programs ask of the kernel](docs/linux-programs.md): the system calls runtimes make, measured
- [Roadmap](docs/todo.md): open work, by area, and what comes next
- [Research notes](docs/research.md): code-review findings, papers and techniques, and what we do with each
- [Specs x86-64 (cheat sheet)](docs/specs-x86_64.md): the x86-64 standard and magic numbers
