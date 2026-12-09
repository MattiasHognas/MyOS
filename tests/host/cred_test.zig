//! Host tests for credentials (`src/kernel/cred.zig`): every change the
//! `set*id` calls can make, over every state of four IDs taken from a
//! small set and every argument (with -1), with and without the
//! privilege, compared with a model written from the man pages
//! (setuid(2), setreuid(2), setresuid(2), setfsuid(2), credentials(7))
//! and with a table of cases written out by hand; that no unprivileged
//! call reaches an ID it did not hold; why they are each thread's (a
//! call made again on its own result, as glibc's and musl's calls on
//! every thread would make it on one shared set, is not the same); and
//! who may signal whom, `chown`'s rule, the capabilities, the groups and
//! `execve`'s change.

const std = @import("std");
const c = @import("cred");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const N = c.NONE;
const R = c.REAL;
const E = c.EFFECTIVE;
const S = c.SAVED;
const F = c.FS;

/// The IDs the states and arguments are made of: user 0 and two others.
const IDS = [_]u32{ 0, 1, 2 };
/// Arguments: those and -1.
const ARGS = [_]u32{ 0, 1, 2, N };

/// Every state of four IDs from `IDS` (81).
fn allStates() [81]c.Ids {
    var out: [81]c.Ids = undefined;
    var i: usize = 0;
    for (IDS) |a| for (IDS) |b| for (IDS) |d| for (IDS) |e| {
        out[i] = .{ a, b, d, e };
        i += 1;
    };
    return out;
}

// --- The model, from the man pages' words.

const Result = c.Error!c.Ids;

/// setuid(2): "If the calling process is privileged ..., the real UID
/// and saved set-user-ID are also set"; else "EPERM: the user is not
/// privileged and uid does not match the real UID or saved set-user-ID";
/// "EINVAL: the user ID specified in uid is not valid". setfsuid(2): the
/// filesystem ID follows the effective one when that is set.
fn modelSet(old: c.Ids, priv: bool, id: u32) Result {
    if (id == N) return error.Invalid;
    var new = old;
    if (priv) {
        new[R] = id;
        new[S] = id;
    } else if (!(id == old[R] or id == old[S])) return error.NotPermitted;
    new[E] = id;
    new[F] = id;
    return new;
}

/// setreuid(2): "Unprivileged processes may only set the effective user
/// ID to the real user ID, the effective user ID, or the saved
/// set-user-ID. Unprivileged users may only set the real user ID to the
/// real user ID or the effective user ID. If the real user ID is set
/// (i.e., ruid is not -1) or the effective user ID is set to a value not
/// equal to the previous real user ID, the saved set-user-ID will be set
/// to the new effective user ID."
fn modelRe(old: c.Ids, priv: bool, r: u32, e: u32) Result {
    if (!priv) {
        if (r != N and !(r == old[R] or r == old[E])) return error.NotPermitted;
        if (e != N and !(e == old[R] or e == old[E] or e == old[S])) return error.NotPermitted;
    }
    var new = old;
    if (r != N) new[R] = r;
    if (e != N) new[E] = e;
    if (r != N or (e != N and e != old[R])) new[S] = new[E];
    new[F] = new[E];
    return new;
}

/// setresuid(2): "An unprivileged process may change its real UID,
/// effective UID, and saved set-user-ID, each to one of: the current
/// real UID, the current effective UID, or the current saved
/// set-user-ID. A privileged process ... may set [them] to arbitrary
/// values. If one of the arguments equals -1, the corresponding value is
/// not changed. Regardless of what changes are made ..., the file system
/// UID is always set to the same value as the (possibly new) effective
/// UID." Linux since 6.? returns before changing anything (the
/// filesystem ID too) when the call asks for nothing new.
fn modelRes(old: c.Ids, priv: bool, args: [3]u32) Result {
    var nothing_new = true;
    for (args, 0..) |a, k| {
        if (a == N) continue;
        if (a != old[k] or (k == E and a != old[F])) nothing_new = false;
    }
    if (nothing_new) return old;
    if (!priv) for (args) |a| {
        if (a != N and !(a == old[R] or a == old[E] or a == old[S])) return error.NotPermitted;
    };
    var new = old;
    for (args, 0..) |a, k| if (a != N) {
        new[k] = a;
    };
    new[F] = new[E];
    return new;
}

