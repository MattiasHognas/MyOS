//! Pseudo-terminals: a terminal made in software, with a program at each
//! end, as Linux's (`/dev/ptmx` and `/dev/pts`).
//!
//! Opening `/dev/ptmx` makes one and gives its **master** end; the
//! **slave** end is `/dev/pts/<n>`, a terminal like the console for the
//! program that runs on it (a shell, say). What the master writes is
//! typed on the slave: it goes through the same line discipline as the
//! console's keys (`tty_core.zig`: line editing, echo, Ctrl+C), and the
//! slave reads it. What the slave writes, and the echo, goes the other
//! way with its output processing (a newline as carriage return and
//! newline) and waits for the master to read it. A terminal emulator,
//! `ssh`, `script` and `tmux` are masters.
//!
//! As on Linux:
//! - The slave is locked when made: it opens (`EIO`) only once the master
//!   has unlocked it (`TIOCSPTLCK`, glibc's `unlockpt`). `TIOCGPTN` gives
//!   its number; `TIOCGPTPEER` opens it from the master.
//! - Each pseudo-terminal has its own settings, window size, foreground
//!   process group and session (`process.zig` keeps those two, under the
//!   tree lock): Ctrl+C typed on it interrupts its foreground group, not
//!   the console's. A session leader without a controlling terminal that
//!   opens a slave (without `O_NOCTTY`), or asks (`TIOCSCTTY`), takes it
//!   as its controlling terminal; `/dev/tty` is then that slave.
//! - The master's writer waits while nobody reads the slave and its
//!   input is full; the slave's writer while nobody reads the master and
//!   the output (`OUT_MAX`) is full.
//! - **Hang-up:** when the master is closed, the slave reads end of file
//!   and writes fail (`EIO`); the session leader whose controlling
//!   terminal it was gets `SIGHUP` and `SIGCONT`, and the session loses it.
//!   When every slave descriptor is closed after one was opened, the
//!   master reads `EIO` once the output is read, and `poll` says hung up.
//!   `/dev/pts/<n>` is listed while the master is open; its number is
//!   free again once the last descriptor of either end is closed.
//!
//! Not offered: packet mode (`TIOCPKT`), flow control by Ctrl+S and
//! Ctrl+Q, the other control characters and `VMIN`/`VTIME` other than one
//! character and no timeout (as for the console).

const std = @import("std");

