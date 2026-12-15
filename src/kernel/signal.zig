//! Signals: sending them, and delivering them on the way back to user
//! mode, as Linux does.
//!
//! A signal is sent to a thread (`tgkill`, a fault) or to a process
//! (`kill`, Ctrl+C), and is pending there until a thread that does not
//! block it comes back from the kernel: after a system call, or after an
//! interrupt or exception taken in user mode (`atSyscallReturn`,
//! `atInterruptReturn`). Then it is ignored, ends the process, or is
//! handed to the handler the program installed with `rt_sigaction`: the
//! thread's registers and signal mask are saved in a frame on its stack
//! (`signal_frame.zig`) and it goes on in the handler, which ends with
//! `rt_sigreturn` to put them back.
//!
//! A thread waiting in the kernel when a signal comes for it stops
//! waiting (`thread.dying` says so), and its system call returns `EINTR`;
//! with `SA_RESTART`, or if no handler ran, the call is made again instead.
//!
//! A fault in user mode (a bad pointer, a division by zero, an invalid
//! instruction) becomes `SIGSEGV`, `SIGBUS`, `SIGFPE`, `SIGILL` or
//! `SIGTRAP` for a program that handles it, and kills the program, as
//! before, for one that does not.
//!
//! Stopping and continuing, for job control: `SIGSTOP`, and `SIGTSTP`,
//! `SIGTTIN` and `SIGTTOU` where no handler takes them, stop the whole
//! process when delivered (`proc.stopLocked`); its threads then wait on
//! their way back to the program until `SIGCONT` continues it, which it
//! does as it is sent, whatever its action. Sending a stop signal throws
//! away a pending `SIGCONT`, and `SIGCONT` the pending stop signals, as on
//! Linux. The parent hears of both through `wait4` and `SIGCHLD`.
//!
//! The terminal's stop signals are thrown away for an orphaned process
//! group, and a group left orphaned with a stopped process in it gets
//! `SIGHUP` and `SIGCONT`.
//!
//! Real-time signals (`SIGRTMIN`, 32, to 64) are queued: each one sent
//! is delivered, with the `siginfo` it was sent with (`rt_sigqueueinfo`
//! gives a value), up to `RLIMIT_SIGPENDING` of them in a process. A
//! standard signal sent while it is pending is one signal, as on Linux,
//! with the details of the first. Signals can also be taken without a
//! handler: `rt_sigtimedwait`, and reading a `signalfd`.

const std = @import("std");
const rseq = @import("rseq.zig");
const root = @import("root");

