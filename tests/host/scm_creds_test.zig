//! Host tests for who a sender may say it is in `SCM_CREDENTIALS`
//! (`src/kernel/scm_creds.zig`): cases written out by hand from Linux's
//! `scm_check_creds`, and every state of three users and three groups
//! from a small set, with every privilege, against a model.

const std = @import("std");
const s = @import("scm_creds");
const expect = std.testing.expect;
const expectError = std.testing.expectError;

const N = s.NONE;

fn sender(uid: [3]u32, gid: [3]u32, privileged: bool) s.Sender {
    return .{
        .pid = 40,
        .uid = .{ uid[0], uid[1], uid[2], 77 },
        .gid = .{ gid[0], gid[1], gid[2], 77 },
        .sys_admin = privileged,
        .setuid = privileged,
        .setgid = privileged,
    };
}

test "scm_creds: a sender says its own, by hand" {
    const user = sender(.{ 1000, 2000, 3000 }, .{ 200, 300, 400 }, false);
    // Its own process, any of its real, effective and saved IDs.
    try expect(!try s.check(&user, .{ .pid = 40, .uid = 1000, .gid = 200 }));
    try expect(!try s.check(&user, .{ .pid = 40, .uid = 2000, .gid = 400 }));
    try expect(!try s.check(&user, .{ .pid = 40, .uid = 3000, .gid = 300 }));
    // Not its filesystem ID, not another's.
    try expectError(error.NotPermitted, s.check(&user, .{ .pid = 40, .uid = 77, .gid = 200 }));
    try expectError(error.NotPermitted, s.check(&user, .{ .pid = 40, .uid = 1000, .gid = 77 }));
    try expectError(error.NotPermitted, s.check(&user, .{ .pid = 40, .uid = 0, .gid = 200 }));
    try expectError(error.NotPermitted, s.check(&user, .{ .pid = 41, .uid = 1000, .gid = 200 }));
    try expectError(error.NotPermitted, s.check(&user, .{ .pid = 0, .uid = 1000, .gid = 200 }));
    try expectError(error.NotPermitted, s.check(&user, .{ .pid = -40, .uid = 1000, .gid = 200 }));
    // -1 is no user, said before the rest.
    try expectError(error.Invalid, s.check(&user, .{ .pid = 41, .uid = N, .gid = 200 }));
    try expectError(error.Invalid, s.check(&user, .{ .pid = 40, .uid = 1000, .gid = N }));
    // With the privileges anything, another's process to be looked for.
    const root = sender(.{ 0, 0, 0 }, .{ 0, 0, 0 }, true);
    try expect(try s.check(&root, .{ .pid = 41, .uid = 1234, .gid = 5678 }));
    try expect(try s.check(&root, .{ .pid = 0, .uid = 1, .gid = 1 }));
    try expect(!try s.check(&root, .{ .pid = 40, .uid = 1, .gid = 1 }));
    try expectError(error.Invalid, s.check(&root, .{ .pid = 40, .uid = N, .gid = 0 }));
}

test "scm_creds: each privilege alone" {
    var one = sender(.{ 1, 1, 1 }, .{ 1, 1, 1 }, false);
    one.setuid = true;
    try expect(!try s.check(&one, .{ .pid = 40, .uid = 9, .gid = 1 }));
    try expectError(error.NotPermitted, s.check(&one, .{ .pid = 40, .uid = 9, .gid = 9 }));
    try expectError(error.NotPermitted, s.check(&one, .{ .pid = 41, .uid = 9, .gid = 1 }));
    one = sender(.{ 1, 1, 1 }, .{ 1, 1, 1 }, false);
    one.setgid = true;
    try expect(!try s.check(&one, .{ .pid = 40, .uid = 1, .gid = 9 }));
    try expectError(error.NotPermitted, s.check(&one, .{ .pid = 40, .uid = 9, .gid = 9 }));
    one = sender(.{ 1, 1, 1 }, .{ 1, 1, 1 }, false);
    one.sys_admin = true;
    try expect(try s.check(&one, .{ .pid = 41, .uid = 1, .gid = 1 }));
    try expectError(error.NotPermitted, s.check(&one, .{ .pid = 41, .uid = 9, .gid = 1 }));
}

/// The rule, written again from `scm_check_creds`.
fn model(snd: *const s.Sender, said: s.Said) ?bool {
    if (said.uid == N or said.gid == N) return null;
    const pid_ok = said.pid == @as(i32, @intCast(snd.pid)) or snd.sys_admin;
    const uid_ok = std.mem.indexOfScalar(u32, snd.uid[0..3], said.uid) != null or snd.setuid;
    const gid_ok = std.mem.indexOfScalar(u32, snd.gid[0..3], said.gid) != null or snd.setgid;
    return pid_ok and uid_ok and gid_ok;
}

test "scm_creds: every small state against the model" {
    const ids = [_]u32{ 0, 1, 2 };
    const said_ids = [_]u32{ 0, 1, 2, 3, N };
    var checked: usize = 0;
    for (ids) |r| for (ids) |e| for (ids) |sv| for (0..8) |privs| {
        var snd = sender(.{ r, e, sv }, .{ sv, r, e }, false);
        snd.sys_admin = privs & 1 != 0;
        snd.setuid = privs & 2 != 0;
        snd.setgid = privs & 4 != 0;
        for ([_]i32{ 40, 41, 0 }) |pid| for (said_ids) |u| for (said_ids) |g| {
            const said: s.Said = .{ .pid = pid, .uid = u, .gid = g };
            const want = model(&snd, said);
            if (s.check(&snd, said)) |other| {
                try expect(want == true);
                try expect(other == (pid != 40));
            } else |e2| switch (e2) {
                error.Invalid => try expect(want == null),
                error.NotPermitted => try expect(want == false),
            }
            checked += 1;
        };
    };
    try expect(checked == 27 * 8 * 3 * 25);
}
