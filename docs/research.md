# Research notes

What I have read, what it says, and what MyOS does with it: papers and
techniques from outside, Linux's practice, and two research sessions (the
design session of 2026-11-27 and the desktop's of 2026-12-01). The
decisions that came of them are in [decisions](decisions.md), by
subject; open work is in [the roadmap](todo.md).

How an entry is written:

- It states what the source claims, then what MyOS does with it ("For
  MyOS"), and keeps the two apart.
- Numbers are the authors' own unless the entry says I measured them.
- Anything written from memory, without the source open, is marked
  *unverified*.
- "For MyOS" says what MyOS does today. Where it describes something that
  is meant and not built, it says so: it is then the target, and the work
  towards it is in the roadmap.

Status words: **adopt** (MyOS does it, or means to: the entry says
which), **read first** (to be read before designing the work it names),
**watch** (not usable yet), **not for us** (and why).

## Memory management

### CortenMM (SOSP 2025, best paper)

*Claims:* an operating system does not need a region tree beside its page
tables. CortenMM keeps only the page tables plus a little metadata per page,
behind a transactional interface with scalable locking. Formally verified.
1.2 to 26 times faster than Linux on real applications. Built in Asterinas, a
Linux-ABI kernel.

*For MyOS:* one of two opposite answers to how user memory is kept; the
next entry is the other. MyOS has neither: a list of regions per process
beside the page tables, under one lock per address space
([decisions](decisions.md#user-memory-a-list-of-regions-beside-the-page-tables-under-one-lock)).
**Read first** before that lock is made finer
([roadmap](todo.md#memory-and-scheduling)).

### Scalable Address Spaces using Concurrent Interval Skiplist (SOSP 2025)

*Claims:* keep the region structure, but make it a concurrent skiplist of
intervals that combines mapping and locking, so operations on different parts
of an address space run in parallel.

*For MyOS:* **read first**, with CortenMM. A garbage collector with many
threads faulting and calling `mprotect` and `madvise` in one address space is
exactly the load both papers target. What MyOS has is in the entry above.

### LLFree (USENIX ATC 2023)

*Claims:* a lock-free page-frame allocator built on bitmaps, with per-CPU
reservations and cheap 2 MiB frames. Up to 88% less time for concurrent 4 KiB
allocations and 98% for 2 MiB than Linux's allocator. Rust and C
implementations are public.

*For MyOS:* not taken. MyOS has per-CPU caches of free pages in front of
one bitmap, which is simpler and what Linux does
([decisions](decisions.md#free-pages-caches-for-each-cpu-in-front-of-one-bitmap));
2 MiB frames are found in that bitmap as it is. LLFree is what to read if
finding them ever shows in a benchmark.

### Per-CPU object caches: magazines, sheaves, snmalloc, mimalloc

*Claims:* the standard design for a kernel heap on several CPUs is size
classes with a per-CPU cache of free objects (Bonwick's magazines, 2001).
Linux moved its allocator to the same shape in 2025 ("sheaves"). snmalloc
returns objects freed on another CPU to their owner in lock-free batches;
mimalloc keeps separate free lists per page for local and remote frees.

*For MyOS:* **adopt**. The heap has per-CPU caches of blocks by size
class in front of its list, and the page allocator per-CPU caches of
pages (`heap.zig`, `pmm.zig`). A block freed on another CPU stays in that
CPU's cache: it is not returned to the CPU it came from.

### Broadcast TLB invalidation: AMD INVLPGB (Linux 6.15)

*Claims:* on AMD Zen 3 and later, one instruction flushes TLB entries on all
CPUs without interrupting them. 28% to 56% better on a flush-heavy benchmark.
Intel's equivalent (RAR) is not in Linux yet.

*For MyOS:* **watch**. MyOS flushes by interrupt, sent only to the CPUs
that have the address space loaded ([locking](locking.md#address-spaces-and-the-tlb)),
which is needed whatever the CPU has. INVLPGB is not used. Shootdowns
show in `madvise(MADV_DONTNEED)` with 8 threads
([roadmap](todo.md#memory-and-scheduling)).

### Operating-system primitives for garbage collectors

*Claims:* Appel and Li (1991) list what a collector wants from the kernel:
user-level fault handling, changing protection in batches, and asking which
pages were written. Azul's C4 collector wanted remapping without a TLB flush
per page. Linux has since added moving pages without copying
(`userfaultfd` move), and there is work on fault handlers that run in the
kernel (eBPF), 2.8 to 6.7 times faster than `userfaultfd`.

*For MyOS:* **not for us**. .NET's collector uses software write
barriers and plain `mmap`, `mprotect` and `madvise`. These would matter
only with private extensions for a modified runtime.

### What the .NET collector does need

- It reserves about 256 GB of address space at start. Reservations
  (`PROT_NONE`, no commit) with overcommit are a hard requirement.
- It calls `membarrier` to implement `FlushProcessWriteBuffers`, which thread
  suspension relies on.

*For MyOS:* both are there.

### Copier: asynchronous copy as an OS service (SOSP 2025)

*Claims:* data is rarely used the moment it is copied, so the kernel can copy
in the background and overlap the copy with the program's own work.

*For MyOS:* **watch**. Reads and writes of files in memory bounce
through 256-byte buffers, which costs more than what this paper removes
([roadmap](todo.md#memory-and-scheduling)).

## Concurrency and scaling

### Converos (USENIX ATC 2025)

*Claims:* model checking of a kernel's concurrency code from PlusCal
specifications, with the specification kept in step with the code. 20 bugs
(data races, deadlocks, livelocks, panics) in 12 modules of a Linux-ABI
kernel, for four person-months of work.

*For MyOS:* **adopt**, with a checker of MyOS's own in place of PlusCal
and TLC (`tools/modelcheck`, a few hundred lines of Zig, no outside
tool). The blocking protocols and the lock-free ones are modelled in
`tests/models/`, each with variants that must fail
([locking](locking.md#what-has-been-checked) has the table,
[decisions](decisions.md#testing-and-ci) the rule). Not taken from the
paper: a check that the model and the code still agree; that is by hand.

### The scalable commutativity rule (sv6, SOSP 2013)

*Claims:* whenever two operations commute (their order cannot be observed), an
implementation exists in which they do not contend. So an interface decides
how well its implementation can scale.

*For MyOS:* **adopt** as a design check: the table in
[locking](locking.md#system-calls-and-contention). The interface is Linux's and
fixed, so the rule says which calls cannot scale whatever is done (`open`
must return the lowest free descriptor) and which must (two threads faulting
on different pages).

### FlexGuard (SOSP 2025)

*Claims:* a user-space lock that asks the scheduler whether the lock's holder
was preempted, and switches from spinning to blocking when it was.

*For MyOS:* **not for us**. Kernel spinlocks run with interrupts off; the
problem is the runtime's own locks, and unmodified .NET would not use it.

## Kernel entry and scheduling

### Intel FRED

*Claims:* a new event-delivery mechanism that replaces the IDT, `swapgs`, the
interrupt stack table and `sysretq` with one entry point per privilege level
and an atomic return. It removes the class of hazards that the entry code's audit checks by
hand. In Panther Lake processors; on by default in Linux 7.1.

*For MyOS:* **watch**. MyOS enters through the IDT and `syscall`. I
could not confirm that QEMU emulates FRED without KVM, so CI could not
test a FRED entry path ([roadmap](todo.md#hardening)).

### Extended state: save at the switch, restore on the way out

*Claims:* Linux saves a thread's x87, SSE and AVX state on every switch
out but restores only on the return to user mode, and skips the restore
when the CPU still holds that thread's state. That, with XSAVEOPT or
XSAVES, is the modern form of the lazy switch. *Unverified*: written from
memory.

*For MyOS:* **adopt** in part. A switch away from a user thread saves
with XSAVEOPT where the CPU has it (`arch/x86_64/fpu.zig`), and the
state is restored at the switch in, not on the return to user mode.

### User interrupts: Skyloft (SOSP 2024), xUI (ASPLOS 2025, best paper)

*Claims:* interrupts delivered straight to ring 3 give preemption at
microsecond granularity and safepoints without signals. A study at NSDI 2025
found limited benefit unless the whole runtime is designed around them.

*For MyOS:* **not for us**. Unmodified .NET suspends threads with signals.

## Security

### Linear Address Space Separation (LASS)

*Claims:* a CR4 bit on recent Intel processors that makes any access from
ring 3 to a kernel-half address fault before the page walk starts, and makes
the kernel fault on user addresses unless RFLAGS.AC is set, as SMAP does. In
Linux 6.19, mostly off by default; corner cases fixed for 7.1. The maintainers
call it a generic defence against side channels on kernel addresses.

*For MyOS:* **adopt**, as a target: LASS is not enabled today
([Hardening](todo.md#hardening)). User access is already inside one
`stac`/`clac` section, and there is no vsyscall page and no firmware
runtime call, which are what made it hard for Linux. It would also answer
what KASLR without page-table isolation leaves open: the kernel's
addresses can be probed from ring 3 by timing (prefetch attacks;
*unverified*).

### Branch target injection: enhanced IBRS and AutoIBRS

*Claims:* on processors that have them, one MSR bit set at boot keeps
branch predictions trained in ring 3 from steering ring 0, at close to no
cost. *Unverified*: written from memory.

*For MyOS:* **adopt**, as a target: MyOS sets neither today
([Hardening](todo.md#hardening)). It would be decided from capability
bits, as the Meltdown check is.

### Pointer masking instead of `lfence` in user copies

*Claims:* Linux's 64-bit `copy_from_user` clamps the user address without a
branch instead of executing `lfence`, because the barrier was slow. An
objection about AMD processors was raised on the list and rejected by the
author; the pattern was already in `get_user`.

*For MyOS:* **adopt**. The copy routines clamp the address to 0 when it
is outside user space, with no `lfence`
(`arch/x86_64/usercopy.zig`).

## Compatibility

### Loupe (ASPLOS 2024)

*Claims:* a tool that runs a program and finds which system calls it really
needs, which can return `ENOSYS`, and which can pretend to succeed. More than
half the calls Redis makes can be stubbed or faked. Half of the applications
OSv supports need 37 calls. Tool and database are public.

*For MyOS:* **adopt**. It gives a better work order than a plain
`strace` list, which only says what is called: `tools/syscall-survey`,
and its results in [linux-programs](linux-programs.md).

### "A fork() in the road" (HotOS 2019)

*Claims:* `fork` is a poor primitive: it is slow, does not compose with
threads, and forces overcommit and copy-on-write on the kernel.

*For MyOS:* programs are started as on Linux: MyOS has `fork`,
copy-on-write, and `vfork`
([decisions](decisions.md#programs-are-started-as-on-linux)). μFork (SOSP
2025) shows what `fork` costs a kernel that was not built around it.

### Asterinas (USENIX ATC 2025)

*Claims:* a Linux-ABI kernel in Rust in which all unsafe code sits in a small
framework: 14% of the code base, against 44% to 66% in comparable kernels.

*For MyOS:* Zig has no safe and unsafe split, but the discipline carries over:
keep raw pointers and assembly in `arch/` and a few audited modules.

## Testing and verification

### Verified kernels: Atmosphere, TickTock, the Verus page table (2024 to 2025)

*Claims:* kernels and page-table code verified with Verus, at about 7.5 lines
of proof per line of code.

*For MyOS:* **not for us**. The tools are for Rust. Converos, above, is the
part that transfers.

### Fuzzing without system-call descriptions: FuzzNG (NDSS 2023)

*Claims:* reaches the coverage of syzkaller on ten Linux components with
configurations under 2% of the size of its hand-written grammars.

*For MyOS:* **read first** for a syscall fuzzer steered by coverage,
which MyOS does not have: its fuzzer of system calls runs a fixed
sequence ([testing](testing.md#fuzzing),
[roadmap](todo.md#testing-ci-and-observability)). Because the ABI is
Linux's, syzkaller's own descriptions apply to MyOS too.

### Biscuit (OSDI 2018)

*Claims:* a POSIX kernel in Go is 5% to 15% slower than C on identical
syscall, page-fault and context-switch paths.

*For MyOS:* **adopt** the method for the comparison with Linux: the same
paths, measured one by one, by `tools/bench`
([development](development.md#measured-against-linux)).

## Beyond Linux: the design session of 2026-11-27

MyOS runs unmodified Linux programs, and its system calls are Linux's.
That decides what programs see; it does not decide what is behind it.
This is the research of the session held once the first .NET programs
ran: for five areas, what Linux does, what others do and what could be
done better. Three decisions came out of it: security by design
([views, rights and the network grant](decisions.md#security-by-design-views-rights-and-the-network-grant),
with [Linux's access control as ABI and views around it](decisions.md#two-layers-linuxs-access-control-as-abi-views-around-it)),
completion I/O and a TCP of MyOS's own
([I/O as completions](decisions.md#io-as-completions),
[the network](decisions.md#the-network)), and
[a copy-on-write disk format of MyOS's own, kept replaceable](decisions.md#the-disk-is-a-copy-on-write-filesystem-of-myoss-own-kept-replaceable).
Each section ends with what MyOS does with it today, and says which
part of it is still a target.

### The ABI .NET asks for

Traces of test programs show what they call, and miss a call made only
on a path they never take (`flock`, which every `FileStream` takes).
This section is from the runtime's sources instead (`dotnet/runtime`, branch `release/10.0`:
`src/native/libs/System.Native`, `src/coreclr/pal`, `src/coreclr/gc/unix`,
`src/native/eventpipe`), so it covers what an ordinary app can reach.

**Kernel version.** .NET 10 names no minimum kernel; its floor is glibc
2.27 (RHEL 8: kernel 4.18). The runtime does parse `uname`'s release as
`major.minor` and gates features on it: `memfd_create` from 3.17,
`copy_file_range` from 5.3. MyOS says 6.1 and so is offered all of them,
and answers `ENOSYS` for what it lacks.

**What the runtime relies on.**

- The thread-suspension signal is `SIGRTMIN` (34 under glibc), sent with
  `tgkill`, and the handler takes it only if `si_pid` is the process's
  own. `tgkill` reporting the sender (queued signals) is what makes that
  hold.
- The collector decides on control groups by `statfs("/sys/fs/cgroup")`
  returning `0x63677270`, then reads `memory.max`, `memory.current`,
  `memory.stat` (`inactive_file`) and `cpu.max`.
- Every `FileStream` takes `flock(LOCK_SH or LOCK_EX | LOCK_NB)`; only
  `EWOULDBLOCK` is an error.
- Conditions wait with `FUTEX_WAIT_BITSET` and an absolute monotonic
  time; `CLOCK_MONOTONIC_COARSE`, `CLOCK_BOOTTIME`, `/proc/self/maps`
  for the main stack, `membarrier`, the alternate signal stack of each
  thread.
- Not used by .NET at all: `timerfd`, `eventfd`, `signalfd`, `io_uring`,
  `pidfd`, `statx`, `close_range`. glibc may try `clone3` and `rseq` and
  takes `ENOSYS`.

**What an ordinary app can reach** beyond that, and what happens to it on
a kernel that lacks the call:

| Area | What | Triggered by | If missing |
|---|---|---|---|
| Processes | `waitid(P_ALL, WEXITED\|WNOHANG\|WNOWAIT)`, `getrusage`, `getpriority`/`setpriority` | `Process.Start` reaping, `Process` properties | Children not reaped; exceptions |
| Files | `utimensat`/`futimens`, `symlink`, `link`, `fcntl(F_SETLK)` record locks, `fallocate`, `posix_fadvise`, `sendfile`, `copy_file_range`, `FICLONE` | `File.Copy`, `File.SetLastWriteTime`, `FileStream.Lock`, `File.CreateSymbolicLink`, preallocation | Exceptions (fallbacks for copy and advice) |
| Watching | `inotify_init1`, `inotify_add_watch` with rename cookies and `IN_Q_OVERFLOW` | `FileSystemWatcher`; ASP.NET configuration with `reloadOnChange`, on by default in the generic host | Exception at startup of a web app |
| Memory | `memfd_create` with `MFD_ALLOW_SEALING` and `F_ADD_SEALS`; `MAP_SHARED` of it (W^X double mapping, on by default); `madvise(MADV_DODUMP/DONTDUMP/DONTFORK)` | The JIT, anonymous `MemoryMappedFile` | W^X off (silently), or exceptions |
| Shared mutexes | Robust process-shared pthread mutexes in `MAP_SHARED` files under `$TMPDIR/.dotnet/shm`: shared (not private) futexes, `set_robust_list` honored, `EOWNERDEAD` | Named `Mutex`, single-instance apps | Hangs or exceptions |
| Diagnostics | A Unix socket `$TMPDIR/dotnet-diagnostic-<pid>-...-socket` (`fchmod` on the socket before `bind`), FIFOs `clr-debug-pipe-*` (`mkfifo`), `/proc/<pid>/stat` | Every startup, unless `DOTNET_EnableDiagnostics=0` | Tolerated: diagnostics off |
| Sockets | `AF_INET`/`AF_INET6`/`AF_UNIX`, epoll with `EPOLLET\|EPOLLRDHUP`, `accept4`, non-blocking `connect` then `SO_ERROR`, `SO_REUSEADDR`/`SO_REUSEPORT`, `IPV6_V6ONLY=0`, `sendmsg`/`recvmsg` with `IP_PKTINFO`, `SO_PEERCRED`, `connect(AF_UNSPEC)` | Kestrel, `HttpClient` | No networking |
| Names | glibc `getaddrinfo`: `/etc/nsswitch.conf`, `/etc/hosts`, `/etc/resolv.conf`, `/etc/gai.conf`, `libnss_*`, UDP with `sendmmsg`; `getifaddrs` over netlink (`RTM_GETLINK`, `RTM_GETADDR`) | `Dns`, `NetworkInterface` | No name lookups |
| Console | `TIOCGWINSZ`, raw mode through termios (`IEXTEN`, `IXON`, `VMIN`/`VTIME`), `SIGWINCH`, `SIGCONT` re-applying termios | `Console.ReadKey`, `Console.WindowWidth` | Not looked up |
| /proc, /sys | `/proc/self/status` (`TracerPid`), `/proc/self/statm`, `/proc/<pid>/task/<tid>/comm` (thread names), `/proc/self/mounts`, `/sys/devices/system/cpu/cpu0/cache/index*/size` (gen0 size), `/sys/devices/system/node` | `Debugger.IsAttached`, thread names, `DriveInfo`, the collector | Tolerated mostly |

The environment variables that change what the runtime asks of the
kernel (`DOTNET_EnableWriteXorExecute`, `DOTNET_GCHeapHardLimit`,
`DOTNET_EnableDiagnostics`, `DOTNET_SYSTEM_IO_DISABLEFILELOCKING`,
`DOTNET_GCgen0size`, ...) are for testing each path, not for users.

*For MyOS:* **adopt**. The rows of the table are there, and the tests'
.NET programs are real apps rather than a hello-world: `dotnet-realapp`
(the generic host with configuration reload, a `FileSystemWatcher`,
`Process.Start` of a child, `File.Copy`, a named mutex) and
`dotnet-webapi` (Kestrel) run ([linux-programs](linux-programs.md)).

### Security and the process model

**What Linux does.** Ambient authority: anything can name anything, and
a check decides. Its confinement came one layer at a time, each working
around the one before: users and setuid, capabilities(7), seccomp,
seven kinds of namespace over a decade, Landlock. seccomp sees system
call numbers and registers but not what pointers point at, so `clone3`
has to be blocked outright and glibc's move to it broke sandboxes; user
namespaces became a steady source of privilege escalations.

**What others do.**

- **Fuchsia (Zircon):** every object is reached through a handle with a
  rights mask that can only be narrowed; there is no ambient authority.
  Its Starnix layer runs unmodified Linux programs as components that
  hold only what their manifest routed to them.
- **Capsicum (FreeBSD):** after `cap_enter`, a process acts only through
  the descriptors it holds, with fine-grained rights, and `openat` below
  directories it was given. A few percent of overhead.
- **Plan 9:** each process has its own namespace (mount table), composed
  by its parent with bind and mount; `/dev`, `/proc`, `/net` are servers
  mounted into it. Containers and `chroot` fall out of it.
- **OpenBSD pledge and unveil:** a program names the kinds of calls it
  will make ("stdio rpath inet") and the paths it may see; it can only
  narrow. It needs the program's cooperation (Go cannot pledge
  reliably).
- **WASI:** directories and sockets are opened in advance by the host
  and handed in; the C library maps paths onto them.
- **Genode:** a tree of sandboxes; a parent routes services and donates
  memory to its children.
- **Android:** an identity for each app, not for each person.

**What can be better, for unmodified programs.** A process gets what its
launcher gave it, and nothing else, from the start: Linux has to
retrofit this.

1. **Views** (Plan 9's namespace): the filesystem a process sees is
   what its parent composed, which it inherits and can only narrow.
2. **Rights on descriptors** (Capsicum, Zircon): each entry of the
   descriptor table carries what may be done with it; `dup` and passing
   it to another process can only narrow it.
3. **Network as a grant**: binding, connecting and listening only with
   a network right the launcher gave, filtered by port and address.
   Denied calls fail with `EACCES`; nothing is killed.
4. **Profiles applied from outside** (pledge's vocabulary, applied at
   `execve` by the launcher): a short declaration of a view, rights and
   limits, with ready ones for ".NET app", "Go server", "command".
5. **Linux's own self-sandboxing calls** (Landlock, seccomp) mapped onto
   these, for programs that confine themselves.

**Users, as the session recommended.** No users in the kernel, the identity
being the profile, with a believable picture for programs: `getuid`
returns a stable number, `/etc/passwd` and `/etc/group` have an entry
for it (else glibc's `getpwuid` fails, a shell prints "I have no name!"
and Go's `os/user` errors), `HOME`, `USER` and `TMPDIR` are set, `stat`
reports real modes, and `chown` succeeds as a rootless container's
does.

**Pitfalls.** A deny-by-default view must still hold what every program
opens at startup (its own files, `/proc/self`, `/dev/null`,
`/dev/urandom`, `/etc` basics); denials must be clean errors, never a
`SIGSYS`; Go chooses fallbacks by the exact error number (`ENOSYS` is
not `EPERM`).

*For MyOS:* **adopt** for 1 to 4
([decisions](decisions.md#security-by-design-views-rights-and-the-network-grant)).
Views, rights on descriptors, the network grant and profiles are
there; profiles are applied by the kernel at `execve` rather than by a
launcher
([decisions](decisions.md#profiles-come-before-the-first-desktop)). Not taken: point 5 as
written, and "no users in the kernel". Linux's users, permissions,
set-user-ID programs and capabilities are there as Linux has them, with
views as a layer around them
([decisions](decisions.md#two-layers-linuxs-access-control-as-abi-views-around-it));
Landlock and seccomp are not there, and are meant as Linux has them too.

### I/O and networking

**Readiness or completion.** In the readiness model (epoll) the kernel
says "you can read now" and the program then reads: two calls for each
operation, no buffers held by the kernel. In the completion model
(io_uring, Windows' IOCP) the program hands over the operation and the
buffer and is told when it is done: batching, and copies can be
avoided. FlexSC (OSDI 2010) measured large gains from calls that do not
trap.

io_uring is also the warning: Google found about 60% of the kernel
exploits submitted to its program in 2022 used it, and turned it off on
ChromeOS, Android apps and its servers; Docker blocks it. Its
operations run in kernel worker threads that bypass the checks of the
ordinary calls, its shared memory brought complex lifetimes and
use-after-free bugs, and it grew fast.

**What can be better.** Make completion the kernel's inside: every
operation on a socket, pipe or file is a request that ends in a
callback, and a readiness change is just such an event. `epoll` and
`poll` are thin layers on top, which is what Go, .NET, nginx and libuv
call. Linux did the opposite (a synchronous core with io_uring added,
whose operations often fall back to "try, else hand to a worker").

Wait lists for each object come first: each epoll instance keeps a
ready list, each object a list of who watches it (Linux's
`ep_poll_callback`), so a packet wakes only those waiting for that
socket. `EPOLLET`, `EPOLLONESHOT`, `EPOLLEXCLUSIVE` and `EPOLLRDHUP`
exactly as Linux.

**The stack.** Research dataplanes (IX, Arrakis, mTCP, Demikernel) need
special hardware or rewritten programs; not for unmodified binaries.
Google's Snap shows a network stack in its own address space is
affordable with shared-memory queues and polling. Fuchsia's netstack3
is a user-space stack with its core separate from a POSIX "bindings"
layer, and publishes a POSIX-compatibility list. For MyOS: in the
kernel, but written as a core with bindings, so that it can move out
later.

Reuse or write: smoltcp (Rust) is clean and needs no heap but has no
SACK or timestamps and assumes one thread; lwIP (C) is mature but built
around one lock, with semantics that are not Linux's. The socket
semantics are the hard part, and no reused stack has Linux's.

**Many cores.** Affinity-Accept and Fastsocket show that accept queues
and connection tables for each core remove the contention that limits
Linux; `SO_REUSEPORT` (a listen queue for each core) as the native
model, with a plain listener sharing them inside. Locality: the
interrupt, the protocol work and the woken thread on one core.

**The device and the first test.** virtio-net over PCI (shared rings,
reusable for a virtio disk, multiqueue later) rather than e1000, whose
every register access is a VM exit. QEMU's user networking with
`hostfwd=tcp::8080-:8080` gives the guest 10.0.2.15, a gateway and a
DNS server. A packet capture (`filter-dump`) for Wireshark.

*For MyOS:* **adopt**
([I/O as completions](decisions.md#io-as-completions),
[the network](decisions.md#the-network)). The kernel's inside is
completions, with wait lists for each object and `epoll` and `poll` on
top ([locking](locking.md#requests-and-completions)); the network is
virtio-net (and e1000e) under a TCP of MyOS's own with SACK, RACK,
D-SACK, PRR and SYN cookies. `SO_REUSEPORT` is there; connection tables
and accept queues for each core are the target, not built: there is one
table under one lock ([roadmap](todo.md#networking)).

### Storage and crash consistency

**FAT32 cannot be the disk.** Linux programs, .NET among them, rely on
what FAT32 does not have: an atomic `rename` over an existing file
(every "write a temporary, then rename" save, `File.Replace`), an
`fsync` with a meaning, symbolic and hard links, modes and the execute
bit, files over 4 GiB, case-sensitive names. Programs would appear to
work and lose data in a crash. Linux does not use vfat as a root
filesystem either.

**What others do.**

- **ZFS, btrfs, bcachefs:** never overwrite what is live; write new
  blocks, then commit by replacing one root pointer; checksums kept in
  the parent detect torn writes. Recovery is "use the last valid root".
  Large: btrfs took a decade.
- **littlefs:** the model for a small team. Copy-on-write, metadata in
  pairs of blocks written as small logs, every operation including
  rename atomic across power loss, about 6000 lines. Built for tiny
  flash; its directories do not scale, so take its commit protocol, not
  its structures.
- **EROFS, SquashFS:** compressed read-only images, mountable from a
  partition or a file.
- **OSTree, Nix, ChromeOS, Silverblue, Talos:** the system read-only
  and verified, updates written to the other of two slots and switched,
  the writable state on its own partition.
- **Crash consistency** (Pillai et al., OSDI 2014): 60 crash bugs in 11
  major programs, mostly orderings the program assumed and the
  filesystem never promised, behaving differently on ext3, ext4 and
  btrfs. ALICE and BOB explore crash states.
- **"fsyncgate" (2018):** Linux reported a failed write-back once,
  marked the pages clean, and a later `fsync` said all was well;
  PostgreSQL now stops on any `fsync` failure.

**What can be better.**

1. A write-back error sticks to the file; failed pages are never
   quietly made clean.
2. Commits are whole: a transaction of the filesystem commits at once,
   so a `rename` is ordered after the writes to the file renamed, and
   "write a temporary, rename" is safe even when the program forgets
   `fsync` (what ext4 guesses at with `auto_da_alloc`).
3. `fsync` means on the medium: an NVMe flush (or FUA) before the
   commit block.
4. The promises written down on one page, and tested by replaying every
   prefix of the block writes a QEMU run recorded.
5. One page cache, keyed by file and page, shared by `read`, `write`
   and `mmap`, written back by a thread on a timer and a dirty threshold
   no larger than Linux's; the block cache is the same cache.

*For MyOS:* **adopt**
([decisions](decisions.md#the-disk-is-a-copy-on-write-filesystem-of-myoss-own-kept-replaceable),
[what a program is promised](decisions.md#what-a-program-is-promised)).
All five points are there: myfs with its tools and the crash replay
([persistence](persistence.md)), one page cache, FAT32 for exchanging
files, and the system as a read-only EROFS image with the state on its
own volume
([decisions](decisions.md#the-system-is-a-read-only-image-and-the-writable-state-is-its-own-volume)).
Updates written to the other of two partitions are the target, not
built; myfs has no snapshots ([roadmap](todo.md#storage-and-filesystems)).

### What myfs took from other filesystems

Read for myfs's format ([persistence](persistence.md#part-two-myfs-the-format-on-the-disk),
whose [sources](persistence.md#sources) list them), with what each does
and what myfs does with it:

- **ZFS** keeps the checksum of a block in the block pointer of its
  parent (`blkptr_t`), so the tree is a Merkle tree: a block cannot be
  torn, stale or misdirected without its parent noticing. myfs does the
  same for tree nodes, the free-space map and data. ZFS does not hand
  out a freed block until two transaction groups later; myfs waits until
  the commit that freed it is on the medium. Its uberblocks sit in a
  ring and the newest valid one wins, which is myfs's recovery with a
  ring of two.
- **btrfs** keeps the checksum in the node's own header and the child's
  generation in the parent's pointer. myfs keeps the checksum in the
  parent (as ZFS) and puts the generation, and the node's own block
  number, in the node's header, where the parent's checksum covers them.
  btrfs writes the tree blocks, flushes, then writes the superblocks,
  and unpins freed extents only after that: myfs's commit in the same
  order. Its single key space (an object, a type, an offset) for inodes,
  directory entries and extents in one tree is what myfs's tree is. Its
  log tree for `fsync` myfs does not have
  ([decisions](decisions.md#myfss-superblock-is-written-with-force-unit-access-not-a-log-for-fsync)).
- **bcachefs** keys directory entries by a hash of the name, with linear
  probing for collisions, and uses the hash as the `readdir` cookie; its
  default string hash is SipHash. myfs does the same, with SipHash-2-4
  keyed per volume. bcachefs also explains why a data checksum is kept
  with the pointer and not with the data: a checksum stored with the
  data cannot tell stale data.
- **littlefs** commits by writing a new copy and switching between two
  blocks by a revision count, which is how myfs's superblocks and
  free-space maps take turns. Its directories are linked lists of
  metadata pairs, which a lookup walks, so myfs takes its commit and not
  its directories.
- **APFS** checksums every object and finds the newest checkpoint at
  mount by the largest transaction id with a valid checksum, as myfs
  finds its newest superblock.
- **ext4**'s three kinds of features are myfs's, and its `EXT4_LINK_MAX`
  (65000) is myfs's limit on hard links.

### Scheduling, memory and measuring

**What the runtimes want.**

- **.NET:** the thread pool's idle workers spin, then sleep on a futex,
  and a hill-climbing controller adds or removes threads by measured
  throughput. So futex wake-up latency and fairness to spinners are
  throughput. Suspending threads for a collection sends a signal to
  each and calls `membarrier`: fast signals and a fast `membarrier`
  shorten pauses. Server GC places its heaps by `sched_getcpu`.
- **Go:** since 1.25, `GOMAXPROCS` follows the control group's
  `cpu.max`; spinning threads call `sched_yield`; preemption is
  `SIGURG` through `tgkill`; `nanotime` is on hot paths and comes from
  the vDSO, which Go parses itself even in static programs.

**What can be better.**

- **One good scheduling policy, built in.** Ready queues for each CPU
  with stealing, wake-up on the waker's CPU when that helps, and a
  one-shot TSC-deadline timer instead of the tick. Linux's sched_ext
  (6.12) lets BPF programs replace the policy, which shows the built-in
  one does not suit everyone; MyOS can choose one for its workloads
  without BPF.
- **`sched_yield` defined:** if something else can run on this CPU, run
  it; otherwise return at once; never sleep, never move the caller.
- **A vDSO**: a read-only page with the clock's base, multiplier and a
  sequence count, and a small ELF image at `AT_SYSINFO_EHDR`. glibc
  2.35 and later read the CPU number from its `rseq` area: accepting
  `rseq` and keeping `cpu_id` current gives a `sched_getcpu` without a
  system call.
- **Futex buckets** with a lock each, keyed by address space and
  address.
- **A mask of the CPUs that run each address space**: TLB shootdowns
  only to those, a cheap `membarrier`, faster signal fan-out.
- **Large pages without compaction**: a 2 MiB page on first touch of a
  large anonymous region when one is free, and never a background
  compactor (Linux's caused latency spikes for Go and .NET).
  `MADV_DONTNEED` is the path that matters (Go went back to it in
  1.16): batch its shootdowns, keep zeroed pages ready.
- **Always-on counters**, cheap enough to leave on: for each thread,
  calls made and cycles in each with a latency histogram; for each lock
  class, contended acquisitions and cycles waited; time spent ready but
  not running. In `/proc`. Tracing rings for each CPU, dumped on
  demand.

*For MyOS:* **adopt**
([decisions](decisions.md#processes-threads-and-scheduling)). There
today: a ready queue for each CPU with stealing, one-shot timers by TSC
deadline and no tick while a thread runs alone, `sched_yield` as defined
above, a vDSO for the clocks and `rseq` with the CPU number, futex
buckets with a lock each, TLB flushes and `membarrier` sent only to the
CPUs that run the address space, 2 MiB pages for anonymous memory with
no compactor, and the counters in `/proc`
([debugging](debugging.md#counters-while-it-runs)). Not there: tracing
rings, and a stock of zeroed pages.

### Measuring fairly

LEBench (SOSP 2019) found 75% of Linux's core operations got slower
from 3.0 to 4.20, mostly through mitigations and features; will-it-scale
and lmbench are the other references. For a comparison that says
something:

1. The same static programs on both kernels, on one machine; record
   Linux's version, tick rate, preemption model and configuration.
2. Linux with default mitigations and with `mitigations=off`, and
   MyOS's own mitigations listed: otherwise the system-call numbers say
   nothing.
3. Frequency fixed (performance governor, no turbo, limited C-states),
   SMT stated.
4. Under KVM, timer and IPI exits dominate futex and switch costs:
   pinned vCPUs, an idle host, the same clock source; bare metal where
   it can be had.
5. Warm-up, many runs, median and 99th percentile.

*For MyOS:* **adopt**: `tools/bench` measures so
([decisions](decisions.md#performance-is-measured-against-linux-on-the-same-machine),
[development](development.md#measured-against-linux)).

## Graphics and the desktop

**This section describes a target.** The desktop is not built: no
compositor runs on MyOS yet. It is the research of 2026-12-01 on how
MyOS should show windows, take input and use a GPU, and which
compositors and window managers it can run; what I decided from it is in
[decisions](decisions.md#the-desktop-as-decided-2026-12-01), and the
work is in the [roadmap](todo.md#desktop). What programs see is Linux's
ABI where a Linux program is meant to run unchanged; what is behind it
is MyOS's own.

What is there today, of what the entries below ask for:

- the display as a KMS device with Linux's uAPI over the firmware's
  framebuffer, as `simpledrm`, with atomic commits, the legacy calls and
  dumb buffers (`src/kernel/drm/`), and panics drawn over it
  ([decisions](decisions.md#the-display-is-a-kms-device-with-linuxs-uapi-as-simpledrm));
- evdev devices for the PS/2 keyboard and mouse, virtio-input, and USB
  keyboards and mice ([decisions](decisions.md#input-devices-are-evdev));
- pseudo-terminals (`pty.zig`);
- what the session started from: PCI with MSI-X, virtio, `memfd_create`
  and `MAP_SHARED`, descriptors passed over Unix-domain sockets, `epoll`,
  views and rights, and Debian's dynamically linked glibc programs
  running unchanged, which is what Debian's compositors, Mesa and
  terminals are.

Not there: `dma-buf` and a GPU driver of any kind; and no seat daemon or
compositor has been run on what is there.

### Own display protocols: Fuchsia, Haiku, Redox, Arcan

*Claims:* Fuchsia has its own compositor protocol (Scenic, now Flatland:
2D rectangular layers, one view tree, unforgeable `ViewRef`s) and bridges
the windows of Linux programs from Starnix into it. Haiku has its own
`app_server`, and Linux programs come over one toolkit at a time; Redox
has its own (Orbital) and was still writing a GTK3 backend for it in
2026. Arcan has a stricter threat model than Wayland's (decorations drawn
by the server, so it can show trust; clients sealed off by default), but
says its own hardening is not done, and takes Wayland programs through a
bridge.

*For MyOS:* **not for us** as the protocol. An own protocol costs a
bridge or a port for every toolkit for ever, which is the expensive part
all three show. Wayland already has what matters (a client sees only its
own surfaces and its own input, draws into buffers it shares, the
compositor only composes; X11 let any client read every key and pixel).
Recommended: Wayland as the only protocol, MyOS's own programs included;
Zig can speak it without C (`zig-wayland`; River is written in Zig). What
MyOS keeps of Arcan: a trust mark only the compositor draws
([below](#security-on-the-desktop-security-context-v1-powerboxes-a-trusted-path)).

### What an unmodified Wayland compositor asks of the system

*Claims:* wlroots (sway, labwc, River) needs DRM/KMS for scanout, KMS dumb
buffers or GBM for buffers, pixman (its CPU renderer since 0.14) or
EGL/GLES or Vulkan for rendering, evdev with libinput and xkbcommon for
input, libudev for finding devices, and libseat (mandatory since 0.14),
served by the small `seatd` daemon or by logind. `libudev-zero` is a
daemonless drop-in libudev that reads `/sys` (PipeWire and a few others
read udev's internal properties and do not work with it). Smithay (niri,
COSMIC's compositor) lists the same plus GBM and EGL. KWin and Mutter ask
for logind's D-Bus interface (elogind gives it without systemd), D-Bus and
more. Rootless Xwayland needs the Wayland compositor to be the X window
manager, so an X11 window manager (i3, Openbox) runs only in a rootful
Xwayland window or on Xorg.

*For MyOS:* **adopt**. In tiers: (1) with KMS dumb buffers, evdev,
`/sys/class/drm` and `/sys/class/input`, `seatd` and `libudev-zero`, and no
GPU: sway, labwc, River, Weston; (2) with GL (a GPU, or Mesa's CPU
renderers): niri and COSMIC too (whether they run on pixman alone is
*unverified*); (3) KDE Plasma and GNOME: a service layer of logind,
D-Bus and polkit, recommended not a goal until a program asks; (4) X11
programs under a Wayland compositor need nothing more of the kernel; X11
window managers only through rootful Xwayland or Xorg. Recommended:
unmodified compositors from Debian first, as the test that the kernel's
side is right.

### River 0.4: the window manager as a separate process (2026)

*Claims:* River split the compositor from the window manager. The
compositor renders, takes input and keeps frames perfect; a window manager
is a client of its own (`river-window-management-v1`, stable) that decides
positions, sizes, focus, key bindings, decorations and the shell, with
its changes batched into atomic updates so no frame waits on a round
trip. About ten window managers were written for it by the release.

*For MyOS:* **adopt**: the shape that fits views and rights. The
part that sees every pixel and every key stays small and trusted; the
policy, which is most of the code, is a process confined like any other
(it sees windows' metadata, not their pixels or other clients' input) and
replaceable without touching the compositor. "Which window managers can
MyOS run" then has an open answer: any written for that protocol. River
itself comes first, then a compositor of MyOS's own in Zig that speaks
the same protocol.

### The display in the kernel: DRM/KMS, simpledrm

*Claims:* Linux's DRM has a primary node (`/dev/dri/card0`) on which the
holder of DRM master sets modes with atomic commits (planes, CRTCs,
connectors; all or nothing, testable first), and render nodes for
unprivileged rendering; buffers cross processes as `dma-buf` descriptors.
The firmware framebuffer is a KMS device too: `simpledrm` replaced
`efifb` and `vesafb`, and `efidrm` (2025) adds EFI's caching types. logind
switches seats by taking DRM master away and revoking evdev descriptors
(`EVIOCREVOKE`).

*For MyOS:* **adopt**. A KMS core with Linux's uAPI (atomic, the
legacy calls libdrm still uses, dumb buffers, `dma-buf` export), drivers
under it: the firmware framebuffer first, virtio-gpu's 2D side next,
real display engines with a hardware target. Beyond Linux: the primary node and the input devices
are given to the compositor's profile by the launcher, and taking them
back is revoking a right on a descriptor, a mechanism useful beyond the
desktop (a grant withdrawn from a running process; there,
[decisions](decisions.md#rights-are-taken-back-through-the-open-file)). The kernel keeps
drawing panics over the compositor (Linux has a DRM panic handler,
*unverified* since which version).
There today: the core with atomic commits on one state and the legacy
calls as commits too
([decisions](decisions.md#atomic-mode-setting-one-state-changed-only-by-commits)),
dumb buffers, the firmware framebuffer as `simpledrm` (mapped
write-combining,
[decisions](decisions.md#linuxs-pat-the-framebuffer-write-combining-and-a-console-that-does-not-read-the-screen)),
what a framebuffer shows copied into the screen as `simpledrm`'s shadow
plane does, and panics drawn over it; PRIME (`dma-buf` export and
import of dumb buffers); virtio-gpu's 2D side, its outputs, their
modes from EDID and the hotplug event when the host changes them, each
dumb buffer a resource of the device's shown with no copy, as Linux's
driver shows it. Not there: virtio-gpu's 3D side,
and the devices given by a profile.

### Input: evdev, virtio-input

*Claims:* Linux drivers report evdev events (type, code, value) on
`/dev/input/eventN`; libinput in the compositor makes pointer motion,
gestures and keys of them. virtio-input states evdev's capability bits in
its configuration and sends evdev's own events; its tablet gives an
absolute pointer (*unverified*: from the virtio specification as
remembered, not opened).

*For MyOS:* **adopt**. There today: evdev's ABI for virtio-input, the
PS/2 keyboard and mouse, and USB keyboards and mice through xHCI and HID
([decisions](decisions.md#input-devices-are-evdev)); tests inject events
through QEMU's monitor. The target, with the profiles: only the
compositor's profile holds input devices (today the nodes are user 0's).

### GPU in QEMU: virtio-gpu with virgl, Venus and native contexts

*Claims:* Linux's virtio-gpu DRM uAPI (`virtgpu_drm.h`) is about a dozen
ioctls (parameters and capability sets, resources and blobs, transfers,
command submission, waits, contexts), plus GEM handles, `dma-buf`, sync
objects and `sync_file`. On it, unmodified Mesa gives OpenGL through
virgl, Vulkan through Venus (virglrenderer 1.0 or later, blob resources;
OpenGL through Zink on top), and DRM native contexts, where the guest runs
the real driver's user part (amdgpu, i915, msm) against its uAPI carried
over virtio (amdgpu: virglrenderer 1.1, Mesa 25 in the guest).
Collabora's 2025 review: synchronization between guest and host is where
the cost and instability still are.

*For MyOS:* **adopt**, being built: virtio-gpu's 2D side is there, and of
its 3D side virgl's contexts, 3D resources, command streams with
fences and sync files, the render node, and blob resources with
the host's memory mapped from the device's region, on which Venus
runs. The most acceleration
for the least kernel code, where MyOS runs. Before it,
Mesa's CPU renderers (llvmpipe for OpenGL 4.5, lavapipe for Vulkan),
which need nothing of the kernel and were Redox's and Haiku's first
step, make GL programs start at all. The 3D path can be tested without
a GPU: CI's QEMU is built with virglrenderer, which draws on Mesa's
llvmpipe (lavapipe for Venus). QEMU's OpenGL displays (`egl-headless`,
D-Bus) want a DRM render node even then; on a runner with no GPU it is
to come from the kernel's vgem, not yet seen there.

### Real GPUs: LinuxKPI, firmware-heavy GPUs, drivers as processes

*Claims:* FreeBSD runs Linux's amdgpu and i915 through LinuxKPI
(drm-kmod), several Linux versions behind, with instabilities still being
fixed in 2026; FreeBSD calls LinuxKPI's translation incomplete and
sometimes incorrect. NVIDIA's GPUs since Turing run firmware (GSP) holding
most of what Nouveau reverse engineered, so Linux's Rust driver Nova is
thin by design; Haiku ported NVIDIA's open kernel module and runs Mesa's
NVK on it (an alpha with games, 2025). Fuchsia's Magma makes the hardware
part of a GPU driver an ordinary process and the client part a library
talking to it over IPC. Metzger et al. (CCS 2025) moved a real low-level
GPU driver from the kernel into a user process at about 5–6 % average
overhead; kernel GPU drivers are large and bug-prone, and a render node is
reachable from every browser's GPU process (Chromium's own reports).

*For MyOS:* LinuxKPI is **not for us** (millions of lines of GPL C in a
minimal Zig core). Drivers as processes are **adopt**, as the
target for real hardware (none is built): the kernel gives a driver process a
device's MMIO and interrupts, confines its DMA with the IOMMU (VT-d or
AMD-Vi; QEMU emulates both), and forwards the device node's ioctls to it,
so Mesa still sees Linux's DRM uAPI (Linux's CUSE is the nearest thing).
The first GPU family: NVIDIA's, since Turing; how large its driver
would be, against the AMD GPU of the same machine, is
[below](#a-real-gpu-nvidias-over-its-firmware-or-amds).

### Explicit synchronization (`linux-drm-syncobj-v1`)

*Claims:* Linux moved from implicit fences on `dma-buf`s to explicit sync
objects: the Wayland protocol (wayland-protocols 1.34), Mesa 24.1's
Vulkan, Mutter, KWin, Smithay and NVIDIA's driver by 2024. Mixed cases
(a non-`dma-buf` buffer on a surface with a sync object) still trip
clients.

*For MyOS:* **adopt**, as a target with the GPU: sync objects and
`sync_file`s first; the implicit side only as far as Mesa still needs it
(`DMA_BUF_IOCTL_EXPORT_SYNC_FILE` and its import).

### Security on the desktop: security-context-v1, powerboxes, a trusted path

*Claims:* Wayland's `security-context-v1` (wayland-protocols 1.32) lets a
sandbox engine make a listening socket whose clients the compositor
knows as "engine, app id, instance", and restrict them; Flatpak uses it.
A powerbox is a file chooser outside the program that gives it only the
file the person picked (CapDesk, Polaris; Flatpak's file-chooser portal
does it through a FUSE filesystem of documents). Arcan: with client-side
decorations a window can draw anything, so trust cannot be shown inside
it.

*For MyOS:* **adopt**, as a target (not built; the profiles it builds
on are). The launcher is the sandbox engine and the profile's name the app id; the
compositor refuses what the profile does not allow (screen capture,
global grabs, virtual input, surfaces over everything). A "graphical app"
profile beside ".NET app", "Go server" and "command" holds one Wayland
connection, a render node only if the GPU is granted, and no input
devices. The powerbox without FUSE: a trusted chooser adds the chosen path
to the program's view, through a right only it holds. The compositor
draws a mark no client can draw on the chooser and on any prompt for a
right.

### Terminals: pseudo-terminals, foot, Ghostty

*Claims:* foot is Wayland-only and renders on the CPU with pixman through
its own font library (fcft over FreeType and fontconfig). Ghostty is
written in Zig; on Linux a GTK4 program (GTK 4.18 and libadwaita 1.7 since
1.4) that needs OpenGL, and since 1.4 it renders with EGL on a thread of
its own and hands frames to GTK as `dma-buf`s.

*For MyOS:* pseudo-terminals (`/dev/ptmx`, `devpts`) are needed before any
desktop (ssh, tmux, `script`, test harnesses, every terminal emulator),
and are there (`pty.zig`). The target: foot as the first graphical
terminal (no GPU needed), Ghostty once GTK4 and GL run. GL and Vulkan
clients already run on llvmpipe and lavapipe under sway with nothing
more of the kernel (they hand sway their frames in `wl_shm` memory).
Ghostty's `dma-buf`s are another matter: Ghostty opens no device for
them itself, it asks EGL to export its frames, and Mesa's CPU
renderers can make their memory a `dma-buf` only through Linux's
`udmabuf` (Debian's `libgallium` and `libvulkan_lvp.so` both open
`/dev/udmabuf`, which MyOS does not have; without it they offer no
`dma-buf` export). So under llvmpipe Ghostty's way of handing frames
to GTK needs `udmabuf`, or a way around it in Ghostty or GTK; which of
the two it is, is not known until Ghostty runs.

### What was decided

The eight answers I gave to the session's questions (the protocol, the
compositors, how GPU drivers are split, the first real GPU, KDE and
GNOME, X11, pseudo-terminals, the order) are
[the desktop, as decided 2026-12-01](decisions.md#the-desktop-as-decided-2026-12-01);
that profiles come before it is
[a later decision](decisions.md#profiles-come-before-the-first-desktop).

## Drivers as processes

### What others do: seL4, Fuchsia, MINIX 3, VFIO and uio, Redox, SUD

Read before the first driver that runs as a process: what each gives a
driver of its device (registers, interrupts, I/O ports, memory for
DMA), how the device's DMA is held to that memory, and what happens
when the driver dies.

- **seL4 and its device driver framework (sDDF).** The kernel hands a
  driver capabilities: frames of the device's registers mapped into its
  address space, and an IRQ handler whose interrupts arrive as signals
  on a notification object, acknowledged through the handler. The sDDF
  design (Trustworthy Systems, 2024) makes each driver a protection
  domain that holds only its device's registers and interrupt and talks
  to "virtualisers" through single-producer queues in shared memory
  with notifications; the driver never touches the data, only buffer
  references. IOMMU mappings, where there is an IOMMU, are the
  virtualiser's to manage, not the driver's; without one, device and
  driver are trusted not to DMA where they should not. Claimed:
  networking throughput as Linux's in-kernel drivers, at a CPU use (12%
  at one load) a factor of 1.9 or more below the other systems measured,
  Linux among them. seL4 on x86
  has IOMMU page tables as capabilities too (*unverified*, from memory).
- **Fuchsia (Zircon and its driver framework).** Drivers run in driver
  host processes, which the driver manager starts and binds to nodes by
  their properties; drivers in one host share an address space, so a
  crash takes down the host and the drivers in it. A driver gets its
  registers as a VMO, its interrupt as an interrupt object it waits on
  (`zx_interrupt_wait`) or binds to a port, where each interrupt becomes
  a packet and must be acknowledged (`zx_interrupt_ack`) before the next.
  DMA goes through a bus transaction initiator (BTI) per device:
  `zx_bti_pin` pins a VMO's pages and returns the addresses the device is
  to be told, with a pinned-memory token; unpinning revokes the device's
  access. A token closed without unpinning puts the BTI in quarantine:
  the pages stay pinned (no IOMMU) or the device's mappings are torn
  down (an IOMMU), and new pins fail until the driver has quiesced the
  device and released the quarantine, so stray DMA cannot reach memory
  that was given back.
- **MINIX 3.** Every driver is an ordinary process. What each may touch
  (I/O ports, IRQ lines, memory ranges, kernel calls) is a table filled
  from its entry in `system.conf`; interrupts arrive as notification
  messages, re-enabled by a kernel call. The reincarnation server
  watches every driver (heartbeats, exits) and replaces a failed one
  with a fresh copy from disk, or from memory for the disk's own driver;
  the server above it re-issues what was lost. DMA was confined by an
  IOMMU only later (named in the SUD paper; *unverified* in detail).
- **Linux's VFIO and iommufd.** A device is handed to user space by
  group, the unit the IOMMU can isolate: a group's file is attached to a
  container (or, newer, a device's own file to an iommufd), and the
  device's file is got from it. Each BAR and the configuration space is a
  region (`VFIO_DEVICE_GET_REGION_INFO`) read, written or mapped at an
  offset; interrupts are wired to eventfds (`VFIO_DEVICE_SET_IRQS`).
  DMA is `VFIO_IOMMU_MAP_DMA`: the process's own memory, pinned, mapped
  at an IOVA the process chooses. Memory pinned counts against
  `RLIMIT_MEMLOCK`. The device is reset when opened and given back. A
  `noiommu` mode exists, and taints the kernel.
- **Linux's uio.** `/dev/uioN`: `mmap` of map N at offset `N` pages,
  `read` of 4 bytes blocks for the next interrupt and returns the total
  count, a write of 0 or 1 masks and unmasks. Each device still needs a
  small kernel module for its interrupt (the kernel must quiet a level
  interrupt before user space runs), and nothing confines its DMA:
  `uio_pci_generic` drives only the legacy line, through the command
  register's interrupt-disable bit, and no MSI.
- **Redox.** Drivers are user-space daemons spawned by `pcid` for the
  devices they match; registers are mapped through the memory scheme
  (with the caching type named), interrupts are files of the `irq:`
  scheme read and written to acknowledge, and waited on through the
  event scheme. MSI and MSI-X were added later. No IOMMU is used, so a
  driver can make its device reach any memory.
- **SUD (Boyd-Wickizer and Zeldovich, USENIX ATC 2010).** Unmodified
  Linux drivers in untrusted processes, with three lessons: the IOMMU
  holds DMA to the driver's memory, but a device can still DMA into
  another device's registers unless PCIe access control services send
  everything through the root; legacy shared interrupt lines cannot be
  handed out, MSI (edge-triggered) can, masked while the driver is not
  ready; and without interrupt remapping a device can write an MSI of
  its choice, since a write to the interrupt address is an interrupt
  whatever the IOMMU's tables say, so SUD turns VT-d's interrupt
  remapping on. Measured: 8 to 30% more CPU for a network card's driver,
  11% for sending and 30% for receiving at full rate.

*For MyOS:* **adopt**, the least one driver needs
([decisions](decisions.md#a-device-is-handed-to-a-process-through-its-node)).
Taken: VFIO's shape (a device file per device, its regions mapped by
offset, its interrupt as something the descriptor waits on, its DMA
held by the IOMMU), with uio's `read` of a count for the interrupt
instead of an eventfd, and Fuchsia's rule that the kernel, not the
driver, says where DMA memory is on the bus. Only MSI and MSI-X, as
SUD; the device's own state is not reset yet; a killed driver's device
is stopped, freed and can be claimed again, and starting a driver again
is its starter's: for the driver programs of the initrd, the kernel's,
as a small reincarnation server
([decisions](decisions.md#the-kernel-starts-the-driver-programs-and-starts-them-again)). Not
taken: VFIO's groups and containers (one device, one domain, the IOMMU
covering it), IOVAs chosen by the driver, and seL4's virtualisers (the
kernel's network stack and block layer stay where they are). Not done
yet: interrupt remapping, access control services.

### The boundary between a network driver and its stack

Read before the e1000e became a process: how the frames cross between
a network driver in a process and the stack.

- **seL4's sDDF.** Between the driver and the virtualisers (and on to
  the clients, where the stack is) are pairs of queues in shared
  memory, "free" and "active", each of one producer and one consumer
  with a head and a tail; an entry is a buffer's offset in a data
  region and its length. The buffers are the data region's, which the
  device writes into and reads from, so nothing is copied on the way
  between the driver and the virtualiser (the receive virtualiser
  copies to each client, or a copier component does). Each side tells
  the other through a notification, and only when the other said it
  wants to be told (a flag in the queue's shared state, set before it
  waits), so a busy pair sends few. Batching is the rule: a component
  takes everything in its queues before it goes back to waiting.
- **Fuchsia's network device.** The netstack and the device driver
  share a data VMO, which the netstack owns and divides into
  buffers, and a VMO of descriptors (a buffer's offset, length, the
  frame's kind and flags); what crosses are the descriptors' 16-bit
  indices, through FIFOs (Zircon's small kernel queues, with a signal
  when they become readable), one for frames to send and one for
  buffers given to receive into, each answered by the other side
  through the same FIFOs. Zero copy, the device writing into the
  netstack's memory, pinned for it (*from memory, unverified*: the
  network device's documents were not read again for this).
- **Both** keep the stack where it was, the driver handling only
  references to buffers, and tell across the boundary once for a
  batch.

*For MyOS:* **adopt** the shape, not zero copy
([decisions](decisions.md#a-network-cards-driver-is-a-process-the-stack-across-shared-rings)):
two rings of one producer and one consumer, as sDDF's queues, in memory
the kernel makes and maps to the driver; a frame to send told of only
when the ring had been emptied, frames received told of once a batch.
Not taken: buffers passed by index (each slot holds its frame, so the
rings need no free queue), and zero copy: the kernel copies a frame
into and out of the slots, so the driver cannot change one under the
stack's checks, and the driver copies to its device's own buffers, as
its interface has it. The stack takes in what the driver told of on
the driver's own thread, not on a thread of its own.

## Wi-Fi

Read for a machine with no cable: the test machine's card is a Realtek
RTL8922AE (Wi-Fi 7, two streams, PCIe, Bluetooth on the same chip),
which Linux drives with `rtw89`. Sources: Linux's tree (rtw89, mac80211,
cfg80211, `nl80211.h`), iwd 3.8's and hostapd's sources, IEEE Std
802.11-2020; lines counted with `wc -l` on Linux's master of December
2026, sizes from its tree listing.

### How much the RTL8922AE's firmware does (rtw89)

*Claims:* `rtw89` is a soft-MAC driver: it registers with mac80211, so
the 802.11 state machine of a station (authentication, association,
deauthentication, the management frames themselves, block-ack
sessions, A-MPDU reordering, keys handed down) runs on the host, in
mac80211 and cfg80211. The firmware is large and does much below that,
by commands the driver sends it (H2C) and reports it sends back (C2H):

- **Scanning**: offloaded (`hw_scan`): the driver hands over the
  channels and probe requests, the firmware hops and reports.
- **Rate control**: the firmware's (`HAS_RATE_CONTROL`, so mac80211's
  minstrel is off); the driver sets a rate mask per station.
- **Encryption**: in hardware, keys written into a security CAM by the
  driver (CCMP, GCMP, BIP; management frame protection is offered).
- **RF calibration**: for the 8922A the driver asks the firmware for
  each step (DACK, RX DCK, IQK, DPK, TSSI) and waits; its own
  calibration file is 381 lines, against 3,000 to 4,500 for the older
  AX chips that calibrate in the driver.
- **Tables**: the baseband and radio register tables, the power
  sequences, the TX power by rate and the power limits by regulation
  come inside the firmware file (`rtw89/rtw8922a_fw*.bin`) as
  "elements", where the older chips carry them in the driver (1.8 MB
  of C for the 8852C's tables alone).
- **Power save, connection monitoring, Bluetooth coexistence**: shared
  between firmware and driver (`SUPPORTS_PS`, `CONNECTION_MONITOR`;
  `coex.c`, 14,496 lines, the driver's largest file).

What stays with the host: the PCIe DMA rings and descriptors, the
firmware download, the MAC's power-on and init, channel switching,
the H2C/C2H protocol, the TX and RX descriptors, and all of 802.11's
MLME, as mac80211 does it. No supplicant work is in the firmware:
SAE and the 4-way handshake are the supplicant's (no `SAE_OFFLOAD`, no
`4WAY_HANDSHAKE_STA_PSK` among its features).

*For MyOS:* a driver of its own for this card is a soft-MAC driver
under an 802.11 layer of MyOS's own; the firmware takes the hard radio
parts (calibration, tables, rate control, scan timing), so what the
driver must do is mostly a protocol with the firmware and the DMA
rings. Firmware: upstream `linux-firmware` has the files (`rtw89/`), under
Realtek's redistribution licence; MyOS ships them itself, not through
Debian's `firmware-realtek`.

### What iwd asks of the kernel, and wpa_supplicant

*Claims (iwd 3.8's source):* with a soft-MAC card (one that takes
`NL80211_CMD_AUTHENTICATE` and `CMD_ASSOCIATE` and has `FEATURE_SAE`),
iwd runs SAE and the 4-way handshake itself and asks the kernel only
to send and receive. The commands its sources use are those of
`nl80211` for: the wiphy and interface dumps (`GET_WIPHY` split,
`GET_INTERFACE`, `NEW_INTERFACE`, `DEL_INTERFACE`, `SET_INTERFACE`),
scanning (`TRIGGER_SCAN`, `GET_SCAN`, the `NEW_SCAN_RESULTS` and
`SCAN_ABORTED` events), joining (`AUTHENTICATE` with the SAE fields,
`ASSOCIATE` with the RSN element, `DEAUTHENTICATE`, `DISCONNECT`, and
the events of each), keys (`NEW_KEY`, `SET_KEY`, `GET_KEY`), the port
(`SET_STATION` with the authorized flag), EAPOL over `CONTROL_PORT_FRAME`
when the wiphy has `EXT_FEATURE_CONTROL_PORT_OVER_NL80211`, otherwise a
packet socket for `ETH_P_PAE`; management frames (`REGISTER_FRAME`,
`FRAME`, `FRAME_TX_STATUS`) for neighbour reports and roaming;
`GET_STATION`, `SET_CQM` and `NOTIFY_CQM` for signal; `GET_REG` and the
regulatory events; the multicast groups `config`, `scan`, `mlme` and
`regulatory`. Optional ones (`REMAIN_ON_CHANNEL`, `SET_REKEY_OFFLOAD`,
`SET_PMKSA`, `START_SCHED_SCAN`, `SET_POWER_SAVE`) it does without when
the wiphy does not offer them. `CMD_CONNECT` is its path for full-MAC
cards only.

iwd does no cryptography of its own: ell asks the kernel through
`AF_ALG` sockets (hashes and HMACs: SHA-1, SHA-256, SHA-512, MD5; AES
and CMAC; ciphers: AES-ECB and CBC, DES) and refuses to start without
them; `keyctl` (Diffie-Hellman, asymmetric keys) is needed only for WPS
and the enterprise methods. It serves over the system D-Bus
(`net.connman.iwd`) and quits when the bus goes. wpa_supplicant needs
the same `nl80211` part, does its cryptography in its own process
(OpenSSL in Debian's build), and runs without D-Bus (its control
socket and `wpa_cli`).

*For MyOS:* the kernel side either supplicant needs is generic netlink
with an `nl80211` family of the commands above, an interface type for
stations, and either the control port over `nl80211` or `AF_PACKET`
(neither exists yet). iwd needs `AF_ALG` besides, which std.crypto can
stand behind, and a system bus; wpa_supplicant needs neither. Which is
the first is the choice between those two costs: wpa_supplicant, which
asks for neither (decisions: [Wi-Fi's supplicant](decisions.md#wi-fis-supplicant-is-wpa_supplicant)).

### Testing without a radio

*Claims:* Linux's `mac80211_hwsim` is a driver of simulated radios
under mac80211: frames sent by one reach the others in the kernel, or
go out through its own generic netlink family to a program
(`wmediumd`) that models loss and distance. hostapd's and iwd's own
test suites run on it, an access point (hostapd) and a station on two
radios of one machine. QEMU has no Wi-Fi device; the real card can be
given to a guest with VFIO, or a USB adapter with USB passthrough.

*For MyOS:* **adopt** the idea: a virtual radio of MyOS's own under
the same 802.11 layer as the real driver, two of them in one machine,
one the station and one an access point, so CI tests scanning,
joining, SAE and the 4-way handshake, data and leaving without any
hardware. The access point need not be hostapd (that needs `nl80211`'s
AP side as well): a small authenticator of MyOS's own, built from the
same pure code, is enough for the station's tests; hostapd on the
radio is a later check. The parts with no radio at all are tested on
the host already (below).

### The regulatory domain

*Claims:* Linux's cfg80211 starts in the world domain ("00"), which
forbids initiating radiation (active scanning, `NO-IR`) on channels 12
to 14 and most of 5 and 6 GHz until a beacon has been heard there. The
rules per country come from wireless-regdb's `regulatory.db`, loaded
as firmware and checked against a signature built into the kernel. A
country is set by the user (`iw reg set`), hinted by the access
point's Country element (802.11d), or by the driver: rtw89 reads one
from the chip's efuse and maps countries to its own power-limit
tables, which come in the firmware file. Transmit power limits are
then the driver's and the firmware's; the channel and `NO-IR` rules are
cfg80211's.

*For MyOS:* **adopt** the same split, smallest first: the world
domain built in, scanning passively wherever it forbids probing, no
access point mode; a country from the access point's Country element
taken only as a narrowing of the world rules; wireless-regdb's
database (ISC licence) read later, checked the same way.

### Where the driver runs

*Claims:* the decision that every driver is to be a process, and the
e1000e being moved to one first. A Wi-Fi card does DMA with descriptor
rings like a wired card, takes MSI or MSI-X, and must have its
firmware loaded and its events (C2H) read. Linux's soft-MAC drivers
call into mac80211 from interrupt and work-queue context and back.

*For MyOS:* **adopt**: the driver is a process from its first line,
through the device node and VT-d as the e1000e is; there is no kernel
Wi-Fi driver to move later. The 802.11 layer above it can stay in the
kernel at first (as the network stack does), or go with the driver
into the process: the pure code below is written so either can take
it. The firmware file is read by the process, not by the kernel.

### How large a driver of MyOS's own would be, and the other ways

*Claims, counted:* the C an RTL8922AE build of `rtw89` compiles is about
125,000 lines (core, MAC, PHY, firmware, PCIe, coexistence, channel
contexts, the 8922A's own files; 3.75 MB), of which debugfs, WoWLAN,
LEDs and USB are about 9,000. Much of the rest is shared with the
older AX chips and carries both paths. Above it, mac80211 is 2.6 MB of
C and cfg80211 1.6 MB. For comparison: MediaTek's `mt76` with the
MT7925 (Wi-Fi 7) is about 1.3 MB with its shared code; Intel's
`iwlwifi` for its newest chips (the `mld` op-mode, `fw`, `pcie` and the
shared files) over 1.8 MB; `mac80211_hwsim` with `virt_wifi` 0.3 MB.

*For MyOS (an estimate, not a count):* a driver for the one chip, as a
station only, on one link (no multi-link operation), Bluetooth left to
the firmware's default, no WoWLAN and no debug interface: on the order
of 15,000 to 25,000 lines of Zig, most of it the firmware's command
formats, the MAC's init and the DMA rings, with the register
definitions taken as used. The 802.11 station layer and `nl80211` are
of the same order again. The other ways:

- **A card whose firmware does more.** Full-MAC cards with SAE and the
  4-way handshake in firmware (Broadcom's `brcmfmac`) are rare in PCs'
  M.2 slots; the cards found there (Intel, MediaTek, Realtek, Qualcomm)
  are all soft-MAC with heavy firmware. A MediaTek MT7925 would be a
  smaller driver (about a third of the bytes) but a card swap; it does
  not avoid the 802.11 layer.
- **A USB adapter.** The same drivers (`rtw89` has a USB variant of the
  8922A; `mt76` of the MT7921 and MT7925) over USB bulk transfers, which
  the xHCI driver does not do yet. It can be handed to QEMU by USB
  passthrough, simpler than VFIO, but adds the USB stack to the path.
- **Linux's driver behind a layer of Linux's kernel interfaces.**
  FreeBSD runs Linux's `iwlwifi`, `rtw88` and `rtw89` through LinuxKPI
  and a shim from mac80211 to its own net80211 (with `rtw89` behind
  `iwlwifi` in what works; *unverified*, from memory). **Not for us**:
  hundreds of thousands of lines of GPL C, a C toolchain in the build,
  and the emulation (sk_buffs, work queues, RCU, timers, mac80211's
  calls) tracking each Linux release, which is what FreeBSD's
  maintainers report as its cost.

### What exists: the parts that need no radio

*For MyOS:* built, as pure Zig with no allocation and no randomness of
its own, and tested on the host against published vectors
([architecture](architecture.md#subsystems)): the frames and
elements a station reads and sends, WPA2's key derivations and the
supplicant's 4-way and group key handshakes, SAE over P-256 by both
password-element methods, CCMP, GCMP and BIP. The AES modes, hashes,
PBKDF2 and the curve are std.crypto's; AES key wrap and 802.11's PRF
and KDF are built on them. Generic netlink and `nl80211` are there as
far as a radio's description, interfaces, scanning and frame
registrations go ([architecture](architecture.md#subsystems)), and so
is the station layer under `nl80211`'s joining commands, with a
virtual radio pair under it, against which Debian's `wpa_supplicant`
runs unmodified. What is still to do is the card's driver as a process,
with me at the machine.

## A real GPU: NVIDIA's over its firmware, or AMD's

Read before writing a driver for a real GPU. The test machine has two:
an NVIDIA GeForce RTX 5070 Ti (GB203, Blackwell, `10de:2c05`) in the
slot, and the Radeon 610M built into its Ryzen (Granite Ridge,
`1002:13c0`; RDNA2: GC 10.3.6, SDMA 5.2.6, PSP and SMU 13.0.5, DCN
3.1.5, VCN 3.1.2, as Linux's IP discovery reports them), which drives
the motherboard's outputs. Sources: Linux's tree (nova-core, nova-drm,
nouveau, amdgpu, xe, i915), Mesa's (NVK, RADV), linux-firmware, NVIDIA's
open kernel module and the Haiku port of it; lines counted with `wc -l`
on Linux's master of December 2026 (7.4-rc8) and Mesa's main (27.0
in development).

### Where Nova is

*Claims:* Nova is two drivers. nova-core binds the PCI device, boots the
GSP and gives other drivers an interface to it; nova-drm is to be the
DRM driver above it. nova-core knows every chip from Turing to Blackwell
(TU10x, GA10x, GH100, AD10x, GB10x, GB20x with GB203 among them) and
boots GSP-RM on each: on Turing to Ada through SEC2's Booter and the
VBIOS's FWSEC, on Hopper and Blackwell through the FSP (below). It has
the GSP's command queue and RPCs, the interrupt tree, the framebuffer's
sizes, the MMU's page tables (version 2 and version 3), BAR1 mappings
and a test of them run at probe. It has no channels, no graphics or copy
engine, no display: the task list in its documentation still has FIFO,
GR and CE open. nova-core is 19,223 lines of Rust; nova-drm is 327 and
offers an information ioctl, GEM objects and their sizes, under a uAPI
its header calls "not a stable uAPI ... only for testing". A boot option
queued for 7.5 lets nouveau leave GSP-capable cards to Nova, for
comparing the two. NVIDIA's people say Nova is meant to become what
NVIDIA's own driver stands on. The Blackwell series was tested on a GB202
(RTX PRO 6000) and a Turing card.

*For MyOS:* **watch**. Nova is a reference for the boot, not something
NVK runs on: Mesa has no backend for it, and no stable uAPI exists to
write one against. It is GPL-2.0, so it is read for how the hardware is
driven, not translated.

### Where NVK and nouveau are

*Claims:* NVK is a conformant Vulkan 1.4 driver from Kepler to Ada and
on consumer Blackwell (since Mesa 25.2), with OpenGL 4.6 through Zink;
for Turing and later Zink on NVK is Mesa's only OpenGL. It runs on
nouveau, Linux's C driver, which drives Blackwell GB20x through GSP-RM
570.144, the display included (since the 570 series merged in 2025;
HDMI and vblank fixes for GB20x in 7.3). NVK's kernel interface is a
backend of its own (`nvkmd`), with one implementation, nouveau's, which
uses about fifteen ioctls: `GETPARAM` (seven parameters), `CHANNEL_ALLOC`
and `_FREE`, `GEM_NEW`, `GEM_INFO`, `GEM_CPU_PREP`, `VM_INIT`, `VM_BIND`
(map, unmap, sparse, asynchronous), `EXEC`, `GET_ZCULL_INFO`, syncobjs
and timeline syncobjs, and `NVIF` for three things only: the device
object, its information, and the list of classes. The winsys and the
backend are 2,642 lines. Mesa has a drm-shim for nouveau, so NVK's
compiler and setup run with no kernel driver behind them.

*For MyOS:* **adopt**: NVIDIA's is the first real GPU, and its driver offers
nouveau's uAPI, this subset of it, so Debian's Mesa runs unchanged.
nouveau is MIT-licensed, as MyOS is.

### What the GSP does and what stays with the host

*Claims:* GSP-RM is NVIDIA's resource manager running on a RISC-V core
on the card: one image per family (`gsp-570.144.bin`, 63.6 MB, the same
file for Ampere to Blackwell), loaded from system memory through a
three-level page table of its pages. The host talks to it through two
rings in shared memory (commands and status) carrying RPCs: allocate an
object of a class, free it, a control call on it, and events back. On
Hopper and Blackwell the boot is shorter than on Turing to Ada: no SEC2,
no Booter, no FWSEC, no VBIOS parsing. The host waits for the FSP (the
card's root of trust, booting from ROM) to finish its secure boot, sends
it one Chain of Trust message over the FSP's message queue (an MCTP and
an NVDM header, then the FMC image's address, its SHA-384 hash, RSA-3K
key and signature, the FRTS region and the GSP's boot arguments), and
waits for the FMC (`fmc-570.144.bin`) to load GSP-RM and release its
lockdown; nova-core's FSP path is about 1,300 lines. Through the GSP
come: power, clocks and reclocking, the engines' secure parts, the
graphics context's golden image, channel allocation and scheduling.
What the host keeps: the VRAM allocator, the GPU's page tables (mirrored
for BAR2 to the GSP), BAR1, the interrupt tree (GIN: 16 leaves of 32 on
Hopper and later, MSI-X by subtree), doorbells, the push buffers, and
the display's methods: nouveau writes the core and window channels'
methods itself, and asks GSP-RM (`NV0073` controls) to assign SORs,
train DisplayPort links, read EDIDs and set up HDMI. nouveau's GSP code
is 16,717 lines (r535's common part 10,179, the 570 differences 3,431),
its FSP 439, its GSP-era display glue 1,769, the generic display engine
11,468 and the KMS side 13,082, every generation counted.

The FSP also offers Product Reconfiguration Control: settings ("knobs")
with a value for this boot and a persistent one kept in the card's
InfoROM. nova-core reads one (the vGPU mode).

*For MyOS:* the GSP takes most of what made Nouveau large; what is left
is a protocol with the firmware, memory management and the display's
channel. The persistent knobs are a path that writes memory outliving a
reset: the driver never sends a PRC write, and its host test shows it.

### Firmware: versions and churn

*Claims:* linux-firmware carries GSP-RM 535.113.01 and 570.144 only;
GB20x has 570.144 only (`nvidia/gb202/gsp/`, with `gb203` a link to it:
bootloader, FMC, and the GSP image shared with GA102). The RPC
structures and their meanings change from one release to the next, and
nouveau and nova-core each support one pinned version; NVIDIA's own
driver is at 621.73 while both still use 570.144. nova-core asks for
files in a new TLV container (`gsp.tlv`, `fmc.tlv`; magic `NVFW`, then
four-letter tags) that are not in linux-firmware yet. The licence is
NVIDIA's redistributable one.

*For MyOS:* one pinned version, 570.144, its structures written once in
Zig with their sizes and offsets checked at compile time against
nouveau's headers. A move to a later version is a port of what changed,
done only when a fix needs it.

### How large a driver of MyOS's own for the GB203 would be

*For MyOS (an estimate, not a count):* GB20x only, 570.144 only, one
process under the IOMMU, nouveau's uAPI subset to NVK, display through
MyOS's own KMS objects already in the kernel:

| Part | Lines of Zig |
|---|---|
| PCI, BARs, chip identity, waiting for the firmware's boot, framebuffer sizes | ~1,000 |
| Firmware files, FSP's queue, the Chain of Trust, FMC and GSP-RM boot, LibOS and log buffers | 2,000–3,000 |
| The GSP's rings, RPCs, objects and controls, events | 2,000–3,000 |
| The firmware's structures for 570.144 | 2,000–4,000 |
| VRAM allocator, MMU v3 page tables, BAR1 and BAR2, TLB invalidation | 3,000–4,000 |
| Interrupt tree, MSI-X, doorbells | ~1,000 |
| Channels, graphics and copy contexts, semaphores and fences | 2,000–3,000 |
| nouveau's uAPI for NVK, syncobjs | 2,000–3,000 |
| Display: core and window channels, heads, SOR and DP through GSP-RM, EDID, hot plug | 5,000–8,000 |
| **Total** | **20,000–30,000** |

That is the order of the Wi-Fi card's driver. What a host test can cover
without the card: the firmware files (ELF, TLV, the page table of the
image), the FSP's message framing, the GSP's rings against a fake GSP in
memory, the structures' layout, page table encodings, the interrupt
tree's decoding, the display's method streams, the uAPI against a
device that answers in memory, and that no path sends a persistent
write. What only the card shows: the boot itself, its timeouts (5 s for
the FSP on GB20x, 30 s for the firmware's boot on one Blackwell part),
and every answer of GSP-RM. QEMU has no NVIDIA device; the card is given
to a guest with VFIO while the 610M holds the host's screen. The risks:
the FSP path is the newest and least run of nova-core's (its series
went to twelve versions before it was taken); a GSP-RM that crashes
needs a reset of the card; and NVK on Blackwell is newer than on Ada.

### Haiku: NVIDIA's open kernel module ported

*Claims:* X512's driver for Haiku ports NVIDIA's open kernel module
(NVRM: its RM in C, which talks to the same GSP-RM; the repository is
about 110 MB of C, much of it generated headers) and runs NVK and Zink
on it; versions 0.0.1 and 0.0.2 in 2026, with GSP firmware for Turing
and Ampere only, no RTX 40 or 50, outside Haiku's tree.

*For MyOS:* **not for us**: it is the opposite of thin, and it does not
yet run on the card I have. NVIDIA's open module (MIT and GPL) is a
reference for the RM's classes and controls, next to nouveau.

### The other way: the Radeon 610M (RDNA2) and amdgpu

*Claims:* amdgpu drives RDNA2 with no general firmware layer like the
GSP: the host programs each IP block itself, and firmware sits inside
the blocks. For this APU: the PSP (13.0.5) is the security processor
that loads every other microcode (`psp_13_0_5_toc.bin`, `_ta.bin`), so
the driver loads the graphics engine's (`gc_10_3_6_ce`, `pfp`, `me`,
`mec`, `mec2`, `rlc`), SDMA's (`sdma_5_2_6`) and the display
microcontroller's (`dcn_3_1_5_dmcub`, which does panel self-refresh,
backlight, locks and USB4 tunnelling) through the PSP's ring. The SMU's
firmware comes with the machine's BIOS on an APU; the driver talks to it
by mailbox (`smu_v13_0_5_ppt.c`, 1,154 lines). The parts that drive this
chip: `gfx_v10_0.c` 10,245 lines (every RDNA1 and RDNA2 part),
`amdgpu_psp.c` 5,610, `amdgpu_vm.c` with `_vm_pt.c` 4,339,
`amdgpu_device.c` 6,970, `amdgpu_discovery.c` 4,171, `sdma_v5_2.c`
2,008, `gmc_v10_0.c` 1,128; the whole `amdgpu/` directory is 399,548
lines. The display (DC) is 710,061 lines for every generation, its
DCN 3.1 to 3.1.5 parts and DML about 90,000 of them; DC trains links,
computes bandwidth and watermarks and programs each pipe stage itself.
amdgpu is MIT-licensed. Documentation: register headers (MIT, generated,
5.2 million lines), the RDNA2 instruction set; no manual for the PSP,
the SMU or the display beyond the code. RADV and radeonsi are mature,
and amdgpu's uAPI as RADV uses it is about a dozen ioctls of its own
(more through libdrm_amdgpu) with over forty `AMDGPU_INFO` queries.
QEMU has no AMD GPU either, and an APU's GPU given to a guest with VFIO
is known to be harder than a card in a slot (no reset of its own, the
VBIOS from an ACPI table; *unverified*, from memory).

*For MyOS (an estimate, not a count):* a driver for this one APU: PCI and
IP discovery, the PSP's bootstrap and loading, the SMU's mailbox, the
memory hubs, GART and page tables, the interrupt ring, the graphics
engine (RLC, the gfx ring, compute queues with their descriptors, the
golden registers), SDMA, fences, contexts and amdgpu's uAPI: 20,000 to
30,000 lines of Zig without the display. The display on DCN 3.1.5 with
DisplayPort and HDMI, no DSC, no self-refresh and no variable refresh,
would be 15,000 to 30,000 more. Without it the firmware's framebuffer is
the screen (MyOS's simpledrm already shows it), in the APU's own memory
and so in reach of its copy engine, but at the mode the firmware chose.
On its side: the documentation is no better than NVIDIA's in practice,
but no firmware ABI churns under the driver (newer microcode files load
into the same code), and the card is always in the machine. Against
it: about as large without a display and much larger with one, a GPU of
two compute units, and a harder path into QEMU.

### Intel, briefly

*Claims:* Intel publishes programmer's reference manuals for its GPUs,
the most complete documentation of the three. Its current driver, xe,
is 152,225 lines, and the display code shared with i915 208,381; xe
needs the GuC firmware for scheduling, as NVIDIA's needs the GSP. There
is no Intel GPU in the test machine: one would be an Arc card in place
of the NVIDIA one (the machine's only full-length slot).

*For MyOS:* **not for us** for now: a card swap for documentation, with
a display code larger than NVIDIA's path.

### What this comes to

*For MyOS:* the choice is mine to make, and the roadmap's NVIDIA task
waits on it. Without a display, both drivers are of the same size, about
20,000 to 30,000 lines. The display tips it: under GSP-RM NVIDIA's
display is method streams plus firmware calls, while AMD's is DC's work
done by MyOS itself. NVIDIA's costs are one pinned firmware, a boot
path younger than the rest of Nova, and the need to show that no
persistent knob is written. AMD's are DC, the weaker GPU and the harder
way into a guest. Nova is not an alternative in either case: NVK does
not run on it.

## Not looked at

- EuroSys 2026: the list of accepted papers could not be loaded.
- Only abstracts and summaries were read, not full papers.

## Sources

Linux practice:

- [x86/uaccess: Avoid barrier_nospec() in copy_from_user()](https://lists.ozlabs.org/pipermail/linuxppc-dev/2024-October/277350.html)
- [LWN: LASS merged for 6.19](https://lwn.net/Articles/1048869/), [pull request](https://lkml.iu.edu/2512.0/01584.html), [Phoronix: LASS for 7.1](https://www.phoronix.com/news/Intel-LASS-Linux-7.1)
- [AMD broadcast TLB invalidation](https://lkml.rescloud.iu.edu/2502.3/04729.html), [LWN](https://lwn.net/Articles/1008298/)
- [Phoronix: FRED on by default in Linux 7.1](https://phoronix.com/news/linux-7.1-enabled-intel-fred)
- [LWN: SLUB sheaves](https://lwn.net/Articles/1010667)
- [LWN: userfaultfd move](https://lwn.net/Articles/952319/)
- [Custom page fault handling with eBPF, LPC 2026](https://lpc.events/event/20/contributions/2434/)
- [dotnet/coreclr #20949: membarrier](https://www.github.com/dotnet/coreclr/pull/20949), [dotnet/runtime #85556: 256 GB reservation](https://github.com/dotnet/runtime/issues/85556)

Papers:

- [CortenMM, SOSP 2025](https://zhou-diyu.github.io/files/cortenmm-sosp25.pdf)
- [Scalable Address Spaces using Concurrent Interval Skiplist, SOSP 2025](https://travis1829.github.io/assets/pdf/interval-vm.pdf)
- [LLFree, USENIX ATC 2023](https://usenix.org/conference/atc23/presentation/wrenger), [code](https://github.com/luhsra/llfree-rs)
- [snmalloc](https://www.microsoft.com/en-us/research/uploads/prod/2020/04/snmalloc.pdf), [mimalloc](https://www.microsoft.com/en-us/research/publication/mimalloc-free-list-sharding-in-action)
- [Appel and Li, Virtual Memory Primitives for User Programs, 1991](https://www.cs.princeton.edu/~appel/papers/vmpup.pdf)
- [Copier, SOSP 2025](https://ipads.se.sjtu.edu.cn/_media/pub/sosp25-copier-preprint.pdf)
- [Converos, USENIX ATC 2025](https://www.usenix.org/conference/atc25/presentation/tang)
- [A Revised and Verified Proof of the Scalable Commutativity Rule](https://arxiv.org/pdf/1809.09550)
- [FlexGuard, SOSP 2025](https://github.com/vlaforet/flexguard)
- [Skyloft, SOSP 2024](https://madsys.cs.tsinghua.edu.cn/publication/skyloft-a-general-high-efficient-scheduling-framework-in-user-space/), [xUI, ASPLOS 2025](https://mktrm.github.io/files/xui-asplos25.pdf), [limits of user interrupts, NSDI 2025](https://www.usenix.org/conference/nsdi25/presentation/guo)
- [Loupe, ASPLOS 2024](https://arxiv.org/pdf/2309.15996), [code](https://github.com/unikraft/loupe)
- [A fork() in the road, HotOS 2019](https://www.bu.edu/rhcollab/files/2019/04/fork-in-the-road.pdf), [μFork, SOSP 2025](https://arxiv.org/pdf/2509.09439)
- [Asterinas, USENIX ATC 2025](https://arxiv.org/pdf/2506.03876)
- [Atmosphere, SOSP 2025](https://mars-research.github.io/doc/2025-sosp-atmo.pdf)
- [FuzzNG, NDSS 2023](https://research.redhat.com/?p=243910)
- [Biscuit, OSDI 2018](https://www.usenix.org/conference/osdi18/presentation/cutler)

Wi-Fi:

- [rtw89 in Linux's tree](https://github.com/torvalds/linux/tree/master/drivers/net/wireless/realtek/rtw89) (`core.c`, `mac80211.c`, `fw.h`, `phy.c`, `rtw8922a.c`, `regd.c`), [mac80211](https://github.com/torvalds/linux/tree/master/net/mac80211), [cfg80211](https://github.com/torvalds/linux/tree/master/net/wireless), [nl80211.h](https://github.com/torvalds/linux/blob/master/include/uapi/linux/nl80211.h), [mac80211_hwsim](https://github.com/torvalds/linux/tree/master/drivers/net/wireless/virtual), [mt76](https://github.com/torvalds/linux/tree/master/drivers/net/wireless/mediatek/mt76), [iwlwifi](https://github.com/torvalds/linux/tree/master/drivers/net/wireless/intel/iwlwifi)
- iwd 3.8 as Debian ships it ([sources](https://sources.debian.org/src/iwd/3.8-2/): `README`, `src/main.c`, `src/wiphy.c`, `src/netdev.c`, `src/scan.c`, `src/manager.c`, `src/frame-xchg.c`, `src/station.c`)
- hostapd's test vectors ([w1.fi](https://w1.fi/cgit/hostap/): `wlantest/test_vectors.c`, `src/crypto/crypto_module_tests.c`, `src/common/common_module_tests.c`) and its `src/common/sae.c`, `ccmp.c`, `gcmp.c` for the details of SAE's and the ciphers' encodings
- IEEE Std 802.11-2020: clauses 9 (frames), 12.4 (SAE), 12.5 (CCMP, GCMP), 12.7 (keys and the handshakes), Annex J (test vectors), as quoted by the sources above; RFC 3394 (AES key wrap)
- FreeBSD's LinuxKPI 802.11 support, from memory (*unverified*)

A real GPU:

- Linux's tree: [nova-core](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/gpu/nova-core) (`gpu.rs`, `fsp.rs`, `gsp/`, `mm/`, `irq/`, `firmware.rs`, `gsp/hal.rs`), [nova-drm](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/gpu/drm/nova) and [nova_drm.h](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/include/uapi/drm/nova_drm.h), nova-core's documentation ([FSP and secure boot](https://docs.kernel.org/gpu/nova/core/fsp.html), [task list](https://docs.kernel.org/gpu/nova/core/todo.html), `interrupts.rst`, `tlv.rst`), [nouveau](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/gpu/drm/nouveau) (`nvkm/subdev/gsp/rm/`, `nvkm/subdev/fsp/`, `nvkm/engine/device/base.c`, `dispnv50/`) and [nouveau_drm.h](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/include/uapi/drm/nouveau_drm.h), [amdgpu](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/gpu/drm/amd) (`amdgpu/`, `display/`, `pm/swsmu/smu13/`), [xe](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/gpu/drm/xe), [i915](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/gpu/drm/i915)
- The Hopper and Blackwell series for nova-core: [v9 on LWN](https://lwn.net/Articles/1064784/), [v12](https://patchew.org/linux/20260602032111.224790-1-jhubbard@nvidia.com/); nouveau's GB20x support: [the patch](https://lists.freedesktop.org/archives/nouveau/2025-May/047485.html)
- Mesa's tree: [NVK](https://gitlab.freedesktop.org/mesa/mesa/-/tree/main/src/nouveau) (`vulkan/nvkmd/`, `winsys/`, `drm-shim/`), [RADV](https://gitlab.freedesktop.org/mesa/mesa/-/tree/main/src/amd/vulkan); [NVK's documentation](https://docs.mesa3d.org/drivers/nvk.html), [Mesa 25.2 and Blackwell](https://collabora.com/news-and-blog/news-and-events/mesa-25.2-brings-new-hardware-support-for-nouveau-users.html)
- [linux-firmware](https://gitlab.com/kernel-firmware/linux-firmware) (`WHENCE`, `nvidia/`, `amdgpu/`)
- [NVIDIA's open kernel module](https://github.com/NVIDIA/open-gpu-kernel-modules), [Haiku's port of it](https://github.com/X547/nvidia-haiku), [its thread](https://discuss.haiku-os.org/t/haiku-nvidia-porting-nvidia-driver-for-turing-gpus/16520)
- Phoronix on Nova in 7.4 and 7.5 and at LPC 2026, from search results (the pages refused to load)
- The test machine's `lspci -nnk`, its amdgpu IP discovery in sysfs and its kernel log

Drivers as processes:

- [seL4 device driver framework design](https://trustworthy.systems/projects/drivers/sddf-design.pdf)
- [Fuchsia driver framework](https://fuchsia.dev/fuchsia-src/concepts/drivers/driver_framework), [bus transaction initiators](https://fuchsia.dev/fuchsia-src/reference/kernel_objects/bus_transaction_initiator), [interrupts](https://fuchsia.dev/fuchsia-src/reference/kernel_objects/interrupts)
- [MINIX 3: failure resilience, EuroSys 2006](https://minix3.org/docs/jorrit-herder/eurosys-aw06-abstract.pdf), [;login: 2010](https://download.vusec.net/papers/login-2010.pdf)
- [VFIO](https://docs.kernel.org/driver-api/vfio.html), [iommufd](https://docs.kernel.org/userspace-api/iommufd.html), [uio](https://docs.kernel.org/driver-api/uio-howto.html)
- [Redox drivers](https://www.github.com/redox-os/drivers)
- [SUD, USENIX ATC 2010](https://pdos.csail.mit.edu/papers/sud:usenix10.pdf)
- Intel VT-d specification and QEMU's `intel-iommu` and `edu` devices, from memory (*unverified*) and checked by running them under QEMU 11.1
- AMD's IOMMU specification (48882) as Linux's `amd_iommu` driver reads it, from memory (*unverified*), and QEMU 11.1's `amd-iommu` (`hw/i386/amd_iommu.c`), read and run: it translates only with `dma-remap=on`, writes every event's address as 0 (`amdvi_encode_event`'s shift by 64) and a page fault's access in the flags' low bits instead of RW (`amdvi_page_fault`)

Graphics and the desktop:

- [Fuchsia Flatland](https://fuchsia.googlesource.com/fuchsia/+/main/docs/concepts/ui/scenic/flatland/index.md), [ViewRefs](https://fuchsia.dev/docs/development/graphics/scenic/concepts/view_ref), [Redox graphics](https://doc.redox-os.org/book/ch04-09-graphics-windowing.html), [Redox, June 2026](https://phoronix.com/news/Redox-OS-June-2026), [Arcan engine security](https://www.github.com/letoram/arcan/wiki/Engine-Security), [Arcan and Wayland](https://www.github.com/letoram/arcan/wiki/wayland), [Project Zero on SwiftShader](https://projectzero.google/2018/10/heap-feng-shader-exploiting-swiftshader.html)
- [River's window management](https://isaacfreund.com/blog/river-window-management/), [FOSDEM 2026](https://fosdem.org/schedule/event/GR8BFE-separating_the_wayland_compositor_and_window_manager), [River 0.4](https://linuxiac.com/river-0-4-wayland-compositor-debuts-pluggable-window-managers/), [The Register](https://www.theregister.com/2026/02/11/river_wayland_with_wms/)
- [wlroots (BLFS)](https://www.linuxfromscratch.org/blfs/view/svn/x/wlroots.html), [Smithay](https://github.com/Smithay/smithay), [niri](https://github.com/niri-wm/niri/wiki/Getting-Started), [libudev-zero](https://www.github.com/illiliti/libudev-zero), [sway with seatd](https://www.github.com/swaywm/sway/wiki/Running-Sway-with-seatd,-elogind-or-systemd%E2%80%90logind), [Gentoo: hard dependencies on systemd](https://wiki.gentoo.org/wiki/Hard_dependencies_on_systemd), [kwin_wayland and logind](https://blog.martin-graesslin.com/blog/2016/07/why-does-kwin_wayland-not-start/), [Xwayland(1)](https://man.archlinux.org/man/Xwayland.1.txt), [Wayland: X11 support](https://wayland.freedesktop.org/docs/html/ch05.html)
- [DRM uAPI](https://docs.kernel.org/7.1/_sources/gpu/drm-uapi.rst.txt), [Fedora: simpledrm](https://fedoraproject.org/wiki/Changes/ReplaceFbdevDrivers), [efidrm](https://patchwork.kernel.org/project/dri-devel/cover/20250319083021.6472-1-tzimmermann@suse.de/mbox)
- [QEMU virtio-gpu](https://www.qemu.org/docs/master/system/devices/virtio/virtio-gpu.html), [virtgpu_drm.h](https://sources.debian.org/src/mesa/25.3.3-1/include/drm-uapi/virtgpu_drm.h), [Mesa Venus](https://docs.mesa3d.org/drivers/venus.html), [Mesa virgl](https://docs.mesa3d.org/drivers/virgl/), [Collabora 2025](https://www.collabora.com/news-and-blog/blog/2025/01/15/the-state-of-gfx-virtualization-using-virglrenderer/)
- [FreeBSD drm-kmod](https://github.com/freebsd/drm-kmod), [LinuxKPI](https://wiki.freebsd.org/LinuxKPI), [FreeBSD DRM, 2026](https://www.freebsd.org/status/report-2026-04-2026-06/drm-drivers/), [Nova](https://rust-for-linux.com/nova-gpu-driver), [Haiku's NVIDIA port](https://discuss.haiku-os.org/t/haiku-nvidia-porting-nvidia-driver-for-turing-gpus/16520), [OSNews](https://www.osnews.com/story/144097/haiku-gets-accelerated-nvidia-graphics-driver/), [Magma design](https://fuchsia.dev/fuchsia-src/concepts/graphics/magma/design), [RFC-0198](https://fuchsia.googlesource.com/fuchsia/+/main/docs/contribute/governance/rfcs/0198_magma_api_design.md), [Deprivileging low-level GPU drivers, CCS 2025](https://www.cl.cam.ac.uk/research/security/ctsrd/pdfs/202510-ccs-gpu-driver-compartments.pdf), [Chromium WebGPU report](https://chromium.googlesource.com/chromium/src/+/main/docs/security/research/graphics/webgpu_technical_report.md)
- [linux-drm-syncobj-v1](https://wayland.app/protocols/linux-drm-syncobj-v1), [Mesa 24.1](https://phoronix.com/news/Mesa-24.1-Vulkan-Wayland-Exp)
- [security-context-v1](https://wayland.app/protocols/security-context-v1), [Flatpak's support](https://Phoronix.com/news/Flatpak-Wayland-Security-Ctx), [Flatpak portals](https://github.com/flatpak/flatpak/wiki/Portals), [powerboxes, 2005](https://lists.gnome.org/archives/gtk-devel-list/2005-November/msg00108.html)
- [foot](https://github.com/DanteAlighierin/foot/blob/master/INSTALL.md), [fcft](https://codeberg.org/twilligon/fcft), [Ghostty on Linux](https://ghostty.org/docs/linux), [Ghostty 1.4](https://www.omgubuntu.co.uk/2026/10/ghostty-1-4-released)

The design session of 2026-11-27, by its sections:

- The ABI .NET asks for: dotnet/runtime `release/10.0`: `src/native/libs/System.Native/pal_io.c`, `pal_process.c`, `pal_signal.c`, `pal_networking.c`, `pal_console.c`, `pal_time.c`; `src/coreclr/pal/src/exception/signal.cpp`, `thread/thread.cpp`, `synchobj/mutex.cpp`, `init/pal.cpp`; `src/coreclr/gc/unix/gcenv.unix.cpp`, `cgroup.cpp`; `src/native/minipal/Unix/doublemapping.cpp`; `src/native/eventpipe/ds-ipc-pal-socket.c`; dotnet/core `release-notes/10.0/supported-os.md`.
- Security and the process model: Fuchsia rights and Starnix (fuchsia.dev/fuchsia-src/concepts/starnix); seL4 whitepaper (sel4.systems); Capsicum, USENIX Security 2010; OpenBSD pledge(2), unveil(2); Go issues 31927, 60322, 38599; Linux Landlock documentation (docs.kernel.org/userspace-api/landlock.html); LWN 738694, 673597; Plan 9 "The Use of Name Spaces" (9p.io/sys/doc/names.html); Genode Foundations; Android application sandbox (source.android.com).
- I/O and networking: FlexSC, OSDI 2010; Google security blog, "Learnings from kCTF VRP's 42 Linux kernel exploits" (2023); Docker seccomp profile; IX and Arrakis, OSDI 2014; mTCP, NSDI 2014; Demikernel, SOSP 2021; Snap, SOSP 2019; Fuchsia netstack3 and its POSIX_COMPATIBILITY.md; smoltcp; packetdrill; Affinity-Accept, EuroSys 2012; Fastsocket, ASPLOS 2016; MegaPipe, OSDI 2012; virtio 1.2 specification, section 5.1; QEMU networking documentation.
- Storage: OpenZFS documentation; bcachefs architecture; F2FS and NILFS documentation; littlefs DESIGN.md; EROFS and SquashFS documentation; OSTree, Nix; ChromeOS disk format, Fedora Silverblue, Talos architecture; Pillai et al., "All File Systems Are Not Created Equal", OSDI 2014 (ALICE); Dan Luu on file consistency and fsyncgate; LWN 752063; PostgreSQL wiki, Fsync Errors.
- Scheduling, memory and measuring: EEVDF and sched_ext documentation (docs.kernel.org/scheduler); scheduler activations, SOSP 1991; dotnet/runtime PR 123921 and issue 51935; Go blog, container-aware GOMAXPROCS; vdso(7), time_namespaces(7); Go `runtime/vdso_linux_amd64.go`; Red Hat on rseq in glibc; Go issue 42894 (MADV_FREE); PAGEMAP_SCAN; Linux lock statistics documentation; LEBench (Ren et al., SOSP 2019); will-it-scale; lmbench.

Lists searched: [SOSP 2025](https://sigops.org/s/conferences/sosp/2025/accepted.html), [OSDI 2025](https://www.usenix.org/conference/osdi25/technical-sessions), [USENIX ATC 2025](https://www.usenix.org/conference/atc25/technical-sessions), ASPLOS 2026, HotOS 2025.
