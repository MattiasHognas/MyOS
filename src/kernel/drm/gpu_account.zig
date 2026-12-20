//! What each process holds of the GPU's memory: the buffers it made
//! (dumb buffers, 3D resources, blobs of the guest's memory or the
//! host's), counted by their size, and the places of the device's
//! host-visible region its mapped blobs hold. A buffer is charged to the
//! process that made it, by its ID, and stays charged until the buffer
//! goes, even when it lives on in another process through a `dma-buf`
//! after its maker has ended: IDs are never given twice, so an account
//! is never confused with another's. A buffer taken in through a
//! `dma-buf` is not charged again.
//!
//! Charging is DRM's, under its lock (`Table.charge`), and checks the
//! process's limit; letting go (`uncharge`) is from any context, a
//! mapping of a blob going under a process's address-space lock among
//! them, and only takes away. An account with nothing charged is freed
//! by the next charge, under the lock: what holds a charge holds the
//! account, and only a charge under the lock takes a new hold.

const std = @import("std");

/// What is counted: every buffer's bytes, or the places of the
/// host-visible region.
pub const Kind = enum { memory, visible };

pub const Account = struct {
    pid: u64,
    /// One for each charge not yet let go of.
    refs: std.atomic.Value(u32) = .init(0),
    memory: std.atomic.Value(u64) = .init(0),
    visible: std.atomic.Value(u64) = .init(0),

    fn counter(a: *Account, kind: Kind) *std.atomic.Value(u64) {
        return switch (kind) {
            .memory => &a.memory,
            .visible => &a.visible,
        };
    }

    /// What it holds of `kind` now.
    pub fn held(a: *const Account, kind: Kind) u64 {
        return switch (kind) {
            .memory => a.memory.load(.acquire),
            .visible => a.visible.load(.acquire),
        };
    }
};

pub const Error = error{ OutOfMemory, OverLimit };

/// The accounts there are. Under its owner's lock.
pub const Table = struct {
    list: std.ArrayListUnmanaged(*Account) = .empty,

    /// `size` bytes of `kind` charged to process `pid`, whose limit for
    /// it is `limit`: its account, held once more, which `uncharge` lets
    /// go of. `OverLimit` when what it holds and `size` would be more
    /// than `limit`.
    pub fn charge(t: *Table, gpa: std.mem.Allocator, pid: u64, kind: Kind, size: u64, limit: u64) Error!*Account {
        t.prune(gpa);
        const a = t.find(pid) orelse blk: {
            try t.list.ensureUnusedCapacity(gpa, 1);
            const a = try gpa.create(Account);
            a.* = .{ .pid = pid };
            t.list.appendAssumeCapacity(a);
            break :blk a;
        };
        const c = a.counter(kind);
        const now = c.load(.acquire);
        if (size > limit or now > limit - size) {
            t.prune(gpa);
            return error.OverLimit;
        }
        _ = a.refs.fetchAdd(1, .acq_rel);
        _ = c.fetchAdd(size, .acq_rel);
        return a;
    }

    /// Whether `size` bytes of `kind` more would be within `limit` for
    /// process `pid` now (a later `charge` under the same lock is too:
    /// only charges add).
    pub fn fits(t: *const Table, pid: u64, kind: Kind, size: u64, limit: u64) bool {
        const now = if (t.find(pid)) |a| a.held(kind) else 0;
        return size <= limit and now <= limit - size;
    }

    /// The account of process `pid`, if it has one.
    pub fn find(t: *const Table, pid: u64) ?*Account {
        for (t.list.items) |a| {
            if (a.pid == pid) return a;
        }
        return null;
    }

    /// Every account freed, and the list (all let go of first).
    pub fn deinit(t: *Table, gpa: std.mem.Allocator) void {
        t.prune(gpa);
        t.list.deinit(gpa);
    }

    /// Accounts that hold nothing freed.
    pub fn prune(t: *Table, gpa: std.mem.Allocator) void {
        var i: usize = 0;
        while (i < t.list.items.len) {
            const a = t.list.items[i];
            if (a.refs.load(.acquire) != 0) {
                i += 1;
                continue;
            }
            _ = t.list.swapRemove(i);
            gpa.destroy(a);
        }
    }

    /// How many accounts hold something (tests: none once the programs
    /// and their buffers are gone).
    pub fn live(t: *const Table) usize {
        var n: usize = 0;
        for (t.list.items) |a| n += @intFromBool(a.refs.load(.acquire) != 0);
        return n;
    }
};

/// A charge of `size` bytes of `kind` to `a` let go of. From any
/// context: the account is not touched after its hold is given back.
pub fn uncharge(a: *Account, kind: Kind, size: u64) void {
    _ = a.counter(kind).fetchSub(size, .acq_rel);
    _ = a.refs.fetchSub(1, .acq_rel);
}
