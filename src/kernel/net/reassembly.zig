//! IPv4 reassembly (RFC 791, RFC 815): the fragments of a datagram put
//! back together, in whatever order they come. No kernel dependencies,
//! like `packet.zig`; the stack (`stack.zig`) hands each fragment that
//! comes to `Table.add` and handles what comes back as if it had arrived
//! whole. Host-tested in `tests/host/reassembly_test.zig`.
//!
//! Everything about a fragment is untrusted, so the table is bounded in
//! every way: a fixed number of datagrams in progress (the slots the
//! caller gives it, each with room for the largest datagram, so nothing
//! is allocated here), a total of bytes held, and a time after which a
//! datagram that is not complete is given up (`TIMEOUT_MS`, Linux's 30
//! seconds). When a new datagram finds no slot, or a fragment would go
//! over the total, the oldest other datagrams are given up first: whoever
//! floods the table with fragments that never complete only pushes out
//! their own sooner.
//!
//! Fragments that overlap make the whole datagram be dropped (as Linux
//! does, and RFC 5722 asks for IPv6): different bytes for the same place
//! are how attacks get one thing past a filter and another to the
//! program. An exact copy of a fragment already there is a duplicate the
//! network made, and is ignored. The datagram put together is at most
//! 65535 bytes with its header: a fragment that would make it longer
//! drops it all.

const std = @import("std");

/// The longest IPv4 datagram, header included.
pub const MAX_DATAGRAM = 65535;
/// The longest IPv4 header (options included).
pub const MAX_HEADER = 60;
/// The most data a datagram can carry: with the shortest header.
pub const MAX_DATA = MAX_DATAGRAM - 20;
/// How long a datagram may take to be complete (Linux's `ipfrag_time`).
pub const TIMEOUT_MS = 30_000;

/// Fragments are placed in units of 8 bytes; each unit is one bit of a
/// slot's maps.
const BLOCKS = (MAX_DATA + 7) / 8;
const WORDS = (BLOCKS + 63) / 64;

/// What makes fragments the same datagram's (RFC 791): its two ends, its
/// protocol and its identification.
pub const Key = struct {
    src: u32,
    dst: u32,
    proto: u8,
    id: u16,

    fn eql(a: Key, b: Key) bool {
        return a.src == b.src and a.dst == b.dst and a.proto == b.proto and a.id == b.id;
    }
};

/// One fragment as it came: where its data goes in the datagram (bytes),
/// whether more follow it, its IP header (kept from the first fragment:
/// it is the datagram's header) and its data.
pub const Fragment = struct {
    key: Key,
    offset: usize,
    more: bool,
    header: []const u8,
    data: []const u8,
};

/// A datagram put together: its first fragment's header and all of its
/// data. The bytes are the table's, valid until the next `add`.
pub const Datagram = struct {
    header: []const u8,
    data: []const u8,
};

/// Room for one datagram in progress. About 68 KiB: the caller has them
/// where it wants (the kernel in a static table).
pub const Slot = struct {
    used: bool = false,
    key: Key = .{ .src = 0, .dst = 0, .proto = 0, .id = 0 },
    /// When its first fragment came (the timeout counts from there).
    started_ms: u64 = 0,
    /// The datagram's length, once its last fragment has said it.
    total: ?usize = null,
    /// One past the last byte any fragment has brought.
    highest: usize = 0,
    /// Bytes of data it holds (each only once: overlaps are refused).
    received: usize = 0,
    header: [MAX_HEADER]u8 = undefined,
    /// 0 until the first fragment (offset 0) has come.
    header_len: usize = 0,
    /// Units that have come, units where a fragment began, and units
    /// where one ended: enough to tell a duplicate from an overlap.
    have: [WORDS]u64 = @splat(0),
    starts: [WORDS]u64 = @splat(0),
    ends: [WORDS]u64 = @splat(0),
    data: [MAX_DATA]u8 = undefined,

    fn reset(self: *Slot, key: Key, now_ms: u64) void {
        self.used = true;
        self.key = key;
        self.started_ms = now_ms;
        self.total = null;
        self.highest = 0;
        self.received = 0;
        self.header_len = 0;
        @memset(&self.have, 0);
        @memset(&self.starts, 0);
        @memset(&self.ends, 0);
    }
};