const abi = @import("abi");
const arch_syscall = @import("../arch/x86_64/syscall.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const fpu = @import("../arch/x86_64/fpu.zig");
const idt = @import("../arch/x86_64/idt.zig");
const sysret = @import("../arch/x86_64/sysret.zig");
const nospec = @import("../arch/x86_64/nospec.zig");
const proc = @import("process.zig");
const sf = @import("signal_frame.zig");
const thread = @import("thread.zig");
const heap = @import("heap.zig");
const user_memory = @import("user_memory.zig");
const uaccess = @import("uaccess.zig");
const readiness = @import("readiness.zig");
const posix_timer = @import("posix_timer.zig");

const Process = proc.Process;
const Thread = thread.Thread;

/// Signals that cannot be blocked, caught or ignored.
pub const UNBLOCKABLE: u64 = bit(abi.SIGKILL) | bit(abi.SIGSTOP);

/// The bit of signal `sig` in a signal set.
pub fn bit(sig: u32) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

/// Signal numbers.
pub const SIG = struct {
    pub const HUP = 1;
    pub const INT = 2;
    pub const QUIT = 3;
    pub const ILL = 4;
    pub const TRAP = 5;
    pub const ABRT = 6;
    pub const BUS = 7;
    pub const FPE = 8;
    pub const KILL = 9;
    pub const USR1 = 10;
    pub const SEGV = 11;
    pub const USR2 = 12;
    pub const PIPE = 13;
    pub const ALRM = 14;
    pub const TERM = 15;
    pub const CHLD = 17;
    pub const CONT = 18;
    pub const STOP = 19;
    pub const TSTP = 20;
    pub const TTIN = 21;
    pub const TTOU = 22;
    pub const URG = 23;
    pub const XCPU = 24;
    pub const XFSZ = 25;
    pub const VTALRM = 26;
    pub const PROF = 27;
    pub const WINCH = 28;
};

/// `sa_flags`.
pub const SA = struct {
    pub const NOCLDSTOP = 0x1;
    pub const SIGINFO = 0x4;
    pub const ONSTACK = 0x0800_0000;
    pub const RESTART = 0x1000_0000;
    pub const NODEFER = 0x4000_0000;
    pub const RESETHAND = 0x8000_0000;
    pub const RESTORER = 0x0400_0000;
};

/// `si_code` values.
pub const SI = struct {
    pub const USER: i32 = 0;
    pub const KERNEL: i32 = 0x80;
    pub const TKILL: i32 = -6;
    /// `sigqueue`.
    pub const QUEUE: i32 = -1;
};
pub const SEGV_MAPERR: i32 = 1;
pub const SEGV_ACCERR: i32 = 2;
pub const BUS_ADRERR: i32 = 2;
pub const ILL_ILLOPN: i32 = 2;
pub const FPE_INTDIV: i32 = 1;
pub const FPE_FLTINV: i32 = 7;
pub const TRAP_BRKPT: i32 = 1;
pub const TRAP_TRACE: i32 = 2;

const SIG_DFL = 0;
const SIG_IGN = 1;

/// What a signal does when nobody catches it. (`SIGCONT` continues the
/// process when it is sent; delivered, it does nothing more.)
const Default = enum { terminate, ignore, stop };

fn defaultAction(sig: u32) Default {
    return switch (sig) {
        SIG.CHLD, SIG.URG, SIG.WINCH, SIG.CONT => .ignore,
        SIG.STOP, SIG.TSTP, SIG.TTIN, SIG.TTOU => .stop,
        else => .terminate,
    };
}

const STOP_SIGNALS: u64 = bit(SIG.STOP) | bit(SIG.TSTP) | bit(SIG.TTIN) | bit(SIG.TTOU);

/// Whether the parent `p` is to get `SIGCHLD` when a child stops or is
/// continued: unless its action for it has `SA_NOCLDSTOP`.
pub fn tellsOfStops(p: *Process) bool {
    return actionOf(p, SIG.CHLD).flags & SA.NOCLDSTOP == 0;
}

/// Whether the calling thread would take `sig` as it comes: not blocked
/// and not ignored. For the terminal, which sends `SIGTTIN` and `SIGTTOU`
/// only to a process they would stop, and fails the call with `EIO`
/// otherwise, as Linux does.
pub fn wouldTake(sig: u32) bool {
    const t = thread.current();
    const p = t.process orelse return false;
    if (t.signal_mask & bit(sig) != 0) return false;
    return actionOf(p, sig).handler != SIG_IGN;
}

/// What sending `sig` does at once, before it is pending: a stop signal
/// throws away a pending `SIGCONT`, and `SIGCONT` the pending stop
/// signals and continues the process. Tree lock held.
fn onSend(p: *Process, sig: u32) void {
    const drop: u64 = if (sig == SIG.CONT) STOP_SIGNALS else if (STOP_SIGNALS & bit(sig) != 0) bit(SIG.CONT) else return;
    {
        const held = p.signal_lock.acquire();
        defer p.signal_lock.release(held);
        _ = p.signal_pending.fetchAnd(~drop, .acq_rel);
        freeList(p, p.signal_queue.takeMask(drop));
        var t = p.thread_list;
        while (t) |one| : (t = one.proc_next) {
            _ = one.signal_pending.fetchAnd(~drop, .acq_rel);
            freeList(p, one.signal_queue.takeMask(drop));
        }
    }
    if (sig == SIG.CONT) proc.continueLocked(p);
}

/// The signal a CPU exception from ring 3 stands for (as `fault` sends).
pub fn forVector(vector: u64) u32 {
    return switch (vector) {
        0, 16, 19 => SIG.FPE,
        1, 3 => SIG.TRAP,
        6 => SIG.ILL,
        12, 17 => SIG.BUS,
        else => SIG.SEGV,
    };
}

fn actionOf(p: *Process, sig: u32) abi.SigAction {
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    return p.signal_actions[nospec.index(sig - 1, abi.NSIG)];
}

/// Whether `sig` would be thrown away on arrival: ignored, and nothing to
/// wake anyone for.
/// Whether `sig` is blocked where it is sent: by the thread `t`, or for
/// the process as a whole by one of its threads. A blocked signal is
/// never thrown away as ignored, as on Linux (`sig_ignored`): its action
/// may change before it is unblocked, and a program may take it with
/// `signalfd` or `sigwait` meanwhile; `script` waits for its child's
/// `SIGCHLD`, whose default is to be ignored, on a signalfd. With the
/// tree lock held (the threads stay).
fn blocked(p: *Process, t: ?*Thread, sig: u32) bool {
    if (t) |one| return one.signal_mask & bit(sig) != 0;
    var it = p.thread_list;
    while (it) |one| : (it = one.proc_next) {
        if (one.signal_mask & bit(sig) != 0) return true;
    }
    return false;
}

fn ignored(p: *Process, sig: u32) bool {
    if (sig == SIG.KILL or sig == SIG.STOP) return false;
    const action = actionOf(p, sig);
    return action.handler == SIG_IGN or (action.handler == SIG_DFL and defaultAction(sig) == .ignore);
}

// Sending

/// The first real-time signal (`SIGRTMIN` as the kernel numbers them; C
/// libraries keep the first two or three for themselves).
pub const SIGRTMIN = 32;

pub const SigInfo = sf.SigInfo;

/// One signal sent with what `siginfo` says about it, waiting to be
/// taken: every real-time signal sent, and a standard signal sent by a
/// program, once while it is pending.
pub const Queued = struct {
    next: ?*Queued = null,
    info: sf.SigInfo,
    /// The POSIX timer whose own entry this is (`posix_timer.zig`): never
    /// freed here, nor counted as queued (the timer is, while it exists).
    timer: ?*posix_timer.PosixTimer = null,
};

/// Signals sent with their `siginfo`, oldest first, for a thread or a
/// process. Under the process's `signal_lock`.
pub const Queue = struct {
    head: ?*Queued = null,
    tail: ?*Queued = null,

    fn push(q: *Queue, e: *Queued) void {
        e.next = null;
        if (q.tail) |last| last.next = e else q.head = e;
        q.tail = e;
    }

    /// How many wait in it (counted up to `most`): for the report of a
    /// hang, taken without the lock while the other CPUs are stopped.
    pub fn length(q: *const Queue, most: usize) usize {
        var n: usize = 0;
        var e = q.head;
        while (e) |one| : (e = one.next) {
            n += 1;
            if (n == most) break;
        }
        return n;
    }

    /// Take `e` out, if it is in.
    fn remove(q: *Queue, e: *Queued) void {
        var prev: ?*Queued = null;
        var it = q.head;
        while (it) |one| : ({
            prev = one;
            it = one.next;
        }) {
            if (one != e) continue;
            if (prev) |pr| pr.next = one.next else q.head = one.next;
            if (q.tail == one) q.tail = prev;
            one.next = null;
            return;
        }
    }

    fn has(q: *const Queue, sig: u32) bool {
        var e = q.head;
        while (e) |one| : (e = one.next) if (one.info.signo == @as(i32, @intCast(sig))) return true;
        return false;
    }

    /// Take out the oldest entry for `sig`, if there is one.
    fn takeSig(q: *Queue, sig: u32) ?*Queued {
        var prev: ?*Queued = null;
        var e = q.head;
        while (e) |one| : ({
            prev = one;
            e = one.next;
        }) {
            if (one.info.signo != @as(i32, @intCast(sig))) continue;
            if (prev) |pr| pr.next = one.next else q.head = one.next;
            if (q.tail == one) q.tail = prev;
            one.next = null;
            return one;
        }
        return null;
    }

    /// Take out every entry for a signal in `mask`; the caller frees them.
    fn takeMask(q: *Queue, mask: u64) ?*Queued {
        var out: ?*Queued = null;
        var link = &q.head;
        q.tail = null;
        while (link.*) |one| {
            if (bit(@intCast(one.info.signo)) & mask != 0) {
                link.* = one.next;
                one.next = out;
                out = one;
            } else {
                q.tail = one;
                link = &one.next;
            }
        }
        return out;
    }
};

/// Free a list of entries (from `takeMask`), counting them off `p`. A
/// timer's own entry is only no longer queued: the timer stays stopped
/// until it is set again, as Linux's.
fn freeList(p: *Process, list: ?*Queued) void {
    var e = list;
    while (e) |one| {
        e = one.next;
        one.next = null;
        if (one.timer) |pt| {
            pt.queued_in = null;
            continue;
        }
        p.signals_queued -= 1;
        heap.allocator.destroy(one);
    }
}

/// Throw away what is queued for `t`, which is leaving its process. With
/// the tree lock held.
pub fn dropThreadQueue(p: *Process, t: *Thread) void {
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    freeList(p, t.signal_queue.takeMask(~@as(u64, 0)));
}

/// Throw away what is queued for `p` as a whole, which is being freed.
pub fn dropProcessQueue(p: *Process) void {
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    freeList(p, p.signal_queue.takeMask(~@as(u64, 0)));
}

pub const SendError = error{
    /// The process has as many signals queued as `RLIMIT_SIGPENDING`
    /// allows, or there is no memory for one more (`EAGAIN`).
    Again,
};

/// Send `sig` (1-64) to the process `p` as a whole, or to its thread `t`:
/// the first thread that does not block it will take it (or `t`).
/// `SIGKILL` ends the process at once. `info` is what the handler's
/// `siginfo` says (null: a signal from the kernel, which says little);
/// with it a real-time signal is queued as often as it is sent, and a
/// standard one once. With the tree lock held, which keeps the threads
/// from going meanwhile. Callable from interrupt handlers with no `info`
/// and a standard signal: then nothing is allocated.
pub fn sendLocked(p: *Process, t: ?*Thread, sig: u32, info: ?sf.SigInfo) SendError!void {
    if (sig == SIG.KILL) return proc.requestKillLocked(p, sig);
    onSend(p, sig);
    if (ignored(p, sig) and !blocked(p, t, sig)) return;
    const pending_bits = if (t) |one| &one.signal_pending else &p.signal_pending;
    const realtime = sig >= SIGRTMIN;
    if (realtime or info != null) {
        const held = p.signal_lock.acquire();
        defer p.signal_lock.release(held);
        const queue = if (t) |one| &one.signal_queue else &p.signal_queue;
        // A standard signal is pending once, with the details of the first.
        const already = !realtime and pending_bits.load(.acquire) & bit(sig) != 0;
        if (!already) {
            const limit = p.other_limits[abi.RLIMIT.SIGPENDING].cur;
            const room = p.signals_queued < limit;
            if (room) {
                if (heap.allocator.create(Queued)) |e| {
                    e.* = .{ .info = info orelse sf.SigInfo.fromProcess(sig, SI.KERNEL, 0, 0) };
                    e.info.signo = @intCast(sig);
                    queue.push(e);
                    p.signals_queued += 1;
                } else |_| if (realtime) return error.Again;
            } else if (realtime) return error.Again;
        }
        _ = pending_bits.fetchOr(bit(sig), .acq_rel);
    } else {
        _ = pending_bits.fetchOr(bit(sig), .acq_rel);
    }
    tellSent(p, t, sig);
}

/// A signal `sig` is pending for `p` or its thread `t` now: a signalfd's
/// watchers are told, and a thread that may take it woken. Tree lock held.
inline fn tellSent(p: *Process, t: ?*Thread, sig: u32) void {
    _ = p.signal_version.fetchAdd(1, .monotonic);
    p.signal_source.changed(); // a signalfd may be waited on
    if (t) |one| return thread.interrupt(one);
    // Wake a thread that may take it: one that does not block it, if
    // there is one (it may be waiting in the kernel, or running a program
    // on another CPU, which is interrupted to come through the kernel).
    var it = p.thread_list;
    while (it) |one| : (it = one.proc_next) {
        if (one.signal_mask & bit(sig) != 0) continue;
        thread.interrupt(one);
        return;
    }
}

/// Send a POSIX timer's signal with the entry the timer keeps for it
/// (`posix_timer.zig`), to `p` or to its thread `t`: queued once at a
/// time, whatever else is pending, and never short of room (Linux's
/// `send_sigqueue`). False if it is thrown away, ignored. Tree lock held,
/// signal lock not; nothing allocated (from the timer interrupt).
pub fn sendTimerLocked(p: *Process, t: ?*Thread, e: *Queued) bool {
    const sig: u32 = @intCast(e.info.signo);
    if (sig == SIG.KILL) {
        proc.requestKillLocked(p, sig);
        return true;
    }
    onSend(p, sig);
    if (ignored(p, sig) and !blocked(p, t, sig)) return false;
    const pending_bits = if (t) |one| &one.signal_pending else &p.signal_pending;
    {
        const held = p.signal_lock.acquire();
        defer p.signal_lock.release(held);
        const pt = e.timer.?;
        if (pt.queued_in == null) {
            const queue = if (t) |one| &one.signal_queue else &p.signal_queue;
            queue.push(e);
            pt.queued_in = queue;
            pt.queued_bits = pending_bits;
        }
        _ = pending_bits.fetchOr(bit(sig), .acq_rel);
    }
    tellSent(p, t, sig);
    return true;
}

/// Take a timer's own entry back if it is queued: the timer is set again
/// or deleted. Its signal stays pending only if something else queued
/// it too. Signal lock held.
pub fn unqueueTimerLocked(e: *Queued) void {
    const pt = e.timer.?;
    const q = pt.queued_in orelse return;
    const sig: u32 = @intCast(e.info.signo);
    q.remove(e);
    if (!q.has(sig)) _ = pt.queued_bits.?.fetchAnd(~bit(sig), .acq_rel);
    pt.queued_in = null;
}

/// Send `sig` to the process `p` from the kernel (`sendLocked` without
/// `info`); a real-time signal that cannot be queued is lost.
pub fn sendProcessLocked(p: *Process, sig: u32) void {
    sendLocked(p, null, sig, null) catch {};
}

/// Send `sig` to the thread `t` of `p` from the kernel.
pub fn sendThreadLocked(p: *Process, t: *Thread, sig: u32) void {
    sendLocked(p, t, sig, null) catch {};
}

/// What `siginfo` says of a signal the calling thread's process sends
/// with `kill` (`SI_USER`) or `tgkill` (`SI_TKILL`): its process ID and
/// the calling thread's real user, as on Linux.
pub fn fromCaller(sig: u32, code: i32) sf.SigInfo {
    const me = thread.current();
    const pid: u32 = if (me.process) |p| @intCast(p.pid) else 0;
    return sf.SigInfo.fromProcess(sig, code, pid, me.cred.uid[0]);
}

/// `sendLocked` for `kill` and `tgkill`: from the calling process, with
/// `siginfo` saying so.
pub fn sendFromCallerLocked(p: *Process, t: ?*Thread, sig: u32) SendError!void {
    return sendLocked(p, t, sig, fromCaller(sig, if (t == null) SI.USER else SI.TKILL));
}

/// Whether the calling thread has a signal it does not block waiting for
/// it: what makes it stop waiting in the kernel (`thread.dying`).
pub fn pending(t: *const Thread) bool {
    const p = t.process orelse return false;
    const bits = t.signal_pending.load(.acquire) | p.signal_pending.load(.acquire);
    return bits & ~t.signal_mask != 0;
}

/// The signals pending for the calling thread, blocked ones included
/// (`rt_sigpending`).
pub fn pendingSet(t: *const Thread) u64 {
    const p = t.process orelse return 0;
    return t.signal_pending.load(.acquire) | p.signal_pending.load(.acquire);
}

/// A signal taken, with its `siginfo` if it was sent with one.
pub const Taken = struct { sig: u32, info: ?sf.SigInfo };

/// Take the next signal for `t` of those in `allowed`: the lowest-numbered,
/// its own before its process's, with what was queued for it. Null if
/// there is none.
pub fn take(t: *Thread, p: *Process, allowed: u64) ?Taken {
    var taken: Taken = undefined;
    return if (takeInto(t, p, allowed, &taken)) taken else null;
}

/// `take`, into `out`; false if there is nothing to take.
pub fn takeInto(t: *Thread, p: *Process, allowed: u64, out: *Taken) bool {
    // Nothing there: the usual case, after every system call; no lock.
    if ((t.signal_pending.load(.acquire) | p.signal_pending.load(.acquire)) & allowed == 0) return false;
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    for ([_]*std.atomic.Value(u64){ &t.signal_pending, &p.signal_pending }, [_]*Queue{ &t.signal_queue, &p.signal_queue }) |bits, queue| {
        const ready = bits.load(.acquire) & allowed;
        if (ready == 0) continue;
        const sig: u32 = @ctz(ready) + 1;
        out.sig = sig;
        out.info = null;
        if (queue.takeSig(sig)) |e| {
            out.info = e.info;
            if (e.timer) |pt| {
                // A timer's own: kept, and the timer set again.
                pt.queued_in = null;
                posix_timer.delivered(pt, &out.info.?);
            } else {
                p.signals_queued -= 1;
                heap.allocator.destroy(e);
            }
        }
        // A signal sent more often than taken stays pending: a real-time
        // one, or a timer's beside another of the same number (a
        // standard one is queued once otherwise: no look needed).
        if ((sig < SIGRTMIN and p.posix_timers == null) or !queue.has(sig)) _ = bits.fetchAnd(~bit(sig), .acq_rel);
        return true;
    }
    return false;
}

// Faults

/// A fault in user mode, which a program may handle: queue its signal for
/// the faulting thread with what `siginfo` and `sigcontext` say about it,
/// and return true; the signal is delivered on the way back
/// (`atInterruptReturn`). False if the program does not handle it (no
/// handler, ignored, or blocked: a fault cannot be put off), and the
/// caller kills it as before.
pub fn fault(vector: u64, error_code: u64, cr2: u64, rip: u64, past_end: bool) bool {
    const t = thread.current();
    const p = t.process orelse return false;
    const info: struct { sig: u32, code: i32, addr: u64 } = switch (vector) {
        0 => .{ .sig = SIG.FPE, .code = FPE_INTDIV, .addr = rip },
        1 => .{ .sig = SIG.TRAP, .code = TRAP_TRACE, .addr = rip },
        3 => .{ .sig = SIG.TRAP, .code = TRAP_BRKPT, .addr = rip },
        6 => .{ .sig = SIG.ILL, .code = ILL_ILLOPN, .addr = rip },
        13 => .{ .sig = SIG.SEGV, .code = SI.KERNEL, .addr = 0 },
        14 => if (past_end)
            .{ .sig = SIG.BUS, .code = BUS_ADRERR, .addr = cr2 }
        else
            .{ .sig = SIG.SEGV, .code = if (error_code & 1 != 0 or user_memory.isMapped(p, cr2)) SEGV_ACCERR else SEGV_MAPERR, .addr = cr2 },
        12, 17 => .{ .sig = SIG.BUS, .code = BUS_ADRERR, .addr = rip },
        16, 19 => .{ .sig = SIG.FPE, .code = FPE_FLTINV, .addr = rip },
        else => .{ .sig = SIG.SEGV, .code = SI.KERNEL, .addr = 0 },
    };
    if (t.signal_mask & bit(info.sig) != 0) return false;
    const action = actionOf(p, info.sig);
    if (action.handler == SIG_DFL or action.handler == SIG_IGN) return false;
    // A second fault while the frame for the first is being written
    // would come here again: the first's frame is what failed.
    if (t.signal_fault != null) return false;
    t.signal_fault = sf.SigInfo.fromFault(info.sig, info.code, info.addr);
    t.signal_fault_regs = .{ .err = error_code, .trapno = vector, .cr2 = if (vector == 14) cr2 else 0 };
    _ = t.signal_pending.fetchOr(bit(info.sig), .acq_rel);
    return true;
}

// Delivery

/// The registers a thread returns to user mode with, whichever way it
/// entered the kernel.
const Regs = union(enum) {
    syscall: *arch_syscall.Frame,
    interrupt: *idt.Frame,

    /// The registers as a signal frame keeps them, in `c` (the rest of it
    /// zero).
    fn contextInto(self: Regs, c: *sf.Context) void {
        @memset(std.mem.asBytes(c), 0);
        switch (self) {
            inline else => |f| {
                c.r8 = f.r8;
                c.r9 = f.r9;
                c.r10 = f.r10;
                c.r11 = f.r11;
                c.r12 = f.r12;
                c.r13 = f.r13;
                c.r14 = f.r14;
                c.r15 = f.r15;
                c.rdi = f.rdi;
                c.rsi = f.rsi;
                c.rbp = f.rbp;
                c.rbx = f.rbx;
                c.rdx = f.rdx;
                c.rax = f.rax;
                c.rcx = f.rcx;
                c.rsp = f.rsp;
                c.rip = f.rip;
                c.rflags = f.rflags;
                c.cs = @truncate(f.cs);
                c.ss = @truncate(f.ss);
            },
        }
    }

    fn rip(self: Regs) u64 {
        return switch (self) {
            inline else => |f| f.rip,
        };
    }

    /// Into a signal handler at `entry`, with its stack at `sp` and its
    /// three arguments: as `load` of the context the frame saved with
    /// those changed, and the flags the C ABI and Linux clear (direction
    /// and trap) cleared.
    fn enterHandler(self: Regs, entry: u64, sp: u64, a: u64, b: u64, c: u64) void {
        switch (self) {
            inline else => |f| {
                const flags = f.rflags & ~@as(u64, sysret.FLAG_TF | sysret.FLAG_RF | 0x400);
                f.rip = entry;
                f.rsp = sp;
                f.rdi = a;
                f.rsi = b;
                f.rdx = c;
                f.rax = 0;
                f.rcx = entry;
                f.r11 = flags;
                f.rflags = sysret.sanitizeFlags(flags);
                f.cs = sysret.USER_CS;
                f.ss = sysret.USER_SS;
            },
        }
    }

    /// Load the registers of `c`. Selectors are always user mode's,
    /// whatever `c` says; the flags and RIP are checked on the way out
    /// (`sysret.zig`), as for any return.
    fn ripPtr(self: Regs) rseq.Ip {
        return switch (self) {
            inline else => |f| .{ .ptr = &f.rip },
        };
    }

    fn load(self: Regs, c: *const sf.Context) void {
        switch (self) {
            inline else => |f| {
                f.r8 = c.r8;
                f.r9 = c.r9;
                f.r10 = c.r10;
                f.r11 = c.r11;
                f.r12 = c.r12;
                f.r13 = c.r13;
                f.r14 = c.r14;
                f.r15 = c.r15;
                f.rdi = c.rdi;
                f.rsi = c.rsi;
                f.rbp = c.rbp;
                f.rbx = c.rbx;
                f.rdx = c.rdx;
                f.rax = c.rax;
                f.rcx = c.rcx;
                f.rsp = c.rsp;
                f.rip = c.rip;
                f.rflags = sysret.sanitizeFlags(c.rflags);
                f.cs = sysret.USER_CS;
                f.ss = sysret.USER_SS;
            },
        }
    }
};

/// Calls that `SA_RESTART` makes again when a handler interrupted them;
/// the rest return `EINTR`, as on Linux (`poll`, `nanosleep` and the
/// like never restart after a handler).
fn restartable(number: u64) bool {
    return switch (number) {
        abi.Sys.read, abi.Sys.readv, abi.Sys.write, abi.Sys.writev, abi.Sys.pread64, abi.Sys.pwrite64, abi.Sys.ioctl, abi.Sys.futex, abi.Sys.wait4, abi.Sys.open, abi.Sys.openat => true,
        else => false,
    };
}

/// Calls that wait for a signal and so end with one in every case.
fn neverRestarted(number: u64) bool {
    return number == abi.Sys.rt_sigsuspend;
}

/// On the way back from a system call: deliver what is pending, and make
/// an interrupted call again where that is what should happen. Returns
/// true if the registers changed in a way only `iretq` restores.
pub fn atSyscallReturn(f: *arch_syscall.Frame, number: u64) bool {
    const t = thread.current();
    const p = t.process orelse return false;
    proc.waitWhileStopped();
    // Switched onto a CPU since it last ran here: its `rseq` area (a
    // system call inside a critical section is the program's error, but
    // the section is aborted all the same, as on Linux).
    const ip_before = f.rip;
    if (!rseq.atReturn(t, .{ .ptr = &f.rip })) proc.exitForFault(SIG.SEGV);
    if (f.rip != ip_before) return true; // to the abort address, by `iretq`
    // `rt_sigreturn` has put back a whole context already, and the mask
    // with it: a signal that waited for the handler to end is delivered
    // now, on top of that context, as on Linux (nothing to make again).
    if (number == abi.Sys.rt_sigreturn) {
        const outcome = deliverNext(t, p, .{ .syscall = f }, null);
        t.signals_back_to_back = if (outcome == .handled) t.signals_back_to_back + 1 else 0;
        return true;
    }
    const interrupted = f.rax == abi.err(.INTR) and !neverRestarted(number);
    const outcome = deliverNext(t, p, .{ .syscall = f }, if (interrupted) number else null);
    // `rt_sigsuspend` with nothing handled: its mask is undone here; with
    // a handler, the frame took the saved one.
    if (outcome != .handled) {
        if (t.signal_saved_mask) |m| {
            t.signal_mask = m;
            t.signal_saved_mask = null;
        }
    }
    switch (outcome) {
        .none, .ignored => {
            // Interrupted, and no handler ran: the call is made again,
            // as if nothing had happened.
            if (interrupted) restart(f, number);
            return outcome == .ignored and interrupted;
        },
        .handled => return true,
    }
}

/// Whether the way back from system call `number` has anything to do
/// besides returning: the process is ending or being replaced, is
/// stopped, a signal the thread does not block is pending, a mask is to be
/// put back (`rt_sigsuspend`), the call was cut short (`EINTR`, perhaps to
/// be made again), or it was `rt_sigreturn`. One look at the thread and
/// its process, so that the usual call, with none of that, pays for no
/// more (`process.dieIfKilled` and `atSyscallReturn` do the work when
/// there is some, and look at all of it again).
pub inline fn returnWorkPending(t: *const Thread, f: *const arch_syscall.Frame, number: u64) bool {
    const p = t.process orelse return false;
    if (number == abi.Sys.rt_sigreturn or f.rax == abi.err(.INTR) or t.signal_saved_mask != null) return true;
    if (proc.ending(p) or p.exec_thread.load(.acquire) != null or p.stopped.load(.acquire) or t.rseq_resume) return true;
    return (t.signal_pending.load(.acquire) | p.signal_pending.load(.acquire)) & ~t.signal_mask != 0;
}

/// Back to the `syscall` instruction, with its number in RAX again.
fn restart(f: *arch_syscall.Frame, number: u64) void {
    f.rax = number;
    f.rip -= 2; // `syscall` is two bytes
    f.rcx = f.rip;
}

/// On the way back to user mode from an interrupt or exception.
pub fn atInterruptReturn(f: *idt.Frame) void {
    const t = thread.current();
    const p = t.process orelse return;
    proc.waitWhileStopped();
    if (!rseq.atReturn(t, .{ .ptr = &f.rip })) proc.exitForFault(SIG.SEGV);
    if (!pending(t)) return;
    _ = deliverNext(t, p, .{ .interrupt = f }, null);
}

const Outcome = enum { none, ignored, handled };

/// Deliver the next signal for `t`, if there is one: ignore it, end the
/// process for it, or set the thread up to run its handler. `interrupted`
/// is the number of a system call that was cut short for it, to be made
/// again first if the handler has `SA_RESTART`.
fn deliverNext(t: *Thread, p: *Process, regs: Regs, interrupted: ?u64) Outcome {
    var outcome: Outcome = .none;
    var taken: Taken = undefined;
    while (takeInto(t, p, ~t.signal_mask, &taken)) {
        const sig = taken.sig;
        const action = actionOf(p, sig);
        const from_fault = t.signal_fault != null and t.signal_fault.?.signo == @as(i32, @intCast(sig));
        if (action.handler == SIG_IGN or (action.handler == SIG_DFL and defaultAction(sig) == .ignore)) {
            outcome = .ignored;
            continue;
        }
        if (action.handler == SIG_DFL and defaultAction(sig) == .stop) {
            // The terminal's stop signals are thrown away for a group no
            // shell is left to continue (`SIGSTOP` is not), as on Linux.
            if (sig != SIG.STOP and proc.ownGroupOrphaned()) {
                outcome = .ignored;
                continue;
            }
            // The whole process stops here, this thread with it; an
            // interrupted call is made again once it is continued.
            proc.stopProcess(p, sig);
            proc.waitWhileStopped();
            outcome = .ignored;
            continue;
        }
        if (action.handler == SIG_DFL) {
            if (from_fault) t.signal_fault = null;
            proc.exitBySignal(sig);
        }
        // A handler. An interrupted call is made again when it returns, if
        // the handler asks for that.
        if (interrupted) |number| {
            switch (regs) {
                .syscall => |f| if (action.flags & SA.RESTART != 0 and restartable(number)) restart(f, number),
                .interrupt => {},
            }
        }
        // Where the program was, for the record (see `Thread.signal_at`).
        const at = regs.rip();
        t.signals_handled += 1;
        t.signals_at_same = if (at == t.signal_at) t.signals_at_same + 1 else 0;
        t.signal_at = at;
        // (The signal's information is read where it is, by the frame
        // that is written: `setUpHandler`.)
        setUpHandler(t, p, regs, sig, &action, &taken, from_fault) catch |e| cannotDeliver(e, p, sig);
        return .handled;
    }
    return outcome;
}

/// No room for the frame, a stack that cannot be written, a handler with
/// nowhere to return to: the program cannot be told, and dies of it, as
/// on Linux.
noinline fn cannotDeliver(e: anyerror, p: *Process, sig: u32) noreturn {
    const why = switch (e) {
        error.NoRestorer => "a handler without SA_RESTORER",
        error.NoRoom => "no room on its stack for a signal frame",
        error.BadRseq => "an rseq area or critical section that cannot be used",
        else => "a signal frame that cannot be written",
    };
    root.print("\n*** thread {d} ({s}): {s} for signal {d}, killed\n", .{ thread.id(), p.name, why, sig });
    proc.exitForFault(SIG.SEGV);
}

/// Set the thread up to run the handler `action` of signal `sig`: the
/// signal frame on the program's stack (with what `taken` says of the
/// signal, or the fault the thread made, `from_fault`), the registers.
///
/// (Everything goes where it is to be, through pointers: in a Debug build
/// each struct made or passed by value is a copy of its own in the frame,
/// and this frame is under every copy to the program's stack, each of
/// which may fault: one of the deepest paths there is.)
fn setUpHandler(t: *Thread, p: *Process, regs: Regs, sig: u32, action: *const abi.SigAction, taken: *const Taken, from_fault: bool) !void {
    // The fault's information is the thread's no more, whatever happens.
    defer t.signal_fault = null;
    if (action.flags & SA.RESTORER == 0 or action.restorer == 0) return error.NoRestorer;
    // A critical section the thread was in is aborted: the handler
    // returns to its abort address (`rseq.zig`).
    if (!rseq.beforeSignal(t, regs.ripPtr())) return error.BadRseq;
    const old_mask = t.signal_saved_mask orelse t.signal_mask;
    t.signal_saved_mask = null;

    var frame: sf.Frame = undefined;
    frame.pretcode = action.restorer;
    const ctx = &frame.uc.mcontext;
    regs.contextInto(ctx);
    if (from_fault) {
        ctx.err = t.signal_fault_regs.err;
        ctx.trapno = t.signal_fault_regs.trapno;
        ctx.cr2 = t.signal_fault_regs.cr2;
    }
    ctx.oldmask = old_mask;
    infoInto(&frame.info, t, sig, taken, from_fault);

    // The FP state as it is now, which the handler is not to see.
    const xsave = fpu.currentMode() == .xsave;
    const area_size = fpu.areaSize();
    const fp_size: u64 = if (xsave) area_size + 4 else area_size;
    const area_ptr = t.fpuArea() orelse return error.NoFpArea;
    fpu.saveCurrent(area_ptr);

    const alt: sf.Stack = .{ .sp = t.signal_stack.sp, .flags = t.signal_stack.flags, .size = t.signal_stack.size };
    const at = try sf.place(ctx.rsp, action.flags & SA.ONSTACK != 0, alt, fp_size);
    ctx.fpstate = at.fpstate;

    // The FP image goes to the program's stack straight from the thread's
    // save area, and Linux's marks of an XSAVE image over and behind it:
    // no copy of the image is made to mark (it is up to 2.7 KiB, too much
    // for a kernel stack frame, and was a heap block for every signal).
    // (If the thread is switched away from while it copies, the same
    // state is saved to the area again: the registers have not changed.)
    try uaccess.copyToUser(at.fpstate, area_ptr[0..area_size]);
    if (xsave) try copyXsaveMarks(at.fpstate, area_size);

    frame.uc.flags = (if (xsave) @as(u64, sf.UC_FP_XSTATE) else 0) | sf.UC_SIGCONTEXT_SS | sf.UC_STRICT_RESTORE_SS;
    frame.uc.link = 0;
    frame.uc.stack = .{
        .sp = alt.sp,
        .size = alt.size,
        .flags = if (at.on_alt_stack) abi.SS.ONSTACK else alt.flags,
    };
    frame.uc.sigmask = old_mask;
    try uaccess.copyToUser(at.frame, std.mem.asBytes(&frame));

    // The handler: its arguments, a clean FP state, and the signal mask
    // with what it asked to block, and the signal itself unless it said
    // otherwise.
    var mask = old_mask | (action.mask & ~UNBLOCKABLE);
    if (action.flags & SA.NODEFER == 0) mask |= bit(sig);
    t.signal_mask = mask & ~UNBLOCKABLE;
    if (action.flags & SA.RESETHAND != 0) {
        const held = p.signal_lock.acquire();
        defer p.signal_lock.release(held);
        p.signal_actions[nospec.index(sig - 1, abi.NSIG)] = .{};
    }
    // The saved context is in the frame now; the registers become the
    // handler's.
    regs.enterHandler(action.handler, at.frame, sig, at.frame + @offsetOf(sf.Frame, "info"), at.frame + @offsetOf(sf.Frame, "uc"));
    t.fpu_filling = true; // the registers still hold what the handler is not to see
    fpu.initArea(area_ptr[0..area_size]);
    loadFilled(t, area_ptr);
}

/// What the frame of a handler of `sig` says of the signal (`setUpHandler`).
fn infoInto(out: *sf.SigInfo, t: *const Thread, sig: u32, taken: *const Taken, from_fault: bool) void {
    if (from_fault) {
        out.* = t.signal_fault.?;
    } else if (taken.info) |*info| {
        out.* = info.*;
    } else out.* = sf.SigInfo.fromProcess(sig, SI.KERNEL, 0, 0);
}

/// Linux's marks of an XSAVE image at `fpstate` on the program's stack,
/// `area_size` bytes long: its description over the FXSAVE part's
/// software-reserved bytes, and the second magic word behind it.
fn copyXsaveMarks(fpstate: u64, area_size: usize) !void {
    const description = sf.xsaveDescription(@intCast(area_size), fpu.enabledFeatures());
    try uaccess.copyToUser(fpstate + sf.SW_BYTES_OFFSET, &description);
    try uaccess.copyToUser(fpstate + area_size, &sf.XSAVE_END);
}

// Calls

/// `rt_sigreturn`: put back what the frame at the calling thread's stack
/// says (its registers, signal mask, alternate stack and FP state): the
/// handler has returned to its restorer, which made this call. What the
/// program changed in the frame counts, within what is safe: user mode's
/// selectors whatever it wrote, user-settable flags only, a return address
/// checked on the way out like any, an FP image that cannot fault. A frame
/// that cannot be read ends the process, as on Linux.
pub fn sigreturn(f: *arch_syscall.Frame) void {
    const t = thread.current();
    const p = t.process.?;
    const frame_addr = f.rsp -% 8; // the handler's `ret` took the return address
    var frame: sf.Frame = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&frame), frame_addr) catch return badFrame(p);
    const ctx = &frame.uc.mcontext;
    t.signal_mask = frame.uc.sigmask & ~UNBLOCKABLE;

    // The alternate stack, as `sigaltstack` would take it; not while on it.
    const s = frame.uc.stack;
    if (s.flags & abi.SS.DISABLE != 0) {
        t.signal_stack = .{};
    } else if (s.size >= abi.SS.MIN_SIZE) {
        t.signal_stack = .{ .sp = s.sp, .size = s.size, .flags = 0 };
    }

    // The FP state: the whole XSAVE image if the frame carries Linux's
    // description of one, the FXSAVE part otherwise, the reset state if
    // there is none.
    const area_ptr = t.fpuArea().?;
    const area_size = fpu.areaSize();
    const xsave = fpu.currentMode() == .xsave;
    // From here until the area is loaded the registers are not the
    // thread's state: a switch must not save them over what is put in the
    // area (`Thread.fpu_filling`).
    t.fpu_filling = true;
    if (ctx.fpstate == 0) {
        fpu.initArea(area_ptr[0..area_size]);
    } else {
        // The image is read straight into the thread's save area (it was
        // a heap block for every signal before).
        var end: [4]u8 = @splat(0);
        const read = uaccess.copyFromUser(area_ptr[0..area_size], ctx.fpstate);
        const read_end = if (xsave) uaccess.copyFromUser(&end, ctx.fpstate + area_size) else {};
        if (std.meta.isError(read) or std.meta.isError(read_end)) {
            // Its state is lost with the frame; it ends with a clean one.
            fpu.initArea(area_ptr[0..area_size]);
            loadFilled(t, area_ptr);
            return badFrame(p);
        }
        const whole = xsave and sf.hasXsaveMarksApart(area_ptr[0..area_size], end, @intCast(area_size));
        if (xsave and !whole) {
            // Only the x87 and SSE state: the header says so, and nothing
            // of what the program had behind it stays.
            @memset(area_ptr[sf.LEGACY_SIZE..area_size], 0);
            std.mem.writeInt(u64, area_ptr[sf.LEGACY_SIZE..][0..8], 0x3, .little);
        }
        sf.sanitizeFp(area_ptr[0..area_size], xsave, fpu.enabledFeatures(), fpu.mxcsrMask());
    }
    loadFilled(t, area_ptr);
    const regs: Regs = .{ .syscall = f };
    regs.load(ctx);
}

/// For the kernel's tests: called when a thread has filled its save area
/// and has not loaded it yet, the moment a switch must leave the area
/// alone (the tests make one happen there). Null otherwise.
pub var before_load: ?*const fn () void = null;

/// Load the FP state in the thread's save area, which the thread has
/// filled in itself, and let a switch save and load it again. In one
/// step: a switch between the two would save the registers, which are not
/// the thread's yet, over the area.
fn loadFilled(t: *Thread, area: [*]align(fpu.AREA_ALIGN) u8) void {
    if (before_load) |call| call();
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    fpu.switchState(null, area);
    t.fpu_filling = false;
}

fn badFrame(p: *Process) void {
    root.print("\n*** thread {d} ({s}): rt_sigreturn without a readable signal frame, killed\n", .{ thread.id(), p.name });
    proc.exitForFault(SIG.SEGV);
}
