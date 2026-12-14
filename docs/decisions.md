# Decisions

What was decided while building MyOS, why, and where it shows in the
code. The big design questions and their reasoning are in
[beyond Linux](design-beyond-linux.md) (decisions 1 to 3); this file keeps
the smaller ones that were taken inside tasks, which the roadmap no
longer holds once the task is done. The finished roadmap, with every
task's notes and its milestone numbers, is `docs/todo.md` at the tag
`v0.1.0` (`git show v0.1.0:docs/todo.md`); the documents no longer refer
to those numbers.

A decision that is changed is changed here too, with the date and why.

## How work is done

- **The ABI is Linux's; what is behind it is our own** (2026-11-28).
  What a program can see (system calls, `/proc`, error values, file
  formats) follows Linux, so unmodified programs run. What is behind it
  follows the research (`design-beyond-linux.md`, `research.md`) where it
  has something better. Where something is built the simple way for now,
  a task in the roadmap says what replaces it and when.
- **The native system-call ABI is Linux's x86-64 one, for MyOS's own
  programs too** (2026-11-23): no translation layer, only the 64-bit
  `syscall` instruction (no `int 0x80`, no x32). Calls of MyOS's own have
  numbers above Linux's range ([syscalls](syscalls.md)).
- **A program a distribution has is taken from the distribution, not
  written again** (2026-11-30): the real `curl` with its libraries rather
  than extending MyOS's own (`app/bin/curl.zig`, removed 2026-12-10).
  Debian's `curl` is installed by `apt` and tested against the host's
  servers in CI, over TLS too (the scenario `userland`). `ping` and
  `nc` stay MyOS's own (decided 2026-12-10, PROG-3), where `curl` did
  not go: they are asked for in the base image, before any userland is
  installed (the `shell` session's checks and the kernel suite's
  ping), they are small where `curl` was not, and Debian's ones
  (`iputils-ping`, `netcat-openbsd`) come with the userland when it is
  there.
  Release images carry no C library (2026-11-26). Changed 2026-12-09:
  the C library comes with Debian, installed from the prompt
  (`userland install debian`, below), and the tool that added Debian's
  to a release image on the user's machine (`tools/add-glibc`, released
  beside the ISO as
  `myos-<version>-add-glibc.tar.gz`) is gone. I had decided it goes
  only once Debian installed from the prompt gives a working C library,
  which it does since PROG-19 (dynamically linked `dash`, `dpkg` and
  `apt` run on the tree it makes). The tests' images keep a C library
  of their own (`scripts/fetch-sysroot.sh`: Debian's, pinned, fetched
  for the tests alone and never published), since the kernel's suite
  runs its glibc, .NET and Rust programs from the initrd, without a
  userland.
- **Debian is a way to the desktop, not part of MyOS, and it comes off
  whole** (2026-12-10). Debian's packages are how MyOS gets to a desktop
  quickly: a Debian compositor first, and the programs inside it, while
  MyOS's own compositor (DESK-20 to DESK-22) comes later. It is likely
  temporary. Two rules follow, for every task:
  - Nothing of MyOS's own depends on Debian: no kernel interface, boot
    step, tool or program of MyOS's reads Debian's files or needs a
    Debian program to work. A kernel interface is made for the program
    that asks for it, as Linux has it, never for Debian's copy of it.
  - `userland remove debian` takes all of it away, and MyOS starts and
    works without it, as it did before Debian was installed: its own
    prompt, its own programs, and (once there) its own desktop. What
    Debian brings to the desktop (a compositor, a terminal, fonts)
    goes with it.
- **Linux's filesystem layout** (2026-11-26): the Filesystem Hierarchy
  Standard with a merged `/usr`, because programs have those paths
  written into them ([architecture](architecture.md)).
- **MyOS's `init` at a path of its own, the links as Debian 13's**
  (2026-12-07): the kernel starts `/usr/lib/myos/init`, a path no
  package of Debian's has, so Debian's tree laid over the image (an
  `init` of its own at `/usr/sbin/init`, the state's names hiding the
  image's) cannot change what the machine starts; `/sbin/init` and
  `/usr/bin/init` stay names for it while nothing hides them. The
  image's `/bin`, `/sbin`, `/lib` and `/lib64` are links to `usr/bin`,
  `usr/sbin`, `usr/lib` and `usr/lib64`, with `/usr/sbin` a directory,
  as Debian 13 has them (`/sbin` was a link to `usr/bin`). Chosen over a
  list of paths the state may not hide, and over leaving it.
- **Benchmarks run under KVM against Linux on the same machine**, not on
  real hardware (2026-11-28): `tools/bench`.
- **Version 0.1** once .NET programs run, serve over the network and keep
  their data (decided 2026-11-28, released
  2026-12-01 as 0.1.0).
- **MyOS ships as itself; a distribution is installed from its
  prompt** (decided 2026-12-08, in place of 2026-12-07's two ISOs
  that differ in the seed alone): the release's ISO is the image
  alone, which boots to MyOS's prompt and installs MyOS onto a disk.
  `userland install debian` there brings Debian's smallest tree from Debian's
  own archive (the pinned snapshot, each package checked against a
  SHA-256 the image carries, then installed and configured by Debian's
  own `dpkg`), into a tree of its own on the state volume, which is
  laid over the root. So nothing of Debian's is distributed by me (no
  sources owed beside a release, no TLS needed in the image to fetch
  from one), the choice can be undone (the tree deleted, MyOS's prompt
  again), and another distribution, or two side by side once a view
  has its own mount table, needs no change to the ISO or the disk.
  Debian stays the only one supported. What it costs: the first
  install needs a network card MyOS has a driver for. The seed with
  `/dev/seed` and its unpacker stays, for CI's cases, which must not
  need the network; it is not published. Chosen over a package tool of
  our own (its own repository is a distribution to maintain; on
  Debian's repository it has to run Debian's maintainer scripts, which
  need nearly the same essential set) and over a smaller base such as
  Alpine's (musl, where much that is prebuilt expects glibc).
  - Where the tree is (decided 2026-12-08, with PROG-9): at
    `/var/lib/myos/userlands/<name>` on the state volume (a place of
    FHS's, so no top-level directory of MyOS's own is seen at `/`;
    reached from MyOS's own prompt, where an install unpacks into it
    and a removal deletes it), named for laying over the root by the
    volume's link `/var/lib/myos/userland` -> `userlands/<name>`, or
    by `userland=<name>` on the command line (CI's image);
    `userland=none` lays none, whatever the link names (decided
    2026-12-13: the installed disk's second boot entry, "MyOS alone",
    so a userland whose shell or C library is broken can still be
    removed from MyOS's own prompt; `none` is therefore no userland's
    name). The tree is
    the overlay's writable layer in place of the volume's root, so all
    a userland writes is in it; the volume's `/root` and `/home` are
    mounted over it, so the homes outlive it. Chosen over the volume's
    root with the tree as a layer below it (what `apt` writes would
    land outside the tree, and it could not be taken away whole), and
    over the tree at the volume's top (seen as a directory at `/` with
    no userland). `init` unpacks the seed only when the command line
    asks (`-- seed`).
  - Where its `apt` fetches from (decided 2026-12-09, with PROG-19):
    the tree's `etc/apt/sources.list` names the pinned snapshot the
    packages came from, and Debian's current archive
    (`deb.debian.org`, with its updates and security suites) stands
    in it as comments. The snapshot is what every installed package
    was checked against, so what `apt` installs next fits what is
    there, the same today and in a year, and a test that installs a
    package gets the same one each time. What it costs: nothing in a
    snapshot is ever corrected, so I do not get security updates
    until I take the `#` from those lines, which is why they are
    there to see, with what to do written above them. Chosen over
    Debian's current archive first (the first `apt install` would
    pull in newer versions of what was just checked and installed,
    and what the tests install would change under them) and over both
    in force (`apt` takes the newer of the two, which is the same
    thing). Looked at again 2026-12-13 and kept: the frozen snapshot
    alone stays in force, and nothing follows Debian's current archive
    by itself. An install is the same every time it is made, which is
    what its tests and anyone repeating one rely on; and Debian is a
    stepping stone to the desktop, removable whole, so the
    upkeep of following a moving archive is not worth building into
    it. The commented lines stay for whoever wants to follow it.
  - What `userland install debian` takes on trust (decided 2026-12-09,
    kept 2026-12-13): a list fetched from an address (`--list URL`)
    is taken only with its own SHA-256 given (`--sha256 HEX`), which
    the command refuses to go without. The list holds the checksum
    every package is checked against and comes over plain HTTP, so
    without that one checksum, fixed by whoever names the list, a
    changed list would change what is installed with nothing to see.
    The image's own list needs none: it is in the image.
  - The packages are taken out of the tree's cache when the install
    is done (decided 2026-12-13): `userland install debian` ends with
    Debian's own `apt-get clean` in the tree, after the link is made,
    which gives back the 29 MiB of `.deb` files `dpkg` installed from.
    Not before the link: until then a second run goes on from what
    the first fetched instead of fetching it again. One that fails
    only says so.
  - What `dpkg` says while it installs, some 700 lines of it with the
    warnings of the forced order, goes to the tree's
    `/var/log/bootstrap.log` (decided 2026-12-13), where `debootstrap`
    leaves its own log; the terminal gets a line for each package
    unpacked and set up, and how much was said and where. A program
    of the tree that fails names the file and shows its last lines.
    So the prompt is readable for anyone who uses it, and nothing of
    what was said is lost.
  - The tree is the userland from the next boot, not at once (decided
    2026-12-09, with PROG-19): `userland install debian` ends by
    making the volume's link, says that Debian starts with the next
    boot, and leaves what runs as it is. The kernel lays a tree over
    the root in one place, at boot, before any process has a file
    open; to do it under a running shell would change what every
    open file, working directory and running program's path means
    while they are in use, and would need the userland's files
    reachable under two roots for a time. That is the work of a view
    with its own mount table (VIEW-5), not of an installer, and a
    restart costs seconds. Until then `dpkg` runs in the tree by
    `chroot`, with `/proc`, `/sys`, `/dev` and `/dev/pts` mounted
    there while it does: four of the mount table's 24, given back at
    the end.
  - A userland is removed from MyOS's own root, and asked for under
    the userland it is done at the next boot (decided 2026-12-09,
    with PROG-20): `userland remove debian` at MyOS's prompt takes
    the link away and deletes the tree there and then. Under Debian
    it writes a mark in the tree (`/var/lib/myos/userland.remove`),
    the kernel does not lay a tree with that mark over the root, and
    `init` has the tree removed before the first prompt of that boot,
    which is MyOS's own. I chose this over a way to reach the
    volume's root from under the tree (the volume mounted a second
    time, or its `/var/lib/myos` mounted over the tree's as `/root`
    and `/home` are) because that way does only half of it: the link
    could be removed from under Debian, but the tree is the root
    every running program has its files in, so it cannot be deleted
    until a boot without it, and the removal would need the next
    boot all the same, with something to remember it by. With the
    mark there is one way a removal is done, and it is always done
    where the tree is a directory nothing runs from; the tree stays
    out of sight of what runs in it (a volume reached from inside
    shows the tree within itself, to `find` and to a mistaken `rm`);
    and until the restart nothing has changed, so deleting the mark
    takes the request back. What it costs: the kernel reads one more
    name on the volume at boot, and a file a program of user 0
    writes in the tree has Debian deleted at the next boot (user 0
    can delete it as it is). The mark counts only for the tree the
    volume's link names: one the command line names (`userland=`) is
    made again at every boot, so the command refuses there. The
    order of a removal is the link first, then the tree under
    another name (`debian.removing`), then its files: whatever cuts
    it off, the next boot is never into a tree half deleted, an
    install never goes on from one, and the same command (or `init`
    at the next boot) finishes it.
