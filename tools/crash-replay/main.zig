//! Replay a recorded QEMU run's block writes onto the disk it started
//! from, cut short at every point a crash could have cut them, and check
//! each crash state (`replay.zig`).
//!
//!     crash-replay <starting image> <serial log>
//!
//! The check today is the test's own invariant on raw blocks
//! (`tests/kernel/crash_record.zig`: a record in two slots taking turns,
//! and at least the newest one whose `sync` had returned found whole
//! after any crash); the native filesystem's `fsck` takes its place once
//! there is one. Prints how many states were tried and refused; exits 0
//! only if none was refused.
//!
//! Linux only, with the system calls themselves, as `tools/mkgpt`.

const std = @import("std");
const linux = std.os.linux;
const replay = @import("replay.zig");
const record = @import("crash_record");
const block = @import("block");
const myfs = @import("myfs");
const plan = @import("myfs_persist");

fn ok(rc: usize) ?usize {
    return if (@as(isize, @bitCast(rc)) < 0 and @as(isize, @bitCast(rc)) > -4096) null else rc;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "crash-replay: " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(1, line.ptr, line.len);
}

/// The whole of the file at `path`, or null.
fn slurp(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    var z: [4096]u8 = undefined;
    if (path.len >= z.len) return null;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    const fd: i32 = @intCast(ok(linux.open(z[0..path.len :0], .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) orelse return null);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    _ = ok(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) orelse return null;
    const buf = gpa.alloc(u8, @intCast(st.size)) catch return null;
    var done: usize = 0;
    while (done < buf.len) {
        const n = ok(linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(done))) orelse return null;
        if (n == 0) break;
        done += n;
    }
    return buf[0..done];
}

