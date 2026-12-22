# Architecture

A map of how MyOS works inside: what the parts are, how they fit together,
and where each is explained. It is short on purpose. The detail lives next to
the code, in the comment at the top of each source file (`zig build docs`
renders them), and in a few documents on topics that span many files.

For where files are, see the [project layout](development.md#project-layout).
For what is planned, see the [roadmap](todo.md).

## The kernel in brief

MyOS is a monolithic kernel for x86-64, written in Zig and booted by Limine.
It runs user programs in ring 3, each in its own address space, and they ask
for services with Linux's system-call interface, so a program built for
Linux needs no changes: stock .NET, Go, Rust and C programs run, an
ASP.NET Core API answers over the network, and data is kept on a disk.
MyOS installs onto a disk from its ISO, and Debian's userland is
installed from its prompt, with `apt` for the rest.

The main objects:

- A **thread** is a kernel stack, saved registers and a scheduling state. It
  is what the scheduler runs.
- A **process** is an address space, a loaded program, a table of open files,
  limits on what it may use, and one or more threads.
- An **address space** is a set of page tables. The upper half is the
  kernel's and the same in every address space; the lower half is the
  process's own.

Every CPU of the machine is started and runs threads, each from a queue of
its own; an idle CPU takes work from another's. The rules that keep this
correct are in [concurrency and locking](locking.md); why things are as
they are is in [decisions](decisions.md).

## How a program runs

1. `process.spawn` makes an address space, has the ELF loader check the
   whole image and then map it, maps a stack at a random address, and makes
   a thread.
2. The scheduler switches to the thread, which drops to ring 3 with every
   register cleared.
3. The program runs until it makes a system call, causes an exception, or a
   timer interrupt ends its time slice. Each of the three enters the kernel
   on that thread's kernel stack.
4. A system call is carried out by the thread that made it; it may block.
   An exception the program caused becomes a signal (`SIGSEGV`, `SIGFPE`,
   ...), which its handler may catch, as on Linux; one it does not handle
   ends the process. A timer interrupt may switch to another thread.
5. When the program exits, its files are closed and its exit status is kept
   for whoever waits for it. Its other threads are ended first, and its
   address space is freed before the parent is told; each thread's kernel
   stack is freed by the next thread that runs (from the zombie list).

## Boot

Limine loads the kernel and the initrd, answers the requests declared in
`src/main.zig`, and jumps to `kmain`, which brings up, in this order:

1. serial port, GDT and TSS, per-CPU data, IDT, framebuffer console;
2. the page allocator, the kernel's own page tables, and the protections
   that keep the kernel away from user memory (SMEP, SMAP, UMIP);
3. the Meltdown check, x87/SSE/AVX state, the random-number generator;
4. a guarded kernel stack for the boot thread, which then leaves the
   bootloader's stack;
5. kernel symbols, ACPI, the interrupt controllers, the HPET, the page
   cache, PCI and the disks (NVMe), the network (the stack, a card for each
   network card a driver program matches, DHCP), the timer and system calls;
6. the other CPUs, one at a time, each set up like the boot CPU and
   checked against it (`src/arch/x86_64/smp.zig`); a CPU that has not
   entered the kernel within 10 s (Linux's wait) is left out and halts
   if it enters later, and one that has entered is waited for until it
   is up (`ap_start.zig`);
7. the initrd as the root filesystem, and `/tmp`.

The normal kernel then puts the system's image and state from the disk in
place when the command line names them (`root=`, `state=`:
`src/kernel/fs/sysdisk.zig`), starts MyOS's `init` from
`/usr/lib/myos/init` (`init_path` in `src/main.zig`: a path no package of
Debian's has, so a tree laid over the image cannot change it; `/sbin/init`
is a name for it), which starts MyOS's `login` on the console, and its
boot thread retires
(`thread.retire`): there is no idle thread. `init`'s arguments are the
words after `--` on the command line, as Linux gives init them.

**A userland laid over the root.** A distribution on the machine is a
tree of its own on the state volume, `/var/lib/myos/userlands/<name>`,
and the volume names the one laid over the root with the symbolic link
`/var/lib/myos/userland` (target `userlands/<name>`); `userland=<name>`
on the command line names one in its place (made, empty, where it is
not there), and `userland=none` lays none, whatever the link names. With one named, the kernel lays that tree over the image
instead of the volume's root (`fs/subtree.zig`: a directory of a
filesystem as one of its own, its root the volume's handle of that
directory, the handles in a change passed on), so everything written goes into the tree,
and a userland is taken away by deleting its directory, or another put
beside it, with nothing else on the volume moved. The volume's `/root`
and `/home` are mounted over the tree's, so the homes are the same files
with or without a userland. The rest of the volume's root, MyOS's own
state when no userland is named (what was written to `/etc`, `/var` and
the rest, the link itself), is not seen while one is: nothing the kernel
or `init` writes is expected in both (the seed's marker is the tree's
own). With no userland named, the volume's root is laid over the image,
and the prompt is MyOS's own.

When the boot loader brought a second module, `seed.tar` (Debian's first
tree: [development](development.md#the-seed-debians-first-tree)), the
kernel offers it, after the disks, as the read-only block device
`/dev/seed` (`src/kernel/block/seed.zig`). Only when its command line
asks for it (`-- seed`: CI's image with the seed, which also names the
userland, `userland=debian`) does `init`, before the first login, run
MyOS's `seed` (`/usr/lib/myos/seed`, `app/bin/seed.zig`, a static
program that needs no C library); a release's image has no seed and no
such word, and comes to MyOS's prompt. `seed` unpacks the archive onto
`/`, which is the userland tree over the image, with owners, modes (the
setuid, setgid and sticky bits too), hard and symbolic links and times
(`app/untar.zig`: ustar, GNU's long names and pax's headers; nothing made
through a symbolic link, no name with `..`, no device nodes, nothing
below `/dev`, `/proc` and `/sys`, and a directory something is mounted on
left as it is), carries MyOS's accounts into the tree's `/etc/passwd`,
`/etc/shadow` and `/etc/group` (read before Debian's hide them:
[decisions](decisions.md#a-login-on-the-console)), syncs, and writes
`/var/lib/myos/seeded` last. A boot that
finds that file unpacks nothing; one that ended before it was written
unpacks it all again, over what is there. Either way `seed` then gives the
module's memory back (`BLKFLSBUF` on `/dev/seed`, user 0 only, as Linux's
`freeramdisk` asks it; `pmm.giveBack`, as Linux frees its initrd's), and
the device reads nothing more.

Without a seed, Debian's tree is made from MyOS's prompt, where the
volume's root is seen: `userland install debian` (`/usr/lib/myos/userland`,
`app/bin/userland.zig`, static as `seed`) fetches the packages of the
list built into the image from Debian's archive over HTTP, checks each
against its SHA-256, keeps them in the tree's `var/cache/apt/archives`,
and unpacks them into `/var/lib/myos/userlands/debian` as `debootstrap`'s
first stage does: the links of merged `/usr` first, then each package's
files (`app/deb.zig`, `app/untar.zig`), then `dpkg`'s empty database
([development](development.md#debian-from-the-prompt)). Then Debian's
own `dpkg` installs and configures every package again inside the tree,
as `debootstrap`'s second stage: `userland` mounts `/proc`, `/sys`,
`/dev`, `/dev/pts` and `/dev/shm` in the tree, enters it with `chroot` for each run
of `dpkg`, and takes the mounts away at the end. It writes the tree's
`apt` sources, carries MyOS's accounts into the tree's account files
(root's password with them), and last makes the volume's link `/var/lib/myos/userland`
-> `userlands/debian` (under another name, then renamed), which the
kernel reads at the next boot: the tree is laid over the root from then
on, and what runs now stays as it is
([decisions](decisions.md#the-tree-is-the-userland-from-the-next-boot-not-at-once)). A tree whose packages `dpkg` has not all
installed gets no link, and MyOS boots as before.

`userland remove debian` takes it away again
([development](development.md#debian-taken-away-again)), always from
MyOS's own root, where the tree is a directory nothing runs from: the
link removed, the tree renamed to `userlands/debian.removing` and
deleted, the volume's room given back; `/root`, `/home` and the rest of
the volume stay. Asked under Debian, where the tree is the root, it
writes the mark `/var/lib/myos/userland.remove` in the tree. A tree the
link names that has the mark is not laid over the root
(`sysdisk.markedForRemoval`): that boot has the volume's root over the
image, and `init`, wherever the volume's own root is seen and has
userland trees, runs `userland remove --pending` before the first shell,
which removes a marked tree and finishes a removal that was cut off
([decisions](decisions.md#a-userland-is-removed-from-myoss-own-root)).
The test kernel runs the test scenario QEMU asked for instead
([testing](testing.md)).

### The ISO MyOS is installed from, and the installed disk

A release's ISO (`myos-<version>.iso`, the one ISO a release has) and
`os-install.iso`, which the other builds make in the same form beside
their `os.iso`, carry one copy of the system and nothing of Debian's. Limine loads three things into memory: the kernel, an initrd
that holds only the drivers (`/usr/lib/myos/drivers/*`, the programs
the kernel starts for the devices they match, from the initrd's own
bytes, before any disk is mounted), and the system's image itself
(`system.erofs`, the EROFS image `tools/mkerofs` makes of the tree).
The kernel offers each as a read-only block device
(`src/kernel/block/bootfiles.zig`): `/dev/boot-kernel`,
`/dev/boot-initrd` and `/dev/boot-image`. The command line is
`root=boot-image`, so the root is the image in memory, with `/tmp` in
memory beside it. No `state=` and no disk is named, so nothing on a disk
of the machine is mounted or written unless asked.

So MyOS runs from memory there, and what is written is not kept: `init`
says so before the first prompt, and `userland install debian` refuses
(Debian's tree is made on a state volume, which is there once MyOS is
installed). The other form, a build's `os.iso`, boots from its initrd
with the whole tree in it and names a disk's partitions
(`root=LABEL=root state=LABEL=state`): it is for development and the
tests, cannot install (there is no `/dev/boot-image` to copy), and is
never released.

From its prompt, `myos-install` (`app/bin/myos-install.zig`, its layout
in `app/disk_layout.zig`) installs MyOS onto a whole NVMe disk:

| Partition | Label | Size | Holds |
| --- | --- | --- | --- |
| 1 | `bios-boot` | 1 MiB | Limine's second stage for a BIOS (GPT's BIOS boot partition type) |
| 2 | `esp` | 256 MiB | FAT32, the EFI system partition: `EFI/BOOT/BOOTX64.EFI`, `boot/kernel.elf`, `boot/initrd.tar` (the drivers), `boot/limine/limine-bios.sys` and `boot/limine/limine.conf` |
| 3 | `root-a` | 1 GiB | The system's image (EROFS), copied byte for byte from `/dev/boot-image` |
| 4 | `root-b` | 1 GiB | Empty: the place for a second copy of the image; nothing boots from it |
| 5 | `state` | the rest | myfs, laid over the whole tree ([persistence](persistence.md#part-three-the-state-volume-over-the-image)) |

Each partition starts on a whole MiB. Block 0 holds Limine's first stage
for a BIOS over the protective MBR. Its bytes, and the second stage's, come from
the pinned `limine bios-install` at build time
(`/usr/lib/myos/boot/limine-bios-hdd.bin`). `limine.conf` boots with
`root=PARTUUID=<guid> state=PARTUUID=<guid>`, the partitions' random
unique GUIDs in the table (Linux's spelling; `src/kernel/block/named.zig`),
so neither the disk's name nor a second MyOS disk in the machine, with
the same labels, matters. It has two entries, shown for a second: the
system, and **MyOS alone (no userland)**, the same with `userland=none`,
which lays no userland over the image whatever the volume's link names:
the way back to MyOS's own prompt, and `userland remove`, when a
userland's tree does not start. The installer makes the table with the
kernel's own GPT writer (`src/kernel/block/gpt.zig`), the ESP with
`tools/mkfat`'s module and the state with `tools/mkfs-myfs`'s, and reads
back what it wrote before it says it is done. What makes the disk start
comes last: the boot code an earlier system left in block 0 and the
ESP's boot sector are cleared first, and the ESP and Limine's stages are
written only after the image and the state read back, so a disk an
install stopped on half way starts nothing.

A block device opened for writing is the kernel's to refuse: only user 0
may, and never while the device, its disk or any partition of it is
mounted, the root, or a layer of it (`EBUSY`, `devnode.claimWrite` in
`src/kernel/block/devnode.zig`); and while it is open for writing, none
of them is mounted (`EBUSY` again, `fs/blockfs.zig`), both ways, as Linux
built without `BLK_DEV_WRITE_MOUNTED`. So the installer run from an
installed system refuses the disk it runs from, and nothing is mounted
on a disk while it installs. It also lists disks only, never
picks one by default, shows what is on the chosen one, and asks for the
disk's name typed back (`--disk NAME --yes-erase` for scripts and tests).
The disks' sizes and models come from `BLKGETSIZE64`, `BLKSSZGET` and
`/sys/block/<disk>/device/model`.

The initrd is a tar archive built by `scripts/build.sh`: MyOS's programs in
`/usr/bin` (`/bin` is a link to it), `init` in `/usr/lib/myos` and the
drivers that are processes in `/usr/lib/myos/drivers`,
`/etc/motd`, and `/test/*`
and `/fixtures/*` in the test image. The programs are ordinary Linux
programs: `init`, the shell and the commands are built with Zig's standard
library for `x86_64-linux` (`app/bin/`, sharing `app/util.zig` and
`app/sh_words.zig`). Everything in the system is Zig. Only the test
programs (`tests/user/`, `/test/*` in the test image) use MyOS's own small
runtime (`tests/user/lib.zig`), which calls the kernel without a standard library.

### Where a variable is put

As on Linux, in files under `/etc` and in the home directory, which the
state keeps:

- `/etc/environment`, for every session `login` starts: `NAME=value` lines,
  in the form Linux's `pam_env` reads (`#` comments, an optional
  `export `, a value in single or double quotes or none, nothing
  expanded; `app/env_file.zig`). `login` reads it at each login, under
  what it sets itself (`HOME`, `SHELL`, `USER`, `LOGNAME`, `PATH`,
  `TERM` and the session's `XDG_` variables), so a change counts from
  the next login on. At most 16 KiB of it and 4 KiB a line are read.
- `/etc/profile`, then `$HOME/.profile` (`/root/.profile`), for the
  shell: `login` starts it as a login shell (`-sh`), which runs them as
  shell lines before its first prompt (`export NAME=value`). Debian's
  `sh` and `bash` read the same files themselves.

A line that is wrong is said on the console (`login: /etc/environment:
line N: ...`, `sh: /root/.profile: line N: ...`) and passed over; a file
that is not there is no file. Neither stops the shell from starting.

## Address-space layout

| Addresses | What | Notes |
| --- | --- | --- |
| `0x0` to 64 KiB | Never mapped | A null pointer faults, also with a small offset |
| 64 KiB upwards | The program | Wherever its ELF file says, below the stack's range |
| Below the stack | `mmap` | Placed top down from 1 MiB below the stack's region; memory comes when it is touched |
| Below `0x7FFF_FFFF_0000` | The user stack | Its top is random within 16 GiB; it may grow to 8 MiB, and its pages come as it is used |
| Last page below `0x8000_0000_0000` | Never mapped | See `vmm.USER_MAP_END` |
| `0xFFFF_8000_0000_0000` | Direct map of all physical memory | 2 MiB pages; never executable; the kernel image's read-only pages are read-only here too |
| `0xFFFF_9000_0000_0000` | Kernel heap | Up to 1 GiB, grows on demand |
| `0xFFFF_A000_0000_0000` | Device registers | Mapped at boot, uncached |
| `0xFFFF_C000_0000_0000` | Kernel stacks | 16 KiB each, with an unmapped guard page below |
| Top 2 GiB | The kernel image | At a random address chosen by the bootloader; code, constants and data each with their own permissions |

Each kernel region has a top-level page-table slot to itself, and all those
slots are filled at boot, which is how every address space shares the kernel
half. Kernel mappings are global: they stay in the TLB when the address
space changes.

## Subsystems

Each entry says what the part does and where it is explained.

**Entering and leaving the kernel.** Interrupts and exceptions come in
through the IDT; system calls through the `syscall` instruction. Both switch
to the kernel's GS base and the thread's kernel stack. Four exceptions that
can strike at any instruction (double fault, NMI, debug, machine check) run
on stacks of their own. Read: `src/arch/x86_64/idt.zig`, `syscall.zig`,
`sysret.zig`, `gdt.zig`, `percpu.zig`.

**System calls.** Linux's numbers, argument registers, error values and
structure layouts. Read: [syscall ABI](syscalls.md), `src/kernel/syscall.zig`.

**User memory.** The kernel never follows a pointer from a program. It
copies through routines that check the range, cannot be made to reach kernel
memory, and turn a fault into an error. Read: `src/kernel/uaccess.zig`,
`src/arch/x86_64/usercopy.zig`, `nospec.zig`.

**Physical memory.** One bit per 4 KiB page, with a cache of free pages
per CPU in front (as Linux's per-CPU page lists); pages that go to a
program or become page tables are zeroed first. Read: `src/kernel/pmm.zig`,
`page_bitmap.zig`.

**Virtual memory.** Four-level page tables, 2 MiB pages where a region
allows them. Mapping never replaces a mapping, and either succeeds or
changes nothing. A process's memory is a list of regions beside its page
tables (what `mmap` made, with its permissions and file); pages come when
they are touched, and `fork` shares them copy-on-write. A file's pages
mapped from a disk are the page cache's, in every process that maps
them, shared or private (a private mapping's until it writes one, then
a copy of its own), and `execve` maps a program and its loader from
there too (`src/kernel/filemap.zig`, `elf.zig`). Read:
`src/arch/x86_64/vmm.zig`, `src/kernel/vm_regions.zig`,
`src/kernel/user_memory.zig`.

**Kernel heap and kernel stacks.** The heap for the kernel's own objects:
small blocks in size classes from slabs, with a stack of free blocks per
CPU (as Bonwick's magazines), large ones from a first-fit list. Stacks in
their own region with guard pages, so an overflow faults instead of
corrupting memory. Read: `src/kernel/heap.zig`, `heap_ahead.zig`,
`kstack.zig`.

The heap is kept ahead of need, because an allocation is made at the
bottom of the deepest paths there are (a filesystem call reading a node
cold) and a stack is 16 KiB: what state the heap is in must not decide
how deep such a path goes.

- *What is kept.* Four whole slabs (128 KiB), cut and aligned, beside
  the free list, and 128 KiB free at the end of the heap, where the
  first-fit search ends when nothing lower fits. A size class that has
  run out takes a ready slab with nothing to search; a large block up to
  that size is cut without growing. 256 KiB at most and the stack of one
  thread, on any machine. Compared to Linux: its reserve for allocations
  that cannot wait (`min_free_kbytes`) is the square root of sixteen
  times the memory in KiB, 2.9 MiB on a machine of 512 MiB and 512 KiB
  on one of 16 MiB.
- *The marks.* Under two slabs, or under 64 KiB at the end, a flag is
  set, in the slow path that took the slab or cut the block, under the
  heap lock it holds anyway. An allocation served by the CPU's magazine
  does nothing new.
- *Who refills.* The way back to user mode from a system call and from a
  page fault, on the thread's own stack, where it is shallowest (one
  look at the flag when nothing is short); and a thread of the heap's
  own for the kernel's threads, which never go back to user mode. An
  allocation cannot wake that thread (it may be made under the
  scheduler's lock, and its stack is the deep one), so an interrupt's
  handler does, on the interrupt stack, when it finds the flag set. A
  refill cuts slabs from the free list and grows the end, a step at a
  time under the heap lock.
- *When that was not enough* (a call that takes more than the stock, no
  interrupt since): the allocation is served by searching the free list and
  mapping pages, and succeeds or fails by what it finds; that part runs on the CPU's interrupt stack
  (`context.callOnStack`). Interrupts are off under the heap's locks, so
  nothing else comes onto that stack meanwhile; an allocation made from
  an interrupt's handler is on it already and stays where it is, as does
  one before the CPU has such a stack. When memory runs out the ready
  slabs go back to the free list with what the CPUs keep.

In a Debug build an allocation that needs a new slab and grows the heap
goes 480 bytes deeper on its caller's stack than one served by the
magazine, whether the slab was ready or not ([testing](testing.md#stack-frame-check)).

**Threads and scheduling.** A ready queue per CPU, round robin with a
50 ms time slice, under one scheduler lock; kernel code can be preempted.
A thread that becomes ready waits on its last CPU if that is idle, else
on an idle one; a CPU with nothing of its own takes from the longest
queue; a woken thread whose CPU is busy has a CPU preempted for it.
There is no idle thread that takes turns: with nothing to run, a CPU
polls for up to 50 µs and then halts inside the thread that ran last.
Affinity (`sched_setaffinity`) is obeyed. A kernel thread runs on
whichever address space is loaded. Read: `src/kernel/thread.zig`,
`src/arch/x86_64/context.zig`.

**Waiting and time.** Spinlocks, wait queues, mutexes and timers; the rules
for using them and for several CPUs. I/O waits are requests that end in a
callback (the completion core, `src/kernel/io_core.zig`, `io.zig`): a call
on a pipe, a socket, the terminal, `poll`, `epoll_wait` or the disk hands
the object a request and waits for it to end ([concurrency and
locking](locking.md#requests-and-completions)). Kernel timers are due at
a nanosecond of the clock, and each CPU keeps those armed on it, which
its own interrupt fires. Each CPU's timer is one-shot, set for the first
of its timers and for its tick, whichever comes first: the tick comes
every 10 ms while it runs threads that share it, every 100 ms while a
program's thread runs alone on it (not at all for a kernel thread
alone), every 10 ms again for a program with CPU-time timers or
`RLIMIT_CPU`, and not at all while it idles (CPU 0's timer comes once a
second then). A program's sleep or wait with a timeout ends at its time
and its timer slack after it (50 µs, as Linux's). The
clock is the TSC where Linux would make it so (invariant, or one
package, or Intel's), watched against the HPET where Linux watches
it, else kvmclock under KVM or the HPET; a vDSO lets programs read the
TSC without a system call. CPU time: a thread's run time
is exact, added at each switch and read to the moment; how it divides
into user and system time is sampled by the timer interrupt (what it
interrupted gets the time since the last sample), as Linux's default
accounting does, and the whole is divided in the samples' proportion,
never telling a part smaller than before; the entries to the kernel
read no clock. The CPU-time interval timers and `RLIMIT_CPU` are looked
at in each tick, against a count that starts from the process's whole
time at the moment the first of them is set and charges each thread
from that moment on, not again from its last sample. POSIX timers (`timer_create`) are a process's own: on a
clock of time a kernel timer due at its nanosecond; on a CPU-time clock
looked at in the tick, as the interval timers. Each sends its signal with
an entry of its own, queued once at a time, and counts against
`RLIMIT_SIGPENDING`; a repeating one is set again when its signal is
taken, counting what it missed as overruns, as Linux's. Read:
[concurrency and locking](locking.md), `src/kernel/sync/`,
`src/kernel/timer.zig`, `src/kernel/cputime.zig`,
`src/kernel/posix_timer.zig`.

**Processes.** Who owns what, what is freed when, the process tree, and
per-process limits. Read: `src/kernel/process.zig`.

**Loading programs.** The whole ELF image is validated before anything is
mapped, by code with no kernel dependencies so that it can be tested and
fuzzed on the host. Read: `src/kernel/elf_image.zig`, `elf.zig`.

**Extended CPU state.** The kernel itself uses no floating-point or vector
registers, so they are saved and restored only when the CPU moves from one
user thread to another. Read: `src/arch/x86_64/fpu.zig`.

**Files.** A small virtual filesystem layer with filesystems mounted at
paths: the read-only initrd at the root (or, when the command line names
them, the system's myfs state volume laid over its EROFS image from the
disk as the root, by `fs/overlay.zig`), the filesystems in memory at
`/tmp` and `/dev/shm` (POSIX shared memory, mode 1777, `nosuid` and
`nodev`; in every boot, with a userland laid over the root too, and in
every view as its other mounts), and FAT32, EROFS and myfs volumes that `mount(2)` puts at a
directory. The mount table has 32 slots (a boot from the disk takes 10,
a Debian tree with `/proc`, `/sys`, `/dev`, `/dev/pts` and `/dev/shm`
mounted in it 5 more; one more than fit is `ENOSPC`, as Linux's limit
gives, once the mounts no table holds any more are taken apart: a
mount that finds no room while some wait takes them apart itself and
is tried once more, `blockfs.roomForMount`) and no lock. Whether a path is a mount point, which a walk asks of every name
it comes to, is said by one cache line for the whole table
(`mountpoints.zig`): a filter of 256 bits, in which each mount point
sets the bit a hash of its path's length and last eight bytes chooses,
and a byte of the same hash for each slot. A name whose bit is clear is
no mount point, and that is all the walk reads for it; one whose bit is
set is compared with the slots' bytes, eight at a time, and only a slot
with its byte is read itself, so a walk reads no slot for a name nothing
is mounted at, whatever the table's size. The line may say more than
there is, never less: a mount is in it before its slot shows it and out
of it after the slot stopped, and `mount` and `unmount` write it one at
a time. A walk finds a path's mount by reading the slots the line
points to
(each has its mount's path and id on a cache line nothing else writes),
and a call holds the mount it uses with a count of its own CPU's while it
is in the filesystem, so walks on different CPUs write no memory they
share; `vfs.unmount` closes the slot first and looks at every CPU's count
after, and empties it only when no call holds it and the filesystem is not
busy (`Fs.busy`: a file of it open). Any filesystem can be unmounted that
way, myfs too. A filesystem on a disk gives inode numbers that stay the
same (`Node.ino`) and reads that can fail (`Ops.read_checked`, `EIO`).
Each mount is a device of its own to `stat` (an anonymous number by its
slot, `vfs.devOfSlot`, which the VFS writes into the nodes it hands
out), and `/proc/mounts` is made from the table (`vfs.eachMount`).
A path is walked once a system call, a name after another as the program
gave it (`vfs.walkGiven`, with where the walk is kept as Linux's
`nameidata` keeps it: the mount, the directory, what the last name is):
into the mount at each mount point, `.` passed over and `..` taking the
last name off the path walked so far, a link's target walked from the
directory the link is in, and what the path came to handed to the call
(`vfs.Walked`), which asks nothing twice. The text is copied from the
program once, into the middle of a block of three times `PATH_MAX` kept
for each CPU, and walked where it lies: the names walked are put behind
the path walked so far, which is the absolute, plain path the calls
after and `getcwd` use, and a path with nothing to take out moves no
byte. (A view that moves, the files `execve` loads and the kernel's own
calls by a path make the path plain first and walk it with
`vfs.walk`, which begins again from the root after a link.) A call that changes a name (`unlink`, `rename`, `mkdir`,
`link`, `symlink`, `chmod`, `truncate` and the rest) gets from the walk
the directory the last name is in as well (Linux's `LOOKUP_PARENT`), and
acts in the walk's mount on what the walk found: once its change has
begun it looks whether the name still names that (only a change of that
name says no), and if not, the call is walked and looked at again
(`vfs.ChangeError.Stale`, at most four times); the name's entry in the
cache goes by that directory. The filesystem is given the name as the
directory and the last name in it (`vfs.Name`: the directory's handle,
the name, and the handle of what the walk found there), not a path to
walk: every filesystem that can be changed goes so, and says so with
`Fs.root`, the handle of its own root, and promises that a handle is
never another thing's while it is mounted: myfs (a directory is its
inode number), the filesystem in memory (an entry's number), FAT32
(numbers of its own for its directories, `fs/fatfs.zig`) and the
overlay (its layers' handles). The filesystem acts in that directory
wherever it is by then, nothing in one removed (`ENOENT`), and under
its own lock refuses (`Stale`) a name that is not what the walk found.
The overlay finds the path of a directory a read-only layer has a part
of, which never changes, by its handle (it keeps it when it gives the
handle out), looks at what it is given against its layers under its
lock and changes its top layer by the top's own directory and name; in
a directory of the top alone it asks the top by the directory's handle.
The calls that only read go by the path inside the mount
(`Fs.what`, `lookup`, `next`, `meta_of`). Each name is one look in the VFS's cache of names
(Linux's dentry cache: `names_core.zig`, `names.zig`): what each name in
each directory was when its filesystem was last asked, missing names
too, with links' targets; a filesystem is asked only about a name the
cache does not have (`Fs.what`), and for a file's node by the handle the
cache kept (`Fs.node_of`). A directory's entry also keeps its permission
bits and owner, for the walks that are checked by them (`dirattrs.zig`).
Lookups in it take no lock; every change of a
name goes through the VFS, which removes the entries it changes. A
process's view is asked of each path the walk reaches, before the cache
is; in a view with a root of its own (`chroot`, `pivot_root`), the path
is put below that root before each pass of the walk, and a link's
target is read from it.
A directory a process holds (a descriptor of it, its working directory)
is an object of the VFS's, not the text it was opened by (`dirs.zig`,
`vfs.Dir`; Linux's pinned dentry): the VFS, which every change of a name
goes through, tells the held directories of each `rename` of a
directory and each `rmdir` once the filesystem has made it, and their
paths are rewritten then, so `openat`, `fstatat`, `getdents64`,
`fchdir`, `fchmod` and `getcwd` go by where the directory is now, on
any filesystem, and a removed one says so (`ENOENT`, `getcwd` too,
and ` (deleted)` after its path in `/proc/self/fd` and
`/proc/self/cwd`). A relative path reads its base with no lock more and
writes nothing: one count for all held directories is odd while paths
are rewritten and moves with every such change; the base is used only
if the count stood still while it was read, and a walk the count moved
under is made again. A walk from a held directory starts at the
object, not at the root: the object keeps its mount and the
filesystem's handle of the directory (`dirs.Place`), and the cache of
names keeps the names in a directory under a number made of those two
(`vfs.dirId`), so the first name of a relative path is looked up in
the directory itself and none of the names above it is looked at: it
costs the same however deep the directory is. A name it does not find
in the cache it asks the filesystem for by the text, and keeps the
answer under the directory's number, which a rename does not change: so
it starts at the object only if the count still stands where it stood
when the text was read, looked at once the walk has noted its mount's
change count (`Walk.beginFrom`); a rename that ended between the two
would otherwise have the directory's names taken from the path it had
before. With the count moved it walks from the root by the
text, whose answers are kept by the names they were found under, and
is made again. That is so where a
directory's handle lasts (`Fs.dirs_last`: myfs, the filesystems in
memory, EROFS, an overlay of such layers, and the filesystems the
kernel makes up, `/proc`, `/sys` and `/dev/pts`, whose handles say what
a directory is, and FAT32, which numbers its directories). An overlay's directory has one
handle for as long as it is there (`fs/overlay.zig`, `lasting`): the
topmost read-only layer's handle of it if such a layer has it, before
it is copied up and after (the read-only layers never change, and a
directory one of them has a part of is never renamed: `EXDEV`), and
the top layer's own if the top alone has it; a directory made where a
read-only layer's was taken away is another, the top's alone. A name
the cache of names does not have is asked of the directory the walk
stands in, by its handle, where the filesystem can (`Fs.what_in`: myfs,
EROFS, FAT32, the filesystems in memory and those the kernel makes up), not by the path from the filesystem's root. A
listing is asked of a filesystem a batch at a time (`Fs.list`,
`vfs.list`): `getdents64` fills a batch of records in kernel memory
(in the buffer its CPU keeps for a path, so nothing from the heap) and
copies it out once the filesystem has returned; the overlay finds the
directory over its layers once a batch, and myfs and EROFS once a
stage of entries they read under their lock and hand over after it
(`vfs.Gathered`) ([persistence](persistence.md#directories)). A `rename` of a directory and an `rmdir` are
announced before the filesystem is asked and until the paths are
rewritten (`dirs.moveBegin`): whoever reads a held directory's path to
ask a filesystem by it waits for that, and asks again if one began
meanwhile, so no lookup goes by a path its filesystem has left; and
the object of a directory just opened or changed to is made only if no
name changed in its mount since the walk that found it (`vfs.holdDir`).
A removed directory keeps what `stat` said of it last (`Dir.last`):
`fstat`, `stat(".")` and `openat(fd, ".")` are the directory itself,
with no link left. A mount with a held directory is not unmounted
(`EBUSY`). `stat` and an `open` that only reads make no path at all
where they can (`syscall.heldWalk`, `vfs.walkHeld`): the names a
program gave from a directory's descriptor (a call that names none
pays one compare of the descriptor argument)
are looked up from the directory's object in the cache of names, as
they stand, and what they come to is read by its handle (a file's and
a directory's metadata, a file's node, a directory held as a node of
the tree below the one it was found in); no path is made, and no
filesystem is given one. That is done for plain names
the cache has (none empty, `.` or `..`; no link), in a filesystem that
answers by handles (myfs, the overlay), for a process with no
view, from a directory no mount lies below: a mount point is found by
its path (`vfs.mountAt`), so each held directory keeps whether one
lies below it, found out by its text once and good until a mount is
made or a directory moves (`Dir.below`, `vfs.noteBelow`). Everything
else is left to the walk by the text, which keeps what it asks for
the next call; a directory is left alone for a while after a
try that came to nothing, so that a call seldom pays for both walks
(`syscall.HeldHints`). The
other calls after the walk ask the filesystem by the path the
walk came to. The links `/proc/self/fd/<n>`
and `/proc/self/cwd` lead to an object (Linux's "magic links"): a walk
that asks for objects stops at one as its last name (`vfs.walk`,
`Walked.object`), and `open`, `stat` and `access` act on the open
file, pipe or directory itself, whatever its name is now and whether
it has one (`syscall.openObject`): a pipe is opened as a new end of
it, which is what bash's `<(...)` hands a program as `/dev/fd/63`.
Read: `src/kernel/vfs.zig`, `dirs.zig`, and for each part:

- the initrd: `src/kernel/fs/tarfs.zig`, its archive format `fs/tar.zig`;
- `/tmp`, `/dev/shm`, and each `mount -t tmpfs` (a filesystem of its own, with
  Linux's options: `fs/tmpfs_options.zig`): `fs/ramfs.zig`, `fs/tmpfs.zig`;
- FAT32: the volume code in `fs/fat32.zig` (read, and written in an order
  that keeps a crash to the file changed; no kernel dependencies, tested on
  the host with `tools/mkfat`'s images, `fsck.fat` and every crash state of
  its writes) and the mount in `fs/fatfs.zig`;
- EROFS (the system image): the reader in `fs/erofs.zig` (no kernel
  dependencies, tested on the host with `tools/mkerofs`'s images and
  `mkcomposefs`'s) and the mount in `fs/erofsfs.zig`;
- myfs, the disk's own format
  ([persistence](persistence.md#part-two-myfs-the-format-on-the-disk)): `fs/myfs/` (no kernel
  dependencies, tested on the host), and its mount with the committer and
  the orphan list, `fs/myfsfs.zig` (what a program is promised:
  [persistence](persistence.md#part-one-what-a-program-is-promised));
- what volumes on disks share (the table of mounted volumes, the page cache
  as a partition's blocks): `fs/blockfs.zig`;
- the system on the disk: `fs/sysdisk.zig`, and the state laid over the
  image: `fs/overlay.zig`, with a userland's tree as a filesystem of its
  own: `fs/subtree.zig`;
- what a descriptor can refer to besides a file (the console, a pipe, a
  device): `src/kernel/open_file.zig`, `pipe.zig`;
- an open file taken back from every descriptor on it, and the calls
  waiting in it ended: `revoke.zig`;
- `/proc`, `/sys` and `/sys/fs/cgroup`: `fs/proc.zig`, `fs/sysfs.zig`,
  what their files say `procfs.zig`, the shape of their paths and their
  handles `procfs_core.zig`;
- the terminal: `tty_core.zig` (line editing), `tty.zig`; pseudo-terminals:
  `pty.zig`;
- signals: `signal.zig`, `signal_frame.zig`;
- `eventfd` and `epoll`: `epoll.zig`, `readiness.zig`.

**Device and inode numbers.** Every mount of the VFS is an anonymous
device (major 0, as Linux gives a filesystem with no device of its own),
minor 32 and up by its place in the mount table (`vfs.devOfSlot`). The
VFS writes it into the nodes and metadata it hands out (`Node.dev`,
`Meta.dev`), so that `fstat` of an open file says its mount's too. The
kernel's own filesystems have fixed ones below, wherever they are
mounted (`Fs.dev`: `/proc` 0:20, `/sys` 0:21, `/sys/fs/cgroup` 0:22,
`/dev` 0:23, `/dev/pts` 0:24). A mount point's device is not its
parent's, which is what `find -xdev` and `mountpoint` go by.
`/proc/mounts` and `/proc/self/mountinfo` are made from the process's
mount table (`vfs.eachMountIn`: each mount's type, device and parent):
a view's own table once a process in it mounted or unmounted, else the
one it was made in, or the machine's (`mounttable.zig`).
No inode number is where a file is in the kernel's memory: `stat` and
`getdents64` show it to every program, and an address of the kernel's
would undo its randomization (KASLR). Where each comes from:

| What | Its inode number |
| --- | --- |
| A file on a disk | The filesystem's own; the overlay's are its layers' ([persistence](persistence.md#listings-and-numbers)) |
| A file of `/tmp` | Given when it is made, in order from 2 per mount, as Linux's tmpfs (`ramfs.File.ino`): one number for every name of it, kept for its life and not given again |
| A file of the image in memory (`tarfs.zig`) | The 512-byte block of the archive its data starts at (`tar.inoOf`): it needs no memory, and is the same however the file is found |
| A directory, link or FIFO in memory that its filesystem does not number | A hash of its path, the same in `stat` and in a listing, kept below 2^56 |
| A memory file (`memfd_create`, a shared anonymous mapping's) | The next of a counter for files of no mount (`vfs.nextIno`, as Linux's `get_next_ino`) |
| A file or directory of `/proc` | Its handle (`procfs_core.Handle`) |
| Pipes, sockets and the anonymous files (`eventfd`, `epoll`, `signalfd`, `inotify`) | 0 |

`vfs.inoOf` is `Node.ino` and nothing else, so a node made without a
number says 0 instead of an address.

**A directory mounted at another place** (`mount` with `MS_BIND`,
`vfs.bind`) is a mount of its own in the caller's table. Its filesystem
is the filesystem of the mount the directory is in, or that directory of
it (`fs/subtree.zig`), held as an open directory is, so the bind shows
it wherever it is renamed to and nothing once it is removed. It has the
device of the mount it was made of, as on Linux (`stat` of a file says
the same through either), and its own flags (`MS_REMOUNT | MS_BIND`
changes them); `mountinfo` says the directory it shows. The mount it was
made of is kept while it is, out of its table too. A name changed
through one mount of a filesystem is forgotten in the others (each mount
has its own names in the cache; `vfs.kinEnd`). `MS_MOVE`
(`vfs.moveMount`) makes such a mount of all of the moved one at the new
place and takes the old one out of the table; the directories held
through it follow. Not there: a file mounted on a file, and a mount
over a mount point (`EBUSY`).

**Storage.** Block devices (disks, their GPT partitions, each with a
node in `/dev`) behind one interface, and one page cache in front of
them: the devices' blocks and every regular file's pages, read ahead by
file, written into by `write` alone (the filesystem told at write-back,
with the room kept at `write`), written back by a thread, by the
filesystems' commits and by `fsync`, with errors that stick;
mapped pages are taken back out of the page tables when the cache is
full. Requests of many pages are started by a pool of I/O threads and
ended by the disk's interrupt through their callbacks, so no thread waits
for one; a read of pages the cache has takes none of its global lock and
copies them straight into the program's memory, a run of 16 pages at a
time. The system can boot with an EROFS
image on the disk as its root and a myfs volume as its writable state
(`src/kernel/fs/sysdisk.zig`). Read: [persistence](persistence.md),
`src/kernel/block/`, `src/kernel/pagecache_core.zig`, `pagecache.zig`.

**Devices.** Serial port, framebuffer console, PS/2 keyboard and mouse, HPET, local
APIC (x2APIC where the CPU has it) and I/O APIC, PCI with MSI and MSI-X, the IOMMU (`src/drivers/iommu.zig`, Intel's VT-d in `vtd.zig` or AMD's AMD-Vi in `amdvi.zig`, which holds the DMA of a device handed to a process to its memory and passes the others through), virtio-net and Intel e1000e (written against the driver interface `src/drivers/driver.zig`, and run as processes: below), virtio-input and xHCI with USB keyboards and mice (likewise), NVMe and virtio-gpu (likewise, below). No driver of a device that reaches memory by DMA is in the kernel: a machine without an IOMMU has no disk, no network card and no virtio-gpu driven. Read: `src/drivers/`,
`src/arch/x86_64/apic.zig`, `src/firmware/acpi.zig`.

**Drivers as processes.** A PCI device no driver in the kernel takes,
that is no bridge or display and that an IOMMU covers, can be handed to
a process: its node `/dev/bus/pci/<address>` (major 240), opened with
`CAP_SYS_RAWIO`, claims it (`src/kernel/pcidev.zig`). Through the
descriptor the process maps its BARs (uncached, a region kind of their
own that `fork` does not copy), gets memory for DMA mapped in the
device's IOMMU domain at bus addresses the kernel gives out, reads its
interrupts (MSI or MSI-X) as counts from the descriptor, which `poll`
and `epoll` wait on, and is told the IOMMU's faults for it; the calls are
MyOS's own ioctls (`src/drivers/pcidev_uapi.zig`). When the last
descriptor and mapping go, a killed process's too, the device is
stopped, its domain and memory freed and its configuration written back.
A driver written against the driver interface runs on it unchanged:
`src/drivers/driver_proc.zig` is the interface with these calls behind
it. The test driver is `/test/pcidev`, for QEMU's `edu` device.

A device whose programs speak to it through `ioctl`s the kernel does
not implement (a real GPU's own uAPI) is served through a node of its
driver's: `NODE_ATTACH` on the claim names it, `/dev/<name>` (major
241), and the kernel forwards that node's `open`s and `ioctl`s to the
driver as Linux's CUSE does (`src/kernel/pcnode.zig`). Each call is a
slot of memory the two share: the argument as the `ioctl` number says,
and any ranges of the caller's memory the driver asks for in an answer
(`NODE_RETRY`), copied in by the caller's own thread; the last answer's
argument and ranges copied out by it too, so the driver never reaches
the caller's memory. The node is the kernel's: when the driver ends,
its calls end with `ENODEV`, files opened under it stay `ENODEV`, and
the next driver serves new opens. The test driver is `/test/nodedrv`,
for the same `edu` device.

A GPU's driver serves a DRM render node the same way
(`src/kernel/drm/served.zig`): `DRM_ATTACH` makes the node,
`/dev/dri/renderD<n>` (major 226), with its PCI device in `/sys` as
Linux lays out a GPU's, and a DRM device of the kernel's on it. DRM's
own requests stay the kernel's (`VERSION` with the driver's names,
`GET_CAP`, `GEM_CLOSE`, PRIME), on GEM objects of `drm.zig` as any
DRM buffer; the driver's range is forwarded through the node's slots.
A buffer the driver makes (`DRM_BUFFER_NEW`) is memory of the kernel's
mapped in the device's IOMMU domain, through a window of bus addresses
of its own, and by the driver; an answer gives it to the caller, the
kernel writing the caller's GEM handle and `mmap` offset into the
argument, and names the caller's handles for the driver by its ids. So
a buffer maps by its offset and leaves and comes back as a `dma-buf`
as a dumb buffer does, and its memory stays its holders' when the
driver ends. A buffer is charged to the program the driver first gives
it to, against its profile's `limit gpu`
([decisions](decisions.md#a-gpus-driver-process-serves-a-drm-render-node-drms-core-stays-the-kernels)).
A buffer may also be pages of one of the device's memory BARs (a
GPU's VRAM, `DRM_BUFFER_BAR`, `src/kernel/drm/bar_mem.zig`), which
programs map as device memory, through a handle or through its
`dma-buf` (a file of its own, taken back in as the same buffer on its
node alone); its GEM objects, `dma-buf`s and mappings hold it, and the
driver is told it is gone when the last of them goes. When the driver
frees it or ends, the kernel takes back every program's mapping of it,
so a touch after is `SIGBUS`, and the device is not claimed again
before that is done.
The window of bus addresses is as large as the device's DMA reach lets
it be, up to half of the machine's memory.
The last handle on one gone, the driver is told in the ring of
releases and frees it. The driver's events (`DRM_EVENT`) go into
an open file's queue of DRM events, which `read` and `poll` take. DRM's
sync objects stay the kernel's too: an answer names points of the
caller's objects for the kernel to wait for before it asks again, and
objects to put fences of the driver's in, which the driver signals
with `DRM_FENCE_SIGNAL` once its device is done; its end signals what
is left with `ENODEV`. The
test driver is `/test/drmdrv`, for the same `edu` device, whose DMA
fills the buffers it makes.

The network cards' drivers run this way, virtio-net's and the e1000e's:
`/usr/lib/myos/drivers/virtio_net` and `/usr/lib/myos/drivers/e1000e`
(`src/drivers/virtio_net_main.zig`, `src/drivers/e1000e_main.zig`), each
a static program in the initrd that declares the cards it matches in its `.myos_driver` section. At boot
the kernel reads that, makes a network device of its own for each card
it matches among the devices that can be handed out
(`src/kernel/pcinet.zig`), and starts the program for it with the
card's node; a thread of the kernel's waits for it and starts it again
whenever it ends (`src/kernel/driver_programs.zig`). The driver and the
kernel's network stack share memory through the descriptor: two rings
of 128 slots of 2 KiB, frames to send and frames received, each with
one producer and one consumer. The kernel copies a frame to send into a
slot and ends the driver's `read` when the ring had been empty; the
driver tells of the frames it received with one call for a batch, and
the kernel copies each out of its slot and gives it to the stack on the
driver's thread. A card whose device no IOMMU covers is not driven, nor a
virtio-net whose DMA would not go through the IOMMU (QEMU's
`iommu_platform=on`); a virtual machine without an IOMMU has no
network.

The virtio keyboard, mouse and tablet are driven the same way, by
`/usr/lib/myos/drivers/virtio_input` (`src/drivers/virtio_input_main.zig`),
one process each; and the xHCI USB controller with the boot-protocol
keyboards and mice on it by `/usr/lib/myos/drivers/xhci`
(`src/drivers/xhci_main.zig`, `xhci.zig`, `hid.zig`), one process for the
controller and all its devices. An event device is made at the attach of
a description its device has not had, from what the driver says the
device is, and kept while drivers come and go: a driver started again
attaches to the same ones (`src/kernel/pcinput.zig`). The driver puts
each device's events in a ring of 256 in a page the two share and tells
of them all with one call for a batch, which the kernel gives to evdev
on the driver's thread, stamped with the time of the device's interrupt.
A driver that ends lets go of the keys it had down. A USB keyboard's
keys give the kernel's terminal its characters too, made in the kernel
from the keys the driver reports (`src/kernel/input/console_keys.zig`),
as the PS/2 keyboard's do; the virtio keyboard's do not. The boot waits
up to 3 s for each such driver to say it has attached all it found. A
USB controller no IOMMU covers is not driven, so a machine without an
IOMMU has only its PS/2 keyboard; the boot log names each device left
without a driver and says to enable the IOMMU in the firmware. The PS/2
keyboard and mouse stay in the kernel
([why](decisions.md#the-ps2-keyboard-and-mouse-stay-in-the-kernel)).

The RTL8922AE Wi-Fi card's driver, `/usr/lib/myos/drivers/rtw89`
(`src/drivers/rtw89_main.zig` and the `rtw89_*.zig` beside it, Linux's
`rtw89` the reference), is run by hand: it has not yet run on the card.
The kernel makes the card's slot a radio driven by a process (above)
but does not start the driver. It reads its firmware from
`/usr/lib/firmware/rtw89/` (upstream `linux-firmware`'s, pinned and
fetched by `scripts/fetch-firmware.sh`), reads the chip's version and
its efuse, powers the MAC on, sets up the DMAC, the PCIe side and the
DMA rings, and downloads the WLAN CPU's and the BB MCU's firmware over
the H2C channel until the firmware says it runs. Then the MAC's own
init, as Linux's (`rtw89_init.zig`: the packet memories' and the
host's flow control's quotas, the first CMAC, the interrupt masks; the
second band, which Linux enables on this chip, in `rtw89_dbcc.zig`),
and the PCIe side's after it; the RX queue is read as the card
fills it (`rtw89_rx.zig`: frames, the firmware's C2H messages). It
attaches to the station layer as its radio, and a scan runs on the
firmware (`rtw89_scan.zig`: the probe requests given to it once, the
channels in lists, the start; frames heard on the channel it reports).
The radio is made ready after the MAC (`rtw89_radio.zig`, in Linux's
order): the baseband's, the RF's and the calibration engine's tables,
which are elements of the firmware file, are applied for the board and
the chip's cut (`rtw89_phy.zig`), and the firmware calibrates the DACs
and the receivers' DC offset. A channel the station layer asks for is
set on the MAC, the baseband and the RF with transmission held, with
the transmit power by rate and its limits for the efuse's country from
the file's tables (`rtw89_txpwr.zig`); a channel's calibrations are
commands to the firmware, each waited for as long as Linux waits and
no longer (`rtw89_rfk.zig`), in the layouts the firmware's version
takes. The signal of what is heard is read from a frame's descriptor
and from the PPDU's status (`rtw89_ppdu.zig`).
The chip's own trims are read from the efuse (`rtw89_trim.zig`), and
every two seconds the radio is looked after as Linux's track work does
(`rtw89_dm.zig`: the gain by the signal, the crystal by the frequency
offset, the energy detection's thresholds, the environment monitor);
with a BSS's channel taken, both RF paths are the first baseband's.
It sends frames (`rtw89_tx.zig`: a WD page per frame on the channel of
its access category or of management, given back by the card's release
report, whose status is told to the kernel) and follows the station's
join as the kernel tells it (`rtw89_join.zig`; the station's port and
its tables in `rtw89_port.zig`): at an association the firmware is
told the access point's rates for its rate adaptation, the channel
access parameters and the frames it sends by itself
(`rtw89_assoc.zig`); before a network is left the frames handed to the
card are waited for (200 ms at most, as Linux flushes), and a step of
the join the firmware did not take is told to the kernel and done
again whole the next time. A frame heard waits for its PPDU's
status, which has its signal, 2 ms at most from when it was kept
(`rtw89_hold.zig`). The keys stay in the
kernel, which encrypts and decrypts in software, so protected frames
go and come as they are. An error the firmware recovers from with the
driver is recovered as Linux does (the DMA stopped, the rings reset,
the firmware's steps waited for), also when it comes while a command
waits for its answer; one it cannot, or its watchdog,
powers the card off and ends the program (`rtw89_ser.zig`). SIGTERM
ends it in order: the network left, the station taken off the
firmware, the card powered off. Each stage of the bring-up is a line
of its log. Every register access goes
through one layer (`rtw89_io.zig`) over a bus that is the card's mapped BAR or, in the
host tests, a model of the card (`tests/host/rtw89_model.zig`, its RF
registers and calibrations in `rtw89_radio_model.zig`), and that
layer refuses every write that could program the efuse
([decisions](decisions.md#the-rtl8922ae-its-firmware-from-upstream-its-efuse-never-written-run-by-hand-until-tried)).

The NVIDIA GB20x's driver (the RTX 5070 Ti's GB203 and its family),
`/usr/lib/myos/drivers/nvidia` (`src/drivers/nvidia_main.zig` and the
`nvidia_*.zig` beside it, nova-core and nouveau the references), is run
by hand too, and the kernel has no device of its own for the card: its
slot is handed to a process as any other. It brings the card up to
GSP-RM running, checks the card's memory over it, and serves the card
(below). It identifies the chip (`BOOT_42`) and
refuses anything but a GB20x, a vGPU setup and a GSP already running;
parses GSP-RM 570.144's three files from `nvidia/gb202/gsp/` in
`/usr/lib/firmware/updates` (where `firmware fetch` puts them), else in
`/usr/lib/firmware`, and checks the FMC's SHA-384 and
ECDSA signature (`nvidia_fw.zig`); waits for the FSP's secure boot and
works out the framebuffer's reserved parts (`nvidia_gsp.fbSizes`);
fills its DMA memory (GSP-RM's image and its radix3 table, the
bootloader, the WPR metadata, LibOS's arguments and logs, the two
rings: `nvidia_gsp.zig`); queues the system's description and the
registry; sends the Chain of Trust to the FSP (`nvidia_fsp.zig`); waits
for the FMC to let go of the GSP and its core to run; takes GSP-RM's
`INIT_DONE` and its static information; checks the card's memory (below); and stops it again. Every
register write goes through one layer (`nvidia_io.zig`) that lets
through only the writes on its list, over a bus that is BAR 0 or, in
the host tests, a model of the card (`tests/host/nvidia_model.zig`)
([decisions](decisions.md#the-nvidia-gb20x-gsp-rm-through-the-fsp-a-list-of-the-writes-it-may-make-its-firmware-fetched)).

Once GSP-RM runs, the driver serves the card (`nvidia_card.zig`
starts and ends the parts in order): its memory (below), then the
channels, the render node and the display, from one loop that serves
the node's rings and the display ring and looks at the channels'
semaphores.

- **The channels** (`nvidia_chan.zig`). The engines and their non-stall
  interrupt vectors come from GSP-RM's tables. The graphics engine's
  golden context is made once. Channels of the graphics engine or of a
  copy engine of their own are allocated, bound and scheduled with
  their objects.

  A submit writes the channel's GPFIFO entries, then its own entry that
  releases the channel's semaphore and raises the non-stall interrupt,
  then `GP_PUT` in USERD and the doorbell. `service` clears the
  interrupt leaves and reads the semaphores. A robust-channel error
  kills its channel. The channels take their memory through an
  interface (`nvidia_memif.zig`) that the memory part provides.
- **The driver's copies** (`nvidia_copy.zig`): a channel of the
  driver's own on a copy engine, in an address space of its own, which
  copies the display's pictures from the kernel's pages into VRAM.
- **The render node** (`nvidia_drm.zig`) serves nouveau's uAPI over the
  served DRM node in rounds (`nvidia_node.zig` reads the node's rings);
  the driver attaches it as `nouveau` 1.4.3, so NVK takes it as
  Linux's. Its fences are the kernel's, signalled with
  `DRM_FENCE_SIGNAL` when the semaphore says the work is done. A VRAM
  buffer is a window of BAR 1, cleared before it is handed out.

A program's channel is made without privilege, as nouveau makes them
(the driver's own copy channel is the one privileged channel), bound
and scheduled, and its graphics context promoted after that. Each
channel's USERD is a page of its own. Instance blocks and context
buffers are cleared before GSP-RM is given them, and `GP_PUT` is read
back through BAR 1 before the doorbell. System memory is mapped in
4 KiB pages; VRAM in 64 KiB pages where it is aligned to them.

The driver says each step it completes (`STAGE <name> ok`) and, where
one fails, the last stage, the last register it touched and the last
call it made to GSP-RM, from what its register layer and its object
layer keep (`nvidia_io.Last`); `--trace` and `--trace-regs` say every
call and every register access. `--check` reads the chip, the files
and the card's secure boot's state and writes nothing; `--pattern`
shows a picture of the driver's own on every monitor through the same
requests the kernel's DRM card sends
([using](using.md#an-nvidia-card)).

The card's display (`nvidia_disp.zig`, `nvidia_evo.zig`,
`nvidia_dp.zig`, `nvidia_present.zig`) is offered through the kernel's
DRM card as virtio-gpu's is: the driver attaches a display to its node
and serves the display ring's 2D requests. Over GSP-RM it makes the
display's objects (instance memory, the common display object, the
GB202 display and its channels: the core channel, and for each head a
window channel and its immediate channel, each with a 4 KiB push buffer
in VRAM; the display's internal controls go to GSP-RM's own subdevice,
as nouveau's do), finds the outputs, reads their EDIDs, takes a SOR for an
output, and writes the channels' methods itself: a mode set is one core
update interlocked with the window's, a flip one window update, shown
at the head's next vblank, when the window's notifier is written. Each
window is given an identity input look-up table and each head an
identity output one, as nouveau gives them where a program sets none.
On a
DisplayPort output the driver reads the sink's DPCD and EDID over AUX
(no transaction of an address alone, which these cards do not take),
GSP-RM trains the link at the lanes and rate the driver picks, and the
SOR's single stream is set up with the watermark the driver works out.
A resource of the kernel's gets a linear surface in VRAM that the copy
engine copies its pictures into, or is scanned out of the kernel's
pages where no copy engine runs; a flush ends once its flips are shown
([decisions](decisions.md#the-gb20xs-display-through-the-kernels-drm-card)).
A card that holds the firmware's framebuffer is the console's and is
not handed out, so it is driven where another GPU holds the screen (or
in QEMU, given the card by VFIO).

Over GSP-RM the driver allocates, controls and frees GSP-RM's objects
(clients, devices, subdevices, events, address spaces) through one
layer (`nvidia_rm.zig`): each call a message on the command ring, larger
ones in continuation records, the reply waited for with GSP-RM's own
messages handed to their handlers meanwhile, and every object it holds
kept so that freeing a parent drops its children and the driver's end
frees them all. Its memory (`nvidia_mem.zig`) is VRAM below what the
boot reserved, from GSP-RM's usable regions, handed out by a first-fit
allocator; the page tables are the driver's own, in the format
Hopper and Blackwell's MMU reads (`nvidia_mmu.zig`: five levels, 4 KiB,
64 KiB, 2 MiB and 512 MiB pages), kept in VRAM and written through BAR
0's window onto it, each change followed by a TLB invalidation the
driver waits for. BAR 1, how the CPU and programs reach VRAM, has
GSP-RM's root with the driver's tables under it; a window of it is what
the kernel's served node hands a program as a buffer of the BAR
(`DRM_BUFFER_BAR`). A GPU address space is GSP-RM's
`FERMI_VASPACE_A`, allocated as externally owned and given the
driver's root, so binding a buffer needs no call to GSP-RM
([decisions](decisions.md#the-nvidia-gb20x-gsp-rm-through-the-fsp-a-list-of-the-writes-it-may-make-its-firmware-fetched)).
The window's writes are on the I/O layer's list only inside the VRAM
the driver was given (its heap, BAR 1's tables), never GSP-RM's own
memory. The host tests' model has VRAM, the window and the
invalidation, and reads the tables as the MMU would
(`tests/host/nvidia_vram_model.zig`), with GSP-RM's objects in
`nvidia_rm_model.zig`, the engines that run the channels in
`nvidia_chan_model.zig` and the display in `nvidia_disp_model.zig`;
joined, they run the whole driver, its VRAM one memory file that BAR
1's aperture maps where the driver's tables say.

The IOMMU also maps pages for one request at a time, for a device
whose driver is a process to reach the kernel's own pages without a
copy (what a disk's driver in a process is to be given: the page
cache's pages of each read or write). `iommu.mapPages` maps any pages
at bus addresses the caller chose, the device's access read-only or
read-write, as 2 MiB leaves where the pages are one aligned run;
`iommu.unmapPages` takes down a batch of such mappings with one range
invalidation of the IOTLB (VT-d's page-selective one with its address
mask, AMD-Vi's INVALIDATE_IOMMU_PAGES with its size bit) and waits for
it, so that once it returns the device can no longer reach the pages.
A `Window` gives out the bus addresses, naturally aligned blocks from
a bitmap (`src/drivers/iova.zig`); the page tables of both IOMMUs are
one walker over their two entry formats (`src/drivers/iommu_table.zig`).
A page is held (`pmm.share`) from its mapping until the invalidation
that unmaps it has ended, so one its owner lets go of meanwhile is
freed only then; a domain taken down lets go of every page still
mapped in it. VT-d's invalidations go through its invalidation queue
(the descriptors and an invalidation wait, the queue's tail written
once), AMD-Vi's through its command buffer the same way (the commands
and a COMPLETION_WAIT, its tail written once): under QEMU each costs
one exit, whatever its size. A unit that says it may hold entries that
were not present (VT-d's caching mode, which QEMU's `intel-iommu` says
only with `caching-mode=on`; AMD-Vi's NpCache, which QEMU's says) is
told of new mappings too: `iommu.mapPagesUntold` leaves that to the
caller, which tells it of a whole batch with one invalidation
(`iommu.tellMapped`).

A disk whose driver is a process is the kernel's block device
(`src/kernel/pcblock.zig`), made for its device by whoever starts the
driver and registered at the driver's first attach, with what the
driver says the disk is (block size and count, largest transfer,
model); a later attach that says another disk is refused. Its requests
go to the driver through two rings in memory the two share: a
submission ring of 64-byte entries (op, first block, count, tag, the
bus address of its pages), the kernel the producer, and a completion
ring of tags and statuses, the driver the producer; up to 256 requests
are the driver's at once, each in a slot of the kernel's whose tag
carries the slot's generation (`src/kernel/pcblock_core.zig`). A small
request (as many pages as are copied in the time an IOMMU invalidation
takes, timed at each attach) is copied through a pool of 2 MiB of the
disk's own, mapped once in each driver's domain, so the IOMMU is not
told of it at all. A larger one is not copied: its pages, the page
cache's own, are mapped in the device's domain as it is put in the
ring, one run of bus addresses from the window's (writable by the
device only for a read), the batch
told to the IOMMU once; a buffer that shares its pages with other data
goes through pages of the disk's own instead. A request is at most 512
KiB (128 pages), the page cache's largest write-back. The driver's
`read` ends when a request goes into a ring it had emptied; it tells of
its ends with one call for a batch, in which the kernel checks each
tag; then every one of the batch's pages is unmapped with one waited
invalidation, and only then are they ended: on the driver's thread when
it has no other request, else by a thread of the kernel's, so that the
driver goes on with its device meanwhile, and the ends that come while
an invalidation is under way are ended together under the next. When
the driver ends, the requests it had go back to the head of the queue
in order for its next run, once its device's domain is taken down;
with no driver a request waits up to 30 s and ends with `NoDevice`,
and a driver that holds one longer than 30 s is killed and started
again
([why](decisions.md#a-disks-driver-is-a-process-the-block-layer-across-shared-rings-the-page-caches-pages-mapped-per-request)).
It is tested with `/test/blockdrv`, a driver without a disk that keeps
its blocks in a file and moves them through QEMU's `edu` device, and
is the disk of the NVMe driver that runs as a process
(`src/drivers/nvme_driver.zig`, `/usr/lib/myos/drivers/nvme`): one
thread, up to four queue pairs of 64 entries, chosen by room, a
request's run of bus addresses in one SGL descriptor where the
controller takes them (PRP lists in pages mapped once where not),
doorbells rung once a batch, completions on one MSI-X vector (looked for up to 100 µs before
it waits for it, while it has requests out),
and its own aborts, resets and retries. It drives every NVMe controller,
the root's disk's too: each disk is made and named (`nvme0n1`,
`nvme1n1`, ... in the order the controllers were found) when its driver
program is found at boot, and the boot waits up to 10 s for every
disk's driver to attach before it looks for the system's image on them,
then goes on without the ones that did not, with a log line
([why](decisions.md#the-nvme-driver-as-a-process)).

A virtio-gpu is DRM's card (`src/kernel/pcgpu.zig`), made for its
device by whoever starts its driver
(`src/drivers/virtio_gpu.zig`, `/usr/lib/myos/drivers/virtio_gpu`,
behind the IOMMU: QEMU's `iommu_platform=on`) and made the card at
the driver's first attach, with what the driver says the display is
(outputs, features, capability sets). A display device whose driver is
run by hand (the NVIDIA card's, below) has no such card made for it
ahead: its node's first display attach makes it, for a device of PCI's
display class only, whose DMA reaches the display's bus addresses (38
bits, said in the attach). The driver the kernel starts takes the
firmware's card under whatever has it open, as Linux's driver takes
`simpledrm`'s. For a driver run by hand the switch happens only while
no program holds the firmware's card open: an attach that comes while
one does is refused with `EBUSY`, and no program can open the card
while the switch runs. When such a driver is gone and no program holds
its card (no open file, no buffer that is a resource of the device),
DRM's card is the firmware's again and the next driver may say another
display; a card a program still holds stays the display's, without a
driver, until it is closed. The display's command
pool and its window of bus addresses lie in the 8 GiB below the
driver's own DMA memory (`pcidev_uapi.GPU_BUS_BASE`), so a driver that
serves a display and a render node from one device has the bus
addresses of each apart. What the card needs to stay
right is the kernel's: the resource numbers, the pages of each
resource mapped as one run of bus addresses, command streams copied
into a pool of 2 MiB of the kernel's own (mapped once in each
driver's domain) and the device's until their fence is answered, the
places of the host-visible region, and the EDIDs, which the driver
hands over as bytes and the kernel checks and makes modes of. The
driver turns each request (`driver.GpuRequest`, 256 bytes, in one of
256 slots the two share; a ring of tags each way, as a disk's) into
the device's commands and ends it with the device's answer. A commit
is sent whole and waited for once, at its flush; a command stream is
not waited for, its fence signalled when its request ends. The
firmware's framebuffer and the console stay in the kernel, and a
display whose BAR holds that framebuffer is not handed out. When the
driver ends, its requests end with an error and their fences are
signalled; requests wait up to 5 s for the next, and a driver that
holds a request longer than 10 s is killed. At the next attach the
kernel first makes the display again: each 2D resource with its number
on its pages, then each output's scanout and picture. Contexts of the
host's renderer, 3D resources and blobs are lost with the driver, and
a file whose context was made before gets `ECANCELED` until it closes
([why](decisions.md#the-display-driver-as-a-process)).

With the display out, no device driver that reaches memory by DMA is
left in ring 0. What stays there, and why: the serial port, for the
kernel's own messages even when nothing else works; the timers and
the interrupt controllers, which the scheduler and every driver's
interrupts rest on; PCI's enumeration, which finds the devices that
are handed out; the PS/2 controller, the kernel console's keyboard
([why](decisions.md#the-ps2-keyboard-and-mouse-stay-in-the-kernel));
and the firmware's framebuffer the console draws on.

**Device nodes.** A device is reached through a node of the tree, as on
Linux: a name with a type (character or block) and a device number
(Linux's major and minor, `src/kernel/devices.zig`). A filesystem keeps a
node as it keeps a FIFO, a name and a word (`devices.Special`: a FIFO's,
a socket's name's or a node's, which the cache of names keeps too), and
an `open` goes by the word, never by the name: the table from number to
driver is `devices.charOf` (`null` 1:3, `zero` 1:5, `full` 1:7, `random`
1:8, `urandom` 1:9, `tty` 5:0, `console` 5:1, `ptmx` 5:2, a
pseudo-terminal's slave 136:n, an input device's event device 13:64+n) and, for the disks, their partitions and
the seed, `block/devnode.zig` (259:n, n their place in the registry); a
number nothing has is `ENXIO`. So a node made with `mknod` anywhere opens
the same device, one renamed still does, and `stat` gives its type,
`st_rdev`, mode and owner. `/dev` is a filesystem in memory of its own
(`fs/devtmpfs.zig`, Linux's devtmpfs), filled at boot with a node for each
of these devices (Linux's modes; all root's), `pts`, the links `fd`,
`stdin`, `stdout` and `stderr`, a node for every block device the
registry has or adds, and one in `input` for every input device; programs change it as any filesystem in memory.
`/dev/pts` is devpts (`fs/devpts.zig`): a node for each pseudo-terminal
whose master is open, which the cache of names is told of when one comes
or goes. Both can be mounted elsewhere too (`mount -t devtmpfs`, `-t
devpts`), one filesystem wherever they are, with the device numbers
`stat` gives them (0:23, 0:24). Nodes can be made in `/tmp`,
`/dev` and on myfs (an inode of the type, its number on the medium);
FAT32 and devpts answer `EPERM`, as Linux's do, and the image and EROFS
`EROFS`. Making a device's node needs user 0 with no view
([decisions](decisions.md#device-nodes)).

**`/proc` and `/sys`.** What the kernel tells of the processes and the
machine is three filesystems of its own, mounted at boot like `/dev`:
proc at `/proc` (`fs/proc.zig`), sysfs at `/sys` and cgroup2 at
`/sys/fs/cgroup` (`fs/sysfs.zig`, one implementation over the tree
`procfs.sys_tree` describes, with the disks of the block registry in
`/sys/block`: each a directory with its `size` and `device/model`, no
partitions; and the input devices' directories, `/sys/class/input` and
`/sys/dev/char`, by `input/evdev.zig`; every PCI device the scan found, in
`/sys/devices/pci0000:00` and `/sys/bus/pci`, by `pcisys.zig` over
`pci_sysfs.zig`, behind the display card's and the served DRM nodes'
layouts, which keep their own devices; a device's `uevent` file, written,
sends its event, `uevent.zig`), each with the device and `statfs` magic
Linux's has (0:20 and 0x9fa0, 0:21 and 0x62656572, 0:22 and 0x63677270)
wherever it is mounted, so `mount -t proc` puts `/proc` into a tree a
process enters with `chroot`. Nothing of them is kept in the cache of
names (`Fs.uncached`): processes come and go, and `/proc/self` is a link
to the caller's directory, so every walk asks `what` a name at a time,
which parses the name (`procfs_core.parse`) and looks a process up at
most once. A name's handle says what it is (`procfs_core.Handle`: a
kind, a generated file, a process's and a thread's ID or a descriptor)
and is its inode number too, so `stat`, a listing and `fstat` agree;
IDs of 2^22 and up (past Linux's `PID_MAX_LIMIT`) are not shown. Their
files are texts made when one is opened (`Fs.generated`): the walk says
a file and its handle, and the system call layer makes the text from the
handle (`procfs.zig`); no path of `/proc` or `/sys` is compared as text.
The caller's own `/proc/<pid>/exe` is a file to the walk, not a link it
follows by a text: it opens, runs and `stat`s as the program the
process runs, view or not, and `readlink` gives the program's path as
the view shows it, as Linux's link leads to the file itself. Another
process's `exe`, `cwd`, `root` and `fd/<n>` are links by their text,
read and followed only by who may trace it (`vfs.What.refused`:
`EACCES` to the rest).

**Input devices.** Every keyboard and pointer is an event device as
Linux's evdev makes it (`src/kernel/input/`): `/dev/input/event<n>`,
read as `struct input_event`, asked with the `EVIOC*` requests, waited
on with `poll` and `epoll`. A driver registers what its device can
report and reports values from its interrupt handler; the rules of
what goes on to the open files and when are Linux's, in a file tested
on the host (`evdev_core.zig`), and each open file has its own ring.
The drivers: the PS/2 keyboard (which gives the terminal its characters
besides) and mouse, virtio-input and the USB keyboard and mouse
(`hid.zig`), the last two processes (above). Read: `src/kernel/input/evdev.zig`,
[decisions](decisions.md#input-devices-are-evdev).

**The display and a desktop session.** The screen is a KMS device
with Linux's DRM uAPI (`src/kernel/drm/`): dumb
buffers, framebuffers, atomic commits, and PRIME, by which a dumb
buffer leaves as a `dma-buf` and comes back as a handle in another
file of the card. Its driver is the firmware's framebuffer, as
`simpledrm`, or, where the machine has one, virtio-gpu's 2D side
(`src/kernel/pcgpu.zig`, its driver a process, below) as Linux's
`virtio_gpu`: an output (a
plane, a CRTC, an encoder and a `Virtual` connector) for each the
device has, any size from 32 to 8192, the modes from each output's
EDID; each dumb buffer is a resource of the device's over its own
pages, and an output shows the framebuffer's resource itself, the part
written sent to the host and flushed, with no copy. When the host
changes an output (turned on or off, resized), the driver asks again
and the card sends a hotplug event (`HOTPLUG=1`), as Linux's does; a
compositor then looks again (wlroots, as on Linux, only at connectors
that came or went: a resized output keeps its mode until the
compositor is told). The console stays on the firmware's screen. Where the virtio-gpu has a 3D side (virgl), the card also answers
Linux's `virtgpu` ioctls: each open file gets a context of the host's
renderer that can name only the buffers the file holds, 3D resources,
and command streams sent to it as they are, each with a fence that
comes out as a sync file or goes into DRM sync objects, and blob resources, whose memory of the
host's is mapped into a program from the device's host-visible region
(a place of it for each blob, given once); the render node `/dev/dri/renderD128` makes
these calls alone
([decisions](decisions.md#virtio-gpus-3d-side-a-context-of-the-hosts-renderer-for-each-file)). DRM's
sync objects (`src/kernel/drm/syncobj.zig`), binary and timelines
made of chains of the sync files' fences, are the kernel's on a
virtio-gpu and on a node a driver process serves
([decisions](decisions.md#drms-sync-objects-are-the-kernels-on-every-device-that-has-them)).
A desktop is Debian's, started from Debian's side: as
user 0, `systemd-udevd` and `udevadm trigger` give the input devices
and the card their properties and `seatd` (with no virtual terminal,
`SEATD_VTBOUND=0`) opens them for the compositor; a person logged in
([sessions](#subsystems)) starts sway, which draws with the CPU
(`WLR_RENDERER=pixman`, `LIBSEAT_BACKEND=seatd`) in their runtime
directory. Its clients draw with the CPU too: OpenGL
and OpenGL ES with Mesa's llvmpipe and Vulkan with its lavapipe, which
hand sway their frames in shared memory (`wl_shm`) and need no GPU,
render node or `udmabuf`. Where the virtio-gpu has a 3D side, sway runs as a
person in groups `video` and `render` and renders with OpenGL ES
(`WLR_RENDERER=gles2`) through Mesa's virgl on the render node, as do
OpenGL clients such as glmark2, and Vulkan clients such as vkcube go
through Mesa's Venus where the host offers it. niri, built
from its pinned source (the "niri" workflow publishes it as a release
of MyOS's own repository), runs
the same way on that 3D side (it takes no software renderer), set up and
started by MyOS's `desktop` (`app/bin/desktop.zig`). Read: `src/kernel/drm/drm.zig`,
[decisions](decisions.md#a-desktop-session-is-started-from-debians-side).

**Hardening.** What limits a bug or an attacker: SMEP, SMAP and UMIP
where the CPU has them; the kernel is never writable and executable at
once under any address, its relocated constants are read-only once it
runs, and its code is read-only in the direct map too; kernel and user
stacks and the kernel image are at random addresses (the direct map, the
heap and the kernel stacks' region are not); user addresses are
clamped without a branch before a copy, and descriptor numbers clamped
before they index (Spectre v1); freed memory is poisoned in debug builds;
pages are zeroed before they reach another process; CPUs on which
programs could read kernel memory (Meltdown) are refused. Read:
`src/kernel/random.zig`, `src/arch/x86_64/usercopy.zig`, `nospec.zig`,
`meltdown.zig`.

**Network.** One card (virtio-net or the e1000e, whose drivers are
processes across shared rings, the frames taken on the driver's thread
with the card's interrupt off while there is work, as Linux's NAPI),
and IP over the interfaces beside it (a Wi-Fi station's `wlan0`) as
over the card: every interface has its own address, subnet, default
route with a metric and ARP table, set through route netlink as `ip
address` and `ip route` set them; a datagram goes out on the subnet of
the longest prefix that holds its destination, else by the default
route of the lowest metric (the card's, metric 0, first); frames for
an interface beside the card go through a ring and a thread of their
own, since its station layer sleeps. ARP,
IPv4 with fragments, ICMP, UDP, DHCP on every interface that has a
link (`wlan0` once its supplicant has joined; the lease kept, renewed,
given back when a program brings the interface down, and asked for
again while nobody answers; a thread for each interface beside the
card; an address set by hand is left alone; `/etc/resolv.conf` names
each lease's name server), and a TCP of MyOS's own: SACK with
RACK and D-SACK, PRR, delayed acknowledgments and Nagle, SYN cookies,
keepalive, a lock per connection, loopback taken in on the sending CPU,
local ports chosen as Linux chooses them (RFC 6056, a walk per peer).
Sockets: TCP, UDP, ICMP echo, Unix domain (stream, datagram and
`SOCK_SEQPACKET`, with descriptors passed, and
who is at the other end and who sent a message as Linux tells them:
`SO_PEERCRED`, `SO_PEERGROUPS`, `SO_PASSCRED`, `SCM_CREDENTIALS`),
route netlink, device events (`NETLINK_KOBJECT_UEVENT`: the
kernel's, and udev's messages between programs, chosen by a socket's
classic BPF filter), and generic netlink (`NETLINK_GENERIC`) with Wi-Fi's
`nl80211`; and packet sockets (`AF_PACKET`) on the interfaces beside
the card (a Wi-Fi station's, `net/links.zig`), which route
netlink and the interface `ioctl`s show and bring up. A process reaches the network only within its grant
(`myos_net`); a packet socket only within one that reaches every
address and port. Read:
 `src/kernel/net/stack.zig`, `net/tcp.zig` (the
protocol, tested on the host and with packetdrill scripts),
`src/kernel/socket.zig`, `unix.zig`, `netlink.zig`, `netgrant.zig`,
`uevent.zig`, `bpf.zig`, `packet_socket.zig`, `net/links.zig`.


**Wi-Fi without a radio.** The parts of a Wi-Fi station that need no
card, as pure code over byte buffers with no allocation and no
randomness of its own (the caller gives the nonces and SAE's random
values), so that the kernel or a driver process can take it as it is (the
kernel's station layer does, below). 802.11's MAC headers in every addressing form,
the management frames a station reads and sends (beacon, probe,
authentication, association, deauthentication, SA Query), elements with the RSN
element as hostapd accepts it, a scan result summed up from a beacon,
and data frames to and from Ethernet through LLC/SNAP. WPA2's keys: the
PMK from a passphrase, the PTK by the SHA-1 PRF or the SHA-256 KDF, AES
key wrap, EAPOL-Key frames with their MICs, and the supplicant's side
of the 4-way and group key handshakes, which checks the replay counter
and the MIC before it uses a frame, refuses an RSN element other than
the beacon's, and answers a resent third message without installing
the keys again; and the authenticator's side, with the group key and
the integrity group key in the third message, for the test's access
point, whose beacons, authentication and association answers and data
frames are built here too. SAE over P-256: the password element by hunting and
pecking (all 40 rounds run) or by hash-to-element, the commit, the KCK,
PMK and PMKID, the confirms, and the anti-clogging token and rejected
groups an access point may ask for. BIP (CMAC-128 and -256, GMAC-128
and -256) over group-addressed management frames, with its Management
MIC element. CCMP-128 and -256 and GCMP-128 and
-256 over a whole MPDU, with the AAD and nonce from its header and a
replay counter per TID. AES with CCM, GCM, CMAC and GMAC is its own (`aes.zig`):
constant-time (the S-box computed by a bitsliced circuit, no table
indexed by key or data) and a few hundred bytes of stack, as the
kernel's data path needs; std.crypto's keeps kilobytes on the stack in
a Debug build ([decisions](decisions.md#wi-fis-station-layer-is-in-the-kernel)).
The hashes, HMAC, CMAC (for EAPOL-Key's MIC), PBKDF2, AES key wrap and
the curve are std.crypto's, used by programs and the tests. Read: `src/net/wifi/`
(`frame.zig`, `ie.zig`, `kdf.zig`, `eapol.zig`, `sae.zig`, `cipher.zig`,
`bip.zig`, `aes.zig`), and
[research](research.md#wi-fi) for what the rest of Wi-Fi needs.

**Wi-Fi as programs see it.** Generic netlink's controller and the
`nl80211` family, Linux 6.12's messages to the byte, so that
`wpa_supplicant` and `iw` find what they look for: the wiphys and what
they can do (the dump split into Linux's parts when asked), their
interfaces, scans and their results, the regulatory domain,
registrations for management frames, and the events of each on the
family's groups. The regulatory domain is the world's, built in, until
a program sets a country (`REQ_SET_REG`: every country of
wireless-regdb's database is built in, made from its `db.txt` by
`tools/regdb` at build time); it holds every radio's
channels as cfg80211 holds them (disabled where no rule allows a
channel, passive where it forbids sending first, radar, the power),
and a scan only listens where it is passive. An access point's
Country element narrows it while a station is connected, intersected
with what holds, so it never widens it; each change is told on
`regulatory`. The messages, the checks and the state are pure code
(`net/genetlink.zig`, `net/nl80211.zig`, `net/regdom.zig`, host-tested);
`wireless.zig` holds the one state behind a mutex and sends what it
causes to the sockets that listen. Below it is a radio
(`net/radio.zig`, the part of Linux's `struct wiphy` and `cfg80211_ops`
a station needs): it describes itself, is asked to scan and reports
what it heard from a thread of its own. The joining commands, the keys
and the frames a program sends go to the radio's station layer through
`radio.Mlme`; what follows comes back as `nl80211`'s events on `mlme`,
and the control port's frames (EAPOL) go to the socket that owns the
connection. Read: `src/kernel/wireless.zig`, `src/kernel/net/genetlink.zig`,
`net/nl80211.zig`, `net/radio.zig`.

**The 802.11 station layer.** What Linux's mac80211 does for a station
on a radio that sends and takes frames as they are: joining as
`nl80211` asks (open or SAE authentication, whose commit and confirm
the supplicant makes; association; leaving), with mac80211's three
tries 200 ms apart; the keys the supplicant installs; and the data
path, Ethernet frames to data frames through LLC/SNAP and back, CCMP
and GCMP with a replay counter per key, the port closed to all but the
control port's EAPOL until the supplicant authorizes the AP, and
deauthentication, disassociation and robust action frames protected
and checked once management frames are protected: the AP's to all
under BIP with the IGTK, its IPN only ever growing; an unprotected
one dropped and told on `mlme` as `UNPROT_DEAUTHENTICATE` or
`UNPROT_DISASSOCIATE`, for the supplicant's SA Query; the AP's SA
Query request answered by the station layer itself, other action
frames passed to the program that registered for them. The 4-way handshake and SAE are the
supplicant's, as with mac80211. The steps are pure code
(`net/station.zig`, host-tested); `wlan.zig` gives them a mutex, the
radio's frames, a scan in software (probes on each channel asked for,
then a dwell), a thread for the deadlines, one that tells `nl80211`
what happened (never from within a call it made), and the station's
network device `wlan0` beside the stack's card (`net/links.zig`: route
netlink, the interface `ioctl`s and packet sockets see it; its carrier
is the open port; each interface beside the stack's gets the next
number, none given twice, as Linux's `dev_new_index`). Once a program
gives `wlan0` an address, the IP stack carries its frames as the
card's; packet sockets see them too. Its radio is the virtual
pair's first (`net/hwsim.zig`, as Linux's `mac80211_hwsim`: an air
between two radios, a frame heard by the other radio on the same
channel); the second is `hwsim0`, its frames as they are through a
packet socket, for a program to be the access point. The test kernel
makes both (and, when the host asks with `opt/myos/wifi`, the boot
into Debian, for its `wpa_supplicant`). The other kind of radio is a
card whose driver is a process (`pcradio.zig`): the kernel makes its
device's slot a radio, the process attaches with `WIFI_ATTACH` (its
address, its bands, whether its firmware scans, and the version of
the entries it was built for: another than the kernel's is refused
with `EPROTONOSUPPORT` and told the kernel's), and the station,
`wlan0` and its wiphy come with it and go when the process lets go
of the device. Frames to send, the channel to listen on, scans and
the station's network (its BSSID once it authenticates; once
associated its AID, the rates both sides have and the slot time, the
beacon interval of the scan's entry and the DTIM period of the
scan's beacon or else of the first beacon after, neither changed by a
later beacon; a network joined is told before the frame of that step,
one left after its last frame) go to the process
through a ring in shared memory, frames heard, how the frames sent
went (acknowledged or given up), a
scan's end and that the card did not take the network told (the
station then leaves it) come back through another, each side told only when it
emptied the ring before (as a network card's driver's, `pcinet.zig`).
A radio whose firmware scans is handed the whole scan (its channels,
each marked passive where the rules forbid sending first, its SSIDs
and elements) and says when it ended; the station layer visits the
channels itself otherwise. The station layer watches the connection
itself, as mac80211 does for a radio that does not: an access point
not heard for seven beacon intervals (no beacon, no frame, no
acknowledgement) is probed, and left after five probes half a second
apart without an answer, with a deauthentication for inactivity told
as the station's own (the interval is the access point's between
10 and 10000 time units, 100 where it says none); a scan holds the
watch, for no longer than its channels can take (150 ms each and two
seconds) where its end is never told. One station at a time: whichever radio
comes first. Read: `src/kernel/wlan.zig`, `src/kernel/net/station.zig`,
`net/hwsim.zig`, `src/kernel/pcradio.zig`.


**Views and rights.** What a process may name and do is narrowed, never
widened: a view lists the paths and the abstract socket names it sees,
each descriptor carries what may be done with it, and a socket carries
its network grant. Denials are errors, never a signal. A view also has
a root and a mount table: `chroot` makes a directory the root, as
Linux's (the process's root, no mount), `pivot_root` makes a mount the
root and puts the old root's mounts below it, with Linux's rules and
for every process of the table that had the old root, and
what is seen elsewhere than where it is is a mount in the view's table
(`mount` with `MS_BIND`, a `tmpfs` of its own). Paths are made plain and
links read from the root, the kernel keeps the paths they are, and what
is shown back (`getcwd`, `/proc/self/exe`, `/proc/self/mountinfo`) is
said from the root; what a process reaches is still the view's paths,
so a root never widens. Read:
`src/kernel/view.zig`, `mounttable.zig`, `process.zig` (`Rights`),
[decisions](decisions.md#security).

**Profiles.** The kernel holds a table of profiles, loaded whole by
user 0's loader (`profiles`, run by `init` at boot) from the files of
`/etc/myos/profiles` and `/usr/share/myos/profiles`. At `execve`,
after the set-ID bits, it finds the program's path there (a script
with none: its interpreter's; a person's program with none: the
default) and narrows the process's view, its write limit (paths outside
it are as on a read-only mount), its network grant and its limits to
what the profile gives. Read: `src/kernel/profiles.zig`,
`profile_apply.zig`, `profile_table.zig`, `app/bin/profiles.zig`,
[decisions](decisions.md#how-a-profile-works).

**Sessions.** A person logs in through MyOS's `login`
(`/usr/lib/myos/login`, `app/bin/login.zig`; `/usr/sbin/login`), run by
user 0 on a terminal (`init` starts it on the console at boot and after
each session, `login -f root` where MyOS runs from memory; root with no
password set chooses one there:
[decisions](decisions.md#a-login-on-the-console)): it checks the password against `/etc/shadow`
(yescrypt and SHA-512 crypt, `app/pwhash.zig`), marks itself with the
person's login user and a new session (`/proc/self/loginuid`, which
every process it starts inherits and a person cannot change), mounts
their runtime directory `/run/user/<uid>` (a `tmpfs` of a tenth of the
memory, theirs with mode 0700) at their first session, and starts their
shell as them, which the kernel gives the person's view (their home and
runtime directory to change). When the shell ends, the kernel ends every
process of the session in one step (`myos_end_session`,
`process.endSession`: a process forking meanwhile makes no child), and
the directory is unmounted after the person's last session. Read:
`app/bin/login.zig`, `src/kernel/process.zig` (`setLoginUid`,
`endSession`), [decisions](decisions.md#a-session-at-login).

**Diagnostics.** Log levels, assertions per subsystem, symbolized
backtraces, and fault reports. Read: [debugging](debugging.md),
`src/kernel/debug/`.

## The filesystem layout

Linux's, as the Filesystem Hierarchy Standard has it, in the "merged
`/usr`" form of Debian 13: programs built for Linux have
paths written into them (`/bin/sh`, the loader in `/lib64`, `/etc/...`),
so MyOS uses those names rather than names of its own, and Debian's tree
laid over the image ([persistence](persistence.md#part-three-the-state-volume-over-the-image))
finds the layout it has.

| Path | Holds |
| --- | --- |
| `/usr/bin` | Programs: MyOS's own (`sh`, `ls`, `cat`, `ps`, ...: `app/bin/`) and installed ones |
| `/usr/sbin` | The system's programs, as Debian puts them; in the image `init`, `profiles` and `login`, links to MyOS's |
| `/usr/lib/myos/login` | MyOS's `login`, which gives a person a session on a terminal (`/usr/sbin/login` is a link to it) ([sessions](#subsystems)) |
| `/usr/lib/myos/init` | MyOS's `init`, which the kernel starts by this path (no package of Debian's has it); `/sbin/init` and `/usr/bin/init` are links to it |
| `/usr/lib/myos/seed` | MyOS's `seed`, which `init` runs to unpack Debian's first tree at the first boot ([boot](#boot)) |
| `/usr/lib/myos/userland` | MyOS's `userland`, which brings Debian's tree from Debian's archive at the prompt (`userland install debian`) and takes it away again (`userland remove debian`); `/usr/bin/userland` is a link to it ([boot](#boot)) |
| `/usr/lib/myos/desktop` | MyOS's `desktop`, which sets niri's desktop up under Debian (`desktop install niri`), starts it for a person (`desktop start niri`), takes it away again (`desktop remove niri`), and starts udev and seatd at boot while it is installed (`desktop boot`, which `init` runs); `/usr/bin/desktop` is a link to it ([using](using.md#niri)) |
| `/usr/lib/myos/boot` | Limine's files that `myos-install` puts on a disk (`BOOTX64.EFI`, `limine-bios.sys`, `limine-bios-hdd.bin`) |
| `/var/lib/myos/seeded` | In Debian's tree: written once the seed is unpacked and on the disk; a boot that finds it unpacks nothing |
| `/var/lib/myos/userlands/<name>` | On the state volume, seen with no userland laid over the root: a userland's tree ([boot](#boot)) |
| `/var/lib/myos/userland` | On the state volume, the same: a link to `userlands/<name>`, the userland laid over the root at boot |
| `/var/lib/myos/userlands/<name>.removing` | On the state volume, the same: a tree that `userland remove` is deleting, or was when it was cut off (`init` finishes it at the next boot) |
| `/var/lib/myos/userland.remove` | In a userland's tree: the mark `userland remove` writes when it is asked under the userland; the kernel does not lay a tree with it over the root, and that boot removes it |
| `/var/lib/myos/desktop/boot` | In Debian's tree: the mark `desktop install` writes and `desktop remove` removes; while it is there `init` runs `desktop boot` before the first login. Beside it, `niri/`: what the install did (the packages installed before it and those it brought, and a mark each for the binary, the source and the configuration it wrote, without which `desktop` neither replaces nor removes them) |
| `/usr/lib`, `/usr/lib/x86_64-linux-gnu` | Libraries; glibc's in the second, where Debian puts them, with its loader |
| `/usr/lib64` | The loader's name programs ask for (`ld-linux-x86-64.so.2`), a link into `/usr/lib/x86_64-linux-gnu` |
| `/bin`, `/sbin`, `/lib`, `/lib64` | Links to `usr/bin`, `usr/sbin`, `usr/lib` and `usr/lib64` |
| `/etc` | Settings; the variables every program starts with in `/etc/environment`, the shell's in `/etc/profile` ([where a variable is put](#where-a-variable-is-put)) |
| `/home`, `/root` | Users' files |
| `/opt/<app>` | Self-contained applications, such as a `dotnet publish` folder |
| `/var` | State the system keeps (on the state partition, when the system boots from its disk) |
| `/run` | What is only there while the system runs: a `tmpfs` `init` mounts at every boot, as on Linux |
| `/run/user/<uid>` | A person's runtime directory (`XDG_RUNTIME_DIR`) while they are logged in: in memory, theirs alone, made by `login` |
| `/tmp` | Temporary files, in memory (`fs/tmpfs.zig`) |
| `/mnt`, `/media` | Other disks |
| `/proc`, `/sys`, `/sys/fs/cgroup` | Made by the kernel: filesystems of its own, mountable anywhere (`fs/proc.zig`, `fs/sysfs.zig`, `procfs.zig`; [the kernel's own filesystems](#subsystems)) |
| `/dev`, `/dev/pts` | Device nodes, filesystems of the kernel's in memory (`fs/devtmpfs.zig`, `fs/devpts.zig`; [device nodes](#subsystems)) |
| `/boot` | The kernel and the boot loader, on the ISO; on an installed disk they are on the EFI system partition, which is not mounted |
| `/test`, `/fixtures` | Test images only: MyOS's test programs, and programs built for Linux by `tests/fixtures/build.sh` |

glibc is in development and test images (`scripts/fetch-sysroot.sh`, a
fetch for the tests alone), never in a release, which carries nothing of
Debian's. On an installed MyOS the C library is Debian's own, in the
tree `userland install debian` brings from Debian's archive and the
kernel lays over the root ([boot](#boot)); until then programs built for
Linux run if they are linked statically.

## What is tested, and how

Four layers: tests of hardware-independent code on the host, tests inside
the running kernel, whole-system scenarios under QEMU (including ones meant
to crash), and model checks of the blocking protocols. Read:
[testing](testing.md).

## Topic documents

- [Concurrency and locking](locking.md): locks, their order, sleeping and
  waking, per-CPU state, TLB rules.
- [Syscall ABI](syscalls.md): what a program sees.
- [Decisions](decisions.md): the decisions MyOS stands on, by subject, and why.
- [Persistence](persistence.md): what a program is promised about its
  data (`write`, `fsync`, errors that stick, crashes), the format of
  myfs and how it commits and recovers, `mkfs-myfs` and `fsck-myfs`,
  and the state volume laid over the image.
- [Research notes](research.md): what I have read and what came of it.
- [x86-64 cheat sheet](specs-x86_64.md): the hardware facts the code relies on.
