//! User processes: an address space, a loaded ELF program, a user stack and a
//! file descriptor table, run by a single thread.
//!
//! ## Ownership
//!
//! - A **process** owns its address space (the pages of its program and
//!   stack, and its page tables), its open files and its name. It is run by
//!   exactly one thread, which is created with it and is the only way it
//!   ends: `exit`, from the `exit` syscall or because the kernel kills it.
//! - A **thread** owns its kernel stack and its saved CPU state
//!   (`thread.zig`). It is freed by the scheduler after it exits, by
//!   whichever thread runs next.
//! - The `Process` structure itself is shared, and counted: one reference
//!   belongs to its thread, and one to whoever called `spawn`, who must
//!   give it up with `wait` (collect the exit status) or `release` (not
//!   interested). The structure is freed when the last reference goes.
//!
//! What is freed when:
//!
//! - At `exit`: open files; the address space (all the process's
//!   memory); its place in the process tree; then its exit status
//!   becomes available and waiters wake.
//! - When its thread is reaped: the kernel stack, the thread.
//! - When the last reference is released: the `Process` structure and
//!   its name.
//!
//! The memory goes before the waiters are woken, so whoever waited for a
//! process can use what it had: a parent that runs one child after another
//! close to its memory limit never finds the last one's memory still
//! taken. Only the thread and its kernel stack follow a moment later, when
//! the CPU has left that stack.
//!
//! So a process that has exited but has not been waited for costs one small
//! structure, and its exit status stays available for as long as anyone
//! holds a reference: a child may exit long before its parent waits.
//!
//! ## The process tree
//!
//! A process started by another one is its child. Each process counts the
//! processes alive below it (for `Limits.max_descendants`). When a process
//! exits while it has children, they are adopted, as on Linux
//! (`find_new_reaper`): by the nearest ancestor that asked to be a
//! subreaper (`PR_SET_CHILD_SUBREAPER`) and is not ending itself, else by
//! `init` if the process is one of its descendants, else by its own
//! parent, or by nobody if it had none; so `parent` always points at a
//! live process. The ancestors passed over stop counting them.
//!
//! ## Threads
//!
//! A process starts with one thread and may make more (`cloneThread`,
//! behind `clone`). They share everything the process owns: its address
//! space, its open files, what its signals do. Each has its own kernel
//! stack, registers, FS and GS base and signal mask (`thread.zig`), and
//! each holds a reference to the process for as long as it exists.
//! They see the filesystem by the process's view, working directory and
//! creation mask, but for a thread that asked for its own (`ThreadFs`:
//! `unshare` with `CLONE_NEWNS` or `CLONE_FS`, `clone` without
//! `CLONE_FS`), as Linux's tasks have a mount namespace and an
//! `fs_struct` each.
//!
//! - **A thread ends** with `exitThread` (`exit`). The others go on. The
//!   last thread to end ends the process, with that thread's status.
//! - **The process ends** with `exit` here (`exit_group`, or the kernel
//!   killing it for a fault): the calling thread marks the process as
//!   ending (`killed`), makes every other thread come through the kernel
//!   (`thread.interrupt`), waits until they have all gone, and only then
//!   gives up what the process owns. A thread finds out at the points
//!   where it would return to its program, and in the waits a program can
//!   stay in for as long as it likes (`dieIfKilled`, `thread.dying`).
//! - What several threads use at once has a lock: the address space
//!   (`user_memory.zig`) and the descriptor table (`files_lock`).
//!
//! ## Locking
//!
//! One spinlock, the process-tree lock, protects every process's parent
//! and child links, descendant count, reference count and exit status, and
//! the wait queue of threads waiting for that status (`docs/locking.md`).
//! It is outermost in the lock order, and nothing is allocated or freed
//! while it is held. Everything else in a `Process` is set before the
//! process can be seen, or used only by its own thread.
//!
//! Every process has `Limits` on what it may use: memory, open files, and
//! how many processes may be alive below it. A child inherits its parent's
//! limits. They bound what one program and the programs it starts can take;
//! they do not divide memory between unrelated programs.

const std = @import("std");

const arch_syscall = @import("../arch/x86_64/syscall.zig");
const context = @import("../arch/x86_64/context.zig");
const fpu = @import("../arch/x86_64/fpu.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const assert = @import("debug/assert.zig");
const elf = @import("elf.zig");
const futex = @import("futex.zig");
const uaccess = @import("uaccess.zig");
const elf_image = @import("elf_image.zig");
const heap = @import("heap.zig");
const kstack = @import("kstack.zig");
const pmm = @import("pmm.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const WaitQueue = @import("sync/wait_queue.zig").WaitQueue;
const thread = @import("thread.zig");
const stats = @import("stats.zig");
const cputime = @import("cputime.zig");
const kclock = @import("clock.zig");
const percpu = @import("../arch/x86_64/percpu.zig");
const open_file = @import("open_file.zig");
const vfs = @import("vfs.zig");
const kview = @import("view.zig");
const viewids = @import("viewids.zig");
const cred_mod = @import("cred.zig");
const netgrant = @import("netgrant.zig");
const profiles = @import("profiles.zig");
const profile_apply = @import("profile_apply.zig");
const profile_table = @import("profile_table.zig");
const random = @import("random.zig");
const startup_stack = @import("startup_stack.zig");
const user_memory = @import("user_memory.zig");
const filemap = @import("filemap.zig");
const pty = @import("pty.zig");
const vm_regions = @import("vm_regions.zig");
const timer = @import("timer.zig");
const ipi = @import("../arch/x86_64/ipi.zig");
const signal = @import("signal.zig");
const posix_timer = @import("posix_timer.zig");
const kpidfd = @import("pidfd.zig");
const vdso = @import("vdso.zig");
const abi = @import("abi");
const build_options = @import("build_options");

/// Highest address a user stack can end at. Each process's stack ends at
/// a random page up to `STACK_RANDOM_PAGES` below this (`Process.stack_top`).
pub const STACK_TOP_MAX: u64 = 0x0000_7FFF_FFFF_0000;
/// Number of positions the top of a stack can have: 2^22 pages, a range of
/// 16 GiB, as on Linux. A program that needs the address of something on
/// the stack (to overwrite a return address, say) has to guess among them.
pub const STACK_RANDOM_PAGES: u64 = 1 << 22;
/// The initial stack pointer is moved down by a random multiple of 16
/// bytes below this many, so data at the very top is not at a fixed
/// offset within its page either.
const STACK_RANDOM_OFFSET: u64 = 2048;
const STACK_PAGES = 4; // 16 KiB
/// Most a new program's startup data may take of its stack: the
/// arguments and environment as `execve` allows them (`abi.ARG_MAX`:
/// Linux's quarter of the stack), and room for what comes with them (the
/// auxiliary vector, the program's path, the words a script's first line
/// adds).
pub const START_MAX: usize = abi.ARG_MAX + 64 * 1024;
/// Address space below the top of the stack kept for the user stack: 8 MiB, Linux's
/// default stack limit. Only `STACK_PAGES` of it are mapped; a program image
/// may not be loaded into any of it.
pub const STACK_RESERVE: u64 = 8 * 1024 * 1024;
/// Address space kept free between the stack's reservation and the
/// mappings (1 MiB), so that a mapping never sits right under the stack.
const STACK_GAP: u64 = 256 * pmm.PAGE_SIZE;
/// Lowest address a program may be loaded at. The first 64 KiB stay unmapped
/// (as on Linux), so a null pointer faults even with a small offset added.
pub const IMAGE_MIN: u64 = 0x1_0000;
/// Where a position-independent program is loaded: at a random page up to
/// `PIE_RANDOM_PAGES` (1 TiB, Linux's 28 bits) above this, which is where
/// Linux starts too. Its `brk` heap follows it; `mmap` works down from
/// the stack, far above.
pub const PIE_BASE: u64 = 0x5555_5555_4000;
pub const PIE_RANDOM_PAGES: u64 = 1 << 28;
/// Most memory the segments of one program may take under the default limits.
pub const MAX_IMAGE_BYTES: u64 = 256 * 1024 * 1024;
/// Most descriptors a process can have, and so the most
/// `Limits.max_files` can allow: Linux's default limit. The table starts
/// with `FILES_INITIAL` slots and is doubled when a descriptor beyond it is
/// needed (`growFiles`).
pub const MAX_FILES = 1024;
pub const FILES_INITIAL = 32;

/// What one process may use. Inherited by the processes it starts.
///
/// Each limit has the value enforced (Linux's soft limit) and a ceiling
/// (its hard limit): a process may change the first up to the second and
/// lower the second, never raise it (`prlimit64`). Not even user 0: on
/// Linux a privileged process may, but MyOS's identities grant nothing.
pub const Limits = struct {
    /// Most pages of physical memory the process may take: its program
    /// (code, data, `.bss`), its stack, the page tables of its address
    /// space and its thread's kernel stack. `RLIMIT_DATA` (in bytes).
    max_pages: u64 = MAX_IMAGE_BYTES / pmm.PAGE_SIZE,
    max_pages_hard: u64 = UNLIMITED,
    /// Most processes that may be alive below this one at once: children,
    /// their children, and so on. Starting one more fails. `RLIMIT_NPROC`
    /// (which Linux counts per user).
    max_descendants: u64 = 1024,
    max_descendants_hard: u64 = UNLIMITED,
    /// Most descriptors the process may have, the three standard streams
    /// included; at most `MAX_FILES`. `RLIMIT_NOFILE`.
    max_files: u32 = MAX_FILES,
    max_files_hard: u32 = MAX_FILES,
    /// Most bytes of the GPU's memory the buffers it makes may hold, at
    /// most (`drm.memoryLimit`); a profile's `limit gpu`. Not one of
    /// Linux's limits: no `getrlimit` reports it.
    max_gpu_bytes: u64 = UNLIMITED,

    pub const UNLIMITED = std.math.maxInt(u64);

    /// The limits of a process nothing else started: a memory limit of
    /// three quarters of the machine's memory, so that one program cannot
    /// take everything on a small machine and is not held back on a large
    /// one.
    pub fn default() Limits {
        return .{ .max_pages = pmm.totalPages() / 4 * 3 };
    }

    /// `resource` as `getrlimit` reports it; null for one this does not
    /// enforce (`Process.other_limits` has those).
    pub fn get(l: *const Limits, resource: u32) ?abi.RLimit {
        return switch (resource) {
            abi.RLIMIT.DATA => .{ .cur = bytes(l.max_pages), .max = bytes(l.max_pages_hard) },
            abi.RLIMIT.NPROC => .{ .cur = count(l.max_descendants), .max = count(l.max_descendants_hard) },
            abi.RLIMIT.NOFILE => .{ .cur = l.max_files, .max = l.max_files_hard },
            else => null,
        };
    }

    /// Set `resource`, one `get` answers for, to `want`, which the caller
    /// has checked: `cur` not above `max`, and `max` not above what `get`
    /// says now.
    pub fn set(l: *Limits, resource: u32, want: abi.RLimit) void {
        switch (resource) {
            abi.RLIMIT.DATA => {
                l.max_pages = pages(want.cur);
                l.max_pages_hard = pages(want.max);
            },
            abi.RLIMIT.NPROC => {
                l.max_descendants = want.cur;
                l.max_descendants_hard = want.max;
            },
            abi.RLIMIT.NOFILE => {
                l.max_files = @intCast(want.cur);
                l.max_files_hard = @intCast(want.max);
            },
            else => unreachable,
        }
    }

    fn bytes(n: u64) u64 {
        return if (n == UNLIMITED) abi.RLIM_INFINITY else n *| pmm.PAGE_SIZE;
    }
    fn pages(b: u64) u64 {
        return if (b == abi.RLIM_INFINITY) UNLIMITED else b / pmm.PAGE_SIZE;
    }
    fn count(n: u64) u64 {
        return if (n == UNLIMITED) abi.RLIM_INFINITY else n;
    }
};

/// Where a program image may be loaded and how large it may be under
/// `limits`: from `IMAGE_MIN` up to the region reserved for the stack, and
/// as many pages as the memory limit leaves after the two stacks. This is
/// the early check, before anything is allocated; `spawn` checks the exact
/// total, page tables included, once the address space is built.
pub fn imageLimits(limits: Limits) elf_image.Limits {
    return .{
        .min_addr = IMAGE_MIN,
        .max_addr = STACK_TOP_MAX - STACK_RANDOM_PAGES * pmm.PAGE_SIZE - STACK_RESERVE,
        // (Saturating: a limit raised to "unlimited" is no number of bytes.)
        .max_bytes = (limits.max_pages -| (STACK_PAGES + kstack.STACK_PAGES)) *| pmm.PAGE_SIZE,
    };
}

/// `imageLimits` for the default limits.
pub const image_limits: elf_image.Limits = imageLimits(.{});

/// Exit status of a process the kernel killed (a fault in ring 3, or a
/// state it could not return to).
pub const EXIT_KILLED = 255;

/// A user process. See the ownership rules at the top of this file.
pub const Process = struct {
    /// Physical address of the process's PML4; 0 once the address space
    /// has been freed.
    root: u64,
    /// User-space entry point from the ELF header.
    entry: u64,
    /// First address above the user stack; page aligned, chosen at random.
    stack_top: u64 = STACK_TOP_MAX,
    /// Stack pointer the program starts with: it points at `argc`, on a
    /// 16-byte boundary, as on Linux.
    entry_rsp: u64 = STACK_TOP_MAX,
    /// Heap-allocated copy of the name the process was spawned with.
    name: []const u8,
    /// The last part of the path `execve` was given (the name a symbolic
    /// link is called by), as Linux's `comm` gives it (`/proc/<pid>/comm`
    /// and `stat`, and so what `ps` shows). Empty until one ran, and for
    /// a process that never ran one; `/proc/self/exe` links to `name`,
    /// the program file itself, not to this.
    exec_name: []const u8 = &.{},
    /// The object of the program file it runs (`execve`), held, with the
    /// file's writers denied (`filemap.denyWriting`) until it runs
    /// another or ends: Linux's `mm->exe_file`. Null for a program read
    /// from a file without one, and for one the kernel started.
    exe_object: ?*filemap.FileObject = null,
    /// Where the strings of its arguments are in its memory, from the
    /// first to past the last, and past the last of its environment's,
    /// which follow them (`startup_stack.argStrings`; all 0 for a
    /// structure that never ran): what `/proc/<pid>/cmdline` and
    /// `environ` read there (`argsText`, `envText`), as Linux reads
    /// `arg_start` to `arg_end` and `env_start` to `env_end`. Changed by
    /// `execve` under the address-space lock.
    args: [3]u64 = .{ 0, 0, 0 },
    /// File descriptor table, indexed by fd. A process starts with 0, 1
    /// and 2 open on the console. Several descriptors can refer to one
    /// open file (`dup`), which is counted (`OpenFile.refs`).
    /// The working directory: what relative paths start from. An object
    /// (`vfs.Dir`: the directory itself, wherever it is by now), held
    /// once; which one it is is read and changed under `files_lock`.
    /// Null only before the process has one and once it gave it up.
    /// A thread may have its own (`ThreadFs`, `cwdSlot`).
    cwd: ?*vfs.Dir = null,
    /// The table is replaced by a longer one when it has to grow, so its
    /// address and length are read under `files_lock` too.
    files: []?*open_file.OpenFile = &.{},
    /// `FD_CLOEXEC` of each descriptor: closed by `execve`. As long as
    /// `files`, and replaced with it.
    fd_info: []Fd = &.{},
    /// What this process may use.
    limits: Limits = .{},
    /// Pages of physical memory the process takes (see `Limits.max_pages`).
    pages: u64 = 0,
    /// Its system calls that returned with `iretq` instead of `sysretq`
    /// (`arch/x86_64/syscall.zig`): a statistic, for tests that look at
    /// which path one program's returns took. Added to atomically.
    iret_returns: usize = 0,
    /// References to this structure: its thread's, and one per `spawn`
    /// caller that has not called `wait` or `release` yet.
    refs: u32 = 0,
    /// Exit status, once the process has exited.
    exit_code: ?u64 = null,
    /// It has ended and was waited for (`wait4`, `waitid`, `reap`): there is
    /// no such process any more to those that ask by its ID through `/proc`,
    /// though this is kept until its last reference is given up. Under the
    /// tree lock.
    collected: bool = false,
    /// Threads waiting in `wait` for the process to exit.
    exited: WaitQueue = .{},
    /// The process that started this one (or adopted it), if any. Always a
    /// process that has not exited.
    parent: ?*Process = null,
    /// Processes alive below this one (see `Limits.max_descendants`).
    descendants: u32 = 0,
    /// Whether it adopts the children its descendants leave when they end
    /// (`PR_SET_CHILD_SUBREAPER`; `reparentChildren`). Not inherited by a
    /// child, kept across `execve`, as on Linux. Under the tree lock.
    child_subreaper: bool = false,
    /// The signal it gets when its parent ends (`PR_SET_PDEATHSIG`; 0 for
    /// none). The process's, where Linux keeps one for each thread and
    /// sends it when the thread that made it ends. Not inherited by a
    /// child; cleared by a change of identity and by an `execve` that
    /// changes it.
    pdeath_signal: std.atomic.Value(u8) = .init(0),
    /// The ID programs know the process by (`getpid`): its first thread's.
    pid: usize = 0,
    /// Its threads, linked through `Thread.proc_next`, and how many there
    /// are. Under the process-tree lock.
    thread_list: ?*thread.Thread = null,
    thread_count: u32 = 0,
    /// When it was started, in timer ticks since boot.
    start_ticks: u64 = 0,
    /// Set, once, when the process is ending: its threads are to end too.
    killed: std.atomic.Value(bool) = .init(false),
    /// Set by someone else who wants the process ended (`terminate`): the
    /// exit status for it, or `NO_REQUEST`. The first of its threads to
    /// come through the kernel ends it with that status.
    exit_request: std.atomic.Value(u64) = .init(NO_REQUEST),
    /// Where the thread that ends the process waits for the others to go.
    /// Under the process-tree lock.
    threads_gone: WaitQueue = .{},
    /// Protects `files` and the reference counts of the open files.
    files_lock: SpinLock = .{ .rank = .descriptor_table },
    /// What each signal does (`rt_sigaction`), by signal number minus
    /// one, under `signal_lock`.
    /// (On the heap: 2 KiB, which a structure built on the stack would
    /// carry. `none_set` for a process structure that never runs.)
    signal_actions: *[abi.NSIG]abi.SigAction = &none_set,
    signal_lock: SpinLock = .{ .rank = .descriptor_table },
    /// Signals sent to the process as a whole (`kill`) and not yet
    /// delivered: any of its threads that does not block one takes it.
    signal_pending: std.atomic.Value(u64) = .init(0),
    /// What was queued with them (`signal.Queue`), and how many entries
    /// there are of this process's, its threads' included: under
    /// `signal_lock`.
    signal_queue: signal.Queue = .{},
    signals_queued: u64 = 0,
    /// Moves on with every signal sent to the process or one of its
    /// threads: for edge-triggered `epoll` on a `signalfd`.
    signal_version: std.atomic.Value(u64) = .init(0),
    /// Who waits for its signals through a signalfd (`readiness.zig`): its
    /// own threads only (a signalfd reports its reader's signals), so the
    /// process outlives them.
    signal_source: @import("readiness.zig").Source = .{},
    /// What its pidfds share (`pidfd.zig`), held; null until the first is
    /// asked for. Under the tree lock.
    pidfd: ?*kpidfd.Handle = null,
    /// What of the filesystem it can name (`view.zig`); null: everything.
    /// A child has its parent's; it only narrows (`setView`). A thread
    /// may have its own (`ThreadFs`, `viewOf`), narrowed with this one.
    view: ?*kview.View = null,
    /// What of the network it may use (`netgrant.zig`); null: all of it.
    /// Inherited, kept by `execve`, only narrowed (`setNetGrant`).
    net: ?*netgrant.Grant = null,
    /// Its users and groups as others see them (`kill`'s permission,
    /// `/proc/<pid>`, `wait`'s `si_uid`): those of its main thread
    /// (`isMainThread`), as Linux shows its thread group leader's, kept
    /// as they were once that thread has ended. Each thread has its own
    /// (`Thread.cred`). Under `files_lock`; `groups` holds a reference.
    cred: Cred = .{},
    groups: ?*cred_mod.Groups = null,
    /// The thread whose users and groups are the process's: 0 for the
    /// one with the process's ID, else the one that last ran `execve`.
    main_tid: u64 = 0,
    /// Whether it may be dumped and read by its own user (Linux's
    /// `dumpable`, `PR_GET_DUMPABLE`): 1, or 0 once one of its threads
    /// changed its effective or filesystem user or group, until the next
    /// `execve`. While 0, `/proc/<pid>` is user 0's.
    dumpable: std.atomic.Value(u8) = .init(1),
    /// Who logged in to the session it is of, and which session: Linux's
    /// audit `loginuid` and `sessionid` (`/proc/<pid>/loginuid`, `sessionid`),
    /// the user ID in the high half and the session in the low, both
    /// `AUDIT_UNSET` until a login sets them (`setLoginUid`). A child has its
    /// parent's; a person's program cannot change it, so a session's
    /// programs are found by it, also those that left its process group.
    audit: std.atomic.Value(u64) = .init(AUDIT_UNSET),
    /// Its regions of memory, `brk` heap and the lock for them and its
    /// page tables (`user_memory.zig`).
    mem: user_memory.UserMemory = .{},
    /// The parent's process ID (0 for none), kept with `parent` by
    /// `setParentLocked`: what `getppid` reads, without the tree lock.
    parent_pid: std.atomic.Value(u64) = .init(0),
    /// This process's children, and its link in its parent's list. A
    /// child that has exited stays in the list, a zombie, until its
    /// parent collects its status (`waitChild`) or exits itself; the
    /// list holds a reference to it (`refs`) for that.
    first_child: ?*Process = null,
    next_sibling: ?*Process = null,
    /// Threads of this process waiting in `wait4` for a child to change.
    /// Under the tree lock.
    children_changed: WaitQueue = .{},
    /// The signal the parent gets when this process ends (`clone`'s low
    /// byte; `SIGCHLD` for `fork`), 0 for none.
    exit_signal: u32 = 0,
    /// The signal that ended the process, 0 if it ended by itself or by
    /// the kernel without one: what `wait4` reports.
    term_signal: std.atomic.Value(u32) = .init(0),
    /// Its real-time interval timer (`alarm`, `setitimer`'s
    /// `ITIMER_REAL`), which sends it `SIGALRM`. Kept across `execve`,
    /// not given to a child.
    alarm: AlarmTimer = .{},
    /// CPU time (TSC cycles) of its threads that have ended, and of its
    /// children that were waited for, with theirs; the largest memory one
    /// of those children had (pages). For `getrusage`. Under the tree lock.
    dead_run_cycles: u64 = 0,
    dead_slices: u64 = 0,
    /// The samples of user and system time of its threads that have
    /// ended (`cputime.zig`), and the user and system time told of it
    /// last. Under the tree lock.
    dead_sampled: cputime.Split = .{},
    cpu_told: cputime.Split = .{},
    /// The user and system time (cycles) of its children that were
    /// waited for, theirs included.
    children_cpu: cputime.Split = .{},
    children_slices: u64 = 0,
    /// Whether its CPU time has timers or a limit on it (`ITIMER_VIRTUAL`,
    /// `ITIMER_PROF`, `RLIMIT_CPU`): then the time its threads run is
    /// counted into `watch_prof` (all of it) and `watch_virt` (the user
    /// time), at every tick and switch, and the tick that finds one at
    /// or past `next_prof` or `next_virt` looks at them
    /// (`cpuTimersDue`). Cycles; `watch_prof` is the process's whole
    /// time, as `RLIMIT_CPU` is measured against it.
    cpu_watch: std.atomic.Value(bool) = .init(false),
    watch_prof: std.atomic.Value(u64) = .init(0),
    watch_virt: std.atomic.Value(u64) = .init(0),
    next_prof: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    next_virt: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    /// `ITIMER_VIRTUAL` and `ITIMER_PROF`, in cycles of `watch_virt` and
    /// `watch_prof`. Under the tree lock. Kept across `execve`, not given
    /// to a child.
    itimer_virt: cputime.Timer = .{},
    itimer_prof: cputime.Timer = .{},
    /// Its POSIX timers (`posix_timer.zig`), and the ID the next one is
    /// given if it is free. Under `signal_lock`. Not given to a child,
    /// deleted by `execve`.
    posix_timers: ?*posix_timer.PosixTimer = null,
    posix_timer_id: i32 = 0,
    children_max_pages: u64 = 0,
    /// The most pages it has had (`getrusage`'s `ru_maxrss`), kept at
    /// least as high as `pages` when it is looked at and when it ends.
    max_pages: u64 = 0,
    /// Set once it has taken a record lock (`reclock.zig`): closing a
    /// descriptor then gives up its locks on that file, as POSIX has it.
    record_locks: std.atomic.Value(bool) = .init(false),
    /// Its file-mode creation mask (`umask`): the permission bits new
    /// files and directories do not get. A child has its parent's. A
    /// thread may have its own (`ThreadFs`, `umaskOf`).
    umask: std.atomic.Value(u32) = .init(0o022),
    /// Its nice value (`setpriority`), -20 to 19. The scheduler does not
    /// look at it: every thread gets the same share.
    nice: i8 = 0,
    /// Its process group and session (`setpgid`, `setsid`): a process
    /// starts in its parent's, or in its own if it has no parent. Under the
    /// tree lock.
    pgid: u64 = 0,
    sid: u64 = 0,
    /// Its controlling terminal, if that is a pseudo-terminal (`pty.zig`);
    /// null for none, and for the console, which the processes the kernel
    /// starts use as if it were theirs. A child has its parent's;
    /// `setsid` gives it up. Under the tree lock. Holds no reference: a
    /// pseudo-terminal that goes clears it (`forgetPty`).
    ctty: ?*pty.Pty = null,
    /// The thread that is replacing the program (`execve`), while it makes
    /// the others end.
    exec_thread: std.atomic.Value(?*thread.Thread) = .init(null),
    /// Link in the list of every process (`all_processes`), from when it is
    /// started until its structure is freed. Under the tree lock.
    all_next: ?*Process = null,
    /// Made by `vfork` (`CLONE_VFORK`): its parent's thread waits until it
    /// has called `execve` or ended, which sets this. Under the tree lock.
    vfork_pending: bool = false,
    /// Stopped by a signal (`SIGSTOP`, `SIGTSTP`, `SIGTTIN`, `SIGTTOU`)
    /// until `SIGCONT` comes: each of its threads waits on `resumed` on
    /// its way back to the program (`waitWhileStopped`). Written under the
    /// tree lock.
    stopped: std.atomic.Value(bool) = .init(false),
    resumed: WaitQueue = .{},
    /// What `wait4` has yet to tell the parent: the signal that stopped
    /// the process (`WUNTRACED`), and that it was continued
    /// (`WCONTINUED`). Under the tree lock.
    stop_report: u32 = 0,
    continued_report: bool = false,
    /// The limits `Limits` does not hold, by number: kept as the program
    /// sets them and reported; some are asked where they apply
    /// (`RLIMIT_FSIZE` by the writes to files, `RLIMIT_MEMLOCK`,
    /// `RLIMIT_NICE`, `RLIMIT_RTPRIO`, `RLIMIT_SIGPENDING`, `RLIMIT_CPU` by
    /// the timer tick), others not at all (`RLIMIT_CORE`, ...). Inherited like `limits`.
    /// The stack is reserved at 8 MiB whatever `RLIMIT_STACK` says; only
    /// what `execve`'s arguments may take goes by it (`syscall.argLimit`).
    other_limits: [abi.RLIMIT.COUNT]abi.RLimit = default_other_limits,
};

const default_other_limits = blk: {
    var all: [abi.RLIMIT.COUNT]abi.RLimit = @splat(.{ .cur = abi.RLIM_INFINITY, .max = abi.RLIM_INFINITY });
    all[abi.RLIMIT.STACK].cur = STACK_RESERVE;
    // Signals queued at once (Linux sizes it by the machine's memory, to
    // thousands; each takes 136 bytes here).
    all[abi.RLIMIT.SIGPENDING] = .{ .cur = 1024, .max = 1024 };
    // Linux's defaults (`INIT_RLIMITS`): 8 MiB of memory locked, no
    // lower nice value and no real-time priority but by capability.
    all[abi.RLIMIT.MEMLOCK] = .{ .cur = 8 << 20, .max = 8 << 20 };
    all[abi.RLIMIT.NICE] = .{ .cur = 0, .max = 0 };
    all[abi.RLIMIT.RTPRIO] = .{ .cur = 0, .max = 0 };
    break :blk all;
};

/// The signal actions of a process structure that is not a real process
/// (tests' stand-ins): every one the default, never changed.
var none_set: [abi.NSIG]abi.SigAction = @splat(.{});

/// A table of signal actions for a new process: a copy of `from`, or all
/// defaults.
fn newActions(from: ?*const [abi.NSIG]abi.SigAction) error{OutOfMemory}!*[abi.NSIG]abi.SigAction {
    const t = try heap.allocator.create([abi.NSIG]abi.SigAction);
    if (from) |f| {
        @memcpy(t, f);
    } else {
        for (t) |*a| a.* = .{};
    }
    return t;
}

/// Every process that has been started and not freed, newest first, for
/// finding one by its ID (`kill`). Under the tree lock.
var all_processes: ?*Process = null;

/// The first of every process (`all_processes`), the rest by `all_next`.
/// Under the tree lock.
pub fn allProcessesLocked() ?*Process {
    return all_processes;
}

fn registerLocked(p: *Process) void {
    p.all_next = all_processes;
    all_processes = p;
}

fn unregisterLocked(p: *Process) void {
    var link = &all_processes;
    while (link.*) |q| : (link = &q.all_next) {
        if (q == p) {
            link.* = p.all_next;
            return;
        }
    }
}

/// What `/proc/<pid>/stat` says of `p`. Its controlling terminal (`tty`:
/// the pseudo-terminal's number, null for none) and that terminal's
/// foreground group (0 for none) are its `tty_nr` and `tpgid`. The
/// console is nobody's controlling terminal there, as on Linux, where
/// `/dev/console` never becomes one.
pub fn describe(p: *Process) struct { state: u8, ppid: u64, pgid: u64, sid: u64, threads: u32, tty: ?u32, tpgid: u64 } {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    // R: a thread of it runs or is ready to; S: all of them wait; Z:
    // ended, not collected. (The states are read without the scheduler's
    // lock: what `ps` shows may be a moment old.)
    var running = false;
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        const st = @atomicLoad(@TypeOf(one.state), &one.state, .monotonic);
        if (st == .running or st == .ready) running = true;
    }
    return .{
        .state = if (p.exit_code != null) 'Z' else if (p.stopped.load(.acquire)) 'T' else if (running) 'R' else 'S',
        .ppid = if (p.parent) |parent| parent.pid else 0,
        .pgid = p.pgid,
        .sid = p.sid,
        .threads = p.thread_count,
        .tty = if (p.ctty) |c| c.index else null,
        .tpgid = if (p.ctty) |c| c.foreground else 0,
    };
}

/// What `getrusage` reports for `p` itself (`children`: for its children
/// that were waited for): user and system time in TSC cycles, time
/// slices, and the most pages it (or one of them) had.
pub fn usage(p: *Process, children: bool) struct { cpu: cputime.Split, slices: u64, max_pages: u64 } {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (!children) {
        p.max_pages = @max(p.max_pages, p.pages);
        var slices = p.dead_slices;
        var t = p.thread_list;
        while (t) |one| : (t = one.proc_next) slices +|= @atomicLoad(u64, &one.slices, .monotonic);
        return .{ .cpu = cpuTimesLocked(p), .slices = slices, .max_pages = p.max_pages };
    }
    return .{ .cpu = p.children_cpu, .slices = p.children_slices, .max_pages = p.children_max_pages };
}

/// The whole run time of `p` (cycles: its threads alive now, their
/// slices under way included, and those that ended) and the samples of
/// how it divides. Tree lock held.
fn cpuSumsLocked(p: *Process) struct { total: u64, sampled: cputime.Split } {
    var total = p.dead_run_cycles;
    var sampled = p.dead_sampled;
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        total +|= thread.runTime(one);
        sampled.user +|= @atomicLoad(u64, &one.user_sampled, .monotonic);
        sampled.sys +|= @atomicLoad(u64, &one.sys_sampled, .monotonic);
    }
    return .{ .total = total, .sampled = sampled };
}

