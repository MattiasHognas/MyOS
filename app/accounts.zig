//! The account files (`passwd`, `shadow`, `group`) of a system read from
//! and written to its `etc` directory, by `login` (a password chosen),
//! `seed` and `userland install debian` (MyOS's accounts carried into
//! Debian's tree). What is in them is `pwhash.zig`'s to read and change,
//! where it is tested on the host.
//!
//! A file is written whole under another name, synced, and renamed over
//! the old one, as `shadow-utils` does: a machine stopped meanwhile has
//! the old file or the new, never half of one. `passwd` and `group` get
//! mode 0644, `shadow` 0640 with the group `shadow` where the files have
//! one (as Debian keeps it) and 0600 where they do not, all owned by
//! user 0.

const std = @import("std");
const u = @import("util");
const pw = @import("pwhash");

pub const Files = pw.Files;

const AT_FDCWD: usize = @bitCast(@as(isize, -100));
/// The most of each file read: far more than a machine's accounts.
const MAX = 1 << 20;

const O_WRONLY = 0o1;
const O_CREAT = 0o100;
const O_TRUNC = 0o1000;
const O_NOFOLLOW = 0o400000;

/// The three files of the directory `etc` (a path: absolute, or below
/// the directory `dir` names; `cwd` for none), read with `gpa`. A file
/// that is not there is empty; one that cannot be read is an error.
pub fn read(gpa: std.mem.Allocator, dir: ?usize, etc: []const u8) !Files {
    return .{
        .passwd = try readOne(gpa, dir, etc, "passwd"),
        .shadow = try readOne(gpa, dir, etc, "shadow"),
        .group = try readOne(gpa, dir, etc, "group"),
    };
}

fn readOne(gpa: std.mem.Allocator, dir: ?usize, etc: []const u8, name: []const u8) ![]const u8 {
    var path_buf: [4096]u8 = undefined;
    const path = try u.bufZ(&path_buf, "{s}/{s}", .{ etc, name });
    const fd = u.sys4(.openat, dir orelse AT_FDCWD, @intFromPtr(path.ptr), u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        if (u.errnoOf(fd) == 2) return "";
        return error.CannotRead;
    }
    defer u.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (out.items.len < MAX) {
        const n = u.read(fd, &buf);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            return error.CannotRead;
        }
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

/// `files` written into `etc` (as for `read`), each file only if it is
/// not what `old` has; `etc` made where it is not there. False if one
/// could not be written (said on standard error, after `program`).
pub fn write(program: []const u8, dir: ?usize, etc: []const u8, files: Files, old: Files) bool {
    var etc_buf: [4096]u8 = undefined;
    const etc_z = u.bufZ(&etc_buf, "{s}", .{etc}) catch return false;
    _ = u.sys3(.mkdirat, dir orelse AT_FDCWD, @intFromPtr(etc_z.ptr), 0o755);
    const shadow_gid = groupId(files.group, "shadow");
    if (!std.mem.eql(u8, files.passwd, old.passwd) and !writeOne(program, dir, etc, "passwd", files.passwd, 0o644, 0)) return false;
    if (!std.mem.eql(u8, files.group, old.group) and !writeOne(program, dir, etc, "group", files.group, 0o644, 0)) return false;
    if (!std.mem.eql(u8, files.shadow, old.shadow) and !writeOne(program, dir, etc, "shadow", files.shadow, if (shadow_gid != null) 0o640 else 0o600, shadow_gid orelse 0)) return false;
    return true;
}

fn groupId(group: []const u8, name: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, group, '\n');
    while (lines.next()) |line| {
        var it = std.mem.splitScalar(u8, line, ':');
        if (!std.mem.eql(u8, it.next() orelse continue, name)) continue;
        _ = it.next();
        return std.fmt.parseInt(u32, it.next() orelse return null, 10) catch null;
    }
    return null;
}

fn writeOne(program: []const u8, dir: ?usize, etc: []const u8, name: []const u8, data: []const u8, mode: u32, gid: u32) bool {
    const at = dir orelse AT_FDCWD;
    var path_buf: [4096]u8 = undefined;
    var new_buf: [4096]u8 = undefined;
    const path = u.bufZ(&path_buf, "{s}/{s}", .{ etc, name }) catch return false;
    const new = u.bufZ(&new_buf, "{s}/{s}+", .{ etc, name }) catch return false;
    const fd = u.sys4(.openat, at, @intFromPtr(new.ptr), O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | u.O.CLOEXEC, 0o600);
    if (u.isErr(fd)) {
        u.complain(program, new, fd);
        return false;
    }
    var ok = u.writeAll(fd, data);
    // Its owner where this process may give one (user 0), then its mode,
    // which the mask did not narrow.
    _ = u.sys3(.fchown, fd, 0, gid);
    ok = ok and !u.isErr(u.sys2(.fchmod, fd, mode));
    ok = ok and !u.isErr(u.sys1(.fsync, fd));
    u.close(fd);
    if (!ok) {
        u.print(2, "{s}: {s}: cannot be written\n", .{ program, new });
        _ = u.sys3(.unlinkat, at, @intFromPtr(new.ptr), 0);
        return false;
    }
    const rc = u.sys4(.renameat, at, @intFromPtr(new.ptr), at, @intFromPtr(path.ptr));
    if (u.isErr(rc)) {
        u.complain(program, path, rc);
        _ = u.sys3(.unlinkat, at, @intFromPtr(new.ptr), 0);
        return false;
    }
    return true;
}

/// MyOS's accounts `mine` carried into the tree whose `etc` is given (as
/// for `read`): its own accounts kept, MyOS's added, and root's password
/// MyOS's where the tree's was never set (`pwhash.carry`). False if that
/// could not be done (said).
pub fn carryInto(program: []const u8, gpa: std.mem.Allocator, mine: Files, dir: ?usize, etc: []const u8) bool {
    const theirs = read(gpa, dir, etc) catch {
        u.print(2, "{s}: {s}: the account files cannot be read\n", .{ program, etc });
        return false;
    };
    const merged = pw.carry(gpa, mine, theirs) catch {
        u.print(2, "{s}: no memory for the account files\n", .{program});
        return false;
    };
    return write(program, dir, etc, merged, theirs);
}
