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
    if (argv.len != 3) {
        say("usage: crash-replay <starting image> <serial log>", .{});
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
    say("{d} block writes in {d} epochs, {d} crash states, {d} inconsistent; newest record after the run: {?d}", .{ writes, r.epochs, r.states, r.failures, final });
    if (r.first_epoch) |epoch| say("first inconsistent state: epoch {d}, writes 0x{x}", .{ epoch, r.first_mask });
    return if (r.failures == 0 and writes != 0) 0 else 1;
}
