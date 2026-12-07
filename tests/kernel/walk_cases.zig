//! Kernel test cases of the VFS's path walk (`src/kernel/vfs.zig`, `walk`)
//! on the kernel's own filesystems and CPUs: chains of links, loops and
//! the limit of links, `..` and links across a mount point, a view asked
//! of every part, and a filesystem mounted and unmounted while threads on
//! other CPUs walk into it.

const std = @import("std");
const helpers = @import("helpers.zig");
const kernel_root = @import("root");
const thread = kernel_root.kernel.thread;
const timer = kernel_root.kernel.timer;
const vfs = kernel_root.kernel.vfs;
const kview = kernel_root.kernel.view;
const proc = kernel_root.kernel.process;
const Atomic = std.atomic.Value;

// (Static: a kernel stack has no room for paths.)
var out_buf: [512]u8 = undefined;
var scratch_buf: [512]u8 = undefined;
var plain_buf: [256]u8 = undefined;
var name_buf: [64]u8 = undefined;
var target_buf: [64]u8 = undefined;

const DIR = "/tmp/pathwalk";

/// The links of the chain `c0` (to `d`), `c1` (to `c0`) and so on: one
/// more than a path may go through.
const CHAIN = vfs.MAX_LINKS + 1;

fn walkOf(path: []const u8, follow_last: bool, allowed: ?vfs.Allowed, w: *vfs.Walked) ![]const u8 {
    return vfs.walk(&out_buf, &scratch_buf, path, follow_last, allowed, w);
}

/// `path` walked comes to `want`, which is of the kind `kind`; and what
/// the walk found says what the calls that take the path say.
fn comesTo(path: []const u8, follow_last: bool, want: []const u8, kind: vfs.names_core.Kind) bool {
    var w: vfs.Walked = undefined;
    const text = walkOf(path, follow_last, null, &w) catch return false;
    if (!std.mem.eql(u8, text, want) or w.kind != kind) return false;
    if (vfs.kindOf(text).kind != kind or vfs.kindOfWalked(text, &w).kind != kind) return false;
    const by_path = vfs.lookup(text);
    const by_walk = vfs.lookupWalked(text, &w);
    defer if (by_path) |n| vfs.release(&n);
    defer if (by_walk) |n| vfs.release(&n);
    if ((by_path == null) != (by_walk == null) or (by_path != null) != (kind == .file)) return false;
    if (by_path) |n| if (vfs.inoOf(&n) != vfs.inoOf(&by_walk.?)) return false;
    return true;
}

fn fails(path: []const u8, follow_last: bool, allowed: ?vfs.Allowed, want: anyerror) bool {
    var w: vfs.Walked = undefined;
    if (walkOf(path, follow_last, allowed, &w)) |_| return false else |e| return e == want;
}

fn remove() void {
    for (0..CHAIN) |i| {
        const name = std.fmt.bufPrint(&name_buf, DIR ++ "/c{d}", .{i}) catch return;
        vfs.unlink(name) catch {};
    }
    inline for ([_][]const u8{ "/d/deep", "/d/f", "/a", "/b", "/self", "/up", "/back", "/long" }) |n| vfs.unlink(DIR ++ n) catch {};
    vfs.rmdir(DIR ++ "/d") catch {};
    vfs.rmdir(DIR) catch {};
}

