//! Which context hangs the GPU: the rules the display's side
//! (`pcgpu.zig`) watches its command streams by, with no kernel
//! dependencies, so the host tests run them.
//!
//! A stream the device has not answered yet is waited for since the
//! latest of: when it was sent, when the device last answered a stream
//! of its context (the host runs a context's streams in order, so a
//! stream behind a long queue of quick ones is not waited for until they
//! are done), and the last reset (a context whose streams the hung one
//! held up is given its whole time again). Nothing is moved on a stream
//! as others are answered: the times are kept for each context
//! (`Answered`) and put together only when the streams are looked at.
//! A context hangs when one of its streams has been waited for
//! `timeout` or longer; of several, the one waited for the longest is
//! the one to blame. The time is Linux's for amdgpu's graphics rings
//! (`lockup_timeout`, 10 s).

const std = @import("std");

/// A stream the device has not answered: its context and when it was
/// sent.
pub const Stream = struct { ctx: u32, sent: u64 };

/// How long a context's stream may be waited for before the context
/// is taken to hang.
pub const TIMEOUT_NS: u64 = 10 * std.time.ns_per_s;

/// When the device last answered a stream of each context, and when the
/// last reset was. Contexts share an entry when their numbers are the
/// same modulo its size: a stream is then waited for from a later time
/// than its own context's, which can make a hang found later, never one
/// blamed on the wrong context.
pub const Answered = struct {
    at: [256]u64 = @splat(0),
    reset: u64 = 0,

    pub fn answered(a: *Answered, ctx: u32, now: u64) void {
        a.at[ctx % a.at.len] = now;
    }

    /// Since when stream `s` is waited for.
    pub fn since(a: *const Answered, s: Stream) u64 {
        return @max(s.sent, a.at[s.ctx % a.at.len], a.reset);
    }
};

/// The context to blame at `now`, if one hangs: of those whose stream
/// has waited `timeout` or longer, the one waited for the longest. Each
/// of `items` is a stream or not (`streamOf`).
pub fn guilty(comptime T: type, items: []const T, comptime streamOf: fn (*const T) ?Stream, a: *const Answered, now: u64, timeout: u64) ?u32 {
    var best: ?u32 = null;
    var best_since: u64 = 0;
    for (items) |*it| {
        const s = streamOf(it) orelse continue;
        const since = a.since(s);
        if (now -| since < timeout) continue;
        if (best == null or since < best_since) {
            best = s.ctx;
            best_since = since;
        }
    }
    return best;
}

/// The earliest time a stream of `items` could hang at, given `timeout`:
/// when to look again (null: no stream is out).
pub fn nextCheck(comptime T: type, items: []const T, comptime streamOf: fn (*const T) ?Stream, a: *const Answered, timeout: u64) ?u64 {
    var first: ?u64 = null;
    for (items) |*it| {
        const s = streamOf(it) orelse continue;
        const at = a.since(s) +| timeout;
        if (first == null or at < first.?) first = at;
    }
    return first;
}