fn bit(map: *const [WORDS]u64, i: usize) bool {
    return map[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
}

fn setBit(map: *[WORDS]u64, i: usize) void {
    map[i / 64] |= @as(u64, 1) << @intCast(i % 64);
}

/// Whether any bit of `map` from `first` to `last` (both included) is set.
fn anySet(map: *const [WORDS]u64, first: usize, last: usize) bool {
    var i = first;
    while (i <= last) : (i += 1) {
        // A whole word at a time where one fits.
        if (i % 64 == 0 and i + 63 <= last) {
            if (map[i / 64] != 0) return true;
            i += 63;
            continue;
        }
        if (bit(map, i)) return true;
    }
    return false;
}

/// Whether every bit from `first` to `last` is set.
fn allSet(map: *const [WORDS]u64, first: usize, last: usize) bool {
    var i = first;
    while (i <= last) : (i += 1) {
        if (i % 64 == 0 and i + 63 <= last) {
            if (map[i / 64] != std.math.maxInt(u64)) return false;
            i += 63;
            continue;
        }
        if (!bit(map, i)) return false;
    }
    return true;
}

/// The datagrams being put back together, with the limits on them.
pub const Table = struct {
    slots: []Slot,
    /// The most bytes of data held over all datagrams in progress.
    max_bytes: usize,
    /// The bytes held now.
    held: usize = 0,
    /// What became of datagrams, for tests and the stack's counters.
    stats: struct {
        completed: u64 = 0,
        /// Given up: overlaps, too long, malformed, pushed out by others.
        dropped: u64 = 0,
        timed_out: u64 = 0,
        duplicates: u64 = 0,
    } = .{},

    /// A table over `slots`, holding at most `max_bytes` of data in all.
    pub fn init(slots: []Slot, max_bytes: usize) Table {
        for (slots) |*s| s.used = false;
        return .{ .slots = slots, .max_bytes = max_bytes };
    }

    fn free(self: *Table, s: *Slot) void {
        self.held -= s.received;
        s.used = false;
    }

    /// Drop the datagram in `s`; null, for `add` to return.
    fn giveUp(self: *Table, s: *Slot) ?Datagram {
        self.free(s);
        self.stats.dropped += 1;
        return null;
    }

    /// Give up every datagram that has taken longer than `TIMEOUT_MS`.
    pub fn expire(self: *Table, now_ms: u64) void {
        for (self.slots) |*s| {
            if (s.used and now_ms -| s.started_ms >= TIMEOUT_MS) {
                self.free(s);
                self.stats.timed_out += 1;
            }
        }
    }

    /// Datagrams in progress.
    pub fn inProgress(self: *const Table) usize {
        var n: usize = 0;
        for (self.slots) |*s| n += @intFromBool(s.used);
        return n;
    }

    /// The oldest datagram in progress other than `keep`.
    fn oldest(self: *Table, keep: ?*Slot) ?*Slot {
        var found: ?*Slot = null;
        for (self.slots) |*s| {
            if (!s.used or s == keep) continue;
            if (found == null or s.started_ms < found.?.started_ms) found = s;
        }
        return found;
    }

    /// Take in the fragment `f` that came at `now_ms`: the whole datagram
    /// if it is complete now, else null (it is kept, or it was refused).
    pub fn add(self: *Table, now_ms: u64, f: Fragment) ?Datagram {
        self.expire(now_ms);
        if (f.header.len < 20 or f.header.len > MAX_HEADER) return null;
        // Not a fragment at all: whole as it is.
        if (f.offset == 0 and !f.more) return .{ .header = f.header, .data = f.data };
        const end = f.offset + f.data.len;
        var found: ?*Slot = null;
        for (self.slots) |*s| {
            if (s.used and s.key.eql(f.key)) {
                found = s;
                break;
            }
        }
        // Every fragment but the last carries a multiple of 8 bytes, and
        // none is empty (RFC 791): anything else is not to be believed.
        if (f.data.len == 0 or (f.more and f.data.len % 8 != 0)) return null;
        if (end > MAX_DATA) {
            if (found) |s| _ = self.giveUp(s);
            self.stats.dropped += @intFromBool(found == null);
            return null;
        }
        const s = found orelse blk: {
            const slot = for (self.slots) |*one| {
                if (!one.used) break one;
            } else (self.oldest(null) orelse return null);
            if (slot.used) _ = self.giveUp(slot); // the oldest makes room
            slot.reset(f.key, now_ms);
            break :blk slot;
        };
        // The end, said once: a last fragment that ends elsewhere than the
        // one before, or before data already there, or a fragment past it.
        if (!f.more) {
            if (s.total) |t| {
                if (t != end) return self.giveUp(s);
            } else if (end < s.highest) return self.giveUp(s);
        } else if (s.total) |t| {
            if (end > t) return self.giveUp(s);
        }
        const first = f.offset / 8;
        const last = (end - 1) / 8;
        if (anySet(&s.have, first, last)) {
            // The same fragment again (where it begins and ends, nothing
            // else begins or ends inside), or an overlap.
            const same = allSet(&s.have, first, last) and bit(&s.starts, first) and bit(&s.ends, last) and
                (first == last or (!anySet(&s.starts, first + 1, last) and !anySet(&s.ends, first, last - 1)));
            if (!same) return self.giveUp(s);
            self.stats.duplicates += 1;
            return null;
        }
        // Room for it, at others' expense if need be.
        while (self.held + f.data.len > self.max_bytes) {
            const other = self.oldest(s) orelse return self.giveUp(s);
            _ = self.giveUp(other);
        }
        @memcpy(s.data[f.offset..end], f.data);
        var i = first;
        while (i <= last) : (i += 1) setBit(&s.have, i);
        setBit(&s.starts, first);
        setBit(&s.ends, last);
        s.received += f.data.len;
        self.held += f.data.len;
        s.highest = @max(s.highest, end);
        if (!f.more) s.total = end;
        if (f.offset == 0) {
            @memcpy(s.header[0..f.header.len], f.header);
            s.header_len = f.header.len;
        }
        const total = s.total orelse return null;
        if (s.received != total or s.header_len == 0) return null;
        if (s.header_len + total > MAX_DATAGRAM) return self.giveUp(s);
        self.free(s);
        self.stats.completed += 1;
        return .{ .header = s.header[0..s.header_len], .data = s.data[0..total] };
    }
};