/// setfsuid(2): "setfsuid() will succeed only if the caller is the
/// superuser or if fsuid matches either the caller's real user ID,
/// effective user ID, saved set-user-ID, or current filesystem user ID."
/// It never fails: the old one is returned either way.
fn modelFs(old: c.Ids, priv: bool, id: u32) c.Ids {
    if (id == N) return old;
    if (priv or id == old[R] or id == old[E] or id == old[S] or id == old[F]) {
        var new = old;
        new[F] = id;
        return new;
    }
    return old;
}

fn same(a: Result, b: Result) bool {
    const x = a catch |e| return if (b) |_| false else |f| e == f;
    const y = b catch return false;
    return std.mem.eql(u32, &x, &y);
}

test "every set*id change is the man pages' (exhaustive over small IDs)" {
    const states = allStates();
    var cases: usize = 0;
    for (states) |old| for ([_]bool{ false, true }) |priv| {
        for (ARGS) |a| {
            try expect(same(c.set(old, priv, a), modelSet(old, priv, a)));
            try expect(std.mem.eql(u32, &c.setFs(old, priv, a), &modelFs(old, priv, a)));
            for (ARGS) |b| {
                try expect(same(c.setRe(old, priv, a, b), modelRe(old, priv, a, b)));
                for (ARGS) |d| {
                    try expect(same(c.setRes(old, priv, a, b, d), modelRes(old, priv, .{ a, b, d })));
                    cases += 1;
                }
            }
        }
    };
    try expectEqual(81 * 2 * 64, cases);
}

/// Every ID of `ids` was in `before`.
fn within(ids: c.Ids, before: c.Ids) bool {
    for (ids) |id| if (std.mem.indexOfScalar(u32, &before, id) == null) return false;
    return true;
}

test "no unprivileged call reaches an ID it did not hold" {
    const states = allStates();
    // Beyond IDS, so that a new ID would show.
    const wide = [_]u32{ 0, 1, 2, 3, N };
    for (states) |old| {
        for (wide) |a| {
            if (c.set(old, false, a)) |new| try expect(within(new, old)) else |_| {}
            try expect(within(c.setFs(old, false, a), old));
            for (wide) |b| {
                if (c.setRe(old, false, a, b)) |new| try expect(within(new, old)) else |_| {}
                for (wide) |d| {
                    if (c.setRes(old, false, a, b, d)) |new| try expect(within(new, old)) else |_| {}
                }
            }
        }
    }
}

test "why credentials are each thread's: a call made again on its own result" {
    // glibc and musl make a set*id call on every thread in turn. With one
    // set of credentials for the whole process, the threads after the
    // first would make it on what the first made, under the privilege
    // that gave. A set-user-ID program run by user 1 that put its
    // effective user back to 0 with `setuid(0)` keeps the real user 1 on
    // Linux; made again it would take the real and saved users to 0 too.
    const old: c.Ids = .{ 1, 1, 0, 1 };
    const once = try c.set(old, false, 0);
    try expect(std.mem.eql(u32, &once, &.{ 1, 0, 0, 0 }));
    const twice = try c.set(once, once[E] == 0, 0);
    try expect(!std.mem.eql(u32, &once, &twice));
    // Each thread's own: every thread makes it on its own, as on Linux,
    // and every one gets the same.
    try expect(std.mem.eql(u32, &(try c.set(old, false, 0)), &once));
}

/// A case written out: state before, call, privileged, what it gives.
const Call = union(enum) { set: u32, re: [2]u32, res: [3]u32, fs: u32 };
const Case = struct { old: c.Ids, call: Call, priv: bool, want: Result };

fn run(k: Case) Result {
    return switch (k.call) {
        .set => |id| c.set(k.old, k.priv, id),
        .re => |a| c.setRe(k.old, k.priv, a[0], a[1]),
        .res => |a| c.setRes(k.old, k.priv, a[0], a[1], a[2]),
        .fs => |id| c.setFs(k.old, k.priv, id),
    };
}