/// The user and system time of `p` (cycles). Tree lock held.
fn cpuTimesLocked(p: *Process) cputime.Split {
    const s = cpuSumsLocked(p);
    return cputime.adjust(&p.cpu_told, s.total, s.sampled);
}

/// The whole CPU time of `p` (cycles), as exactly as it is counted: what
/// `CLOCK_PROCESS_CPUTIME_ID` tells.
pub fn cpuTotal(p: *Process) u64 {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return cpuSumsLocked(p).total;
}

/// What a CPU-time clock of `p` (`clock_gettime`) tells, in cycles: the
/// whole (`sched`), user and system time (`prof`, a moment behind the
/// whole) or user time (`virt`). Of its thread `tid` alone if that is
/// not null: null if `p` has no such thread.
pub fn cpuClock(p: *Process, tid: ?u64, which: cputime.Which) ?u64 {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return cpuClockLocked(p, tid, which);
}

/// `cpuClock` with the tree lock held.
pub fn cpuClockLocked(p: *Process, tid: ?u64, which: cputime.Which) ?u64 {
    const split: cputime.Split = if (tid) |id| blk: {
        var t = p.thread_list;
        while (t) |one| : (t = one.proc_next) {
            if (one.id != id) continue;
            const run = thread.runTime(one);
            if (which == .sched) return run;
            const sampled: cputime.Split = .{ .user = @atomicLoad(u64, &one.user_sampled, .monotonic), .sys = @atomicLoad(u64, &one.sys_sampled, .monotonic) };
            break :blk cputime.adjust(&one.cpu_told, run, sampled);
        }
        return null;
    } else blk: {
        const s = cpuSumsLocked(p);
        if (which == .sched) return s.total;
        break :blk cputime.adjust(&p.cpu_told, s.total, s.sampled);
    };
    return if (which == .virt) split.user else split.user + split.sys;
}

/// The user and system time of the thread `tid` of `p` (cycles), null if
/// there is no such thread (`RUSAGE_THREAD`, `/proc/<pid>/task/<tid>/stat`).
pub fn threadCpuTimes(p: *Process, tid: u64) ?cputime.Split {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id != tid) continue;
        const sampled: cputime.Split = .{ .user = @atomicLoad(u64, &one.user_sampled, .monotonic), .sys = @atomicLoad(u64, &one.sys_sampled, .monotonic) };
        return cputime.adjust(&one.cpu_told, thread.runTime(one), sampled);
    }
    return null;
}

/// Cycles of CPU time as nanoseconds.
pub fn cpuNs(cycles: u64) u64 {
    return cputime.cyclesToNs(cycles, kclock.cycleHz());
}

/// `d` cycles that a thread of `p` ran, in its program if `user`, as the
/// timer found it (`thread.sampleCpuTime`): counted for the CPU-time
/// timers and limit of `p`, which are looked at if one is due. From the
/// timer interrupt.
pub fn chargeAtTick(p: *Process, d: u64, user: bool) void {
    const prof = p.watch_prof.fetchAdd(d, .monotonic) +| d;
    const virt = if (user) p.watch_virt.fetchAdd(d, .monotonic) +| d else p.watch_virt.load(.monotonic);
    if (prof >= p.next_prof.load(.monotonic) or virt >= p.next_virt.load(.monotonic)) cpuTimersDue(p);
}

/// `d` cycles that `t` of `p` ran since its last sample, counted when it
/// leaves its CPU: all of them for `ITIMER_PROF` and `RLIMIT_CPU`, and
/// for `ITIMER_VIRTUAL` the part its samples say was user time. The next
/// tick looks at them. Under the scheduler lock: no other lock is taken.
pub fn chargeAtSwitch(p: *Process, t: *const thread.Thread, d: u64) void {
    _ = p.watch_prof.fetchAdd(d, .monotonic);
    const u = t.user_sampled;
    const s = t.sys_sampled;
    const user: u64 = if (s == 0) d else if (u == 0) 0 else @intCast(@as(u128, d) * u / (@as(u128, u) + s));
    _ = p.watch_virt.fetchAdd(user, .monotonic);
}

/// A CPU-time timer of `p` is due or its CPU time has reached
/// `RLIMIT_CPU`: send what is due (`SIGPROF`, `SIGVTALRM`, `SIGXCPU`
/// raising the soft limit a second, or `SIGKILL` at the hard limit, as
/// Linux) and set when to look next. From the timer interrupt.
fn cpuTimersDue(p: *Process) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    const prof = p.watch_prof.load(.monotonic);
    const virt = p.watch_virt.load(.monotonic);
    if (p.itimer_prof.due(prof)) signal.sendProcessLocked(p, signal.SIG.PROF);
    if (p.itimer_virt.due(virt)) signal.sendProcessLocked(p, signal.SIG.VTALRM);
    const limit = &p.other_limits[abi.RLIMIT.CPU];
    switch (cputime.checkLimit(cpuNs(prof), limit.cur, limit.max, abi.RLIM_INFINITY)) {
        .none => {},
        .kill => signal.sendProcessLocked(p, signal.SIG.KILL),
        .xcpu => |soft| {
            @atomicStore(u64, &limit.cur, soft, .monotonic);
            signal.sendProcessLocked(p, signal.SIG.XCPU);
        },
    }
    posix_timer.cpuTimersDueLocked(p);
    rearmCpuTimersLocked(p);
}

/// Set when the CPU-time timers and limit of `p` are looked at next, and
/// whether its time is watched at all. Begun anew, the count of its
/// whole time starts from what it has had (`RLIMIT_CPU` goes by that).
/// Tree lock held.
fn rearmCpuTimersLocked(p: *Process) void {
    const limit = p.other_limits[abi.RLIMIT.CPU];
    const at_ns = cputime.limitAt(limit.cur, limit.max, abi.RLIM_INFINITY);
    const limit_at = if (at_ns == std.math.maxInt(u64)) at_ns else cputime.nsToCycles(at_ns, kclock.cycleHz());
    const prof_at = if (p.itimer_prof.expires != 0) p.itimer_prof.expires else std.math.maxInt(u64);
    const virt_at = if (p.itimer_virt.expires != 0) p.itimer_virt.expires else std.math.maxInt(u64);
    // The POSIX timers' too, under the signal lock, which a timer set
    // again as its signal is taken holds to bring them sooner.
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    const posix = posix_timer.cpuTriggersLocked(p);
    const next_prof = @min(@min(limit_at, prof_at), posix.prof);
    const next_virt = @min(virt_at, posix.virt);
    p.next_prof.store(next_prof, .monotonic);
    p.next_virt.store(next_virt, .monotonic);
    p.cpu_watch.store(next_prof != std.math.maxInt(u64) or next_virt != std.math.maxInt(u64) or posix.active, .monotonic);
}

/// The POSIX timers of `p` on its CPU time were set or deleted: its time
/// is watched for them, or no longer. Tree lock held.
pub fn cpuTimersChangedLocked(p: *Process) void {
    watchCpuLocked(p);
    rearmCpuTimersLocked(p);
    kickCpuTimersLocked(p);
}

/// Start counting the time of `p` for its CPU-time timers and limit, if
/// that is not done already: from its whole time so far, up to one
/// moment, and each thread charged from that moment on. Counted from
/// its whole time and charged from its last sample, a thread's time
/// between the two would be counted twice: up to
/// `timer.ALONE_SAMPLE_NS` of it, and `RLIMIT_CPU` would kill a process
/// before its limit. Tree lock held.
fn watchCpuLocked(p: *Process) void {
    if (p.cpu_watch.load(.monotonic)) return;
    const now = stats.rdtsc();
    var total = p.dead_run_cycles;
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) total +|= thread.watchFrom(one, now);
    p.watch_prof.store(total, .monotonic);
    p.watch_virt.store(0, .monotonic);
}

/// Make every CPU that runs a thread of `p` take its ticks again, now
/// that its CPU time is watched (one that ran it alone took none).
/// Tree lock held, interrupts off.
fn kickCpuTimersLocked(p: *Process) void {
    if (!p.cpu_watch.load(.monotonic)) return;
    const me = percpu.currentIfReady();
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (!@atomicLoad(bool, &one.on_cpu, .monotonic)) continue;
        const c = @atomicLoad(?*percpu.PerCpu, &one.cpu, .monotonic) orelse continue;
        if (!@atomicLoad(bool, &c.tickless, .seq_cst)) continue;
        if (me != null and me.? == c) timer.arm(.running) else ipi.wake(c);
    }
}

/// Which CPU-time interval timer (`ITIMER_VIRTUAL` or `ITIMER_PROF`).
pub const CpuTimerKind = enum { virt, prof };

/// What is left of a CPU-time interval timer of `p` and its interval, in
/// nanoseconds (0: not set).
pub const CpuTimerState = struct { left: u64, interval: u64 };

/// Set the CPU-time interval timer `kind` of `p` to go off when it has
/// had `new.left` more nanoseconds of the time it counts (0: stop it),
/// then every `new.interval` (null: only look); returns what it was.
pub fn setCpuTimer(p: *Process, kind: CpuTimerKind, new: ?CpuTimerState) CpuTimerState {
    const hz = kclock.cycleHz();
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    const it = switch (kind) {
        .virt => &p.itimer_virt,
        .prof => &p.itimer_prof,
    };
    const counter = switch (kind) {
        .virt => &p.watch_virt,
        .prof => &p.watch_prof,
    };
    // Due and not yet sent for: a tick, as Linux tells it.
    const tick = cputime.nsToCycles(timer.NS_PER_TICK, hz);
    const before: CpuTimerState = .{
        .left = cputime.cyclesToNs(it.left(counter.load(.monotonic), tick), hz),
        .interval = cputime.cyclesToNs(it.interval, hz),
    };
    const set = new orelse return before;
    watchCpuLocked(p);
    it.set(counter.load(.monotonic), cputime.nsToCycles(set.left, hz), cputime.nsToCycles(set.interval, hz));
    rearmCpuTimersLocked(p);
    kickCpuTimersLocked(p);
    return before;
}

/// `RLIMIT_CPU` of `p` was set: look at it from now on.
pub fn cpuLimitChanged(p: *Process) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    watchCpuLocked(p);
    rearmCpuTimersLocked(p);
    kickCpuTimersLocked(p);
}

/// The name of the thread `tid` of `p` (its own, or empty for its
/// process's), copied into `buf`; null if `p` has no such thread.
pub fn threadName(p: *Process, tid: u64, buf: *[16]u8) ?[]const u8 {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id != tid) continue;
        buf.* = one.comm;
        return buf[0..one.comm_len];
    }
    return null;
}

/// The robust-list head the thread `tid` of `p` registered, null if `p`
/// has no such thread.
pub fn robustHeadOf(p: *Process, tid: u64) ?u64 {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id == tid) return one.robust_head;
    }
    return null;
}

/// Name the thread `tid` of `p` (cut to 15 bytes, as on Linux). False if
/// `p` has no such thread.
pub fn setThreadName(p: *Process, tid: u64, name: []const u8) bool {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id != tid) continue;
        const n = @min(name.len, 15);
        one.comm = @splat(0);
        @memcpy(one.comm[0..n], name[0..n]);
        one.comm_len = @intCast(n);
        return true;
    }
    return false;
}

/// The lowest thread ID of `p` above `after`, for listing its threads in
/// order (`/proc/<pid>/task`); null when there is none.
pub fn tidAfter(p: *Process, after: u64) ?u64 {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var best: ?u64 = null;
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id > after and (best == null or one.id < best.?)) best = one.id;
    }
    return best;
}

/// The nice value of the process `pid` (0: the caller), or null if there
/// is none.
pub fn getNice(pid: u64) ?i8 {
    const p = if (pid == 0) thread.current().process.? else findRetained(pid) orelse return null;
    defer if (pid != 0) release(p);
    return @atomicLoad(i8, &p.nice, .monotonic);
}

pub const NiceResult = enum { ok, no_such, not_owner, not_allowed };

/// Set the nice value of the process `pid` (0: the caller), clamped to
/// -20..19 as on Linux, if the calling thread may (Linux's
/// `set_one_prio`): `not_owner` (`EPERM`) for another user's process
/// (`cred.mayReschedule`), `not_allowed` (`EACCES`) for a lower value
/// than the target's `RLIMIT_NICE` allows without `CAP_SYS_NICE`
/// (`cred.mayNice`).
pub fn setNice(pid: u64, nice_arg: i64) NiceResult {
    const me = thread.current();
    const p = if (pid == 0) me.process.? else findRetained(pid) orelse return .no_such;
    defer if (pid != 0) release(p);
    const nice: i8 = @intCast(std.math.clamp(nice_arg, -20, 19));
    if (pid != 0 and p != me.process.?) {
        const target = credOf(p);
        if (!cred_mod.mayReschedule(&me.cred, &target)) return .not_owner;
    }
    const limit = @atomicLoad(u64, &p.other_limits[abi.RLIMIT.NICE].cur, .monotonic);
    var now = @atomicLoad(i8, &p.nice, .monotonic);
    while (true) {
        if (!cred_mod.mayNice(&me.cred, limit, now, nice)) return .not_allowed;
        now = @cmpxchgWeak(i8, &p.nice, now, nice, .monotonic, .monotonic) orelse return .ok;
    }
}

/// The run time (in TSC cycles, a running slice counted so far), waiting
/// time and time slices of `p`'s threads now (`/proc/<pid>/schedstat`).
pub fn schedTotals(p: *Process) struct { run: u64, wait: u64, slices: u64 } {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var r: @TypeOf(schedTotals(p)) = .{ .run = 0, .wait = 0, .slices = 0 };
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        // A thread on a CPU now: its slice so far counts too, as on Linux.
        r.run +|= thread.runTime(one);
        r.wait +|= @atomicLoad(u64, &one.wait_cycles, .monotonic);
        r.slices +|= @atomicLoad(u64, &one.slices, .monotonic);
    }
    return r;
}

/// The process with ID `pid`, with a reference the caller gives up with
/// `release`; null if there is none.
pub fn findRetained(pid: u64) ?*Process {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pid == pid) {
            p.refs += 1;
            return p;
        }
    }
    return null;
}

/// As `findRetained`, for `/proc`: null too for a process that has ended
/// and was waited for, which is still here while something holds it (a
/// pidfd, a thread of it on its way out). Linux has no `/proc/<pid>` once
/// `wait` has returned.
pub fn findShown(pid: u64) ?*Process {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pid != pid) continue;
        if (p.collected) return null;
        p.refs += 1;
        return p;
    }
    return null;
}

/// The process with ID `pid`, or null. Tree lock held.
pub fn byPidLocked(pid: u64) ?*Process {
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pid == pid) return p;
    }
    return null;
}

/// The lowest process ID above `prev`, or null: for listing `/proc`.
pub fn pidAfter(prev: u64) ?u64 {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var best: ?u64 = null;
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (!p.collected and p.pid > prev and (best == null or p.pid < best.?)) best = p.pid;
    }
    return best;
}

/// How many processes there are, and the highest process ID among them
/// (`/proc/loadavg`'s last two numbers).
pub fn counts() struct { alive: u64, newest: u64 } {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var alive: u64 = 0;
    var newest: u64 = 0;
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        alive += 1;
        newest = @max(newest, p.pid);
    }
    return .{ .alive = alive, .newest = newest };
}

/// What `/proc/<pid>/cmdline` gives of `p`, on the heap: its argument
/// strings as they are in its memory now, read there (`Process.args`),
/// each with its NUL, all of them, as Linux's `get_mm_cmdline` gives
/// them. (The kernel keeps no copy: arguments may be megabytes.) A
/// program that wrote over the NUL at their end (`setproctitle`) gets what
/// it wrote from the first on, up to a NUL within a page, as on Linux.
/// Empty for a process whose memory is gone, and short where its pages
/// are not there.
pub fn argsText(p: *Process) error{OutOfMemory}![]u8 {
    const range = blk: {
        const held = p.mem.lock.acquire();
        defer p.mem.lock.release(held);
        break :blk p.args;
    };
    if (range[0] >= range[1]) return heap.allocator.alloc(u8, 0);
    var last: [1]u8 = undefined;
    const retitled = user_memory.readOther(p, range[1] - 1, &last) == 1 and last[0] != 0;
    const want: usize = if (retitled) pmm.PAGE_SIZE else @intCast(range[1] - range[0]);
    const buf = try heap.allocator.alloc(u8, want);
    var got = user_memory.readOther(p, range[0], buf);
    if (retitled) {
        if (std.mem.indexOfScalar(u8, buf[0..got], 0)) |nul| got = nul + 1;
    }
    if (got == buf.len) return buf;
    defer heap.allocator.free(buf);
    return heap.allocator.dupe(u8, buf[0..got]);
}

/// What `/proc/<pid>/environ` gives of `p`, on the heap: the bytes of its
/// environment's strings as they are in its memory now, from the first
/// to past the last (`Process.args`), as Linux's `environ_read` gives
/// them. Empty for a process whose memory is gone, and short where its
/// pages are not there.
pub fn envText(p: *Process) error{OutOfMemory}![]u8 {
    const range = blk: {
        const held = p.mem.lock.acquire();
        defer p.mem.lock.release(held);
        break :blk [2]u64{ p.args[1], p.args[2] };
    };
    if (range[0] >= range[1]) return heap.allocator.alloc(u8, 0);
    const buf = try heap.allocator.alloc(u8, @intCast(range[1] - range[0]));
    const got = user_memory.readOther(p, range[0], buf);
    if (got == buf.len) return buf;
    defer heap.allocator.free(buf);
    return heap.allocator.dupe(u8, buf[0..got]);
}

/// The path of the program `p` runs (`Process.name`, what
/// `/proc/<pid>/exe` of another process links to), copied into `buf` as
/// far as it fits; its whole length. Read under the address-space lock,
/// which `execve` changes it under.
pub fn programNameOf(p: *Process, buf: []u8) usize {
    const held = p.mem.lock.acquire();
    defer p.mem.lock.release(held);
    const n = @min(p.name.len, buf.len);
    @memcpy(buf[0..n], p.name[0..n]);
    return p.name.len;
}

/// Send `sig` to the process with ID `pid` (`kill`); 0 checks only. False
/// if there is no such process, or it has ended (as a zombie it gets
/// nothing, and that is not an error on Linux: `zombie_ok`).
pub const SignalResult = enum { sent, no_such, zombie, full, not_permitted };

/// Whether the calling thread may send `sig` to `p`, whose users are
/// `target` (its own, or one thread's): Linux's `check_kill_permission`
/// (`cred.maySignal`), with `SIGCONT` allowed within the caller's
/// session besides. Signal 0 is asked as any other. A kernel thread may
/// send any. The tree lock must be held.
pub fn maySignalLocked(p: *const Process, target: *const Cred, sig: u32) bool {
    const me = thread.current();
    const sender = me.process orelse return true;
    if (cred_mod.maySignal(&me.cred, target)) return true;
    return sig == signal.SIG.CONT and p.sid == sender.sid;
}

/// Send `sig` to the process `pid` as `kill` does (`SI_USER`).
pub fn signalPid(pid: u64, sig: u32) SignalResult {
    return signalPidInfo(pid, sig, signal.fromCaller(sig, signal.SI.USER));
}

/// `signalPid` with the `siginfo` given (`rt_sigqueueinfo`), from the
/// calling process.
pub fn signalPidInfo(pid: u64, sig: u32, info: signal.SigInfo) SignalResult {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pid != pid) continue;
        if (!maySignalLocked(p, &credOf(p), sig)) return .not_permitted;
        if (p.exit_code != null) return .zombie;
        if (sig != 0) signal.sendLocked(p, null, sig, info) catch return .full;
        return .sent;
    }
    return .no_such;
}

/// Send `sig` with `info` to the thread `tid` of `p` (`rt_tgsigqueueinfo`).
pub fn signalThreadInfo(p: *Process, tid: u64, sig: u32, info: signal.SigInfo) SignalResult {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id != tid) continue;
        if (!maySignalLocked(p, &threadCredLocked(p, one), sig)) return .not_permitted;
        if (sig != 0) signal.sendLocked(p, one, sig, info) catch return .full;
        return .sent;
    }
    return .no_such;
}

/// For a panic report: every process with its threads, their states and
/// signals, printed with `print`. Takes no lock (the other CPUs are
/// stopped, and one of them may hold any): what it shows can be a moment
/// out of date, never wrong for long.
pub fn dumpForPanic(comptime print: fn (comptime []const u8, anytype) void) void {
    var p = all_processes;
    var shown: usize = 0;
    var stacks: usize = 0;
    while (p) |one| : (p = one.all_next) {
        shown += 1;
        if (shown > 64) return print("  (more processes)\n", .{});
        print("  pid {d} {s}: signals pending 0x{x}, {d} queued in all\n", .{ one.pid, one.name, one.signal_pending.load(.monotonic), one.signals_queued });
        var t = one.thread_list;
        var threads: usize = 0;
        while (t) |th| : (t = th.proc_next) {
            threads += 1;
            if (threads > 32) break;
            const where: usize = if (th.cpu) |c| c.id else 99;
            print("    thread {d}: {t}{s} cpu {d}, pending 0x{x}, blocked 0x{x}{s}\n", .{
                th.id,                                                  th.state,                           if (th.on_cpu) " on" else "",
                where,                                                  th.signal_pending.load(.monotonic), th.signal_mask,
                if (th.wait_queue != null) ", on a wait queue" else "",
            });
            if (th.syscall_now != thread.NO_SYSCALL) {
                print("      in system call {d} (its {d}th)\n", .{ th.syscall_now, th.syscalls });
            } else print("      in no system call ({d} made)\n", .{th.syscalls});
            // Where it waits in the kernel, for the first of them (a hang
            // is most often a few threads waiting for one another).
            if (th.state == .blocked and stacks < 16) {
                stacks += 1;
                thread.dumpStack(print, th);
            }
            if (th.signals_handled != 0) print("      {d} signals handled, the last at 0x{x}, {d} in a row there\n", .{ th.signals_handled, th.signal_at, th.signals_at_same });
            // Its name (".NET Finalizer", a runtime's thread), what waits
            // in its queue, and how many handlers in a row it has gone
            // into as the one before returned, without running its
            // program in between (`Thread.signals_back_to_back`).
            const queued = th.signal_queue.length(10_000);
            if (th.comm_len != 0 or queued != 0 or th.signals_back_to_back != 0) {
                print("      name \"{s}\", {d} signals queued, {d} handlers back to back\n", .{ th.comm[0..th.comm_len], queued, th.signals_back_to_back });
            }
        }
    }
}

/// Send `sig` to every process but `init` and `except` (`kill(-1)`), of
/// those the caller may signal (`maySignalLocked`). Returns how many
/// there were, those it may not signal among them, as Linux counts
/// them.
pub fn signalAll(sig: u32, except: *Process) usize {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var n: usize = 0;
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p == except or p == init_process or p.exit_code != null) continue;
        n += 1; // counted whether it may be signalled or not, as on Linux
        if (!maySignalLocked(p, &credOf(p), sig)) continue;
        if (sig != 0) signal.sendFromCallerLocked(p, null, sig) catch {};
    }
    return n;
}