/// The record's promise: the newest whole record is at least the durable
/// one, and there is one wherever there was one durably.
fn checkRecord(_: *anyopaque, state: []const u8, durable: []const u8) bool {
    const want = record.newest(durable) orelse return true;
    const got = record.newest(state) orelse return false;
    return got >= want;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    if (argv.len == 6 and std.mem.eql(u8, std.mem.span(argv[1]), "--myfs")) return mainMyfs(argv[2..6]);
    if (argv.len != 3) {
        say("usage: crash-replay <starting image> <serial log>", .{});
        say("       crash-replay --myfs <offset> <length> <starting image> <serial log>", .{});
        return 2;
    }
    const gpa = std.heap.page_allocator;
    const image = slurp(gpa, std.mem.span(argv[1])) orelse {
        say("cannot read {s}", .{std.mem.span(argv[1])});
        return 3;
    };
    const log = slurp(gpa, std.mem.span(argv[2])) orelse {
        say("cannot read {s}", .{std.mem.span(argv[2])});
        return 3;
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    const events = replay.parse(arena.allocator(), log) catch |e| {
        say("{s}: {s}", .{ std.mem.span(argv[2]), @errorName(e) });
        return 3;
    };
    var writes: usize = 0;
    for (events) |e| writes += @intFromBool(e == .write);
    var dummy: u8 = 0;
    const r = replay.explore(gpa, image, events, &dummy, checkRecord) catch |e| {
        say("{s}", .{@errorName(e)});
        return 3;
    };
    const final = record.newest(image);
    say("{d} block writes in {d} epochs, {d} crash states ({d} of them subsets of requests, {d} torn requests), {d} inconsistent; newest record after the run: {?d}", .{ writes, r.epochs, r.states, r.request_subsets, r.torn_requests, r.failures, final });
    if (r.first_epoch) |epoch| say("first inconsistent state: epoch {d}, writes 0x{x}", .{ epoch, r.first_mask });
    return if (r.failures == 0 and writes != 0) 0 else 1;
}

// A myfs volume's record (`--myfs`)

/// What the check of a myfs crash state keeps: the marks seen so far, and
/// an arena for the check's memory, emptied after each state.
const MyfsCheck = struct {
    marks: plan.Marks = .{},
    arena: std.heap.ArenaAllocator,
    buf: [plan.BUF_LEN]u8 = undefined,
    /// The first refusal is said, once.
    said: bool = false,
};

/// The volume as myfs reads it, for the plan's promises.
const VolumeReader = struct {
    v: *myfs.Volume,

    /// The file at `path`, as much of it as fits in `buf` from its start; null
    /// if it is not there or cannot be read.
    pub fn contents(r: VolumeReader, path: []const u8, buf: []u8) ?[]const u8 {
        const ino = r.v.resolve(path) catch return null;
        const n = r.v.read(ino, 0, buf) catch return null;
        return buf[0..n];
    }

    /// What is at `path`, for the layer's promises (`plan.checkLayers`).
    pub fn entry(r: VolumeReader, path: []const u8) plan.LayerKind {
        const ino = r.v.resolve(path) catch return .none;
        if (ino == 0) return .whiteout;
        const i = r.v.stat(ino) catch return .other;
        return switch (i.fileType()) {
            .file => .file,
            .directory => if (i.isOpaque()) .opaque_dir else .directory,
            else => .other,
        };
    }
};

fn takeMark(ctx: *anyopaque, name: []const u8) void {
    const c: *MyfsCheck = @ptrCast(@alignCast(ctx));
    if (!c.marks.take(name)) say("an unknown mark: {s}", .{name});
}

/// A crash state of the volume: `fsck` finds nothing, it opens, and the
/// program's promises hold for every mark printed before it.
fn checkMyfs(ctx: *anyopaque, state: []const u8, _: []const u8) bool {
    const c: *MyfsCheck = @ptrCast(@alignCast(ctx));
    defer _ = c.arena.reset(.retain_capacity);
    const gpa = c.arena.allocator();
    var mem: block.memory.Memory = .{ .bytes = @constCast(state), .block_size = 512, .read_only = true };
    const dev = mem.device("state");
    var r: myfs.check.Report = undefined;
    myfs.check.check(gpa, &dev, &r) catch return false;
    if (!r.ok()) {
        if (!c.said) {
            var text: [160]u8 = undefined;
            if (r.refused) |rf| say("first refused: {s}", .{rf.describe(&text)});
            for (r.counts, 0..) |n, i| if (n != 0) {
                const p: myfs.check.Problem = @fromBackingInt(@intCast(i));
                say("first refused: {s} ({s})", .{ p.message(), r.first(p) });
                break;
            };
            c.said = true;
        }
        return false;
    }
    const v = myfs.Volume.open(gpa, &dev, .{ .read_only = true }) catch return false;
    defer v.close();
    var broken = plan.check(VolumeReader{ .v = v }, c.marks, &c.buf);
    if (broken == 0) broken = plan.checkLayers(VolumeReader{ .v = v }, c.marks, &c.buf);
    if (broken == 0) broken = plan.checkSkips(VolumeReader{ .v = v }, c.marks, &c.buf);

    if (broken != 0 and !c.said) {
        say("first refused: promise {d} of tests/kernel/myfs_persist.zig broken", .{broken});
        c.said = true;
    }
    return broken == 0;
}

/// `crash-replay --myfs <offset> <length> <image> <log>`: the
/// `MYOS_MYFS_REC` lines of the log, the writes and flushes of the myfs
/// volume `length` bytes long at `offset` of the image (and the marks of
/// the program that wrote it), replayed onto it at every crash point.
fn mainMyfs(args: []const [*:0]const u8) u8 {
    const offset = std.fmt.parseInt(u64, std.mem.span(args[0]), 10) catch return 2;
    const length = std.fmt.parseInt(u64, std.mem.span(args[1]), 10) catch return 2;
    const gpa = std.heap.page_allocator;
    const image = slurp(gpa, std.mem.span(args[2])) orelse {
        say("cannot read {s}", .{std.mem.span(args[2])});
        return 3;
    };
    if (offset % 512 != 0 or length % 512 != 0 or offset > image.len or length > image.len - offset) {
        say("the volume is not all in {s}", .{std.mem.span(args[2])});
        return 3;
    }
    const log = slurp(gpa, std.mem.span(args[3])) orelse {
        say("cannot read {s}", .{std.mem.span(args[3])});
        return 3;
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    const events = replay.parseTagged(arena.allocator(), log, "MYOS_MYFS_REC") catch |e| {
        say("{s}: {s}", .{ std.mem.span(args[3]), @errorName(e) });
        return 3;
    };
    var writes: usize = 0;
    var marks: usize = 0;
    for (events) |e| switch (e) {
        .write => writes += 1,
        .mark => marks += 1,
        .flush, .durable => {},
    };
    const c = gpa.create(MyfsCheck) catch return 3;
    c.* = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    const volume = image[@intCast(offset)..][0..@intCast(length)];
    const r = replay.exploreMarked(gpa, volume, events, c, checkMyfs, takeMark) catch |e| {
        say("{s}", .{@errorName(e)});
        return 3;
    };
    say("myfs: {d} block writes in {d} epochs, {d} marks, {d} crash states ({d} of them subsets of requests, {d} torn requests), {d} inconsistent", .{ writes, r.epochs, marks, r.states, r.request_subsets, r.torn_requests, r.failures });
    if (r.first_epoch) |epoch| say("first inconsistent state: epoch {d}, writes 0x{x}", .{ epoch, r.first_mask });
    return if (r.failures == 0 and writes != 0) 0 else 1;
}