test "a table of cases, written out" {
    const root: c.Ids = .{ 0, 0, 0, 0 };
    const cases = [_]Case{
        // A server dropping user 0 for good.
        .{ .old = root, .call = .{ .set = 1000 }, .priv = true, .want = .{ 1000, 1000, 1000, 1000 } },
        .{ .old = .{ 1000, 1000, 1000, 1000 }, .call = .{ .set = 0 }, .priv = false, .want = error.NotPermitted },
        // A set-user-ID program (real 1000, effective and saved 0)
        // dropping for a while and coming back.
        .{ .old = .{ 1000, 0, 0, 0 }, .call = .{ .re = .{ N, 1000 } }, .priv = true, .want = .{ 1000, 1000, 0, 1000 } },
        .{ .old = .{ 1000, 1000, 0, 1000 }, .call = .{ .set = 0 }, .priv = false, .want = .{ 1000, 0, 0, 0 } },
        // `seteuid` as glibc makes it: setresuid(-1, e, -1).
        .{ .old = .{ 1000, 0, 0, 0 }, .call = .{ .res = .{ N, 1000, N } }, .priv = true, .want = .{ 1000, 1000, 0, 1000 } },
        .{ .old = .{ 1000, 1000, 0, 1000 }, .call = .{ .res = .{ N, 0, N } }, .priv = false, .want = .{ 1000, 0, 0, 0 } },
        // An ID held by nobody: refused without the privilege.
        .{ .old = .{ 1000, 1000, 1000, 1000 }, .call = .{ .res = .{ 2000, N, N } }, .priv = false, .want = error.NotPermitted },
        .{ .old = .{ 1000, 1000, 1000, 1000 }, .call = .{ .re = .{ N, 2000 } }, .priv = false, .want = error.NotPermitted },
        // setreuid: the real one only to the real or effective one, never
        // the saved one.
        .{ .old = .{ 1, 2, 0, 2 }, .call = .{ .re = .{ 0, N } }, .priv = false, .want = error.NotPermitted },
        .{ .old = .{ 1, 2, 0, 2 }, .call = .{ .re = .{ N, 0 } }, .priv = false, .want = .{ 1, 0, 0, 0 } },
        .{ .old = .{ 1, 2, 0, 2 }, .call = .{ .re = .{ 2, 1 } }, .priv = false, .want = .{ 2, 1, 1, 1 } },
        // setreuid(-1, the real one): the saved one stays.
        .{ .old = .{ 1, 2, 0, 2 }, .call = .{ .re = .{ N, 1 } }, .priv = false, .want = .{ 1, 1, 0, 1 } },
        // setuid -1: EINVAL, even for the privileged.
        .{ .old = root, .call = .{ .set = N }, .priv = true, .want = error.Invalid },
        // setresuid(-1, -1, -1): nothing at all, the filesystem ID too.
        .{ .old = .{ 0, 0, 0, 5 }, .call = .{ .res = .{ N, N, N } }, .priv = false, .want = .{ 0, 0, 0, 5 } },
        .{ .old = .{ 0, 0, 0, 5 }, .call = .{ .res = .{ 0, 0, N } }, .priv = true, .want = .{ 0, 0, 0, 0 } },
        // setfsuid: to a held ID, or anything privileged; else nothing.
        .{ .old = .{ 1000, 1000, 1000, 1000 }, .call = .{ .fs = 0 }, .priv = false, .want = .{ 1000, 1000, 1000, 1000 } },
        .{ .old = .{ 1000, 1000, 0, 1000 }, .call = .{ .fs = 0 }, .priv = false, .want = .{ 1000, 1000, 0, 0 } },
        .{ .old = root, .call = .{ .fs = 1000 }, .priv = true, .want = .{ 0, 0, 0, 1000 } },
        .{ .old = .{ 0, 0, 0, 1000 }, .call = .{ .fs = N }, .priv = true, .want = .{ 0, 0, 0, 1000 } },
        // The filesystem ID follows every change of the effective one.
        .{ .old = .{ 0, 0, 0, 1000 }, .call = .{ .set = 0 }, .priv = true, .want = root },
        .{ .old = .{ 0, 0, 0, 1000 }, .call = .{ .re = .{ N, N } }, .priv = true, .want = root },
    };
    for (cases) |k| try expect(same(run(k), k.want));
}

