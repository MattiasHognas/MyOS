//! Received frames kept until the status of their PPDU comes, as Linux's
//! `rtw89` keeps them (`rtw89_core_rx`, `rtw89_core_rx_pending_skb`,
//! `rtw89_core_flush_ppdu_rx_queue` in `core.c`): the card hands a
//! PPDU's frames first and what the baseband measured of it after, in a
//! status packet with the same PPDU count. A management or data frame
//! with the long descriptor waits for that status and gets its signal
//! from it; a frame of another PPDU arriving first lets the waiting ones
//! go as they are.
//!
//! Linux queues without bound; here a PHY keeps `SLOTS` frames of at
//! most `FRAME_MAX` bytes, and lets the kept ones go when there is no
//! room for one more. A PHY's kept frames also go once the first of
//! them has waited `limit` (`Hold.flushDue`, called by whoever has the
//! clock; `Hold.dueAt` says when), whatever else the driver does
//! meanwhile: a frame is never kept until the next one is heard, nor
//! for as long as other work goes on.

const std = @import("std");

pub const SLOTS = 4;
pub const FRAME_MAX = 2400;
/// `RTW89_MAX_PPDU_CNT`: a count above it is none (the start's `U8_MAX`).
const MAX_PPDU_CNT = 8;
const NO_PPDU: u8 = 0xFF;

const Slot = struct {
    len: u16 = 0,
    freq: u32 = 0,
    signal: i8 = 0,
    rate: u16 = 0,
    buf: [FRAME_MAX]u8 = undefined,
};

pub const Stats = struct {
    /// Frames kept, those that got their PPDU's signal, those let go
    /// without (another PPDU came, no room, nothing more came).
    kept: u32 = 0,
    matched: u32 = 0,
    unmatched: u32 = 0,
};

pub const Hold = struct {
    /// Each PHY's PPDU count of the frames last taken.
    cur: [2]u8 = .{ NO_PPDU, NO_PPDU },
    n: [2]u8 = .{ 0, 0 },
    /// When the first of each PHY's kept frames was kept (the caller's
    /// clock).
    since: [2]u64 = .{ 0, 0 },
    slots: [2][SLOTS]Slot = @splat(@splat(.{})),
    stats: Stats = .{},

    /// A frame of the PPDU `cnt` came on `phy`: those kept of another
    /// PPDU are let go first.
    pub fn begin(h: *Hold, phy: u1, cnt: u8, sink: anytype) void {
        if (h.cur[phy] == cnt) return;
        h.flush(phy, sink);
        h.cur[phy] = cnt;
    }

    /// The frame kept at `now` for its PPDU's status; false when it is
    /// too long to keep (it goes on at once).
    pub fn keep(h: *Hold, phy: u1, f: []const u8, freq: u32, signal: i8, rate: u16, now: u64, sink: anytype) bool {
        if (f.len > FRAME_MAX) return false;
        if (h.n[phy] == SLOTS) h.flush(phy, sink);
        if (h.n[phy] == 0) h.since[phy] = now;
        const s = &h.slots[phy][h.n[phy]];
        s.len = @intCast(f.len);
        s.freq = freq;
        s.signal = signal;
        s.rate = rate;
        @memcpy(s.buf[0..f.len], f);
        h.n[phy] += 1;
        h.stats.kept += 1;
        return true;
    }

    /// The status of the PPDU `cnt` came on `phy`, at `rate`, with
    /// `signal` when its measurements could be read: every kept frame
    /// goes on, those of that PPDU and rate with its signal.
    pub fn status(h: *Hold, phy: u1, cnt: u8, rate: u16, signal: ?i8, sink: anytype) void {
        if (h.cur[phy] > MAX_PPDU_CNT) return;
        for (h.slots[phy][0..h.n[phy]]) |*s| {
            var sig = s.signal;
            if (signal != null and h.cur[phy] == cnt and s.rate == rate) {
                sig = signal.?;
                h.stats.matched += 1;
            } else h.stats.unmatched += 1;
            sink.frame(s.buf[0..s.len], s.freq, sig);
        }
        h.n[phy] = 0;
    }

    /// The frames kept on `phy` let go as they are.
    pub fn flush(h: *Hold, phy: u1, sink: anytype) void {
        for (h.slots[phy][0..h.n[phy]]) |*s| {
            h.stats.unmatched += 1;
            sink.frame(s.buf[0..s.len], s.freq, s.signal);
        }
        h.n[phy] = 0;
    }

    pub fn flushAll(h: *Hold, sink: anytype) void {
        h.flush(0, sink);
        h.flush(1, sink);
    }

    pub fn pending(h: *const Hold) bool {
        return h.n[0] != 0 or h.n[1] != 0;
    }

    /// Each PHY's kept frames let go if the first of them was kept
    /// `limit` or longer before `now`.
    pub fn flushDue(h: *Hold, now: u64, limit: u64, sink: anytype) void {
        for (0..2) |phy| {
            if (h.n[phy] != 0 and now -| h.since[phy] >= limit) h.flush(@intCast(phy), sink);
        }
    }

    /// When `flushDue` next has something to let go; null: nothing kept.
    pub fn dueAt(h: *const Hold, limit: u64) ?u64 {
        var at: ?u64 = null;
        for (0..2) |phy| {
            if (h.n[phy] == 0) continue;
            const t = h.since[phy] +| limit;
            at = if (at) |a| @min(a, t) else t;
        }
        return at;
    }

    /// Everything kept forgotten (the rings were reset).
    pub fn drop(h: *Hold) void {
        h.n = .{ 0, 0 };
        h.cur = .{ NO_PPDU, NO_PPDU };
    }
};