/// The process that adopts orphans: `init`, once the kernel has started
/// it (`setInit`). Under the tree lock.
var init_process: ?*Process = null;

/// Make `p` the process orphans go to. Its reference is the caller's.
pub fn setInit(p: ?*Process) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    init_process = p;
}

/// The process-tree lock: see "Locking" at the top of this file.
pub var tree_lock: SpinLock = .{ .rank = .process_tree };

/// How a process is started.
pub const SpawnOptions = struct {
    /// The process starting this one.
    parent: ?*Process = null,
    /// Limits for the new process; by default the parent's, or the default
    /// limits for a process the kernel starts.
    limits: ?Limits = null,
    /// Put the stack at a random address. Off only where a test or a
    /// debugging session needs the same layout every time.
    randomize: bool = true,
    /// The program's arguments; `argv[0]` is by convention its name. Empty
    /// means the name it is started under, alone.
    argv: []const []const u8 = &.{},
    /// Its environment: strings of the form `NAME=value`.
    envp: []const []const u8 = &.{},
    /// The working directory it starts in: absolute and normalized.
    cwd: []const u8 = "/",
    /// The program's interpreter (its dynamic loader), read already: so
    /// that `buildImage`'s large frame is not on the stack while the
    /// interpreter is looked up (`execve` reads it first). Null: read
    /// there.
    interp_image: ?[]const u8 = null,
    /// The objects in the page cache of the program's file and of
    /// `interp_image`'s, if they have them (held by the caller, which is
    /// one of their mappers): their segments are mapped from them, not
    /// copied (`elf.loadAt`).
    program_object: ?*filemap.FileObject = null,
    interp_object: ?*filemap.FileObject = null,
    /// Its `RLIMIT_MEMLOCK` (soft and hard), raised for a driver program
    /// that pins more for DMA than the default, as whoever starts a
    /// user-space driver on Linux raises it; null: the default.
    memlock: ?u64 = null,
    /// Started secure (`AT_SECURE`) for its capabilities besides its IDs
    /// (`cred.exec`).
    secure: bool = false,
};

/// Count a new process against every ancestor from `parent` up. Fails,
/// changing nothing, if one of them already has as many descendants as it
/// may. The tree lock must be held.
fn chargeDescendant(parent: ?*Process) error{TooManyProcesses}!void {
    var a = parent;
    while (a) |anc| : (a = anc.parent) {
        if (anc.descendants >= anc.limits.max_descendants) return error.TooManyProcesses;
    }
    a = parent;
    while (a) |anc| : (a = anc.parent) anc.descendants += 1;
}

/// Undo `chargeDescendant`. The tree lock must be held.
fn releaseDescendant(parent: ?*Process) void {
    var a = parent;
    while (a) |anc| : (a = anc.parent) anc.descendants -= 1;
}

/// Put `child` in the child list of `child.parent`. The tree lock must be held.
fn linkChild(child: *Process) void {
    const parent = child.parent orelse return;
    child.next_sibling = parent.first_child;
    parent.first_child = child;
}

/// Take `child` out of its parent's child list. The tree lock must be held.
fn unlinkChild(child: *Process) void {
    const parent = child.parent orelse return;
    var link = &parent.first_child;
    while (link.*) |c| : (link = &c.next_sibling) {
        if (c != child) continue;
        link.* = child.next_sibling;
        child.next_sibling = null;
        return;
    }
    assert.check(.process, false, "process '{s}' is not in its parent's child list", .{child.name});
}

/// Give the children of `p`, which is exiting, to the nearest of its
/// ancestors that is a subreaper (`child_subreaper`) and not ending, as
/// Linux's `find_new_reaper`; else to `init` if `p` is one of its
/// descendants, or else to `p`'s parent (or to nobody). The adopter and
/// those above it already count them as descendants; the ancestors
/// between `p` and the adopter, which they are no longer below, stop
/// counting them and what is below them. Children that have exited
/// (zombies) nobody will collect now, nor those that go to nobody: they
/// are returned, linked through `next_sibling`, for the caller to release
/// once the lock is dropped. The tree lock must be held.
fn reparentChildren(p: *Process) ?*Process {
    const adopter: ?*Process = blk: {
        if (init_process) |init| if (init == p) break :blk null;
        var a = p.parent;
        while (a) |anc| : (a = anc.parent) {
            if (anc == init_process) break :blk anc;
            if (anc.child_subreaper and !anc.killed.load(.acquire)) break :blk anc;
        }
        break :blk p.parent;
    };
    var gone: ?*Process = null;
    while (p.first_child) |child| {
        p.first_child = child.next_sibling;
        child.next_sibling = null;
        if (child.exit_code == null) {
            // The child and the live processes below it.
            const moved = 1 + child.descendants;
            var a = p.parent;
            while (a) |anc| : (a = anc.parent) {
                if (anc == adopter) break;
                anc.descendants -|= moved;
            }
        }
        // What a live child asked to be told by when its parent ends,
        // whoever (or nobody) takes it, as Linux's `forget_original_parent`.
        if (child.exit_code == null) {
            const pdeath = child.pdeath_signal.load(.acquire);
            if (pdeath != 0) signal.sendProcessLocked(child, pdeath);
        }
        if (child.exit_code != null or adopter == null) {
            setParentLocked(child, null);
            child.next_sibling = gone;
            gone = child;
            continue;
        }
        setParentLocked(child, adopter);
        linkChild(child);
        // The adopter collects them (`waitChild`); an orphan that ended
        // already is news for it.
        if (adopter) |a| _ = a.children_changed.wakeAll();
    }
    return gone;
}

/// `PR_SET_CHILD_SUBREAPER`: whether `p` adopts what its descendants
/// leave when they end.
pub fn setChildSubreaper(p: *Process, on: bool) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    p.child_subreaper = on;
}

/// `PR_GET_CHILD_SUBREAPER`.
pub fn isChildSubreaper(p: *Process) bool {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return p.child_subreaper;
}

/// `PR_SET_PDEATHSIG`: the signal `p` gets when its parent ends, 0 for none.
pub fn setPdeathSignal(p: *Process, sig: u8) void {
    p.pdeath_signal.store(sig, .release);
}

/// `PR_GET_PDEATHSIG`.
pub fn pdeathSignal(p: *Process) u8 {
    return p.pdeath_signal.load(.acquire);
}

/// The `siginfo` of the signal `sig` (`SIGCHLD`, mostly) a parent is sent
/// when its child `p` ends with status `code`, as Linux fills it in
/// (`do_notify_parent`): `si_code` `CLD_EXITED` with the status, or
/// `CLD_KILLED` with the signal that ended it; the child's process ID and
/// real user. Programs that wait for children on a signalfd look at it:
/// `script` collects its child only for `CLD_EXITED` or `CLD_KILLED`.
/// (The times it ran, `si_utime` and `si_stime`, are left 0.)
fn childInfo(p: *const Process, sig: u32, code: u64) signal.SigInfo {
    const term = p.term_signal.load(.acquire);
    var info = signal.SigInfo.fromProcess(sig, if (term != 0) abi.CLD.KILLED else abi.CLD.EXITED, @intCast(p.pid), p.cred.uid[Cred.REAL]);
    const status: i32 = if (term != 0) @intCast(term & 0x7F) else @intCast(code & 0xFF);
    std.mem.writeInt(i32, info.fields[8..12], status, .little);
    return info;
}

/// Terminate the current process with exit status `code` (0-255; the
/// `exit_group` syscall masks it, as on Linux), all its threads with it.
///
/// Makes the other threads end and waits for them, closes its files,
/// frees its address space, hands its children to its parent, leaves the
/// process tree, records the exit status, wakes every thread waiting for
/// it and exits the current thread. If another thread is already ending
/// the process, this one just ends. Must be called from a thread that
/// belongs to a process.
pub fn exit(code: u64) noreturn {
    // Its robust mutexes first, while its memory is there and no lock held.
    @import("robust.zig").release(thread.current().process.?);
    _ = cpu.saveAndDisableInterrupts(); // never restored: we're done
    const me = thread.current();
    const p = me.process.?;
    if (p.killed.swap(true, .acq_rel)) die(); // another thread got there first
    stopAlarm(p); // its timer is in the process, which goes

    // The other threads: each ends as soon as it comes through the kernel.
    tree_lock.take();
    var t = p.thread_list;
    while (t) |other| : (t = other.proc_next) {
        if (other != me) thread.interrupt(other);
    }
    while (p.thread_count > 1) p.threads_gone.wait(&tree_lock);
    tree_lock.drop();
    // Its POSIX timers, now that no thread makes more: they are in the
    // heap, and their callbacks look at the process.
    posix_timer.deleteAll(p);

    // No thread of it writes to memory any more: no longer a mapper of the
    // files it mapped shared (`filemap.zig`), before its memory goes.
    filemap.forgetProcess(p);
    setExeObject(p, null); // its program file may be written again
    closeFiles(p); // nothing else uses them now
    leaveOwnFs(p, me);
    leaveView(p); // its mounts, if only it had them, with it: before anyone is told
    freeAddressSpace(p); // before anyone is told: the memory is back when they hear
    tree_lock.take();
    assert.check(.process, p.exit_code == null, "process '{s}' exits twice", .{p.name});
    unlinkThread(p, me);
    var gone = reparentChildren(p);
    releaseDescendant(p.parent);
    p.exit_code = code;
    if (p.parent == null) p.collected = true; // nobody is to wait for it
    p.vfork_pending = false;
    // The last of the terminal's foreground group: the terminal has none
    // now, until a shell gives it to another.
    if (p.pgid == foreground_group and !groupExistsLocked(p.pgid)) foreground_group = 0;
    // A session leader that ends takes its pseudo-terminal from the
    // session; the foreground group hears (`SIGHUP`), as on Linux.
    if (p.ctty) |tty_of| if (p.pid == p.sid and tty_of.session == p.sid) {
        if (tty_of.foreground != 0) _ = signalGroupLocked(tty_of.foreground, signal.SIG.HUP);
        detachPtyLocked(tty_of);
    };
    wakeOrphanedLocked();
    _ = p.exited.wakeAll(); // before the lock is released: the waiters are still there
    // A zombie in its parent's list until the parent collects it.
    if (p.parent) |parent| {
        _ = parent.children_changed.wakeAll();
        if (p.exit_signal != 0) signal.sendLocked(parent, null, p.exit_signal, childInfo(p, p.exit_signal, code)) catch {};
    }
    if (p == init_process) init_process = null;
    const pidfd = p.pidfd; // one attached after this sees the exit status
    tree_lock.drop();
    if (pidfd) |h| kpidfd.ended(h); // its descriptors are readable now
    // The references this process's list held to children it had to let go.
    while (gone) |c| {
        gone = c.next_sibling;
        c.next_sibling = null;
        release(c);
    }
    thread.exit();
}

/// `exit` for a process a signal ends: `wait4` says so.
pub fn exitBySignal(sig: u32) noreturn {
    const p = thread.current().process.?;
    _ = p.term_signal.cmpxchgStrong(0, sig, .acq_rel, .acquire);
    exit(128 + sig);
}

/// `exit` for a process the kernel kills for a fault it does not handle:
/// as if the fault's signal had ended it, as on Linux.
pub fn exitForFault(sig: u32) noreturn {
    const p = thread.current().process.?;
    _ = p.term_signal.cmpxchgStrong(0, sig, .acq_rel, .acquire);
    exit(EXIT_KILLED);
}

/// Take `t` out of the thread list of `p`. The tree lock must be held.
fn unlinkThread(p: *Process, t: *thread.Thread) void {
    var link = &p.thread_list;
    while (link.*) |other| : (link = &other.proc_next) {
        if (other != t) continue;
        link.* = t.proc_next;
        t.proc_next = null;
        p.thread_count -= 1;
        thread.noteLeaving(t); // under the tree lock, with the count: in one or the other
        // Its time stays the process's (`getrusage`), the slice it is in
        // included.
        p.dead_run_cycles +|= thread.runTime(t);
        p.dead_sampled.user +|= @atomicLoad(u64, &t.user_sampled, .monotonic);
        p.dead_sampled.sys +|= @atomicLoad(u64, &t.sys_sampled, .monotonic);
        p.dead_slices +|= @atomicLoad(u64, &t.slices, .monotonic);
        p.max_pages = @max(p.max_pages, p.pages);
        signal.dropThreadQueue(p, t); // signals for it alone go with it
        return;
    }
    assert.check(.process, false, "thread {d} is not in the thread list of '{s}'", .{ t.id, p.name });
}

/// End the calling thread because its process is ending: leave the
/// process's list of threads, tell the thread that waits for that, and go.
fn die() noreturn {
    @import("robust.zig").release(thread.current().process.?);
    // What it saw the filesystem by, if that was its own: given up while
    // it is still one of the process's threads.
    leaveOwnFs(thread.current().process.?, thread.current());
    _ = cpu.saveAndDisableInterrupts();
    const me = thread.current();
    const p = me.process.?;
    tree_lock.take();
    unlinkThread(p, me);
    _ = p.threads_gone.wakeAll();
    tree_lock.drop();
    thread.exit();
}

/// End the calling thread if its process is ending, and the process if
/// someone asked for that. Called where a thread is about to return to
/// its program: after a system call and after an interrupt taken in ring
/// 3. No lock may be held.
pub fn dieIfKilled() void {
    const me = thread.current();
    const p = me.process orelse return;
    if (p.killed.load(.acquire) or endsForExec(p, me)) die();
    const code = p.exit_request.load(.acquire);
    if (code != NO_REQUEST) exit(code);
}

const NO_REQUEST = std.math.maxInt(u64);

/// The program the terminal's Ctrl+C ends: the one the shell started and
/// waits for. Under the tree lock. Whoever sets it holds a reference to it
/// until it has taken it back.
var foreground: ?*Process = null;

/// Make `p` the foreground program (null: none), the one Ctrl+C sends
/// `SIGINT` to while no process group has the terminal. For the kernel's
/// tests, which have no shell. Returns the previous one.
pub fn setForeground(p: ?*Process) ?*Process {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    const before = foreground;
    foreground = p;
    return before;
}

/// A process's real-time interval timer (`ITIMER_REAL`): due at a
/// nanosecond of the monotonic clock, then every `interval` nanoseconds if
/// that is not 0, each time sending the process `SIGALRM`. Under the tree
/// lock, which its callback (in the timer interrupt) takes to send, as
/// the terminal's Ctrl+C does. `stopAlarm` waits for the callback
/// before the process goes: the timer is in the process.
pub const AlarmTimer = struct {
    timer: timer.Timer = .{ .callback = alarmFired },
    /// Nanoseconds between expirations after the first; 0: once.
    interval: u64 = 0,
    /// Each setting's number; a firing of an older one (taken out of the
    /// timer queue just before it was set again) does nothing. In the
    /// timer's `context` while armed.
    setting: u64 = 0,
    /// Armed, or taken out of the queue and not yet done with: the
    /// callback may still touch the process. Cleared by the callback as
    /// the last thing it does under the lock, or where a `cancel` took the
    /// timer out of the queue.
    outstanding: std.atomic.Value(bool) = .init(false),
    /// The process is ending: no more firings.
    stopping: bool = false,
};

fn alarmFired(t: *timer.Timer) void {
    const a: *AlarmTimer = @fieldParentPtr("timer", t);
    const p: *Process = @fieldParentPtr("alarm", a);
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (a.stopping) {
        a.outstanding.store(false, .release);
    } else if (t.context != a.setting) {
        // Set again meanwhile: armed for the new setting, or stopped.
        if (!t.armed) a.outstanding.store(false, .release);
    } else {
        signal.sendProcessLocked(p, signal.SIG.ALRM);
        if (a.interval != 0) {
            // The next of its times after now: those missed meanwhile are
            // not made up for (Linux's `hrtimer_forward`).
            const every = @max(a.interval, ALARM_LEAST_INTERVAL_NS);
            const now = kclock.nanos();
            const missed = if (now >= t.deadline) (now - t.deadline) / every else 0;
            timer.addAt(t, t.deadline +| (missed +| 1) *| every);
        } else a.outstanding.store(false, .release);
    }
}

/// The shortest time between two of an alarm's expirations: less would
/// take the CPU's every moment in timer interrupts. (Linux sets an
/// alarm again only once its signal is taken, which bounds it as well.)
const ALARM_LEAST_INTERVAL_NS: u64 = 50_000;

/// What is left of a process's alarm and its interval, in nanoseconds (0:
/// not set).
pub const AlarmState = struct { left: u64, interval: u64 };

/// Set the alarm of `p` (the caller's) to go off in `new.left` nanoseconds
/// (0: stop it) and every `new.interval` nanoseconds after (null: only
/// look); returns what it was.
pub fn setAlarm(p: *Process, new: ?AlarmState) AlarmState {
    const a = &p.alarm;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    const before: AlarmState = .{
        .left = if (a.timer.armed) @max(a.timer.deadline -| kclock.nanos(), 1) else 0,
        .interval = a.interval,
    };
    const set = new orelse return before;
    a.setting += 1;
    if (timer.cancel(&a.timer)) a.outstanding.store(false, .release);
    a.interval = set.interval;
    if (set.left != 0) {
        a.timer.context = a.setting;
        a.outstanding.store(true, .release);
        timer.addAt(&a.timer, kclock.nanos() +| set.left);
    }
    return before;
}

/// Stop the alarm of `p` for good, waiting for its callback if that has
/// started: the process is ending. No lock held.
fn stopAlarm(p: *Process) void {
    const a = &p.alarm;
    {
        const held = tree_lock.acquire();
        defer tree_lock.release(held);
        a.stopping = true;
        if (timer.cancel(&a.timer)) a.outstanding.store(false, .release);
    }
    // A callback under way finds `stopping` and says it is done. With
    // interrupts off this waits doing other CPUs' requests meanwhile
    // (`ipi.zig`), as `timer.WakeTimer.finish` does.
    while (a.outstanding.load(.acquire)) {
        ipi.poll();
        std.atomic.spinLoopHint();
    }
    // Its release of the lock is the last it touches of the process.
    const held = tree_lock.acquire();
    tree_lock.release(held);
}

/// Send `sig` to the foreground: the terminal's foreground process group,
/// if a shell has set one; else the foreground program a kernel test set
/// (`setForeground`). For the terminal's Ctrl+C (`SIGINT`), Ctrl+\
/// (`SIGQUIT`) and Ctrl+Z (`SIGTSTP`): callable from an interrupt handler
/// holding no lock. True if there was anyone to send it to.
pub fn signalForeground(sig: u32) bool {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (foreground_group != 0) return signalGroupLocked(foreground_group, sig) != 0;
    const p = foreground orelse return false;
    signal.sendProcessLocked(p, sig);
    return true;
}

/// Whether the calling process is in the background on the terminal: a
/// shell has given the terminal to a group, and not to the caller's.
pub fn inBackground() bool {
    const me = thread.current().process orelse return false;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return foreground_group != 0 and me.pgid != foreground_group;
}

/// The terminal's foreground process group (`TIOCSPGRP`), 0 for none.
/// Under the tree lock.
var foreground_group: u64 = 0;

/// Make `pgid` the terminal's foreground group (0: none), the one
/// Ctrl+C goes to (`TIOCSPGRP`).
pub fn setForegroundGroup(pgid: u64) enum { ok, no_such } {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (pgid != 0 and !groupNamedLocked(pgid, null)) return .no_such;
    foreground_group = pgid;
    return .ok;
}

/// Whether `pgid` names a process group (of the session `sid`, if
/// given): one with a process that has not been waited for, ended or
/// not. A group lasts as long as that, as on Linux, so a shell can put
/// the second program of a pipeline in the group of the first, and give
/// that group the terminal, when the first has ended already (`echo x |
/// less`).
fn groupNamedLocked(pgid: u64, sid: ?u64) bool {
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pgid == pgid and (sid == null or p.sid == sid.?)) return true;
    }
    return false;
}

/// The terminal's foreground group (0: none).
pub fn foregroundGroup() u64 {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return foreground_group;
}

/// Whether the group `pgid` has a process that has not ended.
fn groupExistsLocked(pgid: u64) bool {
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pgid == pgid and p.exit_code == null) return true;
    }
    return false;
}

/// Send `sig` to every live process of the group `pgid`; how many got it.
/// The tree lock must be held.
fn signalGroupLocked(pgid: u64, sig: u32) usize {
    return signalGroupFrom(pgid, sig, false);
}

/// `signalGroupLocked`, from the calling process (`kill`) if `by_caller`.
fn signalGroupFrom(pgid: u64, sig: u32, by_caller: bool) usize {
    var n: usize = 0;
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pgid != pgid or p.exit_code != null) continue;
        if (sig != 0) {
            if (by_caller) signal.sendFromCallerLocked(p, null, sig) catch {} else signal.sendProcessLocked(p, sig);
        }
        n += 1;
    }
    return n;
}

/// `sig` to the group `pgid` from the calling process, as the kernel's
/// own (a terminal's `SIGWINCH`, `SIGTTOU` to a background group): with
/// no permission asked; how many got it.
pub fn signalGroup(pgid: u64, sig: u32) usize {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return signalGroupFrom(pgid, sig, true);
}

/// What `kill` of a group came to: how many got the signal, and how many
/// the caller may not signal.
pub const GroupKill = struct { sent: usize, refused: usize };

/// `kill(-pgid)`: `sig` to each live process of the group `pgid` the
/// caller may signal (`maySignalLocked`).
pub fn killGroup(pgid: u64, sig: u32) GroupKill {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var out: GroupKill = .{ .sent = 0, .refused = 0 };
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pgid != pgid or p.exit_code != null) continue;
        if (!maySignalLocked(p, &credOf(p), sig)) {
            out.refused += 1;
            continue;
        }
        if (sig != 0) signal.sendFromCallerLocked(p, null, sig) catch {};
        out.sent += 1;
    }
    return out;
}

pub const GroupError = error{ NoSuchProcess, NotPermitted, Invalid };

/// `setpgid(pid, pgid)`: put the process `pid` (the caller or one of its
/// children; 0 for the caller) in the group `pgid` (0: its own ID), which
/// must be its own ID or a group of the caller's session. A session
/// leader cannot change its group.
pub fn setGroup(pid: u64, pgid: u64) GroupError!void {
    const me = thread.current().process.?;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    const target = if (pid == 0 or pid == me.pid) me else blk: {
        var c = me.first_child;
        while (c) |child| : (c = child.next_sibling) {
            // (One that has ended and is not waited for is still a
            // child with a group: as on Linux, no error.)
            if (child.pid == pid) break :blk child;
        }
        return error.NoSuchProcess;
    };
    if (target.sid != me.sid) return error.NotPermitted;
    if (target.pid == target.sid) return error.NotPermitted; // a session leader
    const want = if (pgid == 0) target.pid else pgid;
    if (want != target.pid) {
        // An existing group of the same session (one whose only
        // processes have ended and are not waited for yet is one).
        if (!groupNamedLocked(want, me.sid)) return error.NotPermitted;
    }
    target.pgid = want;
}

/// `setsid`: the caller starts a new session and group of its own, with no
/// terminal. `EPERM` (`NotPermitted`) for a group leader.
pub fn newSession() GroupError!u64 {
    const me = thread.current().process.?;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (me.pgid == me.pid) return error.NotPermitted;
    me.pgid = me.pid;
    me.sid = me.pid;
    me.ctty = null;
    return me.pid;
}

// Pseudo-terminals' sessions and foreground groups (`pty.zig`): a
// pseudo-terminal's `session` and `foreground`, and every process's
// `ctty`, are under the tree lock.

/// No process has `t` as its controlling terminal any more, and it has no
/// session. Tree lock held.
fn detachPtyLocked(t: *pty.Pty) void {
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.ctty == t) p.ctty = null;
    }
    t.session = 0;
    t.foreground = 0;
}

/// `t` is going: no process keeps a pointer to it.
pub fn forgetPty(t: *pty.Pty) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    detachPtyLocked(t);
}

/// `t`'s master was closed: the session leader whose controlling terminal
/// it was gets `SIGHUP` and `SIGCONT`, and the session loses it, as
/// Linux's hang-up does.
pub fn hangUpPty(t: *pty.Pty) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (t.session == 0) return;
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pid != t.session or p.exit_code != null or p.ctty != t) continue;
        signal.sendProcessLocked(p, signal.SIG.HUP);
        signal.sendProcessLocked(p, signal.SIG.CONT);
    }
    detachPtyLocked(t);
}

/// Send `sig` to `t`'s foreground group (Ctrl+C typed on it, a new window
/// size). True if there was anyone to send it to.
pub fn signalPtyForeground(t: *pty.Pty, sig: u32) bool {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (t.foreground == 0) return false;
    return signalGroupLocked(t.foreground, sig) != 0;
}

/// Whether `t` is the calling process's controlling terminal.
pub fn isControllingPty(t: *pty.Pty) bool {
    const me = thread.current().process orelse return false;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return me.ctty == t;
}

/// Whether the caller is in the background on `t`: it is its controlling
/// terminal, and another group is in the foreground.
pub fn inBackgroundOn(t: *pty.Pty) bool {
    const me = thread.current().process orelse return false;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return me.ctty == t and t.foreground != 0 and me.pgid != t.foreground;
}

pub const AcquireError = error{ NotLeader, HasOne, Taken };

/// Make `t` the caller's controlling terminal (`TIOCSCTTY`; opening a
/// slave without `O_NOCTTY`, which ignores the errors): the caller must
/// lead a session that has none, and `t` must be no other session's.
/// Its group becomes the foreground. Already its own: nothing to do.
/// With `steal` (`TIOCSCTTY` with 1 by a thread with `CAP_SYS_ADMIN`,
/// as Linux's `tiocsctty`) another session's is taken from it: none of
/// its processes has it any more. `readable` false (a slave opened for
/// writing only; for `TIOCSCTTY`, without `CAP_SYS_ADMIN`) refuses it
/// besides (`error.Taken`, Linux's `EPERM`).
pub fn acquirePty(t: *pty.Pty, steal: bool, readable: bool) AcquireError!void {
    const me = thread.current().process.?;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (me.ctty == t) return;
    if (me.pid != me.sid) return error.NotLeader;
    if (me.ctty != null) return error.HasOne;
    if (t.session != 0 and !steal) return error.Taken;
    if (!readable) return error.Taken;
    if (t.session != 0) detachPtyLocked(t);
    t.session = me.sid;
    t.foreground = me.pgid;
    me.ctty = t; // (its children from now on have it too)
}

/// `TIOCNOTTY`: the caller gives up `t` as its controlling terminal; a
/// session leader takes it from its whole session, and the foreground
/// group gets `SIGHUP` and `SIGCONT`. `error.NotControlling` (Linux's
/// `ENOTTY`) if it is not the caller's.
pub fn releasePty(t: *pty.Pty) error{NotControlling}!void {
    const me = thread.current().process.?;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (me.ctty != t) return error.NotControlling;
    if (me.pid != me.sid) {
        me.ctty = null;
        return;
    }
    if (t.foreground != 0) {
        _ = signalGroupLocked(t.foreground, signal.SIG.HUP);
        _ = signalGroupLocked(t.foreground, signal.SIG.CONT);
    }
    detachPtyLocked(t);
}

/// `t`'s foreground group and session (`TIOCGPGRP`, `TIOCGSID`); 0 for
/// none.
pub fn ptyGroups(t: *pty.Pty) struct { foreground: u64, session: u64 } {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return .{ .foreground = t.foreground, .session = t.session };
}