/// Paths walked on /tmp (a filesystem of its own, with links) and from
/// it into the image the kernel was started with (the root).
pub fn walks() u32 {
    remove();
    defer remove();
    vfs.mkdir(DIR) catch return 1;
    vfs.mkdir(DIR ++ "/d") catch return 1;
    const made = vfs.create(DIR ++ "/d/f") catch return 1;
    vfs.release(&made);
    vfs.symlink(DIR ++ "/c0", "d") catch return 2;
    for (1..CHAIN) |i| {
        const name = std.fmt.bufPrint(&name_buf, DIR ++ "/c{d}", .{i}) catch return 2;
        const target = std.fmt.bufPrint(&target_buf, "c{d}", .{i - 1}) catch return 2;
        vfs.symlink(name, target) catch return 2;
    }
    vfs.symlink(DIR ++ "/a", "b") catch return 2;
    vfs.symlink(DIR ++ "/b", "a") catch return 2;
    vfs.symlink(DIR ++ "/self", "self") catch return 2;
    vfs.symlink(DIR ++ "/up", "../../test") catch return 2; // out of /tmp, upwards
    vfs.symlink(DIR ++ "/back", DIR ++ "/c3/f") catch return 2; // absolute, back in
    vfs.symlink(DIR ++ "/long", "/tmp/../tmp/./pathwalk//d/") catch return 2;
    vfs.symlink(DIR ++ "/d/deep", "../c5/f") catch return 2;

    // Cold, then with every name kept.
    for (0..2) |round| {
        const base: u32 = @intCast(10 + round * 40);
        // A chain of links, in the middle of a path and at its end.
        if (!comesTo(DIR ++ "/c5/f", true, DIR ++ "/d/f", .file)) return base;
        if (!comesTo(DIR ++ "/c5", true, DIR ++ "/d", .directory)) return base + 1;
        if (!comesTo(DIR ++ "/c5", false, DIR ++ "/c5", .symlink)) return base + 2;
        if (!comesTo(DIR ++ "/d/deep", true, DIR ++ "/d/f", .file)) return base + 3;
        if (!comesTo(DIR ++ "/back", true, DIR ++ "/d/f", .file)) return base + 4;
        if (!comesTo(DIR ++ "/long/f", true, DIR ++ "/d/f", .file)) return base + 5;
        // As many links as a path may go through, and one more.
        const most = std.fmt.bufPrint(&name_buf, DIR ++ "/c{d}/f", .{vfs.MAX_LINKS - 1}) catch return base + 6;
        if (!comesTo(most, true, DIR ++ "/d/f", .file)) return base + 6;
        const beyond = std.fmt.bufPrint(&name_buf, DIR ++ "/c{d}/f", .{vfs.MAX_LINKS}) catch return base + 7;
        if (!fails(beyond, true, null, error.Loop)) return base + 7;
        const beyond_itself = std.fmt.bufPrint(&name_buf, DIR ++ "/c{d}", .{vfs.MAX_LINKS}) catch return base + 8;
        if (!comesTo(beyond_itself, false, beyond_itself, .symlink)) return base + 8;
        // Loops.
        if (!fails(DIR ++ "/a", true, null, error.Loop)) return base + 9;
        if (!fails(DIR ++ "/self/x", false, null, error.Loop)) return base + 10;
        if (!comesTo(DIR ++ "/a", false, DIR ++ "/a", .symlink)) return base + 11;
        // A link out of the mount, into the root's filesystem; and `..`,
        // taken out of a path before it is walked, from inside the mount.
        if (!comesTo(DIR ++ "/up/view", true, "/test/view", .file)) return base + 12;
        if (!comesTo(DIR ++ "/up", true, "/test", .directory)) return base + 13;
        const up = vfs.normalize(&plain_buf, DIR ++ "/d", "../../../test/view") catch return base + 14;
        if (!comesTo(up, true, "/test/view", .file)) return base + 14;
        // (`..` after a link goes back to where the link is, not up from
        // where it points: `vfs.followLinks`.)
        const lexical = vfs.normalize(&plain_buf, "/", DIR ++ "/up/../d/f") catch return base + 15;
        if (!comesTo(lexical, true, DIR ++ "/d/f", .file)) return base + 15;
        // The mount point and the root; nothing, and below nothing.
        if (!comesTo("/tmp", true, "/tmp", .directory)) return base + 16;
        if (!comesTo("/", true, "/", .directory)) return base + 17;
        if (!comesTo(DIR ++ "/nothing", true, DIR ++ "/nothing", .none)) return base + 18;
        if (!comesTo(DIR ++ "/c5/nothing/below", true, DIR ++ "/d/nothing/below", .none)) return base + 19;
        if (!comesTo(DIR ++ "/d/f/below", true, DIR ++ "/d/f/below", .none)) return base + 20;
    }

    // A view of one directory: every part of a path is asked of it, the
    // parts a link leads to as well.
    const v = kview.narrow(null, &.{DIR ++ "/d"}) catch return 90;
    defer kview.release(v);
    const allowed = proc.viewCheck(v);
    var w: vfs.Walked = undefined;
    const inside = walkOf(DIR ++ "/d/f", true, allowed, &w) catch return 91;
    if (!std.mem.eql(u8, inside, DIR ++ "/d/f") or w.kind != .file) return 91;
    if (!fails(DIR ++ "/c5/f", true, allowed, error.NotFound)) return 92; // a link beside it
    if (!fails(DIR ++ "/d/deep", true, allowed, error.NotFound)) return 93; // a link in it that leads out
    if (!fails("/test/view", true, allowed, error.NotFound)) return 94;
    if (!fails(DIR ++ "/up/view", true, allowed, error.NotFound)) return 95;
    _ = walkOf("/tmp", true, allowed, &w) catch return 96; // on the way to it
    _ = walkOf(DIR ++ "/d/deep", false, allowed, &w) catch return 97; // the link itself is in it
    if (w.kind != .symlink) return 97;
    return 0;
}

// ---------------------------------------------------------------------
// A filesystem mounted and unmounted under walks