test "the capabilities follow the effective and filesystem users" {
    const root: c.Cred = .{};
    try expect(c.capable(&root, .setuid) and c.capable(&root, .chown) and c.capable(&root, .kill));
    // Filesystem user not 0: the files' capabilities are gone, the others stay.
    const fs_dropped: c.Cred = .{ .uid = .{ 0, 0, 0, 1000 } };
    try expect(c.capable(&fs_dropped, .setuid) and c.capable(&fs_dropped, .kill));
    try expect(!c.capable(&fs_dropped, .chown) and !c.capable(&fs_dropped, .dac_override) and !c.capable(&fs_dropped, .fowner));
    // Effective user not 0, filesystem 0 (setfsuid(0) with a saved 0):
    // the files' capabilities only.
    const fs_root: c.Cred = .{ .uid = .{ 1000, 1000, 0, 0 } };
    try expect(c.capable(&fs_root, .chown) and !c.capable(&fs_root, .setuid) and !c.capable(&fs_root, .kill));
    const user: c.Cred = .{ .uid = .{ 1000, 1000, 1000, 1000 } };
    for (std.enums.values(c.Cap)) |cap| try expect(!c.capable(&user, cap));
    // A group of 0 gives nothing.
    const group_root: c.Cred = .{ .uid = .{ 1, 1, 1, 1 }, .gid = .{ 0, 0, 0, 0 } };
    try expect(!c.capable(&group_root, .setgid) and !c.capable(&group_root, .chown));
}

/// kill(2): "For a process to have permission to send a signal, it must
/// either be privileged (CAP_KILL), or the real or effective user ID of
/// the sending process must equal the real or saved set-user-ID of the
/// target process."
fn modelSignal(s: c.Ids, t: c.Ids) bool {
    if (s[E] == 0) return true;
    for ([_]u32{ s[R], s[E] }) |a| for ([_]u32{ t[R], t[S] }) |b| {
        if (a == b) return true;
    };
    return false;
}

test "who may signal whom is kill(2)'s rule (exhaustive)" {
    const states = allStates();
    for (states) |s| for (states) |t| {
        const sender: c.Cred = .{ .uid = s };
        const target: c.Cred = .{ .uid = t };
        try expectEqual(modelSignal(s, t), c.maySignal(&sender, &target));
    };
    // A set-user-ID program its caller started (real user the caller's)
    // stays the caller's to stop; a target's effective and filesystem
    // users do not count.
    const user: c.Cred = .{ .uid = .{ 1000, 1000, 1000, 1000 } };
    try expect(c.maySignal(&user, &.{ .uid = .{ 1000, 0, 0, 0 } }));
    try expect(!c.maySignal(&user, &.{ .uid = .{ 0, 1000, 0, 1000 } }));
    try expect(!c.maySignal(&user, &.{ .uid = .{ 0, 0, 0, 1000 } }));
    // The sender's saved and filesystem users do not count either.
    try expect(!c.maySignal(&.{ .uid = .{ 1000, 1000, 0, 0 } }, &.{ .uid = .{ 0, 0, 0, 0 } }));
    // Its real one does: a set-user-ID program may signal its caller's.
    try expect(c.maySignal(&.{ .uid = .{ 1000, 0, 0, 0 } }, &user));
}