/// `TIOCSPGRP` on `t`: it must be the caller's controlling terminal
/// (`not_controlling`: `ENOTTY`) and `pgid` a group of its session
/// (`no_such`: `EPERM`).
pub fn setPtyForeground(t: *pty.Pty, pgid: u64) enum { ok, not_controlling, no_such } {
    const me = thread.current().process.?;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (me.ctty != t or t.session != me.sid) return .not_controlling;
    if (!groupNamedLocked(pgid, me.sid)) return .no_such;
    t.foreground = pgid;
    return .ok;
}

/// The caller's controlling pseudo-terminal, with a reference for an open
/// file on its slave (`/dev/tty`); null if it has none (the console is
/// then its terminal).
pub fn controllingPty() ?*pty.Pty {
    const me = thread.current().process orelse return null;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    const t = me.ctty orelse return null;
    return if (pty.tryRetain(t)) t else null;
}
/// The group or session of the process `pid` (0 for the caller).
pub fn groupOf(pid: u64, which: enum { group, session }) ?u64 {
    const me = thread.current().process.?;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var q: ?*Process = if (pid == 0) me else all_processes;
    while (q) |p| : (q = p.all_next) {
        if (pid == 0 or p.pid == pid) return if (which == .group) p.pgid else p.sid;
    }
    return null;
}

/// Whether the process group `pgid` is orphaned: no live member has a
/// parent outside the group but in the same session, so no shell is left
/// to continue it. Linux throws away the terminal's stop signals for such
/// a group (`SIGTSTP`, `SIGTTIN`, `SIGTTOU`). Tree lock held.
fn orphanedLocked(pgid: u64) bool {
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p.pgid != pgid or p.exit_code != null) continue;
        const parent = p.parent orelse continue;
        if (parent.exit_code == null and parent.pgid != pgid and parent.sid == p.sid) return false;
    }
    return true;
}

/// `orphanedLocked` for the calling process's group.
pub fn ownGroupOrphaned() bool {
    const me = thread.current().process orelse return true;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return orphanedLocked(me.pgid);
}

/// After a process has ended: a group it left orphaned that has a
/// stopped process gets `SIGHUP` and `SIGCONT`, as on Linux, so it is not
/// stopped for ever with nobody to continue it. Any stopped process will
/// do to look at, since there are few. Tree lock held.
fn wakeOrphanedLocked() void {
    var q = all_processes;
    while (q) |m| : (q = m.all_next) {
        if (m.exit_code != null or !m.stopped.load(.acquire) or !orphanedLocked(m.pgid)) continue;
        // Continued now, so the group's other members are passed over.
        _ = signalGroupLocked(m.pgid, signal.SIG.HUP);
        _ = signalGroupLocked(m.pgid, signal.SIG.CONT);
    }
}

/// Stop `p` for the signal `sig`: its threads wait on their way back to
/// the program until it is continued, and its parent hears of it
/// (`wait4` with `WUNTRACED`, and `SIGCHLD` unless it asked not to with
/// `SA_NOCLDSTOP`). With the tree lock held. Nothing for a process that is
/// stopped or ending already.
pub fn stopLocked(p: *Process, sig: u32) void {
    if (p.stopped.load(.acquire) or ending(p)) return;
    p.stopped.store(true, .release);
    p.stop_report = sig;
    p.continued_report = false;
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) thread.interrupt(one);
    if (p.parent) |parent| {
        _ = parent.children_changed.wakeAll();
        if (signal.tellsOfStops(parent)) signal.sendProcessLocked(parent, signal.SIG.CHLD);
    }
}

/// `stopLocked`, taking the tree lock.
pub fn stopProcess(p: *Process, sig: u32) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    stopLocked(p, sig);
}

/// Continue `p` if it is stopped (`SIGCONT`, as it is sent): its threads
/// go on, and its parent hears of it (`wait4` with `WCONTINUED`, and
/// `SIGCHLD` unless `SA_NOCLDSTOP`). With the tree lock held.
pub fn continueLocked(p: *Process) void {
    if (!p.stopped.load(.acquire)) return;
    p.stopped.store(false, .release);
    p.stop_report = 0;
    p.continued_report = true;
    _ = p.resumed.wakeAll();
    if (p.parent) |parent| {
        _ = parent.children_changed.wakeAll();
        if (signal.tellsOfStops(parent)) signal.sendProcessLocked(parent, signal.SIG.CHLD);
    }
}

/// Wait while the calling thread's process is stopped. Called on the way
/// back to the program, holding no lock; only the end of the process
/// (`SIGKILL`) ends the wait early: other signals stay pending until it
/// is continued, as on Linux.
pub fn waitWhileStopped() void {
    const p = thread.current().process orelse return;
    if (!p.stopped.load(.acquire)) return;
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    while (p.stopped.load(.acquire)) {
        if (!p.resumed.waitUnlessEnding(&tree_lock)) return;
    }
}

/// Send `sig` to the process `p` (`signal.sendProcessLocked`, with the
/// tree lock taken here). `p` must be alive: a reference, or the caller.
pub fn signalProcess(p: *Process, sig: u32) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    signal.sendFromCallerLocked(p, null, sig) catch {};
}

/// The thread of `p` with ID `tid`, alive, with a reference? Threads have
/// none: so this calls `f` with it under the tree lock, which keeps it
/// from being freed meanwhile. False if there is no such thread.
pub fn withThread(p: *Process, tid: u64, f: *const fn (*Process, *thread.Thread, u32) void, sig: u32) bool {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id == tid) {
            f(p, one, sig);
            return true;
        }
    }
    return false;
}

/// The CPUs the thread `tid` of `p` may run on (0 for the caller), set to
/// `set` first if that is given (`sched_setaffinity`). Null if `p` has no
/// such thread.
pub fn threadAffinity(p: *Process, tid: u64, set: ?u64) ?u64 {
    const me = thread.current();
    if (tid == 0 or tid == me.id) {
        if (set) |mask| {
            thread.setAffinity(me, mask);
            thread.moveIfNotAllowed();
        }
        return thread.affinityOf(me);
    }
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id != tid) continue;
        if (set) |mask| thread.setAffinity(one, mask);
        return thread.affinityOf(one);
    }
    return null;
}

/// Have the process `p` end with status `code`, as if it had called
/// `exit_group`, the next time one of its threads comes through the
/// kernel: at once for a thread that is running a program (it is
/// interrupted) or waiting in a way it may be woken from. What its
/// threads hold is freed by the process itself, as in any exit. A process
/// that is ending already ends as it was going to. Callable with
/// interrupts off and from any thread; `p` must be alive (a reference).
pub fn terminate(p: *Process, code: u64) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    requestExit(p, code);
}

/// End `p` because of the signal `sig` (`SIGKILL`), with the tree lock held.
pub fn requestKillLocked(p: *Process, sig: u32) void {
    if (p.killed.load(.acquire)) return;
    _ = p.term_signal.cmpxchgStrong(0, sig, .acq_rel, .acquire);
    requestExit(p, 128 + sig);
}

fn requestExit(p: *Process, code: u64) void {
    if (p.killed.load(.acquire)) return;
    _ = p.exit_request.cmpxchgStrong(NO_REQUEST, code, .acq_rel, .acquire);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) thread.interrupt(one);
}

/// Whether someone has asked `p` to end (`terminate`) or it is ending.
pub fn ending(p: *const Process) bool {
    return p.killed.load(.acquire) or p.exit_request.load(.acquire) != NO_REQUEST;
}

/// Whether `t` is to end because another thread of `p` is replacing the
/// program (`execve`).
pub fn endsForExec(p: *const Process, t: *const thread.Thread) bool {
    const by = p.exec_thread.load(.acquire) orelse return false;
    return by != t;
}

/// Terminate the calling thread with status `code` (the `exit` syscall).
/// The process's other threads go on; if there are none, the process ends
/// with that status. A thread that asked for it (`set_tid_address`, or
/// `CLONE_CHILD_CLEARTID`) has its exit announced: zero is written where
/// it said, and one thread waiting on that address as a futex is woken.
/// That is how `pthread_join` finds out.
pub fn exitThread(code: u64) noreturn {
    const me = thread.current();
    const p = me.process.?;
    @import("robust.zig").release(p); // the mutexes it dies holding
    // What it saw the filesystem by, if that was its own, goes with it
    // (the last thread's once the process's files are closed: `exit`).
    if (@atomicLoad(u32, &p.thread_count, .acquire) > 1) leaveOwnFs(p, me);
    // Announced while it is still one of the process's threads: the
    // process cannot end, and its memory cannot go, before the thread has
    // left the list below, so its memory is there to write to. (Announced
    // after leaving, with the lock released, the thread could lose its
    // CPU here while another ended the process and freed the address
    // space: it then wrote to memory that was gone, or was given a CPU
    // again in a process without one.) Announced also when it turns out
    // to be the last, or the process to be ending: as on Linux.
    if (me.clear_child_tid != 0) {
        const zero: u32 = 0;
        uaccess.copyToUser(me.clear_child_tid, std.mem.asBytes(&zero)) catch {};
        // Both kinds: a C library may wait on it either way.
        const own = futex.privateKey(p, me.clear_child_tid);
        _ = futex.wake(own, 1, futex.ANY);
        const shared = user_memory.futexKey(p, me.clear_child_tid, false);
        if (!std.meta.eql(shared, own)) _ = futex.wake(shared, 1, futex.ANY);
    }
    {
        // Interrupts off from before it leaves the list until it is gone
        // (as in `die`): once it is not counted, the thread that ends the
        // process waits for it no longer, so it must not be taken off its
        // CPU and put back on one.
        const flags = cpu.saveAndDisableInterrupts();
        tree_lock.take();
        const last = p.thread_count == 1;
        if (!last and !p.killed.load(.acquire)) {
            unlinkThread(p, me);
            // An `execve` or an `exit` of another thread may wait for this
            // one to be gone, and it goes by itself here.
            _ = p.threads_gone.wakeAll();
            tree_lock.drop();
            thread.exit();
        }
        tree_lock.drop();
        cpu.restoreInterrupts(flags);
    }
    exit(code); // the last thread, or the process is ending anyway
}

/// Flags of `clone` (Linux's values).
pub const CLONE = struct {
    pub const VM = 0x100;
    pub const FS = 0x200;
    pub const FILES = 0x400;
    pub const SIGHAND = 0x800;
    pub const THREAD = 0x10000;
    pub const SYSVSEM = 0x40000;
    pub const VFORK = 0x4000;
    pub const SETTLS = 0x80000;
    pub const PARENT_SETTID = 0x100000;
    pub const CHILD_CLEARTID = 0x200000;
    pub const DETACHED = 0x400000;
    pub const CHILD_SETTID = 0x1000000;
    /// A pidfd for the new process, in the caller (`pidfd.zig`).
    pub const PIDFD = 0x1000;
    /// The new process in a mount table of its own (`view.unshared`).
    pub const NEWNS = 0x20000;
    /// What makes a `clone` a new thread of the calling process.
    pub const THREAD_FLAGS = VM | SIGHAND | THREAD;
};

/// What `cloneThread` needs to know about the new thread.
pub const CloneArgs = struct {
    flags: u64,
    /// `CLONE_NEWNS`: the view the new process starts with, made for it
    /// (`view.unshared`), which it holds for itself; null: its parent's.
    view: ?*kview.View = null,
    /// The stack pointer it starts with; 0 for its creator's.
    stack: u64,
    parent_tid: u64,
    child_tid: u64,
    tls: u64,
    /// `CLONE_PIDFD`: the handle the new process is to have (`pidfd.zig`),
    /// and the open file on it, already in the caller's table, which the
    /// child's copy of the table leaves out.
    pidfd: ?*kpidfd.Handle = null,
    pidfd_file: ?*open_file.OpenFile = null,
};

/// Make a new thread in the calling thread's process (`clone` with
/// `CLONE_VM | CLONE_SIGHAND | CLONE_THREAD`). It starts as if it had just
/// returned from the same `clone` call with result 0: with a copy of the
/// caller's registers `frame` and extended state, on the stack `args.stack`,
/// and with the caller's FS base unless `CLONE_SETTLS` gives it its own.
/// Returns the new thread's ID.
pub fn cloneThread(frame: *const arch_syscall.Frame, args: CloneArgs) error{ OutOfMemory, Fault, BadAddress, ProcessEnding, ViewChanged }!usize {
    const me = thread.current();
    const p = me.process.?;
    if (args.flags & CLONE.SETTLS != 0 and args.tls >= vmm.USER_END) return error.BadAddress;

    // Until the thread has an ID, an error takes it back here; after that
    // it is taken back by hand below (`discard`).
    var unnumbered = true;
    // What it sees the filesystem by: its creator's, or a copy of its own.
    const own_fs = try fsForThread(p, me, &args);
    errdefer if (own_fs) |o| dropFs(p, o);
    const t = try thread.create(cloneStart, p);
    errdefer if (unnumbered) thread.destroy(t);
    const start_frame = try heap.allocator.create(arch_syscall.Frame);
    errdefer if (unnumbered) heap.allocator.destroy(start_frame);
    start_frame.* = frame.*;
    start_frame.rax = 0; // what `clone` returns in the new thread
    if (args.stack != 0) start_frame.rsp = args.stack;
    t.user_frame = start_frame;
    const bases = thread.userBases(); // as the program has them now
    t.fs_base = if (args.flags & CLONE.SETTLS != 0) args.tls else bases.fs;
    t.gs_base = bases.gs;
    t.signal_mask = me.signal_mask;
    t.affinity = thread.affinityOf(me); // as on Linux, a new thread's is its creator's
    t.timer_slack_ns = me.timer_slack_ns; // and its timer slack
    inheritCred(t, me); // its creator's users and groups, as on Linux
    t.comm = me.comm; // a new thread has its creator's name, as on Linux
    t.comm_len = me.comm_len;
    if (args.flags & CLONE.CHILD_CLEARTID != 0) t.clear_child_tid = args.child_tid;
    // The extended state as it is now, in the registers.
    if (t.fpuArea()) |area| {
        const flags = cpu.saveAndDisableInterrupts();
        fpu.saveCurrent(area);
        cpu.restoreInterrupts(flags);
    }

    // The ID is needed before the thread runs: both may be told it in memory.
    const tid = thread.assignId(t);
    unnumbered = false;
    const tid32: u32 = @truncate(tid);
    const told = blk: {
        if (args.flags & CLONE.PARENT_SETTID != 0) uaccess.copyToUser(args.parent_tid, std.mem.asBytes(&tid32)) catch break :blk false;
        if (args.flags & CLONE.CHILD_SETTID != 0) uaccess.copyToUser(args.child_tid, std.mem.asBytes(&tid32)) catch break :blk false;
        break :blk true;
    };
    const held = tree_lock.acquire();
    // A view of its own was copied before the thread could be seen: a
    // narrowing of the process's views since then passed it by.
    const stale = if (own_fs) |o| !fsStands(p, me, o, &args) else false;
    if (!told or stale or p.killed.load(.acquire)) {
        tree_lock.release(held);
        heap.allocator.destroy(start_frame);
        thread.discard(t);
        return if (!told) error.Fault else if (p.killed.load(.acquire)) error.ProcessEnding else error.ViewChanged;
    }
    p.refs += 1; // the thread's, given up when it is freed
    t.own_fs = own_fs;
    t.proc_next = p.thread_list;
    p.thread_list = t;
    p.thread_count += 1;
    thread.start(t);
    tree_lock.release(held);
    return tid;
}

/// First kernel code of a thread made by `cloneThread` or `forkProcess`:
/// take the registers it was given and go to ring 3 with them. A child of
/// `fork` first writes its ID where `CLONE_CHILD_SETTID` asked, in its own
/// memory, as Linux's `schedule_tail` does: as a write of its program's
/// would, so that a page still shared copy-on-write, or a page of a
/// private mapping of a file not written yet, gets its own copy first,
/// and an address it may not write is let be.
fn cloneStart() void {
    const me = thread.current();
    if (me.set_child_tid != 0) {
        const tid: u32 = @truncate(me.id);
        uaccess.copyToUser(me.set_child_tid, std.mem.asBytes(&tid)) catch {};
        me.set_child_tid = 0;
    }
    const given: *arch_syscall.Frame = @ptrCast(@alignCast(me.user_frame.?));
    const frame = given.*; // on this thread's kernel stack, which stays
    heap.allocator.destroy(given);
    me.user_frame = null;
    arch_syscall.enterUserFrame(&frame);
}

/// Collect `child`, which the caller has waited for and holds a reference
/// to, from its parent's list if it is still there as a zombie: for the
/// kernel's own code that starts and waits for a child of a process.
pub fn reap(child: *Process) void {
    const drop = blk: {
        const held = tree_lock.acquire();
        defer tree_lock.release(held);
        if (child.exit_code == null) break :blk false;
        if (child.parent == null) break :blk false;
        unlinkChild(child);
        child.collected = true;
        setParentLocked(child, null);
        break :blk true;
    };
    if (drop) release(child);
}

/// What `waitChild` is to report besides children that ended.
pub const WaitFor = struct {
    /// Report `none_yet` instead of waiting (`WNOHANG`).
    nohang: bool = false,
    /// Children that ended (what `wait4` always reports; `waitid`'s `WEXITED`).
    exited: bool = true,
    /// Leave what is reported to be reported again (`waitid`'s `WNOWAIT`).
    nowait: bool = false,
    /// Children that stopped (`WUNTRACED`).
    stopped: bool = false,
    /// Children that were continued (`WCONTINUED`).
    continued: bool = false,
};

/// What `waitChild` found.
pub const WaitResult = union(enum) {
    /// A child that ended, stopped or was continued: its process ID and
    /// the status `wait4` reports (`(code << 8)`, the signal that ended
    /// it, `(sig << 8) | 0x7f` for a stop, `0xffff` for a continue).
    exited: struct { pid: usize, status: u32, how: How = .exited, cpu: cputime.Split = .{}, max_pages: u64 = 0 },
    /// Children there are, and none has ended (`WNOHANG`).
    none_yet,
    /// No child matches.
    no_child,
    /// The thread was interrupted (a signal, or its process is ending).
    interrupted,
};

/// How a reported child got there (`waitid`'s `si_code`).
pub const How = enum { exited, killed, stopped, continued };

/// `wait4`: wait for a child of the calling process to end and collect
/// it, or, as `how` asks, to stop or be continued. `pid` -1 means any
/// child; a positive one, that child; 0, any in the caller's process
/// group; below -1, any in the group `-pid`.
pub fn waitChild(pid: i64, how: WaitFor) WaitResult {
    const me = thread.current().process.?;
    // The user and system time of the child collected, its children's included.
    var used: cputime.Split = .{};
    const found: *Process = blk: {
        const held = tree_lock.acquire();
        defer tree_lock.release(held);
        while (true) {
            var any = false;
            const group: ?u64 = if (pid == 0) me.pgid else if (pid < -1) @intCast(-pid) else null;
            var c = me.first_child;
            while (c) |child| : (c = child.next_sibling) {
                if (pid > 0 and child.pid != @as(u64, @intCast(pid))) continue;
                if (group) |g| if (child.pgid != g) continue;
                any = true;
                if (how.exited and child.exit_code != null) {
                    if (how.nowait) {
                        const sig = child.term_signal.load(.acquire);
                        return .{ .exited = .{
                            .pid = child.pid,
                            .status = if (sig != 0) sig else @as(u32, @intCast(child.exit_code.? & 0xFF)) << 8,
                            .how = if (sig != 0) .killed else .exited,
                        } };
                    }
                    unlinkChild(child);
                    child.collected = true;
                    setParentLocked(child, null);
                    // What it used, and what its children did, is ours now.
                    const own = cputime.adjust(&child.cpu_told, child.dead_run_cycles, child.dead_sampled);
                    used = .{ .user = own.user +| child.children_cpu.user, .sys = own.sys +| child.children_cpu.sys };
                    me.children_cpu.user +|= used.user;
                    me.children_cpu.sys +|= used.sys;
                    me.children_slices += child.dead_slices + child.children_slices;
                    me.children_max_pages = @max(me.children_max_pages, @max(child.max_pages, child.children_max_pages));
                    break :blk child;
                }
                if (how.stopped and child.stop_report != 0) {
                    const sig = child.stop_report;
                    if (!how.nowait) child.stop_report = 0;
                    return .{ .exited = .{ .pid = child.pid, .status = (sig << 8) | 0x7f, .how = .stopped } };
                }
                if (how.continued and child.continued_report) {
                    if (!how.nowait) child.continued_report = false;
                    return .{ .exited = .{ .pid = child.pid, .status = 0xffff, .how = .continued } };
                }
            }
            if (!any) return .no_child;
            if (how.nohang) return .none_yet;
            if (!me.children_changed.waitKillable(&tree_lock)) return .interrupted;
        }
    };
    const sig = found.term_signal.load(.acquire);
    const status: u32 = if (sig != 0) sig else @as(u32, @intCast(found.exit_code.? & 0xFF)) << 8;
    const child_pid = found.pid;
    const most = @max(found.max_pages, found.children_max_pages);
    release(found); // the list's reference
    return .{ .exited = .{ .pid = child_pid, .status = status, .how = if (sig != 0) .killed else .exited, .cpu = used, .max_pages = most } };
}

/// The parent's process ID, or 0 for a process with none.
pub fn parentPid(p: *Process) usize {
    return p.parent_pid.load(.acquire); // no lock: `getppid` is called often
}

/// Make `parent` the parent of `child` (null: none), and its ID what
/// `getppid` says. Tree lock held.
fn setParentLocked(child: *Process, parent: ?*Process) void {
    child.parent = parent;
    child.parent_pid.store(if (parent) |q| q.pid else 0, .release);
}

/// Make a new process that is a copy of the calling one (`fork`, and
/// `clone` without `CLONE_THREAD`). It has a copy of the caller's memory
/// (its pages shared copy-on-write: `vmm.copyUserSpace`), of its
/// descriptors (sharing their open files), its working directory, its
/// signal actions and limits, and one thread that starts as if it had
/// just returned from the same call with result 0, with the caller's
/// registers, extended state, FS and GS base and signal mask.
///
/// `CLONE_VM` (with `CLONE_VFORK`, which is how `vfork` and
/// `posix_spawn` use it) gets a copy too, not the same memory: what the
/// child writes before `execve` stays its own. `CLONE_VFORK` holds the
/// caller until the child calls `execve` or ends. `CLONE_SETTLS`,
/// `CLONE_PARENT_SETTID`, `CLONE_CHILD_SETTID` and `CLONE_CHILD_CLEARTID`
/// work as for threads. `exit_signal` goes to this process when the
/// child ends. Returns the child's process ID.
pub fn forkProcess(frame: *const arch_syscall.Frame, args: CloneArgs, exit_signal: u32) error{ OutOfMemory, Fault, BadAddress, TooManyProcesses, Interrupted, ViewChanged }!usize {
    const me = thread.current();
    const parent = me.process.?;
    if (args.flags & CLONE.SETTLS != 0 and args.tls >= vmm.USER_END) return error.BadAddress;

    const root = try vmm.createAddressSpace();
    errdefer vmm.destroyAddressSpace(root);
    var mem: user_memory.UserMemory = .{};
    errdefer mem.regions.deinit(heap.allocator);
    const copied = try copyMemory(parent, root, &mem);
    const pages = copied + kstack.STACK_PAGES;
    if (pages > parent.limits.max_pages) return error.OutOfMemory;

    const child = try heap.allocator.create(Process);
    errdefer heap.allocator.destroy(child);
    const name = try heap.allocator.dupe(u8, parent.name);
    errdefer heap.allocator.free(name);

    // Descriptors: the same open files, each with a reference more.
    const fds = try copyDescriptors(parent, args.pidfd_file);
    const files = fds.files;
    const cloexec = fds.cloexec;
    var cwd = fds.cwd; // (another, if the parent's is by the time the child is one of the processes)
    errdefer vfs.dirs.release(cwd);
    errdefer heap.allocator.free(cloexec);
    errdefer heap.allocator.free(files);
    var files_given = false;
    errdefer if (!files_given) for (files) |slot| if (slot) |of| open_file.unref(of);

    initChild(child, parent, root, name, pages, exit_signal, args.flags & CLONE.VFORK != 0, &mem);
    // What it holds of its parent's, given back if it is not to be.
    errdefer {
        if (child.view) |v| kview.release(v);
        if (child.net) |g| releaseNetGrant(g);
    }
    // A view made for it in place of its parent's (`CLONE_NEWNS`).
    if (args.view) |own| {
        if (child.view) |v| kview.release(v);
        kview.retain(own);
        child.view = own;
    }
    child.files = files;
    child.fd_info = cloexec;
    child.cwd = cwd;
    child.signal_actions = try newActions(null);
    errdefer heap.allocator.destroy(child.signal_actions);
    if (parent.exec_name.len != 0) {
        child.exec_name = try heap.allocator.dupe(u8, parent.exec_name);
    }
    // At the top level, so it also covers the errors below it (an errdefer
    // inside a block only covers errors returned from that block).
    errdefer if (child.exec_name.len != 0) heap.allocator.free(child.exec_name);
    {
        const held = parent.signal_lock.acquire();
        defer parent.signal_lock.release(held);
        @memcpy(child.signal_actions, parent.signal_actions); // (not by assignment: that copies 2 KiB through the stack)
    }

    // Until the thread has an ID, an error takes it back here; after that,
    // by hand below.
    var unnumbered = true;
    const made = try newChildThread(child, frame, args, me);
    const t = made[0];
    const start_frame = made[1];
    errdefer if (unnumbered) {
        heap.allocator.destroy(start_frame);
        thread.destroy(t);
    };

    const tid = thread.assignId(t);
    unnumbered = false;
    const tid32: u32 = @truncate(tid);
    // Told in the parent's memory now, and in the child's by the child as
    // it starts (`cloneStart`).
    if (args.flags & CLONE.PARENT_SETTID != 0) uaccess.copyToUser(args.parent_tid, std.mem.asBytes(&tid32)) catch {};
    if (args.flags & CLONE.CHILD_SETTID != 0) t.set_child_tid = args.child_tid;

    // A mapper of the files' objects its regions map (`filemap.zig`)
    // before it runs: its writes to them are then always found.
    filemap.addChild(child) catch {
        heap.allocator.destroy(start_frame);
        thread.discard(t);
        return error.OutOfMemory;
    };

    var stale: StaleFs = .{};
    var view_changed = false;
    var parent_ending = false;
    const charged = blk: {
        const held = tree_lock.acquire();
        defer tree_lock.release(held);
        // From here it is one of the processes a `pivot_root` of its
        // table finds: with what its parent sees the filesystem by now.
        // Not for a process that is to end (`SIGKILL`, `endSession`): a
        // child made after the signal would be left behind. Under the tree
        // lock, which the signal is sent under too.
        if (ending(parent)) {
            parent_ending = true;
            break :blk false;
        }
        if (!forkFsStands(parent, me, child, args.view, &stale)) {
            view_changed = true;
            break :blk false;
        }
        chargeDescendant(parent) catch break :blk false;
        linkChild(child);
        registerLocked(child);
        live += 1;
        child.pid = tid;
        if (args.pidfd) |h| kpidfd.attachLocked(h, child);
        child.pgid = parent.pgid;
        child.sid = parent.sid;
        child.ctty = parent.ctty;
        child.thread_list = t;
        child.thread_count = 1;
        // Its supplementary groups, the forking thread's (its thread holds
        // a reference of its own, `inheritCred`).
        if (me.groups) |g| g.retain();
        child.groups = me.groups;
        // It runs its parent's program file, denied writers as long as it
        // does (as Linux's `dup_mm_exe_file`).
        setExeObject(child, parent.exe_object);
        files_given = true;
        thread.start(t);
        break :blk true;
    };
    if (stale.view) |v| kview.release(v);
    if (stale.cwd) |d| {
        vfs.dirs.release(d);
        cwd = stale.now.?; // (for the way out of a child that is not to be)
    }
    if (!charged) {
        // Freed outside the tree lock; the rest goes with the errdefers.
        filemap.forgetProcess(child);
        heap.allocator.destroy(start_frame);
        thread.discard(t);
        return if (view_changed) error.ViewChanged else if (parent_ending) error.Interrupted else error.TooManyProcesses;
    }

    if (child.vfork_pending) waitForVfork(child);
    return tid;
}