/// A filesystem with the directory `/d` and the file `/d/f`, that knows
/// whether it is mounted and counts the calls in it.
const Flicker = struct {
    var mounted: Atomic(bool) = .init(false);
    var inside: Atomic(i32) = .init(0);
    /// Calls that came, or were still in it, while it was not mounted.
    var wrong: Atomic(u32) = .init(0);
    var calls: Atomic(u32) = .init(0);

    const ops: vfs.Ops = .{ .read = read };

    fn read(_: *const vfs.Node, _: u64, _: []u8) usize {
        return 0;
    }

    fn enter() void {
        _ = inside.fetchAdd(1, .seq_cst);
        if (!mounted.load(.seq_cst)) _ = wrong.fetchAdd(1, .monotonic);
        _ = calls.fetchAdd(1, .monotonic);
    }

    fn leave() void {
        if (!mounted.load(.seq_cst)) _ = wrong.fetchAdd(1, .monotonic);
        _ = inside.fetchSub(1, .seq_cst);
    }

    fn what(_: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
        enter();
        defer leave();
        out.* = .{ .kind = .none };
        if (std.mem.eql(u8, path, "/d")) out.kind = .directory;
        if (std.mem.eql(u8, path, "/d/f")) out.* = .{ .kind = .file, .handle = 7 };
    }

    fn lookup(_: *anyopaque, path: []const u8) ?vfs.Node {
        enter();
        defer leave();
        if (!std.mem.eql(u8, path, "/d/f")) return null;
        return .{ .size = 0, .ctx = 7, .ops = &ops };
    }

    fn nodeOf(_: *anyopaque, handle: u64, _: []const u8) ?vfs.Node {
        enter();
        defer leave();
        if (handle != 7) return null;
        return .{ .size = 0, .ctx = 7, .ops = &ops };
    }

    var it: u8 = 0;

    fn fs() vfs.Fs {
        return .{ .ctx = &it, .lookup = lookup, .what = what, .node_of = nodeOf };
    }
};

const POINT = "/pathwalk-mount";
const WALKERS = 3;
const ROUNDS = 3000;

var stop: Atomic(bool) = .init(false);
var done: Atomic(u32) = .init(0);
var found: Atomic(u32) = .init(0);
var bad: Atomic(u32) = .init(0);

fn walker() void {
    defer _ = done.fetchAdd(1, .release);
    // (Buffers of its own, from the heap: several walk at once.)
    const heap = kernel_root.kernel.heap;
    const buf = heap.allocator.alloc(u8, 256) catch {
        _ = bad.fetchAdd(1, .monotonic);
        return;
    };
    defer heap.allocator.free(buf);
    var w: vfs.Walked = undefined;
    var round: usize = 0;
    while (!stop.load(.acquire)) : (round += 1) {
        const text = vfs.walk(buf[0..128], buf[128..], POINT ++ "/d/f", true, null, &w) catch {
            _ = bad.fetchAdd(1, .monotonic);
            continue;
        };
        // The mount's file, or nothing (the root has no such directory).
        if (w.kind != .file and w.kind != .none) _ = bad.fetchAdd(1, .monotonic);
        if (vfs.lookupWalked(text, &w)) |node| {
            if (node.ctx != 7) _ = bad.fetchAdd(1, .monotonic);
            _ = found.fetchAdd(1, .monotonic);
        }
        // The calls that take a path, too.
        if (vfs.lookup(POINT ++ "/d/f")) |node| {
            if (node.ctx != 7) _ = bad.fetchAdd(1, .monotonic);
        }
        _ = vfs.isDirectory(POINT ++ "/d");
        _ = vfs.kindOf(POINT);
        if (round % 64 == 0) thread.yield();
    }
}

/// Threads on the other CPUs walk into a filesystem that this one mounts
/// and unmounts: it is never called once `unmount` has given it back, and
/// every unmount comes through in the end (no hold is left behind).
pub fn mountsUnderWalks() u32 {
    stop.store(false, .monotonic);
    done.store(0, .monotonic);
    found.store(0, .monotonic);
    bad.store(0, .monotonic);
    Flicker.wrong.store(0, .monotonic);
    Flicker.calls.store(0, .monotonic);
    var started: u32 = 0;
    while (started < WALKERS) : (started += 1) {
        _ = thread.spawn(walker, null) catch break;
    }
    var result: u32 = 0;
    var round: usize = 0;
    rounds: while (round < ROUNDS) : (round += 1) {
        Flicker.mounted.store(true, .seq_cst);
        vfs.mount(POINT, Flicker.fs()) catch {
            result = 2;
            break;
        };
        if (round % 4 == 0) thread.yield();
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if (vfs.unmount(POINT)) |_| break else |e| {
                if (e != error.Busy or tries > 10_000_000) {
                    result = 3;
                    break :rounds;
                }
            }
        }
        // Out of the table: no call is in it, and none comes.
        if (Flicker.inside.load(.seq_cst) != 0) _ = Flicker.wrong.fetchAdd(1, .monotonic);
        Flicker.mounted.store(false, .seq_cst);
    }
    stop.store(true, .release);
    var waited: usize = 0;
    while (done.load(.acquire) < started) : (waited += 1) {
        if (waited > 60 * timer.HZ) return 4;
        timer.sleepTicks(1);
    }
    helpers.quiesce();
    if (result != 0) return result;
    if (started != WALKERS) return 5;
    if (Flicker.wrong.load(.acquire) != 0) return 6;
    if (bad.load(.acquire) != 0) return 7;
    // The walks did get into the filesystem while it was mounted. (On one
    // CPU they run only when this thread yields: then at least called.)
    if (Flicker.calls.load(.acquire) == 0) return 8;
    if (vfs.isMountPoint(POINT) or vfs.isDirectory(POINT)) return 9;
    return 0;
}
