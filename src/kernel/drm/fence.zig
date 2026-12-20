//! Fences as Linux's `dma_fence` has them, the part with no kernel
//! dependencies (so the host tests run it): a plain fence a device
//! signals, a chain node (Linux's `dma_fence_chain`, a point of a
//! timeline), an array (`dma_fence_array`, the fences of a merged sync
//! file as one), and the slot a DRM sync object keeps its fence in, with
//! the timeline's rules on it: a point added, a point looked up, the last
//! point signalled. `sync_file.zig` is the kernel's side: it signals and
//! waits; `drm/syncobj.zig` the sync objects.
//!
//! ## A chain node
//!
//! A point of a timeline holds the fence of that point's work and the
//! node before it (`prev`, or the plain fence a sync object had before
//! its first point). It is signalled once its own fence and every one
//! before it are. Nodes added in order share their timeline's context,
//! numbered by their points, so a merge keeps the later of two and a
//! wait for one point is a wait for every one before. A walk along a
//! chain takes out each node whose own fence is signalled (Linux's
//! `dma_fence_chain_walk`), so a timeline holds only the points not yet
//! reached: a compositor's timeline of hours of frames is a few nodes.
//!
//! The links and every slot are changed under one lock (`Env.lock`),
//! which a walk holds for each step; what a step takes out is let go of
//! after it. A fence is never freed under the lock.
//!
//! A chain node holds no chain: what is put in one is first flattened to
//! the fences under it (`merge`, as Linux's `dma_fence_unwrap_merge`),
//! and an array holds plain fences alone. So letting go of a fence goes
//! down one level at most, and along the chain without recursion.

const std = @import("std");

/// A point in a device's work, reached once; or a chain node or an array
/// of them, reached when what it holds is.
pub const Fence = struct {
    refs: std.atomic.Value(u32) = .init(1),
    /// The timeline it is on, in which its fences are reached in order (0:
    /// one of its own).
    context: u64,
    seqno: u64,
    /// For a chain node or an array: set once it was seen to be reached.
    signalled: std.atomic.Value(bool) = .init(false),
    /// When it was signalled (`clock.nanos`); for a chain node or an array
    /// the latest of what it holds.
    timestamp: u64 = 0,
    /// The error it was signalled with (a negative errno, as Linux's
    /// `dma_fence_set_error`), 0 for none: its work was not done.
    err: i32 = 0,
    /// Who made it and its timeline's name (`SYNC_IOC_FILE_INFO`).
    driver: []const u8,
    timeline: []const u8,
    kind: Kind = .plain,
    /// The stub, never freed.
    static: bool = false,
};

pub const Kind = union(enum) {
    plain,
    chain: Chain,
    /// Plain fences, each held, in a list of the allocator's.
    array: []*Fence,
};

pub const Chain = struct {
    /// The node before, or the fence the slot had before its first point;
    /// held. Changed under the lock.
    prev: ?*Fence,
    /// The fence of this point's work (plain or an array), held.
    fence: *Fence,
    /// The point of the node it was made after on its timeline (0: none).
    prev_seqno: u64,
};

/// What a sync object holds: its fence (null: none), changed under the
/// lock.
pub const Slot = struct {
    fence: ?*Fence = null,
};