const abi = @import("abi");
const heap = @import("heap.zig");
const proc = @import("process.zig");
const readiness = @import("readiness.zig");
const devpts = @import("fs/devpts.zig");
const signal = @import("signal.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const tty = @import("tty.zig");
const tty_core = @import("tty_core.zig");
const io = @import("io.zig");

/// Pseudo-terminals at once (Linux: 4096 by default, `kernel.pty.max`).
pub const MAX = 256;
/// Output waiting for the master to read it.
pub const OUT_MAX = 4096;
/// `/dev/pts/<n>`'s device numbers: major 136 on, as on Linux.
pub const MAJOR = 136;

pub const Pty = struct {
    /// Its number: `/dev/pts/<index>`.
    index: u32,
    /// Its input, settings and output, and the ends' states.
    lock: SpinLock = .{ .rank = .condition },
    core: tty_core.Tty = .{},
    out: [OUT_MAX]u8 = undefined,
    out_head: usize = 0,
    out_len: usize = 0,
    /// Threads waiting at either end, for anything: woken at every change.
    waiters: io.Queue = .{},
    /// For `poll` and `epoll`, both ends.
    source: readiness.Source = .{},
    /// Edges, for edge-triggered `epoll`: of what goes to the slave
    /// (typed input; room for the master to type) and of what goes to the
    /// master (output; room for the slave to write).
    to_slave: u64 = 0,
    to_master: u64 = 0,
    master_open: bool = true,
    /// Open files on the slave, and whether there ever was one.
    slaves: u32 = 0,
    slave_seen: bool = false,
    /// Locked against opening the slave until `unlockpt`.
    locked: bool = true,
    window: abi.WinSize = .{ .rows = 0, .cols = 0 },
    /// Who made it: whose `/dev/pts/<n>` is (`stat`), until `chown` gives
    /// it to another; and its permission bits (`chmod`).
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u16 = 0o620,
    /// Open files on either end; it goes with the last.
    refs: std.atomic.Value(u32) = .init(1),
    /// The session it is the controlling terminal of (0: none), and its
    /// foreground process group (0: none). Under the process tree lock:
    /// `process.zig`.
    session: u64 = 0,
    foreground: u64 = 0,

    fn changedLocked(t: *Pty, slave_side: bool, master_side: bool) void {
        if (slave_side) t.to_slave +%= 1;
        if (master_side) t.to_master +%= 1;
        _ = t.waiters.endAll(0);
        t.source.changed();
    }

    fn pushOut(t: *Pty, bytes: []const u8) void {
        for (bytes) |b| {
            if (t.out_len == OUT_MAX) return; // (echo when nobody reads: dropped)
            t.out[(t.out_head + t.out_len) % OUT_MAX] = b;
            t.out_len += 1;
        }
    }

    fn outRoom(t: *const Pty) usize {
        return OUT_MAX - t.out_len;
    }
};

var table_lock: SpinLock = .{ .rank = .condition };
var table: [MAX]?*Pty = @splat(null);

/// Make a pseudo-terminal, its master open (the caller's open file holds
/// the one reference). `error.NoSpace` when `MAX` are in use (Linux's
/// `ENOSPC`).
pub fn create(uid: u32, gid: u32) error{ NoSpace, OutOfMemory }!*Pty {
    const t = try heap.allocator.create(Pty);
    t.* = .{ .index = 0, .uid = uid, .gid = gid };
    const placed = blk: {
        const held = table_lock.acquire();
        defer table_lock.release(held);
        for (&table, 0..) |*slot, i| {
            if (slot.* != null) continue;
            t.index = @intCast(i);
            slot.* = t;
            break :blk true;
        }
        break :blk false;
    };
    if (!placed) {
        heap.allocator.destroy(t);
        return error.NoSpace;
    }
    devpts.changed(t.index); // its name in `/dev/pts`
    return t;
}

fn free(s: *readiness.Source) void {
    const t: *Pty = @fieldParentPtr("source", s);
    heap.allocator.destroy(t);
}

/// Take another reference (a new open file on it).
pub fn retain(t: *Pty) void {
    _ = t.refs.fetchAdd(1, .monotonic);
}

/// Another reference if it has any left; false if it is going. For the
/// process tree's pointers, which hold none.
pub fn tryRetain(t: *Pty) bool {
    var have = t.refs.load(.monotonic);
    while (have != 0) {
        have = t.refs.cmpxchgWeak(have, have + 1, .acquire, .monotonic) orelse return true;
    }
    return false;
}

fn unref(t: *Pty) void {
    if (t.refs.fetchSub(1, .acq_rel) != 1) return;
    proc.forgetPty(t); // no process's controlling terminal any more
    {
        const held = table_lock.acquire();
        defer table_lock.release(held);
        table[t.index] = null;
    }
    t.source.retire(free);
}

/// The master's open file has gone: the slave is hung up.
pub fn closeMaster(t: *Pty) void {
    // The session is told first (`SIGHUP`), then the readers are woken,
    // as Linux's hang-up does: woken first, a reader got end of file and
    // its program could end before the signal came (CI, 2026-12-01).
    proc.hangUpPty(t);
    {
        const held = t.lock.acquire();
        defer t.lock.release(held);
        @atomicStore(bool, &t.master_open, false, .monotonic); // (`find` looks without the lock)
        t.changedLocked(true, true);
    }
    devpts.changed(t.index); // its name gone from `/dev/pts`
    unref(t);
}

/// A slave's open file has gone.
pub fn closeSlave(t: *Pty) void {
    {
        const held = t.lock.acquire();
        defer t.lock.release(held);
        t.slaves -= 1;
        if (t.slaves == 0) t.changedLocked(true, true);
    }
    unref(t);
}

/// The pseudo-terminal `/dev/pts/<index>`, with a reference for the
/// caller's new open file on its slave; `error.NotFound` if there is none
/// (or its master is closed), `error.Locked` before `unlockpt`.
pub fn openSlave(index: u64) error{ NotFound, Locked }!*Pty {
    const t = blk: {
        if (index >= MAX) return error.NotFound;
        const held = table_lock.acquire();
        defer table_lock.release(held);
        const t = table[@intCast(index)] orelse return error.NotFound;
        if (!tryRetain(t)) return error.NotFound;
        break :blk t;
    };
    return addSlave(t) catch |e| {
        unref(t);
        return e;
    };
}

/// A new open file on `t`'s slave (`TIOCGPTPEER`); the caller has taken
/// the reference for it.
pub fn addSlave(t: *Pty) error{ NotFound, Locked }!*Pty {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    if (!t.master_open) return error.NotFound;
    if (t.locked) return error.Locked;
    t.slaves += 1;
    t.slave_seen = true;
    return t;
}

/// What `stat` says of `/dev/pts/<index>`, if it is there.
pub fn find(index: u64) ?struct { uid: u32, gid: u32, mode: u16 } {
    if (index >= MAX) return null;
    const held = table_lock.acquire();
    defer table_lock.release(held);
    const t = table[@intCast(index)] orelse return null;
    if (!@atomicLoad(bool, &t.master_open, .monotonic)) return null;
    return .{ .uid = t.uid, .gid = t.gid, .mode = t.mode };
}

/// Give `/dev/pts/<index>` another owner or group (null: as it is), as
/// `chown` of the node does (what `sudo` and a login do to the terminal
/// they made for someone); false if it is not there. With `clear_setid`,
/// the set-ID bits go in the same change (`vfs.withoutSetid`).
pub fn setOwner(index: u64, uid: ?u32, gid: ?u32, clear_setid: bool) bool {
    if (index >= MAX) return false;
    const held = table_lock.acquire();
    defer table_lock.release(held);
    const t = table[@intCast(index)] orelse return false;
    if (!@atomicLoad(bool, &t.master_open, .monotonic)) return false;
    if (uid) |u| t.uid = u;
    if (gid) |g| t.gid = g;
    if (clear_setid) {
        var kill: u16 = t.mode & 0o4000;
        if (t.mode & 0o2010 == 0o2010) kill |= 0o2000;
        t.mode &= ~kill;
    }
    return true;
}

/// Give `/dev/pts/<index>` the permission bits `mode` (`chmod`; `mesg`);
/// false if it is not there.
pub fn setMode(index: u64, mode: u16) bool {
    if (index >= MAX) return false;
    const held = table_lock.acquire();
    defer table_lock.release(held);
    const t = table[@intCast(index)] orelse return false;
    if (!@atomicLoad(bool, &t.master_open, .monotonic)) return false;
    t.mode = mode & 0o7777;
    return true;
}

/// The number of the first pseudo-terminal from `from` on that is listed
/// in `/dev/pts`, if any.
pub fn nextListed(from: u64) ?u32 {
    const held = table_lock.acquire();
    defer table_lock.release(held);
    var i = from;
    while (i < MAX) : (i += 1) {
        const t = table[@intCast(i)] orelse continue;
        if (@atomicLoad(bool, &t.master_open, .monotonic)) return @intCast(i);
    }
    return null;
}

/// What a read gives (as `tty.ReadResult`), or how a write ended.
pub const Result = union(enum) {
    bytes: usize,
    again,
    killed,
    /// The other end is gone: `EIO`.
    hung_up,
};

/// The slave reads what was typed: a line, or each key without line
/// editing. End of file once the master is closed.
pub fn readSlave(t: *Pty, buf: []u8, nonblock: bool) Result {
    if (buf.len == 0) return .{ .bytes = 0 };
    const held = t.lock.acquire();
    defer t.lock.release(held);
    while (true) {
        if (t.core.read(buf)) |n| {
            t.changedLocked(true, false); // room for the master to type
            return .{ .bytes = n };
        }
        if (!t.master_open) return .{ .bytes = 0 };
        if (nonblock) return .again;
        if (!io.waitKillable(&t.waiters, &t.lock)) return .killed;
    }
}

/// The slave writes `data`: to the master, with output processing. Waits
/// for room while the master does not read, unless `nonblock` (then what
/// fits, or `again`).
pub fn writeSlave(t: *Pty, data: []const u8, nonblock: bool) Result {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    var done: usize = 0;
    while (done < data.len) {
        if (!t.master_open) return if (done != 0) .{ .bytes = done } else .hung_up;
        var buf: [2]u8 = undefined;
        const bytes = t.core.output(data[done], &buf);
        if (t.outRoom() >= bytes.len) {
            t.pushOut(bytes);
            done += 1;
            continue;
        }
        if (done != 0) t.changedLocked(false, true);
        if (nonblock) return if (done != 0) .{ .bytes = done } else .again;
        if (!io.waitKillable(&t.waiters, &t.lock)) return if (done != 0) .{ .bytes = done } else .killed;
    }
    t.changedLocked(false, true);
    return .{ .bytes = done };
}

/// The master reads the slave's output. `EIO` (`hung_up`) once every
/// slave that was opened is closed and nothing is left to read.
pub fn readMaster(t: *Pty, buf: []u8, nonblock: bool) Result {
    if (buf.len == 0) return .{ .bytes = 0 };
    const held = t.lock.acquire();
    defer t.lock.release(held);
    while (true) {
        if (t.out_len != 0) {
            const n = @min(buf.len, t.out_len);
            for (buf[0..n]) |*b| {
                b.* = t.out[t.out_head];
                t.out_head = (t.out_head + 1) % OUT_MAX;
            }
            t.out_len -= n;
            t.changedLocked(false, true); // room for the slave to write
            return .{ .bytes = n };
        }
        if (t.slave_seen and t.slaves == 0) return .hung_up;
        if (nonblock) return .again;
        if (!io.waitKillable(&t.waiters, &t.lock)) return .killed;
    }
}

/// The master types `data` on the slave. Waits while the slave's input is
/// full, unless `nonblock`. A key that sends a signal (Ctrl+C) has it
/// sent to the foreground group once the lock is let go.
pub fn writeMaster(t: *Pty, data: []const u8, nonblock: bool) Result {
    var send: ?u32 = null;
    const result = blk: {
        const held = t.lock.acquire();
        defer t.lock.release(held);
        var done: usize = 0;
        while (done < data.len) {
            if (t.core.full()) {
                if (done != 0) t.changedLocked(true, true);
                if (nonblock) break :blk if (done != 0) Result{ .bytes = done } else .again;
                if (!io.waitKillable(&t.waiters, &t.lock)) break :blk if (done != 0) Result{ .bytes = done } else .killed;
                continue;
            }
            var echo_buf: [64]u8 = undefined;
            var echo: std.ArrayListUnmanaged(u8) = .initBuffer(&echo_buf);
            const action = t.core.input(data[done], &echo);
            for (echo.items) |c| {
                var out: [2]u8 = undefined;
                t.pushOut(t.core.output(c, &out));
            }
            if (signalFor(action)) |sig| send = sig;
            done += 1;
        }
        t.changedLocked(true, true);
        break :blk Result{ .bytes = done };
    };
    if (send) |sig| _ = proc.signalPtyForeground(t, sig);
    return result;
}

fn signalFor(action: tty_core.Action) ?u32 {
    return switch (action) {
        .interrupt => signal.SIG.INT,
        .quit => signal.SIG.QUIT,
        .suspend_ => signal.SIG.TSTP,
        .none, .readable => null,
    };
}

/// What `poll` says of an end of `t`: readable, writable, hung up.
pub fn state(t: *Pty, master: bool) struct { readable: bool, writable: bool, hung_up: bool } {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    if (master) {
        const gone = t.slave_seen and t.slaves == 0;
        return .{ .readable = t.out_len != 0 or gone, .writable = !t.core.full(), .hung_up = gone };
    }
    if (!t.master_open) return .{ .readable = true, .writable = true, .hung_up = true };
    return .{ .readable = t.core.readable(), .writable = t.outRoom() >= 2, .hung_up = false };
}

/// Edges at an end, for edge-triggered `epoll`: of what it reads and of
/// room for what it writes.
pub fn versions(t: *Pty, master: bool) struct { in: u64, out: u64 } {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    return if (master) .{ .in = t.to_master, .out = t.to_slave } else .{ .in = t.to_slave, .out = t.to_master };
}

/// Bytes an end would read now (`FIONREAD`).
pub fn available(t: *Pty, master: bool) usize {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    return if (master) t.out_len else t.core.available();
}

/// The settings as `struct termios` (`TCGETS`, on either end).
pub fn getAttributes(t: *Pty) abi.Termios {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    return tty.termiosOf(t.core.settings);
}

/// New settings (`TCSETS` and its variants); with `flush`, typed input
/// not yet read is thrown away.
pub fn setAttributes(t: *Pty, term: abi.Termios, flush_input: bool) void {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    if (flush_input) t.core.flush();
    t.core.configure(tty.settingsFrom(term));
    t.changedLocked(true, true); // a change of mode can make input readable
}

/// `TCFLSH`: 0 throws away typed input, 1 output not yet read, 2 both.
pub fn flush(t: *Pty, which: u64) void {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    if (which != 1) t.core.flush();
    if (which != 0) t.out_len = 0;
    t.changedLocked(true, true);
}

/// `TIOCSPTLCK`: lock or unlock the slave against opening.
pub fn setLocked(t: *Pty, on: bool) void {
    @atomicStore(bool, &t.locked, on, .monotonic);
}

pub fn isLocked(t: *Pty) bool {
    return @atomicLoad(bool, &t.locked, .monotonic);
}

/// The window's size (`TIOCGWINSZ`).
pub fn windowSize(t: *Pty) abi.WinSize {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    return t.window;
}

/// Set the size (`TIOCSWINSZ`); its foreground group hears of a change
/// (`SIGWINCH`), as on Linux.
pub fn setWindowSize(t: *Pty, size: abi.WinSize) void {
    const changed = blk: {
        const held = t.lock.acquire();
        defer t.lock.release(held);
        const changed = !std.meta.eql(t.window, size);
        t.window = size;
        break :blk changed;
    };
    if (changed) _ = proc.signalPtyForeground(t, signal.SIG.WINCH);
}

/// Give up a reference taken with `tryRetain` that became no open file.
pub fn unrefOpen(t: *Pty) void {
    unref(t);
}
