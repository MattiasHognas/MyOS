//! The machine's names that `uname` says and `sethostname` and
//! `setdomainname` set (Linux's UTS names, one set for the machine: there
//! are no UTS namespaces). `/proc/sys/kernel/hostname` and `domainname`
//! read them too.

const std = @import("std");
const SpinLock = @import("sync/spinlock.zig").SpinLock;

/// The longest name (`__NEW_UTS_LEN`); each is kept with its NUL.
pub const MAX = 64;

pub const Which = enum { host, domain };

const Name = struct { bytes: [MAX]u8 = @splat(0), len: u8 = 0 };

var lock: SpinLock = .{};
var host: Name = init("myos");
var domain: Name = .{};

fn init(comptime s: []const u8) Name {
    var n: Name = .{ .len = s.len };
    @memcpy(n.bytes[0..s.len], s);
    return n;
}

fn of(which: Which) *Name {
    return switch (which) {
        .host => &host,
        .domain => &domain,
    };
}

/// Copy the name `which` into `out` (`MAX` bytes or more) and return its
/// length.
pub fn get(which: Which, out: []u8) usize {
    const held = lock.acquire();
    defer lock.release(held);
    const n = of(which);
    @memcpy(out[0..n.len], n.bytes[0..n.len]);
    return n.len;
}

/// Make `name` (at most `MAX` bytes; the caller checked) the name `which`.
pub fn set(which: Which, name: []const u8) void {
    std.debug.assert(name.len <= MAX);
    const held = lock.acquire();
    defer lock.release(held);
    const n = of(which);
    n.* = .{};
    @memcpy(n.bytes[0..name.len], name);
    n.len = @intCast(name.len);
}