/// Hold the calling thread until `child`, made by `vfork`, has called
/// `execve` or ended. It cannot be freed meanwhile: its exit wakes this
/// wait before anyone can collect it.
noinline fn waitForVfork(child: *Process) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    while (child.vfork_pending) {
        if (!child.exited.waitUnlessEnding(&tree_lock)) break;
    }
}

/// The fields of `forkProcess`'s child that come from its parent. Not
/// inlined, as `copyMemory`.
noinline fn initChild(child: *Process, parent: *Process, root: u64, name: []const u8, pages: u64, exit_signal: u32, vfork: bool, mem: *const user_memory.UserMemory) void {
    const view = viewOf(parent); // the forking thread's, as its working directory and mask
    child.* = .{
        .root = root,
        .entry = parent.entry,
        .stack_top = parent.stack_top,
        .entry_rsp = parent.entry_rsp,
        .args = parent.args,
        .name = name,
        .limits = parent.limits,
        .other_limits = parent.other_limits,
        .umask = .init(umaskOf(parent).load(.monotonic)),
        .audit = .init(parent.audit.load(.acquire)),
        .cred = thread.current().cred, // the forking thread's, as on Linux
        .view = blk: {
            if (view) |v| kview.retain(v);
            break :blk view;
        },
        .net = blk: {
            if (parent.net) |g| _ = g.refs.fetchAdd(1, .monotonic);
            break :blk parent.net;
        },
        .pages = pages,
        .parent = parent,
        .parent_pid = .init(parent.pid),
        .refs = 2, // the thread's and the parent's list's
        .start_ticks = timer.now(),
        .exit_signal = exit_signal,
        .vfork_pending = vfork,
        .mem = mem.*,
    };
    // Its `RLIMIT_CPU` is its parent's, against its own time, from none;
    // the CPU-time interval timers are not given to it, as on Linux.
    // (Nobody else sees it yet: no lock.)
    rearmCpuTimersLocked(child);
}

/// `forkProcess`'s thread for the child: made, not started, with the
/// registers `frame` (returning 0), the stack, the FS and GS base, the
/// signal mask and alternate stack and the extended state of `me`. Not
/// inlined, as `copyMemory`.
noinline fn newChildThread(child: *Process, frame: *const arch_syscall.Frame, args: CloneArgs, me: *thread.Thread) error{OutOfMemory}!struct { *thread.Thread, *arch_syscall.Frame } {
    const t = try thread.create(cloneStart, child);
    errdefer thread.destroy(t);
    const start_frame = try heap.allocator.create(arch_syscall.Frame);
    start_frame.* = frame.*;
    start_frame.rax = 0;
    if (args.stack != 0) start_frame.rsp = args.stack;
    t.user_frame = start_frame;
    const bases = thread.userBases();
    t.fs_base = if (args.flags & CLONE.SETTLS != 0) args.tls else bases.fs;
    t.gs_base = bases.gs;
    t.signal_mask = me.signal_mask;
    t.signal_stack = me.signal_stack;
    t.affinity = thread.affinityOf(me); // as on Linux, a new thread's is its creator's
    t.timer_slack_ns = me.timer_slack_ns; // and its timer slack
    inheritCred(t, me); // its creator's users and groups, as on Linux
    t.comm = me.comm; // the name it was made with, as on Linux
    t.comm_len = me.comm_len;
    // A forked child keeps its registration (its copy of the area); one
    // that shares the parent's memory does not, as on Linux.
    if (args.flags & CLONE.VM == 0) t.rseq = me.rseq;
    if (args.flags & CLONE.CHILD_CLEARTID != 0) t.clear_child_tid = args.child_tid;
    if (t.fpuArea()) |area| {
        const flags = cpu.saveAndDisableInterrupts();
        fpu.saveCurrent(area);
        cpu.restoreInterrupts(flags);
    }
    return .{ t, start_frame };
}

/// `forkProcess`'s copy of the memory of `parent` into the empty address
/// space `root`: the regions and the pages, at one moment (under the
/// address-space lock). Returns the pages and tables `root` took. Not
/// inlined: it keeps its locals off `forkProcess`'s frame.
noinline fn copyMemory(parent: *Process, root: u64, mem: *user_memory.UserMemory) error{OutOfMemory}!usize {
    // The regions' room first (it needs memory, and the lock is a
    // spinlock), then everything at once under the lock.
    var room: usize = 0;
    while (true) {
        {
            const held = parent.mem.lock.acquire();
            defer parent.mem.lock.release(held);
            if (mem.regions.list.capacity >= parent.mem.regions.list.items.len) {
                mem.regions.list.clearRetainingCapacity();
                mem.regions.list.appendSliceAssumeCapacity(parent.mem.regions.list.items);
                // What `MADV_DONTFORK` left out is not the child's at all;
                // what `MADV_WIPEONFORK` marked is, but its pages are not
                // copied, so the child reads zeroes there.
                const leave_out = mem.regions.anyUncopied();
                if (mem.regions.anyDontFork()) mem.regions.dropDontFork();
                // Locks are the parent's alone (mlock(2): not inherited).
                mem.regions.unlockAll();
                mem.regions.holdAll(); // the child's regions hold what the parent's do (memory objects)
                mem.brk_start = parent.mem.brk_start;
                mem.brk_end = parent.mem.brk_end;
                mem.mmap_top = parent.mem.mmap_top;
                // (An empty space has nothing mapped already.)
                const skip: ?vmm.Skip = if (leave_out) .{ .ctx = &parent.mem.regions, .in = user_memory.uncopiedIn } else null;
                return vmm.copyUserSpace(parent.root, root, skip) catch error.OutOfMemory;
            }
            room = parent.mem.regions.list.items.len + 8;
        }
        try mem.regions.list.ensureTotalCapacity(heap.allocator, room);
    }
}

/// `forkProcess`'s copy of the descriptor table and working directory of
/// `parent`: the same open files, each with a reference more, and the
/// same working directory (the object, held once more: nothing of it is
/// copied). `skip` (the pidfd `clone` is making for the child) is left
/// out, as Linux puts that descriptor in only after the copy. Not
/// inlined, as `copyMemory`.
noinline fn copyDescriptors(parent: *Process, skip: ?*open_file.OpenFile) error{OutOfMemory}!struct { files: []?*open_file.OpenFile, cloexec: []Fd, cwd: *vfs.Dir } {
    var files: []?*open_file.OpenFile = &.{};
    var cloexec: []Fd = &.{};
    while (true) {
        const want = blk: {
            const held = parent.files_lock.acquire();
            defer parent.files_lock.release(held);
            if (files.len == parent.files.len) {
                @memcpy(files, parent.files);
                @memcpy(cloexec, parent.fd_info);
                for (files) |*slot| if (slot.*) |of| {
                    if (of == skip) slot.* = null else open_file.retain(of);
                };
                return .{ .files = files, .cloexec = cloexec, .cwd = vfs.dirs.retain(cwdSlot(parent).*.?) };
            }
            break :blk parent.files.len;
        };
        heap.allocator.free(files);
        heap.allocator.free(cloexec);
        files = &.{};
        cloexec = &.{};
        files = try heap.allocator.alloc(?*open_file.OpenFile, want);
        cloexec = heap.allocator.alloc(Fd, want) catch |e| {
            heap.allocator.free(files);
            return e;
        };
    }
}

/// Wait for `p` to exit and return its exit status, giving up the caller's
/// reference: `p` must not be used afterwards. Returns at once if it has
/// already exited, however long ago. Several threads may wait for the same
/// process, each with a reference of its own (`retain`).
pub fn wait(p: *Process) u64 {
    const code = blk: {
        const held = tree_lock.acquire();
        defer tree_lock.release(held);
        while (p.exit_code == null) p.exited.wait(&tree_lock);
        break :blk p.exit_code.?;
    };
    release(p);
    return code;
}

/// Take another reference to `p`, for a second thread that will `wait` for
/// it or look at it. The caller must already hold one.
pub fn retain(p: *Process) void {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    assert.check(.process, p.refs > 0, "retaining process '{s}', which has no references", .{p.name});
    p.refs += 1;
}

/// Give up a reference to `p` without waiting for it. The process runs on
/// regardless; its structure is freed when the last reference is gone.
pub fn release(p: *Process) void {
    const pidfd = blk: {
        const held = tree_lock.acquire();
        defer tree_lock.release(held);
        assert.check(.process, p.refs > 0, "releasing process '{s}', which has no references", .{p.name});
        p.refs -= 1;
        if (p.refs > 0) return;
        assert.check(.process, p.exit_code != null and p.root == 0, "freeing process '{s}' while it is alive", .{p.name});
        assert.check(.process, p.exited.waiting() == 0 and p.first_child == null, "freeing process '{s}' that others still point at", .{p.name});
        unregisterLocked(p);
        live -= 1;
        break :blk kpidfd.forgetLocked(p); // its pidfds refer to nothing now
    };
    if (pidfd) |h| kpidfd.put(h);
    // Nobody else has a reference, so nobody else can reach it.
    signal.dropProcessQueue(p);
    if (p.view) |v| kview.release(v);
    if (p.net) |g| releaseNetGrant(g);
    if (p.groups) |g| g.release(heap.allocator);
    if (p.signal_actions != &none_set) heap.allocator.destroy(p.signal_actions);
    if (p.exec_name.len != 0) {
        heap.allocator.free(p.exec_name);
    }
    heap.allocator.free(p.name);
    heap.allocator.destroy(p);
}

/// Whether `tid` is a thread of `p` that has not exited.
pub fn hasThread(p: *Process, tid: u64) bool {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id == tid) return true;
    }
    return false;
}

/// Threads of processes that have exited and are still on their way out:
/// what will be freed soon (for tests that measure memory).
pub fn dyingThreads() usize {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var n: usize = 0;
    var p = all_processes;
    while (p) |one| : (p = one.all_next) {
        if (one.exit_code != null) n += one.thread_count;
    }
    return n;
}

/// Number of `Process` structures that exist: processes that run, and
/// exited ones somebody still holds a reference to.
pub fn liveCount() usize {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    return live;
}

// Guarded by the tree lock.
var live: usize = 0;

/// Close every open file of `p` and free its descriptor table. No thread
/// of it uses them: the caller is the process's last thread.
fn closeFiles(p: *Process) void {
    if (p.record_locks.load(.acquire)) @import("reclock.zig").releaseOwner(.{ .process = p.pid }, null);
    // (Taken out under the lock: a `pivot_root` of its table, and
    // `/proc/<pid>/fd` and `cwd`, look at another process's.)
    const files, const info, const cwd = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        const taken = .{ p.files, p.fd_info, p.cwd };
        p.files = &.{};
        p.fd_info = &.{};
        p.cwd = null;
        break :blk taken;
    };
    for (files) |slot| {
        if (slot) |of| open_file.unref(of);
    }
    heap.allocator.free(files);
    heap.allocator.free(info);
    if (cwd) |d| vfs.dirs.release(d);
}

/// Make the descriptor table of `p` at least `slots` long (at most
/// `MAX_FILES`), keeping what is in it. False if there is no memory for it.
/// The new table is allocated without the lock and put in place with it;
/// if another thread has made the table long enough meanwhile, that one
/// stays.
pub fn growFiles(p: *Process, slots: usize) bool {
    std.debug.assert(slots <= MAX_FILES);
    var want: usize = FILES_INITIAL;
    while (want < slots) want *= 2;
    const new = heap.allocator.alloc(?*open_file.OpenFile, want) catch return false;
    const new_flags = heap.allocator.alloc(Fd, want) catch {
        heap.allocator.free(new);
        return false;
    };
    const old, const old_flags = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        if (p.files.len >= want) break :blk .{ new, new_flags }; // not needed after all
        @memcpy(new[0..p.files.len], p.files);
        @memset(new[p.files.len..], null);
        @memcpy(new_flags[0..p.files.len], p.fd_info);
        @memset(new_flags[p.files.len..], .{});
        const before = .{ p.files, p.fd_info };
        p.files = new;
        p.fd_info = new_flags;
        break :blk before;
    };
    heap.allocator.free(old);
    heap.allocator.free(old_flags);
    return true;
}

/// The file at the absolute path `path`, symbolic links followed: what
/// `/bin/sh` or `/lib64/ld-linux-x86-64.so.2` is, as the calling
/// process's view shows it (`view.zig`). Released with `vfs.release`.
/// `error.FileNotFound`, `error.OutOfMemory`, and `error.AccessDenied`
/// where a directory on the way may not be searched by the caller (or a
/// link at its end may not be followed: `vfs.walk`).
///
/// (Its frame is on the stack under the walk, deep in an `execve`: what
/// comes before and after the walk is done in functions of their own.)
pub fn lookupFollowing(path: []const u8) error{ FileNotFound, OutOfMemory, AccessDenied }!vfs.Node {
    return lookupFollowingWith(path, null, false);
}

/// `lookupFollowing`; with `run`, of a file to be run (a script's
/// interpreter, a program's dynamic loader): `error.AccessDenied` for one
/// under a `noexec` mount, as Linux's `do_open_execat` refuses it
/// (`may_open`, before the file's own permission). With `nosuid`, whether
/// the mount the walk came to has `MS_NOSUID`, there.
fn lookupFollowingWith(path: []const u8, nosuid: ?*bool, run: bool) error{ FileNotFound, OutOfMemory, AccessDenied }!vfs.Node {
    // (What the lookup keeps is on the heap with its buffers, not in this
    // frame: `Following.make`.)
    const at = try Following.make(path);
    defer at.deinit();
    // One walk: the links followed, and the file found by what the walk
    // came to.
    if (!at.walk()) return if (at.denied) error.AccessDenied else error.FileNotFound;
    const node = at.node() orelse return error.FileNotFound;
    if (!run and nosuid == null) return node;
    const flags = vfs.mountFlagsWalked(at.followed, &at.walked);
    if (run and flags.noexec) {
        vfs.release(&node);
        return error.AccessDenied;
    }
    if (nosuid) |out| out.* = flags.nosuid;
    return node;
}

/// A lookup by `lookupFollowing`, in the steps it is made in.
const Following = struct {
    plain: []const u8 = &.{},
    /// Within the calling process's view: a program, its script's
    /// interpreter, its dynamic loader. What the walk asks of it.
    view: ?*const kview.View = null,
    allowed: ?vfs.Allowed = null,
    /// What the walk came to.
    followed: []const u8 = &.{},
    walked: vfs.Walked = .{},
    /// The walk was refused by permission (`walk`).
    denied: bool = false,
    /// The path made plain, where the walk takes it, and space for the
    /// walk to work in: three buffers of `PATH_MAX` bytes.
    storage: [3 * abi.PATH_MAX]u8,

    /// A lookup on the heap, with its buffers (one block, as the buffers
    /// alone were): `path` made plain in them, and the view looked at.
    /// Given back with `deinit`.
    noinline fn make(path: []const u8) error{ FileNotFound, OutOfMemory }!*Following {
        const at = try heap.allocator.create(Following);
        errdefer heap.allocator.destroy(at);
        at.followed = &.{};
        at.walked = .{};
        at.denied = false;
        at.plain = vfs.normalize(at.storage[0..abi.PATH_MAX], "/", path) catch return error.FileNotFound;
        at.view = callerView();
        at.allowed = viewCheck(at.view);
        return at;
    }

    /// The walk, from a frame that holds nothing else (what it calls goes
    /// deep); false if it found nothing, with `denied` set where the
    /// caller may not go where the path leads (`error.AccessDenied`).
    noinline fn walk(at: *Following) bool {
        at.followed = vfs.walk(at.storage[abi.PATH_MAX..][0..abi.PATH_MAX], at.storage[2 * abi.PATH_MAX ..], at.plain, true, at.allowed, &at.walked, false, null) catch |e| {
            at.denied = e == error.AccessDenied;
            return false;
        };
        return true;
    }

    /// The file the walk came to, if the view shows it.
    noinline fn node(at: *const Following) ?vfs.Node {
        if (!kview.sees(at.view, at.followed)) return null;
        return vfs.lookupWalked(at.followed, &at.walked);
    }

    fn deinit(at: *Following) void {
        heap.allocator.destroy(at);
    }
};

/// Whether the caller may change what is at `path` (the path it is): by
/// its view's write limit (`view.mayChange`, a profile's); a kernel
/// thread may (`vfs.useWriteLimit`).
pub fn callerMayChange(path: []const u8) bool {
    const p = thread.current().process orelse return true;
    return kview.mayChange(viewOf(p), path);
}

/// The mount table of the caller (`vfs.useTables`): its process's view's
/// (`view.tableOf`), the machine's for a process with no view and for
/// the kernel's own threads.
pub fn callerMountTable() *vfs.mounttable.Table {
    return kview.tableOf(callerView());
}

/// The calling thread's view (null: a kernel thread's, or all of it).
fn callerView() ?*kview.View {
    // (In this frame, not through `viewOf`, and with nothing kept in
    // it: a walk asks from deep down.)
    const me = thread.current();
    if (me.process == null) return null;
    if (me.own_fs != null) return @atomicLoad(?*kview.View, &me.own_fs.?.view, .acquire);
    return @atomicLoad(?*kview.View, &me.process.?.view, .acquire);
}

/// What a thread sees the filesystem by when that is not as its process
/// does (`Thread.own_fs`): a view (which mount table, which root, and
/// what the process may name), a working directory and a creation mask,
/// which on Linux are a task's mount namespace and its `fs_struct`. A
/// process has one of each (`Process.view`, `cwd`, `umask`), and its
/// threads see by those until one of them asks for its own: `unshare`
/// with `CLONE_FS` or `CLONE_NEWNS` beside other threads, or `clone` of
/// a thread without `CLONE_FS`. A thread made with `CLONE_FS` by one that
/// has its own shares it, and it goes when the last of them has ended.
/// `execve` makes the calling thread's the process's (`adoptOwnFs`), and
/// a child made by `fork` starts from the forking thread's.
///
/// What others see of a process (`/proc/<pid>/cwd`, its mounts) is its
/// main thread's (`viewHeldOf`, `cwdHeldOf`), as Linux shows its thread
/// group leader's. A narrowing of the process's view narrows every one
/// of these too (`narrowAll`): a thread never sees more than its process
/// was narrowed to.
pub const ThreadFs = struct {
    /// The threads that have it. Under the process's `files_lock`.
    refs: u32 = 1,
    /// As `Process.view`, `Process.cwd` and `Process.umask`, and under
    /// the same lock.
    view: ?*kview.View,
    cwd: ?*vfs.Dir,
    umask: std.atomic.Value(u32),
    /// The view it is about to have, while every view of its process is
    /// narrowed together (`narrowOwn`).
    narrowed: ?*kview.View = null,
};

/// The view of the calling thread, a thread of `p` (null: all of it).
/// Safe to look at for the rest of the call: a narrower view keeps it.
pub fn viewOf(p: *Process) ?*kview.View {
    if (thread.current().own_fs) |o| return @atomicLoad(?*kview.View, &o.view, .acquire);
    return @atomicLoad(?*kview.View, &p.view, .acquire);
}

/// Where the view of `t`, a thread of `p`, is kept. Under `files_lock`.
fn viewSlot(p: *Process, t: *const thread.Thread) *?*kview.View {
    return if (t.own_fs) |o| &o.view else &p.view;
}

/// Where the working directory of the calling thread, a thread of `p`,
/// is kept: read and changed under `p.files_lock`.
pub fn cwdSlot(p: *Process) *?*vfs.Dir {
    return if (thread.current().own_fs) |o| &o.cwd else &p.cwd;
}

/// The creation mask of the calling thread, a thread of `p`.
pub fn umaskOf(p: *Process) *std.atomic.Value(u32) {
    return if (thread.current().own_fs) |o| &o.umask else &p.umask;
}

/// Free `o`, which no thread has any more.
fn freeFs(o: *ThreadFs) void {
    if (o.view) |v| kview.release(v);
    if (o.cwd) |d| vfs.dirs.release(d);
    heap.allocator.destroy(o);
}

/// One thread of `p` fewer has `o`.
fn dropFs(p: *Process, o: *ThreadFs) void {
    const last = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        o.refs -= 1;
        break :blk o.refs == 0;
    };
    if (last) freeFs(o);
}

/// The process `p`, which is ending and whose last thread calls, gives up
/// its view, and with the last view of a mount table the table (as
/// Linux's `exit_task_namespaces`, before the parent is told): once a
/// `wait` for it returns, no mount that only it saw is in the way of
/// an `rmdir` or an `umount2` any more. Its structure, which goes when
/// its thread's does (a moment after the `wait`), has none from here
/// on: others find it ended (`viewHeldOf`).
fn leaveView(p: *Process) void {
    const v = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        const v = p.view;
        @atomicStore(?*kview.View, &p.view, null, .release);
        break :blk v;
    };
    if (v) |x| kview.release(x);
}

/// The calling thread `me`, which is ending, gives up what it saw the
/// filesystem by if that was not its process's.
fn leaveOwnFs(p: *Process, me: *thread.Thread) void {
    const o = me.own_fs orelse return;
    {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        me.own_fs = null;
    }
    dropFs(p, o);
}

/// What a new thread of `p` made by `me` sees the filesystem by
/// (`Thread.own_fs`): with `CLONE_FS` what `me` does (null: as the
/// process), else a copy of it that is the new thread's own, with
/// `args.view` for its view if one was made for it (`CLONE_NEWNS`).
noinline fn fsForThread(p: *Process, me: *thread.Thread, args: *const CloneArgs) error{ OutOfMemory, ViewChanged }!?*ThreadFs {
    if (args.flags & CLONE.FS != 0) {
        const o = me.own_fs orelse return null;
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        o.refs += 1;
        return o;
    }
    const o = try heap.allocator.create(ThreadFs);
    errdefer heap.allocator.destroy(o);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const now = viewSlot(p, me).*;
    // (A view made for it was made from the caller's, which another
    // thread may have narrowed since.)
    if (args.view) |made| if (made.parent != now) return error.ViewChanged;
    const v = args.view orelse now;
    if (v) |x| kview.retain(x);
    o.* = .{ .view = v, .cwd = vfs.dirs.retain(cwdSlot(p).*.?), .umask = .init(umaskOf(p).load(.monotonic)) };
    return o;
}

/// Whether `o`, made by `fsForThread` for a thread `me` is about to
/// start, still has the view it was made for: true for one shared with
/// `me`, and for a copy unless the view of `me` changed since it was
/// copied (a narrowing, which goes by the threads there are:
/// `narrowAll`). Tree lock held, so none can fall between this and the
/// thread's being one of them.
fn fsStands(p: *Process, me: *const thread.Thread, o: *const ThreadFs, args: *const CloneArgs) bool {
    if (args.flags & CLONE.FS != 0) return true;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const from = if (args.view) |made| made.parent else o.view;
    return from == viewSlot(p, me).*;
}

/// What `forkFsStands` took out of a child, to be let go of with no lock
/// held, and the working directory it gave it instead (`now`: the child
/// runs once it is one of the processes, and may have ended and given
/// its own up by the time its parent looks).
const StaleFs = struct { view: ?*kview.View = null, cwd: ?*vfs.Dir = null, now: ?*vfs.Dir = null };

/// `forkProcess`'s look, as `child` becomes one of the processes, at what
/// it was given to see the filesystem by: the view and the working
/// directory of the forking thread `me` as they were when it began. If
/// they are others now (a `pivot_root` of the table gave every process
/// of it a new root meanwhile, and did not find the child; or another
/// thread narrowed the view), the child gets those, as if it had been
/// made after. A view made for it (`made`: `CLONE_NEWNS`, a copy of the
/// table) cannot be put right so: false if the view it was made from is
/// not its parent's any more, and the caller makes it again. Tree lock
/// held, so nothing falls between this and its being found.
noinline fn forkFsStands(parent: *Process, me: *const thread.Thread, child: *Process, made: ?*kview.View, stale: *StaleFs) bool {
    const held = parent.files_lock.acquire();
    defer parent.files_lock.release(held);
    const now = viewSlot(parent, me).*;
    if (made) |m| {
        if (m.parent != now) return false;
    } else if (child.view != now) {
        stale.view = child.view;
        if (now) |v| kview.retain(v);
        child.view = now;
    }
    // (Its directory with its view: a pivot changes both at once.)
    const cwd = cwdSlot(parent).*.?;
    if (child.cwd != cwd) {
        stale.cwd = child.cwd;
        child.cwd = vfs.dirs.retain(cwd);
        stale.now = child.cwd;
    }
    return true;
}

/// `unshare` with `CLONE_FS`, and with `table` `CLONE_NEWNS` (which
/// implies it, as on Linux): the calling thread, of `p`, sees the
/// filesystem by a view, a working directory and a mask no other thread
/// shares from now on, and with `table` by a mount table of its own, a
/// copy of the one it saw (`view.unshared`). Where it shares them (with
/// the process's other threads, or with threads it made), it gets copies
/// of its own (`ThreadFs`) and the others keep what they had; where it
/// does not, only the table is made.
pub fn unshareFs(p: *Process, table: bool) error{OutOfMemory}!void {
    const me = thread.current();
    while (true) {
        const shared = blk: {
            const held = p.files_lock.acquire();
            defer p.files_lock.release(held);
            break :blk if (me.own_fs) |o| o.refs > 1 else @atomicLoad(u32, &p.thread_count, .acquire) > 1;
        };
        const v = viewOf(p);
        const new: ?*kview.View = if (table) try kview.unshared(v) else null;
        if (!shared) {
            if (swapView(p, v, new orelse return)) return;
            continue; // another thread narrowed the view meanwhile: made again from it
        }
        defer if (new) |n| kview.release(n); // (the copy holds it for itself)
        const o = try heap.allocator.create(ThreadFs);
        var gone: ?*ThreadFs = null;
        const done = blk: {
            const held = p.files_lock.acquire();
            defer p.files_lock.release(held);
            if (viewSlot(p, me).* != v) break :blk false;
            const mine = new orelse v;
            if (mine) |x| kview.retain(x);
            o.* = .{ .view = mine, .cwd = vfs.dirs.retain(cwdSlot(p).*.?), .umask = .init(umaskOf(p).load(.monotonic)) };
            if (me.own_fs) |was| {
                was.refs -= 1;
                if (was.refs == 0) gone = was;
            }
            me.own_fs = o;
            break :blk true;
        };
        if (gone) |g| freeFs(g);
        if (done) return;
        heap.allocator.destroy(o);
    }
}

/// `execve`'s: what the calling thread `me` saw the filesystem by, if
/// that was its own, is its process's from now on, as on Linux, where
/// the thread that calls `execve` keeps its namespace and its `fs_struct`
/// and becomes the process. The other threads have ended. Not inlined.
noinline fn adoptOwnFs(p: *Process, me: *thread.Thread) void {
    const o = me.own_fs orelse return;
    var old_view: ?*kview.View = null;
    var old_cwd: ?*vfs.Dir = null;
    {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        old_view = p.view;
        old_cwd = p.cwd;
        if (o.view) |v| kview.retain(v);
        @atomicStore(?*kview.View, &p.view, o.view, .release);
        p.cwd = if (o.cwd) |d| vfs.dirs.retain(d) else null;
        p.umask.store(o.umask.load(.monotonic), .monotonic);
        me.own_fs = null;
    }
    // (No thread is left that looks at the view the process had, and
    // others look at a process's only held: `viewHeldOf`.)
    if (old_view) |v| kview.release(v);
    if (old_cwd) |d| vfs.dirs.release(d);
    dropFs(p, o);
}