- **Version 0.2 once MyOS installs onto a disk and Debian's packages
  install and run** (decided 2026-12-08, the install onto a disk and
  from the prompt added the same day): the ISO (PROG-10) boots with an
  empty disk, installs MyOS onto it, `userland install debian` brings Debian
  in, `apt install` brings a program in, it runs, and it is there
  after a restart. Like 0.1 it is one sentence anyone can check, it is where
  the release first has an ISO that is of use by itself, and it ends
  one piece of work (the state over the whole tree, a file as an
  object, the seed, `apt`, the two installs). It says what it does not have: everything
  runs as user 0 with permissions not enforced, and an install is
  slower than Debian's. Chosen over waiting for the install's speed and
  Linux's credentials as well, which is about twice as far, three
  kinds of work in one release, and the first ISO that proves `apt`
  from end to end that much later. Meant after it, in the order of the
  [roadmap](todo.md#next): 0.3 with the install's speed, credentials
  enforced, a mount table for each view and the desktop's groundwork,
  ending at the stop before the first desktop; 0.4 with the first
  desktop and the profiles. Reached 2026-12-09, with PROG-10: the
  release has one ISO, MyOS alone in the form MyOS is installed from
  (the image itself in memory as the root, no disk named), and
  `VERSION` is `0.2`. CI shows the sentence in one run on the released
  file since 2026-12-09 (`scripts/test-release.sh`, the job `Release
  ISO`): the release's own ISO boots with its release kernel and
  installs onto an empty disk, the disk boots, `userland install
  debian` installs Debian there with Debian's `dpkg`, the disk boots
  into it, and `apt` installs a package that runs. The packages come
  from the host, not from Debian's archive, which CI's cases must not
  need: the seed's, made into `.deb` files again, and a small one made
  for the test. The same from Debian's own archive is the scenario
  `debian`, run by hand; the scenario `userland` does it with the test
  kernel and more cases (a run cut off, a removal, `apt` against
  Debian's own signed files).
- **CI's `apt` installs from Debian's own files, kept beside the seed**
  (2026-12-09; `tools/archive/`,
  [development](development.md#the-archive-debians-own-packages-for-cis-apt)):
  a second artifact of the "Seed" workflow, pinned and fetched as the
  seed is and as little published: Debian's signed `InRelease` and its
  index at the seed's snapshot, and the packages six names need beyond
  the seed's. The index is Debian's whole one (9.7 MiB), not one cut
  down to those packages: only the whole one is what the signature
  covers, so only with it does `apt` check Debian's signature as it
  does for a person, and a cut one would have to be marked as trusted.
  What that costs is `apt` reading 70,000 packages under the emulator.
  The seed's own 69 packages are not in it (29 MiB more):
  `tools/seed-debs` stays, and the install from the prompt is tested
  with packages made again from the seed's tree (Debian's own `.deb`
  files of the image's list are installed only in the scenario
  `debian`, by hand); looked at again when a difference between a
  package made again and Debian's own is seen to matter. Recommended packages
  are not installed there (`--no-install-recommends`): what a name
  needs is the list a tool can make from the index and `apt` can be
  held to, package for package.
  - The archive's list changes only with my yes, package by package
    (2026-12-10). Yes on 2026-12-13 to `openssh-server` (a package
    with a service, which brings `systemd`), `git` (one with many
    files) and a newer `libc6` (with `libc-bin`), with what they
    need: 91 packages, 70.6 MiB packed. The seed's snapshot of trixie
    has one version of each package, so the newer `libc6` comes from
    trixie itself at a later snapshot: the first after the point
    release 13.8 (2026-11-21), `20261121T093758Z`, the earliest where
    trixie, trixie-updates or trixie-security has a `libc6` newer than
    the seed's, and it is trixie's. Its own signed `InRelease` and
    whole index (9.7 MiB) and the two packages are served beside the
    first as a second tree (`debian-later/`). trixie's `Release` has
    no Valid-Until, so `apt` checks it as it checks the first, with
    nothing told to it; trixie-proposed-updates, where the version was
    before, was not taken, as its Valid-Until is long past in every
    snapshot and `apt` would have to be told to overlook that.

## Kernel

- **Sleeping locks spin while their holder runs, and are taken, not
  handed over** (2026-12-10; FS-2). The mutex and the reader-writer
  lock were handed to the thread that had waited longest, asleep, which
  left them idle until it was woken: with four threads making files in
  myfs, a change of 1.5 µs cost the next taker 7.4 µs. Now they work as
  Linux's (`mutex.c`, `rwsem.c`): a thread that finds the lock held by a
  thread on a CPU spins for it (about 20 µs at most), one spinner a
  lock (Linux queues its spinners, `osq_lock`; here the others sleep),
  none with interrupts off, and it stops as soon as another thread waits
  for its CPU; `unlock` leaves the mutex free and wakes the longest
  waiter, and whoever comes first takes it. A woken waiter that loses it
  and has waited about 1 ms asks for it to be handed over, as Linux's
  `MUTEX_FLAG_HANDOFF`, so nobody starves; the reader-writer lock keeps
  its hand-over to those queued, and a spinner comes in only when nobody
  is. Chosen over spinning in the callers (tried in myfs: worse, the
  hand-over gave the lock to a sleeper anyway). [locking](locking.md).
- **Freed heap memory is poisoned whole only up to two pages**
  (2026-12-10; TEST-13). A larger block is poisoned at its two ends
  (256 bytes each) and not checked when it is handed out again, as
  Linux poisons what its slab caches serve (up to 8 KiB) and not the
  larger blocks of its page allocator. So a free and an allocation
  cost the same whatever the size, and the test kernel's time is not
  all spent in `memset`. Chosen over poisoning everything, which cost
  a TCP connection 256 KiB filled and read and made a test case run
  as fast as one loop the emulator can run slowly (`docs/testing.md`).
  Small blocks, where most use-after-free bugs are, are still
  poisoned all through, and checked all through also where one is
  freed beside a large block and merged into its chunk: a free chunk
  keeps where its unchecked bytes are, rather than being unchecked as
  a whole once a large block is in it (`src/kernel/heap_free.zig`).

- **Kernel stacks are 16 KiB, as Linux's**: not larger, and smaller
  is not a goal. A deep path is made shallower instead (a frame of the
  kernel's own may not exceed 2048 bytes, `scripts/check-frames.sh`; the
  test runs fail above 12 288 bytes in use).
- **No kernel page-table isolation**: a CPU that Meltdown affects is
  refused at boot (`src/arch/x86_64/meltdown.zig`; `-Dallow-meltdown`
  makes it a warning). CPUs made since about 2019, and all AMD ones, are
  not affected. Without isolation every system call keeps its TLB, which
  is also why PCID is not used yet (measured 2026-11-28: a pipe round trip
  between two processes on one CPU 0.91 µs, Linux 1.36 µs).
- **Running out of memory during boot is a panic** (the direct map, the
  device window, the NVMe driver's buffer): there is nothing to fall back
  to. After boot every allocation failure is an error to the caller.
- **Free pages: per-CPU caches in front of one bitmap**, as Linux's
  per-CPU page lists (`pmm.zig`: 64 pages a CPU, 32 moved at a time; a
  third bitmap keeps double frees detectable). LLFree is the candidate if
  2 MiB frames ever need more than the bitmap's search.
- **User memory: a list of regions per process beside the page tables,
  under one lock per address space** (`vm_regions.zig`,
  `user_memory.zig`). Reserving a gigabyte is one entry, and a fault knows
  what it means without reading page tables. The lock is not held across
  TLB flushes or freeing (`munmap` flushes after it lets go); finer locks
  are a task for when a benchmark shows the lock again.
- **Programs are started as on Linux**: `fork` (copy-on-write), `vfork`,
  `clone` and `execve`; there is no private spawn call. MyOS's own
  programs start others with `fork`, `execve` and `wait4` (`app/bin/init.zig`,
  `app/bin/sh.zig`, which runs a pipeline that way).
- **Scheduling: a ready queue per CPU under one scheduler lock**
  (`thread.zig`). Splitting the lock per CPU was measured on 8 CPUs
  (2026-11-28: 0.03 % of the CPU time waited) and not done; measure again
  with more CPUs. A woken thread takes a CPU from a busy thread at once
  unless that thread has not had a tick yet, so threads waking each other
  cannot starve a third.
- **Timers are one-shot, per CPU; no tick while a thread runs alone**
  (2026-11-28). CPU 0 keeps the kernel's timers and is interrupted only
  when a new first timer is earlier than what its timer is set for.
  Where the CPU has TSC-deadline mode and the TSC is the clock, a timer
  is due at a value of the TSC (2026-12-01, as Linux): no rate measured
  against the HPET comes into it. Count mode is the fallback, and what
  QEMU's emulated CPUs get (their TSC is not invariant). The deadline is
  in the CPU's own TSC, so it is used wherever the TSC is invariant, also
  where the TSC is not the clock (2026-12-01).
- **Under KVM the TSC is the clock only where KVM says it keeps the
  virtual CPUs' TSCs in step; kvmclock otherwise** (2026-12-01,
  `clock.zig`, `kvmclock.zig`): `PVCLOCK_TSC_STABLE_BIT`, its master
  clock. Without it, kvmclock kept in order across CPUs by one latest
  value, and programs make the system call (Linux's way in that case;
  55 ns a `clock_gettime` against the vDSO's 16, the HPET a VM exit of
  microseconds). Why not a better check of the TSCs instead: the TSCs'
  offsets KVM leaves are nanoseconds, smaller than how long a reading
  takes to reach another CPU, and no check by readings handed between
  CPUs can rule them out; virtual CPUs also move between host cores, so
  the latency at bring-up is not the latency later. A check moved one
  into step in CI and the time still went back 14 ns; offsets of 23 ns
  made on purpose passed the check and the time went back 17 ns.
- **Every CPU's TSC is checked against the boot CPU's as Linux checks it**
  (2026-12-01, `clock.syncCpu`, `tsc_sync.zig`): the two read their TSCs
  in turn under a lock for 2 ms, and no reading may be earlier than the
  other's before it. On a machine of its own a TSC out of step is moved
  once with `IA32_TSC_ADJUST`, by its offset (half the difference of the
  fastest handover each way, not the warp as Linux, which leaves it a
  handover's latency off), and any reading out of order after that makes
  the HPET the clock. Under a hypervisor it is not moved: out of step at
  all, and kvmclock (or the HPET) is the clock. The check before it
  compared one reading each way and let a TSC microseconds ahead through.
  No watch after bring-up yet (a task). The new CPU waits for its run to
  be taken up, not for the boot CPU to be reading (2026-12-10): a virtual
  CPU stopped by its host for longer than the boot CPU's 2 ms only ever
  sees the run's end, and waited for the other step forever; such a run
  met nothing and is made again, and four of them leave the TSC for
  kvmclock (or the HPET), saying that it could not be checked.
- **A CPU gets 10 s to enter the kernel, and is either taken in or halts**
  (2026-12-10, `smp.zig`, `ap_start.zig`): 10 s is Linux's wait for a
  CPU's first sign of life (`cpuhp_bp_sync_alive`). It was 1 s, and in
  CI's nested virtual machines a CPU missed it (the TSC check above);
  it then came up anyway during the next CPU's start, counted as that
  one, both taking the same number. Now the CPU's first act is a claim,
  and the boot CPU's giving up the same compare-and-swap on the same
  word: one of them wins. A CPU given up on halts there, on the
  bootloader's stack, before it touches anything shared; one that
  claimed in time is waited for until it is up, and the kernel stops if
  it is not within another 10 s (it runs kernel code half set up).
  Reproduced with all four virtual CPUs on one host core: four boots of
  four lost a CPU before, none after.
- **An idle CPU polls for up to 50 µs before it halts**, as Linux's guest
  halt polling; a waker skips the interrupt to a CPU that polls. A spare
  idle CPU is told of a woken thread too (2026-11-30: kept deliberately).
- **AVX-512 is enabled where the CPU has it**: programs built for
  x86-64-v4 require it, so the larger save area (2432 bytes on Zen 5) is
  the price.
- **Resource limits as Linux presents them**: memory is `RLIMIT_DATA`
  (not `RLIMIT_AS`, which runtimes that reserve much would trip over),
  descendants are `RLIMIT_NPROC` (Linux counts per user; MyOS has no
  users), descriptors `RLIMIT_NOFILE`. The others are kept and reported,
  not enforced.
- **User identities are a compatibility layer** (2026-11-28): each
  process has real, effective and saved user and group IDs and
  supplementary groups (`process.Cred`), files have owners, and the
  `set*id` calls follow POSIX and Linux. Security is views and rights;
  permissions between processes are not enforced until there is a reason
  (several people or services on one machine).
  Changed 2026-12-08: the reason came with Debian's userland, and the
  layer is to be Linux's model whole and enforced
  ([after 0.1.0](#after-010), "Two layers"); the credentials are
  Linux's since 2026-12-09, each thread's own ("Credentials are each
  thread's, as Linux's").
- **A reboot or power-off is the kernel's, with the syncing inside it**
  (2026-12-05): Linux's `reboot` leaves the syncing to the caller
  ("reboot doesn't sync: do that yourself before calling this"); MyOS
  syncs and unmounts every filesystem and gives back the network's lease
  before the firmware ends the machine (`syscall.zig`,
  `firmware/power.zig`), so a reboot cannot lose what a `sync` would have
  saved. The surface is Linux's and no larger: the magic numbers and the
  three commands (RESTART, HALT, POWER_OFF); kexec, CAD and suspend are
  `EINVAL`. Only user 0 without a view, as Linux's `CAP_SYS_BOOT` is,
  until the profiles say who. A power-off writes the SLP_TYP values of
  the DSDT's `_S5` package (read without an AML interpreter) with SLP_EN
  to the PM1a and PM1b control blocks, and halts where there is no S5 to
  write, as Linux's does; a restart goes through the FADT's reset
  register, the keyboard controller's reset line and a triple fault, in
  that order.
- **A machine without an HPET boots too** (2026-12-06, `hpet.zig`,
  `pm_timer.zig`, `clock.zig`): the kernel used to panic where the firmware
  hides the HPET, which some do. The HPET is now optional: without one the
  TSC's rate comes from the CPUID's leaves (0x15's ratio and crystal, else
  0x16's base frequency, Intel only, as Linux's `native_calibrate_tsc`
  does) and where those say nothing, it is measured against the ACPI PM
  timer -- the port the FADT's PM timer block gives, the counter's rate the
  spec fixes (3.579545 MHz) and its 24 bits masked as Linux limits them,
  readings taken three times and the consistent one kept (ICH4 and PIIX4
  chipsets do not latch it), the median of five windows so a stop of the
  CPU by its host cannot skew the rate. Where the TSC is not invariant and
  there is no HPET, the TSC is the monotonic clock and may drift: the
  machine has nothing better, and the boot says so. Only where there is no
  HPET, no PM timer and no rate the kernel gives up. The whole suite runs
  on a machine QEMU starts without one (`hpet_off`, `-machine
  q35,hpet=off`).
- **USB keyboards and mice, driven directly** (2026-12-06, `xhci.zig`,
  `hid.zig`): most machines have no PS/2 keyboard, and a firmware's
  emulation of one under UEFI is not to be counted on, so the kernel drives
  USB itself. An xHCI host controller driver (`src/drivers/xhci.zig`) resets
  the controller, reads its capabilities and sets up the command ring, the
  event ring and the device contexts, then enumerates the ports and
  addresses and configures the devices on them; where Linux's `xhci-hcd.c`
  carries every USB device and USB 2 and 3's power management and bandwidth
  checks, this drives only the interrupt endpoints of the HID devices in the
  boot protocol, which is all a keyboard, a mouse and a tablet need. The
  devices (`src/drivers/hid.zig`) are read with the boot protocol's fixed
  reports, not by parsing their report descriptors as Linux's `usbhid` does
  to drive arbitrary devices: the keyboard's 8-byte report, the mouse's, and
  a generic one for the tablet. The keyboard's keys go to the terminal
  (`tty.input`) as the PS/2 keyboard's do (and since 2026-12-13 are
  evdev's too: see below). The controller's interrupts come on its MSI-X
  vector. Tested on a machine QEMU starts with `qemu-xhci` and `usb-kbd`,
  `usb-mouse` and `usb-tablet` (`usb`), the host injecting keys and pointer
  events.
- **Input devices as evdev** (2026-12-13, `kernel/input/`,
  `drivers/virtio_input.zig`, `drivers/ps2_mouse.zig`): every keyboard
  and pointer is an event device as Linux's evdev makes it, so Debian's
  libevdev, libinput and evtest can run on them unchanged:
  `/dev/input/event<n>` (13:64 and on, 32 of them), read as
  `struct input_event` with the time of the open file's clock, the
  `EVIOC*` requests libevdev makes (with Linux's errors and their
  order), `poll` and `epoll`, a write injecting events, a grab, a
  revoke, masks. The rules of what a device passes on and when are
  Linux's own, ported into a file with no kernel dependencies
  (`evdev_core.zig`, tested on the host): a value that changes nothing is
  dropped, a packet goes out whole at its `SYN_REPORT` (and is ended for
  the driver when it outgrows Linux's estimate), an empty one is dropped,
  each open file has a ring of eight packets (64 events at least), and a
  full ring is emptied but for `SYN_DROPPED` and the newest event.
  `EVIOCGKEY` and its kind flush what waits of their type. The devices'
  directories in `/sys` (`/sys/devices/virtual/input/input<n>` with
  `name`, `phys`, `uniq`, `properties`, `modalias`, `uevent`,
  `capabilities/`, `id/` and `event<n>/dev`, and the links of
  `/sys/class/input` and `/sys/dev/char`) are printed as Linux prints
  them. The drivers: the PS/2 keyboard reports what it gave the terminal
  and every other key as Linux's `atkbd` does (scancode as `MSC_SCAN`,
  then the key), and the terminal still gets its characters; a PS/2
  mouse on the controller's second port (with the IntelliMouse wheel);
  virtio-input, whose configuration already speaks evdev (QEMU's
  keyboard, mouse and tablet); the USB keyboard and mouse of `hid.zig`
  (`MSC_SCAN` with the usage, as `hid-input`). What is left out, as
  compared to Linux: the nodes are root's with mode 0600, as Linux's
  devtmpfs makes them (the group `input` and 0660 come from udev's rules,
  and the kernel cannot know that group), every device is under
  `/sys/devices/virtual` rather than under its bus, no keyboard repeats
  keys by itself, the keymap cannot be changed (`EVIOCGKEYCODE` is
  `EINVAL`), lights are kept but not sent to the keyboards, there is no
  multi-touch, a device never goes away, and the USB tablet is not yet
  one (it needs its report descriptor read). Each is a task. libinput
  takes only devices udev has tagged (`ID_INPUT` and the like), which is
  for the seat (DESK-4); evtest needs nothing more.
- **PCI drivers bound by a registry** (2026-12-06, `pci.zig`,
  `main.zig`): a driver registers what it matches -- vendor and device
  IDs, or a class -- and a probe function, and the PCI core calls each
  probe with every device found that it matches (`pci.bind`), so the boot
  code no longer has to know which drivers the machine has: it registers
  the drivers once and calls `bind`. A network device carries its own
  context (`netdev.Device.context`), and `netdev.register` returns the
  registration, so a driver delivers for its card and not for the first
  one there is. All PCI drivers -- NVMe, virtio-net, e1000e, xHCI -- moved
  onto it; none changed inside. The registry is what the driver interface
  and the driver binaries of their own will be built on.
- **The driver interface the e1000e is written against** (2026-12-06,
  `drivers/driver.zig`, `kernel/driver_impl.zig`): one versioned
  `extern struct` of C-ABI functions, in a file that imports nothing of
  the kernel, as the only way a driver reaches it: a device's BAR and
  bus mastering, MSI-X with a vector given out (not fixed), device
  registers mapped, DMA pages, a lock with its rank, a thread and its
  waiting, the log, and a network device registered. The kernel builds
  the instance and the PCI core hands it to each driver's probe; the
  e1000e is written against the interface alone and refuses an interface
  it was not written for. It is still linked into the kernel, so it can
  become a binary of its own -- a task of its own -- without change.
  Only what this one driver uses: the other drivers keep their
  kernel-side probes.
- **The e1000e as a binary of its own** (2026-12-06,
  `kernel/driver_load.zig`, `kernel/elf_reloc.zig`,
  `drivers/e1000e_bin.zig`): the driver is built as a position-independent
  ELF (`ET_DYN`) with the one entry point `driver_entry` and shipped in the
  initrd as `drivers/e1000e.elf`, then loaded at boot from the Limine
  module's tar before the root is mounted. It stays in ring 0 -- a window of
  the kernel half of its own, mapped under the same W^X rules as the kernel
  image -- but is now a separate image rather than part of the kernel: the
  kernel maps its segments, applies its `R_X86_64_RELATIVE` relocations and
  calls its entry point with the driver interface, the matched device and
  the machine, and nothing is resolved by name. What the driver is -- the
  interface version it was written for and the devices it matches -- is a
  descriptor in a section of its own (`.myos_driver`, `driver.Descriptor`),
  read from the loaded image before the entry point is called, and an image
  or a version that does not fit is refused with a log line. The relocation
  code has no kernel dependencies and is tested on the host, as
  `elf_image.zig` is. The driver itself did not change -- it was already
  written against the interface -- so building it as a binary needed no
  change to the driver. The interface is made so system calls could stand
  behind it later.

## Storage

- **The disk is MyOS's own copy-on-write filesystem** (decision 3,
  2026-11-27): myfs ([filesystem](filesystem.md)), built so that another
  format could replace the one module. FAT32 is for exchanging files, not
  the disk. The system image is EROFS.
- **No block cache of its own**: the page cache is the cache of block
  devices and of files alike, so flush ordering has one owner
  ([persistence](persistence.md)).
- **Files' pages: the reading side first** (2026-11-30, done
  2026-12-01): every regular file of myfs, FAT32 and EROFS has its pages
  in the cache; `write` still puts its bytes in the page and in the
  filesystem at once, so the order of what reaches the disk, and the
  crash replay's promises, stay as they were. The writing side (delayed
  allocation) comes with the completions.
- **A volume's lock: many readers or one writer, never held while the
  disk is waited for** (2026-11-30). Reads of cached data take no lock
  of the volume's. On myfs (2026-12-01): readers of the tree share a
  reader-writer lock, also with the commit, so pages not cached are
  filled in parallel; a change is one at a time (one mutex and the tree
  alone), since the tree is one copy-on-write B+tree whose every change
  dirties its root: a lock per inode would order changes that still take
  turns at the tree, so there is none, and no order of inode locks for
  `rename`; `stat` by the VFS's handle takes no lock of the volume's (an
  inode cache read as a seqlock); [filesystem](filesystem.md#locking-in-the-kernel).
  Since 2026-12-10 (FS-2) a commit lets changes in once it has written
  the tree and the map, while it waits for the device: the blocks it
  uses are kept out of the map's hands until it is on the medium
  ([filesystem](filesystem.md#committing-and-recovering)). A file is
  made with its mode and owner in the same change (`vfs.Fs.create_as`),
  as Linux makes an inode with them; since 2026-12-14 a filesystem laid
  over it hands the two on, and the filesystem in memory makes a file
  so too. Where a filesystem cannot (FAT32, `/dev`), they are given
  through the new file's node, as `fchmod` and `fchown` give them,
  never by its path: by the path the owner was a second walk, and a
  change that counted as one of a directory's bits, after which every
  checked walk on the machine asked each directory again
  ([development](development.md#permissions)). Changes in parallel, and readers of
  the tree with no lock as Linux's RCU-walk, are a task (FS-106). FAT32
  still holds its volume's lock across a page filled from the disk (a
  task).
- **FAT32: a large directory's names hashed in memory, removed files'
  clusters freed after the next flush** (2026-12-02). FAT has no index
  on the disk, and Linux's `vfat` reads a directory through for a name
  its dentry cache does not have; MyOS keeps a hash of each large
  directory's names (4 bytes a name, made by the first lookup, kept up
  as entries are written, up to 8 directories and 1 MiB a volume, let
  go of when memory is short: less than Linux's dentries for the same
  names), and every slot it gives is read and compared on the disk, so
  it never answers what a scan would not. Rule 2 (a cluster freed only
  once no entry on the disk points at it) waits for the next flush
  anything makes instead of making one a file: Linux's `vfat` orders
  nothing there at all ([persistence](persistence.md#fat32)).
- **EROFS: files compressed with LZ4 read through the page cache, a
  decoder of our own** (2026-12-07). The image is untrusted input, so
  the LZ4 decoder is MyOS's own Zig, every length and distance checked
  against what it was given (`src/kernel/fs/lz4.zig`), and nothing of
  Linux's GPL code is taken: the layouts are from the format's
  documentation (`erofs.zig`'s top comment). A page is decoded when the
  page cache fills it, into a 64 KiB window each volume has from its
  mount (LZ4's distance is at most 64 KiB), never on the kernel's stack,
  with no buffer the size of a pcluster's output; the decode stays where
  it stopped, so a file read in order is decoded once (Linux decodes a
  pcluster into all of its pages at once: a task, measured first). Both
  index forms, big pclusters, compressed tails inline (ztailpacking) and
  extents stored as they are are read. Refused (`EIO` to a read):
  fragments (a packed inode `mkfs.erofs` makes only when asked), the
  other algorithms, lclusters of more than a block and the 48-bit
  layout's extent records; each is a task. LZ4 has no checksum: damage that still decodes gives other bytes,
  as on Linux; what does not decode, or a damaged index, is `EIO`.
  `tools/mkerofs` compresses too (`--compress`), for the tests' disk.
- **The system on a disk** (2026-11-30, done 2026-12-01): the kernel's
  command line names an EROFS partition as the root and a myfs partition
  as the state (`root=LABEL=root state=LABEL=state` in `limine.conf`;
  `src/kernel/fs/sysdisk.zig`). The installed disk names them by their
  unique GUIDs in the table instead (`root=PARTUUID=`, as Linux; decided
  2026-12-13), so two MyOS disks in one machine, with the same labels,
  cannot have one's image booted with the other's state. The archive in memory stays for a
  machine without the disk and for the tests. Until 2026-12-07 `/var`,
  `/home` and `/root` were the state's and its `/etc` lay over the
  image's; since then the state lies over the whole tree (below).
- **A and B partitions for the image after 0.1.0** (2026-11-30).
- **The VFS keeps names, not inodes** (2026-12-01): its cache of names
  (`names_core.zig`) says what each name in each directory is, missing
  names too, and the filesystem's handle for a file; it holds no
  reference to a file or a volume, so it never makes a volume busy and
  never keeps an unlinked file alive, and an entry that is wrong is only
  ever removed. Every change of a name goes through the VFS, which
  removes what it changed; a change in flight makes walks ask the
  filesystem. Lookups take no lock (read sections and a grace period,
  read-copy-update in its simplest form). Views stay on paths, checked
  before the cache is asked. What `stat` says beyond the kind (size,
  times) stays the filesystem's, from its node: an inode cache is the
  filesystems' own task.
  - Changed 2026-12-14 for one thing: a directory's permission bits,
    owner and group are kept with its entry (next).
- **A directory's permission bits and owner are kept with its name,
  and one count for the machine says whether they are still right**
  (2026-12-14). Since the walk searches each directory by permission,
  a user who is not user 0 had every directory of every path asked of
  its filesystem, a call each and the filesystem's locks with it (user
  1000's `overlay_lookup` with 4 copies was five times user 0's). Linux
  reads the bits from the inode its dentry holds; I keep no inodes, so
  the entry of the cache of names keeps the two words itself, written
  in place by the walk that asked for them and read with the look the
  walk makes anyway (`dirattrs.zig`, `names_core.zig`). A mount's own
  directory and a held one, which a walk reaches by no name, have a
  cell each.
  - What is kept is not found and corrected by a change: it carries
    the value a count had when it was read, and every `chmod` and
    `chown` of what is or may be a directory puts that count up before
    its filesystem is asked. One count for the whole machine: a
    directory is seen through its volume's mount, through a tree of it
    mounted elsewhere and through a filesystem laid over it, each with
    entries of its own, and a count reaches them all with nothing to
    find. The price is that one such change makes every walk ask each
    directory once again; changes of directories' bits are rare (an
    installer's burst of them is followed by the same asking as before
    this), and a file's bits move nothing. A count for each filesystem
    would need a filesystem laid over others to say whose a directory
    is; not done until a measurement asks for it.
  - The directory a `..` from a held one leads to is reached by no
    name either, and has no cell (2026-12-14): it has an entry in the
    cache of names as any directory has, under the directory above it,
    and a checked walk that starts there looks in that entry and keeps
    there what it asks (`vfs.aboveWords`). The other way was a cell in
    its node of the tree of held directories; a node is moved and freed
    by renames and releases beside a walk, which would hold a pointer
    into it, and an entry is found by an id made of the mount and the
    handle, with nothing to outlive and nothing new to make wrong: the
    entry is the directory's if it has its id and handle, whatever its
    path is by then. The walk's start carries the id the entry is under
    (`vfs.From.under`) and is no larger for it (its length is 32 bits).
    Where the entry has left the cache the filesystem is asked, as
    before (FS-157).
  - A walk has no pointer to a held directory's cell (2026-12-14). It
    had one: the path is made while its caller has the directory (the
    process's lock for the working directory, the open file for a
    descriptor's) and walked after, and a thread that changed the
    working directory or closed the descriptor beside the walk freed
    the object, whose cell the walk then read (another directory's
    bits, once the memory was one's again) and wrote. Now the walk's
    start has the cell's two words, read while the caller has the
    object (`vfs.From.of`), and is no larger for it: a start is a held
    directory or the directory a `..` led to, and the second word lies
    where the other keeps the id of the directory above. The words are
    right or not by the count, which the walk reads when it uses them,
    as it did. What a walk asked of the directory goes back with the
    start, and its caller writes it to the cell once it has the
    directory again (`From.keep`, `syscall.Path.Walking.keepStart`).
    That may be another object by then, so the words are kept only if
    it is at the place the start was made of, is not removed, and no
    directory was renamed or removed since the start was made: a
    handle is another directory's only after a removal, so the object
    is then one of the directory that was asked.
    - The other ways, measured ([development](development.md)). The
      walk holds the directory, as the walk by the object does by its
      open file: a count up and down in the object for every relative
      path, 15 ns for one thread and a quarter more time with four
      (`stat` from the working directory 317 → 396 ns), since every
      thread and every process with that working directory then
      writes one line. The directory's own entry in the cache of
      names, as for `..`: a look in the cache for every relative path
      of a checked caller (17 ns), and nothing kept for a directory
      the tree of held directories does not know.
  - What is kept is a read of memory without a lock, so it is written
    so that a reader takes the two words as one writer left them, and
    the count is read after them: a walk beside a change is decided by
    the bits and owner before it or after it, never by a mix and never
    by what a change replaced before the walk began (modelled:
    `tests/models/attrs_kept.zig`).
  - Still the filesystems': everything else `stat` says, and a file's
    bits (the last name of a path is asked of its filesystem, as
    before). Nothing is kept of a filesystem whose names are not kept.
  - A call that makes or removes a name (`open` with `O_CREAT`,
    `mkdir`, `unlink`, `rename`, ...) is checked by the bits and owner
    of the directory the name is in, which the walk of its path read a
    moment before, to search that directory. The walk hands the two
    words out with what it found, stamp and all (`vfs.Walked.dir_attrs`),
    and the check reads them if the count is still the stamp
    (`vfs.parentAttrs`); if not, a directory's bits were changed since,
    and the filesystem is asked as before. Nothing new is kept and
    nothing new can be wrong: it is the rule the walk goes by, one step
    later. A walk that is not checked (user 0 with its capabilities)
    reads none and hands none out. The walk has room for the words of
    one directory, the one it stands in, so they go into the answer as
    the walk comes to the last name; and the walk's state and its
    answer are no larger for it in a frame (a count that had an
    optional about it has a value no count comes to, 2026-12-14).
  - The entry stays 64 bytes: of the 32 bits of its name's hash it
    keeps 16, which is enough to pass by another name of its chain
    without reading its bytes (with none kept, a lookup in a directory
    of 10,000 names was 15 ns slower, measured).
- **A listing goes in batches, and the overlay keeps which layers apply
  under a directory** (2026-12-09, FS-54): `getdents64` hands the
  filesystem a batch to fill (`vfs.Fs.list`, optional: a filesystem
  without it is asked `next` an entry at a time), so a directory is
  found once a batch, not once an entry; the batch is written into
  kernel memory and copied out after the filesystem returned (no copy to
  a program, which can fault, under a filesystem's lock; nothing that
  asks a filesystem, a special file's type, while it lists). The
  overlay keeps, for a few directories, which layers apply under them,
  good while its count of changes stands still. Reasons: through the
  overlay a listing cost six times Linux's, most of it the directory
  found over the layers again for each entry and a path's buffer taken
  from the heap for each; a walk from the root over the layers is what
  overlayfs keeps with each dentry. The memo assumes what the VFS's
  cache of names of the overlay already does: the top layer is changed
  only through the overlay. Measured: [development](development.md#storage-against-linux).
- **A filesystem on a disk lists into a stage, and `getdents64` lists
  in the buffer a CPU keeps for a path** (2026-12-09, FS-58): myfs and
  EROFS have a `list` of their own, which finds the directory once and
  reads as many entries as fit into a stage (`vfs.Gathered`, in
  `vfs.List.stage`) under the volume's lock, and hands them over once
  the lock is let go of (myfs reads them in one pass over the leaves of
  its tree, `Tree.scan`); `getdents64` cuts its records, the stage, the
  directory's path and the room a view asks with out of the buffer of
  `PATH_MAX` three times that each CPU keeps for a path (Linux's
  `names_cache`), so a call takes nothing from the heap. Reasons: a
  listing asked the volume for the directory, took its lock and walked
  its tree down once an entry; the stage, not a call to the taker under
  the lock, because a taker may ask a filesystem again (the overlay's
  asks the layers above about each name, and a layer can be the same
  volume: its lock is not taken twice). The CPU's buffer, not one kept
  by each open directory (as the task first said): that is memory for
  as long as a directory is open, for every directory open, where
  Linux's `getdents64` keeps none; the CPU's is there already, and a
  call holds it only while it runs (a second call on the CPU meanwhile
  takes one from the heap, as a path does). A directory's path longer
  than `PATH_MAX` (one moved deep after it was opened) is copied into
  the heap as before. Measured: [development](development.md#storage-against-linux).
- **A walk asks a name of the directory it stands in, by the
  directory's handle** (2026-12-09, FS-55): a filesystem whose
  directories' handles last (`Fs.dirs_last`: myfs's inode numbers,
  never given again; EROFS's nids) has `Fs.what_in`, the name looked up
  in the directory the walk found, where it was asked `what` of the
  path from its root. Reasons: a name the cache of names did not have
  cost a walk of the volume from its root, a lookup in each directory
  on the way, where Linux's `->lookup` is asked of the parent's inode;
  the handle is what the walk already holds. The overlay has none (a
  directory of the overlay is a merge of the layers' found by its
  path), and a filesystem below a file is asked by the path as before
  (it says what is below: `ENOTDIR` is the caller's). Also: whether a
  mount lies below a name is read from the table of mounts only for
  what the filesystem has nothing at (a mount below a file does not
  make it a directory, as on Linux, where one cannot mount below a
  file); and a string is copied from a program in pieces that grow
  (128 bytes first) and never cross a page, not a page's rest at once.
  Measured: [development](development.md#storage-against-linux).
- **A file made is in the cache of names at once** (2026-12-10, FS-103):
  `create` on a filesystem whose files' handles are their inode numbers
  (`Fs.ino_handles`: myfs, and a subtree of it) puts the new name in the
  cache as the file its node is, in place of the negative entry the
  walk left, as Linux's `d_instantiate` does; the first `stat` of it
  asks the filesystem nothing. Only where nothing else can have changed
  the name: the walk found the directory in the cache, no change of a
  name began in the mount between the walk and the `create`, and none
  since (the cache's `insert` checks the change count under its lock);
  else the entry goes, as for every change. Other changes (`mkdir`,
  `symlink`, `link`, `rename`) still only remove: a `stat` right after
  them asks the filesystem once.
- **The cache of names' hash is keyed with a secret of the boot**
  (2026-12-10, FS-103): the hash (eight bytes of the name at a time,
  each mixed in by a multiply of 128 bits) starts from a random key
  drawn when the cache is made. It was FNV-1a with nothing secret in it
  before: a program that chose its names could put them all into one
  chain, and every walk past that chain would go through all of them.
  Linux salts its dentry hash the same way (the parent as the salt, a
  random seed for the table).
- **myfs's cache of inodes: one for every volume, a slot for every 16
  pages of memory** (2026-12-13; before, from 2026-12-10, FS-103, each
  mounted volume had a cache of that size of its own, so every volume
  mounted added as much again). Slots of 120 bytes (an inode's 104
  bytes on the disk, its number, its volume's number and a sequence
  count), one for every 16 pages of memory, rounded up to a power of two,
  from 1024 to 65536, for the whole machine however many volumes are
  mounted: 4096 slots (480 KiB) with 256 MiB, 16384 (1.875 MiB) with
  1 GiB, 65536 (7.5 MiB, the most) with 4 GiB, 16 GiB and more. One cache
  for all volumes, made at the first mount and given back at the last
  unmount; a volume's slots are emptied when it is unmounted. An inode's
  slot is its number plus a start its volume's number gives (volumes'
  starts spread by the golden ratio), masked to the slots' count: myfs
  gives numbers in order and never again, so files of one volume made
  together have slots of their own. Against Linux, for the same memory:
  its inode hash table is an 8-byte bucket for every 16 KiB (512 KiB with
  1 GiB), and beyond it Linux keeps the inodes themselves, about 1.1 KiB
  each on ext4, for as long as memory is free, giving them back under
  pressure: 16384 slots with 1 GiB is below what Linux holds on such a
  machine with as many files in use (some 17.6 MiB), and more volumes no
  longer multiply it. Held to Linux's bare table instead (4369 slots
  with 1 GiB, measured the same day), a directory of 10 000 files no
  longer fitted and `native_lookup` was 24 to 29% slower
  ([development](development.md#storage-against-linux), "The inode cache
  one for all volumes"); I chose this size over that. The slots are not
  given back under pressure as Linux's inodes are (FS-125). An inode in
  use is held by its number, not by its slot: one pushed out is read
  from the tree again.
- **myfs's whiteouts and opaque directories are its own format, not
  overlayfs's** (2026-12-07): myfs has no extended attributes, so a
  whiteout is a directory entry of the type `DT_WHT` with inode 0 (as
  BSD's UFS keeps whiteouts for its union mounts, there with inode 1), and
  an opaque directory a flag in its inode; both under one incompatible
  feature, set lazily by the first one written, so that a volume without
  them still opens where the feature is not known. A whiteout counts in
  its directory's size like any entry (so the check's rule, the size is
  the entries, stays one rule, and `rmdir` of a directory holding
  whiteouts is `ENOTEMPTY`, as overlayfs's upper directory is); the
  operations for a layer take a directory of whiteouts only as empty.
  Mounted alone, myfs gives a whiteout as a character device 0/0, as
  Linux shows overlayfs's. Each operation a layer needs (a whiteout put,
  `rename` and `rmdir` leaving one, `mkdir` opaque, a file made with no
  name and linked into place, with a whiteout at a second name) is one
  of myfs's operations, so whole or not there after a crash: overlayfs
  needs a work directory and renames to get there, myfs a transaction.
  The VFS's `What` carries `whiteout` and `opaque_dir` for the overlay;
  the VFS itself goes by `kind` alone (`.other` for a whiteout).
- **A path is walked once a system call, and the walk's state is the one
  place that knows where it is** (2026-12-07): `vfs.walk` goes through a
  path a name after another with a `Walk` (the mount, held; the
  directory, as the cache of names knows it; what the last name is), as
  Linux's `nameidata` does, and hands what it came to to the call
  (`vfs.Walked`), which asks nothing again. Paths stay strings, made
  plain before the walk, and a link followed starts the walk again from
  the root: `..` and the limit of 40 links are as they were. What a walk
  found holds nothing: the mount is found again by its id, and a handle
  is used only if no name changed since; it is for the first look at the
  path in a call. A view's root, a path shown at another place and
  mounts of a view's own come to the walk in `Walk.begin` and `mountAt`
  ([todo](todo.md#views-rights-and-profiles)), not to the calls.
- **A change acts on the walk's answer, and is walked again if its name
  changed between** (2026-12-08, FS-52's first step): the walk hands out
  the directory the last name is in (`vfs.Walked.parent`, Linux's
  `LOOKUP_PARENT`), and `unlink`, `rename`, `link`, `chmod`, `chown`,
  `utimensat` and `truncate` act in the walk's mount on what it found.
  Once the change has begun, the name is looked at again, only it: if no
  change of a name began in the mount since the walk, nothing is looked
  at; else its entry in that directory, or the filesystem. If it names
  something else, the VFS says `Stale` and the system call walks and
  looks again, as Linux's `retry_estale`, the fourth time by the path as
  before. Chosen over a refusal for any change in the mount since the
  walk, which four threads changing their own directories of one volume
  would meet nearly every time (a host test runs that and is refused
  none). Two races were left while the filesystem still walked the path
  inside its mount itself, and the next decision closes them: a
  directory above the name renamed between the walk and the
  filesystem's own walk, and a change of the same name already in
  progress when the call's began.
- **A filesystem is given the directory and the last name, by handles
  that are never used again** (2026-12-08, FS-52's second step, first
  half): `unlink`, `mkdir`, `rmdir`, `rename`, `link`, `symlink`,
  `mkfifo`, `create`, `set_mode`, `set_owner` and `set_times` of
  `vfs.Fs` take a `vfs.Name`: the handle of the directory, the name in
  it, the handle of what the walk found there (`was`, 0 for nothing
  expected), and the path inside the mount for a filesystem that cannot
  go without. A filesystem that goes by directories says so with
  `Fs.root` (its own root's handle) and promises that a handle names
  the same thing for as long as it is mounted, or nothing: myfs's inode
  numbers (counted up, the count written with every commit, a number
  never given twice; a host test holds it to that), the filesystem in
  memory's entry numbers, and the overlay's (its top layer's). Chosen
  over a held object with a count (Linux's dentry and inode), which the
  open directory and the working directory need and get in the next
  half: for a change, a number that cannot be another's is enough, and
  nothing has to be let go of on any path.
  - The first race: the directory is the one the walk found if no
    change of a name began in the mount between the walk and the call's
    own change (the counts step 1 added say so), and the filesystem
    acts in it wherever it has been moved to since, as Linux acts in
    the directory it holds. Otherwise the directory is asked of the
    filesystem by the path after the call's change began, so a
    directory that moved before is never acted in under its old path
    (the cache of names would be wrong about it after), and the name
    there must be what the walk found, else `Stale` and the call is
    walked again.
  - The second: whether the name is still what the walk found is looked
    at by the filesystem itself, under what makes its changes take
    turns (myfs's change lock, the overlay's, the spinlock of the
    filesystem in memory), not by the VFS before the call. A change
    that began after and got there first is seen there.
  - The overlay goes through its layers by the path still: a read-only
    layer never changes, and the top is changed by nobody else under
    the overlay's lock. So it looks under that lock whether the
    directory at the path is the one it was given (the top's, or a
    lower layer's that is merged with it: a directory copied up is the
    same one, known by either handle) and the name what was found, and
    then changes the top by the top's own directory and name
    (`vfs.nameIn`). `chmod`, `chown` and `utimensat` of a lower layer's
    file are one such call, which copies it up; the copy before data is
    written (`prepareWrite`) is as it was.
  - FAT32 keeps `Fs.root` 0 and is given the path (`Name.path`): its
    handles are places on the disk, used again. For it the VFS looks at
    the name before the call as in the first step, and the two races
    stay open there. A call with no walk's answer that a filesystem
    refuses (`Stale`) is made again by the VFS, eight times at most.
- **Mounts are found by reading and held on a count of the CPU's own**
  (2026-12-07): a slot keeps its mount's path (the first 40 bytes and the
  length; a longer one is compared with the mount held) and id beside its
  state, on a cache line only `mount` and `unmount` write, and a hold is
  an increment on the holder's CPU's line, let go on the same count
  wherever the thread is by then. The count goes up before the state is
  looked at again and `unmount` closes the slot before it looks at the
  counts, both with locked instructions (`tests/models/mount_pin.zig`,
  with x86's store buffers). Chosen over a grace period as the cache of
  names has: a call is in a filesystem across waits for the disk, which a
  read section cannot be; and over a count in the slot, which every path
  walk on every CPU wrote (the largest part of the kernel's own time in
  `stat` with four copies). 16 KiB of counts (256 CPUs, 8 mounts).
- **The state over the whole tree, as overlayfs lays an upper directory
  over lower ones** (2026-12-07): `fs/overlay.zig`, one `vfs.Fs` over a
  list of layers mounted at `/`, so that `dpkg` and `apt` write to the
  state and the image stays read-only; chosen over a root on myfs and
  over a new image written to the other partition. The state's name is
  seen where both have one, for ever. A directory the image has, or has
  a part of, is not renamed (`EXDEV`, overlayfs's default), so nothing
  on the state points into the image. Directories copied up are made by
  one operation of myfs's each, with the image's mode, owner and times
  (`Fs.mkdir_as`), the times of the directory they are made in left as
  they were, as overlayfs does. A file is copied up (FS-34) into a file
  with no name, named in one operation of myfs's (with the whiteout of a
  rename), so only a whole copy is ever named; the VFS asks for it before
  a change, by a mark the cache of names keeps (`What.lower`). A
  descriptor open on the image's file follows the copy, as on Linux
  since 4.19; a mapping stays on the file it was made on
  ([filesystem](filesystem.md#the-state-over-the-whole-tree)).
- **What `stat` says across the layers** (2026-12-07): the overlay's
  inode numbers as overlayfs's with `xino`, a lower layer's with the
  layer in the top byte; a file's number changes when it is copied up
  (it is the state's file then, as across two filesystems on Linux), a
  directory's does not (a merged one has the image's number, and a link
  count of 1). Every mount is an anonymous device of its own (0:32 and
  up, by its slot in the mount table), a volume on a disk too, where
  Linux gives the disk's number: one rule for every filesystem, and
  `/proc/mounts` names the disk.
- **myfs's superblock written with Force Unit Access, not a log for
  `fsync`** (2026-12-09, FS-7). A commit was tree, flush, superblock,
  flush: two waits for the disk's cache an `fsync`, where ext4 has one
  and a commit block written with FUA. Now the superblock is written
  with FUA where the device has it (NVMe always can), which is the
  second flush's whole work, since nothing else is written after the
  first: `native_fsync_append` 1.14 → 0.72 ms, with ext4's 0.67-0.74.
  Nothing on the disk changed, so nothing is to be read differently,
  and a disk without FUA keeps the flush. Not done instead: a log of
  `fsync`s (btrfs's log tree, ZFS's intent log), which would make a
  commit of one file smaller but is a second recovery path, and would
  have to keep the order of a `rename` after the writes before it that
  whole commits keep for free; group commit, since with 2 and 4 threads
  myfs's `fsync` was already ahead of ext4's (0.95, 0.90 times), its
  commits taking turns at the volume's lock join what came in meanwhile.
  The block layer says what a FUA write promises (this write, nothing
  before it), and the crash replay checks it so (a `D` in the record).
- **The overlay keeps which layers apply across changes of files, and
  the initrd is indexed once** (2026-12-10, FS-104). What the overlay
  keeps of a directory (`Memo`, `reach`) was good only while its count
  of changes stood still, and every change moved it. Now the count
  moves only around a step that changes a directory on the top (one
  made, a copy-up too, taken away with or without a whiteout, made
  opaque, or renamed): a name that is no directory, made, renamed or
  taken away, lets no layer apply under it before or after, so it
  changes no directory's layers. At such a step's end what was kept at
  or below it is dropped and the rest stamped with the new count, under
  each slot's own sequence count: a reader that walked the layers while
  the step ran writes the count it read, which is never good again, and
  one that walked before it either did not depend on it or is dropped.
  Counted in the install, the walks were then a small part, and the time
  was in the lower layer: the initrd's archive, which tarfs searched
  header by header for every question (three for a name it does not
  have), and listed in time that grew with the square of its members.
  tarfs now indexes the root's archive when it is mounted
  (`tar.Index`): a record of 32 bytes for every name (each member's and
  each directory above one) and a slot of 4 in a hash table at most half
  full, keyed with a secret of the boot as the cache of names is, so an
  archive cannot pile its names into one place; a listing goes along
  each directory's names in the order they first appear. For the test
  initrd, 500 names in 19 KiB; Linux keeps a dentry (192 bytes) and an
  inode (some 600 for ramfs) for every name of an unpacked initramfs.
  The record holds no text: a name is the first bytes of the whole name
  of the member it first appears in. An archive given to `use` (a
  test's, the driver loader's before the root is mounted) is still
  walked header by header. Measured: [development](development.md#storage-against-linux).
- **An `fsync` of a file the last commit has as it is commits nothing**
  (2026-12-10, FS-102). dpkg unpacks a package's files as `.dpkg-new`
  (each started on its way to the disk with `sync_file_range`), then,
  file by file, `fsync`s one and renames it into place
  (`tar_deferred_extract` in dpkg's `src/main/archives.c`); nothing else
  of the volume is synced after, the directories neither. On myfs every
  one of those `fsync`s was a commit: the rename before it had changed
  the volume. Of the install's 3342 `fsync`s, 3045 committed; now about
  1400 do, the rest are dpkg's database (`status`, `updates/`) and
  maintainer scripts, each a file just written.
  - What an `fsync` promises, as Linux's `fsync(2)` says: the file's
    data and its metadata (size, times, mode, links) on the medium when
    it returns; the directory entry is the directory's `fsync`'s. ext4
    does more in practice: its `fsync` commits the running journal
    transaction if the file's inode was changed in it (a file just made
    has its name in that transaction), and if not only flushes the disk.
    dpkg relies on that much: a `.dpkg-new` file whole on the disk
    before the rename, and the rename never on the disk before the data
    (which myfs keeps for any rename: "What `rename` promises" in
    [persistence](persistence.md)).
  - myfs keeps which inodes changed since the last commit: a bit for
    each, at a hash of its number, of 4096 (512 bytes a volume, fixed,
    `myfs.volume.Touched`). It is set by every change of the tree that
    touches the inode, before the change: its item (`putInode`,
    `deleteInode`, which every change of its size, times, mode, owner or
    link count writes, and a rename stamps the inode renamed), its data's
    extents (`putExtent` and their removal), its names if a directory,
    its place on the orphan list; those are all the tree's writes
    (`Tree.put` and `Tree.delete` are called from these only). It is
    emptied only when a commit has gone through to the medium, under the
    volume's `change` lock, which every change holds. An `fsync` commits
    nothing if, first, no page of the file is written and not yet in the
    volume (`Object.unwritten`: a page counts until its write-back,
    itself a change, has set the inode's bit), then, under `change`, the
    inode's bit is not set and the volume has not failed. A bit shared
    with another inode, or set by a change that changed nothing, is one
    more commit, never one fewer: the set says "maybe changed" or
    "certainly not". There is nothing volume-wide to miss: the space map
    and the superblock's counts are no file's, and what a file needs of
    them (its blocks not given away) was in the commit that has the file.
  - So a file not in the last commit, written or changed since, is
    committed as before, with everything else (a commit is whole), and
    a file renamed is committed when it is synced after (its inode was
    stamped). What is no longer promised is the side effect: an `fsync`
    of an unchanged file no longer commits other files' changes, as on
    ext4. A directory's `fsync`, `syncfs` and `sync` commit always.
  - Tested: on the host, every kind of change sets the bit and a commit
    clears it (`tests/host/myfs_test.zig`); in the kernel, dpkg's order
    commits once and then not, a rename, a write and a time set of the
    file commit again (`myfs_cases.fsyncsOfDpkg`); and in the persist
    scenario's crash replay, steps whose promises are checked in every
    crash state (`plan.checkSkips`): a sync after an unrelated rename,
    which commits nothing; a file written after that rename; a file
    whose inode was committed and whose data was then written again; a
    sync after `ftruncate`; and two files whose numbers share a bit,
    the second written, the first synced: a commit, with the second in
    it. Those steps count commits, so the committer's timer is held off
    while they run (`myfsfs.quietCommitter`): a commit by the timer
    between a change and its `fsync` has the change, and that `fsync`
    then rightly commits nothing. Step 7's window for that was wide (a
    round of the committer that began while step 7's commit flushed
    waited for it and then committed what was let in), and step 8 failed
    on it now and then in CI (2026-12-10); the crash replay found every
    state consistent, as the timer's commit had `f`'s second version.
  - Not done instead: a log for `fsync` (above); a set with no
    collisions (a hash set of inode numbers), which grows with the
    changes between two commits, where a fixed size is bounded and its
    collisions cost only commits.
- **A short link's target is kept in myfs's tree: a change of the
  format, under a feature flag, and volumes from before it are read and
  written as they are** (2026-12-14, FS-127). A link's target was its
  data, in a block of its own, so every link read from the disk was a
  read of the disk beyond its inode's. Now a target of up to 255 bytes
  is an item of the tree (kind 5, keyed by the link's inode number, so
  it sorts right after the inode and is in the leaf the inode was read
  with), and the link holds no block; a longer target stays in a block.
  - The version stays 1. The change is the incompatible feature
    `INCOMPAT_INLINE_LINKS` (bit 1), set in the commit that writes the
    first such link and never on a volume made, as the whiteouts'
    feature is: code from before it refuses a volume that has such a
    link (it would find a link without its data) and still opens one
    that has none. (Until the commit after the one that first sets
    it, such code found the superblock before it and opened the volume
    as it was then, and so for the whiteouts' feature: since FS-134 the
    commit that first sets a feature is followed by a second, and a
    newer superblock that cannot be opened refuses the volume.)
  - A volume written before the change has every target in a block and
    the feature off. It opens, reads, checks clean and takes changes
    as it is; nothing is converted. Its links stay in their blocks for
    as long as they live (a link's target never changes: a new target
    is a new link), and the two kinds are told apart by the inode's
    block count, 0 only for a link in the tree. The first link of up to
    255 bytes made on it sets the feature, and from then on code from
    before the change no longer opens it: there is no way back but to
    remove those links with new code, which does not clear the flag.
    I took that over a mount option to keep a volume in the old form,
    since nothing of mine runs old code against a volume new code
    wrote.
  - An item of its own, not bytes after the inode in the inode's item:
    every change of an inode (a link count, a time, an owner) writes
    the inode's item again, and would have to carry the target along;
    the inode cache holds inodes of one size; and the format had named
    this way ("a new item kind, under an incompatible flag"). The cost
    is a second search of the tree in memory for `readlink`, and 21
    bytes of item header a link.
  - 255 bytes and not ext4's 59 (what fits in its inode) nor all that
    the tree could take (995, a quarter of a node): the item is then no
    larger than the largest directory entry (265 bytes), so a leaf
    holds no fewer items than it could before. Small files stay out of the tree: a file
    changes, and its pages are the cache's.
- **A superblock this code may not open, newer than the one it can,
  refuses the volume; and the commit that first sets an incompatible
  feature is followed by a second** (2026-12-14, FS-134). Opening took
  the valid superblock with the higher generation, and one of an
  unknown version, block size or incompatible feature counted as not
  valid, like a damaged one: so code that did not know a feature opened
  the volume at the commit before the one that first set it, and would
  have written from there over blocks the newer commit uses
  (`fsck-myfs` built before short links went into the tree said
  "clean" of a volume that had them).
  - Now a superblock with a right checksum that this code may not open
    refuses the volume when its generation is above the valid one's
    (`error.Unsupported`): the kernel's mount fails with `EINVAL`, as
    ext4's does for an unknown incompatible feature, and logs the
    generation, version, block size and the feature bits it does not
    know; `fsck-myfs` says the same, checks nothing and exits with 4
    (never "clean"); the check's report has it (`Report.refused`) for
    every tool. One older than the valid one is passed over, as a
    damaged one is: the next commit writes over it. One whose checksum
    is not right is damage, not a newer format, and the older
    superblock is used as before.
  - And a commit that sets an incompatible feature the superblock before
    it does not have is followed at once by a second commit of the same
    state (`Volume.commit`, and the kernel's committer for a commit made
    in two halves), so that both superblocks have the feature and code
    written before this decision, which still passes over such a
    superblock, finds none it may open. A crash between the two leaves
    one superblock without it, for code from before this decision only.
  - A refusal over guessing: the commit before is not the volume's
    state any more, and reading it is reading what may already be
    written over.

## Network

- **Decisions 1 and 2** (2026-11-27): the network as a grant from the
  first socket; completion inside the I/O core with `epoll` and `poll` on
  top; a TCP of MyOS's own (smoltcp's state machine as the reference);
  per-core connection tables with `SO_REUSEPORT` as the model; no general
  io_uring.
- **The first card is modern virtio-net over PCI** (2026-11-27), tested
  with QEMU's user networking and `hostfwd`.
- **The second card is the e1000e of real machines** (2026-12-06): Intel's
  82574L, which QEMU emulates (`-device e1000e`), under the same interface
  as virtio-net (`netdev`): registers in a BAR0 of memory, 16-byte legacy
  descriptors in a receive and a transmit ring, one MSI-X vector for the
  receive queue and the link changes, and the card's thread taking the
  frames as NAPI does. The `e1000e` scenario runs the network cases
  through it; the Realtek of the test machine (RTL8125) is a task of its
  own.
- **Abstract Unix-domain names belong to a view** (2026-11-30): each view
  has its own list (`myos_names`); nothing crosses between views. A
  launcher hands its child a connected socket, or uses a path.
- **Who may change the machine's network** (2026-11-30, for now): Linux's
  effective user 0, and the network grant's `CONFIGURE` rule for a
  process that has a grant. The final rule comes with the profiles.
- **Where Linux's behaviour is a matter of choice, Linux's is taken**:
  data for a connection its program has closed is answered with a reset; a
  closed connection waits 60 s at most for the peer's FIN
  (`tcp_fin_timeout`); a datagram to a neighbour that does not answer ARP
  is reported sent and lost; a socket keeps the name a failed `connect`
  chose.
- **Local ports as Linux chooses them, with a smaller table** (2026-12-09;
  NET-21). A port chosen at random for each `connect` came back to the
  same peer within a second now and then (32 and 42 ms apart, seen in
  the `userland` scenario's apt), while the peer could still hold the old
  four ends in TIME-WAIT: QEMU's user networking answers a SYN within the
  old connection's window with a reset. Now Linux's way (RFC 6056's
  fourth algorithm, `__inet_hash_connect`): Linux's range, 32768-60999,
  a keyed hash of our address and the peer's address and port picking a
  start and a counter, the walk on from the last port by 2 to 16, even
  ports for `connect` and odd ones first for `bind` and `listen`, and four
  ends that still have a connection passed over. Compared to Linux the
  counters are 16384 of two bytes (32 KiB) instead of 65536 of four (256
  KiB): two peers that share a counter see each other's connections move
  it, which tells an observer of both only that they share one, and the
  random part of each step keeps how many from it; a quarter as many
  counters makes such pairs four times as likely, for an eighth of the
  memory. A TIME-WAIT of our own is never taken over by `connect` (Linux
  does so on loopback, `tcp_tw_reuse`, with timestamps a second old): the
  walk reaches it again only after the whole range.

## After 0.1.0

- **The I/O core as completions comes first**, whole and in one go
  (sockets, pipes, files, the disk, with `epoll` and `poll` on top), not
  in parts (2026-11-30). Sized then: about 15 000 lines in 15 files and 60
  to 70 places that wait. The page cache's writing side comes with it.
  Built 2026-12-01, the writing side last, as decided while building:
  - **Two kinds of request.** One that moves bytes (a pipe's, an
    eventfd's) is ended by the other side with the bytes moved, so a
    signal that comes at the same moment never loses them; one that waits
    for readiness (a socket, the terminal, `epoll_wait`, `poll`) ends with
    "something changed" and the call looks again. Sockets' calls stay of
    the second kind: their receive paths (`MSG_PEEK`, `MSG_WAITALL`, the
    low-water mark, the window opened by a read) are the call's, not the
    segment's.
  - **`ended` after the callback**, so a submitter that lost the race to
    cancel waits out the callback before its frame goes (the `WakeTimer`
    rule, modelled in `tests/models/request.zig`).
  - **A disk command's callback runs after the queue's lock is let go**
    (the page cache's lock ranks before it); a command nobody waits for
    has its timeout watched by a thread of the driver's, which runs only
    while there are such commands; a command a reset ended is sent again
    by the reset before anything else starts.
  - **The cache's hash chains get locks of their own**, 64 of them, and a
    read of cached pages takes only its chain's (rather than a lookup
    with no lock, which would need a way to free entries safely that the
    kernel does not have).
  - **The writing side: `write` into the file's pages only**, the
    filesystem told at write-back (delayed allocation), on myfs and
    FAT32. The room is kept at `write` as a count, not per page: two
    blocks for each page written and not yet in the volume (the cache
    counts them per filesystem), below what the volume could still
    write; when that is short, the committer writes back and commits
    (blocks written over are free only after a commit) and the room is
    counted again before `ENOSPC`. FAT32 keeps the clusters a file grows
    by. Every commit writes back every file's pages first; a `rename` of
    a file with pages not yet written back waits while a commit writes
    back, rather than writing the file back itself (which, below a
    system call, overran the kernel stack); a write-back grows a file
    only over pages the volume has, so a commit has a prefix of a file
    written in order whatever order its pages go back in. A writer above
    the hard threshold waits for the write-back thread (Linux since
    3.2), and a system call's write-backs run on two syncer threads,
    both for the stack: a file's page goes back through its
    filesystem's tree and the device's pages. An error found after
    `write` returned is told once to each open file at `close`, and to
    every `fsync` (Linux's `errseq`; on FAT32 to every `close`, its
    nodes share what they know of a file). What a commit is promised to
    have, restated: every change to names and metadata before it, every
    page written before its write-back began.
- **A cached read is copied straight from the page cache's pages into
  the program's memory** (2026-12-02), as Linux's `filemap_read`, not
  through a buffer of the kernel's: the copy is made deep in a
  filesystem, so it resolves no fault (the thread's `no_fault`), and a
  page of the program's memory that is not there yet is moved through
  a buffer at the system call, where its fault fits on the stack; the
  copy then goes on from the next. Chosen over faulting the whole buffer
  in first (Linux's `fault_in_writeable` writes it) and over resolving
  faults deep (a fault may read a file's page from a disk: two
  filesystems' stacks on one kernel stack). The page cache's index is
  sized to the cache (a chain for two pages) and hashes an object's
  pages in runs of 16 under one lock; the kernel's own reads stay a
  page at a time, under their deep stacks. Physically contiguous pages
  for a file (Linux's large folios), which is what is left between a
  sequential cached read and Linux's, are a task.
- **Lock-free readers' memory order is sequentially consistent where a
  grace period depends on it, and is modelled with x86's store buffers**
  (2026-12-02). The cache of names took an entry out with a release
  store. On x86 that lets `synchronize` read a CPU's count of read
  sections before the store is seen, so an entry could be freed under a
  lookup. The host test of lookups on several threads crashed about once
  in 40 runs. The store is now an `xchg` and a lookup's loads are
  sequentially consistent, which costs nothing on x86. This was chosen
  over a fence in each environment's `synchronize`, which would keep
  the rule out of the code the host tests run. `tests/models/names_grace.zig`
  checks the protocol in every order, with each CPU's store buffer.
  Linux has `smp_mb()` in `synchronize_rcu`'s grace-period machinery for
  the same reason.
- **Views that move, and mounts into one view, come with the profiles**
  (2026-11-30), which are what will use them. Changed 2026-12-08: the
  views that move were built on 2026-12-07, a mount table for each view
  takes their place and comes before the profiles, which come after a
  first desktop (below).
- **A view's mount table is a set of the machine's mounts, made its own
  at its first mount** (2026-12-13; VIEW-5). Every mount stays a slot
  of the VFS's one table, which walks read without a lock; a table is a
  bit for each slot (`mounttable.zig`). The machine has one; a view
  sees the table of the view it was made from (or the machine's) until
  a process in it mounts or unmounts, and then a copy of its own
  (`view.ownTable`), as an `unshare(CLONE_NEWNS)` made on demand. So a
  view no one mounts in costs nothing, a `chroot` (a view with a root)
  sees what the machine mounts after it as on Linux, where it shares
  the namespace, and what a view mounts is seen there (and in views
  made from it after) and nowhere else. A walk goes into a mount only
  if the caller's table holds it, asked once the slot is held: one
  word says the mounts every table holds (all of them, while no view
  has a table of its own), and only a mount outside it asks the
  caller's table through its process and view. Measured with
  `tools/bench` (development.md). Chosen over a table of slots for
  each view (every walk's lock-free reading and the holds of mounts
  made per table, and a copy of the boot's nine mounts for every
  view) and over copying the table into every view when it is made,
  which the entry first said: a `chroot` would then not see a mount
  made outside it later, as it does on Linux. What it costs: 32 slots
  for every table together (VIEW-30), and `umount2` of a mount two
  tables hold is `EBUSY` while a process of either holds it
  (VIEW-33). In a view, `devtmpfs` and `devpts` are mounted only where
  the view shows all of `/dev` or `/dev/pts`: each would show the nodes
  the view hides at another place. A view may take the kernel's own
  mounts (`/proc`, `/sys`, `/dev`, `/tmp`) out of its table, as a
  container does on Linux; the machine's table keeps them.
- **A bind is a mount of its own, made of another: a slot whose
  filesystem is the other's, or a directory of it** (2026-12-14).
  `mount` with `MS_BIND` fills a slot of the VFS's table with the
  source mount's filesystem (all of it), or with a directory of it
  (`subtree.zig`), and puts it in the caller's table (`vfs.bind`). So
  a walk reads a bind as it reads any mount, and nothing was added to
  its path (measured, development.md); the mount it was made of is
  kept while the bind is, also out of every table. A bind of a
  directory holds the directory as an open one is held (`dirs.zig`),
  so it shows it wherever it is renamed to, and nothing once it is
  removed, as Linux's does by its dentry. Chosen over an entry of the
  table that names a path of another mount, resolved by the walk:
  every walk would have looked for one. What it costs: each slot has
  its own names in the cache, so the mounts of one filesystem tell
  each other of every changed name (`vfs.kinBegin`, `kinEnd`: a count
  in each while a change is under way, and the name's entry removed
  in each that shows it), which a filesystem mounted once never pays;
  a slot of the 32 for each bind (VIEW-30); and the limits of
  VIEW-42, VIEW-43, VIEW-45 and VIEW-46 (no file on a file, no mount
  over a mount point, a bind not busy by its open files, a bind's
  lookups by a path put together).
  - **A bind has the flags of the mount its source is in; the call's
    are not looked at.** That is Linux (`clone_mnt` copies the
    source's flags, and `mount --bind -o ro` is two calls, the second
    with `MS_REMOUNT | MS_BIND`). The plan first said a bind takes
    them as its flags say; I kept Linux's, since `mount(8)` and
    `bwrap` make the second call anyway, and a program that passes
    `MS_RDONLY` with `MS_BIND` alone gets a writable bind on Linux
    too.
  - **`MS_REMOUNT | MS_BIND` writes the mount's flags in place** where
    only the caller's table holds the mount (one atomic store, read by
    the next call and by files already open through it), and gives
    the caller's table a mount of its own at the same place where
    another table holds it too. **`MS_MOVE` is a bind of all of the
    mount at the new place**, the old one out of the table and kept
    out of sight; the directories held through it are moved over to
    the new one (`dirs.rehomed`), so a working directory in a moved
    mount says its new path and stays held.
  - **Every table is private, and `MS_SHARED` succeeds all the same.**
    No mount made in one table shows in another, so `MS_PRIVATE` and
    `MS_SLAVE` (with or without `MS_REC`) ask for what is there, and
    `MS_UNBINDABLE` is taken and not kept. `MS_SHARED` asks for what
    is not there (mounts that spread to the tables copied from this
    one). An init system asks it of `/` at boot (`systemd`), and a
    caller that unshares after makes its mounts private first, so
    what each sees is the same as with it; refusing would only turn
    them away. `EINVAL` as Linux's for more than one of them, for another
    flag beside them and for what is no mount point.
  - **`unshare(CLONE_NEWNS)` makes a view that differs from the old
    one by its mount table alone** (`view.unshared`, `View.plain`):
    tables belong to views, so a table of one's own is a view of
    one's own, with the paths, users, names and moves of the old one,
    which confines nothing (`view.limitOf`: what asks whether a
    process is in a view looks past it). `clone` with `CLONE_NEWNS`
    gives the child one. Both want `CAP_SYS_ADMIN`, as Linux. Chosen
    over making the caller's own view's table its own
    (`view.ownTable`), which every process of that view would have
    seen change.
  - **A thread can have a view, a working directory and a mask of its
    own, beside its process's** (2026-12-14; `process.ThreadFs`,
    `Thread.own_fs`): Linux keeps a mount namespace and an `fs_struct`
    (root, working directory, mask) with each task, and
    `unshare(CLONE_NEWNS)` or `CLONE_FS` by one thread of several gives
    that thread alone its own, which a Go program relies on
    (`runtime.LockOSThread`, then `unshare`). Here the three stay the
    process's, and a thread that asks for its own gets a small object
    with a view, a directory and a mask, which the threads it makes
    with `CLONE_FS` share and which goes with the last of them; a root
    is the view's already, so the one object is both of Linux's.
    `execve` makes the calling thread's the process's, `fork` starts
    the child from the forking thread's, and what others see of a
    process (`/proc/<pid>/cwd`, its mounts) is its main thread's, as
    Linux shows its thread group leader's. Chosen over moving the
    three out of the process into an object every thread points at
    (Linux's shape): a path relative to the working directory would
    read through one pointer more on every call, for what one program
    in many asks for; this way a thread that has none of its own pays
    one test of a field of its own structure (measured:
    [development](development.md#storage-against-linux)).
    A view is also what confines a process (its paths, users and
    names), so **a narrowing by one thread narrows the view of every
    thread of the process**, its own ones too, all or none
    (`process.narrowAll`): a thread cannot keep a wider view by having
    unshared first. Linux's own confinements (Landlock, seccomp) are a
    thread's alone unless asked for all of them; a view is the
    process's by design 1, and its threads share one memory.
    The descriptor table is not a thread's own yet (VIEW-53).
  - **A filesystem is not made read-only by `MS_REMOUNT`** (VIEW-44):
    nothing here stops a filesystem's writers and writes out what it
    holds while it stays mounted, and a remount that only said yes
    would let `fsck` run on a volume being written. `EBUSY`, which is
    what Linux says when it cannot make one read-only now.
- **A root of its own is a directory the view keeps, and the paths stay
  the ones they are inside the kernel** (2026-12-14; before it, from
  2026-12-07, a view that moved was pairs of a path shown and the path
  it is, in a file of their own): a view has a root (`view.View.root`,
  the path it is), a path a process gives is a path below it, `..`
  stays at it, a link's target is read from it (`vfs.walk`,
  `Allowed.root`), and a path shown back (`getcwd`, `/proc/self/exe`,
  `/proc/self/mountinfo`, `AT_EXECFN`) is the path with the root taken
  off. A working directory, an open directory's path, a mount's path
  and a view's paths are kept as the paths they are. What is seen
  elsewhere than where it is is a mount (`vfs.bind`), in the view's
  mount table, and nothing else: the pairs are gone.
  - **`chroot` is the process's root and no mount**, as Linux's: the
    view's root changes, the mount table is the one it was (no copy, no
    slot of the 32: `dpkg` calls it for every script), mounts below the
    directory are seen from it and listed from it, the others are out
    of reach and not listed.
  - **`pivot_root` changes the table and the root together**: Linux's
    rules and errors in its order (`vfs.pivotChecked`), then the old
    root's mount and every mount of it that is not below the new root
    are mounted again at `put_old` (binds, `vfs.bindOldRoot`), every
    mount that is not at or below the new root leaves the caller's
    table, and the caller's view gets the new root. Chosen over a
    table whose root is a slot at `/` with the old root moved below it,
    which the task first asked for: every path the kernel keeps (a
    working directory, an open directory, a view's paths, a program's
    name) is the path it is, and all of them would have had to change
    meaning at a pivot, in every process of the table; and a moved
    mount is a slot more for each of the old root's mounts either way.
    The cost: the root is the view's, and a view is never changed, so
    a pivot has to give a view to every process it is for (below).
  - **`pivot_root` is for every process of the table** (2026-12-14;
    before it the caller alone, in a table of its own): as Linux's
    `chroot_fs_refs`, every process, and every thread with a view of
    its own, that sees the caller's table and has the caller's root
    gets the new root, and the new root for its working directory if
    that was the old root; one with another root keeps it, one in
    another table is not looked at. A view is not changed for it: each
    gets a view made from its own with the new root (`view.pivoted`),
    which is in the table as the one before it was (`View.member`:
    what it mounts later is the table's, no copy). In order
    (`process.pivotBegin`, `vfs.pivotBind`, `process.pivotEnd`): the
    views are made, for the distinct views the table's holders have;
    the old root is mounted at `put_old`, which can fail and changes
    nothing a root sees; every holder gets its view under the
    process-tree lock; the mounts no root reaches leave.
    Between the first and the last a walk is right by either root.
    Chosen over a root kept in the table and read by the walk: every
    walk would read it, and the view's paths, shown paths and `..`
    are computed from the view's root in a dozen places with no lock.
    - **One at a time with what makes a view** (`view.gate`, a mutex
      taken first): a narrowing, a `chroot`, a table copied. Else a
      view could come between the pivot's look and its change and be
      left with the old root. A child made meanwhile takes its
      parent's view and directory as it joins the list of processes
      (`forkProcess`), one with a table of its own is made again from
      the view its parent has then.
    - **A walk that began with the old root is made again** if it
      found nothing and the caller's view is another by then
      (`syscall.Path`): asked where a walk failed, and where it ended
      in no mount in a view (`Reach.atEnd`): a walk of a process with
      no view pays nothing for it, one in a view a test of where it
      ended. (Asked of every walk on its way out at first, as one
      test of where it ended: `native_stat_up` was 4% slower with
      it, 12 ns, in every run, though the test was never true
      there.)
    - **Only a table that is the view's own is changed where it is**:
      the machine's is never pivoted, and a view made from the
      table's by a narrowing or a `chroot` changes a copy, as its
      first mount would (VIEW-55). There is no `setns`: a process is
      in a table by the view it has.
    - Not as Linux: a working directory or a root elsewhere in the
      old root, of a process other than the caller, is the path it
      was and names nothing after (VIEW-50); a root above the pivoted
      one (VIEW-56); `getcwd` and `execve` at the moment of another's
      pivot (VIEW-57).
  - **A process that ends gives up its view before its parent is
    told** (2026-12-14; `process.leaveView`, in `exit`, as its
    working directory, its files and a thread's own view go there),
    as Linux's `exit_task_namespaces` comes before `exit_notify`:
    with the last view of a mount table the table goes, so once
    `wait` says a child ended, no mount only it saw is in the way of
    an `rmdir` or `umount2`. Before, the view went with the
    process's structure, which goes when its last thread's does, a
    moment after the `wait` returned: an `rmdir` of what had been a
    mount point in the child's table said `EBUSY` now and then (one
    run in four with two CPUs busy). A process that has ended has
    no mounts in `/proc/<pid>/mountinfo`. (`rmdir` still refuses a
    mount point of a table that lives, another's too: VIEW-58.)
    Found with it: `forkProcess` read the child's working directory
    after the child was started, where a pivot had changed the
    parent's beside the fork; a child that had ended by then had
    none, and the kernel stopped (two of five runs of the whole
    suite as a release build). What the fork gave the child is
    kept in the fork's own record (`process.StaleFs`).
  - **`pivot_root(".", ".")` makes no mount**: Linux lays the old root
    over the new one, where no path from the root goes into it, until
    `umount2(".", MNT_DETACH)`. A table holds one mount at a path
    (VIEW-43), so the old root leaves the table at the pivot and the
    table's view only keeps that one `umount2` of the root, or of a
    directory of the old root held open, by whichever of its
    processes asks first, is to say yes (`view.View.stacked`;
    VIEW-52).
  - **A path outside the root is "(unreachable)" and the path**, as
    Linux says it (`getcwd`, where C libraries make `ENOENT` of it);
    `/proc/self/exe` of a program outside the root is `ENOENT` still.
  - **`myos_view_move` is a root and mounts**: the pair at `/` is the
    view's root (for anyone, only narrowing, marked as below when made
    without `CAP_SYS_ADMIN`), every other pair is a bind below that
    root in a table of the caller's own, which needs `CAP_SYS_ADMIN` as
    `mount` does and a directory to mount on. Before, any user could
    show any directory it saw anywhere; with the pairs gone that would
    be a mount by a user, which Linux allows in a user namespace only
    (there is none here yet).
  - Changed 2026-12-13: a view never grants what Linux denies. A user
    who could move `/etc` (or the loader's directory, `ld.so.preload`,
    `pam.d`) and then run `su` would be user 0, as a `chroot` by anyone
    was on old Unix. On Linux an unprivileged caller changes what it
    sees only in a user namespace of its own, where a set-user-ID
    program of another user gives nothing. So a view narrowed or moved
    by a caller without `CAP_SYS_ADMIN` (`myos_view`, `myos_view_move`,
    `myos_names`, and `myos_ids`, whose narrowed IDs could make a
    set-user-ID program's `setuid` fail where it expects it to work)
    is marked (`view.markNosuid`), every view made from it inherits
    the mark, and in a process with it the set-user-ID and set-group-ID
    bits count for nothing, as under a `nosuid` mount
    (`process.execCred`). A `chroot` or `pivot_root` by a caller with
    the capability keeps them, as on Linux. Tested from ring 3
    (`/test/setid`). Chosen over refusing the calls to users (a
    launcher of a user's own needs them) and over a check of what was
    moved (`/etc` is not the only place a set-user-ID program trusts).
- **`mount -t tmpfs` is a filesystem of its own each time, with Linux's
  limits** (2026-12-14): an instance of `ramfs.zig` with its own lock
  for each mount (`fs/tmpfs.zig`), in the caller's table, beside the
  one the kernel mounts at `/tmp`. Its options are read as Linux's
  `shmem_parse_one` reads them (`fs/tmpfs_options.zig`), an unknown
  one refused. Without `size=` it may hold half of the machine's
  memory, and as many files as half its pages, which is what Linux
  gives and never more; each mount has that limit for itself, as on
  Linux, so several can together ask for more than there is, and a
  write then fails with `ENOSPC` when the page allocator has none. Its
  pages are the machine's, charged to no process yet (VIEW-11). It is taken apart with its mount: by
  `umount2`, or by the kernel's thread once the view that mounted it
  has ended and no file of it is open or mapped.
- **A research session comes before any graphics work** (2026-11-27):
  whose programs run there, what a terminal is, what drives the screen.
- **Two layers: Linux's access control as ABI, views around it**
  (2026-12-08, after a review of the plan; the tasks are
  in the [roadmap](todo.md#views-rights-and-profiles)). Decision 1 of
  2026-11-27 said "no users in the kernel: the identity is the
  profile", and identities were a picture programs could believe. With
  Debian as the userland (2026-12-07) that no longer holds: who may do
  what is something its programs see and act on (`apt` gives up user 0
  for `_apt`; `sudo`, `su`, `pkexec`, D-Bus's launch helper and
  `unix_chkpwd` are set-user-ID or set-group-ID programs; D-Bus, polkit
  and `seatd` decide by a socket's peer; `bwrap` and browsers make
  sandboxes of namespaces and seccomp), so by the first rule of this
  file it is ABI. So:
  - Linux's model is built whole, as Linux has it, and enforced: a
    file's owner, group and mode, set-user-ID programs, capabilities,
    peer credentials, a mount table a process can make its own, and,
    when a package needs them, seccomp filters, Landlock and user and
    process-ID namespaces. It is tested against Linux's own suites
    (LTP, the kernel's selftests), so a refusal a program meets is one
    it would meet on Linux.
  - Views, rights on descriptors and the network grant stay MyOS's
    own, as an outer layer that can only refuse more (as a security
    module is to Linux's own checks, or a container's boundary to what
    runs inside). Nothing of Linux's is built by means of them: not a
    bind mount as a move of a view, not seccomp as rights, not Landlock
    as a view. Each did not fit (a filter looks at arguments; a
    Landlock rule is of a directory, not a name, and refuses with
    `EACCES` where a view says `ENOENT`; a sandbox's mounts have flags
    and are many), and a model of our own for them has nothing to be
    tested against.
  - This takes back "MyOS has no setuid programs" and "permissions are
    not enforced", and `sudo` as Debian ships it is the way to install.
    User 0 inside a view is user 0 of that view: the view is not
    widened by an identity.
  - Chosen over permissions enforced without set-user-ID programs (a
    way of MyOS's own to gain rights, which Debian's `sudo`, `su`,
    `pkexec` and the screen lockers' helper would not use), and over
    leaving it (views the only boundary), which Debian's desktop
    packages were expected to break on.
  - What others met: Fuchsia's Starnix, the model decision 1 named,
    keeps Linux's credentials as Linux does (the three user and group
    IDs, the capability sets, changed by capabilities(7)'s rules) with
    Fuchsia's own capabilities around the whole of it, not in their
    place; Microsoft left WSL 1's translation of Linux's calls onto
    NT's model for a real kernel, for "full system call compatibility".
- **A file is an object inside the kernel; a view goes by names**
  (2026-12-08, with the above; FS-52). Paths were what the kernel knew
  a file by: an open directory and a working directory were the text
  of a path, and the calls that change a name looked at the path on the
  walk and gave the filesystem the path again. Linux's model is of
  objects (a descriptor follows a `rename`, a permission is of the
  directory and file reached, a Landlock rule of the directory a
  descriptor is open on), and a check on one walk with the change on
  another is the race Janus met (Garfinkel, "Traps and Pitfalls",
  2003: the check belongs in the kernel's own operation, not before
  it). So the walk hands out objects and every call acts on them, and
  this is done before `apt`, chosen over `apt` first:
  `dpkg` and `tar` work through directory descriptors, and the longer
  programs depend on today's behaviour the harder it is to change.
  Views stay on names, which is what they were made for and what the
  argument over AppArmor's pathnames (2006) left standing: a name is
  how a program finds a file and a fair thing to confine by, but not
  what a file is, and such a layer holds only while the confined
  cannot rearrange the names, which is the view's paths as the outer
  limit of every mount table.
- **A held directory is an object the VFS tells of renames**
  (2026-12-09; FS-52). An open directory and a working directory had to
  follow a `rename` and know a removal before every filesystem could be
  asked by a handle (FAT32's handle of a directory is a place on the
  disk, used again; the calls that only read still take a path). So the
  object is the VFS's own (`dirs.zig`): it keeps the directory's present
  path, and since every change of a name goes through the VFS, a
  `rename` of a directory and an `rmdir` rewrite the paths of the held
  directories below it, as Linux's `d_move` moves the pinned dentries.
  It works the same on every filesystem and asks none of them anything.
  Chosen over the path made from the cache of names when asked for (the
  cache holds nothing and may have evicted a parent) and over waiting
  for walks that start at a handle, which this does not stand in the
  way of: the object gets the handle beside its text then. What it
  costs: a `rename` of a directory or an `rmdir` goes through the list
  of held directories once, under a mutex (as many as there are open
  directories and processes; a file's rename does not), and a relative path reads a
  count before and after its base's text, with no lock and no store, so
  lookups on different CPUs still share no written memory. What it
  leaves open is in FS-52: the moment between the filesystem's change
  and the rewriting.
- **A walk from a held directory starts at the filesystem's handle,
  where that lasts** (2026-12-09; FS-52). The object keeps its mount
  and the handle its filesystem gave for the directory, and the cache
  of names keeps the names in a directory under a number made of the
  two (bit 62, the mount's id in 22 bits, the handle in 40), not under
  a number of the entry's own: so the names in a held directory are
  found with no entry for the directory itself or for anything above
  it, they stay found when a directory above is renamed, and the walk
  needs no table from objects to entries and no hold on an entry (the
  cache still holds nothing and may drop anything). What a handle is,
  by filesystem: myfs, the inode's number (never given again, kept by
  a rename); the filesystems in memory (`/tmp`, `/dev`, the
  initramfs), the entry's number, the same; EROFS, the directory's
  place on the volume, which never changes; a subtree of one of these,
  its own. The overlay fell back to the path then: a merged directory
  was known by its lower layer's handle until it was copied up and by
  the top's after, so one directory had two handles in its life (the
  next point gives it one). FAT32 falls back too (a directory's handle
  is where it is on the disk, which another gets after it), and
  `/proc`, `/sys` and `/dev/pts`, of which nothing is kept. Chosen
  over a pinned entry of the cache for each held directory (Linux's
  way: it makes the cache hold what it may not drop, and a rename move
  entries) and over a table from handles to entries. What such a walk
  asks a filesystem by the text and keeps under the directory's number
  is right only if the text is the directory's path: the walk starts at
  the object only if no directory was renamed or removed since the
  text was read, looked at once it has noted its mount's change count
  (2026-12-09, after a walker on another CPU kept "no such file" in a
  held directory, asked by the path the directory had before a rename
  that ended between the two).
- **An overlay's directory is known by the read-only layer's handle of
  it, copied up or not** (2026-12-09; FS-52, after the above). The
  overlay gave a directory the handle of the topmost layer that has
  it, which changed when the directory was copied up, so a walk from a
  held directory of the system's root went by the text. A handle that
  lasts needs no objects of the overlay's own: a directory a read-only
  layer has is known by the topmost such layer's handle of it, before
  the top has a copy and after, and only a directory of the top alone
  by the top's. It lasts because the read-only layers never change, a
  directory one of them has a part of is never renamed (`EXDEV`, as
  overlayfs's default), nor is a directory above it, and a directory
  made where such a one was taken away is opaque: the top's alone, by
  another handle, which is right, since it is another directory. A
  directory of the top alone is renamed only to where no read-only
  layer has a name, so it never comes to be merged. The layer's index
  is above 38 bits of the layer's own handle, so that both fit the 40
  bits the cache's id of a directory has (it was in the top byte). Over
  a layer whose directories have no handle that lasts (the archive in
  memory) nothing of this is done: a directory there is known by the
  topmost layer's handle as before, and walked to by its path. What
  it costs: when a directory of the top is looked up and not in the
  cache, and when a change is made in one, the layers below are asked
  by its path, once where none has it (the look fails at the first
  name they have not: a userland's tree over the image), and with a
  walk over the layers where one does, to know that nothing above
  hides it. Chosen over a table of the overlay's merged directories
  (memory for every directory looked up, kept in step with the cache
  of names, which may drop anything) and over a mark on the top's
  copy naming the directory it was copied from (a change of myfs's
  format, for what the layers say when asked).
- **A move of a directory is announced, and readers wait for it**
  (2026-12-09; FS-52). Between a filesystem's `rename` of a directory
  and the rewriting of the held paths, a path made from a held
  directory was one its filesystem had left. Now `rename` (of what may
  be a directory) and `rmdir` take a mutex and set a flag before the
  filesystem is asked, and clear it after the rewriting; a relative
  path that finds the flag set waits on the mutex, and a walk that
  ended with the flag set or the count moved is made again (four
  times, then under the mutex itself, so a program that renames
  without end starves nobody). An absolute path reads nothing of this,
  and a relative one reads two words more and writes nothing. The
  object of a directory is made under the list's lock only if the
  mount's count of changes is what the walk saw (`error.Stale`: the
  call walks again), so it is never made from a path the directory had
  before a rename. Chosen over a reader-writer lock around every walk
  (a store on every lookup, on memory every CPU shares) and over
  locking renames out of walks altogether.
- **Devices are nodes, opened by their number** (2026-12-08; FS-53).
  `/dev` was the text of paths compared in the system calls, so a tree
  shown as `/` by `chroot` had no devices, and `mknod` made none. Now
  `/dev` is a filesystem in memory as Linux's devtmpfs (the kernel's
  nodes, changed by programs as any directory, mountable again), a
  filesystem keeps a node as it keeps a FIFO (a name and a word, no new
  operation of the VFS's), and an `open` goes by the node's type and
  number: `udev`, `debootstrap` and `bwrap` make and expect nodes.
  Chosen over the kernel's names found under any view's root with no
  nodes. A node opens by its number wherever it is, so one made inside
  a view would reach a device the view hides: making a character or
  block device's node needs an effective user 0 and no view (as
  `mount`; Linux's `CAP_MKNOD`), while a FIFO, a socket's name or a
  file may be made by anyone, as on Linux. A node made before stays a
  node: a view that shows it shows its device, as a descriptor passed
  in would.
- **Profiles after a first desktop has run** (2026-12-08; it was
  "profiles before graphics", 2026-11-27). What a profile has to say
  (what a compositor, its programs, D-Bus and a portal open and whom
  they start, who makes a session's view) is asked of a session that
  runs as user 0 in QEMU, not worked out ahead of one. Chosen
  over the order as it stood, in which nothing graphical ever
  ran unconfined.
- **A private mapping of a file maps the page cache's pages until it
  writes one, and `execve` maps a program and its loader so**
  (2026-12-09; IO-9). Each page a private mapping touched was read into
  a page of the process's own, and `execve` copied the program and its
  dynamic loader whole: eight `sleep`s of the installed Debian took
  800 kB each, eight `bash`es 2.6 MB each, against 150 and 320 kB on
  Linux ([development](development.md#memory-of-debians-programs)). Now
  the cache's page is mapped read-only in every process (an entry
  marked `vmm.FILE_MAP`, as a shared mapping's, never writable), and the
  first write copies it: Linux's copy-on-write from the page cache. The
  process is one of the file's object's mappers, so the cache can take
  such a page back under pressure and a cut takes away what is past it,
  copies too (as Linux's `even_cows`); `fork` leaves those entries to
  the child's faults, as Linux leaves a file's pages not written. Chosen
  over copying at the first touch (what was: every process paying for
  every library) and over a cache of mapped pages beside the page cache
  (a second copy, and a `write` to the file not seen through the
  mapping, which Linux shows). The program's last page of data before
  its `.bss` is still copied at `execve`, with zeroes after the data,
  as Linux zeroes it. Only myfs and the overlay over it give a mapping
  their file's object (`vfs.Ops.map_object`); EROFS's, FAT32's and the
  image's files are still copied (IO-18), and `execve` still reads the
  whole file to check it (IO-19).

- **Credentials are each thread's, as Linux's** (2026-12-09; VIEW-9's
  first part). A thread has its own real, effective, saved and
  filesystem user and group and its own reference to a list of
  supplementary groups (`cred.zig`, `Thread.cred`); the `set*id` calls
  and `setgroups` change the caller's alone, a new thread or child
  starts with its creator's, and what others see of a process (`kill`'s
  permission, `/proc/<pid>/status`, `wait`'s `si_uid`) is its main
  thread's, as Linux shows its thread group leader's. glibc and musl
  make each `set*id` call on every thread in turn (a signal to each,
  then their own), and that is safe only with each thread's own set:
  with one set for the whole process, the threads after the first make
  the call on what the first made, under the privilege that gave, and
  the result is not the same. A set-user-ID program run by user 1000
  that took back user 0 with `setuid(0)` keeps the real user 1000 on
  Linux; made again on a shared set, the call would find user 0
  privileged and take the real and saved users to 0 as well
  (`tests/host/cred_test.zig` shows the case). A program that makes
  the call by itself on one thread (Samba's thread pool does, on
  purpose) gets what it gets on Linux. Chosen over one set for the
  process, which was simpler and is what MyOS had.
  - The rules are Linux's, from `kernel/sys.c` and
    `security/commoncap.c`, tested on the host over every state of four
    IDs from a small set against models written from the man pages,
    and from ring 3 (`/test/creds`). A privilege is a capability in the
    thread's effective set ("Capabilities are each thread's five sets",
    below).
  - Supplementary groups are kept sorted, up to Linux's 65536, in a
    list shared by count of references between the threads and children
    that have it: a process costs no more than on Linux, where a
    `group_info` is shared the same way.
  - `execve` makes the saved and filesystem IDs the effective ones and
    says `AT_SECURE` when the effective user or group is not the real
    one (no longer when only a saved one is not); a process is not
    dumpable from a change of an effective or filesystem ID until the
    next `execve` (`PR_GET_DUMPABLE`), and `/proc/<pid>` is user 0's
    meanwhile, as Linux's `task_dump_owner` has it.
  - Who may signal whom is Linux's `kill_ok_by_cred`, and `SIGCONT`
    within the session: for `kill`, `tgkill`, `rt_sigqueueinfo` and
    `rt_tgsigqueueinfo`. The kernel's own signals (a terminal's, a
    child's end) ask nothing.
- **Permissions are checked where each kind of call goes through, as
  Linux's** (2026-12-13). A file's owner, group and bits decide who
  reads, writes, runs and searches it, by the filesystem user and group
  and the supplementary groups, with `CAP_DAC_OVERRIDE` and
  `CAP_DAC_READ_SEARCH` as Linux's `generic_permission` has them
  (`cred.permission`, tested on the host over every mode against a
  model written from path_resolution(7) and capabilities(7)). The
  checks are made in one place for each kind of call
  (`permission.zig`): the walk searches each directory it goes through,
  `open` reads or writes (`O_TRUNC` writes; a file `O_CREAT` made is
  opened as asked), making and removing a name writes and searches its
  directory, the sticky bit keeps others' names (`EPERM`), a directory
  moved to another is written itself, `truncate` writes, `utimensat`
  names times only for the owner or `CAP_FOWNER` and sets the time now
  for whoever may write, `chdir` and `chroot` search, and `execve` needs
  an execute bit (user 0 one of the three). `access` and `faccessat`
  ask by the real user and group, with user 0's capabilities only for a
  real user 0, as Linux's `access_override_creds`; `AT_EACCESS` asks by
  the effective ones. The view is asked first, and refuses more.
  - User 0 with its capabilities is asked nothing: the walk looks once
    whether its caller is checked at all, and a call whose answer the
    capabilities give whatever the bits reads no mode. So user 0's walks
    and calls do what they did, at no cost (the benchmarks run as user
    0 and did not move: [development](development.md#permissions)).
  - The cache of names kept no modes at first, so the walk of a user
    who is checked asked the filesystem for each directory's (by its
    handle, `Fs.meta_at`, where the filesystem has one; else by the
    path), one call more for each directory, which on the filesystem in
    memory takes its lock. Since 2026-12-14 they are kept with the
    directory's entry ([storage](#storage), "A directory's permission
    bits and owner are kept with its name").
  - A relative path that cannot start at the directory it is relative
    to is walked from the root, and the directories above that one are
    searched too: stricter than Linux, which never looks at them.
  - The calls that do not walk are checked as the ones that do
    (2026-12-14): `fchdir` searches; a descriptor opened again by its
    link (`/proc/self/fd/<n>`, `/dev/fd/<n>`) is any `open` of the
    file, directory or device it is open on, by who asks now; `bind` of
    a Unix-domain socket makes its name as `mknod` does (`EADDRINUSE`,
    `EROFS`, then `EACCES`), and `connect` and `sendto` write what the
    path names before they ask whether it is a socket (unix(7), Linux's
    `unix_find_bsd`); an `open` with `O_CREAT` that finds the file made
    by another as it makes it opens that file with what any open of it
    asks.
  - What only the owner may do, and Debian's protections (2026-12-14).
    `O_NOATIME` is the owner's or `CAP_FOWNER`'s (`EPERM`, after the
    bits: open(2), Linux's `may_open`), at `open` and `F_SETFL`.
    Debian turns on `fs.protected_hardlinks` and `protected_symlinks`,
    and MyOS has them always, with no sysctl to turn them off: a hard
    link to another's file only with read and write permission on it,
    and never to a set-user-ID program or a set-group-ID one its group
    runs (`EPERM`, proc(5) and Linux's `may_linkat`, which says the
    set-ID part); a link at a path's end in a sticky directory others
    may write is followed only by its owner, or by anyone when the
    directory's owner owns it (`EACCES`, proc(5) and `may_follow_link`).
    Linux asks no capability for the second, and neither does MyOS: user
    0 is refused another's link in `/tmp` too, and its walks pay for
    it, one look at the link's directory's bits for each link at a
    path's end. A link's owner is its maker's filesystem user, given to
    the filesystem as it makes it (`Fs.symlink`), never set after.
  - `/proc/<pid>` is owned as Linux's (2026-12-14): everything of a
    process is its effective user's and group's, user 0's while it is
    not dumpable (`task_dump_owner`), with Linux's bits (files 0444,
    `comm` 0644, directories 0555, `fd` 0500), which `open` asks as any
    file's. Another process's `maps` is listed and read only by who may
    trace it (ptrace(2)'s access mode check with the filesystem IDs,
    `cred.mayTraceRead`: `EACCES`, as `mm_access`). A process's own
    `fd` is its own to list even while it is not dumpable, as Linux's
    `proc_fd_permission` allows: MyOS says it is the caller's to the
    process itself, so `stat` of one's own `fd` in that state says the
    caller's user where Linux says user 0's.
  - A FAT32 volume's owner, group and modes are its mount's options,
    as Linux's `vfat` (2026-12-14): `uid=`, `gid=`, `umask=`, `fmask=`
    and `dmask=`, and the mounter's real user and group and umask for
    what they do not give (mount(8), `fat_parse_param`); a file shows
    rwx for all under the file mask, without the write bits when it is
    read-only, a directory rwx under the directory mask. Linux's other
    `vfat` options are taken; `showexec` and `quiet` change nothing
    here. An option `vfat` does not know is `EINVAL`.
  - An interpreter, a script's or a program's, is opened as Linux's
    `open_exec`: one the caller may not run or not reach is `EACCES`,
    one that is not there `ENOENT` (execve(2)).
- **Who is at the other end of a Unix-domain socket, as Linux tells it**
  (2026-12-10; NET-19). `SO_PEERCRED` and `SO_PEERGROUPS` give the
  process, effective user and group, and supplementary groups as they
  were when the connection was made: the client's at `connect` to the
  server, the caller of `listen` as of that call to the client (a
  second `listen` says it again), the caller of `socketpair` to both
  ends. A datagram socket's `connect` takes nobody's (process 0, user
  and group -1; `ENODATA` for the groups), as on Linux, where only a
  pair has them. A socket keeps them with a reference to the groups'
  list, never a copy of it, as Linux keeps a reference to the `struct
  cred`; a client that changes its IDs afterwards does not change what
  the server reads, which is what D-Bus and polkit decide by.
  - `SCM_CREDENTIALS` is Linux's `scm_check_creds`: a sender says its
    own process, one of its real, effective and saved users and groups,
    or any of them with `CAP_SYS_ADMIN`, `CAP_SETUID`, `CAP_SETGID`; a
    process that is not there is `ESRCH`. Without it, a message carries
    the sender's process and real user and group when either end has
    `SO_PASSCRED`, and nothing
    otherwise (a reader that asks then reads process 0, user and group
    65534). A listener's `SO_PASSCRED` is its connections' from
    `connect`, so what a client sends before `accept` carries them, as
    Linux has done since 6.15.
  - A datagram carries them in its record. A stream is bytes in one
    buffer, not Linux's list of messages: where the sender changes, a
    mark is kept (sixteen unread at the most per end, about 400 bytes,
    made only when one is needed; a sender that would make a
    seventeenth waits, as for room), and a read with `SO_PASSCRED` ends
    at it, as Linux never glues two writers' messages for such a read.
    Chosen over a message list for streams, which would cost every
    write a record whether anyone asks or not.

- **Capabilities are each thread's five sets, as Linux's** (2026-12-10;
  VIEW-17). A thread has a permitted, effective, inheritable, bounding
  and ambient set, the secure bits and `no_new_privs` in its
  credentials (`cred.zig`, `Cred`: 80 bytes copied into each thread,
  where Linux shares a `struct cred` of above 150 by reference). A
  privilege is asked for by its capability (`cred.capable`, the
  effective set), never by "effective user 0": `mount`, `umount2`,
  `pivot_root` and `BLKFLSBUF` ask `CAP_SYS_ADMIN`, `chroot`
  `CAP_SYS_CHROOT`, `reboot` `CAP_SYS_BOOT`, a device node
  `CAP_MKNOD`, route netlink `CAP_NET_ADMIN`, and a port below 1024
  `CAP_NET_BIND_SERVICE` (new: any process could bind one before).
  User 0 has every capability unless it gives some up, so nothing that
  ran as user 0 before is refused now.
  - The rules are Linux's, from `security/commoncap.c` and
    `kernel/capability.c`: the `set*id` calls change the sets by
    `cap_emulate_setxuid`, `setfsuid` by the files' set (`withUids`,
    `withFsuid`); `execve` by `cap_bprm_creds_from_file` for a file
    without capabilities of its own (`exec`: user 0's program gets the
    bounding and inheritable sets, another user's its ambient set;
    `no_new_privs` keeps it from growing); `capset` by `cap_capset`;
    `prctl`'s bounding set, `PR_SET_KEEPCAPS`, secure bits (all four of
    Linux 6.1 with their locks: small enough to have whole) and ambient
    set by `cap_task_prctl`. Tested on the host against models written
    from capabilities(7), capset(2) and prctl(2), over every state of
    the five sets on two or three capabilities with the credentials
    tests' IDs, the secure bits and `no_new_privs`
    (`tests/host/cred_test.zig`); from ring 3 (`/test/caps`); and with
    Debian's `setpriv` (libcap-ng) in the `userland` scenario, whose
    `--dump`, bounding set, `--no-new-privs` and ambient capabilities
    for `nobody` say what Linux says, and through which `man-db` now
    makes its index.
  - Where Linux's words and its code part, the code is followed and the
    model says so: `KEEP_CAPS` keeps the effective set too while the
    effective user stays; the filesystem user `setresuid` sets with the
    effective one gives no file capability back (only `setfsuid` does);
    an effective group the caller is not in counts as an ID changed at
    `execve` (the ambient set cleared, started secure).
  - `capget` answers versions 1 to 3 (libcap and libcap-ng use 3) and
    another thread's sets by its ID; `/proc/<pid>/status` shows the five
    sets and `NoNewPrivs`; `/proc/sys/kernel/cap_last_cap` is 40, Linux
    6.1's last. A permitted set that grows at `execve` makes the process
    not dumpable, as `commit_creds` has it.
  - Left as tasks: capabilities kept with a file (`security.capability`,
    VIEW-21, after extended attributes on myfs, FS-72), with which
    Debian's `ping` and `getcap` come into the scenario; what Linux
    decides by a capability and MyOS otherwise yet, and LTP's
    capability cases (VIEW-22); `PR_SET_PDEATHSIG` (PROG-38;
    `PR_GET_PDEATHSIG` says none).
- **Set-user-ID and set-group-ID programs run as Linux runs them**
  (2026-12-10; VIEW-16). `execve` of a file with the set-user-ID bit
  makes its owner the effective and saved user, one with the
  set-group-ID bit and the group's execute bit its group the effective
  and saved group (Linux's `bprm_fill_uid`), and the capabilities follow
  by `cap_bprm_creds_from_file` as before (`cred.exec`): a set-user-ID
  program of user 0 has every capability the bounding set leaves, and
  takes user 0 whole with `setuid(0)`. Debian's `su` works so in the
  `userland` scenario: a user who is not user 0 becomes user 0, and
  another user, with their passwords (PAM's `pam_unix`, its
  set-group-ID `unix_chkpwd` for the check), is refused with a wrong
  one, and user 0 becomes a user and goes back with the password.
  - Where the bits count for nothing, the program runs as its caller:
    with `no_new_privs`; under a mount with `MS_NOSUID`, which is now
    kept with each mount of the machine's table (`vfs.MountFlags`) and
    said in `/proc/mounts`; for a script, whose interpreter's bits are
    the ones asked, as Linux's `bprm->file` is the interpreter by then;
    and where the process's view lists its users and groups and leaves
    out the ID the bits would give (a process never holds an ID its
    view leaves out; `viewids.zig`).
  - `AT_SECURE` is 1 when an ID changed so (the C library then ignores
    `LD_PRELOAD` and its like); the process is not dumpable, and its
    `/proc/<pid>` is user 0's, as before for any change of an effective
    ID. Who may signal it is Linux's `kill_ok_by_cred` as before: the
    caller still may, by its real user, until the program takes user 0
    whole (as `su` does), as on Linux.
  - A write, a truncation (`truncate`, `ftruncate`, `O_TRUNC`),
    `fallocate`, `sendfile` and `copy_file_range` into a file clear its
    set-user-ID bit and its set-group-ID bit (with the group's execute
    bit) first, unless the thread has `CAP_FSETID` (Linux's
    `file_remove_privs` and `should_remove_suid`); `chown` of what is
    not a directory (a file, a device node, a FIFO, a socket) clears
    them whoever makes it (`chown_common`). The owner writing its own
    file clears them too: Linux asks only for `CAP_FSETID`.
  - `chown` gives the new owner and clears the bits in one change of the
    filesystem (`vfs.Fs.set_owner` and `vfs.Ops.set_owner` take
    `clear_setid`; myfs in one `setAttr`, `/tmp` and `/dev` under their
    lock, an overlay on its copy-up's top), as Linux's `notify_change`
    with `ATTR_UID` and `ATTR_KILL_SUID` together. Owner first and bits
    after would leave a moment in which the file is the new owner's
    with the bits still set, and an `execve` then runs as the new
    owner. A copy-up keeps the image's owner and bits, which were
    already together.
  - Added 2026-12-13: `chmod` (by path, by descriptor, of a file, a
    directory and a terminal's node) by Linux's rule (`cred.chmod`):
    only the owner or a thread with `CAP_FOWNER` (`EPERM`), the
    set-group-ID bit dropped for a caller outside the file's group
    without `CAP_FSETID`. Before, anyone could set the set-user-ID bit
    of anyone's file. The rule of `chmod` and `chown` is decided by the
    object changed (`vfs.setModeChecked`, `vfs.setOwnerChecked`): its
    mode and owner are read by its handle, or by the path with no change
    of a name in the mount around the reading, and the filesystem
    refuses the change (`error.Stale`, the call walked again) if the
    name names another object by then; a directory's descriptor is
    changed with no rename of a directory beside it
    (`dirs.movesLock`). What is made in a set-group-ID directory takes
    its group, a directory its bit too, and `mkdir` keeps only `01777`
    of the mode asked (`cred.made`, Linux's `vfs_prepare_mode` and
    `inode_init_owner`). A change of the same file's mode between the
    reading and the change is VIEW-25.
  - Not there, so nothing to keep from it: `ptrace` (PROG-18, whose
    rule for a set-user-ID program comes with it), and filesystem state
    shared between processes (Linux's `LSM_UNSAFE_SHARE`: a `clone`
    with `CLONE_FS` gives a new process a copy, decided in VIEW-22).
  - Tested on the host against a model written from execve(2),
    capabilities(7) and inode(7), over every state of the IDs with the
    file's bits, owner, group and `nosuid` (`tests/host/cred_test.zig`),
    and from ring 3 (`/test/setid`): a program of another user and one
    of user 0 run by user 1000, `no_new_privs`, a `nosuid` mount of
    `/dev`, a view, scripts, and what clears the bits. (`sudo`
    in the scenario, VIEW-20, is done: below; LTP's cases for the bits
    are for the one run of LTP on my machine.)
  - Added 2026-12-14 (VIEW-24): a view narrowed or moved by another
    thread while `execve` takes the program's IDs. The view is asked
    when the program's credentials are made (`process.execCred`), and
    the program is read and built after that with no lock held; another
    thread of the process could narrow the view meanwhile, and the
    program then started with an ID the view no longer listed, or with
    the bits in a view where they count for nothing. `execve` now asks
    the view again once it has ended the other threads (`execWith`,
    `execCredStands`): only the process's own threads change its view,
    so from there the answer holds, as Linux decides the credentials
    under `cred_guard_mutex` and commits them after `de_thread`. If the
    answer changed, the program is built again with the credentials it
    gives now, since its `AT_UID`, `AT_EUID`, `AT_GID`, `AT_EGID` and
    `AT_SECURE` are on the stack the build made. I chose this over
    counting the IDs an `execve` is taking as held (a narrowing then
    refused): it costs one more look under `files_lock` per `execve`,
    holds no lock across the program's read, covers the `nosuid`
    marking the same way, and refuses no narrowing. A build again that
    fails (memory) is the caller's error with its other threads ended
    already, as an `execve` interrupted there is. Tested from ring 3:
    `/test/setid race-out` and `race-kept`, run with the narrowing put
    into the window by the test kernel (`process.force_exec_race`), and
    in `/test/setid` the same race left to the scheduler 40 times.
- **A view's list of users and groups stays, and `chown` asks it too**
  (2026-12-10; VIEW-7). With Linux's credentials and capabilities
  enforced, Linux's rule says who may give a file to whom: only a
  thread with `CAP_CHOWN` may give it to another user, an owner only to
  a group it is in (`cred.chown`). The list a view keeps
  (`viewids.zig`, `myos_ids`) still refuses what a profile needs
  refused: a server bound to its users that is user 0 inside its view
  would take any identity and give files to anyone by Linux's rule
  alone. So it stays, and asks `chown` as it asks the `set*id` calls
  and a set-user-ID program's `execve`: a user or group the view does
  not list is `EPERM`, `CAP_CHOWN` or not (the one the file has is
  not asked). A bound server cannot make files that look like another
  user's. Tested from ring 3 (`/test/viewids`). Chosen over dropping
  the list for Linux's rule alone, which leaves user 0 in a view free
  to.
- **`sudo` and D-Bus's own tests, as shipped** (2026-12-10; VIEW-20,
  NET-25). The `userland` scenario runs Debian's `sudo` and D-Bus's
  installed tests from the archive, and what they found missing was
  made as Linux has it rather than worked around in the scenario.
  - A path in a `sockaddr_un` ends at its NUL or where the address's
    length ends (Linux's `unix_mkname_bsd`). MyOS refused one without
    a NUL with `EINVAL`, and read the path again from the program's
    memory as a string; D-Bus gives its paths so, and its bus could not
    start. The path is now taken from the address as copied, never
    read twice (`Path.fromGiven`).
  - `/proc/<pid>/stat`'s `tty_nr` and `tpgid` are the controlling
    pseudo-terminal's device number and foreground group (0 and -1
    were always said). `sudo` finds its terminal by `tty_nr`
    (`get_process_ttyname`), for its log, its timestamp and the
    pseudo-terminal it runs the command on (`use_pty`). The console
    stays nobody's controlling terminal there, as `/dev/console` is never one on Linux; the scenario runs
    `sudo` on a pseudo-terminal `script` makes, as a person's terminal
    is one.
  - `sudo` needed nothing else: PAM's `pam_unix` with its set-group-ID
    `unix_chkpwd`, the audit socket refused (`EPROTONOSUPPORT`, which
    it takes as no audit), `setresuid` and `setgroups`, and its own
    pseudo-terminal for the command (`use_pty`, Debian's default).
    D-Bus's `test-dbus-daemon` passes whole (36 cases, three skipped
    by the test itself) and `test-uid-permissions` too. Left as tasks:
    a descriptor limit past 1024, which `dbus-daemon` asks and two of
    its cases skip without (PROG-39); pidfds, which GLib tries first
    (PROG-5, NET-24).
- **Every privilege asked by its capability, as Linux** (2026-12-10;
  VIEW-22). After VIEW-17, the places where MyOS decided by its own
  rule what Linux decides by a capability were gone through (every
  call the dispatcher has, against capabilities(7)'s list for each
  capability), and each is asked as Linux asks it. Before, a hard limit
  could be raised by nobody, user 0 included, and any process could
  lower its nice value or another user's.
  - Limits: a hard limit is raised with `CAP_SYS_RESOURCE`
    (`cred.mayRaiseLimit`, Linux's `do_prlimit`). `RLIMIT_MEMLOCK` (8
    MiB), `RLIMIT_NICE` and `RLIMIT_RTPRIO` (0) start as Linux's
    `INIT_RLIMITS` (they were unlimited and asked by nothing).
  - `setpriority`: another process only if the caller's effective user
    is its real or effective one (`EPERM`), a lower value only down to
    `20 - RLIMIT_NICE` (`EACCES`), both unless `CAP_SYS_NICE`
    (`cred.mayReschedule`, `cred.mayNice`; Linux's `set_one_prio`).
    getpriority(2)'s words for the first rule are not its code's;
    sched(7)'s are, and the code is followed.
  - `sched_setscheduler` with `SCHED_FIFO` or `SCHED_RR`:
    `RLIMIT_RTPRIO` or `CAP_SYS_NICE` (`cred.mayRealtime`), `EPERM`,
    then `EINVAL` for want of a real-time scheduler (MEM-10). A program
    without the privilege hears what it hears on Linux.
  - `mlock`, `mlock2`, `MAP_LOCKED` and a locked mapping grown by
    `mremap`: counted against `RLIMIT_MEMLOCK` unless `CAP_IPC_LOCK`
    (`cred.mayLock`, Linux's `do_mlock`). A region knows whether it is
    locked (`vm_regions.Region.locked`), so a page locked twice counts
    once, `munmap` takes its count with it, a child has none, and
    `/proc/<pid>/status` says `VmLck`. Chosen over a count per process,
    which `munmap`, `mremap` and `fork` would each have to keep right;
    the regions' list already has to. `mlockall` is MEM-11.
  - Raw IPv4 and packet sockets: `EPERM` without `CAP_NET_RAW`, then
    none (NET-26). `TIOCSCTTY` takes another session's terminal with 1
    and `CAP_SYS_ADMIN`, and a terminal not open for reading becomes a
    controlling one only by `TIOCSCTTY` with it (opening one for writing
    only never makes it one, whatever the capabilities, as Linux's
    `tty_open_proc_set_tty`). `sethostname` and `setdomainname` are
    there (`uts.zig`), as `mount` is: `CAP_SYS_ADMIN` and no view, the
    names being the machine's. `linkat` with `AT_EMPTY_PATH` needs
    `CAP_DAC_READ_SEARCH` (Linux 6.1). `MAP_FIXED` below 64 KiB is
    `EPERM` without `CAP_SYS_RAWIO`, as Linux's `mmap_min_addr`; with
    it still `ENOMEM`, MyOS mapping nothing there.
  - Not there, and asked when they come: setting the clock
    (`CAP_SYS_TIME`, MEM-9), `prlimit64` of another process
    (`CAP_SYS_RESOURCE`, PROG-41), the `sched_*` calls on another
    process (`CAP_SYS_NICE`, PROG-4), extended attributes (FS-72),
    namespaces (`CAP_SYS_ADMIN`, VIEW-12), `ptrace` (PROG-18). What a
    file's owner and mode decide with `CAP_DAC_OVERRIDE`,
    `CAP_DAC_READ_SEARCH`, `CAP_FOWNER` and `CAP_FSETID` comes with
    the permission checks (VIEW-9). `execve` by a process that shares
    its filesystem state (`LSM_UNSAFE_SHARE`) cannot happen, as decided
    with VIEW-16.
  - Tested on the host against models written from getrlimit(2),
    getpriority(2), sched(7) and mlock(2), over the credentials tests'
    states with the capability or without (`tests/host/cred_test.zig`),
    the locked regions against the list's own test
    (`tests/host/vm_regions_test.zig`), and from ring 3 (`/test/caps`:
    each call without its capability and with it).

- **What `stat` says of a directory, a link and a FIFO, by the handle
  the walk found** (2026-12-12; FS-52). The calls that only read were
  still asked by the path after the walk: `stat` of a directory, a link
  or a FIFO resolved the path again and asked the filesystem by it, so a
  rename of a directory above between the walk and the call made the
  call fail `ENOENT` once, where Linux acts on what the walk found. Now
  the walk's answer carries the handle (`Walked.handle`), and a
  filesystem whose directories' handles last (`Fs.dirs_last`: myfs, the
  filesystems in memory, EROFS, and of an overlay the topmost read-only
  layer's or the top's own) says what `stat` would of the directory,
  link or FIFO by that handle (`Fs.meta_at`, and the link's target by
  `Fs.link_of`), with no path walked and nothing resolved again; a rename
  of a directory's parent leaves the handle saying what it found, where
  the old path names nothing (`walk_cases.walkedMeta`). Where the handle
  does not last (FAT32, `/proc`, `/sys`, `/dev/pts`, the archive in
  memory) the path is asked, as before. Chosen over re-resolving the
  path and making the call again from its walk (which fails `ENOENT`
  once the path is gone, and walks from the root for a relative path),
  and over a generation check that would refuse the handle after a
  change: a `dirs_last` filesystem's handles name the same thing for as
  long as it is mounted, so a change of a name cannot make the handle
  another's -- it is the path that changes, not the handle. What is left
  in FS-52: the walk asking a filesystem by the directory's handle and
  the name rather than the path so far, the overlay's own handles, and
  the error of a missing path from where the walk stopped.

- **A directory is made with its mode and owner, in the one change**
  (2026-12-12; FS-52). `mkdir` made the directory and then gave it its
  mode and owner after, by its path: `vfs.setMode` with the umask taken
  off, and the owner the caller's cred. Between the making and the
  giving a rename or another change could see the directory with the
  filesystem's own mode and root's ownership, and a `dpkg` unpacking a
  tree paid for a second walk of every directory it made. Now the
  filesystem's `mkdir` is given the mode and the owner and group
  (`Fs.mkdir`), and makes the directory with them, as Linux makes an
  inode with them: myfs, the filesystems in memory and an overlay's top
  keep them, the overlay copies a directory up with its mode and owner
  in the one change, and FAT, which keeps neither, applies its mount's
  umask and owner (`myfs_cases.madeDir`). Chosen over keeping the making
  and the giving apart -- a race, and a second walk per directory -- and
  over a `mkdirAs` beside `createAs`: the mode and owner are of the
  making, so they go with it.

- **A FIFO, a socket's name and a device node are made with their mode
  and owner, in the one change** (2026-12-12; FS-52). `mknod` and the
  binding of a socket's name made the special file and then gave it its
  mode and owner after, by its path, as `mkdir` had until the entry
  above: between the making and the giving a rename or another change
  could see the special file with the filesystem's own mode and root's
  ownership. Now the filesystem's `mkfifo` is given the mode and the
  owner and group (`Fs.mkfifo`), and makes the special file with them, as
  Linux makes an inode with them: myfs, the filesystems in memory and an
  overlay's top keep them, and `/dev`'s nodes and the block devices' are
  made with theirs by `devices`; FAT and the pseudo-terminals'
  filesystem, which hold neither a FIFO nor an owner, refuse it, as
  before. `ownCreated` goes, nothing given by a path after a making.
  Chosen over keeping the making and the giving apart -- the same race
  -- and over a `mkfifoAs` beside `mkdirAs`: the mode and owner are of
  the making, so they go with it (`myfs_cases.madeNode`).

- **A name looked up by the directory's handle and the name**
  (2026-12-12; FS-52). A walk from a held directory or the working
  directory asked the filesystem for each name it did not find in the
  cache of names by the whole path so far, so a relative path cost the
  more the deeper its directory was. myfs and EROFS answer such a name
  by the directory's handle (`Fs.what_in`, #129); the filesystems in
  memory answered by the path. Now the filesystem in memory answers by
  the handle too (`ramfs.foundIn`, and `tmpfs`'s `Fs.what_in`): the
  directory found by its handle, the name found in it, no path made or
  walked. A walk from the object looks each name up by the directory's
  handle and the name on the filesystems whose directories' handles
  last (myfs, the filesystems in memory, EROFS); the path's text is
  gone by it, and is used only where a view or a mount point asks for
  it. Where the handle does not last (FAT32, `/proc`, `/sys`,
  `/dev/pts`) the path is asked, as before. Chosen over resolving the
  path again for each name -- the cost the walk from the object (#115)
  was made to take away -- and over giving the filesystem a name's
  parent entry beside it: the handle is what a change of a name is
  already given (`vfs.Name`, `Fs.root`), so a read and a change of one
  name go by the same thing (`walk_test.zig`: a walk from a held
  directory asks each name by the handle; `ramfs_test.zig`: `foundIn`).

- **The read-only calls the walk's answer answers**
  (2026-12-12; FS-52). `statfs`, the error of a missing path and
  `readlink` each resolved the path again inside the mount after the
  walk had found what they needed, asking the filesystem a second time
  for what it had just answered. Now they take the walk's answer:
  `statfs` of the filesystem the walk found the path in
  (`vfs.spaceWalked`); the error of a path that names nothing, from
  where the walk stopped -- a name on the way that is not a directory
  gives `ENOTDIR`, a name that is not there gives `ENOENT`
  (`Walked.notdir`, noted wherever the walk looks at a name, from the
  cache or the filesystem alike; `syscall.missing`); and `readlink` of
  the link the walk found, by the link's handle. The filesystems in
  memory had no `link_of`, so their links' targets were asked by the
  path; they have one now (`ramfs.linkAt`, in one turn at `tmpfs`'s
  lock, wired as `tmpfs`'s `Fs.link_of`). FAT32 has no links, so
  nothing there is answered by a handle. Chosen over resolving the
  path again for each -- a race the walk's answer takes away -- and
  over leaving the missing path's error to the filesystem: the walk is
  where the looking stopped, and it knows whether a name on the way
  was a directory. With no walk (the last try, by the path), the
  directories above are looked at, as before (`walk_test.zig`: a name
  that is not a directory is noted, and one that is not there is not;
  `ramfs_test.zig`: a link's target by its handle).

- **A removed directory's listing is `ENOENT`, as Linux's**
  (2026-12-13; FS-109). For a day `getdents64` of a directory removed
  since it was opened listed "." and ".." and nothing more, taken to be
  what Linux does. It is not: Linux's `iterate_dir` gives `ENOENT` for
  a directory that is no more (`IS_DEADDIR`), and glibc's `readdir`
  takes that for the end of the listing, which is why `ls` there prints
  nothing. The call is `ENOENT` again. Either way the filesystem is not
  asked by the path the directory had, so another directory made at
  that path is never listed for it (`dirobj.zig`: a removed working
  directory, one held, one renamed over, each `ENOENT`).

- **A call after the walk acts in the walk's directory, or is walked
  again** (2026-12-13; FS-109). Where a change of a name came in the
  mount between a walk and the call after it, the directory a name is
  made in, and the one a file is opened from by the path, were the ones
  the path named then (`dirNow`), whatever directory that was: with the
  working directory renamed and another made at its old path, a file
  made by a relative path went into the new one. Now that directory is
  taken only if it is the one the walk found (`Walked.dir`); else the
  call is `error.Stale` (`FileFound.stale` for a file asked for by the
  path), and the system call walks again, from the held directory
  wherever it is by then, the last time with no move of a directory
  beside it (`openat`, `stat`, and `mkdir`, `symlink`, `mknod` and a
  socket's `bind`: `madeTries`). Chosen over acting in the walk's
  directory by its handle whatever its path is now -- the overlay and
  the cache of names still go by the path, which would be another's --
  and over taking it as `ENOENT`, which a name that is there is not. A
  call with no walk's answer that its filesystem refuses (the overlay,
  whose directory moved under it) is made again, the moves waited for,
  and is never `ENOENT` for it; one refused every time is `EIO`
  (`walk_test.zig`: another directory put where the walk's was is
  never taken for it; the in-kernel case of `openat`'s last try).

- **The calls after the walk act on what it found, and on a directory
  that is no more** (2026-12-13; FS-109). A file opened or cut
  (`open`, `O_TRUNC`, `truncate`, and `utimensat` where its filesystem
  sets times by the node) is the file the walk found, by its handle
  where the filesystem's handles name one thing while it is mounted
  (`vfs.fileWalked`), wherever its name has gone since, as Linux acts on
  the inode its walk found; before, a change of a name in the mount had
  it asked for by the path again, and `truncate` had the VFS look at
  the name first. A file of the image is copied up only if it is what
  the walk found, which the overlay looks at under its lock
  (`vfs.prepareWrite` gives it the walk's directory and handle);
  `error.Stale` else, and the call walks again. The calls that act on a
  name (`unlink`, `rmdir`, `rename`, `link`, `chmod`, `chown`,
  `utimensat`, `truncate`) are made again when they found nothing while
  a directory moved beside them, and their last try is walked and made
  with no move of a directory beside it, as `mkdir`'s; a `rename` of a
  directory or an `rmdir` in it is announced under that lock
  (`dirs.Env.moves_mine`). Before, such a call was `ENOENT` once where
  a directory above was renamed between its walk and the change. And
  `fchmod`, `fchown` and `futimens` of a directory removed since it was
  opened change what is kept of it (`dirs.changeLast`, in every object
  of it alike: `fstat` through each says the new mode), by Linux's
  rules on its kept mode and owner; `fsync` of it syncs the filesystem
  it was in, by the mount it was opened in (`vfs.syncHeld`), as Linux's
  all return 0 there (checked on Linux 7.3, tmpfs) where these were
  `ENOENT`. Chosen over taking each such answer as the path's error: the
  object is there, and a program that holds it acts on it (`walk_test`:
  a directory above renamed, the file cut and opened where it is now,
  and a rename racing `unlinkat`, `openat` and `truncate` through a
  held directory, none of the opens refused; `overlay_test`: what the
  walk found copied up, or nothing; `dirs_test`; `dirobj.zig`).

- **A held directory is a node of a tree, told of a move by the object**
  (2026-12-13; FS-110). A directory seen through two mounts (a tree mounted
  from a directory of a volume, and the volume) followed a `rename`
  made through the other only by the path the rename was given, and
  `..` from a held directory was its path's text cut at the last slash,
  so a removed directory whose removed parent was made again went to the
  new one. Now a directory held on a filesystem whose handles of
  directories last is a node of a tree of the held directories and those
  above them (`dirs.Node`, Linux's `dentry` tree kept only as far as
  something is held), known by the filesystem's identity and its handle
  (`vfs.Fs.ident`, which a mount of a directory of it shares): a
  `rename` and an `rmdir` tell the node, and every object of it and
  below it, through whichever mount, makes its path again from the tree.
  `..` from it starts at the parent's node and handle (`vfs.Above`):
  nothing is found in a parent that was removed (`ENOENT`, as Linux's
  `d_parent`, `dirobj.zig`), and the names above it are not looked up
  again. `getcwd` and `/proc` make the path from the tree under the lock
  (`dirs.pathOf`). The object keeps a text beside the tree, rebuilt with
  each move above it, since the calls after a walk, the mount points
  and the views still go by it (FS-122). A directory moved out from
  under the mounted directory it is held through says so and is no
  path (FS-123). The tree costs a node for each directory held and each
  one above it to its mount's own (some 60 bytes and its name, in a
  table of 64 buckets), put in by `open` of a directory and `chdir` and pruned by
  `close`; a `rename` of a directory looks its handles up in the
  table, which is empty where none is held. Chosen over a table from
  handles to objects with no parents (which knows a rename but not where
  to, without asking the filesystem by a path) and over asking the
  filesystem for the parent (`..`) at each walk. An overlay keeps an
  identity of its own: a directory held through it and through its top
  are two nodes, as on Linux (`dirs_test`, `walk_test`: a rename
  through either mount followed by both).

- **The filesystems the kernel makes up keep their directories as
  objects** (2026-12-13). `/proc`, `/sys` and `/dev/pts` gave no handle
  a directory could be found by, so a directory of theirs held was its
  text, walked from the root, and the deeper it was the more a relative
  path cost. Now their handles of directories last (`Fs.dirs_last`) and
  say what the directory is: in `/proc` the process's or thread's ID and
  which of its directories (as before: they are its inode numbers), in
  `/sys` a hash of its path, found again from a table the build makes
  of `procfs.sys_tree`'s directories, and by a search through the
  listings for those the kernel adds (a disk's, an input device's, so a
  directory added later needs nothing more); `/dev/pts` has its root
  alone, and a terminal's node no handle, as its number is given again.
  A name is found by the directory's handle (`Fs.what_in`) and `stat`
  of a directory by it (`Fs.meta_at`), so a held one is a node of the
  tree of held directories, `..` from it is its parent, and a walk from
  it asks nothing above it; `/dev` (`devtmpfs.zig`) does as `/tmp`
  does. As nothing of them is kept in the cache of names, a directory
  of theirs is given the mount's id there (`vfs.dirId`: their handles
  are larger than the ids are made of), which says only that a walk
  starts at it. A process's directory held past the process's end
  finds nothing (`ENOENT`) and its listing is `ENOENT`, as Linux's
  (`vfs.heldLost`: its filesystem no longer knows the handle); it is
  never another's, as IDs are not given again here (Linux checks the
  `struct pid` it holds instead). A rename of the directory a mount
  point is in, made through another mount of its filesystem, leaves
  what is held below the mount point as it was (`walk_test`,
  `dirobj.zig`).

- **No filesystem is given a path to change** (2026-12-13). FAT32 and
  the overlay were given the path of a name (`vfs.Name.path`) and walked
  it, and the VFS, when a change of a name had begun in the mount since
  the walk, looked up the directory by the path again (`dirNow`) and
  turned the call back if another was there. Now every filesystem that
  can be changed goes by directories (`Fs.root`), and a change acts in
  the directory its walk found, wherever it is by then, as Linux acts in
  the directory its walk holds; one removed since is `ENOENT`.
  - FAT32 has no inode numbers, and a directory's first cluster, which
    a rename keeps, is another's once it is freed: so the volume numbers
    a directory itself when its handle is first asked for, from 2^39 up
    (above every place of an entry, below the 2^40 the cache of names
    makes a directory's id of), and never gives a number again while it
    is mounted. A file's handle is the place of its entry with how many
    times a file's entry there was taken away, so a file made in its
    place is another. Some 40 bytes a directory looked at, 24 a place a
    file left, from the heap; Linux's vfat makes up inode numbers the
    same way (`iunique`). A rename makes a file's entry anew, and so its
    handle: a walk's answer for the old one is `Stale`, and walked again.
  - The overlay keeps each directory a read-only layer has a part of as
    it hands out its handle: the path, which never changes (such a
    directory is never renamed, nor one above it), and the handle of
    its copy on the top once there is one, by which the top's directory
    is known as merged with no read-only layer asked again. A change in
    it goes by that path, as before; one in a directory of the top alone
    goes to the top by the directory's handle and the name, as nothing
    of a read-only layer is under it. Its taking away is noted, so its
    handle names nothing from then on. The records are freed with the
    overlay and are no more than the read-only layers' directories. A
    layer whose directories' handles do not last, or a top that finds no
    name by a directory's handle, is refused.
  - The archive in memory, indexed, has handles that last (a name's
    place in the index), so the test kernel's overlay over it is one of
    lasting handles too; one read without an index has none, and no
    overlay is made over it.
  - A filesystem with no handles (`Fs.root` 0) can no longer be changed
    by a name through the VFS: the by-path branches left for it in the
    VFS are for what is changed of a file by its node (FS-124).

- **The overlay answers a walk by the directory, and trusts what it
  keeps of a directory both layers have** (2026-12-14; FS-105). A name
  not in the cache of names was asked of the overlay by its path, and
  the overlay walked its top from the top's root for it: most of what
  the walks of an install of Debian cost
  ([development](development.md)). The overlay has `Fs.what_in` now
  (`whatAt`): a name in a directory of the top alone is the top's
  answer by that directory's handle, and one in a directory a lower
  layer has too is the top's by the handle of its copy and the lower
  layer's by the kept path. A change in such a directory goes the same
  way (`Spot.top`), and no longer looks at the directory again under
  its lock: a directory the overlay keeps (`Kept`) is never renamed,
  and is marked when it is taken away (`GONE`), so one that is kept and
  not gone is the one at its path, with nothing asked. Only with one
  lower layer, where the layer applies under every directory whose
  handle is its own; with more, a middle layer's whiteout or opaque
  directory above could hide the lowest, and the path is walked as
  before. Chosen over keeping the by-path questions warm (a memo of
  paths in the top, filled by the walk): that is a second cache of what
  the cache of names holds, and it goes cold in a tree of tens of
  thousands of names. What the by-path questions that are left cost is
  FS-146 and FS-147.
- **A name from a held directory is found by the directory's object,
  with no path made, where nothing asks for one** (2026-12-14). A walk
  from the working directory or a directory's descriptor started at the
  object already, but the call made the whole path's text first (the
  directory's, read while no directory moves, and the names after it),
  walked by it and asked the filesystem by it after. Taking the text
  away from every call at once is not a step: some 140 places in
  `syscall.zig` go by it after the walk, a mount point is found by its
  path, a view is asked about paths, inotify is told by them, and a
  directory is listed by its text. So the walk by the object is a way
  of its own beside the walk by the text, for the calls a tree walk
  makes most (`stat`, and `open` for reading, of a file or a
  directory, from a directory's descriptor), and gives up, with nothing
  changed, wherever it cannot say all there is to say; the call then
  goes by the text as before.
  - It is tried only for a call that names a directory (`dirfd` is not
    `AT_FDCWD`), which the system call sees by one compare and leaves
    for a function of its own: a `stat` or an `open` of a whole path
    from the root, the commonest call there is, runs what it ran
    before. A first form asked before every path (a word kept a CPU
    said whether the process's last path with no directory named was
    from the working directory), and a `stat` from the root was 4% to
    8% slower for it, by where the code lay more than by what was run.
    So a name given from the working directory is walked by the text
    until one walk does both (FS-122).
  - It looks each name up in the cache of names under the directory
    before it, from the held one on, and asks no filesystem: a name the
    cache has not, a link, `.`, `..`, a search permission not kept with
    the directory, a change of a name under way in the mount are the
    text's. What it finds is read by the handle (`vfs.statHeld`,
    `fileHeld`, `holdHeld`), under the same rule as the calls after a
    walk by the text: a handle of a filesystem that gives it again, or
    of a file of a read-only layer, is used only if no name changed in
    the mount since.
  - A mount point is known by its path alone, so a walk by the object
    would not see one. Each held directory keeps whether a mount lies
    below its path (`Dir.below`), with the count of directories' moves
    and the count of mounts made that the answer is good for, in one
    word, read with one load; where it is not known it is found out by
    the directory's text, read as the walk by the text reads it
    (`vfs.noteBelow`): once for an object, and again after a mount is
    made or a directory moves. The count of mounts goes up before
    a mount is shown, with its slot among those looked at from before
    that, so an answer kept under the present count has looked at every
    mount a walk could have gone into. Mounts of every table count: an
    answer may say a mount where the caller sees none, never the other
    way. A directory with a mount below (`/`, always) is walked from by
    the text; finding a mount by the directory is FS-135.
  - A process with a view goes by the text: a view is asked about
    paths. Only a filesystem that says a file's and a directory's
    metadata and a file's node by the handle is walked so (myfs and the
    overlay, the system's root with its EROFS layers); one in memory,
    FAT32 and an EROFS volume mounted by itself are not tried (FS-136).
  - A call that tries the object and then goes by the text pays for
    both, so the kernel remembers, a CPU, by the process and the
    descriptor argument, which directories not to try
    (`syscall.HeldHints`, three of them a CPU, on the line of the CPU's
    path buffer): after a try that came to nothing (a mount below, a
    filesystem that does not answer by handles) the next 64 calls from
    that directory go by the text at once; after a name the cache did
    not have or a path that is not plain names the next one, then two,
    up to 64, until a try finds its names. They
    are hints: one that is wrong costs 64 calls by the text at most.
    Without them a tree walk on FAT32 and EROFS was 8% to 10% slower
    and a first walk of a tree on myfs 5%; kept with the thread, the
    fields moved the rest of `Thread` and a `stat` was 20 ns slower.
  - A name the cache says is nothing's is `ENOENT` with no path made,
    but for `resolv.conf`, which the kernel stands in with by its whole
    path. Every other error is the walk by the text's to say.
  - The overlay's record of a read-only layer's open file (`Follow`)
    goes by the handle of the directory the file was found in and its
    name, and makes the path when the file is copied up, from what it
    keeps of that directory (`Spot`): so `Fs.node_of` is given the
    directory and the name (`vfs.Name`), not a path, and a file of a
    read-only layer is opened by its handle through the overlay with no
    text. A directory a read-only layer has a part of is never renamed,
    so the path kept before was never wrong; what is gained is that no
    filesystem is given a path to open a file by its handle.
  - Measured ([development](development.md)); counted in
    `vfs.held_walks`, which `/test/dirobj held` is checked by on myfs
    and on an overlay, one, four and eight directories deep.

- **A directory over a whiteout is made with its mode and owner**
  (2026-12-13). `mkdir` through the overlay where a lower layer's name
  was taken away made the opaque directory on the top 0755 and root's,
  whatever was asked; `Fs.mkdir_opaque` takes the mode, owner and group
  as `Fs.mkdir` does, in the same change (`overlay_test.zig`). The
  other makers over a whiteout (a file, a FIFO, a device's node) go
  through the top's own, which take the whiteout's place with what they
  are given; a link has no owner of its own anywhere yet.

- **A pidfd holds a handle of the process, not the process** (2026-12-13;
  PROG-5). `pidfd_open`, `CLONE_PIDFD`, `pidfd_send_signal` and
  `waitid(P_PIDFD)` as Linux 6.1, the version MyOS says it is: no
  `PIDFD_THREAD`, no flags to `pidfd_send_signal`, no `POLLHUP` once
  the process was collected. The descriptor holds a small handle
  (`pidfd.zig`) that the process points to and that points back at
  the process until its structure is freed, so a descriptor kept open
  keeps no process structure and is never the way to another process:
  IDs are never given twice here, and the handle goes by the structure,
  not the number. Chosen over a reference to the process itself, which
  would keep a collected process in the list that `kill` and `/proc`
  look in. GLib's watch of a child takes the pidfd and installs no
  `SIGCHLD` handler (the `userland` scenario, `glib-child-watch`).

- **The framebuffer write-combining, with Linux's PAT, and a console
  that does not read the screen** (2026-12-13). Every CPU gets Linux's
  PAT (write-back, write-combining, UC-, uncached, write-back,
  write-protect, UC-, write-through): the entries the kernel and the
  power-on table share stay as they were, and write-combining needs no
  PAT bit, so a 4 KiB and a 2 MiB page say it alike. Chosen over
  Limine's table (write-combining in entry 5), which needs the PAT bit,
  and over leaving the power-on table and redefining an upper entry
  only, which would give Linux's layout up for nothing. The
  framebuffer is mapped once, in the direct map, write-combining; a
  page with two types at once is undefined. Reading it back is then
  uncached, so the console keeps the character of each cell and scrolls
  by drawing the cells that change, as Linux's fbcon does where reads
  are slow (`SCROLL_REDRAW`); a copy of the screen in memory beside it
  (Linux's DRM fbdev emulation keeps one) was not taken: as large as
  the screen, against 64 KiB of cells. Without a PAT the framebuffer
  stays write-back (`pat.zig`); measured in
  [development](development.md#the-framebuffer-write-combining).

- **A KMS core as `simpledrm`, legacy calls first, the screen shown by
  copying** (2026-12-13). `/dev/dri/card0` is the firmware's
  framebuffer as Linux's `simpledrm` presents it, with Linux's uAPI
  (`src/kernel/drm/`). Three choices:
  - It presented itself at first as a Linux driver without atomic
    commits (`DRIVER_ATOMIC` unset), which wlroots, weston and
    `modetest` fall back from to `SETCRTC` and `PAGE_FLIP`; it is one
    with them now (the next decision). `dma-buf` export (DESK-31) is a
    task of its own; a program asking for it gets the answer a Linux
    driver without it gives.
  - The screen is never mapped into a program. A dumb buffer is
    ordinary memory (write-back, as Linux's shmem-backed dumb buffers
    are), and what a framebuffer shows is copied into the screen
    through the kernel's one write-combining mapping when it is set,
    flipped to, or said to have changed (`DIRTYFB`), as `simpledrm`'s
    shadow plane does. So no page ever has two memory types, and a
    program cannot draw on the console's screen behind DRM's back.
    The page-flip event is sent at once, as `simpledrm`, which has no
    vertical blank, sends it.
  - The console and DRM share the screen by a rule: DRM has it while a
    file is master and its CRTC shows a framebuffer, the console
    otherwise. The console keeps its text while it is off the screen
    and draws all of it again when the screen comes back (master
    dropped or closed, the framebuffer removed). Linux gives the
    screen back to fbcon only at the last close of the device; here it
    comes back as soon as nobody shows anything, which is what a
    compositor that crashed or was killed leaves. A panic or a kernel
    fault takes the screen whoever has it (`seizeConsole`) and is
    drawn over the picture.
  The node is mode 0600, owner 0, as Linux's devtmpfs makes it, and
  another user's `open` of it is `EACCES` (a check of `/test/drm`).

- **Atomic mode setting: one state, changed only by commits**
  (2026-12-14). The device is a Linux driver with atomic commits
  (`DRIVER_ATOMIC`): `DRM_CLIENT_CAP_ATOMIC`, `DRM_IOCTL_MODE_ATOMIC`,
  property blobs, `GETFB2`, and Linux 6.1's properties under Linux's
  numbers. What I chose:
  - There is one state of the plane, the CRTC and the connector
    (`kms.State`), and one way to change it: a commit (`kms.Commit`)
    that is put together on a copy, checked whole, and then put in
    place whole or not at all. The legacy calls build commits, as
    Linux's helpers for an atomic driver do (`SETCRTC`, `PAGE_FLIP`,
    `SETPLANE`, `DIRTYFB`, `SETPROPERTY`, a shown framebuffer removed),
    so a client mixing them with atomic commits sees one truth. The
    rules and their order are Linux's (`drm_atomic_uapi.c`,
    `drm_atomic.c`, `drm_atomic_helper.c`, `simpledrm`'s own checks),
    each under the name of the function it is from in `kms.zig`, and
    pure, so the host tests go through every way of having the three
    objects on or off.
  - Being such a driver changes answers the legacy calls gave before,
    and I took Linux's: the connector's `DPMS` takes any value (all but
    on is off, `drm_atomic_connector_commit_dpms` checks none), a page
    flip on a CRTC that is not active is `EINVAL`, a mode that is a
    mode but not the screen's is refused by the commit's check and not
    before it, the CRTC has a `VRR_ENABLED` property (Linux's core
    gives every CRTC one), and the objects and properties have the
    numbers Linux 6.1 gives them (properties 1 to 30, the plane 31,
    its `IN_FORMATS` blob 32, the CRTC 33, the encoder 34, the
    connector 35, framebuffers and blobs from 36, the lowest free).
  - A commit is done when the call returns, `NONBLOCK` or not: there
    is no vertical blank to wait for, and showing is a copy. So the
    event of a flip is there to read at once (as `simpledrm`'s, which
    fakes its vertical blank), and Linux's `EBUSY` for a commit made
    while an earlier one is not yet done never arises, which is what a
    client that waits for its event sees on Linux too.
  - Fences are left out: `IN_FENCE_FD` takes -1 alone and
    `OUT_FENCE_PTR` is not attached, since there are no sync files
    (DESK-33). Writeback connectors can be asked for and there are
    none, as on Linux's `simpledrm`.
  - Where the picture differs from Linux's `simpledrm`, on purpose: a
    CRTC that is not active, or a plane with none of itself on the
    screen, shows black (Linux 6.1's `simpledrm` leaves the last
    picture standing), and a plane that shows another part of a larger
    framebuffer shows that part. The connector's `DPMS` is off until
    a mode is first set.
- **A path is walked as the program gave it: one copy, `.` and `..`
  walked, a link walked on from its directory** (2026-12-14). A path was
  copied from the program, made absolute and plain into a second buffer
  (`vfs.normalize`, with the working directory's text copied twice for
  a relative one), and copied a third time by the walk, which put a
  link's target into the text and began again from the root; `..` was
  taken out of the text before anything was looked up, so `a/link/..`
  was `a` where Linux says the directory above what the link points to.
  Now (`vfs.walkGiven`, `Path.Walking.prepareGiven`):
  - The text is copied once, into the middle of the call's path buffer,
    and walked where it lies. Each name walked is put behind the path
    walked so far, which is never further on than where the name was
    read, so a path with no `.`, `..` or doubled slash moves no byte;
    the path the walk came to is plain and absolute without a pass of
    its own, and is what `getcwd`, `/proc/self/fd/<n>` and the calls
    after the walk get. A relative path's directory is copied once, to
    end just before the text. A link's target is read into the buffer's
    first third and put before the text not yet read.
  - `.` and `..` are of a directory: after a file they are `ENOTDIR`,
    after a missing name `ENOENT`, in a directory the caller may not
    search `EACCES`, as `path_resolution(7)` has it; `stat("d/.")` no
    longer answers for a `d` it could not search. `..` goes up from
    where the walk is, after a link from where the link led.
  - `..` is taken by cutting the last name off the path walked so far
    and going through the names left again (hits in the cache of
    names), not by a parent kept with the directory. The cache has no
    parent to ask, a mount point and a bind come out right by the text
    (the directory the mount is in, as Linux), and a view is asked of
    the path `..` leads to as of any other, so `..` leaves no view. A
    parent in the cache is a task for when such paths are measured
    ([todo](todo.md), FS-139).
  - A name longer than 255 bytes is `ENAMETOOLONG` only where its
    directory is there (in a missing one `ENOENT`, after a file
    `ENOTDIR`), as Linux's filesystems say it when asked; a link with an
    empty target is `ENOENT`.
  - `execve` alone wants the name the program gave, made plain but with
    no link followed (`/proc/self/exe` aside, what `argv[0]` and an
    interpreter's script are made from). That is the path the walk came
    to unless it went through a link (`Path.linked`); then, and only
    then, the text is read from the program again and made plain
    (`Path.namedAgain`). A program that changes the text between the
    two reads gets the name it wrote last, of a file the walk already
    chose and checked: nothing is decided by the second read.
  - Not for a view that moves, the files `execve` loads for a program,
    and the kernel's own calls by a path: those still make the path
    plain and walk it the old way ([todo](todo.md), FS-138).
  - The three buffers of `PATH_MAX` were never on the kernel stack:
    they are one block of 12 KiB from the heap, kept for each CPU
    between calls (`getPathBuffer`), and stay so, the middle one now
    the directory's text and the last the program's. One copy frees no
    stack. The walk's frames in a Debug build are some hundred bytes
    less than they were on the way to a filesystem (the system call's
    frame, the walk's and `next`'s: 2656 bytes from 2768), kept so by
    having what is seldom gone through in functions of its own.
  - Measured ([development](development.md), "A path copied once"): a
    `stat` 2% faster, as root and as another user, a lookup 2 to 3%.
    The copies and the pass were some 5% of a `stat`'s profile, and the
    walk of a text in place does a little more for each name (what
    comes after it, to know the last). A byte stored into the text just
    before the hashes read the words around it cost that gain and 2%
    more until the slash between two names was written only where it
    was missing; and the walker's `next` cut into functions for a
    smaller frame cost as much again, inlined or not, so only its rare
    parts are cut out.
