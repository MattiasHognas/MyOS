# Research notes

What we have read, what it says, and what it means for MyOS. Two kinds of
entries: findings from reviews of our own code, and papers or techniques from
outside. Each entry says where it applies in [the roadmap](todo.md) and what
we decided to do with it.

Rules for this file:

- An entry states what the source claims, then what it means for MyOS. Keep
  the two apart.
- Numbers are the authors' own unless the entry says we measured them.
- Mark anything written from memory, without the source open, as *unverified*.
- When an entry becomes a task, name the task in [the roadmap](todo.md).
  When a task is done or dropped, say so here, without milestone
  numbers: the roadmap is by area and keeps open work only.

Status words: **adopt** (there is a task for it), **read first** (read it
before designing the work it names), **watch** (not usable yet), **not for
us** (and why).

## Code review, 2026-11-23

A read-through of all of `src/` at commit `a546b13`. Nothing was built or
measured: every finding comes from reading the code. No exploitable hole was
found in the code as it stands.

### Fix now

All done, each with a test. The table
describes the code as it was reviewed.

| Finding | Where | Why it matters |
| --- | --- | --- |
| The idle thread is in the round-robin queue. On its turn it halts until the next interrupt, even when other threads are ready. | `idle` in `src/main.zig` | With one CPU-bound program, about 10 ms halted per 60 ms: roughly a sixth of the CPU. |
| A wake-up that arrives between `yield` returning and `sti; hlt` in `idle` waits for the next tick. | `src/main.zig` | Up to 10 ms of added latency for the woken thread. |
| Kernel mappings do not set the global bit, and CR4.PGE is not set. | `src/arch/x86_64/vmm.zig` | Every CR3 load throws away the kernel's TLB entries too. |
| Kernel threads load `kernel_root`. | `switchToNext` in `src/kernel/thread.zig` | Every blocking syscall goes user, idle, user: two CR3 loads and two full TLB flushes. Every address space maps the kernel half, so a kernel thread can keep the previous one loaded. |
| The page allocator scans its bitmap a bit at a time. | `src/kernel/page_bitmap.zig` | `u64` words and `@ctz` make the scan up to 64 times faster for a few lines. |
| `user_copy` starts with `lfence`. | `src/arch/x86_64/usercopy.zig` | It serializes every copy. Linux replaced the barrier in 64-bit `copy_from_user` with branch-free masking of the address in late 2024, for speed. We already have the `cmp`/`sbb` idiom in `nospec.index`. |
| `.got` and `.data.rel.ro` stay writable after the bootloader has applied relocations. | `linker.ld`, `vmm.init` | They hold function pointers (the heap's allocator table, for one). Read-only after boot costs nothing. |
| The direct map of physical memory maps the kernel's text and read-only data writable. | `vmm.init` | A stray or attacker-controlled kernel write can change kernel code through the alias, although the image itself is mapped read-only. |
| Machine checks have no emergency stack. | `istFor` in `src/arch/x86_64/idt.zig` | One that arrives in the first instructions of `syscall_entry` runs on the user's stack pointer. It is fatal either way; with SMAP it becomes a double fault. |
| The syscall handler is called through a writable function pointer in every build. | `src/arch/x86_64/syscall.zig` | Only tests replace it. A direct call in the normal kernel removes an indirect branch per syscall and a target for an overwrite. |

### Fix before the work that makes it a bug

All three were dealt with in time: `isr_paranoid` saves the GS
base and loads the CPU's own from ring 0, whatever it finds
(`src/arch/x86_64/idt.zig`); an `lfence` follows the conditional `swapgs`;
`vmm.unmap` flushes every CPU that has the address space before it frees
anything. The table describes the code as it was reviewed.

| Finding | Before | Detail |
| --- | --- | --- |
| `isr_paranoid` takes a GS base with the top bit set to be the kernel's. | Programs could set their GS base (FSGSBASE) | Once a program can run `wrgsbase` it can load a kernel-looking value, and an NMI or debug exception would then skip `swapgs` and run on the user's GS base. Linux saves the GS base and loads the kernel's own unconditionally on these paths. |
| The conditional `swapgs` in `isr_common` can be skipped speculatively (CVE-2019-1125). | `current` came from GS | Harmless while interrupt handlers do not read through GS. Once `current` comes from GS it needs an `lfence` on both branches. *Unverified*: written from memory. |
| `vmm.unmap` frees empty page tables and returns the page before `invlpg`. | A second CPU ran | With several CPUs, another CPU can still walk a freed table or use a stale entry. Tables and pages may only be freed after every CPU has flushed. |

### Design notes for later work

- **Scheduler.** A woken thread goes to the tail of the queue and waits
  for the running thread's slice to end: up to 50 ms. Futex-heavy programs
  such as the .NET runtime need wake-up preemption or a shorter path. Done:
  a woken thread preempts a busy CPU, and queues are per CPU.
- **Extended state.** Linux saves on every switch out but restores only
  on the return to user mode, and skips the restore when the CPU still holds
  that thread's state. That, with XSAVEOPT or XSAVES, is the modern form of
  the lazy switch. *Unverified*: written from memory. Done in part:
  a switch saves with XSAVEOPT where the CPU has it; the restore is not
  deferred to the return to user mode.
- **Framebuffer.** Write-combining through the PAT is the usual setting
  for a framebuffer (Linux maps `efifb` and `simpledrm` so). Done:
  the direct map has it so, with Linux's PAT, and the console redraws
  cells instead of reading the screen back, as Linux's fbcon does where
  reads are slow. Under KVM writing gained nothing measurable and reading
  back cost 220 times as much ([development](development.md#the-framebuffer-write-combining));
  what it gains on a real machine, where the firmware's MTRRs made the
  framebuffer uncached before, is HW-15.
- **Speculation.** KASLR without page-table isolation can be probed from
  ring 3 by timing (prefetch attacks). *Unverified*. See LASS below, and
  the roadmap's Hardening tasks.

## Memory management

### CortenMM (SOSP 2025, best paper)

*Claims:* an operating system does not need a region tree beside its page
tables. CortenMM keeps only the page tables plus a little metadata per page,
behind a transactional interface with scalable locking. Formally verified.
1.2 to 26 times faster than Linux on real applications. Built in Asterinas, a
Linux-ABI kernel.

*For MyOS:* **read first**, before the user virtual-memory regions were
built. It is one of two opposite answers to that question; the next entry is the other. Done: MyOS chose a list of
regions per process beside the page tables, under one lock per address
space ([decisions](decisions.md)); a lock per region or per page table,
as here, is a roadmap task for when a benchmark shows the lock again.

### Scalable Address Spaces using Concurrent Interval Skiplist (SOSP 2025)

*Claims:* keep the region structure, but make it a concurrent skiplist of
intervals that combines mapping and locking, so operations on different parts
of an address space run in parallel.

*For MyOS:* **read first**, with CortenMM. A garbage collector with many
threads faulting and calling `mprotect` and `madvise` in one address space is
exactly the load both papers target. (The outcome is in the entry above.)

### LLFree (USENIX ATC 2023)

*Claims:* a lock-free page-frame allocator built on bitmaps, with per-CPU
reservations and cheap 2 MiB frames. Up to 88% less time for concurrent 4 KiB
allocations and 98% for 2 MiB than Linux's allocator. Rust and C
implementations are public.

*For MyOS:* evaluated for the SMP work, which chose per-CPU caches of free pages in front of the bitmap instead
(simpler, and what Linux does). LLFree stays the candidate for the bitmap
behind the caches if finding 2 MiB frames ever shows in a benchmark (2 MiB
pages came with the bitmap as it is).

### Per-CPU object caches: magazines, sheaves, snmalloc, mimalloc

*Claims:* the standard design for a kernel heap on several CPUs is size
classes with a per-CPU cache of free objects (Bonwick's magazines, 2001).
Linux moved its allocator to the same shape in 2025 ("sheaves"). snmalloc
returns objects freed on another CPU to their owner in lock-free batches;
mimalloc keeps separate free lists per page for local and remote frees.

*For MyOS:* **adopt**. The
first-fit list under one lock is correct but will not scale. Done:
per-CPU caches of heap blocks and of pages; returning a block to the
CPU it came from is a roadmap task.

### Broadcast TLB invalidation: AMD INVLPGB (Linux 6.15)

*Claims:* on AMD Zen 3 and later, one instruction flushes TLB entries on all
CPUs without interrupting them. 28% to 56% better on a flush-heavy benchmark.
Intel's equivalent (RAR) is not in Linux yet.

*For MyOS:* **watch**. The interrupt-based shootdown is needed
regardless; this is a fast path to add once benchmarks show shootdowns
cost. They do for `madvise(MADV_DONTNEED)` with 8 threads (2026-11-30): a
roadmap task under Memory and scheduling.

### Operating-system primitives for garbage collectors

*Claims:* Appel and Li (1991) list what a collector wants from the kernel:
user-level fault handling, changing protection in batches, and asking which
pages were written. Azul's C4 collector wanted remapping without a TLB flush
per page. Linux has since added moving pages without copying
(`userfaultfd` move), and there is work on fault handlers that run in the
kernel (eBPF), 2.8 to 6.7 times faster than `userfaultfd`.

*For MyOS:* **not for us** for now. .NET's collector uses software write
barriers and plain `mmap`, `mprotect` and `madvise`. These matter only if we
add private extensions for a modified runtime.

### What the .NET collector does need

- It reserves about 256 GB of address space at start. Reservations
  (`PROT_NONE`, no commit) with overcommit are a hard requirement (met).
- It calls `membarrier` to implement `FlushProcessWriteBuffers`, which thread
  suspension relies on (done).

### Copier: asynchronous copy as an OS service (SOSP 2025)

*Claims:* data is rarely used the moment it is copied, so the kernel can copy
in the background and overlap the copy with the program's own work.

*For MyOS:* **watch**. Reads and writes of files in memory still bounce
through 256-byte buffers (a roadmap task); fix that first.

## Concurrency and scaling

### Converos (USENIX ATC 2025)

*Claims:* model checking of a kernel's concurrency code from PlusCal
specifications, with the specification kept in step with the code. 20 bugs
(data races, deadlocks, livelocks, panics) in 12 modules of a Linux-ABI
kernel, for four person-months of work.

*For MyOS:* **adopt**. Done, with our
own checker in place of PlusCal and TLC (`tools/modelcheck`, a few hundred
lines of Zig, no outside tool): sleep and wake, timeouts and the mutex are
modelled in `tests/models/`, each with variants that must fail. It found one
mistake in the design before any code was written (wake before releasing the
condition's lock). What we do not have from the paper: checking that the
model and the code still agree; that is by hand.

### The scalable commutativity rule (sv6, SOSP 2013)

*Claims:* whenever two operations commute (their order cannot be observed), an
implementation exists in which they do not contend. So an interface decides
how well its implementation can scale.

*For MyOS:* **adopt** as a design check; done, the table in
[locking](locking.md#system-calls-and-contention). Our interface is Linux's and
fixed, so the rule tells us which calls cannot scale whatever we do (`open`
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

*For MyOS:* **watch**. We could not confirm QEMU emulates it without KVM, so
CI could not test a FRED entry path.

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

*For MyOS:* **adopt**: a task under [Hardening](todo.md#hardening). We already keep
user access inside one `stac`/`clac` section, and we have no vsyscall page or
firmware runtime calls, which are what made it hard for Linux.

### Branch target injection: enhanced IBRS and AutoIBRS

*Claims:* on processors that have them, one MSR bit set at boot keeps
branch predictions trained in ring 3 from steering ring 0, at close to no
cost. *Unverified*: written from memory.

*For MyOS:* **adopt** as the first step of the Spectre task under
[Hardening](todo.md#hardening), decided from capability bits like the
Meltdown check.

### Pointer masking instead of `lfence` in user copies

*Claims:* Linux's 64-bit `copy_from_user` clamps the user address without a
branch instead of executing `lfence`, because the barrier was slow. An
objection about AMD processors was raised on the list and rejected by the
author; the pattern was already in `get_user`.

*For MyOS:* **adopt**. Done: the copy routines clamp the address to 0
when it is outside user space.

## Compatibility

### Loupe (ASPLOS 2024)

*Claims:* a tool that runs a program and finds which system calls it really
needs, which can return `ENOSYS`, and which can pretend to succeed. More than
half the calls Redis makes can be stubbed or faked. Half of the applications
OSv supports need 37 calls. Tool and database are public.

*For MyOS:* **adopt**. It gives a
better work order than a plain `strace` list, which only says what is called.
Done: `tools/syscall-survey` and [linux-programs](linux-programs.md).

### "A fork() in the road" (HotOS 2019)

*Claims:* `fork` is a poor primitive: it is slow, does not compose with
threads, and forces overcommit and copy-on-write on the kernel.

*For MyOS:* weighed when choosing spawn or `vfork` plus `execve` (MyOS
has both `fork`, copy-on-write, and `vfork`). μFork (SOSP 2025) shows what
`fork` costs a kernel that was not built around it.

### Asterinas (USENIX ATC 2025)

*Claims:* a Linux-ABI kernel in Rust in which all unsafe code sits in a small
framework: 14% of the code base, against 44% to 66% in comparable kernels.

*For MyOS:* Zig has no safe and unsafe split, but the discipline carries over:
keep raw pointers and assembly in `arch/` and a few audited modules. No task.

## Testing and verification

### Verified kernels: Atmosphere, TickTock, the Verus page table (2024 to 2025)

*Claims:* kernels and page-table code verified with Verus, at about 7.5 lines
of proof per line of code.

*For MyOS:* **not for us**. The tools are for Rust. Converos, above, is the
part that transfers.

### Fuzzing without system-call descriptions: FuzzNG (NDSS 2023)

*Claims:* reaches the coverage of syzkaller on ten Linux components with
configurations under 2% of the size of its hand-written grammars.

*For MyOS:* **read first** for the coverage-guided syscall fuzzer (a
roadmap task under Testing).
Because our ABI is Linux's, syzkaller's own descriptions apply to us too.

### Biscuit (OSDI 2018)

*Claims:* a POSIX kernel in Go is 5% to 15% slower than C on identical
syscall, page-fault and context-switch paths.

*For MyOS:* a method to copy for the comparison with Linux: the same paths,
measured one by one. Done: `tools/bench`
([development](development.md#measured-against-linux)).

## Graphics and the desktop

Read on 2026-12-01, ahead of the research session that [Next](todo.md#next)
places before the [Desktop](todo.md#desktop): how MyOS should show
windows, take input and use a GPU, and which compositors and window
managers it can run. What programs see is Linux's ABI where a Linux
program is meant to run unchanged; what is behind it is MyOS's own. Where
MyOS stood then: the firmware's framebuffer (from Limine) drawn by the
kernel's console, a PS/2 keyboard, no mouse, no `/dev/input`, no
pseudo-terminals; but PCI with MSI-X, virtio, `memfd_create` and
`MAP_SHARED`, descriptors passed over Unix-domain sockets, `epoll`, views
and rights, and Debian's dynamically linked glibc programs running
unchanged, which is what Debian's compositors, Mesa and terminals are.
I answered its questions on the same day; what was decided is
at the end of this section ([Decided](#decided-2026-12-01)), and the
tasks are in the [Desktop](todo.md#desktop) and the areas they touch.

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
MyOS keeps of Arcan: a trust mark only the compositor draws (below).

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
MyOS run" then has an open answer: any written for that protocol. The
choice is between River itself and a compositor of MyOS's own in Zig that
speaks the same protocol: decided, both, in that order (below).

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
under it: the firmware framebuffer first (mapped write-combining: the
Desktop task), virtio-gpu's 2D side next, real display engines with a
hardware target. Beyond Linux: the primary node and the input devices
are given to the compositor's profile by the launcher, and taking them
back is revoking a right on a descriptor, a mechanism useful beyond the
desktop (a grant withdrawn from a running process). The kernel keeps
drawing panics over the compositor (Linux has a DRM panic handler,
*unverified* since which version).
Done (2026-12-13): the core with the legacy calls, dumb buffers and the
firmware framebuffer as `simpledrm` (`src/kernel/drm/`), what a
framebuffer shows copied into the screen as `simpledrm`'s shadow plane
does, and panics drawn over it; atomic commits on one state, with the
legacy calls as commits too (2026-12-14); `dma-buf` export is
still to come (DESK-31).

### Input: evdev, virtio-input

*Claims:* Linux drivers report evdev events (type, code, value) on
`/dev/input/eventN`; libinput in the compositor makes pointer motion,
gestures and keys of them. virtio-input states evdev's capability bits in
its configuration and sends evdev's own events; its tablet gives an
absolute pointer (*unverified*: from the virtio specification as
remembered, not opened).

*For MyOS:* **adopt**. evdev's ABI, virtio-input first (cheapest,
and exact pointer positions make tests exact), a PS/2 mouse next to the
keyboard, then xHCI and HID (the Hardware task). Only the compositor's
profile holds input devices. Tests inject events through QEMU's monitor.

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

*For MyOS:* **adopt**: the most acceleration for the least kernel
code, where MyOS runs. Before it, Mesa's CPU renderers (llvmpipe for
OpenGL 4.5, lavapipe for Vulkan), which need nothing of the kernel and
were Redox's and Haiku's first step, make GL programs start at all. To
try: whether CI can test the 3D path with no GPU (virglrenderer on the
host's lavapipe).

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
direction for real hardware: the kernel gives a driver process a
device's MMIO and interrupts, confines its DMA with the IOMMU (VT-d or
AMD-Vi; QEMU emulates VT-d), and forwards the device node's ioctls to it,
so Mesa still sees Linux's DRM uAPI (Linux's CUSE is the nearest thing).
The first GPU family: NVIDIA's, since Turing (decided below).

### Explicit synchronization (`linux-drm-syncobj-v1`)

*Claims:* Linux moved from implicit fences on `dma-buf`s to explicit sync
objects: the Wayland protocol (wayland-protocols 1.34), Mesa 24.1's
Vulkan, Mutter, KWin, Smithay and NVIDIA's driver by 2024. Mixed cases
(a non-`dma-buf` buffer on a surface with a sync object) still trip
clients.

*For MyOS:* **adopt**: sync objects and `sync_file`s first; the
implicit side only as far as Mesa still needs it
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

*For MyOS:* **adopt**, with the profiles ([Next](todo.md#next)).
The launcher is the sandbox engine and the profile's name the app id; the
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
desktop (ssh, tmux, `script`, test harnesses, every terminal emulator);
done first (decided below): `pty.zig`, with Debian's `script` and tmux
as a roadmap task still. foot is the first graphical terminal (no GPU
needed); Ghostty a goal once GTK4 and GL run. To try: whether Ghostty
under llvmpipe needs a kernel DRM device for its `dma-buf`s (Linux has `udmabuf`).

### Decided (2026-12-01)

My answers, one question at a time:

1. **Wayland is the only display protocol**, MyOS's own programs
   included; what is MyOS's own goes into Wayland extensions.
2. **The compositor:** unmodified ones from Debian first (sway, labwc,
   River), as the test of the kernel's side and an early desktop; then a
   compositor of MyOS's own in Zig, speaking
   `river-window-management-v1`, as the default.
3. **GPU drivers split by kind:** virtio-gpu in the kernel; drivers for
   real GPUs as processes, their DMA confined by the IOMMU.
4. **The real GPU first targeted:** NVIDIA's, from Turing (RTX 20) on: a
   thin driver over the GSP firmware, Mesa's NVK on top. It needs a real
   machine to test on; QEMU has no such card.
5. **KDE Plasma and GNOME are not a goal for now**; their programs run
   as programs.
6. **X11 programs only**, through Xwayland; no X11 window managers.
7. **Pseudo-terminals now**, as a task of their own, before the I/O
   completions.
8. **The order** ([Next](todo.md#next)): pseudo-terminals, the I/O
   completions, then the profiles together with the display and input
   groundwork (write-combining, the KMS core, evdev), then the desktop.
   Changed 2026-12-08: the profiles come after a first desktop has run
   ([decisions](decisions.md#after-010)).

## Not looked at

- EuroSys 2026: the list of accepted papers could not be loaded.
- Only abstracts and summaries were read, not full papers.

## Sources

Code review and Linux practice:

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

Lists searched: [SOSP 2025](https://sigops.org/s/conferences/sosp/2025/accepted.html), [OSDI 2025](https://www.usenix.org/conference/osdi25/technical-sessions), [USENIX ATC 2025](https://www.usenix.org/conference/atc25/technical-sessions), ASPLOS 2026, HotOS 2025.