/// The fences, on `Env`: `allocator()`, and the lock (`lock()` gives a
/// `Held` that `unlock` takes).
pub fn Fences(comptime Env: type) type {
    return struct {
        /// Fences there are now (tests: none are left once their programs
        /// end). The stub is not counted.
        pub var live: std.atomic.Value(u64) = .init(0);
        var next_context: std.atomic.Value(u64) = .init(1);

        /// A fence signalled from the start, never freed: what a point
        /// already reached and let go of is (Linux's `dma_fence_get_stub`).
        pub var stub: Fence = .{
            .context = 0,
            .seqno = 0,
            .signalled = .init(true),
            .driver = "stub",
            .timeline = "stub",
            .static = true,
        };

        /// `n` new timelines, numbered from the one returned (never 0).
        pub fn newContexts(n: u64) u64 {
            return next_context.fetchAdd(n, .monotonic);
        }

        /// A new plain fence, not signalled, held once by the caller.
        pub fn create(context: u64, seqno: u64, driver: []const u8, timeline: []const u8) error{OutOfMemory}!*Fence {
            const f = try Env.allocator().create(Fence);
            f.* = .{ .context = context, .seqno = seqno, .driver = driver, .timeline = timeline };
            _ = live.fetchAdd(1, .monotonic);
            return f;
        }

        /// A new fence signalled at `timestamp`, as Linux's
        /// `dma_fence_allocate_private_stub` makes `SYNCOBJ_SIGNAL`'s.
        pub fn signalledAt(timestamp: u64) error{OutOfMemory}!*Fence {
            const f = try create(newContexts(1), 0, "stub", "stub");
            f.timestamp = timestamp;
            f.signalled.store(true, .release);
            return f;
        }

        pub fn retain(f: *Fence) void {
            if (f.static) return;
            _ = f.refs.fetchAdd(1, .monotonic);
        }

        /// Let go of `f`: freed at its last hold, and with it what it holds.
        /// Along a chain without recursion, as Linux's
        /// `dma_fence_chain_release`.
        pub fn release(f: *Fence) void {
            var cur: ?*Fence = f;
            while (cur) |x| {
                cur = null;
                if (x.static) return;
                if (x.refs.fetchSub(1, .acq_rel) != 1) return;
                switch (x.kind) {
                    .plain => {},
                    .array => |list| {
                        for (list) |m| release(m);
                        Env.allocator().free(list);
                    },
                    .chain => |c| {
                        release(c.fence);
                        cur = c.prev;
                    },
                }
                _ = live.fetchSub(1, .monotonic);
                Env.allocator().destroy(x);
            }
        }

        /// A plain fence signalled at `now`, with error `e` (0 for none):
        /// true if this was the signal, false if it was signalled already.
        pub fn markSignalled(f: *Fence, now: u64, e: i32) bool {
            std.debug.assert(f.kind == .plain);
            if (f.signalled.load(.acquire)) return false;
            if (e != 0) @atomicStore(i32, &f.err, e, .release);
            @atomicStore(u64, &f.timestamp, now, .release);
            return !f.signalled.swap(true, .acq_rel);
        }

        /// Whether `f` is reached: a plain fence signalled, an array whose
        /// fences all are, a chain node whose fence and every one before
        /// are. What a chain or an array is seen to be is kept.
        pub fn isSignalled(f: *Fence) bool {
            if (f.signalled.load(.acquire)) return true;
            return switch (f.kind) {
                .plain => false,
                .array => arraySignalled(f),
                .chain => chainSignalled(f),
            };
        }

        /// 1 for a fence signalled, 0 for one that is not, its error for one
        /// signalled with one (`dma_fence_get_status`).
        pub fn status(f: *Fence) i32 {
            if (!isSignalled(f)) return 0;
            const e = @atomicLoad(i32, &f.err, .acquire);
            return if (e != 0) e else 1;
        }

        fn settle(f: *Fence, ts: u64, e: i32) void {
            @atomicStore(u64, &f.timestamp, ts, .release);
            if (e != 0) @atomicStore(i32, &f.err, e, .release);
            f.signalled.store(true, .release);
        }

        /// A plain fence's or an array's state, the latest time and the
        /// first error added to `ts` and `e`.
        fn leafInto(f: *Fence, ts: *u64, e: *i32) bool {
            if (!isSignalled(f)) return false;
            ts.* = @max(ts.*, @atomicLoad(u64, &f.timestamp, .acquire));
            if (e.* == 0) e.* = @atomicLoad(i32, &f.err, .acquire);
            return true;
        }

        fn arraySignalled(f: *Fence) bool {
            var ts: u64 = 0;
            var e: i32 = 0;
            for (f.kind.array) |m| if (!leafInto(m, &ts, &e)) return false;
            settle(f, ts, e);
            return true;
        }

        fn chainSignalled(f: *Fence) bool {
            var g: Garbage = .{};
            defer g.drop();
            var ts: u64 = 0;
            var e: i32 = 0;
            const ok = blk: {
                const held = Env.lock();
                defer Env.unlock(held);
                var node = f;
                while (true) {
                    if (!leafInto(node.kind.chain.fence, &ts, &e)) break :blk false;
                    const prev = collectLocked(node, &g) orelse break :blk true;
                    if (prev.kind != .chain or prev.signalled.load(.acquire)) break :blk leafInto(prev, &ts, &e);
                    node = prev;
                }
            };
            if (ok) settle(f, ts, e);
            return ok;
        }

        /// The fences a step of a walk took out of a chain, let go of after
        /// the lock.
        const Garbage = struct {
            items: [16]*Fence = undefined,
            n: usize = 0,

            fn drop(g: *Garbage) void {
                for (g.items[0..g.n]) |f| release(f);
                g.n = 0;
            }
        };

        /// Under the lock: the links before the chain node `node` whose own
        /// fence is signalled taken out (into `g`, as far as it has room),
        /// and what is before `node` then.
        fn collectLocked(node: *Fence, g: *Garbage) ?*Fence {
            const c = &node.kind.chain;
            while (c.prev) |p| {
                if (g.n == g.items.len) break;
                switch (p.kind) {
                    .chain => |pc| {
                        if (!isSignalled(pc.fence)) break;
                        if (pc.prev) |pp| retain(pp);
                        c.prev = pc.prev;
                    },
                    else => {
                        if (!isSignalled(p)) break;
                        c.prev = null;
                    },
                }
                g.items[g.n] = p;
                g.n += 1;
            }
            return c.prev;
        }

        /// The step of a walk from `x`, whose hold it takes: what is before
        /// it, held, the links whose fence is signalled taken out first;
        /// null at the end, or for `x` no chain node (Linux's
        /// `dma_fence_chain_walk`).
        pub fn walk(x: *Fence) ?*Fence {
            defer release(x);
            if (x.kind != .chain) return null;
            var g: Garbage = .{};
            defer g.drop();
            const held = Env.lock();
            defer Env.unlock(held);
            const prev = collectLocked(x, &g) orelse return null;
            retain(prev);
            return prev;
        }

        /// The node of the chain `head` that reaches point `seqno` (Linux's
        /// `dma_fence_chain_find_seqno`), held: `head` itself for point 0,
        /// the oldest node still there whose point is at or after `seqno`,
        /// null if every one up to it was reached and let go of.
        /// `Invalid` for a point past the head's, or `head` no chain node
        /// and a point not 0.
        pub fn findSeqno(head: *Fence, seqno: u64) error{Invalid}!?*Fence {
            if (seqno == 0) {
                retain(head);
                return head;
            }
            if (head.kind != .chain or head.seqno < seqno) return error.Invalid;
            retain(head);
            var it: ?*Fence = head;
            while (it) |x| {
                if (x.context != head.context or x.kind != .chain or x.kind.chain.prev_seqno < seqno) break;
                it = walk(x);
            }
            return it;
        }

        /// A new chain node of point `seqno` after `prev`, holding `fence`
        /// (a plain fence or an array): it takes the caller's holds of both.
        /// On the timeline of `prev` if that is a chain node of an earlier
        /// point, else on a new one, and then of a point no earlier than
        /// `prev`'s (Linux's `dma_fence_chain_init`).
        fn chainNode(n: *Fence, prev: ?*Fence, fence: *Fence, seqno: u64) void {
            var context: u64 = 0;
            var point = seqno;
            var prev_seqno: u64 = 0;
            if (prev != null and prev.?.kind == .chain and seqno > prev.?.seqno) {
                context = prev.?.context;
                prev_seqno = prev.?.seqno;
            } else {
                context = newContexts(1);
                if (prev) |p| if (p.kind == .chain) {
                    point = @max(p.seqno, seqno);
                };
            }
            n.* = .{
                .context = context,
                .seqno = point,
                .driver = "dma_fence_chain",
                .timeline = "unbound",
                .kind = .{ .chain = .{ .prev = prev, .fence = fence, .prev_seqno = prev_seqno } },
            };
        }

        /// The plain fences under `list` not yet signalled, each held, in a
        /// list of the allocator's: chain nodes and arrays opened up, and of
        /// two on one timeline the later alone (Linux's
        /// `dma_fence_unwrap_merge`).
        pub fn leaves(list: []const *Fence) error{OutOfMemory}![]*Fence {
            const a = Env.allocator();
            var out: std.ArrayListUnmanaged(*Fence) = .empty;
            errdefer {
                for (out.items) |f| release(f);
                out.deinit(a);
            }
            for (list) |f| {
                retain(f);
                var it: ?*Fence = f;
                while (it) |x| : (it = walk(x)) {
                    const under = if (x.kind == .chain) x.kind.chain.fence else x;
                    const members: []const *Fence = switch (under.kind) {
                        .array => |m| m,
                        else => (&under)[0..1],
                    };
                    for (members) |m| addLeaf(&out, m) catch |e| {
                        release(x);
                        return e;
                    };
                }
            }
            return out.toOwnedSlice(a);
        }

        fn addLeaf(out: *std.ArrayListUnmanaged(*Fence), m: *Fence) error{OutOfMemory}!void {
            if (isSignalled(m)) return;
            if (m.context != 0) for (out.items) |*kept| {
                if (kept.*.context != m.context) continue;
                if (m.seqno > kept.*.seqno) {
                    retain(m);
                    release(kept.*);
                    kept.* = m;
                }
                return;
            };
            if (std.mem.indexOfScalar(*Fence, out.items, m) != null) return;
            try out.append(Env.allocator(), m);
            retain(m);
        }

        /// One fence reached when all of `list` are, held: the stub if
        /// every one is reached already, the one plain fence left, or an
        /// array of them (Linux's `dma_fence_unwrap_merge`).
        pub fn merge(list: []const *Fence) error{OutOfMemory}!*Fence {
            const l = try leaves(list);
            if (l.len == 0) {
                Env.allocator().free(l);
                return &stub;
            }
            if (l.len == 1) {
                const one = l[0];
                Env.allocator().free(l);
                return one;
            }
            const f = Env.allocator().create(Fence) catch |e| {
                for (l) |m| release(m);
                Env.allocator().free(l);
                return e;
            };
            f.* = .{ .context = newContexts(1), .seqno = 1, .driver = "dma_fence_array", .timeline = "unbound", .kind = .{ .array = l } };
            _ = live.fetchAdd(1, .monotonic);
            return f;
        }

        // A sync object's slot.

        /// What the slot holds, held; null for nothing.
        pub fn get(s: *Slot) ?*Fence {
            const held = Env.lock();
            defer Env.unlock(held);
            const f = s.fence orelse return null;
            retain(f);
            return f;
        }

        /// The slot's fence replaced by `f` (held anew; null: none), as
        /// Linux's `drm_syncobj_replace_fence`.
        pub fn replace(s: *Slot, f: ?*Fence) void {
            if (f) |one| retain(one);
            const old = blk: {
                const held = Env.lock();
                defer Env.unlock(held);
                const old = s.fence;
                s.fence = f;
                break :blk old;
            };
            if (old) |o| release(o);
        }

        /// A point `point` added to the slot's timeline, reached with `f`
        /// (held anew; a chain flattened first), as Linux's
        /// `drm_syncobj_add_point`; then the chain walked once, which lets
        /// go of what was reached.
        pub fn addPoint(s: *Slot, f: *Fence, point: u64) error{OutOfMemory}!void {
            const contained = if (f.kind == .chain) try merge(&.{f}) else blk: {
                retain(f);
                break :blk f;
            };
            const n = Env.allocator().create(Fence) catch |e| {
                release(contained);
                return e;
            };
            _ = live.fetchAdd(1, .monotonic);
            const prev = blk: {
                const held = Env.lock();
                defer Env.unlock(held);
                const prev = s.fence;
                chainNode(n, prev, contained, point);
                if (prev) |p| retain(p);
                s.fence = n;
                break :blk prev;
            };
            var it = prev;
            while (it) |x| it = walk(x);
        }

        /// The fence of point `point` of the slot, held (Linux's
        /// `drm_syncobj_find_fence` without a wait): the stub for one reached
        /// and let go of. `Invalid` for no fence, or a point not there yet.
        pub fn find(s: *Slot, point: u64) error{Invalid}!*Fence {
            const head = get(s) orelse return error.Invalid;
            defer release(head);
            const found = try findSeqno(head, point);
            return found orelse &stub;
        }

        /// The point the slot's timeline has reached (Linux's
        /// `drm_syncobj_query_ioctl`): the last one signalled, or with
        /// `last_submitted` the last one added; 0 for no timeline.
        pub fn query(s: *Slot, last_submitted: bool) u64 {
            const head = get(s) orelse return 0;
            defer release(head);
            if (head.kind != .chain) return 0;
            if (last_submitted) return head.seqno;
            retain(head);
            var last = head;
            retain(head);
            var it: ?*Fence = head;
            while (it) |x| {
                if (x.context != head.context) {
                    release(x);
                    break;
                }
                retain(x);
                release(last);
                last = x;
                it = walk(x);
            }
            defer release(last);
            if (isSignalled(last)) return last.seqno;
            return if (last.kind == .chain) last.kind.chain.prev_seqno else 0;
        }
    };
}
