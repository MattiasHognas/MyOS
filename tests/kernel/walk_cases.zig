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
    return vfs.walk(&out_buf, &scratch_buf, path, follow_last, allowed, w, false, null);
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

/// What the walk of `path` found by its handle (`vfs.metaAtWalked` and
/// friends, `Fs.meta_at`) is what the path says too, of the kind `want`:
/// mode, owner, links, number and times agree, and a link's length.
fn metaAgrees(path: []const u8, want: vfs.names_core.Kind) bool {
    var w: vfs.Walked = undefined;
    // A link is stopped at, not followed to its target.
    _ = walkOf(path, want != .symlink, null, &w) catch return false;
    if (w.kind != want) return false;
    var by_walk: vfs.Meta = undefined;
    var by_path: vfs.Meta = undefined;
    const ok_w = vfs.metaAtWalked(path, &w, &by_walk);
    const ok_p = vfs.metaAt(path, &by_path);
    if (ok_w != ok_p) return false;
    if (!ok_w) return true;
    if (by_walk.mode != by_path.mode or by_walk.uid != by_path.uid or by_walk.gid != by_path.gid) return false;
    if (by_walk.nlink != by_path.nlink or by_walk.ino != by_path.ino) return false;
    if (by_walk.atime != by_path.atime or by_walk.mtime != by_path.mtime or by_walk.ctime != by_path.ctime) return false;
    if (want == .symlink) {
        const len_w = vfs.readLinkWalked(path, &w, &.{});
        const len_p = vfs.readLink(path, &.{});
        if ((len_w == null) != (len_p == null)) return false;
        if (len_w) |lw| if (len_p) |lp| if (lw != lp) return false;
    }
    return true;
}

/// What `stat` says by the handle a walk found (`Fs.meta_at`): a
/// directory's and a link's meta is what the path says too, on a
/// filesystem whose handles last; and a rename of a directory's parent
/// leaves the walk's handle saying what it found, where the old path
/// names nothing.
pub fn walkedMeta() u32 {
    remove();
    defer {
        vfs.unlink(DIR ++ "/lnk") catch {};
        vfs.rmdir(DIR ++ "/sub") catch {};
        vfs.rmdir(DIR ++ "/rn/inner") catch {};
        vfs.rmdir(DIR ++ "/rn") catch {};
        vfs.rmdir(DIR ++ "/rn2/inner") catch {};
        vfs.rmdir(DIR ++ "/rn2") catch {};
        remove();
    }
    vfs.mkdir(DIR) catch return 1;
    vfs.mkdir(DIR ++ "/sub") catch return 2;
    vfs.symlink(DIR ++ "/lnk", "sub") catch return 3;

    if (!metaAgrees(DIR ++ "/sub", .directory)) return 4;
    if (!metaAgrees(DIR ++ "/lnk", .symlink)) return 5;

    // A rename of the parent: the walk's handle still says what it found,
    // where the old path names nothing.
    vfs.mkdir(DIR ++ "/rn") catch return 6;
    vfs.mkdir(DIR ++ "/rn/inner") catch return 7;
    var w: vfs.Walked = undefined;
    _ = walkOf(DIR ++ "/rn/inner", true, null, &w) catch return 8;
    vfs.rename(DIR ++ "/rn", DIR ++ "/rn2") catch return 9;
    var m: vfs.Meta = undefined;
    const survived = vfs.metaAtWalked(DIR ++ "/rn/inner", &w, &m);
    var gone: vfs.Meta = undefined;
    const gone_ok = !vfs.metaAt(DIR ++ "/rn/inner", &gone);
    vfs.rename(DIR ++ "/rn2", DIR ++ "/rn") catch {};
    if (!survived) return 10;
    if (!gone_ok) return 11;
    return 0;
}