/// What the main thread of `p` sees the filesystem by, if not as the
/// process: null also once that thread has ended. Tree lock and
/// `files_lock` held.
fn mainOwnLocked(p: *Process) ?*ThreadFs {
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (isMainThread(p, one)) return one.own_fs;
    }
    return null;
}

/// The view of `p` as others see it (its mounts in `/proc/<pid>/mounts`):
/// its main thread's, held, which the caller lets go of (`putView`).
/// `ended` is told whether `p` has ended and given up what it saw the
/// filesystem by (`leaveView`; its working directory goes just before):
/// its view is none then, which is not that of a process without one.
pub fn viewHeldOf(p: *Process, ended: *bool) ?*kview.View {
    const tree = tree_lock.acquire();
    defer tree_lock.release(tree);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const own = mainOwnLocked(p);
    ended.* = own == null and p.cwd == null;
    const v = if (own) |o| o.view else p.view;
    if (v) |x| kview.retain(x);
    return v;
}

/// Let go of a view from `viewHeldOf`.
pub fn putView(v: ?*const kview.View) void {
    if (v) |held| kview.release(@constCast(held));
}

/// The working directory of `p` as others see it (`/proc/<pid>/cwd`):
/// its main thread's, held once more (`vfs.dirs.release`); null once the
/// process gave it up.
pub fn cwdHeldOf(p: *Process) ?*vfs.Dir {
    const tree = tree_lock.acquire();
    defer tree_lock.release(tree);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const d = (if (mainOwnLocked(p)) |o| o.cwd else p.cwd) orelse return null;
    return vfs.dirs.retain(d);
}

/// For each view a thread of `p` has for itself (`ThreadFs`), the view
/// `make` narrows it to, kept beside it until `commitOwn` puts it in
/// place or `undoOwn` lets it go; on an error none is kept. Tree lock
/// and `files_lock` held.
fn narrowOwn(p: *Process, ctx: anytype, comptime E: type, comptime make: fn (@TypeOf(ctx), ?*kview.View) E!*kview.View) E!void {
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        const o = one.own_fs orelse continue;
        if (o.narrowed != null) continue; // shared with a thread seen already
        o.narrowed = make(ctx, o.view) catch |e| {
            undoOwn(p);
            return e;
        };
    }
}

fn undoOwn(p: *Process) void {
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        const o = one.own_fs orelse continue;
        if (o.narrowed) |n| kview.release(n);
        o.narrowed = null;
    }
}

fn commitOwn(p: *Process) void {
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        const o = one.own_fs orelse continue;
        const n = o.narrowed orelse continue;
        o.narrowed = null;
        const old = o.view;
        // As `setView`: the old one stays, kept by the new.
        @atomicStore(?*kview.View, &o.view, n, .release);
        if (old) |x| kview.release(x);
    }
}

/// Narrow the view of `p` and each view a thread of it has for itself
/// with `make`, all of them or, on an error, none. Not beside a
/// `pivot_root` (`view.gate`).
fn narrowAll(p: *Process, ctx: anytype, comptime E: type, comptime make: fn (@TypeOf(ctx), ?*kview.View) E!*kview.View) E!void {
    kview.gate.lock();
    defer kview.gate.unlock();
    const tree = tree_lock.acquire();
    defer tree_lock.release(tree);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const old = p.view;
    const new = try make(ctx, old);
    narrowOwn(p, ctx, E, make) catch |e| {
        kview.release(new);
        return e;
    };
    commitOwn(p);
    // The old one stays, kept by the new (`view.zig`): a thread looking
    // at it now is safe; the process's own reference is the new one's.
    @atomicStore(?*kview.View, &p.view, new, .release);
    if (old) |o| kview.release(o);
}

/// What `vfs.walk` asks of the view `v` (null: nothing), and where it
/// shows its paths.
pub fn viewCheck(v: ?*const kview.View) ?vfs.Allowed {
    const view = v orelse return null;
    return .{ .ctx = view, .root = view.root, .allows = struct {
        fn f(ctx: *const anyopaque, path: []const u8) bool {
            return kview.sees(@ptrCast(@alignCast(ctx)), path);
        }
    }.f };
}

/// Neither a login user nor a session (`Process.audit`): Linux's
/// `AUDIT_UID_UNSET` and `AUDIT_SID_UNSET`, both `(u32)-1`.
pub const AUDIT_UNSET: u64 = std.math.maxInt(u64);
pub const ID_UNSET: u32 = std.math.maxInt(u32);

/// The sessions given so far: the next login's is one more, never
/// `ID_UNSET` (Linux's `session_id`).
var last_session = std.atomic.Value(u32).init(0);

/// `p`'s login user and session (`Process.audit`).
pub fn loginOf(p: *const Process) struct { uid: u32, session: u32 } {
    const v = p.audit.load(.acquire);
    return .{ .uid = @truncate(v >> 32), .session = @truncate(v) };
}

/// A write of `uid` to `/proc/self/loginuid` by `p`, whose calling thread
/// has `c`: as Linux's `audit_set_loginuid`. While `p` has none any
/// process may set one; after that only with `CAP_AUDIT_CONTROL`, so a
/// person's program cannot leave the session it was started in. A user
/// ID starts a new session; `ID_UNSET` takes both away.
pub fn setLoginUid(p: *Process, c: *const Cred, uid: u32) error{PermissionDenied}!void {
    if (loginOf(p).uid != ID_UNSET and !cred_mod.capable(c, .audit_control)) return error.PermissionDenied;
    if (uid == ID_UNSET) {
        p.audit.store(AUDIT_UNSET, .release);
        return;
    }
    var s = last_session.fetchAdd(1, .monotonic) +% 1;
    if (s == ID_UNSET) s = last_session.fetchAdd(1, .monotonic) +% 1;
    p.audit.store(@as(u64, uid) << 32 | s, .release);
}

/// `SIGKILL` to every process of session `session` (`Process.audit`) but
/// `except`, all in one step under the tree lock: a process of it that
/// forks meanwhile makes no child (`forkProcess` refuses one to a
/// process that is to end, under the same lock), so none is left behind
/// however fast its processes fork. How many of them had not ended yet
/// (those ending count until they have): 0 once the session is gone.
pub fn endSession(session: u32, except: *Process) usize {
    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    var n: usize = 0;
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        if (p == except or p.exit_code != null) continue;
        if (loginOf(p).session != session) continue;
        n += 1;
        requestKillLocked(p, signal.SIG.KILL);
    }
    return n;
}

/// `p`'s users and groups as others see them: its main thread's
/// (`Process.cred`).
pub fn credOf(p: *Process) Cred {
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    return p.cred;
}

/// `p`'s supplementary groups as others see them, with a reference the
/// caller gives up (`Groups.release`); null for none.
pub fn groupsOf(p: *Process) ?*cred_mod.Groups {
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    if (p.groups) |g| g.retain();
    return p.groups;
}

/// A thread's users and groups, the groups with a reference.
pub const Who = struct { cred: Cred, groups: ?*cred_mod.Groups };

/// The users and groups of `p`'s thread `tid` (`/proc/<pid>/task/<tid>/
/// status`), the groups with a reference the caller gives up; null if
/// `p` has no such thread (any more).
pub fn threadCredOf(p: *Process, tid: u64) ?Who {
    const tree = tree_lock.acquire();
    defer tree_lock.release(tree);
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (one.id != tid) continue;
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        if (one.groups) |g| g.retain();
        return .{ .cred = one.cred, .groups = one.groups };
    }
    return null;
}

/// The users, groups and capabilities of the thread `tid`, of whichever
/// process (`capget` of another thread, as Linux's `find_task_by_vpid`);
/// null if no thread has that ID.
pub fn threadCredById(tid: u64) ?Cred {
    const tree = tree_lock.acquire();
    defer tree_lock.release(tree);
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        var t = p.thread_list;
        while (t) |one| : (t = one.proc_next) {
            if (one.id != tid) continue;
            const held = p.files_lock.acquire();
            defer p.files_lock.release(held);
            return one.cred;
        }
    }
    return null;
}

/// Give the new thread `t` the users and groups of `me`, which made it:
/// its own reference to the groups. (`me`'s are its own, which only it
/// changes: no lock.)
fn inheritCred(t: *thread.Thread, me: *const thread.Thread) void {
    t.cred = me.cred;
    if (me.groups) |g| g.retain();
    t.groups = me.groups;
}

/// Whether `t` is the thread whose users and groups are its process's.
fn isMainThread(p: *const Process, t: *const thread.Thread) bool {
    return t.id == (if (p.main_tid != 0) p.main_tid else p.pid);
}

/// `t`'s users and groups (a thread of `p`, any of them; under the tree
/// lock, so that it stays).
pub fn threadCredLocked(p: *Process, t: *const thread.Thread) Cred {
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    return t.cred;
}

/// Put `c` and `groups` (whose reference it takes; null: keep the
/// groups) in as the calling thread's users and groups, which the
/// caller decided it may take (`cred.zig`, by its own, which only it
/// changes); refused (`error.NotPermitted`) if they hold an ID its
/// process's view does not allow (`viewids.zig`), whatever the privilege.
/// On a refusal `groups` is the caller's still. The process is no longer dumpable when the
/// effective or filesystem user or group changes, as on Linux; its own
/// users and groups follow its main thread's.
pub fn changeOwnCred(c: Cred, groups: ?*cred_mod.Groups) error{NotPermitted}!void {
    const me = thread.current();
    const p = me.process.?;
    // The groups given up, outside the lock.
    var old_groups: ?*cred_mod.Groups = null;
    var old_main_groups: ?*cred_mod.Groups = null;
    defer if (old_groups) |g| g.release(heap.allocator);
    defer if (old_main_groups) |g| g.release(heap.allocator);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const new_groups = groups orelse me.groups;
    if (!kview.allowsIds(viewSlot(p, me).*, heldIds(&c, new_groups))) return error.NotPermitted;
    if (cred_mod.identityChanged(&me.cred, &c)) {
        p.dumpable.store(0, .release);
        setPdeathSignal(p, 0);
    }
    me.cred = c;
    if (groups) |g| {
        old_groups = me.groups;
        me.groups = g;
    }
    if (isMainThread(p, me)) {
        p.cred = c;
        if (groups) |g| {
            g.retain();
            old_main_groups = p.groups;
            p.groups = g;
        }
    }
}

/// The IDs `c` with `groups` holds, for a view's check.
fn heldIds(c: *const Cred, groups: ?*cred_mod.Groups) viewids.Held {
    return .{ .uid = c.uid, .gid = c.gid, .groups = if (groups) |g| g.ids else &.{} };
}

/// Whether the calling process's view lets it give a file the owner
/// `uid` and group `gid` (null: unchanged; `view.allowsOwner`).
pub fn viewAllowsOwner(uid: ?u32, gid: ?u32) bool {
    const p = thread.current().process orelse return true;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    return kview.allowsOwner(viewSlot(p, thread.current()).*, uid, gid);
}

/// Narrow the users and groups `p`'s view allows to `users` and `groups`
/// (`view.narrowIds`): `error.Wider` if that would allow an ID it does
/// not now, `error.Held` if one of `p`'s threads holds one they leave
/// out. With `nosuid`, set-ID bits count for nothing in it
/// (`view.markNosuid`). The view of each thread that has its own is
/// narrowed with the process's, all of them or none (`narrowOwn`).
pub fn setViewIds(p: *Process, users: []const u32, groups: []const u32, nosuid: bool) kview.IdsError!void {
    const racing = build_options.is_test and execRaceNarrowing(p);
    defer if (racing) force_exec_race.store(3, .release);
    kview.gate.lock(); // as `narrowAll`
    defer kview.gate.unlock();
    const tree = tree_lock.acquire();
    defer tree_lock.release(tree);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const me = thread.current();
    const Ids = struct {
        users: []const u32,
        groups: []const u32,
        now: viewids.Held,
        nosuid: bool,

        fn make(c: @This(), from: ?*kview.View) kview.IdsError!*kview.View {
            const made = try kview.narrowIds(from, c.users, c.groups, c.now);
            if (c.nosuid) kview.markNosuid(made);
            return made;
        }
    };
    const ids: Ids = .{ .users = users, .groups = groups, .now = heldIds(&me.cred, me.groups), .nosuid = nosuid };
    const old = p.view;
    const new = try ids.make(old);
    // (The users and groups allowed are the same in each of its threads'
    // views: asked of the process's.)
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) {
        if (!kview.allowsIds(new, heldIds(&one.cred, one.groups))) {
            kview.release(new);
            return error.Held;
        }
    }
    narrowOwn(p, ids, kview.IdsError, Ids.make) catch |e| {
        kview.release(new);
        return e;
    };
    commitOwn(p);
    // As `setView`: the old one stays, kept by the new.
    @atomicStore(?*kview.View, &p.view, new, .release);
    if (old) |o| kview.release(o);
}

/// Narrow the abstract Unix-domain names `p` may bind to those that begin
/// with one of `prefixes` (`view.narrowNames`): `error.Wider` if that
/// would allow one it may not bind now. `nosuid` as `setViewIds`, and a
/// thread's own view as there.
pub fn setViewNames(p: *Process, prefixes: []const []const u8, nosuid: bool) kview.Error!void {
    const Names = struct {
        prefixes: []const []const u8,
        nosuid: bool,

        fn make(c: @This(), from: ?*kview.View) kview.Error!*kview.View {
            const made = try kview.narrowNames(from, c.prefixes);
            if (c.nosuid) kview.markNosuid(made);
            return made;
        }
    };
    return narrowAll(p, Names{ .prefixes = prefixes, .nosuid = nosuid }, kview.Error, Names.make);
}

/// Narrow `p`'s view to `paths` (normalized, absolute): `error.Wider` if
/// that would show anything it does not see now. `nosuid` as
/// `setViewIds`. The view of each thread that has its own is narrowed
/// with the process's (`narrowAll`): `error.Wider` too if `paths` hold
/// what one of those does not see (a thread with a root of its own).
pub fn setView(p: *Process, paths: []const []const u8, nosuid: bool) kview.Error!void {
    const Paths = struct {
        paths: []const []const u8,
        nosuid: bool,

        fn make(c: @This(), from: ?*kview.View) kview.Error!*kview.View {
            const made = try kview.narrow(from, c.paths);
            if (c.nosuid) kview.markNosuid(made);
            return made;
        }
    };
    return narrowAll(p, Paths{ .paths = paths, .nosuid = nosuid }, kview.Error, Paths.make);
}

/// Give the calling thread of `p`, and the threads that see the
/// filesystem as it does (all of them, unless it has its own: `ThreadFs`),
/// the view `new`, made from `old` (`view.rooted`, `view.unshared`), if
/// `old` is still its view; false, and `new` let go of, if another thread
/// changed it meanwhile, or a `pivot_root` of its table did (the caller
/// makes it again from the one there now). Not beside a `pivot_root`
/// (`view.gate`).
pub fn swapView(p: *Process, old: ?*kview.View, new: *kview.View) bool {
    const swapped = blk: {
        kview.gate.lock();
        defer kview.gate.unlock();
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        // (Its own, where the caller is a thread of `p` that has one.)
        const me = thread.current();
        const slot = if (me.process == p) viewSlot(p, me) else &p.view;
        if (slot.* != old) break :blk false;
        // As `setView`: the old one stays, kept by the new.
        @atomicStore(?*kview.View, slot, new, .release);
        break :blk true;
    };
    if (!swapped) {
        kview.release(new);
        return false;
    }
    if (old) |o| kview.release(o);
    return true;
}

/// A `pivot_root` of a table, from before it is changed until every
/// process of it has its root (`pivotBegin`, `pivotEnd`).
pub const Pivot = struct {
    /// The view whose table it is.
    table: *kview.View,
    /// The root the caller had, and the one it gets (the paths they are).
    top: []const u8,
    new: []const u8,
    /// A process of the table has a root that is not at or below `top`
    /// (`vfs.pivot`'s `outside`).
    outside: bool = false,
    /// Each view of the table a process or a thread has whose root is
    /// `top`, held, and the view made from it with the new root.
    pairs: []Pair = &.{},
    len: usize = 0,
    /// The new root, held: the working directory of whoever worked in
    /// the old one.
    cwd: *vfs.Dir,
    /// Working directories taken out, to be let go of with no lock held.
    left: [16]*vfs.Dir = undefined,
    left_len: usize = 0,

    const Pair = struct { old: *kview.View, new: ?*kview.View = null };

    fn find(pv: *const Pivot, v: *const kview.View) ?*kview.View {
        for (pv.pairs[0..pv.len]) |*one| {
            if (one.old == v) return one.new;
        }
        return null;
    }

    fn has(pv: *const Pivot, v: *const kview.View) bool {
        for (pv.pairs[0..pv.len]) |*one| {
            if (one.old == v) return true;
        }
        return false;
    }
};

pub const PivotError = error{
    OutOfMemory,
    /// The caller's table is not one it changes where it is (the
    /// machine's, or that of the view its own was made from): it is to
    /// get its own first (`view.unshared`).
    NotOwn,
    /// The caller's root is not `top` any more.
    Changed,
};

/// What a thread of a process sees the filesystem by, as `pivotEach`
/// gives it: where its view and its working directory are kept.
const FsSlot = struct { view: *?*kview.View, cwd: *?*vfs.Dir };

/// `f` for the process's own of every process and for each thread's own
/// (`ThreadFs`; one that threads share once for each of them), under the
/// tree lock and the process's `files_lock`, until it says false; whether
/// it never did.
fn pivotEach(pv: *Pivot, comptime f: fn (pv: *Pivot, slot: FsSlot) bool) bool {
    const tree = tree_lock.acquire();
    defer tree_lock.release(tree);
    var q = all_processes;
    while (q) |p| : (q = p.all_next) {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        if (!f(pv, .{ .view = &p.view, .cwd = &p.cwd })) return false;
        var t = p.thread_list;
        while (t) |one| : (t = one.proc_next) {
            const o = one.own_fs orelse continue;
            if (!f(pv, .{ .view = &o.view, .cwd = &o.cwd })) return false;
        }
    }
    return true;
}

/// The view in `slot`, if it sees the table `pv` pivots.
fn pivotSees(pv: *const Pivot, slot: FsSlot) ?*kview.View {
    const v = slot.view.* orelse return null;
    return if (kview.tableViewOf(v) == pv.table) v else null;
}

/// `pivotBegin`'s look at one holder: its view among `pv.pairs` if its
/// root is the old one; false if there is no room for it.
fn pivotNote(pv: *Pivot, slot: FsSlot) bool {
    const v = pivotSees(pv, slot) orelse return true;
    const root = kview.rootOf(v);
    if (!std.mem.eql(u8, root, pv.top)) {
        if (!kview.within(root, pv.top)) pv.outside = true;
        return true;
    }
    if (pv.has(v)) return true;
    if (pv.len == pv.pairs.len) return false;
    kview.retain(v);
    pv.pairs[pv.len] = .{ .old = v };
    pv.len += 1;
    return true;
}

/// Whether the working directory `d` is the directory `top`.
fn dirIs(d: *const vfs.Dir, top: []const u8) bool {
    while (true) {
        const s = vfs.dirs.seen();
        const is = std.mem.eql(u8, vfs.dirs.textOf(d), top) and !vfs.dirs.isGone(d) and !vfs.dirs.isOutside(d);
        if (vfs.dirs.still(s)) return is;
    }
}

/// `pivotEnd`'s change of one holder: the view made for the one it has,
/// and the new root for a working directory that was the old one (the
/// two apart, as Linux's `chroot_fs_refs`); false, with nothing changed,
/// if there is no room to keep the directory it leaves.
fn pivotPut(pv: *Pivot, slot: FsSlot) bool {
    const v = pivotSees(pv, slot) orelse return true;
    if (slot.cwd.*) |d| if (d != pv.cwd and dirIs(d, pv.top)) {
        if (pv.left_len == pv.left.len) return false;
        pv.left[pv.left_len] = d;
        pv.left_len += 1;
        slot.cwd.* = vfs.dirs.retain(pv.cwd);
    };
    const new = pv.find(v) orelse return true;
    kview.retain(new);
    // As `setView`: the old one stays, kept by the new.
    @atomicStore(?*kview.View, slot.view, new, .release);
    kview.release(v);
    return true;
}

/// The first half of `pivot_root` by a thread of `p`, whose root is
/// `top`, to the mount at `new` (`stacked`: with the old root on top of
/// it): for every process and thread that sees the caller's table and has
/// the root `top`, a view with the new root is made from its own
/// (`view.pivoted`), and the new root is held for those that work in the
/// old one. Nothing is changed yet: the caller mounts the old root at
/// `put_old` (`vfs.pivotBind`) and then calls `pivotEnd`, which
/// puts the views in and takes the old root's mounts out of the table,
/// or lets the views go if that mount could not be made.
/// `view.gate` is held from here to there, so no process of the table
/// gets a view this did not see; processes made and ended meanwhile are
/// found by `pivotEnd` as they are then (a child has its parent's view,
/// `forkProcess`).
pub noinline fn pivotBegin(p: *Process, top: []const u8, new: []const u8, stacked: bool) PivotError!*Pivot {
    kview.gate.lock();
    errdefer kview.gate.unlock();
    const mine = viewOf(p) orelse return error.NotOwn;
    if (!kview.inOwn(mine)) return error.NotOwn;
    if (!std.mem.eql(u8, kview.rootOf(mine), top)) return error.Changed;
    const cwd = vfs.holdDirAt(new) orelse return error.OutOfMemory;
    errdefer vfs.dirs.release(cwd);
    const pv = try heap.allocator.create(Pivot);
    pv.* = .{ .table = kview.tableViewOf(mine).?, .top = top, .new = new, .cwd = cwd };
    errdefer pivotFree(pv);
    // (No view of the table comes to be while the gate is held: the
    // room asked for is found enough the next time round.)
    while (!pivotEach(pv, pivotNote)) {
        const more = try heap.allocator.alloc(Pivot.Pair, pv.pairs.len + 8);
        @memcpy(more[0..pv.len], pv.pairs[0..pv.len]);
        heap.allocator.free(pv.pairs);
        pv.pairs = more;
    }
    for (pv.pairs[0..pv.len]) |*one| {
        one.new = kview.pivoted(one.old, new, stacked) catch return error.OutOfMemory;
    }
    return pv;
}

/// The views `pv` holds let go of, and `pv` (not its directory).
fn pivotFree(pv: *Pivot) void {
    for (pv.pairs[0..pv.len]) |one| {
        // (The new one first: it keeps the old.)
        if (one.new) |n| kview.release(n);
        kview.release(one.old);
    }
    heap.allocator.free(pv.pairs);
    heap.allocator.destroy(pv);
}

/// The second half of `pivot_root` (`pivotBegin`). With `done`, the old
/// root has been mounted at `put_old` (`vfs.pivotBind`): every process
/// and thread that sees the table and has one of the views `pv` holds
/// gets the view made from it, and the new root for its working
/// directory if that was the old root; then the mounts no root reaches
/// any more leave the table (`vfs.pivotLeave`, on the caller's table).
/// Without, nothing is changed. Either way `pv` is no more.
pub noinline fn pivotEnd(pv: *Pivot, done: bool, stacked: bool) void {
    if (done) {
        kview.setStacked(pv.table, stacked);
        while (true) {
            const all = pivotEach(pv, pivotPut);
            // The directories left, with no lock held (`dirs.release`
            // may sleep).
            for (pv.left[0..pv.left_len]) |d| vfs.dirs.release(d);
            pv.left_len = 0;
            if (all) break;
        }
        vfs.pivotLeave(pv.top, pv.new, pv.outside);
    }
    vfs.dirs.release(pv.cwd);
    pivotFree(pv);
    kview.gate.unlock();
}

/// Narrow `p`'s network grant to `rules`: `error.Wider` if that would
/// allow anything it may not do now, `error.Invalid` for what is no rule.
pub fn setNetGrant(p: *Process, rules: []const netgrant.Rule) (netgrant.Error || error{OutOfMemory})!void {
    const new = try heap.allocator.create(netgrant.Grant);
    errdefer heap.allocator.destroy(new);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const old = p.net;
    new.* = try netgrant.narrow(old, rules);
    // The old one stays, kept by the new (as a view's): a thread looking
    // at it now is safe; the process's own reference is the new one's.
    new.parent = old;
    @atomicStore(?*netgrant.Grant, &p.net, new, .release);
}

fn releaseNetGrant(g: *netgrant.Grant) void {
    netgrant.release(g, heap.allocator);
}

/// The calling process's network grant (null: all of the network, or a
/// kernel thread), held once more for the caller, who gives it up with
/// `netgrant.release`: what a socket's own grant is made from
/// (`socket.narrowGrant`).
pub fn netGrantHeld() ?*netgrant.Grant {
    const p = thread.current().process orelse return null;
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const g = p.net orelse return null;
    _ = g.refs.fetchAdd(1, .monotonic);
    return g;
}

/// Whether the calling process may do `action` (`netgrant.CONNECT` or
/// `BIND`) to `addr`:`port`. A kernel thread may.
pub fn netAllows(action: u32, addr: u32, port: u16) bool {
    const p = thread.current().process orelse return true;
    return netgrant.allows(@atomicLoad(?*netgrant.Grant, &p.net, .acquire), action, addr, port);
}

/// Whether the calling process may open a packet socket
/// (`netgrant.allowsLink`). A kernel thread may.
pub fn netAllowsLink() bool {
    const p = thread.current().process orelse return true;
    return netgrant.allowsLink(@atomicLoad(?*netgrant.Grant, &p.net, .acquire));
}

/// Load the executable at `path` from the VFS and start it as a new process.
///
/// Returns immediately without waiting for the process. Returns
/// `error.FileNotFound` if the file doesn't exist, `error.ReadFailed` if it
/// can't be read completely, or any error from `spawn`.
pub fn spawnPath(path: []const u8, options: SpawnOptions) !*Process {
    const node = try lookupFollowing(path);
    defer vfs.release(&node);
    try checkExecutable(&node);
    const size = vfs.sizeOf(&node);
    const image = try heap.allocator.alloc(u8, size);
    defer heap.allocator.free(image); // elf.load copies it into the process's pages
    if (vfs.read(&node, 0, image) != size) return error.ReadFailed;
    return spawn(path, image, options);
}

/// Free the address space of `p`, whose only thread is the caller and is
/// exiting. The thread is in the kernel for good and uses kernel addresses
/// only from here on, so it moves to the kernel's own page tables; every
/// other CPU that still has the address space loaded (because it ran this
/// thread once and only kernel threads since) is made to do the same; then
/// nothing uses it and it is freed. Interrupts are off and stay off until
/// the thread is gone, so the scheduler cannot put the thread, and with it
/// the address space, back on a CPU.
fn freeAddressSpace(p: *Process) void {
    assert.check(.process, p.root != 0, "process '{s}' frees its address space twice", .{p.name});
    const root = p.root;
    {
        // Gone for whoever reads it under the lock (`user_memory.readOther`)
        // before it is freed.
        const held = p.mem.lock.acquire();
        defer p.mem.lock.release(held);
        p.root = 0;
    }
    vmm.unloadRoot(root);
    vmm.destroyAddressSpace(root);
    user_memory.deinit(p);
}

/// Called by the scheduler when a thread of `p` has been freed: gives up
/// that thread's reference. The process itself may be running on (it has
/// other threads) or long gone.
pub fn teardown(p: *Process) void {
    release(p);
}

