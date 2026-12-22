//! A mount table for each view: which of the machine's mounts a process
//! sees, as a mount namespace says it on Linux.
//!
//! Every mount is a slot of the VFS's one table (`vfs.zig`, "Mounts"),
//! which a walk reads without a lock; a table here is a set of those
//! slots, a bit each (`Table.members`). The machine has one (`machine`):
//! a process with no view, and the kernel's own threads, see what is in
//! it. A view is in the table of the view it was made from (or the
//! machine's) until a process in it mounts or unmounts something: then
//! the view gets a table of its own, a copy of the one it was in
//! (`copy`), and changes that (`view.zig`, `ownTable`), as Linux's
//! `unshare(CLONE_NEWNS)` copies the caller's namespace. So a mount made
//! in a view is seen there and nowhere else, one the view unmounts stays
//! wherever else it was, and a view no one in it ever mounted in costs
//! nothing: it has no table of its own. A view made later from one with
//! a table of its own is in that table, as a process `chroot` moves is
//! still in its namespace on Linux.
//!
//! What a walk asks (`sees`): whether the slot it found at a path is in
//! the caller's table. Most mounts are in every table there is (the
//! boot's, when no view has a table of its own: all of them), which one
//! word for all says (`everywhere`); only a mount outside it asks the
//! caller's table, through its process and view. So a walk in a machine
//! where no view mounted anything reads what it read before, and no more.
//!
//! A mount is kept while a table holds it (`holders`): one that leaves
//! its last table (`remove`, `drop`) is the VFS's to take apart. The
//! counts, the members and `everywhere` are written one change at a time
//! (`busy`, its holder kept on its CPU meanwhile: `quiet`), by `mount`,
//! `umount` and a view that goes; a reader takes nothing: it reads
//! `everywhere` and then the table's members, each a word read whole,
//! and the VFS looks at them again once it holds the slot
//! (`vfs.inTable`), so a slot given to a mount of another table meanwhile
//! is not taken for the old one.
//!
//! No kernel dependencies: tested on the host
//! (`tests/host/mounttable_test.zig`).

const std = @import("std");

/// The mounts one table holds: a bit for each slot of the VFS's table.
pub const Table = struct {
    members: std.atomic.Value(u32) = .init(0),
    /// Counted among the tables (`copy`; the machine's is from the start).
    counted: bool = false,
};

/// The tables of a machine whose VFS has `slots` slots (32 at most).
pub fn Tables(comptime slots: usize) type {
    comptime std.debug.assert(slots <= 32); // a bit each in a `u32`
    return struct {
        const Self = @This();

        /// The machine's table: a process with no view, the kernel's own
        /// threads.
        machine: Table = .{ .counted = true },
        /// The slots that every table holds, a bit each: written last of
        /// a change, read first by a walk.
        everywhere: std.atomic.Value(u32) = .init(0),
        /// How many tables hold each slot's mount.
        holders: [slots]u16 = @splat(0),
        /// How many tables there are (the machine's among them).
        count: u32 = 1,
        /// One change at a time. Spun for: whoever has it stays on its CPU
        /// until it lets go (`quiet`).
        busy: std.atomic.Value(bool) = .init(false),
        /// Around each change: nothing puts the caller aside between
        /// `quiet` and `wake`, which is given what `quiet` returned (the
        /// kernel's: interrupts off, and back as they were). A thread
        /// put aside with `busy` taken would leave whoever waits for it
        /// spinning until it runs again: for ever, where the waiter has
        /// interrupts off on the same CPU (a process that ends lets go
        /// of its table so). Null: tests, whose threads are not held so.
        quiet: ?*const fn () u64 = null,
        wake: ?*const fn (token: u64) void = null,
        /// What `quiet` returned to whoever has `busy`.
        token: u64 = 0,

        fn lock(ts: *Self) void {
            const token = if (ts.quiet) |f| f() else 0;
            while (ts.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
            ts.token = token;
        }

        fn unlock(ts: *Self) void {
            const token = ts.token;
            ts.busy.store(false, .release);
            if (ts.wake) |f| f(token);
        }

        fn bit(i: usize) u32 {
            return @as(u32, 1) << @intCast(i);
        }

        /// `everywhere` made again from the counts. Under the lock.
        fn settle(ts: *Self) void {
            var all: u32 = 0;
            for (ts.holders, 0..) |n, i| {
                if (n != 0 and n == ts.count) all |= bit(i);
            }
            ts.everywhere.store(all, .seq_cst);
        }

        /// Whether the table `table_of()` gives holds the mount in slot
        /// `i`: by `everywhere` if it says so, else by the table's
        /// members (the table asked for only then). A reader's look,
        /// with nothing taken.
        pub inline fn sees(ts: *const Self, i: usize, table_of: anytype) bool {
            if (ts.everywhere.load(.seq_cst) & bit(i) != 0) return true;
            return table_of().members.load(.seq_cst) & bit(i) != 0;
        }

        /// The slots of `live` that `t` holds; `t` itself is read only
        /// if `live` has one that is not everywhere (`table_of` gives it).
        pub inline fn within(ts: *const Self, live: u32, table_of: anytype) u32 {
            const all = ts.everywhere.load(.acquire);
            if (live & ~all == 0) return live;
            return live & (all | table_of().members.load(.acquire));
        }

        /// The mount in slot `i` into `t` (counted).
        pub fn add(ts: *Self, t: *Table, i: usize) void {
            ts.lock();
            defer ts.unlock();
            if (t.members.load(.monotonic) & bit(i) != 0) return;
            ts.holders[i] += 1;
            _ = t.members.fetchOr(bit(i), .seq_cst);
            ts.settle();
        }

        /// The mount in slot `i` out of `t`: true if no table holds it
        /// now (the VFS takes it apart), false if another still does or
        /// `t` did not.
        pub fn remove(ts: *Self, t: *Table, i: usize) bool {
            ts.lock();
            defer ts.unlock();
            if (t.members.load(.monotonic) & bit(i) == 0) return false;
            _ = t.members.fetchAnd(~bit(i), .seq_cst);
            ts.holders[i] -= 1;
            ts.settle();
            return ts.holders[i] == 0;
        }

        /// How many tables hold the mount in slot `i`.
        pub fn holdersOf(ts: *Self, i: usize) u16 {
            ts.lock();
            defer ts.unlock();
            return ts.holders[i];
        }

        /// `to`, not yet a table (a view's that has none of its own), made
        /// a copy of `from` and counted: false, and nothing done, if it is
        /// one already (another thread of the view made it first).
        pub fn copy(ts: *Self, from: *const Table, to: *Table) bool {
            ts.lock();
            defer ts.unlock();
            if (to.counted) return false;
            const members = from.members.load(.monotonic);
            var left = members;
            while (left != 0) : (left &= left - 1) ts.holders[@ctz(left)] += 1;
            to.members.store(members, .seq_cst);
            to.counted = true;
            ts.count += 1;
            ts.settle();
            return true;
        }

        /// `t` gone (the last view in it went): the slots no table holds
        /// now, a bit each, for the VFS to take apart.
        pub fn drop(ts: *Self, t: *Table) u32 {
            ts.lock();
            defer ts.unlock();
            if (!t.counted) return 0;
            const members = t.members.swap(0, .seq_cst);
            var gone: u32 = 0;
            var left = members;
            while (left != 0) : (left &= left - 1) {
                const i = @ctz(left);
                ts.holders[i] -= 1;
                if (ts.holders[i] == 0) gone |= bit(i);
            }
            t.counted = false;
            ts.count -= 1;
            ts.settle();
            return gone;
        }
    };
}
