//! Host tests for what a path inside a mount of `/proc` is by its shape,
//! and for the handles of `/proc` and `/sys`, which are their inode
//! numbers too (`src/kernel/procfs_core.zig`).

const std = @import("std");
const core = @import("procfs_core");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

test "the shapes of paths in /proc" {
    try expect(core.parse("/") == .root);
    try expect(core.parse("/self") == .self);
    try expect(core.parse("/self/maps") == .none); // the link is followed before
    try expectEqualStrings("/meminfo", core.parse("/meminfo").top);
    try expectEqualStrings("/sys/kernel/ostype", core.parse("/sys/kernel/ostype").top);

    const dir = core.parse("/42").pid;
    try expectEqual(@as(u64, 42), dir.pid);
    try expect(dir.in == .dir);
    try expectEqualStrings("status", core.parse("/42/status").pid.in.name);
    try expect(core.parse("/42/task").pid.in == .task);
    try expectEqual(@as(u64, 43), core.parse("/42/task/43").pid.in.tid);
    const leaf = core.parse("/42/task/43/comm").pid.in.tid_name;
    try expectEqual(@as(u64, 43), leaf.tid);
    try expectEqualStrings("comm", leaf.name);
    try expect(core.parse("/42/fd").pid.in == .fd);
    try expectEqual(@as(u64, 0), core.parse("/42/fd/0").pid.in.fd_n);
    try expectEqual(@as(u64, 17), core.parse("/42/fd/17").pid.in.fd_n);

    // What cannot be there.
    try expect(core.parse("/42/status/x") == .none);
    try expect(core.parse("/42/task/x") == .none);
    try expect(core.parse("/42/task/43/comm/x") == .none);
    try expect(core.parse("/42/fd/07") == .none);
    try expect(core.parse("/42/fd/x") == .none);
    try expect(core.parse("/42/fd/1/x") == .none);
    try expect(core.parse("relative") == .none);
    // Not an ID: a name of `/proc` itself (none, as the tables say).
    try expectEqualStrings("/042", core.parse("/042").top);
    try expectEqualStrings("/0", core.parse("/0").top);
    try expectEqualStrings("/4194304", core.parse("/4194304").top); // past Linux's PID_MAX_LIMIT
}

test "an ID as a name" {
    try expectEqual(@as(?u64, 1), core.idOf("1"));
    try expectEqual(@as(?u64, core.MAX_ID), core.idOf("4194303"));
    try expectEqual(@as(?u64, null), core.idOf("4194304"));
    try expectEqual(@as(?u64, null), core.idOf("0"));
    try expectEqual(@as(?u64, null), core.idOf("01"));
    try expectEqual(@as(?u64, null), core.idOf(""));
    try expectEqual(@as(?u64, null), core.idOf("-1"));
}

test "a handle says what it is of, and is a small inode number" {
    const h: core.Handle = .{ .kind = .tid_file, .file = 5, .pid = core.MAX_ID, .sub = 1234 };
    const v = h.encode().?;
    try expect(v != 0 and v < 1 << 56);
    const back = core.Handle.decode(v).?;
    try expectEqual(h.kind, back.kind);
    try expectEqual(h.file, back.file);
    try expectEqual(h.pid, back.pid);
    try expectEqual(h.sub, back.sub);
    // Every kind, and the largest values: never 0, below 2^56.
    for (std.enums.values(core.Kind)) |k| {
        const one = (core.Handle{ .kind = k, .file = std.math.maxInt(u7), .pid = core.MAX_ID, .sub = core.MAX_ID }).encode().?;
        try expect(one != 0 and one < 1 << 56);
        try expectEqual(k, core.Handle.decode(one).?.kind);
    }
    // An ID too large is not held; what was never made is not decoded.
    try expectEqual(@as(?u64, null), (core.Handle{ .kind = .pid_dir, .pid = core.MAX_ID + 1 }).encode());
    try expectEqual(@as(?core.Handle, null), core.Handle.decode(0));
    try expectEqual(@as(?core.Handle, null), core.Handle.decode(1 << 56));
    // Two processes' files, two threads', two descriptors': apart.
    const a = (core.Handle{ .kind = .pid_file, .file = 3, .pid = 7 }).encode().?;
    const b = (core.Handle{ .kind = .pid_file, .file = 3, .pid = 8 }).encode().?;
    const c = (core.Handle{ .kind = .pid_dir, .pid = 7 }).encode().?;
    try expect(a != b and a != c);
}

test "a fixed handle holds its file and argument, and tells paths apart" {
    const online = core.fixedHandle(.sys_file, 9, 0, "/sys/devices/system/cpu/online");
    const possible = core.fixedHandle(.sys_file, 9, 0, "/sys/devices/system/cpu/possible");
    try expect(online != possible);
    const cache = core.fixedHandle(.sys_file, 40, 0x35, "/sys/devices/system/cpu/cpu0/cache/index3/size");
    try expect(cache != 0 and cache < 1 << 56);
    const h = core.Handle.decode(cache).?;
    try expectEqual(core.Kind.sys_file, h.kind);
    try expectEqual(@as(u7, 40), h.file);
    try expectEqual(@as(u8, 0x35), @as(u8, @truncate(h.pid)));
    // The same path, the same number, each time.
    try expectEqual(cache, core.fixedHandle(.sys_file, 40, 0x35, "/sys/devices/system/cpu/cpu0/cache/index3/size"));
}

test "a process's directory lists the same names in every process's, each once, environ after cmdline" {
    for (core.pid_entries, 0..) |e, i| {
        for (core.pid_entries[i + 1 ..]) |later| try expect(!std.mem.eql(u8, e.name, later.name));
    }
    const names = [_][]const u8{ "maps", "environ", "exe", "fd", "cwd", "root" };
    for (names) |want| {
        for (core.pid_entries) |e| {
            if (std.mem.eql(u8, e.name, want)) break;
        } else return error.TestUnexpectedResult;
    }
    try expectEqualStrings("cmdline", core.pid_entries[1].name);
    try expectEqualStrings("environ", core.pid_entries[2].name);
    try expect(core.root_entries.len < core.PIDS_COOKIE);
}