/// Put on the new stack what the program finds there: arguments,
/// environment and the auxiliary vector, laid out as on Linux
/// (`startup_stack.zig`), ending at `data_top`. `interp_base` is where
/// the interpreter was loaded, 0 without one. Returns the stack pointer
/// the program starts with. What does not fit the stack's first pages
/// gets pages of its own in `root`, counted in `extra_pages`. Where the
/// argument strings are goes into `args_at` (`startup_stack.argStrings`).
/// Not inlined, for the reason given at `loadInterpreter`.
noinline fn writeStartupData(
    root: u64,
    name: []const u8,
    options: *const SpawnOptions,
    loaded: *const elf.Loaded,
    interp_base: u64,
    vdso_base: u64,
    uid: [3]u32,
    gid: [3]u32,
    stack_pages: *const [STACK_PAGES]u64,
    stack_top: u64,
    data_top: u64,
    extra_pages: *u64,
    args_at: *[3]u64,
) !u64 {
    var random_bytes: [16]u8 = undefined;
    random.bytes(&random_bytes);
    const start_args: startup_stack.Args = .{
        .argv = if (options.argv.len != 0) options.argv else &.{name},
        .envp = options.envp,
        .execfn = name,
        .random = random_bytes,
        .phdr = loaded.phdr,
        .phent = elf_image.PHDR_SIZE,
        .phnum = loaded.phnum,
        .entry = loaded.entry,
        .base = interp_base,
        .hwcap = cpu.cpuid(1, 0).edx,
        .hwcap2 = if (@import("../arch/x86_64/percpu.zig").fsgsbase) abi.HWCAP2.FSGSBASE else 0,
        .uid = uid,
        .gid = gid,
        .secure_caps = options.secure,
        .clktck = timer.HZ,
        .sysinfo_ehdr = vdso_base,
    };
    const start_size = startup_stack.size(start_args);
    if (start_size > START_MAX) return error.ArgumentsTooLong;
    const start_block = try heap.allocator.alloc(u8, start_size);
    defer heap.allocator.free(start_block);
    const entry_rsp = startup_stack.build(start_block, data_top, start_args) catch unreachable; // it has the size asked for
    try copyToStack(root, stack_pages, stack_top, entry_rsp, start_block, extra_pages);
    const at = startup_stack.argStrings(data_top, start_args);
    args_at.* = .{ at.start, at.end, at.env_end };
    return entry_rsp;
}

/// Load the program `image` into the empty address space `root`. A
/// position-independent one goes where Linux puts one: two thirds up the
/// address space, at a random page from there if `randomize`. Also
/// returns the path of the interpreter it names, if any (inside `image`).
/// Not inlined, for the reason given at `loadInterpreter`.
/// What it loaded is in `loaded`.
noinline fn loadProgram(root: u64, image: []const u8, limits: elf_image.Limits, randomize: bool, regions: *vm_regions.Regions, object: ?*filemap.FileObject, loaded: *elf.Loaded) !?[]const u8 {
    const img = try elf_image.parse(image, limits);
    const bias = if (img.dynamic) blk: {
        const base = PIE_BASE + (if (randomize) random.below(PIE_RANDOM_PAGES) * pmm.PAGE_SIZE else 0);
        if (base < img.lowest or !img.fitsAt(base - img.lowest, limits)) return error.BadSegment;
        break :blk base - img.lowest;
    } else 0;
    loaded.* = try elf.loadAt(root, &img, bias, regions, objectNode(object));
    return img.interp;
}

/// Load the program at `path` into the address space `root` as the
/// interpreter of the program that is there already (its dynamic loader).
/// A position-independent one goes where `mmap` would put it: the highest
/// free place below `mmap_top`. Fails with `error.FileNotFound`,
/// `error.Unsupported` if it names an interpreter of its own (one level,
/// as on Linux), or as `elf.loadAt` does.
///
/// A function of its own, never inlined, to keep the image and its
/// headers off the stack frame of `spawn`.
noinline fn loadInterpreter(root: u64, path: []const u8, limits: elf_image.Limits, regions: *vm_regions.Regions, mmap_top: u64, loaded: *elf.Loaded) !void {
    // Read in a small frame (the lookup goes deep, through links in the
    // image), parsed and loaded in another.
    const image = readWhole(path, null, null) catch |e| return switch (e) {
        error.FileNotFound => error.FileNotFound,
        error.OutOfMemory => error.OutOfMemory,
        else => error.ReadFailed,
    };
    defer heap.allocator.free(image);
    return loadInterpreterImage(root, image, limits, regions, mmap_top, null, loaded);
}

noinline fn loadInterpreterImage(root: u64, image: []const u8, limits: elf_image.Limits, regions: *vm_regions.Regions, mmap_top: u64, object: ?*filemap.FileObject, loaded: *elf.Loaded) !void {
    const img = try elf_image.parse(image, limits);
    if (img.interp != null) return error.Unsupported;
    const bias = if (img.dynamic) blk: {
        const at = regions.findFree(img.highest - img.lowest, IMAGE_MIN, mmap_top) orelse return error.OutOfMemory;
        break :blk at - img.lowest;
    } else 0;
    loaded.* = try elf.loadAt(root, &img, bias, regions, objectNode(object));
}

/// Who a process's threads are (`cred.zig`): each thread's own
/// (`Thread.cred`), and the process's as others see it (`Process.cred`).
pub const Cred = cred_mod.Cred;

/// What a descriptor carries of its own, beside its open file: whether
/// `execve` closes it, and what may be done through it (`Rights`).
pub const Fd = struct {
    cloexec: bool = false,
    rights: Rights = .all,
};

/// What may be done through a descriptor (`docs/decisions.md`,
/// "Security by design"; Capsicum, Zircon's handle rights). Every descriptor starts
/// with all of them; `dup` and passing it on keep them, and
/// `myos_rights` narrows them, never widens. The open file's own mode
/// (read-only, write-only) still holds as well.
pub const Rights = packed struct(u16) {
    /// `read` and the rest; `sendfile`'s and `copy_file_range`'s source.
    read: bool = true,
    /// `write` and the rest.
    write: bool = true,
    /// `lseek`.
    seek: bool = true,
    /// `mmap` of it.
    map: bool = true,
    /// `fstat`, `statx` and `newfstatat` of it.
    stat: bool = true,
    /// For a directory: `getdents64`, and paths relative to it (`openat`).
    lookup: bool = true,
    /// `ioctl`.
    ioctl: bool = true,
    /// `fchmod`, `fchown`, `ftruncate`, `fallocate`, `futimens`.
    attrs: bool = true,
    /// `flock` and `fcntl`'s record locks.
    lock: bool = true,
    /// `poll`, `select`, and `epoll_ctl` adding it.
    poll: bool = true,
    /// `myos_revoke`: taking the open file back from every descriptor on
    /// it (`revoke.zig`). A giver keeps it and hands on a copy without.
    revoke: bool = true,
    _pad: u5 = 0,

    pub const all: Rights = .{};

    /// The rights as the bits a descriptor keeps.
    pub fn bits(r: Rights) u16 {
        return @bitCast(r);
    }

    /// Those of `r` that are also in `mask`.
    pub fn within(r: Rights, mask: u16) Rights {
        return @bitCast(r.bits() & mask & all.bits());
    }
};

pub const ExecError = error{ FileNotFound, ReadFailed, OutOfMemory, TooLarge, ArgumentsTooLong, NotExecutable, Interrupted, AccessDenied, TextBusy };

/// `error.AccessDenied` for a file the calling thread may not run
/// (`permission.mayRun`: an execute bit for it, and with
/// `CAP_DAC_OVERRIDE` any of the three, so root too needs one, as on
/// Linux); files whose filesystem keeps no modes may be run.
fn checkExecutable(node: *const vfs.Node) error{AccessDenied}!void {
    if (!@import("permission.zig").mayRun(node)) return error.AccessDenied;
}

/// What `execve` is asked to run.
pub const Exec = struct {
    /// The path walked: where the file is (absolute and normalized),
    /// links followed.
    path: []const u8,
    /// `path` as the process's view shows it (`view.zig`).
    shown: []const u8,
    /// The path a script is told it is: as the program named it, before
    /// its links were followed, absolute (Linux gives the program's own
    /// string, relative or not); `shown` where that cannot be said.
    script: []const u8,
    /// The last part of the path as the program gave it (Linux's `comm`).
    name: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
};

/// `execve`: replace the calling process's program with the one in the
/// file at `req.path`, with arguments `req.argv` and environment
/// `req.envp`, and set `frame` so that the system call returns to its
/// first instruction. A file that starts with `#!` names its
/// interpreter, which is run instead with the file as an argument, as on
/// Linux (one level).
///
/// The new program is loaded first: on an error the old one goes on as
/// it was. Then the process's other threads end, and the process keeps
/// its ID, parent, children, descriptors (but those marked close-on-exec),
/// working directory, signal mask and pending signals, and limits; signal
/// handlers go back to the default (ignored signals stay ignored), the
/// alternate stack, FS and GS base and extended state are cleared, and a
/// parent waiting in `vfork` goes on.
///
/// `path` is the path walked (where the file is, links followed);
/// `shown` is it as the process's view shows it (`view.zig`), which is
/// what the program is told (a script's argument, `AT_EXECFN`) (`Exec`). The
/// paths an interpreter is named by are read in the view.
///
/// The files are read first, from small frames near the top of the
/// system call (the lookups and reads go deep, through links, an overlay
/// and a filesystem on a disk); the image is built and run after, in
/// frames that are not on the stack then. (What it is asked comes by
/// pointer: a frame of many slices is a large one in a Debug build.)
pub fn execve(frame: *arch_syscall.Frame, req: *const Exec) ExecError!void {
    var files: ExecFiles = .{};
    defer files.deinit();
    try files.readProgramAt(req.path, req.script, req.argv);
    try files.readInterpreter();
    return loadAndRun(frame, &files, req);
}

/// What `execve` reads before it builds the new program: the program
/// file, and the interpreter it names (its dynamic loader), if any.
const ExecFiles = struct {
    program: ?ProgramFile = null,
    interp_image: ?[]u8 = null,
    /// The interpreter's object in the page cache, held, if its file has
    /// one: its segments are mapped from it (`elf.loadAt`).
    interp_object: ?*filemap.FileObject = null,
    /// What `execve` asks of the file it runs: the program's, or for a
    /// script its interpreter's (a script's own set-user-ID and
    /// set-group-ID bits count for nothing, as on Linux).
    setid: cred_mod.File = .{},

    /// Read the program at `path`. A script (`#!interpreter [argument]`
    /// on its first line, at most 256 bytes) is read as its interpreter,
    /// whose arguments are the interpreter, the argument if there is one,
    /// the script's path as it was named (`shown`: `Exec.script`), and then `argv`
    /// from its second on, as on Linux. `path` is walked already
    /// (`execve`).
    noinline fn readProgramAt(files: *ExecFiles, path: []const u8, shown: []const u8, argv: []const []const u8) ExecError!void {
        var object: ?*filemap.FileObject = null;
        const node = vfs.lookup(path) orelse return error.FileNotFound;
        // Not from a `noexec` mount: before the file's own permission and
        // its writers, as Linux's `may_open` (`do_open_execat`).
        if (vfs.mountFlagsAt(path).noexec) {
            vfs.release(&node);
            return error.AccessDenied;
        }
        const first = try readFile(node, &object, &files.setid);
        setidAt(&files.setid, path);
        // (A script's interpreter is read from here, not from under
        // `programOf`: one frame less above its lookup, which goes deep.)
        if (files.programOf(first, object)) return;
        putObject(object); // a script's: not mapped, nor denied writers any more
        return readScript(files, first, shown, argv);
    }

    /// The program whose file holds `first` is itself, kept: true; false
    /// for a script, whose interpreter is the program (`readScript`).
    /// Not inlined: its temporaries stay out of the frame the program
    /// is read under.
    noinline fn programOf(files: *ExecFiles, first: []u8, object: ?*filemap.FileObject) bool {
        if (first.len >= 2 and first[0] == '#' and first[1] == '!') return false;
        files.program = .{ .image = first, .object = object };
        return true;
    }

    /// The interpreter the program names, read whole as `readWhole` reads
    /// it: as Linux's `open_exec` of it, `error.AccessDenied` (`EACCES`)
    /// for one the caller may not run, or not reach (a directory on the
    /// way it may not search), `error.TextBusy` for one open for writing,
    /// `error.FileNotFound` for none; one that is there but cannot be read
    /// is `error.NotExecutable`.
    noinline fn readInterpreter(files: *ExecFiles) ExecError!void {
        const path = try interpreterOf(files.program.?.image) orelse return;
        // (Under a `noexec` mount, as one the caller may not run:
        // `error.AccessDenied`.)
        const node = try lookupFollowingWith(path, null, true);
        files.interp_image = readFile(node, &files.interp_object, null) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TextBusy => error.TextBusy,
            error.AccessDenied => error.AccessDenied,
            else => error.NotExecutable,
        };
    }

    fn deinit(files: *const ExecFiles) void {
        if (files.program) |file| {
            heap.allocator.free(file.image);
            if (file.argv_storage) |a| heap.allocator.free(a);
            if (file.argv) |a| heap.allocator.free(a);
            putObject(file.object);
        }
        if (files.interp_image) |i| heap.allocator.free(i);
        putObject(files.interp_object);
    }
};

/// The path of the interpreter the program `image` names (`PT_INTERP`,
/// inside `image`); null if it names none, `error.NotExecutable` if its
/// headers are not a program's. Not inlined: the parsed headers stay out
/// of the frames around it.
noinline fn interpreterOf(image: []const u8) error{NotExecutable}!?[]const u8 {
    const limits = thread.current().process.?.limits;
    const img = elf_image.parse(image, imageLimits(limits)) catch return error.NotExecutable;
    return img.interp;
}

/// `execve` once the files are read: the program built into an image
/// and run. Not inlined: the image is large.
noinline fn loadAndRun(frame: *arch_syscall.Frame, files: *const ExecFiles, req: *const Exec) ExecError!void {
    const me = thread.current();
    const p = me.process.?;
    const file = &files.program.?;
    const run_argv = if (file.argv) |a| a else req.argv;
    const run_path = file.run_path orelse req.shown;
    const envp = req.envp;
    // (The working directory does not matter: `path` is absolute.)
    var img: Image = undefined;
    // The program's users and groups go on its stack as it will have them
    // (`AT_UID` and the rest, and `AT_SECURE`): the calling thread's,
    // with the saved and filesystem ones made the effective ones
    // (`commitExecCred`).
    var after = execCred(p, me, files.setid);
    // What a profile gives the program (`profile_apply.zig`), made now:
    // if it cannot be, the program does not run, never unconfined.
    var confined = try confineFor(p, me, files, req.path, &after.cred);
    defer confined.drop();
    var limits = limitedBy(p.limits, confined.limits);
    if (comptime build_options.is_test) execRaceWindow(p);
    // The files mapped from their objects (`elf.loadAt`): the process one
    // of their mappers before any of their pages is mapped in it (a
    // process stays one until it ends, so one whose `execve` fails is
    // only listed once too often).
    if (file.object) |fo| try filemap.addMapper(fo, p);
    if (files.interp_object) |fo| try filemap.addMapper(fo, p);
    while (true) {
        buildImage(run_path, file.image, &.{ .argv = run_argv, .envp = envp, .interp_image = files.interp_image, .program_object = file.object, .interp_object = files.interp_object, .secure = after.secure }, &limits, after.cred.uid[0..3].*, after.cred.gid[0..3].*, &img) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            error.ArgumentsTooLong => error.ArgumentsTooLong,
            error.FileNotFound => error.FileNotFound,
            else => error.NotExecutable,
        };
        execWith(frame, p, me, &img, &after.cred, &files.setid, req.path, req.name, &confined, &limits) catch |e| {
            img.destroy();
            // The view answered otherwise once the other threads had
            // ended: the program built again for what it gives now.
            if (e == error.ViewChanged) {
                after = execCred(p, me, files.setid);
                confined.drop();
                confined = try confineFor(p, me, files, req.path, &after.cred);
                limits = limitedBy(p.limits, confined.limits);
                continue;
            }
            return @errorCast(e);
        };
        break;
    }
    // (The other threads are gone: nothing else reads it now.)
    setExeObject(p, file.object);
}

/// `p` runs the program of the file of `object` from now on (null: of a
/// file without one), and no longer the one it ran: a hold on the object
/// with its writers denied (`Process.exe_object`). The caller has them
/// denied already (`execve`'s own denial, or a `fork` parent's), so this
/// is never refused.
fn setExeObject(p: *Process, object: ?*filemap.FileObject) void {
    if (object) |fo| {
        filemap.get(fo);
        filemap.denyWritingAgain(fo);
    }
    const old = p.exe_object;
    p.exe_object = object;
    putObject(old);
}

/// The rest of `execve`, once the new program is loaded into `img`: the
/// other threads end, and this one goes on in the new program. Not
/// inlined, so that `execve`'s frame, which is on the stack while the
/// program is looked up and loaded (deep, in a Debug build), stays small.
/// On an error `execve` destroys `img`; on `error.ViewChanged` (the
/// process's view, asked again once no other thread of it runs, no longer
/// gives `cred` from `setid`: `execCred`) it builds the program again,
/// with the other threads ended already.
noinline fn execWith(frame: *arch_syscall.Frame, p: *Process, me: *thread.Thread, img: *const Image, cred: *const Cred, setid: *const cred_mod.File, path: []const u8, name: []const u8, confined: *profile_apply.Made, limits: *const Limits) (ExecError || error{ViewChanged})!void {
    const name_copy = try heap.allocator.dupe(u8, path);
    errdefer heap.allocator.free(name_copy);
    const exec_name = if (name.len != 0) try heap.allocator.dupe(u8, name) else &.{};
    errdefer if (exec_name.len != 0) {
        heap.allocator.free(exec_name);
    };

    // The other threads end; this one, if another got here first or the
    // process is ending, goes with them.
    if (p.exec_thread.cmpxchgStrong(null, me, .acq_rel, .acquire) != null) return error.Interrupted;
    {
        const held = tree_lock.acquire();
        defer tree_lock.release(held);
        var t = p.thread_list;
        while (t) |other| : (t = other.proc_next) {
            if (other != me) thread.interrupt(other);
        }
        while (p.thread_count > 1) p.threads_gone.wait(&tree_lock);
    }
    p.exec_thread.store(null, .release);
    if (p.killed.load(.acquire)) return error.Interrupted;
    // No other thread of the process runs from here on, and only its own
    // threads change its view: what the view says now holds for the
    // program, as Linux decides the credentials under `cred_guard_mutex`.
    if (!execCredStands(p, me, setid, cred)) return error.ViewChanged;
    // The profile's view, grant and limits in, made from what the process
    // has now, or made again (nothing after this fails).
    if (!putConfined(p, me, confined, limits)) return error.ViewChanged;

    replaceProgram(p, img, name_copy, exec_name);
    adoptOwnFs(p, me);
    resetForExec(p, me);
    commitExecCred(p, me, cred);

    // Into the new program, as a new process starts: every register zero
    // but the stack pointer and the instruction pointer.
    frame.* = std.mem.zeroes(arch_syscall.Frame);
    frame.rip = img.entry;
    frame.rsp = img.entry_rsp;
    frame.rflags = 0x202;
    me.return_by_iret = true; // RCX and R11 zero too, as on Linux
    frame.cs = @import("../arch/x86_64/sysret.zig").USER_CS;
    frame.ss = @import("../arch/x86_64/sysret.zig").USER_SS;
}

/// `execve`'s switch to the new program's address space, name and
/// arguments, freeing the old ones. Not inlined, to keep `execve`'s frame
/// small.
noinline fn replaceProgram(p: *Process, img: *const Image, name: []const u8, exec_name: []const u8) void {
    // The new address space in, the old one out.
    const old_root = p.root;
    var old_regions: vm_regions.Regions = undefined;
    const old_name = p.name;
    {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        vmm.loadRoot(img.root);
        const held = p.mem.lock.acquire();
        defer p.mem.lock.release(held);
        user_memory.assertNoneRetiring(p);
        old_regions = p.mem.regions;
        p.mem.regions = img.regions;
        p.mem.brk_start = img.brk;
        p.mem.brk_end = img.brk;
        p.mem.mmap_top = img.mmap_top;
        p.root = img.root;
        p.args = img.args;
        // (Read by others under this lock: `programNameOf`.)
        p.name = name;
        p.pages = img.pages + kstack.STACK_PAGES;
    }
    vmm.unloadRoot(old_root); // no other CPU should have it, but make sure
    vmm.destroyAddressSpace(old_root);
    old_regions.deinit(heap.allocator);
    p.entry = img.entry;
    p.entry_rsp = img.entry_rsp;
    p.stack_top = img.stack_top;
    heap.allocator.free(old_name);
    if (p.exec_name.len != 0) {
        heap.allocator.free(p.exec_name);
    }
    p.exec_name = exec_name;
}

/// The credentials the program `execve` runs from `file` starts under
/// (`cred.exec`), for the calling thread `me` of `p`. The set-user-ID
/// and set-group-ID bits count for nothing where they would give an ID
/// the process's view does not allow (`viewids.zig`): the program runs
/// as its caller then, as under a `nosuid` mount, for a process never
/// holds an ID its view leaves out; and in a view narrowed or moved by a
/// caller without the privilege Linux asks for that (`view.noSuid`), as
/// in a user namespace there. (Only the calling thread changes its
/// own credentials. The view is changed only by the process itself
/// (`setViewIds`, `setView`, `swapView`), which another of its threads
/// can still do between this and `execWith` ending them; `execWith` asks
/// again once they have ended (`execCredStands`), and the program is
/// built again if the answer changed. The program is read and built
/// without a lock held, and the second answer costs one more look under
/// `files_lock`.)
fn execCred(p: *Process, me: *thread.Thread, file: cred_mod.File) cred_mod.Exec {
    const groups: []const u32 = if (me.groups) |g| g.ids else &.{};
    const after = cred_mod.exec(&me.cred, groups, file);
    if (file.nosuid) return after;
    const allowed = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        // A view narrowed or moved without the privilege: as `nosuid`.
        const v = viewSlot(p, me).*;
        break :blk !kview.noSuid(v) and kview.allowsIds(v, heldIds(&after.cred, me.groups));
    };
    if (allowed) return after;
    var bare = file;
    bare.nosuid = true;
    return cred_mod.exec(&me.cred, groups, bare);
}

/// Whether `execCred` still gives `cred` for `me` running from `file`:
/// false if `p`'s view was narrowed or moved since it was asked, so that
/// the set-ID bits now count for nothing where they counted, or the other
/// way round. Not inlined: its credentials stay out of `execWith`'s frame.
noinline fn execCredStands(p: *Process, me: *thread.Thread, file: *const cred_mod.File, cred: *const Cred) bool {
    const now = execCred(p, me, file.*);
    return std.meta.eql(now.cred, cred.*);
}

/// What the table of profiles (`profiles.zig`) gives the program
/// `execve` runs from `files`, at `path` (the path it is, links
/// followed), to the calling thread `me` of `p` with the credentials
/// `cred` it will have: the profile of the program; for a script with
/// none, its interpreter's; else the default by who runs it, a person's
/// (`profile_apply.zig`). Made from the view and grant the process has
/// now; nothing where no table is loaded or nothing applies.
/// `error.OutOfMemory`: the program does not run (never unconfined). Not
/// inlined: its frame stays off the one the program is built under.
noinline fn confineFor(p: *Process, me: *thread.Thread, files: *const ExecFiles, path: []const u8, cred: *const Cred) ExecError!profile_apply.Made {
    const t = profiles.acquire() orelse return .{};
    defer profiles.release(t);
    const uid = cred.uid[Cred.EFFECTIVE];
    const found = t.find(path) orelse scriptProfile(t, files);
    const which: profile_apply.Which = if (found) |index|
        .{ .program = index }
    else if (profile_table.isPerson(uid) and t.system.len != 0)
        .person
    else
        return .{};
    var old_view: ?*kview.View = null;
    var old_net: ?*netgrant.Grant = null;
    {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        old_view = viewSlot(p, me).*;
        if (old_view) |v| kview.retain(v);
        old_net = p.net;
        if (old_net) |g| _ = g.refs.fetchAdd(1, .monotonic);
    }
    defer if (old_view) |v| kview.release(v);
    defer if (old_net) |g| netgrant.release(g, heap.allocator);
    return profile_apply.make(t, &which, uid, old_view, old_net) catch error.OutOfMemory;
}

/// The profile of the interpreter of the script `files` runs, the path
/// it names followed to the file it is; null for a program that is no
/// script, and an interpreter with none. Not inlined: the walk's frame
/// stays off the path of every `execve`.
noinline fn scriptProfile(t: *const profiles.Table, files: *const ExecFiles) ?u32 {
    const interp = files.program.?.run_path orelse return null;
    if (t.programs.len == 0) return null;
    const at = Following.make(interp) catch return null;
    defer at.deinit();
    if (!at.walk()) return null;
    return t.find(at.followed);
}

/// `l` with what a profile limits (`profile_table.Limits`; 0: as it is)
/// made no larger than it says: the value enforced and the ceiling.
fn limitedBy(l: Limits, by: profile_table.Limits) Limits {
    var out = l;
    if (by.files != 0) {
        const n: u32 = @intCast(@min(by.files, MAX_FILES));
        out.max_files = @min(out.max_files, n);
        out.max_files_hard = @min(out.max_files_hard, n);
    }
    if (by.memory != 0) {
        const n = @max(by.memory / pmm.PAGE_SIZE, 1);
        out.max_pages = @min(out.max_pages, n);
        out.max_pages_hard = @min(out.max_pages_hard, n);
    }
    if (by.processes != 0) {
        out.max_descendants = @min(out.max_descendants, by.processes);
        out.max_descendants_hard = @min(out.max_descendants_hard, by.processes);
    }
    if (by.gpu != 0) out.max_gpu_bytes = @min(out.max_gpu_bytes, by.gpu);
    return out;
}

/// The view and grant `made` (`confineFor`) put in as `p`'s, and
/// `limits`, if what they were made from is still the process's (the
/// calling thread `me`'s view); false if another thread or a `pivot_root`
/// gave it another meanwhile: they are made again. `made` gives them up
/// to the process.
noinline fn putConfined(p: *Process, me: *thread.Thread, made: *profile_apply.Made, limits: *const Limits) bool {
    var old_view: ?*kview.View = null;
    var old_net: ?*netgrant.Grant = null;
    {
        kview.gate.lock(); // as `swapView`
        defer kview.gate.unlock();
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        const slot = viewSlot(p, me);
        if (made.view) |v| if (slot.* != v.parent) return false;
        if (made.net) |g| if (p.net != g.parent) return false;
        if (made.view) |v| {
            // The new one holds the old (`view.applied`); the process's
            // own reference to it is let go of below.
            old_view = slot.*;
            @atomicStore(?*kview.View, slot, v, .release);
            made.view = null;
        }
        if (made.net) |g| {
            old_net = p.net;
            @atomicStore(?*netgrant.Grant, &p.net, g, .release);
            made.net = null;
        }
        if (!std.meta.eql(made.limits, profile_table.Limits{})) p.limits = limits.*;
    }
    if (old_view) |v| kview.release(v);
    if (old_net) |g| netgrant.release(g, heap.allocator);
    return true;
}

/// In the test kernel: a narrowing of a view by one thread made to fall
/// between another's `execve` asking the view (`execCred`) and its ending
/// the other threads (set by tests). 1, armed: the next `execve` of a
/// process with another thread beside the caller waits
/// there (2) until a thread of its process has narrowed its view
/// (`setViewIds`, 3), which, with another thread beside it, waits until
/// that `execve` is there. Each wait ends after two seconds whatever
/// happened; the test reads 3 if the narrowing fell into the window.
pub var force_exec_race: std.atomic.Value(u32) = .init(0);