test "chown: the owner within its groups, CAP_CHOWN anything" {
    const user: c.Cred = .{ .uid = .{ 1000, 1000, 1000, 1000 }, .gid = .{ 100, 100, 100, 100 } };
    const groups = [_]u32{ 10, 20 };
    const own: [2]u32 = .{ 1000, 100 };
    // Nothing asked: nothing to refuse, owner or not.
    try expectEqual([2]?u32{ null, null }, try c.chown(&user, &groups, .{ 0, 0 }, N, N));
    // The owner keeps the user and moves the group to one of its own.
    try expectEqual([2]?u32{ 1000, 20 }, try c.chown(&user, &groups, own, 1000, 20));
    try expectEqual([2]?u32{ null, 100 }, try c.chown(&user, &groups, own, N, 100));
    try expect(c.chown(&user, &groups, own, N, 30) == error.NotPermitted);
    try expect(c.chown(&user, &groups, own, 0, N) == error.NotPermitted);
    // Not the owner: not even the user it has already.
    try expect(c.chown(&user, &groups, .{ 0, 100 }, 0, N) == error.NotPermitted);
    try expect(c.chown(&user, &groups, .{ 0, 100 }, N, 100) == error.NotPermitted);
    // The group it is in now, though not a supplementary one.
    try expectEqual([2]?u32{ null, 7 }, try c.chown(&user, &groups, .{ 1000, 7 }, N, 7));
    // The filesystem IDs decide, not the effective ones.
    const fs_other: c.Cred = .{ .uid = .{ 1000, 1000, 1000, 2000 }, .gid = .{ 100, 100, 100, 200 } };
    try expect(c.chown(&fs_other, &.{}, own, N, 100) == error.NotPermitted);
    try expectEqual([2]?u32{ null, 200 }, try c.chown(&fs_other, &.{}, .{ 2000, 1 }, N, 200));
    // User 0 gives anything away, unless its filesystem user is not 0.
    const root: c.Cred = .{};
    try expectEqual([2]?u32{ 5, 6 }, try c.chown(&root, &.{}, own, 5, 6));
    try expect(c.chown(&.{ .uid = .{ 0, 0, 0, 1000 } }, &.{}, .{ 1, 1 }, 5, N) == error.NotPermitted);
}

test "groups: sorted, at most NGROUPS_MAX, no -1, found" {
    const a = std.testing.allocator;
    const list = try a.dupe(u32, &.{ 30, 10, 20, 10 });
    const g = try c.Groups.make(a, list);
    try expect(std.mem.eql(u32, g.ids, &.{ 10, 10, 20, 30 }));
    try expect(c.inList(g.ids, 10) and c.inList(g.ids, 30) and !c.inList(g.ids, 15) and !c.inList(g.ids, 0) and !c.inList(g.ids, 31));
    g.retain();
    g.release(a);
    g.release(a); // the last: freed (the allocator would report a leak)
    try expect(c.check(&.{ 1, N }) == error.Invalid);
    const too_many = try a.alloc(u32, c.NGROUPS_MAX + 1);
    defer a.free(too_many);
    @memset(too_many, 7);
    try expect(c.check(too_many) == error.Invalid);
    try c.check(too_many[0..c.NGROUPS_MAX]);
    try expect(!c.inList(&.{}, 0));
    const user: c.Cred = .{ .gid = .{ 1, 2, 3, 4 } };
    try expect(c.inGroup(&user, &.{ 8, 9 }, 4) and c.inGroup(&user, &.{ 8, 9 }, 9) and !c.inGroup(&user, &.{ 8, 9 }, 2));
}

test "execve: saved and filesystem IDs become the effective ones; secure and dumpable" {
    const before: c.Cred = .{ .uid = .{ 1000, 1000, 0, 0 }, .gid = .{ 100, 100, 0, 7 } };
    const after = c.afterExec(before);
    try expect(std.mem.eql(u32, &after.uid, &.{ 1000, 1000, 1000, 1000 }) and std.mem.eql(u32, &after.gid, &.{ 100, 100, 100, 100 }));
    try expect(!c.secureExec(&after) and c.dumpableAfterExec(&before));
    const elevated: c.Cred = .{ .uid = .{ 1000, 0, 0, 0 } };
    try expect(c.secureExec(&elevated) and !c.dumpableAfterExec(&elevated));
    try expect(c.secureExec(&.{ .gid = .{ 1, 0, 0, 0 } }));
    // Identity changes that make a process not dumpable.
    try expect(c.identityChanged(&.{}, &.{ .uid = .{ 0, 0, 0, 1 } }));
    try expect(c.identityChanged(&.{}, &.{ .gid = .{ 0, 1, 1, 1 } }));
    try expect(!c.identityChanged(&.{}, &.{ .uid = .{ 1, 0, 1, 0 } }));
}