/// A file made with its mode and owner in `/tmp` (the filesystem in
/// memory): it has them, by its node and by its name, and no change of a
/// directory's bits is counted for it (`dirattrs.genNow`), whether it
/// is made by a walk's answer or by the path. A name that is there is
/// not made again and keeps what it has.
pub fn madeOwned() u32 {
    const D = "/tmp/madeowned";
    const names = [_][]const u8{ D ++ "/walked", D ++ "/by-path", D ++ "/group", D ++ "/roots" };
    const clean = struct {
        fn all() void {
            inline for (names) |n| vfs.unlink(n) catch {};
            vfs.rmdir(D) catch {};
        }
    }.all;
    clean();
    defer clean();
    vfs.mkdirWalked(D, null, 0o1777, 0, 0) catch return 1;
    const Case = struct { mode: u16, uid: u32, gid: u32, walked: bool };
    const cases = [names.len]Case{
        .{ .mode = 0o640, .uid = 1000, .gid = 1000, .walked = true },
        .{ .mode = 0o600, .uid = 1000, .gid = 1000, .walked = false },
        .{ .mode = 0o2664, .uid = 0, .gid = 7, .walked = true },
        .{ .mode = 0o400, .uid = 0, .gid = 0, .walked = true },
    };
    var w: vfs.Walked = undefined;
    for (cases, names, 0..) |c, name, i| {
        const base: u32 = @intCast(10 * (i + 1));
        _ = walkOf(name, true, null, &w) catch return base;
        if (w.kind != .none) return base + 1;
        const count = vfs.dirattrs.genNow();
        const node = vfs.createAs(name, if (c.walked) &w else null, .{ .mode = c.mode, .uid = c.uid, .gid = c.gid }) catch return base + 2;
        defer vfs.release(&node);
        if (vfs.dirattrs.genNow() != count) return base + 3;
        const m = vfs.metaOf(&node) orelse return base + 4;
        if (m.mode & 0o7777 != c.mode or m.uid != c.uid or m.gid != c.gid) return base + 5;
        const mode = vfs.modeOf(name) orelse return base + 6;
        const owner = vfs.ownerOf(name) orelse return base + 6;
        if (mode & 0o7777 != c.mode or owner[0] != c.uid or owner[1] != c.gid) return base + 7;
    }
    const count = vfs.dirattrs.genNow();
    if (vfs.createAs(names[0], null, .{ .mode = 0o777, .uid = 5, .gid = 5 })) |node| {
        vfs.release(&node);
        return 90;
    } else |e| if (e != error.Exists) return 91;
    if (vfs.dirattrs.genNow() != count) return 92;
    const kept_mode = vfs.modeOf(names[0]) orelse return 93;
    const kept = vfs.ownerOf(names[0]) orelse return 93;
    if (kept_mode & 0o7777 != 0o640 or kept[0] != 1000 or kept[1] != 1000) return 94;
    return 0;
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

    fn nodeOf(_: *anyopaque, handle: u64, _: *const vfs.Name) ?vfs.Node {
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
        const text = vfs.walk(buf[0..128], buf[128..], POINT ++ "/d/f", true, null, &w, false, null) catch {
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

// Held directories

const HELD = "/tmp/helddirs";
const HELD_ROUNDS = 2000;

var held_dir: ?*vfs.Dir = null;

/// What the threads of `heldDirs` found wrong, a bit each (its check
/// 7xx says which): 1 a walk from the held directory failed, 2 it found
/// no file, 4 a held object's path was neither of the two, 8 the object
/// was another directory's, 16 a reader read a wrong path, 32 no memory.
var held_why: Atomic(u32) = .init(0);

fn heldBad(why: u32) void {
    _ = bad.fetchAdd(1, .monotonic);
    _ = held_why.fetchOr(why, .monotonic);
}

/// Reads the held directory's path as a relative path's base is read
/// (noted, read, used only if still): it is one of the two it has, whole.
fn heldReader() void {
    defer _ = done.fetchAdd(1, .release);
    const d = held_dir.?;
    var buf: [64]u8 = undefined;
    var round: usize = 0;
    while (!stop.load(.acquire)) : (round += 1) {
        const s = vfs.dirs.seen();
        const text = vfs.dirs.textOf(d);
        const len = @min(text.len, buf.len);
        @memcpy(buf[0..len], text[0..len]);
        const gone = vfs.dirs.isGone(d);
        if (!vfs.dirs.still(s)) continue;
        const got = buf[0..len];
        if (gone or (!std.mem.eql(u8, got, HELD ++ "/a/leaf") and !std.mem.eql(u8, got, HELD ++ "/a-longer-name-of-it/leaf"))) heldBad(16);
        _ = found.fetchAdd(1, .monotonic);
        if (round % 256 == 0) thread.yield();
    }
}

const HELD_A = HELD ++ "/a/leaf";
const HELD_B = HELD ++ "/a-longer-name-of-it/leaf";

/// Walks to the file in the held directory, from the directory, as a
/// system call does a path relative to it (`syscall.zig`): a rename in
/// progress waited for, the path read whole, the walk started at the
/// object, and what it found used only if no rename began meanwhile. The
/// file is found every time: there is no moment at which it is not.
fn heldWalker() void {
    defer _ = done.fetchAdd(1, .release);
    const d = held_dir.?;
    const heap = kernel_root.kernel.heap;
    const buf = heap.allocator.alloc(u8, 3 * 128) catch {
        heldBad(32);
        return;
    };
    defer heap.allocator.free(buf);
    var w: vfs.Walked = undefined;
    var round: usize = 0;
    while (!stop.load(.acquire)) : (round += 1) {
        if (round % 256 == 0) thread.yield();
        vfs.dirs.awaitMoves();
        const s = vfs.dirs.seen();
        const text = vfs.dirs.textOf(d);
        const len = @min(text.len, 120);
        @memcpy(buf[0..len], text[0..len]);
        if (!vfs.dirs.still(s)) continue;
        @memcpy(buf[len..][0..2], "/f");
        const from: vfs.From = .of(d, len, s);
        _ = vfs.walk(buf[128..256], buf[256..], buf[0 .. len + 2], true, null, &w, false, &from) catch {
            heldBad(1);
            continue;
        };
        if (!vfs.dirs.steady(s)) continue;
        if (w.kind != .file) heldBad(2);
        _ = found.fetchAdd(1, .monotonic);
    }
}

/// The objects `heldHolder` threads hold when they end: looked at once
/// the renames are over.
var held_last: [WALKERS]Atomic(?*vfs.Dir) = @splat(.init(null));
var held_turn: Atomic(u32) = .init(0);
var held_made: Atomic(u32) = .init(0);

/// Walks to the directory by either of its paths, and holds what the
/// walk found, as `open` and `chdir` do: the object is the directory the
/// walk found, so it is never left with a path that directory had before
/// a rename (it is one of its two, and at the end the one it has).
fn heldHolder() void {
    defer _ = done.fetchAdd(1, .release);
    const mine = &held_last[held_turn.fetchAdd(1, .monotonic) % WALKERS];
    const heap = kernel_root.kernel.heap;
    const buf = heap.allocator.alloc(u8, 3 * 128) catch {
        heldBad(32);
        return;
    };
    defer heap.allocator.free(buf);
    var w: vfs.Walked = undefined;
    var round: usize = 0;
    while (!stop.load(.acquire)) : (round += 1) {
        if (round % 64 == 0) thread.yield();
        const path = vfs.walk(buf[0..128], buf[128..256], if (round % 2 == 0) HELD_A else HELD_B, true, null, &w, false, null) catch continue;
        if (w.kind != .directory) continue; // the other name, right now
        const d = vfs.holdDir(path, &w, false) catch continue; // a rename meanwhile: walked again
        _ = held_made.fetchAdd(1, .monotonic);
        const now = vfs.dirs.copy(d, buf[256..]) orelse {
            vfs.dirs.release(d);
            continue;
        };
        if (now.gone or (!std.mem.eql(u8, now.text, HELD_A) and !std.mem.eql(u8, now.text, HELD_B))) heldBad(4);
        if (d.place.id != held_dir.?.place.id) heldBad(8);
        if (mine.swap(d, .acq_rel)) |old| vfs.dirs.release(old);
    }
}

fn heldRemove() void {
    inline for ([_][]const u8{ "/a/leaf/f", "/a-longer-name-of-it/leaf/f" }) |n| vfs.unlink(HELD ++ n) catch {};
    inline for ([_][]const u8{ "/a/leaf", "/a-longer-name-of-it/leaf", "/a", "/a-longer-name-of-it", "/b/in", "/b", "/c" }) |n| vfs.rmdir(HELD ++ n) catch {};
    vfs.rmdir(HELD) catch {};
}

/// A directory 30 below `HELD`, held: a name in it walked to from the
/// object asks the filesystem nothing more than the same from a
/// directory at the top does, counted by the names the cache is asked
/// to keep. 0, or what failed.
fn heldDeep() u32 {
    const heap = kernel_root.kernel.heap;
    const buf = heap.allocator.alloc(u8, 3 * 256) catch return 1;
    defer heap.allocator.free(buf);
    var len: usize = HELD.len;
    @memcpy(buf[0..len], HELD);
    var made: usize = 0;
    var failed: u32 = 0;
    while (made < 30) : (made += 1) {
        @memcpy(buf[len..][0..2], "/n");
        vfs.mkdir(buf[0 .. len + 2]) catch {
            failed = 2;
            break;
        };
        len += 2;
    }
    if (failed == 0) failed = heldDeepWalks(buf, len);
    while (made > 0) : (made -= 1) {
        vfs.rmdir(buf[0..len]) catch {};
        len -= 2;
    }
    return failed;
}

/// How many names the cache of names keeps.
fn namesCount() usize {
    return if (kernel_root.kernel.names.get()) |c| c.count() else 0;
}

fn heldDeepWalks(buf: []u8, len: usize) u32 {
    const deep = vfs.holdDir(buf[0..len], null, true) catch return 3;
    defer vfs.dirs.release(deep);
    const top = vfs.holdDir(HELD, null, true) catch return 3;
    defer vfs.dirs.release(top);
    if (deep.place.id == 0 or top.place.id == 0 or deep.place.id == top.place.id) return 4;
    var w: vfs.Walked = undefined;
    // A name that is in neither, never asked for: each walk looks for
    // the one name, in the directory it starts at, and what it is told is
    // kept as one entry.
    const cache = namesCount();
    @memcpy(buf[len..][0..5], "/none");
    const from_deep: vfs.From = .of(deep, len, vfs.dirs.seen());
    _ = vfs.walk(buf[256..512], buf[512..], buf[0 .. len + 5], true, null, &w, false, &from_deep) catch return 5;
    if (w.kind != .none) return 5;
    const after_deep = namesCount();
    const from_top: vfs.From = .of(top, HELD.len, vfs.dirs.seen());
    _ = vfs.walk(buf[256..512], buf[512..], HELD ++ "/none", true, null, &w, false, &from_top) catch return 6;
    if (w.kind != .none) return 6;
    const after_top = namesCount();
    if (after_deep - cache != 1 or after_top - after_deep != 1) return 7;
    return 0;
}

/// Directories held while the VFS renames and removes them, with the
/// kernel's own lock and CPUs (`dirs.zig`): the object's path follows a
/// rename of it and of the one above it, a removed one says so, and
/// threads on other CPUs that read a path meanwhile read one it had.
pub fn heldDirs() u32 {
    heldRemove();
    defer heldRemove();
    const before = vfs.dirs.count();
    vfs.mkdir(HELD) catch return 1;
    vfs.mkdir(HELD ++ "/a") catch return 1;
    vfs.mkdir(HELD ++ "/a/leaf") catch return 1;
    vfs.mkdir(HELD ++ "/b") catch return 1;
    vfs.mkdir(HELD ++ "/b/in") catch return 1;
    const file = vfs.create(HELD_A ++ "/f") catch return 1;
    vfs.release(&file);
    const held_before = vfs.heldIn(HELD);
    const leaf = vfs.holdDir(HELD_A, null, true) catch return 2;
    defer vfs.dirs.release(leaf);
    const in = vfs.holdDir(HELD ++ "/b/in", null, true) catch return 2;
    defer vfs.dirs.release(in);
    if (vfs.dirs.count() != before + 2) return 3;
    // Held in their mount, at a place a walk starts from.
    if (vfs.heldIn(HELD) != held_before + 2) return 30;
    if (leaf.place.id == 0 or leaf.place.id == in.place.id) return 31;
    {
        const deep = heldDeep();
        if (deep != 0) return 100 + deep;
    }

    stop.store(false, .monotonic);
    done.store(0, .monotonic);
    found.store(0, .monotonic);
    bad.store(0, .monotonic);
    held_why.store(0, .monotonic);
    held_dir = leaf;
    held_made.store(0, .monotonic);
    held_turn.store(0, .monotonic);
    var started: u32 = 0;
    while (started < WALKERS) : (started += 1) {
        _ = thread.spawn(switch (started % 3) {
            0 => &heldWalker,
            1 => &heldHolder,
            else => &heldReader,
        }, null) catch break;
    }
    var result: u32 = 0;
    for (0..HELD_ROUNDS) |round| {
        const there = round % 2 == 0;
        vfs.rename(if (there) HELD ++ "/a" else HELD ++ "/a-longer-name-of-it", if (there) HELD ++ "/a-longer-name-of-it" else HELD ++ "/a") catch {
            result = 4;
            break;
        };
        if (round % 16 == 0) thread.yield();
    }
    stop.store(true, .release);
    var waited: usize = 0;
    while (done.load(.acquire) < started) : (waited += 1) {
        if (waited > 60 * timer.HZ) return 5;
        timer.sleepTicks(1);
    }
    helpers.quiesce();
    // What the holders held last: the directory, where it is now.
    for (&held_last) |*slot| {
        const d = slot.swap(null, .acq_rel) orelse continue;
        defer vfs.dirs.release(d);
        var at: [64]u8 = undefined;
        const now = vfs.dirs.copy(d, &at) orelse return 20;
        if (now.gone or !std.mem.eql(u8, now.text, HELD_A)) return 21;
    }
    if (result != 0) return result;
    if (started != WALKERS) return 6;
    if (bad.load(.acquire) != 0) return 700 + held_why.load(.acquire);
    if (found.load(.acquire) == 0) return 8;
    if (vfs.heldIn(HELD) != held_before + 2) return 22;
    vfs.unlink(HELD_A ++ "/f") catch return 23;

    // Where they are now, as the filesystem has them.
    var text: [64]u8 = undefined;
    const now = vfs.dirs.copy(leaf, &text) orelse return 9;
    if (now.gone or !std.mem.eql(u8, now.text, HELD ++ "/a/leaf") or !vfs.isDirectory(now.text)) return 9;
    // The one above renamed; then removed, and one made where it was.
    vfs.rename(HELD ++ "/b", HELD ++ "/c") catch return 10;
    const moved = vfs.dirs.copy(in, &text) orelse return 11;
    if (moved.gone or !std.mem.eql(u8, moved.text, HELD ++ "/c/in")) return 11;
    vfs.rmdir(HELD ++ "/c/in") catch return 12;
    if (!(vfs.dirs.copy(in, &text) orelse return 13).gone) return 13;
    vfs.mkdir(HELD ++ "/c/in") catch return 14;
    if (!(vfs.dirs.copy(in, &text) orelse return 15).gone) return 15;
    vfs.rmdir(HELD ++ "/c/in") catch return 16;
    vfs.rmdir(HELD ++ "/c") catch return 16;
    return 0;
}

// The mount table full

/// A filesystem of the full table: the directory `/sub` and the file
/// `/f`, which says which of them it is (`100` and its number).
const Station = struct {
    var numbers: [vfs.MAX_MOUNTS]u8 = undefined;
    var paths: [vfs.MAX_MOUNTS][64]u8 = undefined;
    var lens: [vfs.MAX_MOUNTS]usize = undefined;

    const BASE = "/fulltable";
    /// How many are mounted each in the one before; the others are
    /// beside each other in the root.
    const NESTED = 5;

    const ops: vfs.Ops = .{ .read = read };

    fn read(_: *const vfs.Node, _: u64, _: []u8) usize {
        return 0;
    }

    fn file(ctx: *anyopaque) u64 {
        return 100 + @as(u64, @as(*const u8, @ptrCast(ctx)).*);
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
        out.* = .{ .kind = .none };
        if (std.mem.eql(u8, path, "/sub")) out.kind = .directory;
        if (std.mem.eql(u8, path, "/f")) out.* = .{ .kind = .file, .handle = file(ctx) };
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        if (!std.mem.eql(u8, path, "/f")) return null;
        return .{ .size = 0, .ctx = file(ctx), .ops = &ops };
    }

    fn nodeOf(ctx: *anyopaque, handle: u64, _: *const vfs.Name) ?vfs.Node {
        if (handle != file(ctx)) return null;
        return .{ .size = 0, .ctx = handle, .ops = &ops };
    }

    fn fs(i: usize) vfs.Fs {
        numbers[i] = @intCast(i);
        return .{ .ctx = &numbers[i], .lookup = lookup, .what = what, .node_of = nodeOf };
    }

    /// Where the mount `i` is (`name`).
    fn point(i: usize) []const u8 {
        return paths[i][0..lens[i]];
    }

    /// The mount `i`'s place: the `/sub` of the one before for the first
    /// `NESTED`, a name of its own in the root for the others.
    fn name(i: usize) void {
        if (i >= NESTED) {
            lens[i] = (std.fmt.bufPrint(&paths[i], BASE ++ "-{d}", .{i}) catch unreachable).len;
            return;
        }
        var len: usize = BASE.len;
        @memcpy(paths[i][0..len], BASE);
        for (0..i) |_| {
            @memcpy(paths[i][len..][0..4], "/sub");
            len += 4;
        }
        lens[i] = len;
    }

    fn mount(i: usize) bool {
        vfs.mount(point(i), fs(i)) catch return false;
        return true;
    }

    fn unmount(i: usize) bool {
        _ = vfs.unmount(point(i)) catch return false;
        return true;
    }

    /// The walk of the mount's `/f` comes to its file, by the walk's
    /// answer and by the path; with `mounted` false, to nothing (the
    /// root has no such name, and the mount one further out no `/sub/f`).
    fn found(i: usize, mounted: bool) bool {
        const path = std.fmt.bufPrint(&name_buf, "{s}/f", .{point(i)}) catch return false;
        var w: vfs.Walked = undefined;
        const text = walkOf(path, true, null, &w) catch return false;
        if (!std.mem.eql(u8, text, path)) return false;
        if (vfs.isMountPoint(point(i)) != mounted) return false;
        const by_walk = vfs.lookupWalked(text, &w);
        const by_path = vfs.lookup(path);
        defer if (by_walk) |n| vfs.release(&n);
        defer if (by_path) |n| vfs.release(&n);
        if (!mounted) return w.kind == .none and by_walk == null and by_path == null;
        if (w.kind != .file or by_walk == null or by_path == null) return false;
        return by_walk.?.ctx == 100 + i and by_path.?.ctx == 100 + i;
    }
};

fn countMount(n: *usize, _: *const vfs.MountLine) error{OutOfMemory}!void {
    n.* += 1;
}

fn mountCount() usize {
    var n: usize = 0;
    vfs.eachMount(&n, countMount) catch return 0;
    return n;
}

/// The mount table filled to its last slot beside the boot's mounts: one
/// more is refused (`TooManyMounts`, `ENOSPC` to `mount`), every mount is
/// walked into (the deepest through four others), the boot's are as they
/// were; then some are unmounted and mounted again in other slots, and
/// all unmounted in another order than they came.
pub fn fullTable() u32 {
    const before = mountCount();
    if (before == 0 or before + Station.NESTED + 4 > vfs.MAX_MOUNTS) return 1;
    const n = vfs.MAX_MOUNTS - before;
    for (0..n) |i| Station.name(i);
    // (Whatever is left on a failure: the deepest first.)
    defer for (0..n) |k| {
        _ = Station.unmount(n - 1 - k);
    };
    for (0..n) |i| if (!Station.mount(i)) return 2;
    if (mountCount() != vfs.MAX_MOUNTS) return 3;

    // The table is full: by the VFS, and by what `mount` (the system
    // call) mounts the kernel's own filesystems with, which gives back
    // what it took.
    const devtmpfs = kernel_root.kernel.fs.devtmpfs;
    if (vfs.mount(Station.BASE ++ "-over", Station.fs(0))) |_| return 4 else |e| if (e != error.TooManyMounts) return 4;
    if (devtmpfs.mountAt(Station.BASE ++ "-over", devtmpfs.get(), .{})) |_| return 5 else |e| if (e != error.TooManyMounts) return 5;
    if (vfs.isMountPoint(Station.BASE ++ "-over")) return 5;

    const walked = fullTableWalked(n);
    if (walked != 0) return walked;
    const again = fullTableAgain(n);
    if (again != 0) return again;
    return fullTableEmptied(n, before);
}

/// `fullTable`, its parts (frames of their own: a Debug build's are
/// large). The `n` mounts of the full table each walked into, cold and
/// with its names kept; the deepest is through the ones before it, and
/// what lies beyond it is its own.
fn fullTableWalked(n: usize) u32 {
    for (0..2) |_| {
        for (0..n) |i| if (!Station.found(i, true)) return 10 + @as(u32, @intCast(i));
        const deepest = Station.point(Station.NESTED - 1);
        const beyond = std.fmt.bufPrint(&target_buf, "{s}/sub", .{deepest}) catch return 40;
        if (!comesTo(beyond, true, beyond, .directory) or vfs.isMountPoint(beyond)) return 40;
        const nothing = std.fmt.bufPrint(&target_buf, "{s}/sub/f", .{deepest}) catch return 41;
        if (!comesTo(nothing, true, nothing, .none)) return 41;
        // The boot's mounts, beside them.
        if (!comesTo("/tmp", true, "/tmp", .directory) or !comesTo("/", true, "/", .directory)) return 42;
        if (!comesTo("/test/view", true, "/test/view", .file)) return 43;
        if (!vfs.isDirectory("/proc") or !vfs.isDirectory("/sys/fs/cgroup") or !vfs.isDirectory("/dev/pts")) return 44;
        if (!vfs.isMountPoint("/proc") or !vfs.isMountPoint("/dev/pts") or vfs.isMountPoint("/test")) return 45;
    }
    return 0;
}

/// A mount with another in it stays. Every second of those beside each
/// other goes: gone, the others there. Mounted again from the last, each
/// is in another slot than it was, and the table is full again.
fn fullTableAgain(n: usize) u32 {
    if (vfs.unmount(Station.point(0))) |_| return 50 else |e| if (e != error.Busy) return 50;
    var i: usize = Station.NESTED;
    while (i < n) : (i += 2) if (!Station.unmount(i)) return 51;
    for (Station.NESTED..n) |k| {
        if (!Station.found(k, (k - Station.NESTED) % 2 == 1)) return 52;
    }
    for (0..Station.NESTED) |k| if (!Station.found(k, true)) return 53;
    i = n;
    while (i > Station.NESTED) {
        i -= 1;
        if ((i - Station.NESTED) % 2 == 0 and !Station.mount(i)) return 54;
    }
    if (mountCount() != vfs.MAX_MOUNTS) return 55;
    if (vfs.mount(Station.BASE ++ "-over", Station.fs(0))) |_| return 56 else |e| if (e != error.TooManyMounts) return 56;
    for (0..n) |k| if (!Station.found(k, true)) return 57;
    return 0;
}

/// All unmounted, in another order than they were mounted in: from the
/// middle outwards those beside each other, the deepest first those in
/// each other, in turn; `before` mounts are left, the boot's.
fn fullTableEmptied(n: usize, before: usize) u32 {
    var nested_left: usize = Station.NESTED;
    const beside = n - Station.NESTED;
    for (0..beside) |k| {
        const from_middle = if (k % 2 == 0) beside / 2 + k / 2 else beside / 2 - 1 - k / 2;
        if (!Station.unmount(Station.NESTED + from_middle)) return 60;
        if (!Station.found(Station.NESTED + from_middle, false)) return 61;
        if (nested_left != 0) {
            nested_left -= 1;
            if (!Station.unmount(nested_left)) return 62;
            if (!Station.found(nested_left, false)) return 63;
            if (nested_left != 0 and !Station.found(nested_left - 1, true)) return 64;
        }
    }
    while (nested_left != 0) {
        nested_left -= 1;
        if (!Station.unmount(nested_left)) return 65;
    }
    // Nothing of them is left, and the boot's mounts are all there.
    for (0..n) |k| if (!Station.found(k, false)) return 70;
    if (mountCount() != before) return 71;
    if (!comesTo("/tmp", true, "/tmp", .directory) or !vfs.isMountPoint("/proc") or !vfs.isMountPoint("/")) return 72;
    return 0;
}