/// `execve`'s side of `force_exec_race`, once the view was asked.
noinline fn execRaceWindow(p: *const Process) void {
    if (@atomicLoad(u32, &p.thread_count, .acquire) < 2) return;
    if (force_exec_race.cmpxchgStrong(1, 2, .acq_rel, .acquire) != null) return;
    var waited: u64 = 0;
    while (force_exec_race.load(.acquire) == 2 and waited < 2 * timer.HZ) : (waited += 1) timer.sleepTicks(1);
}

/// `setViewIds`'s side of `force_exec_race`: true if this narrowing is
/// the one the waiting `execve` waits for.
noinline fn execRaceNarrowing(p: *Process) bool {
    const state = force_exec_race.load(.acquire);
    if (state != 1 and state != 2) return false;
    if (@atomicLoad(u32, &p.thread_count, .acquire) < 2) return false;
    var waited: u64 = 0;
    while (force_exec_race.load(.acquire) == 1 and waited < 2 * timer.HZ) : (waited += 1) timer.sleepTicks(1);
    return force_exec_race.load(.acquire) == 2;
}

/// What `execve` does to who the process is, once the new program is in
/// place: the calling thread's credentials become `new` (`execCred`),
/// and they are the process's, the calling thread its main one now (the
/// others have ended). It stays dumpable if its effective user and group
/// were its real ones, nothing of the effective and filesystem ones
/// changed (a set-user-ID or set-group-ID program's do) and its permitted
/// set did not grow, as Linux's `begin_new_exec` and `commit_creds` have
/// it. Not inlined.
noinline fn commitExecCred(p: *Process, me: *thread.Thread, cred: *const Cred) void {
    var old_groups: ?*cred_mod.Groups = null;
    defer if (old_groups) |g| g.release(heap.allocator);
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    const new = cred.*;
    const dumpable = cred_mod.dumpableAfterExec(&me.cred) and !cred_mod.identityChanged(&me.cred, &new);
    p.dumpable.store(@intFromBool(dumpable), .release);
    if (cred_mod.identityChanged(&me.cred, &new)) setPdeathSignal(p, 0);
    me.cred = new;
    p.cred = new;
    p.main_tid = if (me.id == p.pid) 0 else me.id;
    if (me.groups) |g| g.retain();
    old_groups = p.groups;
    p.groups = me.groups;
}

/// What `execve` resets once the new program is in place: descriptors
/// marked close-on-exec, signal handlers, the thread's bases, extended
/// state and alternate stack, and a waiting `vfork` parent. Not inlined.
noinline fn resetForExec(p: *Process, me: *thread.Thread) void {
    closeOnExec(p);
    posix_timer.deleteAll(p); // as Linux: a new program has none

    {
        const held = p.signal_lock.acquire();
        defer p.signal_lock.release(held);
        for (p.signal_actions) |*a| {
            if (a.handler != 1) a.* = .{}; // SIG_IGN stays
        }
    }
    {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        me.fs_base = 0;
        me.gs_base = 0;
        @import("../arch/x86_64/percpu.zig").setUserBases(0, 0);
        if (me.fpuArea()) |area| fpu.resetCurrent(area);
    }
    me.signal_stack = .{};
    me.rseq = .{};
    me.rseq_resume = false;
    me.robust_head = 0; // a new program registers its own
    me.comm_len = 0; // named after the new program from now on
    me.signal_saved_mask = null;
    me.clear_child_tid = 0;
    {
        const held = tree_lock.acquire();
        defer tree_lock.release(held);
        if (p.vfork_pending) {
            p.vfork_pending = false;
            _ = p.exited.wakeAll();
        }
    }
}

/// Close the descriptors of `p` marked close-on-exec.
fn closeOnExec(p: *Process) void {
    while (true) {
        const of = blk: {
            const held = p.files_lock.acquire();
            defer p.files_lock.release(held);
            for (p.files, p.fd_info) |*slot, *ce| {
                if (!ce.cloexec) continue;
                ce.* = .{};
                const one = slot.* orelse continue;
                slot.* = null;
                break :blk one;
            }
            return;
        };
        descriptorClosed(p, of);
        open_file.unref(of); // outside the lock: it may free a pipe
    }
}

/// `p` has closed a descriptor of `of` (`close`, `dup2` over it,
/// close-on-exec): its POSIX record locks on that file go, as POSIX has
/// it, whatever other descriptors of it it still has. Not with a
/// descriptor of the file's name only (`O_PATH`), which is none of the
/// file's, as Linux's `filp_close`.
pub fn descriptorClosed(p: *Process, of: *open_file.OpenFile) void {
    if (!p.record_locks.load(.acquire) or of.kind != .file or of.path_flags != 0) return;
    @import("reclock.zig").releaseOwner(.{ .process = p.pid }, open_file.lockKey(of));
}

/// A program file `execve` is to run: its contents, and for a script the
/// interpreter to run instead and the arguments for it.
const ProgramFile = struct {
    image: []u8,
    run_path: ?[]const u8 = null,
    argv: ?[][]const u8 = null,
    /// What `run_path` and `argv` point into, freed with the image.
    argv_storage: ?[]u8 = null,
    /// The file's object in the page cache, held, if it has one
    /// (`ExecFiles.interp_object`).
    object: ?*filemap.FileObject = null,
};

/// `ExecFiles.readProgramAt` for a script (`first` starts with `#!`),
/// which it frees. Not inlined: its temporaries stay out of the frame
/// that is on the stack while the program is read.
noinline fn readScript(files: *ExecFiles, first: []u8, path: []const u8, argv: []const []const u8) ExecError!void {
    // The `#!` line parsed and the interpreter's arguments made in
    // frames of their own; the interpreter read from this small one (the
    // lookup goes deep): it holds what was parsed and the image, no more.
    var parsed: Script = undefined;
    try parseScript(first, path, &parsed);
    var object: ?*filemap.FileObject = null;
    // (Its own bits, not the script's, are what `execve` asks: Linux's
    // `bprm->file` is the interpreter by then.)
    const image = readWhole(parsed.storage[0..parsed.interp_len], &object, &files.setid) catch |e| {
        heap.allocator.free(parsed.storage);
        return e;
    };
    return scriptProgram(files, image, object, &parsed, argv);
}

/// What `parseScript` makes of a script's first line.
const Script = struct { storage: []u8, interp_len: usize, arg_len: usize };

/// For `readScript`: the interpreter's `image` and arguments as the
/// program of `files` (with its file's `object`, if any); all of them
/// freed if it cannot be.
noinline fn scriptProgram(files: *ExecFiles, image: []u8, object: ?*filemap.FileObject, parsed: *const Script, argv: []const []const u8) ExecError!void {
    errdefer heap.allocator.free(parsed.storage);
    errdefer heap.allocator.free(image);
    errdefer putObject(object);
    if (image.len >= 2 and image[0] == '#' and image[1] == '!') return error.NotExecutable; // one level, as on Linux
    files.program = try scriptArgs(image, parsed.storage, parsed.interp_len, parsed.arg_len, argv);
    files.program.?.object = object;
}

/// The interpreter path and its argument of the script `first`, and the
/// script's `path` behind them, copied into `out` (they outlive `first`,
/// which is freed here, whatever comes of it).
noinline fn parseScript(first: []u8, path: []const u8, out: *Script) ExecError!void {
    defer heap.allocator.free(first);
    const line_end = std.mem.indexOfScalar(u8, first[0..@min(first.len, 256)], '\n') orelse return error.NotExecutable;
    const line = std.mem.trim(u8, first[2..line_end], " \t");
    const sep = std.mem.indexOfAny(u8, line, " \t");
    const interp = if (sep) |i| line[0..i] else line;
    const arg = if (sep) |i| std.mem.trim(u8, line[i..], " \t") else "";
    if (interp.len == 0 or interp[0] != '/') return error.NotExecutable;
    const storage = try heap.allocator.alloc(u8, interp.len + arg.len + path.len);
    @memcpy(storage[0..interp.len], interp);
    @memcpy(storage[interp.len..][0..arg.len], arg);
    @memcpy(storage[interp.len + arg.len ..], path);
    out.* = .{ .storage = storage, .interp_len = interp.len, .arg_len = arg.len };
}

/// The interpreter's arguments: itself, its argument if there is one,
/// the script, then `argv` from its second on.
noinline fn scriptArgs(image: []u8, storage: []u8, interp_len: usize, arg_len: usize, argv: []const []const u8) ExecError!ProgramFile {
    const rest = if (argv.len > 0) argv[1..] else argv;
    const list = try heap.allocator.alloc([]const u8, @as(usize, 2) + @intFromBool(arg_len != 0) + rest.len);
    var n: usize = 0;
    list[n] = storage[0..interp_len];
    n += 1;
    if (arg_len != 0) {
        list[n] = storage[interp_len..][0..arg_len];
        n += 1;
    }
    list[n] = storage[interp_len + arg_len ..];
    n += 1;
    @memcpy(list[n..], rest);
    return .{ .image = image, .run_path = storage[0..interp_len], .argv = list, .argv_storage = storage };
}

/// The whole file at `path` (as the calling process's view shows it),
/// symbolic links followed, on the heap; its object as `readFile` gives.
/// With `setid`, what `execve` asks of the file there too, its mount's
/// `MS_NOSUID` by the path the walk came to (`setidAt`).
fn readWhole(path: []const u8, object: ?*?*filemap.FileObject, setid: ?*cred_mod.File) ExecError![]u8 {
    var nosuid = false;
    const image = try readFile(lookupFollowingWith(path, if (setid != null) &nosuid else null, true) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied => error.AccessDenied,
        else => error.FileNotFound,
    }, object, setid);
    if (setid) |out| out.nosuid = nosuid;
    return image;
}

/// The whole file of `node`, which it releases, on the heap, if it may
/// be run. With `object`, the file's object in the page cache too, held,
/// if it has one (a file on a disk: `vfs.Ops.map_object`), for its
/// segments to be mapped from (`elf.loadAt`); else null there, and they
/// are copied. With `setid`, what `execve` asks of the file it runs
/// there too (`setidOf`).
///
/// A file with an object is denied writers (`filemap.denyWriting`,
/// given up with the object: `putObject`) before its mode is looked at
/// and its bytes read: `error.TextBusy` while it is open for writing, as
/// on Linux. So the mode asked, the headers checked and the pages mapped
/// are of the same file, which nobody writes meanwhile.
fn readFile(node: vfs.Node, object: ?*?*filemap.FileObject, setid: ?*cred_mod.File) ExecError![]u8 {
    defer vfs.release(&node);
    const fo = if (object != null) objectOf(&node) else null;
    if (fo) |o| filemap.denyWriting(o) catch {
        filemap.put(o);
        return error.TextBusy;
    };
    errdefer putObject(fo);
    try checkExecutable(&node);
    if (setid) |out| out.* = setidOf(&node);
    const size = vfs.sizeOf(&node);
    const image = try heap.allocator.alloc(u8, size);
    errdefer heap.allocator.free(image);
    if (vfs.read(&node, 0, image) != size) return error.ReadFailed;
    if (object) |out| out.* = fo;
    return image;
}

/// Give up an object `readFile` gave: its hold, and its denial of writers.
fn putObject(object: ?*filemap.FileObject) void {
    const fo = object orelse return;
    filemap.allowWriting(fo);
    filemap.put(fo);
}

/// What `execve` asks of the file of `node` it runs (`cred.File`): its
/// mode, owner and group where its filesystem keeps them (the image's
/// files are user 0's). Whether its mount has `MS_NOSUID` is the
/// caller's to say, by the path it walked (`setidAt`). Not inlined.
noinline fn setidOf(node: *const vfs.Node) cred_mod.File {
    var out: cred_mod.File = .{};
    if (vfs.metaOf(node)) |m| {
        out = .{ .mode = m.mode, .uid = m.uid, .gid = m.gid };
    } else if (vfs.modeOfNode(node)) |m| out.mode = m;
    return out;
}

/// `file` (`setidOf`) of the file at `path`, as walked: under a mount
/// with `MS_NOSUID` its set-user-ID and set-group-ID bits count for
/// nothing. The mount is asked only for a file with one of them.
fn setidAt(file: *cred_mod.File, path: []const u8) void {
    if (file.mode & (cred_mod.S_ISUID | cred_mod.S_ISGID) != 0) file.nosuid = vfs.nosuidAt(path);
}

/// `readFile`'s object of `node`, held; null if it has none, or it could
/// not be made (the program is then copied, as from any other file).
fn objectOf(node: *const vfs.Node) ?*filemap.FileObject {
    const map = node.ops.map_object orelse return null;
    const n = map(node) catch return null;
    return filemap.of(&n);
}

/// The node of `object`, for `elf.loadAt`.
fn objectNode(object: ?*filemap.FileObject) ?vfs.Node {
    return if (object) |fo| filemap.node(fo) else null;
}

/// A program loaded into an address space of its own, ready to run: what
/// `spawn` starts a process with and `execve` replaces one's with.
const Image = struct {
    root: u64,
    regions: vm_regions.Regions,
    /// Where it starts (its interpreter's entry, if it has one), with which
    /// stack pointer, and the top of its stack.
    entry: u64,
    entry_rsp: u64,
    stack_top: u64,
    mmap_top: u64,
    /// Where the `brk` heap begins: the end of the program.
    brk: u64,
    /// Where its argument strings are on its stack (`Process.args`).
    args: [3]u64,
    /// Pages it takes: program, interpreter, stack, page tables.
    pages: u64,

    fn destroy(img: *const Image) void {
        var r = img.regions;
        r.deinit(heap.allocator);
        vmm.destroyAddressSpace(img.root);
    }
};

/// How many regions `buildImage` makes room for before it loads anything:
/// the segments of a program and of its interpreter (four or five each,
/// as linkers lay them out), the stack and the vDSO's two. More than that
/// still works: the list grows where it must.
const IMAGE_REGIONS = 16;

/// Load the program `image` into a new address space, with a stack holding
/// its arguments, environment and auxiliary vector, and its interpreter if
/// it names one. `name` is the path it is started under; `uid` and `gid`
/// are the process's users and groups (the layout of `Cred`'s), which go
/// on the stack as `AT_UID` and the rest. On error nothing is left. Not
/// inlined: its frame stays out of its callers'.
///
/// (What it makes goes into `out`, and what it is given comes through
/// pointers: in a Debug build a struct returned or passed by value is a
/// copy in the frame, and this frame is under the deepest part of loading
/// a program.)
noinline fn buildImage(name: []const u8, image: []const u8, options: *const SpawnOptions, limits: *const Limits, uid: [3]u32, gid: [3]u32, out: *Image) !void {
    const root = try vmm.createAddressSpace();
    errdefer vmm.destroyAddressSpace(root);

    // The regions of the new address space: the program's segments, then
    // the stack. They become the process's once it exists.
    out.regions = .{};
    const regions = &out.regions;
    errdefer regions.deinit(heap.allocator);
    // Room for the regions of a program and its interpreter now, while
    // the stack is shallow: the list would otherwise grow where a segment
    // is added, at the deepest point of loading (`elf.loadAt`), with the
    // allocator's own depth on top (measured 2026-11-30: the deepest
    // kernel stack of the test runs ended there).
    regions.reserve(heap.allocator, IMAGE_REGIONS) catch return error.OutOfMemory;
    const image_limits_now = imageLimits(limits.*);
    var program: elf.Loaded = undefined;
    const program_interp = try loadProgram(root, image, image_limits_now, options.randomize, regions, options.program_object, &program);
    const loaded = &program;

    var stack_pages: [STACK_PAGES]u64 = undefined; // physical; [0] is the highest page
    var layout: StackLayout = undefined;
    try setUpStack(root, regions, options.randomize, &stack_pages, &layout);
    const stack_top = layout.stack_top;
    const data_top = layout.data_top;
    const mmap_top = layout.mmap_top;
    const vdso_base = layout.vdso_base;
    // A program that names an interpreter (the dynamic loader) is not
    // started itself: the interpreter is loaded beside it and started,
    // and finds the program through the auxiliary vector.
    var interp_limits = image_limits_now;
    interp_limits.max_bytes -|= loaded.pages * pmm.PAGE_SIZE;
    var first_entry = loaded.entry;
    var interp_base: u64 = 0;
    var interp_pages: u64 = 0;
    if (program_interp) |path| {
        var interp: elf.Loaded = undefined;
        try if (options.interp_image) |read| loadInterpreterImage(root, read, interp_limits, regions, mmap_top, options.interp_object, &interp) else loadInterpreter(root, path, interp_limits, regions, mmap_top, &interp);
        first_entry = interp.entry;
        interp_base = interp.bias;
        interp_pages = interp.pages;
    }

    var start_pages: u64 = 0; // of the stack, beyond its first ones
    var args_at: [3]u64 = undefined;
    const entry_rsp = try writeStartupData(root, name, options, loaded, interp_base, vdso_base, uid, gid, &stack_pages, stack_top, data_top, &start_pages, &args_at);

    // Everything the program takes, now that its page tables exist (the
    // thread's kernel stack comes on top).
    const pages = loaded.pages + interp_pages + STACK_PAGES + start_pages + vmm.userTablePages(root);
    if (pages + kstack.STACK_PAGES > limits.max_pages) return error.TooLarge;
    out.root = root;
    out.entry = first_entry;
    out.entry_rsp = entry_rsp;
    out.args = args_at;
    out.stack_top = stack_top;
    out.mmap_top = mmap_top;
    out.brk = loaded.end;
    out.pages = pages;
}

/// Where `setUpStack` put the stack and what is around it.
const StackLayout = struct { stack_top: u64, data_top: u64, mmap_top: u64, vdso_base: u64 };

/// `buildImage`'s stack and vDSO: where the stack goes, and how far below
/// its top the program's startup data ends (a multiple of 16 bytes), so
/// that nothing on the stack is at a fixed offset within its page either;
/// its top pages, given now for the startup data (their physical addresses
/// in `stack_pages`); where mappings go, with the vDSO at the top of that.
/// Not inlined: its temporaries stay out of `buildImage`'s frame, which is
/// on the stack while programs are loaded.
noinline fn setUpStack(root: u64, regions: *vm_regions.Regions, randomize: bool, stack_pages: *[STACK_PAGES]u64, layout: *StackLayout) !void {
    const stack_top = if (randomize) STACK_TOP_MAX - random.below(STACK_RANDOM_PAGES) * pmm.PAGE_SIZE else STACK_TOP_MAX;
    const data_top = stack_top - (if (randomize) random.below(STACK_RANDOM_OFFSET / 16) * 16 else 0);

    // The stack may grow to `STACK_RESERVE`: all of that is its region,
    // and the pages come as they are touched (`user_memory.zig`).
    regions.add(heap.allocator, stack_top - STACK_RESERVE, STACK_RESERVE, vm_regions.Prot.rw, .stack) catch return error.OutOfMemory;
    for (0..STACK_PAGES) |i| {
        const phys = pmm.allocZeroed() orelse return error.OutOfMemory;
        vmm.map(root, stack_top - (i + 1) * pmm.PAGE_SIZE, phys, vmm.USER | vmm.WRITABLE | vmm.NX, false) catch |e| {
            pmm.free(phys); // not mapped, so destroying the address space would not free it
            return e;
        };
        stack_pages[i] = phys;
    }

    var mmap_top = stack_top - STACK_RESERVE - STACK_GAP;
    // The vDSO, at the top of where mappings go: its clock page, then the
    // image, shared by every process and faulted in when first touched.
    var vdso_base: u64 = 0;
    if (vdso.present()) {
        const vvar_at = mmap_top - vdso.PAGES * pmm.PAGE_SIZE;
        try regions.add(heap.allocator, vvar_at, pmm.PAGE_SIZE, .{ .read = true }, .vvar);
        try regions.add(heap.allocator, vvar_at + pmm.PAGE_SIZE, vdso.TEXT_PAGES * pmm.PAGE_SIZE, .{ .read = true, .exec = true }, .vdso);
        vdso_base = vvar_at + pmm.PAGE_SIZE;
        mmap_top = vvar_at - pmm.PAGE_SIZE; // a page apart from the first mapping
    }
    layout.* = .{ .stack_top = stack_top, .data_top = data_top, .mmap_top = mmap_top, .vdso_base = vdso_base };
}

/// Create a process named `name` that runs the ELF executable `image`.
///
/// Creates a new address space, loads `image` into it (`image` is copied and
/// may be freed afterwards), maps a zeroed 16 KiB user stack and spawns a
/// thread that enters user mode at the entry point. Returns immediately
/// without waiting for the process. The caller receives a reference to the
/// new process and must give it up with `wait` or `release`.
///
/// Fails with `error.TooManyProcesses` if an ancestor has reached its
/// descendant limit, `error.TooLarge` if the program does not fit the memory
/// limit, `error.OutOfMemory`, or an error of the ELF loader. On error
/// nothing is leaked and nothing is counted.
pub fn spawn(name: []const u8, image: []const u8, options: SpawnOptions) !*Process {
    const limits = options.limits orelse if (options.parent) |parent| parent.limits else Limits.default();
    var img: Image = undefined;
    // A new process starts with the default `Cred`: its users and groups
    // are 0, and so they go on its stack.
    try buildImage(name, image, &options, &limits, .{ 0, 0, 0 }, .{ 0, 0, 0 }, &img);
    errdefer img.destroy();
    return spawnWith(name, &img, options, limits);
}

/// The rest of `spawn`, once the program is loaded into `img`: the process
/// and its thread. Not inlined, so that `spawn`'s frame, which is on the
/// stack while the program is loaded (deep, in a Debug build), stays small.
/// On an error `spawn` destroys `img`.
noinline fn spawnWith(name: []const u8, img: *const Image, options: SpawnOptions, limits: Limits) !*Process {
    const regions = img.regions;
    const mmap_top = img.mmap_top;
    const pages = img.pages + kstack.STACK_PAGES;
    const loaded_end = img.brk;

    const p = try heap.allocator.create(Process);
    errdefer heap.allocator.destroy(p);
    const name_copy = try heap.allocator.dupe(u8, name);
    errdefer heap.allocator.free(name_copy);
    const fds = try newDescriptors(options.cwd);
    const console = fds.files[0].?;
    const files = fds.files;
    const fd_info = fds.cloexec;
    const cwd = fds.cwd;
    errdefer heap.allocator.destroy(console);
    errdefer heap.allocator.free(files);
    errdefer heap.allocator.free(fd_info);
    errdefer vfs.dirs.release(cwd);
    initNew(p, img, name_copy, limits, pages, options.parent, regions, loaded_end, mmap_top);
    if (options.memlock) |m| p.other_limits[abi.RLIMIT.MEMLOCK] = .{ .cur = m, .max = m };
    p.files = files;
    p.fd_info = fd_info;
    p.cwd = cwd;
    p.signal_actions = try newActions(null);
    errdefer heap.allocator.destroy(p.signal_actions);
    // (On an error below, the list is freed through `regions`, which
    // still refers to it; the structure goes separately.)

    // Everything that can fail for lack of memory happens before the
    // tree lock, which is held for the few lines that put the process in
    // the tree: it is in the tree exactly when its thread is started.
    const t = try thread.create(userStart, p);
    // (Taken back with `destroy` on an error below: it has no ID until
    // the last step, after which nothing fails.)
    errdefer thread.destroy(t);

    const held = tree_lock.acquire();
    defer tree_lock.release(held);
    if (options.parent) |parent| {
        assert.check(.process, parent.exit_code == null, "process '{s}' starts a child after exiting", .{parent.name});
    }
    try chargeDescendant(options.parent);
    linkChild(p);
    registerLocked(p);
    live += 1;
    p.pid = thread.assignId(t);
    p.pgid = if (options.parent) |parent| parent.pgid else p.pid;
    p.sid = if (options.parent) |parent| parent.sid else p.pid;
    p.thread_list = t;
    p.thread_count = 1;
    thread.start(t);
    return p;
}

/// Fill in the new process `p` of `spawn`. Not inlined: a `Process` built
/// in place is a temporary of over a kilobyte in a Debug build, which
/// would sit in `spawn`'s frame under the deep paths `spawn` takes before
/// it gets here (loading the program).
noinline fn initNew(p: *Process, img: *const Image, name: []u8, limits: Limits, pages: u64, parent: ?*Process, regions: vm_regions.Regions, loaded_end: u64, mmap_top: u64) void {
    p.* = .{
        .root = img.root,
        .start_ticks = timer.now(),
        .entry = img.entry,
        .stack_top = img.stack_top,
        .entry_rsp = img.entry_rsp,
        .args = img.args,
        .name = name,
        .limits = limits,
        .pages = pages,
        .parent = parent,
        .parent_pid = .init(if (parent) |q| q.pid else 0),
        .refs = if (parent != null) 3 else 2, // the thread's, the caller's, and the parent's list's
        .mem = .{
            .regions = regions,
            .brk_start = loaded_end,
            .brk_end = loaded_end,
            .mmap_top = mmap_top,
        },
    };
}

/// A new process's descriptor table, with the standard streams: three
/// descriptors for one open console; and its working directory. Not
/// inlined: it keeps `spawn`'s frame small.
noinline fn newDescriptors(cwd_path: []const u8) error{OutOfMemory}!struct { files: []?*open_file.OpenFile, cloexec: []Fd, cwd: *vfs.Dir } {
    const console = try heap.allocator.create(open_file.OpenFile);
    errdefer heap.allocator.destroy(console);
    console.* = .{ .kind = .console, .refs = 3 };
    const files = try heap.allocator.alloc(?*open_file.OpenFile, FILES_INITIAL);
    errdefer heap.allocator.free(files);
    const cloexec = try heap.allocator.alloc(Fd, FILES_INITIAL);
    errdefer heap.allocator.free(cloexec);
    const cwd = vfs.holdDirAt(cwd_path) orelse return error.OutOfMemory;
    @memset(cloexec, .{});
    @memset(files, null);
    @memset(files[0..3], console);
    return .{ .files = files, .cloexec = cloexec, .cwd = cwd };
}

/// Copy `data` to the address `addr` of a new process's stack, whose first
/// pages are `pages` (physical addresses, highest page first) below
/// `stack_top`. The address space is not loaded, so the pages are written
/// through the kernel's own mapping of them. What lies below those first
/// pages (arguments and an environment of more than a few KiB) gets a
/// page mapped in `root` as it is reached, each counted in `extra`; on an
/// error the caller destroys the address space, and those pages with it.
fn copyToStack(root: u64, pages: *const [STACK_PAGES]u64, stack_top: u64, addr: u64, data: []const u8, extra: *u64) !void {
    var done: usize = 0;
    // The page being written below the first ones: its index and address.
    var below: struct { page: u64, phys: u64 } = .{ .page = 0, .phys = 0 };
    while (done < data.len) {
        const at = addr + done;
        const page = (stack_top - 1 - at) / pmm.PAGE_SIZE;
        const offset: usize = @intCast(at % pmm.PAGE_SIZE);
        const n = @min(data.len - done, pmm.PAGE_SIZE - offset);
        const phys = if (page < STACK_PAGES) pages[page] else blk: {
            if (below.phys == 0 or below.page != page) {
                const new = pmm.allocZeroed() orelse return error.OutOfMemory;
                vmm.map(root, stack_top - (page + 1) * pmm.PAGE_SIZE, new, vmm.USER | vmm.WRITABLE | vmm.NX, false) catch |e| {
                    pmm.free(new); // not mapped, so destroying the address space would not free it
                    return e;
                };
                extra.* += 1;
                below = .{ .page = page, .phys = new };
            }
            break :blk below.phys;
        };
        @memcpy(pmm.physToVirt(phys)[offset..][0..n], data[done..][0..n]);
        done += n;
    }
}

/// Thread entry point for a new process: jump to the process's entry point in
/// ring 3 on its user stack. The scheduler has already loaded the process's
/// address space. Never returns.
fn userStart() void {
    const p = thread.current().process.?;
    context.enterUser(p.entry, p.entry_rsp);
}
