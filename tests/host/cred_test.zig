//! Host tests for credentials (`src/kernel/cred.zig`): every change the
//! `set*id` calls can make, over every state of four IDs taken from a
//! small set and every argument (with -1), with and without the
//! privilege, compared with a model written from the man pages
//! (setuid(2), setreuid(2), setresuid(2), setfsuid(2), credentials(7))
//! and with a table of cases written out by hand; that no unprivileged
//! call reaches an ID it did not hold; why they are each thread's (a
//! call made again on its own result, as glibc's and musl's calls on
//! every thread would make it on one shared set, is not the same); and
//! who may signal whom, `chown`'s rule, the groups and `execve`'s change.
//! The capabilities against models written from capabilities(7),
//! capset(2) and prctl(2): what the `set*id` calls and `execve` do to the
//! five sets over every state of them on a few capabilities (with the
//! secure bits and `no_new_privs`), `capset`, `PR_CAP_AMBIENT`,
//! `PR_SET_SECUREBITS`, `PR_SET_KEEPCAPS` and `PR_CAPBSET_DROP`; and what
//! Debian's `ping` and `setpriv` do with them, step by step.

const std = @import("std");
const c = @import("cred");
const ramfs = @import("ramfs");
const vfs = @import("vfs");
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

// The model, from the man pages' words.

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

// Capabilities: capabilities(7), capset(2), prctl(2).

const ALL = c.ALL_CAPS;
const SB = c.SECURE;

/// The credentials Linux leaves a thread of user 0 that took the users
/// `uid` (by `setresuid`, then `setfsuid`), with the groups `gid`.
fn who(uid: c.Ids, gid: c.Ids) c.Cred {
    const root: c.Cred = .{};
    var x = c.withUids(&root, .{ uid[R], uid[E], uid[S], uid[E] });
    x = c.withFsuid(&x, uid[F]);
    x.gid = gid;
    return x;
}

/// A user's credentials: all four IDs `u`, all four groups `g`.
fn user(u: u32, g: u32) c.Cred {
    return who(.{ u, u, u, u }, .{ g, g, g, g });
}

/// The low bits of `n` spread over the capabilities of `caps`.
fn spread(n: usize, caps: []const c.Cap) c.Caps {
    var out: c.Caps = 0;
    for (caps, 0..) |cap, k| {
        if ((n >> @intCast(k)) & 1 != 0) out |= c.bit(cap);
    }
    return out;
}

/// Every state of the five sets a thread can have over `caps`: the
/// effective set within the permitted one, the ambient within the
/// permitted and the inheritable ones (capabilities(7), "Ambient"), and
/// the bounding set whole or, with `bounding`, with some of `caps` out.
fn capStates(a: std.mem.Allocator, caps: []const c.Cap, bounding: bool) !std.ArrayList(c.Cred) {
    var out: std.ArrayList(c.Cred) = .empty;
    errdefer out.deinit(a);
    const n = @as(usize, 1) << @intCast(caps.len);
    for (0..n) |p| for (0..n) |e| for (0..n) |i| for (0..n) |amb| for (0..(if (bounding) n else 1)) |b| {
        if (e & ~p != 0 or amb & ~(p & i) != 0) continue;
        try out.append(a, .{
            .permitted = spread(p, caps),
            .effective = spread(e, caps),
            .inheritable = spread(i, caps),
            .ambient = spread(amb, caps),
            .bounding = ALL & ~spread(b, caps),
        });
    };
    return out;
}

/// The files' capabilities, as capabilities(7) names them under "Effect
/// of user ID changes on capabilities".
fn fileCaps() c.Caps {
    var out: c.Caps = 0;
    for ([_]c.Cap{ .chown, .dac_override, .dac_read_search, .fowner, .fsetid, .linux_immutable, .mac_override, .mknod }) |cap| out |= c.bit(cap);
    return out;
}

/// capabilities(7), "Effect of user ID changes on capabilities", for a
/// `set*id` call on `old`, the privilege `CAP_SETUID` in its effective
/// set (setuid(2)):
/// 1. "If one or more of the real, effective, or saved set user IDs was
///    previously 0, and as a result of the UID changes all of these IDs
///    have a nonzero value, then all capabilities are cleared from the
///    permitted, effective, and ambient capability sets." Not the
///    permitted set with SECBIT_KEEP_CAPS ("allows a thread that has one
///    or more 0 UIDs to retain capabilities in its permitted set"; Linux
///    keeps the effective one too then, `cap_emulate_setxuid`).
/// 2. "If the effective user ID is changed from 0 to nonzero, then all
///    capabilities are cleared from the effective set."
/// 3. "If the effective user ID is changed from nonzero to 0, then the
///    permitted set is copied to the effective set."
/// 4. "If the filesystem user ID is changed from 0 to nonzero (see
///    setfsuid(2)), then the following capabilities are cleared from the
///    effective set: [the files']. If the filesystem UID is changed from
///    nonzero to 0, then any of these capabilities that are enabled in
///    the permitted set are enabled in the effective set." By
///    `setfsuid`: the filesystem ID the other calls set with the
///    effective one changes nothing more (`cap_task_fix_setuid`).
/// SECBIT_NO_SETUID_FIXUP "stops the kernel from adjusting the process's
/// permitted, effective, and ambient capability sets". Null for a call
/// refused.
fn modelSetid(old: c.Cred, call: Call) ?c.Cred {
    const priv = old.effective & c.bit(.setuid) != 0;
    const ids = switch (call) {
        .set => |id| modelSet(old.uid, priv, id),
        .re => |a| modelRe(old.uid, priv, a[0], a[1]),
        .res => |a| modelRes(old.uid, priv, a),
        .fs => |id| @as(Result, modelFs(old.uid, priv, id)),
    } catch return null;
    var new = old;
    new.uid = ids;
    if (old.securebits & SB.NO_SETUID_FIXUP != 0) return new;
    const o = old.uid;
    if (call == .fs) {
        if (o[F] == 0 and ids[F] != 0) new.effective &= ~fileCaps();
        if (o[F] != 0 and ids[F] == 0) new.effective |= new.permitted & fileCaps();
        return new;
    }
    if ((o[R] == 0 or o[E] == 0 or o[S] == 0) and ids[R] != 0 and ids[E] != 0 and ids[S] != 0) {
        if (old.securebits & SB.KEEP_CAPS == 0) {
            new.permitted = 0;
            new.effective = 0;
        }
        new.ambient = 0;
    }
    if (o[E] == 0 and ids[E] != 0) new.effective = 0;
    if (o[E] != 0 and ids[E] == 0) new.effective = new.permitted;
    return new;
}

/// What the kernel does for the call (`syscall.zig`'s `sysSetid` and
/// `sysSetfs`): the IDs by `set`, `setRe`, `setRes` or `setFs` under
/// `CAP_SETUID`, the capabilities by `withUids` or `withFsuid`.
fn kernelSetid(old: c.Cred, call: Call) ?c.Cred {
    const priv = c.capable(&old, .setuid);
    switch (call) {
        .fs => |id| {
            const ids = c.setFs(old.uid, priv, id);
            return if (ids[F] == old.uid[F]) old else c.withFsuid(&old, ids[F]);
        },
        else => {
            const ids = run(.{ .old = old.uid, .call = call, .priv = priv, .want = old.uid }) catch return null;
            return c.withUids(&old, ids);
        },
    }
}

fn sameCred(a: ?c.Cred, b: ?c.Cred) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.meta.eql(a.?, b.?);
}

test "every set*id call changes the capabilities as capabilities(7) says (exhaustive)" {
    const a = std.testing.allocator;
    // CAP_SETUID decides the calls; CAP_CHOWN is one of the files'.
    var caps = try capStates(a, &.{ .setuid, .chown }, false);
    defer caps.deinit(a);
    try expectEqual(64, caps.items.len);
    const states = allStates();
    var cases: usize = 0;
    for (states) |ids| for (caps.items) |sets| for ([_]u32{ 0, SB.KEEP_CAPS, SB.NO_SETUID_FIXUP, SB.KEEP_CAPS | SB.NO_SETUID_FIXUP }) |bits| {
        var old = sets;
        old.uid = ids;
        old.securebits = bits;
        for (ARGS) |x| {
            for ([_]Call{ .{ .set = x }, .{ .fs = x } }) |call| {
                try expect(sameCred(kernelSetid(old, call), modelSetid(old, call)));
                cases += 1;
            }
            for (ARGS) |y| {
                try expect(sameCred(kernelSetid(old, .{ .re = .{ x, y } }), modelSetid(old, .{ .re = .{ x, y } })));
                cases += 1;
                for (ARGS) |z| {
                    try expect(sameCred(kernelSetid(old, .{ .res = .{ x, y, z } }), modelSetid(old, .{ .res = .{ x, y, z } })));
                    cases += 1;
                }
            }
        }
    };
    try expectEqual(81 * 64 * 4 * (8 + 16 + 64), cases);
}

test "the capabilities through set*id calls, written out" {
    const root: c.Cred = .{};
    try expect(c.capable(&root, .setuid) and c.capable(&root, .chown) and c.capable(&root, .kill));
    // A server dropping user 0 for good loses every capability.
    const dropped = c.withUids(&root, .{ 1000, 1000, 1000, 1000 });
    try expectEqual(@as(c.Caps, 0), dropped.permitted | dropped.effective);
    for (std.enums.values(c.Cap)) |cap| try expect(!c.capable(&dropped, cap));
    // With PR_SET_KEEPCAPS it keeps the permitted set, not the effective,
    try expect(c.setKeepcaps(&root, 2) == error.Invalid);
    const keep = try c.setKeepcaps(&root, 1);
    const kept = c.withUids(&keep, .{ 1000, 1000, 1000, 1000 });
    try expect(kept.permitted == ALL and kept.effective == 0);
    // and makes what it needs effective again by capset.
    const again = try c.capset(&kept, c.bit(.net_raw), kept.permitted, 0);
    try expect(c.capable(&again, .net_raw) and !c.capable(&again, .setuid));
    // A saved user 0 keeps the permitted set; the effective one comes
    // back with the effective user.
    const away = c.withUids(&root, .{ 1000, 1000, 0, 1000 });
    try expect(away.permitted == ALL and away.effective == 0);
    try expectEqual(ALL, c.withUids(&away, .{ 1000, 0, 0, 0 }).effective);
    // setfsuid: the files' capabilities only.
    const fs_dropped = c.withFsuid(&root, 1000);
    try expect(c.capable(&fs_dropped, .setuid) and c.capable(&fs_dropped, .kill));
    try expect(!c.capable(&fs_dropped, .chown) and !c.capable(&fs_dropped, .dac_override) and !c.capable(&fs_dropped, .fowner) and !c.capable(&fs_dropped, .mknod));
    const fs_root = who(.{ 1000, 1000, 0, 0 }, .{ 0, 0, 0, 0 });
    try expect(c.capable(&fs_root, .chown) and !c.capable(&fs_root, .setuid) and !c.capable(&fs_root, .kill));
    // The filesystem user set back by setresuid gives nothing back (only
    // setfsuid does), as on Linux.
    const reset = c.withUids(&fs_dropped, .{ 0, 0, 0, 0 });
    try expect(reset.uid[F] == 0 and !c.capable(&reset, .chown));
    // A group of 0 gives nothing.
    const group_root = who(.{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 });
    try expect(!c.capable(&group_root, .setgid) and !c.capable(&group_root, .chown));
    // The ambient set goes with the last user 0, KEEP_CAPS or not.
    var amb = keep;
    amb.inheritable = c.bit(.net_raw);
    amb.ambient = c.bit(.net_raw);
    try expectEqual(@as(c.Caps, 0), c.withUids(&amb, .{ 1, 1, 1, 1 }).ambient);
    // SECBIT_NO_SETUID_FIXUP: nothing changes.
    var fixed = root;
    fixed.securebits = SB.NO_SETUID_FIXUP;
    const unfixed = c.withUids(&fixed, .{ 1, 1, 1, 1 });
    try expect(unfixed.effective == ALL and unfixed.permitted == ALL);
    try expectEqual(ALL, c.withFsuid(&fixed, 1).effective);
}

/// capabilities(7), "Transformation of capabilities during execve()",
/// for a file with no capabilities and no set-user-ID or set-group-ID
/// bit (not "privileged": F(permitted), F(inheritable) and F(effective)
/// empty), with "Capabilities and execution of programs by root": "If
/// the real or effective user ID of the process is 0 (root), then the
/// file inheritable and permitted sets are ignored; instead they are
/// notionally considered to be all ones"; "If the effective user ID of
/// the process is 0 (root) or the file effective bit is in fact enabled,
/// then the file effective bit is notionally defined to be one"; neither
/// with SECBIT_NOROOT:
///     P'(ambient)     = P(ambient)
///     P'(permitted)   = (P(inheritable) & F(inheritable)) |
///                       (F(permitted) & P(bounding)) | P'(ambient)
///     P'(effective)   = F(effective) ? P'(permitted) : P'(ambient)
///     P'(inheritable) = P(inheritable); P'(bounding) = P(bounding)
/// With no_new_privs (prctl(2): "execve(2) promises not to grant
/// privileges to do anything that could not have been done without the
/// execve(2) call") the permitted set stays within the old one, and when
/// it would have grown the effective user and group are the real ones
/// (Linux's `cap_bprm_creds_from_file`). The saved and filesystem IDs
/// become the effective ones (execve(2)); SECBIT_KEEP_CAPS "is always
/// cleared on an execve(2)". Secure (getauxval(3), AT_SECURE) when the
/// real and effective user or group differ, or when a real user other
/// than 0 runs it with the file effective bit notionally one (Linux's
/// "!__is_real(root_uid, new) && effective": with no_new_privs the
/// effective user may be the real one by then). (The caller is in its
/// effective group here: see the case written out below.)
fn modelExec(old: c.Cred) c.Exec {
    return modelExecFile(old, &.{ 0, 1, 2 }, .{});
}

/// `modelExec` for a program file that may have the set-user-ID and
/// set-group-ID bits, by execve(2): "If the set-user-ID bit is set on
/// the program file referred to by pathname, then the effective user ID
/// of the calling process is changed to that of the owner of the program
/// file. Similarly, if the set-group-ID bit is set on the program file,
/// then the effective group ID of the calling process is set to the group
/// of the program file. The aforementioned transformations of the
/// effective IDs are not performed (i.e., the set-user-ID and
/// set-group-ID bits are ignored) if ... the no_new_privs attribute is
/// set ... [or] the underlying filesystem is mounted nosuid"; inode(7):
/// "For a file that does not have the group execution bit (S_IXGRP) set,
/// the set-group-ID bit indicates mandatory file/record locking" (and so
/// does not change the group). capabilities(7), "Set-user-ID-root
/// programs": "If ... the effective user ID of the process is 0 (root)
/// ..., then the file effective bit is notionally defined to be one",
/// the effective user being the file's owner by then; "Ambient
/// capability set": "Executing a program that changes UID or GID due to
/// the set-user-ID or set-group-ID bits ... will clear the ambient set",
/// where Linux's code (`cap_bprm_creds_from_file`, `in_group_p`) counts
/// a group as changed when the caller is not in it (its filesystem group
/// or a supplementary one, `groups`): a set-group-ID program of a group
/// the caller is in clears nothing. Secure, by getauxval(3), as
/// `modelExec`, and when the IDs changed so.
fn modelExecFile(old: c.Cred, groups: []const u32, file: c.File) c.Exec {
    var mid = old;
    if (!file.nosuid and !old.no_new_privs) {
        if (file.mode & 0o4000 != 0) mid.uid[E] = file.uid;
        if (file.mode & 0o2000 != 0 and file.mode & 0o010 != 0) mid.gid[E] = file.gid;
    }
    const in_group = mid.gid[E] == old.gid[F] or std.mem.indexOfScalar(u32, groups, mid.gid[E]) != null;
    const changed = mid.uid[E] != old.uid[E] or !in_group;
    var new = mid;
    const by_root = old.securebits & SB.NOROOT == 0 and (mid.uid[R] == 0 or mid.uid[E] == 0);
    const f_all: c.Caps = if (by_root) ALL else 0;
    const f_effective = old.securebits & SB.NOROOT == 0 and mid.uid[E] == 0;
    const ambient = if (changed) 0 else old.ambient;
    new.permitted = (old.inheritable & f_all) | (f_all & old.bounding);
    if (old.no_new_privs and (changed or new.permitted & ~old.permitted != 0)) {
        new.permitted &= old.permitted;
        new.uid[E] = old.uid[R];
        new.gid[E] = old.gid[R];
    }
    new.permitted |= ambient;
    new.ambient = ambient;
    new.effective = if (f_effective) new.permitted else ambient;
    new.uid[S] = new.uid[E];
    new.uid[F] = new.uid[E];
    new.gid[S] = new.gid[E];
    new.gid[F] = new.gid[E];
    new.securebits &= ~SB.KEEP_CAPS;
    const secure = changed or new.uid[E] != new.uid[R] or new.gid[E] != new.gid[R] or
        (new.uid[R] != 0 and (f_effective or new.permitted & ~ambient != 0));
    return .{ .cred = new, .secure = secure };
}

test "execve of a set-user-ID or set-group-ID program as execve(2) says (exhaustive)" {
    const a = std.testing.allocator;
    var caps = try capStates(a, &.{.net_raw}, false);
    defer caps.deinit(a);
    const states = allStates();
    const files = [_]u32{ 0, 0o4755, 0o2755, 0o2745, 0o6755, 0o6745 };
    const group_lists = [_][]const u32{ &.{}, &.{2} };
    var cases: usize = 0;
    for (states) |ids| for ([_]c.Ids{ .{ 0, 0, 0, 0 }, .{ 1, 2, 2, 1 } }) |gids| for (caps.items) |sets| {
        for ([_]u32{ 0, SB.NOROOT }) |bits| for ([_]bool{ false, true }) |nnp| for (group_lists) |groups| {
            for (files) |mode| for (IDS) |fu| for (IDS) |fg| for ([_]bool{ false, true }) |nosuid| {
                var old = sets;
                old.uid = ids;
                old.gid = gids;
                old.securebits = bits;
                old.no_new_privs = nnp;
                const file: c.File = .{ .mode = mode, .uid = fu, .gid = fg, .nosuid = nosuid };
                const got = c.exec(&old, groups, file);
                const want = modelExecFile(old, groups, file);
                try expect(std.meta.eql(got.cred, want.cred));
                try expectEqual(want.secure, got.secure);
                cases += 1;
            };
        };
    };
    try expectEqual(81 * 2 * caps.items.len * 2 * 2 * 2 * files.len * 3 * 3 * 2, cases);
}

test "execve of set-user-ID and set-group-ID programs, written out" {
    const me = user(1000, 100);
    // su, set-user-ID root, run by user 1000: effective user 0 with
    // every capability, the real one kept; secure; not dumpable.
    const su = c.exec(&me, &.{}, .{ .mode = 0o4755, .uid = 0, .gid = 0 });
    try expect(std.mem.eql(u32, &su.cred.uid, &.{ 1000, 0, 0, 0 }) and std.mem.eql(u32, &su.cred.gid, &.{ 100, 100, 100, 100 }));
    try expect(su.cred.permitted == ALL and su.cred.effective == ALL and su.secure);
    try expect(c.identityChanged(&me, &su.cred) and !c.dumpableAfterExec(&su.cred));
    // It may then take user 0 whole (`su` does, with `setuid(0)`).
    try expect(c.capable(&su.cred, .setuid));
    // unix_chkpwd, set-group-ID shadow (42): the group, nothing else.
    const chk = c.exec(&me, &.{}, .{ .mode = 0o2755, .uid = 0, .gid = 42 });
    try expect(std.mem.eql(u32, &chk.cred.gid, &.{ 100, 42, 42, 42 }) and chk.cred.permitted == 0 and chk.secure);
    // Without the group's execute bit the group stays.
    const lock = c.exec(&me, &.{}, .{ .mode = 0o2745, .uid = 0, .gid = 42 });
    try expect(lock.cred.gid[E] == 100 and !lock.secure);
    // A program of another user: that user, no capabilities.
    const other = c.exec(&me, &.{}, .{ .mode = 0o4755, .uid = 4321, .gid = 0 });
    try expect(std.mem.eql(u32, &other.cred.uid, &.{ 1000, 4321, 4321, 4321 }) and other.cred.permitted == 0 and other.secure);
    // nosuid and no_new_privs: run as the caller, not secure.
    const nosuid = c.exec(&me, &.{}, .{ .mode = 0o6755, .uid = 0, .gid = 0, .nosuid = true });
    try expect(std.meta.eql(nosuid.cred, c.afterExec(me)) and !nosuid.secure);
    var nnp = me;
    nnp.no_new_privs = true;
    const kept = c.exec(&nnp, &.{}, .{ .mode = 0o6755, .uid = 0, .gid = 0 });
    try expect(kept.cred.uid[E] == 1000 and kept.cred.gid[E] == 100 and kept.cred.permitted == 0 and !kept.secure);
    // User 0 running a program of its own set-user-ID: nothing changes.
    const root: c.Cred = .{};
    const own = c.exec(&root, &.{}, .{ .mode = 0o4755, .uid = 0, .gid = 0 });
    try expect(std.meta.eql(own.cred, c.afterExec(root)) and !own.secure);
    // User 0 running another user's: that user, and SECURE.NOROOT is not
    // asked (no capabilities either way).
    const down = c.exec(&root, &.{}, .{ .mode = 0o4755, .uid = 1000, .gid = 0 });
    try expect(std.mem.eql(u32, &down.cred.uid, &.{ 0, 1000, 1000, 1000 }) and down.cred.effective == 0 and down.cred.permitted == ALL and down.secure);
    // SECURE.NOROOT: set-user-ID root gives the user, not the capabilities.
    var noroot = me;
    noroot.securebits = SB.NOROOT;
    const bare = c.exec(&noroot, &.{}, .{ .mode = 0o4755, .uid = 0, .gid = 0 });
    try expect(bare.cred.uid[E] == 0 and bare.cred.permitted == 0 and bare.secure);
    // The ambient set goes with a set-user-ID program, and with a
    // set-group-ID one of a group the caller is not in; not with one of
    // a group it is in.
    var amb = me;
    amb.inheritable = c.bit(.net_raw);
    amb.permitted = c.bit(.net_raw);
    amb.ambient = c.bit(.net_raw);
    try expectEqual(@as(c.Caps, 0), c.exec(&amb, &.{}, .{ .mode = 0o4755, .uid = 4321 }).cred.ambient);
    try expectEqual(@as(c.Caps, 0), c.exec(&amb, &.{}, .{ .mode = 0o2755, .gid = 42 }).cred.ambient);
    try expectEqual(c.bit(.net_raw), c.exec(&amb, &.{42}, .{ .mode = 0o2755, .gid = 42 }).cred.ambient);
}

test "a write, a truncation and a chown clear the set-user-ID and set-group-ID bits as Linux" {
    const me = user(1000, 100);
    const root: c.Cred = .{};
    // should_remove_suid: set-user-ID always; set-group-ID with the
    // group's execute bit; nothing for CAP_FSETID.
    try expectEqual(@as(u32, 0o6000), c.privsRemovedByWrite(&me, 0o6755));
    try expectEqual(@as(u32, 0o4000), c.privsRemovedByWrite(&me, 0o6745));
    try expectEqual(@as(u32, 0o2000), c.privsRemovedByWrite(&me, 0o2775));
    try expectEqual(@as(u32, 0), c.privsRemovedByWrite(&me, 0o2664));
    try expectEqual(@as(u32, 0), c.privsRemovedByWrite(&me, 0o755));
    try expectEqual(@as(u32, 0), c.privsRemovedByWrite(&root, 0o6755));
    // User 0 without CAP_FSETID clears them too.
    var no_fsetid = root;
    no_fsetid.effective &= ~c.bit(.fsetid);
    try expectEqual(@as(u32, 0o6000), c.privsRemovedByWrite(&no_fsetid, 0o6755));
    // A filesystem user other than 0 has no CAP_FSETID.
    try expectEqual(@as(u32, 0o4000), c.privsRemovedByWrite(&c.withFsuid(&root, 1000), 0o4755));
    // chown: whoever makes it.
    try expectEqual(@as(u32, 0o6000), c.privsRemovedByChown(0o6755));
    try expectEqual(@as(u32, 0o4000), c.privsRemovedByChown(0o6745));
    try expectEqual(@as(u32, 0), c.privsRemovedByChown(0o1777));
}

test "execve changes the capabilities as capabilities(7) says (exhaustive)" {
    const a = std.testing.allocator;
    var caps = try capStates(a, &.{ .net_raw, .chown }, true);
    defer caps.deinit(a);
    const states = allStates();
    const groups = [_]u32{ 0, 1, 2 };
    var cases: usize = 0;
    for (states) |ids| for ([_]c.Ids{ .{ 0, 0, 0, 0 }, .{ 1, 2, 2, 0 } }) |gids| for (caps.items) |sets| {
        for ([_]u32{ 0, SB.NOROOT, SB.KEEP_CAPS }) |bits| for ([_]bool{ false, true }) |nnp| {
            var old = sets;
            old.uid = ids;
            old.gid = gids;
            old.securebits = bits;
            old.no_new_privs = nnp;
            const got = c.exec(&old, &groups, .{});
            const want = modelExec(old);
            try expect(std.meta.eql(got.cred, want.cred));
            try expectEqual(want.secure, got.secure);
            cases += 1;
        };
    };
    try expectEqual(81 * 2 * caps.items.len * 6, cases);
}

test "execve, written out: user 0's programs, a user's, ambient, no_new_privs, the group" {
    const root: c.Cred = .{};
    // User 0's program has the bounding set, effective.
    const bounded = try c.dropBound(&root, @backingInt(c.Cap.net_raw));
    const r = c.exec(&bounded, &.{}, .{});
    try expect(r.cred.permitted == ALL & ~c.bit(.net_raw) and r.cred.effective == r.cred.permitted and !r.secure);
    // A user's has nothing,
    const u = c.exec(&user(1000, 100), &.{}, .{});
    try expect(u.cred.permitted == 0 and u.cred.effective == 0 and !u.secure);
    // but its ambient set: `setpriv --reuid=1000 --inh-caps +net_raw
    // --ambient-caps +net_raw`, as setpriv makes it.
    var s = try c.setKeepcaps(&root, 1);
    s = c.withUids(&s, .{ 1000, 1000, 1000, 1000 });
    s = try c.capset(&s, s.permitted, s.permitted, c.bit(.net_raw));
    s = (try c.changeAmbient(&s, c.AMBIENT.RAISE, @backingInt(c.Cap.net_raw), 0)).cred;
    s.gid = .{ 100, 100, 100, 100 };
    const amb = c.exec(&s, &.{}, .{});
    try expect(amb.cred.permitted == c.bit(.net_raw) and amb.cred.effective == c.bit(.net_raw) and amb.cred.ambient == c.bit(.net_raw));
    try expect(amb.cred.securebits & SB.KEEP_CAPS == 0 and !amb.secure);
    // A program of real user 0 with another effective one: permitted,
    // not effective; secure.
    const half = c.exec(&who(.{ 0, 1000, 0, 1000 }, .{ 0, 0, 0, 0 }), &.{}, .{});
    try expect(half.cred.permitted == ALL and half.cred.effective == 0 and half.secure);
    // SECBIT_NOROOT: user 0's program gets nothing for being user 0.
    var noroot = root;
    noroot.securebits = SB.NOROOT;
    try expectEqual(@as(c.Caps, 0), c.exec(&noroot, &.{}, .{}).cred.permitted);
    // no_new_privs: user 0 that gave a capability up does not get it back.
    var nnp = try c.capset(&root, ALL & ~c.bit(.sys_admin), ALL & ~c.bit(.sys_admin), 0);
    try expect(c.capable(&c.exec(&nnp, &.{}, .{}).cred, .sys_admin));
    // A permitted set that grows makes the process not dumpable.
    try expect(c.identityChanged(&nnp, &c.exec(&nnp, &.{}, .{}).cred));
    try expect(!c.identityChanged(&root, &c.exec(&root, &.{}, .{}).cred));
    nnp.no_new_privs = true;
    try expect(!c.capable(&c.exec(&nnp, &.{}, .{}).cred, .sys_admin));
    try expect(c.exec(&nnp, &.{}, .{}).cred.no_new_privs);
    // An effective group the caller is not in (its filesystem group
    // another, none supplementary) counts as an ID changed: the ambient
    // set is cleared and the program started secure (Linux's
    // `in_group_p`); one in a supplementary group is not.
    var g = s;
    g.gid = .{ 100, 100, 100, 7 };
    const odd = c.exec(&g, &.{}, .{});
    try expect(odd.cred.ambient == 0 and odd.cred.permitted == 0 and odd.secure);
    const in_group = c.exec(&g, &.{100}, .{});
    try expect(in_group.cred.ambient == c.bit(.net_raw) and !in_group.secure);
}

/// capset(2) and capabilities(7), "Programmatically adjusting capability
/// sets": "1. If the caller does not have the CAP_SETPCAP capability,
/// the new inheritable set must be a subset of the combination of the
/// existing inheritable and permitted sets. 2. ... The new inheritable
/// set must be a subset of the combination of the existing inheritable
/// set and the capability bounding set. 3. The new permitted set must be
/// a subset of the existing permitted set ... 4. The new effective set
/// must be a subset of the new permitted set." EPERM otherwise. And
/// "Ambient": "no capability can ever be ambient if it is not both
/// permitted and inheritable"; one lowered in either "is also lowered".
fn modelCapset(old: c.Cred, e: c.Caps, p: c.Caps, i: c.Caps) ?c.Cred {
    const setpcap = old.effective & c.bit(.setpcap) != 0;
    if (!setpcap and i & ~(old.inheritable | old.permitted) != 0) return null;
    if (i & ~(old.inheritable | old.bounding) != 0) return null;
    if (p & ~old.permitted != 0) return null;
    if (e & ~p != 0) return null;
    var new = old;
    new.effective = e;
    new.permitted = p;
    new.inheritable = i;
    new.ambient = old.ambient & p & i;
    return new;
}

test "capset is capset(2)'s rules (exhaustive over three capabilities)" {
    const a = std.testing.allocator;
    const three = [_]c.Cap{ .setpcap, .net_raw, .chown };
    var caps = try capStates(a, &three, true);
    defer caps.deinit(a);
    var cases: usize = 0;
    for (caps.items) |old| for (0..8) |e| for (0..8) |p| for (0..8) |i| {
        const new_e = spread(e, &three);
        const new_p = spread(p, &three);
        const new_i = spread(i, &three);
        const got: ?c.Cred = c.capset(&old, new_e, new_p, new_i) catch |err| blk: {
            try expect(err == error.NotPermitted);
            break :blk null;
        };
        try expect(sameCred(got, modelCapset(old, new_e, new_p, new_i)));
        cases += 1;
    };
    try expectEqual(caps.items.len * 512, cases);
    // Capabilities above the last one are dropped, not refused.
    const root: c.Cred = .{};
    try expectEqual(ALL, (try c.capset(&root, ~@as(c.Caps, 0), ~@as(c.Caps, 0), 0)).permitted);
}

/// prctl(2), PR_CAP_AMBIENT: "PR_CAP_AMBIENT_RAISE: The capability
/// specified in arg3 is added to the ambient set. The specified
/// capability must already be present in both the permitted and the
/// inheritable sets of the process. This operation is not permitted if
/// the SECBIT_NO_CAP_AMBIENT_RAISE securebit is set." "LOWER: ... removed
/// from the ambient set." "IS_SET: The call returns 1 if the capability
/// in arg3 is in the ambient set and 0 if it is not." "CLEAR_ALL: All
/// capabilities will be removed from the ambient set. This operation
/// requires setting arg3 to zero." "In all of the above operations, arg4
/// and arg5 must be specified as 0." EINVAL for an unused argument not 0,
/// another arg2, or an arg3 that is no capability; EPERM for a raise not
/// allowed.
fn modelAmbient(old: c.Cred, op: u64, cap: u64, rest: u64) c.Error!c.AmbientResult {
    var new = old;
    if (op == 4) {
        if (cap != 0 or rest != 0) return error.Invalid;
        new.ambient = 0;
        return .{ .cred = new };
    }
    if (op < 1 or op > 3 or cap > 40 or rest != 0) return error.Invalid;
    const b = @as(c.Caps, 1) << @intCast(cap);
    if (op == 1) return .{ .is_set = old.ambient & b != 0 };
    if (op == 2) {
        if (old.permitted & b == 0 or old.inheritable & b == 0 or old.securebits & SB.NO_CAP_AMBIENT_RAISE != 0) return error.NotPermitted;
        new.ambient |= b;
    } else new.ambient &= ~b;
    return .{ .cred = new };
}

test "PR_CAP_AMBIENT is prctl(2)'s (exhaustive over states and arguments)" {
    const a = std.testing.allocator;
    const two = [_]c.Cap{ .net_raw, .chown };
    var caps = try capStates(a, &two, false);
    defer caps.deinit(a);
    for (caps.items) |sets| for ([_]u32{ 0, SB.NO_CAP_AMBIENT_RAISE }) |bits| {
        var old = sets;
        old.securebits = bits;
        for ([_]u64{ 0, 1, 2, 3, 4, 5 }) |op| for ([_]u64{ 0, 13, 40, 41, 64, 1 << 40 }) |cap| for ([_]u64{ 0, 1 }) |rest| {
            const got = c.changeAmbient(&old, op, cap, rest);
            if (modelAmbient(old, op, cap, rest)) |want| {
                const g = try got;
                try expect(std.meta.eql(g, want));
                // The invariant holds after every change.
                switch (g) {
                    .cred => |n| try expect(n.ambient & ~(n.permitted & n.inheritable) == 0),
                    .is_set => {},
                }
            } else |e| try expect(got == e);
        };
    };
}

/// capabilities(7), "The securebits flags": "Each of the above 'base'
/// flags has a companion 'locked' flag. Setting any of the 'locked'
/// flags is irreversible, and has the effect of preventing further
/// changes to the corresponding 'base' flag." "The CAP_SETPCAP
/// capability is required to modify the flags." Bits Linux does not
/// know are refused too (EPERM, `cap_task_prctl`).
fn modelSecurebits(old: u32, setpcap: bool, new: u64) bool {
    if (!setpcap or new > 0xFF) return false;
    var base: u6 = 0;
    while (base < 8) : (base += 2) {
        const flag = @as(u64, 1) << base;
        const lock = flag << 1;
        if (old & lock != 0 and (new & lock == 0 or new & flag != old & flag)) return false;
    }
    return true;
}

test "PR_SET_SECUREBITS and PR_SET_KEEPCAPS (exhaustive)" {
    const root: c.Cred = .{};
    for (0..256) |old_bits| for ([_]c.Cred{ root, user(1, 1) }) |base| {
        var old = base;
        old.securebits = @intCast(old_bits);
        for (0..512) |new| {
            const ok = modelSecurebits(old.securebits, c.capable(&old, .setpcap), new);
            if (c.setSecurebits(&old, new)) |n| {
                try expect(ok and n.securebits == new);
            } else |e| try expect(!ok and e == error.NotPermitted);
        }
        // prctl(2), PR_SET_KEEPCAPS: 0 or 1 (EINVAL otherwise), EPERM
        // with SECBIT_KEEP_CAPS_LOCKED; no privilege needed.
        for ([_]u64{ 0, 1, 2 }) |v| {
            const got = c.setKeepcaps(&old, v);
            if (v > 1) {
                try expect(got == error.Invalid);
            } else if (old.securebits & SB.KEEP_CAPS_LOCKED != 0) {
                try expect(got == error.NotPermitted);
            } else {
                const n = try got;
                try expectEqual(v == 1, n.securebits & SB.KEEP_CAPS != 0);
                try expectEqual(old.securebits & ~SB.KEEP_CAPS, n.securebits & ~SB.KEEP_CAPS);
            }
        }
    };
}

test "PR_CAPBSET_DROP: CAP_SETPCAP first, then a capability's number" {
    const root: c.Cred = .{};
    for (0..70) |n| {
        if (c.dropBound(&root, n)) |new| {
            try expect(n <= 40 and new.bounding == ALL & ~(@as(c.Caps, 1) << @intCast(n)));
            // The other sets stay; a program of user 0 has it no more.
            try expect(new.permitted == ALL and !c.capable(&c.exec(&new, &.{}, .{}).cred, @fromBackingInt(@intCast(n))));
        } else |e| try expect(n > 40 and e == error.Invalid);
        try expect(c.dropBound(&user(1, 1), n) == error.NotPermitted);
    }
    // Without CAP_SETPCAP, though user 0.
    const no_setpcap = try c.capset(&root, ALL & ~c.bit(.setpcap), ALL, 0);
    try expect(c.dropBound(&no_setpcap, 13) == error.NotPermitted);
}

test "Debian's ping drops what it does not need, as iputils' limit_capabilities does" {
    // Run by user 0: CAP_NET_RAW and CAP_NET_ADMIN kept permitted, none
    // effective; PR_SET_KEEPCAPS 1; setuid(getuid()); PR_SET_KEEPCAPS 0.
    const root: c.Cred = .{};
    const keep = c.bit(.net_raw) | c.bit(.net_admin);
    var p = try c.capset(&root, 0, keep, 0);
    p = try c.setKeepcaps(&p, 1);
    p = c.withUids(&p, try c.set(p.uid, c.capable(&p, .setuid), p.uid[R]));
    p = try c.setKeepcaps(&p, 0);
    try expect(p.permitted == keep and p.effective == 0);
    // Raised for the socket, as its enable_capability_raw does.
    p = try c.capset(&p, c.bit(.net_raw), p.permitted, p.inheritable);
    try expect(c.capable(&p, .net_raw) and !c.capable(&p, .net_bind_service));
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
        const sender = who(s, .{ 0, 0, 0, 0 });
        const target = who(t, .{ 0, 0, 0, 0 });
        try expectEqual(modelSignal(s, t), c.maySignal(&sender, &target));
    };
    // A set-user-ID program its caller started (real user the caller's)
    // stays the caller's to stop; a target's effective and filesystem
    // users do not count.
    const u = user(1000, 0);
    try expect(c.maySignal(&u, &who(.{ 1000, 0, 0, 0 }, .{ 0, 0, 0, 0 })));
    try expect(!c.maySignal(&u, &who(.{ 0, 1000, 0, 1000 }, .{ 0, 0, 0, 0 })));
    try expect(!c.maySignal(&u, &who(.{ 0, 0, 0, 1000 }, .{ 0, 0, 0, 0 })));
    // The sender's saved and filesystem users do not count either.
    try expect(!c.maySignal(&who(.{ 1000, 1000, 0, 0 }, .{ 0, 0, 0, 0 }), &who(.{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 })));
    // Its real one does: a set-user-ID program may signal its caller's.
    try expect(c.maySignal(&who(.{ 1000, 0, 0, 0 }, .{ 0, 0, 0, 0 }), &u));
}

test "chown: the owner within its groups, CAP_CHOWN anything" {
    const u = user(1000, 100);
    const groups = [_]u32{ 10, 20 };
    const own: [2]u32 = .{ 1000, 100 };
    // Nothing asked: nothing to refuse, owner or not.
    try expectEqual([2]?u32{ null, null }, try c.chown(&u, &groups, .{ 0, 0 }, N, N));
    // The owner keeps the user and moves the group to one of its own.
    try expectEqual([2]?u32{ 1000, 20 }, try c.chown(&u, &groups, own, 1000, 20));
    try expectEqual([2]?u32{ null, 100 }, try c.chown(&u, &groups, own, N, 100));
    try expect(c.chown(&u, &groups, own, N, 30) == error.NotPermitted);
    try expect(c.chown(&u, &groups, own, 0, N) == error.NotPermitted);
    // Not the owner: not even the user it has already.
    try expect(c.chown(&u, &groups, .{ 0, 100 }, 0, N) == error.NotPermitted);
    try expect(c.chown(&u, &groups, .{ 0, 100 }, N, 100) == error.NotPermitted);
    // The group it is in now, though not a supplementary one.
    try expectEqual([2]?u32{ null, 7 }, try c.chown(&u, &groups, .{ 1000, 7 }, N, 7));
    // The filesystem IDs decide, not the effective ones.
    const fs_other = who(.{ 1000, 1000, 1000, 2000 }, .{ 100, 100, 100, 200 });
    try expect(c.chown(&fs_other, &.{}, own, N, 100) == error.NotPermitted);
    try expectEqual([2]?u32{ null, 200 }, try c.chown(&fs_other, &.{}, .{ 2000, 1 }, N, 200));
    // User 0 gives anything away, unless its filesystem user is not 0.
    const root: c.Cred = .{};
    try expectEqual([2]?u32{ 5, 6 }, try c.chown(&root, &.{}, own, 5, 6));
    try expect(c.chown(&who(.{ 0, 0, 0, 1000 }, .{ 0, 0, 0, 0 }), &.{}, .{ 1, 1 }, 5, N) == error.NotPermitted);
}

test "chmod: the owner or CAP_FOWNER; set-group-ID only within the file's group or with CAP_FSETID" {
    const u = user(1000, 100);
    const groups = [_]u32{ 10, 20 };
    // The owner, in the file's group: every bit, and nothing above them.
    try expectEqual(@as(u32, 0o6755), try c.chmod(&u, &groups, .{ 1000, 100 }, 0o106755));
    // A supplementary group counts as the file's.
    try expectEqual(@as(u32, 0o2770), try c.chmod(&u, &groups, .{ 1000, 20 }, 0o2770));
    // The owner, not in the file's group: set-group-ID dropped, the rest kept.
    try expectEqual(@as(u32, 0o5755), try c.chmod(&u, &groups, .{ 1000, 30 }, 0o7755));
    // Not the owner: refused, whatever the bits.
    try expect(c.chmod(&u, &groups, .{ 0, 100 }, 0o644) == error.NotPermitted);
    try expect(c.chmod(&u, &groups, .{ 4321, 100 }, 0o4755) == error.NotPermitted);
    // The filesystem user decides, not the effective one.
    const fs_other = who(.{ 1000, 1000, 1000, 2000 }, .{ 100, 100, 100, 100 });
    try expect(c.chmod(&fs_other, &.{}, .{ 1000, 100 }, 0o644) == error.NotPermitted);
    try expectEqual(@as(u32, 0o644), try c.chmod(&fs_other, &.{}, .{ 2000, 100 }, 0o644));
    // User 0 (CAP_FOWNER and CAP_FSETID): anyone's file, every bit.
    const root: c.Cred = .{};
    try expectEqual(@as(u32, 0o6755), try c.chmod(&root, &.{}, .{ 4321, 4322 }, 0o6755));
    // CAP_FOWNER without CAP_FSETID: another's file, set-group-ID only in its group.
    var fowner = u;
    fowner.effective = c.bit(.fowner);
    try expectEqual(@as(u32, 0o4755), try c.chmod(&fowner, &groups, .{ 4321, 4322 }, 0o6755));
    try expectEqual(@as(u32, 0o6755), try c.chmod(&fowner, &groups, .{ 4321, 10 }, 0o6755));
    // Neither: user 0 with no capabilities left is any other user here.
    var bare = root;
    bare.effective = 0;
    try expect(c.chmod(&bare, &.{}, .{ 1, 1 }, 0o644) == error.NotPermitted);
}

test "what a file and a directory are made with: the umask, mkdir's 01777, a set-group-ID directory's group" {
    const u = user(1000, 100);
    const groups = [_]u32{ 10, 20 };
    const plain: c.Parent = .{ .mode = 0o755, .gid = 50 };
    const sgid: c.Parent = .{ .mode = 0o2775, .gid = 50 };
    const sgid_mine: c.Parent = .{ .mode = 0o2775, .gid = 20 };
    // A directory: no set-user-ID or set-group-ID of its own asking.
    try expectEqual(c.Made{ .mode = 0o1755, .gid = 100 }, c.made(&u, &groups, plain, 0o7777, 0o022, true));
    try expectEqual(c.Made{ .mode = 0o755, .gid = 100 }, c.made(&u, &groups, null, 0o6755, 0o022, true));
    // A file keeps them (less the umask).
    try expectEqual(c.Made{ .mode = 0o6755, .gid = 100 }, c.made(&u, &groups, plain, 0o6777, 0o022, false));
    // In a set-group-ID directory: its group, and a directory its bit.
    try expectEqual(c.Made{ .mode = 0o2750, .gid = 50 }, c.made(&u, &groups, sgid, 0o750, 0o022, true));
    try expectEqual(c.Made{ .mode = 0o644, .gid = 50 }, c.made(&u, &groups, sgid, 0o644, 0o022, false));
    // A file asking for set-group-ID there: dropped if the caller is not
    // in the directory's group, kept if it is, or with CAP_FSETID.
    try expectEqual(c.Made{ .mode = 0o755, .gid = 50 }, c.made(&u, &groups, sgid, 0o2755, 0o022, false));
    try expectEqual(c.Made{ .mode = 0o2755, .gid = 20 }, c.made(&u, &groups, sgid_mine, 0o2755, 0o022, false));
    const root: c.Cred = .{};
    try expectEqual(c.Made{ .mode = 0o2755, .gid = 50 }, c.made(&root, &.{}, sgid, 0o2755, 0o022, false));
    // Without the group's execute bit it is no set-group-ID program: kept.
    try expectEqual(c.Made{ .mode = 0o2644, .gid = 50 }, c.made(&u, &groups, sgid, 0o2644, 0o022, false));
    // The look is before the umask, as Linux's: a umask that takes the
    // execute bit away leaves set-group-ID as it was decided.
    try expectEqual(c.Made{ .mode = 0o2745, .gid = 20 }, c.made(&u, &groups, sgid_mine, 0o2755, 0o010, false));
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
    const member: c.Cred = .{ .gid = .{ 1, 2, 3, 4 } };
    try expect(c.inGroup(&member, &.{ 8, 9 }, 4) and c.inGroup(&member, &.{ 8, 9 }, 9) and !c.inGroup(&member, &.{ 8, 9 }, 2));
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

/// Blocks for a filesystem in memory, from the testing allocator.
const Blocks = struct {
    pub fn alloc() ?*[ramfs.BLOCK]u8 {
        return std.testing.allocator.create([ramfs.BLOCK]u8) catch null;
    }

    pub fn free(block: *[ramfs.BLOCK]u8) void {
        std.testing.allocator.destroy(block);
    }
};

/// The effective user and group an `execve` by user 2000 (group 200) of
/// a file of `mode` owned by `owner` runs as.
fn execAs(mode: u32, owner: [2]u32) [2]u32 {
    const r = c.exec(&user(2000, 200), &.{}, .{ .mode = mode, .uid = owner[0], .gid = owner[1] });
    return .{ r.cred.uid[E], r.cred.gid[E] };
}

test "a chown and its clearing of the set-ID bits are one change: an execve at any moment of it runs as the old owner or as the caller, never as the new owner (every mode; a file, a FIFO, a device node; a directory keeps them)" {
    var fs: ramfs.RamFs(Blocks) = .{ .gpa = std.testing.allocator, .blocks_max = 64 };
    defer fs.deinit();
    try fs.mkdir("/d");
    fs.release(try fs.create("/d/file"));
    // (A FIFO and a device node are alike here: a name with a word.)
    try fs.mkfifo("/d/fifo", 7);
    try fs.mkfifo("/d/node", 8);
    const NEW = [2]u32{ 1000, 100 };
    for ([_][]const u8{ "/d/file", "/d/fifo", "/d/node", "/d" }) |path| {
        const dir = std.mem.eql(u8, path, "/d");
        var mode: u16 = 0;
        while (mode < 0o10000) : (mode += 1) {
            try fs.setOwner(path, 0, 0, false);
            try fs.setMode(path, mode);
            try expectEqual(vfs.withoutSetid(mode), ramfs.withoutSetid(mode));
            try expectEqual(@as(u32, vfs.withoutSetid(mode)), mode & ~c.privsRemovedByChown(mode));
            // The state the change starts from: the old owner's, bits
            // and all.
            const before = execAs(fs.modeOf(path).?, fs.ownerOf(path).?);
            try expect(before[0] != NEW[0] and before[1] != NEW[1]);
            try fs.setOwner(path, NEW[0], NEW[1], !dir);
            // And the one it ends in: the new owner, without the bits.
            const owner = fs.ownerOf(path).?;
            const now = fs.modeOf(path).?;
            try expect(owner[0] == NEW[0] and owner[1] == NEW[1]);
            try expectEqual(if (dir) mode else vfs.withoutSetid(mode), now);
            if (!dir) try expect(std.mem.eql(u32, &execAs(now, owner), &.{ 2000, 200 }));
            // The state an owner changed first and the bits after would
            // have gone through, which no step leaves: the new owner with
            // the bits runs as the new owner.
            if (!dir and mode & 0o4000 != 0) try expectEqual(NEW[0], execAs(mode, NEW)[0]);
        }
    }
}

// Privileges Linux asks by capability beyond the identity calls: models
// written from getrlimit(2), getpriority(2), sched(7) and mlock(2), over
// every state of the IDs above with the capability in the effective set
// or not.

/// The credentials of `uid` with `cap` alone in the effective set, or none.
fn withCap(uid: c.Ids, cap: c.Cap, has: bool) c.Cred {
    var x = who(uid, .{ 0, 0, 0, 0 });
    x.effective = if (has) c.bit(cap) else 0;
    return x;
}

const LIMITS = [_]u64{ 0, 1, 4096, 8 << 20, c.NO_LIMIT };

test "a hard limit is raised only with CAP_SYS_RESOURCE (getrlimit(2), exhaustive)" {
    for (allStates()) |ids| for ([_]bool{ false, true }) |has| for (LIMITS) |now| for (LIMITS) |new| {
        const x = withCap(ids, .sys_resource, has);
        // "A privileged process ... may make arbitrary changes to either
        // limit value"; an unprivileged one may lower its hard limit, "an
        // irreversible change".
        const model = has or new <= now;
        try expectEqual(model, c.mayRaiseLimit(&x, now, new));
    };
    // User 0 has it, unless it gave it up; another user has none.
    try expect(c.mayRaiseLimit(&.{}, 1, c.NO_LIMIT));
    try expect(!c.mayRaiseLimit(&user(1000, 100), 1, c.NO_LIMIT));
}

/// sched(7): "the caller's effective user ID must match the real or
/// effective user ID of the target" unless it has `CAP_SYS_NICE`. (The
/// words of getpriority(2) say the target's effective user against the
/// caller's real or effective one; Linux's code, `set_one_prio_perm`, is
/// sched(7)'s, and is followed.)
fn modelReschedule(s: c.Ids, t: c.Ids, has: bool) bool {
    return has or s[E] == t[R] or s[E] == t[E];
}

test "who may change whose nice value and scheduling (sched(7), exhaustive)" {
    for (allStates()) |s| for (allStates()) |t| for ([_]bool{ false, true }) |has| {
        const caller = withCap(s, .sys_nice, has);
        const target = who(t, .{ 0, 0, 0, 0 });
        try expectEqual(modelReschedule(s, t, has), c.mayReschedule(&caller, &target));
    };
    // The target's saved and filesystem users, and the caller's real one,
    // count for nothing.
    const u = user(1000, 100);
    try expect(!c.mayReschedule(&u, &who(.{ 0, 0, 1000, 1000 }, .{ 0, 0, 0, 0 })));
    try expect(!c.mayReschedule(&withCap(.{ 1000, 0, 0, 0 }, .sys_nice, false), &who(.{ 1000, 1000, 1000, 1000 }, .{ 0, 0, 0, 0 })));
    try expect(c.mayReschedule(&u, &who(.{ 0, 1000, 0, 0 }, .{ 0, 0, 0, 0 })));
}

test "a lower nice value within RLIMIT_NICE or with CAP_SYS_NICE (getrlimit(2), exhaustive)" {
    const limits = [_]u64{ 0, 1, 19, 20, 21, 30, 40, 41, c.NO_LIMIT };
    for ([_]bool{ false, true }) |has| for (limits) |limit| {
        var now: i32 = -20;
        while (now <= 19) : (now += 1) {
            var nice: i32 = -20;
            while (nice <= 19) : (nice += 1) {
                const x = withCap(.{ 1000, 1000, 1000, 1000 }, .sys_nice, has);
                // RLIMIT_NICE: "a ceiling to which the process's nice value
                // can be raised ... 20 - rlim_cur"; raising the value (a
                // lower priority) is never refused.
                const floor: i64 = 20 - @as(i64, @intCast(@min(limit, 1000)));
                const model = has or nice >= now or nice >= floor;
                try expectEqual(model, c.mayNice(&x, limit, now, nice));
            }
        }
    };
    // Linux's default limit is 0: a user goes up and never back.
    const u = user(1000, 100);
    try expect(c.mayNice(&u, 0, 0, 5));
    try expect(!c.mayNice(&u, 0, 5, 0));
    try expect(c.mayNice(&.{}, 0, 5, -20));
}

test "real-time scheduling within RLIMIT_RTPRIO or with CAP_SYS_NICE (sched(7), exhaustive)" {
    const limits = [_]u64{ 0, 1, 50, 99, c.NO_LIMIT };
    for ([_]bool{ false, true }) |has| for (limits) |limit| for ([_]bool{ false, true }) |same_policy| {
        var now: u32 = 0;
        while (now <= 99) : (now += 1) {
            var prio: u32 = 1;
            while (prio <= 99) : (prio += 1) {
                const x = withCap(.{ 1000, 1000, 1000, 1000 }, .sys_nice, has);
                // sched(7): with a limit of 0 an unprivileged thread may
                // not take a real-time policy; otherwise a priority above
                // its own only up to the limit.
                const model = has or ((same_policy or limit != 0) and (prio <= now or prio <= limit));
                try expectEqual(model, c.mayRealtime(&x, limit, same_policy, now, prio));
            }
        }
    };
    try expect(!c.mayRealtime(&user(1000, 100), 0, false, 0, 1));
    try expect(c.mayRealtime(&.{}, 0, false, 0, 99));
}

/// mlock(2): `EPERM` when "the caller is not privileged (CAP_IPC_LOCK)
/// and its RLIMIT_MEMLOCK soft resource limit is 0"; `ENOMEM` when it
/// "tried to lock more memory than the limit permitted" (counted in
/// pages), never for a privileged one.
fn modelLock(has: bool, limit: u64, locked: u64, adding: u64) c.LockError!void {
    if (has) return;
    if (limit == 0) return error.NotPermitted;
    if (limit == c.NO_LIMIT) return;
    if ((locked + adding) / 4096 > limit / 4096) return error.OverLimit;
}

test "mlock within RLIMIT_MEMLOCK or with CAP_IPC_LOCK (mlock(2), exhaustive)" {
    const sizes = [_]u64{ 0, 4096, 8192, 8 << 20, (8 << 20) + 4096 };
    for ([_]bool{ false, true }) |has| for (LIMITS) |limit| for (sizes) |locked| for (sizes) |adding| {
        const x = withCap(.{ 1000, 1000, 1000, 1000 }, .ipc_lock, has);
        try expectEqual(modelLock(has, limit, locked, adding), c.mayLock(&x, limit, locked, adding));
    };
    // Linux's default 8 MiB: 2048 pages, and not one more.
    const u = user(1000, 100);
    try c.mayLock(&u, 8 << 20, 0, 8 << 20);
    try std.testing.expectError(error.OverLimit, c.mayLock(&u, 8 << 20, 4096, 8 << 20));
    try c.mayLock(&.{}, 0, 1 << 40, 1 << 40);
}

test "System V IPC permissions are svipc(7)'s (exhaustive over modes and who asks)" {
    // The model, from svipc(7) and ipc_perm: the owner's or the creator's
    // effective user takes the owner's bits; one in the owner's or the
    // creator's group (by its filesystem group or a supplementary one)
    // the group's; anyone else the others'. Every bit asked for must be
    // there, unless it has CAP_IPC_OWNER.
    const perm_base: c.IpcPerm = .{ .uid = 1000, .gid = 100, .cuid = 1001, .cgid = 101, .mode = 0 };
    const askers = [_]struct { cred: c.Cred, groups: []const u32, class: u2 }{
        .{ .cred = user(1000, 5), .groups = &.{}, .class = 0 }, // the owner
        .{ .cred = user(1001, 5), .groups = &.{}, .class = 0 }, // the creator
        .{ .cred = user(2000, 100), .groups = &.{}, .class = 1 }, // the owner's group
        .{ .cred = user(2000, 5), .groups = &.{101}, .class = 1 }, // the creator's, as a supplementary one
        .{ .cred = user(2000, 5), .groups = &.{ 7, 8 }, .class = 2 }, // anyone else
        // The effective user decides, not the real one; the filesystem
        // group, not the effective one.
        .{ .cred = who(.{ 1000, 2000, 2000, 2000 }, .{ 5, 5, 5, 5 }), .groups = &.{}, .class = 2 },
        .{ .cred = who(.{ 2000, 2000, 2000, 2000 }, .{ 5, 100, 5, 5 }), .groups = &.{}, .class = 2 },
        .{ .cred = who(.{ 2000, 2000, 2000, 2000 }, .{ 5, 5, 5, 100 }), .groups = &.{}, .class = 1 },
    };
    for (askers) |a| {
        var cred = a.cred;
        cred.effective = 0;
        for (0..0o1000) |mode| {
            var perm = perm_base;
            perm.mode = @intCast(mode);
            const bits: u32 = @intCast((mode >> (6 - @as(u5, a.class) * 3)) & 7);
            for ([_]u32{ 0, 0o444, 0o222, 0o666, 0o111, 0o777, 0o400, 0o004 }) |access| {
                const asked = ((access >> 6) | (access >> 3) | access) & 7;
                const want = asked & ~bits == 0;
                try expectEqual(want, c.ipcMay(&cred, a.groups, perm, access));
                var owner = cred;
                owner.effective = c.bit(.ipc_owner);
                try expect(c.ipcMay(&owner, a.groups, perm, access));
            }
        }
    }
    // Removing and changing: the owner, the creator or CAP_SYS_ADMIN.
    var stranger = user(2000, 100);
    stranger.effective = c.bit(.ipc_owner);
    try expect(!c.ipcOwns(&stranger, perm_base));
    stranger.effective = c.bit(.sys_admin);
    try expect(c.ipcOwns(&stranger, perm_base));
    try expect(c.ipcOwns(&user(1000, 5), perm_base));
    try expect(c.ipcOwns(&user(1001, 5), perm_base));
    try expect(!c.ipcOwns(&who(.{ 1000, 2000, 1000, 1000 }, .{ 5, 5, 5, 5 }), perm_base));
}

// Who may read, write, run and search, against a model from the man
// pages' words.

/// path_resolution(7), "Permissions": "If the process is the owner of the
/// file [its filesystem user is the file's], the first group of three
/// bits is used. If the [filesystem] group ID of the process or one of
/// its supplementary group IDs is that of the file, the second group of
/// three bits is used. Otherwise the last group of three bits is used."
/// And "the process ... has the required permissions ... if all of the
/// requested bits are set in that group". capabilities(7):
/// `CAP_DAC_READ_SEARCH` "bypass file read permission checks and
/// directory read and execute permission checks"; `CAP_DAC_OVERRIDE`
/// "bypass file read, write, and execute permission checks", and
/// path_resolution(7): "Linux grants execute permission [so] only if at
/// least one of the three execute bits is set" (a directory's search
/// not so). A capability grants a request whole, or not at all: no bit
/// of one is granted by the class and another by a capability.
fn modelPermission(cr: *const c.Cred, groups: []const u32, a: c.Attrs, mask: u32, dir: bool) bool {
    const class: u32 = if (cr.uid[F] == a.uid)
        (a.mode >> 6) & 7
    else if (cr.gid[F] == a.gid or std.mem.indexOfScalar(u32, groups, a.gid) != null)
        (a.mode >> 3) & 7
    else
        a.mode & 7;
    if (mask & ~class == 0) return true;
    const r = c.MAY_READ;
    const w = c.MAY_WRITE;
    const x = c.MAY_EXEC;
    if (c.capable(cr, .dac_read_search)) {
        const granted: u32 = if (dir) r | x else r;
        if (mask & ~granted == 0) return true;
    }
    if (c.capable(cr, .dac_override)) {
        const granted: u32 = if (dir or a.mode & 0o111 != 0) r | w | x else r | w;
        if (mask & ~granted == 0) return true;
    }
    return false;
}

test "who may read, write, run and search is path_resolution(7)'s and capabilities(7)'s (exhaustive over the bits)" {
    const caps = [_]c.Cap{ .dac_override, .dac_read_search };
    // The file's owner and group, and the caller's filesystem user and
    // group, from users 0, 1 and 2 and groups 0, 1 and 2; the caller's
    // supplementary groups none, or group 2.
    const group_lists = [_][]const u32{ &.{}, &.{2} };
    var cases: usize = 0;
    for (0..3) |fuid| for (0..3) |fgid| for (0..3) |me| for (0..3) |my_group| for (group_lists) |groups| for (0..4) |cap_set| {
        var cr = who(.{ 5, 5, 5, @intCast(me) }, .{ 5, 5, 5, @intCast(my_group) });
        cr.effective = spread(cap_set, &caps);
        for (0..0o1000) |mode| for (0..8) |mask| for ([_]bool{ false, true }) |dir| {
            const a: c.Attrs = .{ .mode = @intCast(mode), .uid = @intCast(fuid), .gid = @intCast(fgid) };
            const m: u32 = @intCast(mask);
            const got = c.permission(.{ .cred = &cr, .groups = groups }, a, m, dir);
            if (got != modelPermission(&cr, groups, a, m, dir)) {
                std.debug.print("mode {o} owner {d}:{d} caller {d}:{d} groups {any} caps {b} mask {d} dir {}: {}\n", .{ mode, fuid, fgid, me, my_group, groups, cr.effective, m, dir, got });
                return error.TestUnexpectedResult;
            }
            // What the capabilities allow anyway is allowed whatever
            // the bits, and needs nothing read of the file.
            if (c.allowedAnyway(&cr, m, dir) and !got) return error.TestUnexpectedResult;
            cases += 1;
        };
    };
    try expect(cases > 1_000_000);
}

test "permissions, written out: the owner's bits alone for the owner, groups, user 0 and its capabilities" {
    const u = user(1000, 100);
    const groups = [_]u32{ 10, 20 };
    const me: c.Who = .{ .cred = &u, .groups = &groups };
    const RD = c.MAY_READ;
    const W = c.MAY_WRITE;
    const X = c.MAY_EXEC;
    // The owner is asked by the owner's bits only, though the others'
    // would allow it (`chmod 077` keeps the owner out).
    try expect(!c.permission(me, .{ .mode = 0o077, .uid = 1000, .gid = 100 }, RD, false));
    try expect(c.permission(me, .{ .mode = 0o600, .uid = 1000, .gid = 100 }, RD | W, false));
    try expect(!c.permission(me, .{ .mode = 0o600, .uid = 1000, .gid = 100 }, X, false));
    // A member of the group by the group's, a supplementary group too.
    try expect(!c.permission(me, .{ .mode = 0o607, .uid = 1, .gid = 100 }, RD, false));
    try expect(c.permission(me, .{ .mode = 0o640, .uid = 1, .gid = 20 }, RD, false));
    try expect(!c.permission(me, .{ .mode = 0o640, .uid = 1, .gid = 20 }, W, false));
    // Anyone else by the others'.
    try expect(c.permission(me, .{ .mode = 0o604, .uid = 1, .gid = 1 }, RD, false));
    try expect(!c.permission(me, .{ .mode = 0o640, .uid = 1, .gid = 1 }, RD, false));
    // A directory searched by its execute bits.
    try expect(c.permission(me, .{ .mode = 0o711, .uid = 1, .gid = 1 }, X, true));
    try expect(!c.permission(me, .{ .mode = 0o700, .uid = 1, .gid = 1 }, X, true));
    // The filesystem user and group decide, not the effective ones.
    const fs_other = who(.{ 1000, 1000, 1000, 2000 }, .{ 100, 100, 100, 200 });
    try expect(!c.permission(.{ .cred = &fs_other, .groups = &.{} }, .{ .mode = 0o600, .uid = 1000, .gid = 1 }, RD, false));
    try expect(c.permission(.{ .cred = &fs_other, .groups = &.{} }, .{ .mode = 0o060, .uid = 1, .gid = 200 }, RD | W, false));
    // User 0: anything read and written, a directory searched, but a
    // file run only with one of its execute bits.
    const root: c.Cred = .{};
    const r0: c.Who = .{ .cred = &root, .groups = &.{} };
    try expect(c.permission(r0, .{ .mode = 0, .uid = 1, .gid = 1 }, RD | W, false));
    try expect(c.permission(r0, .{ .mode = 0, .uid = 1, .gid = 1 }, RD | W | X, true));
    try expect(!c.permission(r0, .{ .mode = 0o644, .uid = 0, .gid = 0 }, X, false));
    try expect(c.permission(r0, .{ .mode = 0o601, .uid = 1, .gid = 1 }, X, false));
    // `CAP_DAC_READ_SEARCH` alone: reading, and a directory's search; not
    // a request with a write in it.
    var rs = u;
    rs.effective = c.bit(.dac_read_search);
    const rsw: c.Who = .{ .cred = &rs, .groups = &.{} };
    try expect(c.permission(rsw, .{ .mode = 0, .uid = 1, .gid = 1 }, RD, false));
    try expect(!c.permission(rsw, .{ .mode = 0, .uid = 1, .gid = 1 }, X, false));
    try expect(c.permission(rsw, .{ .mode = 0, .uid = 1, .gid = 1 }, RD | X, true));
    try expect(!c.permission(rsw, .{ .mode = 0o002, .uid = 1, .gid = 1 }, RD | W, false));
    // User 0 with no capabilities left is anyone.
    var bare = root;
    bare.effective = 0;
    try expect(!c.permission(.{ .cred = &bare, .groups = &.{} }, .{ .mode = 0o700, .uid = 1, .gid = 1 }, RD, false));
    try expect(c.permission(.{ .cred = &bare, .groups = &.{} }, .{ .mode = 0o700, .uid = 0, .gid = 1 }, RD, false));
    // So nothing need be read for user 0's reads, writes and searches;
    // for running a file, always.
    try expect(c.allowedAnyway(&root, RD | W, false) and c.allowedAnyway(&root, X, true));
    try expect(!c.allowedAnyway(&root, X, false) and !c.allowedAnyway(&u, RD, false));
    try expect(c.allowedAnyway(&rs, X, true) and !c.allowedAnyway(&rs, W | X, true));
}

test "a sticky directory: a name removed by its file's owner, the directory's, or with CAP_FOWNER (exhaustive)" {
    for (0..4) |me| for (0..4) |dir_owner| for (0..4) |file_owner| for ([_]u32{ 0o777, 0o1777 }) |mode| for ([_]bool{ false, true }) |fowner| {
        var cr = user(@intCast(me), 7);
        cr.effective = if (fowner) c.bit(.fowner) else 0;
        const dir: c.Attrs = .{ .mode = mode, .uid = @intCast(dir_owner), .gid = 7 };
        // unlink(2): "EPERM ... The directory containing pathname has
        // the sticky bit set and the process's effective UID [its
        // filesystem one] is neither the UID of the file to be deleted
        // nor that of the directory containing it, and the process is
        // not privileged (CAP_FOWNER)".
        const want = mode & 0o1000 == 0 or me == file_owner or me == dir_owner or fowner;
        try expectEqual(want, c.mayUnlinkIn(&cr, dir, @intCast(file_owner)));
    };
    // The filesystem user decides.
    const fs_other = who(.{ 1, 1, 1, 2 }, .{ 1, 1, 1, 1 });
    try expect(!c.mayUnlinkIn(&fs_other, .{ .mode = 0o1777, .uid = 0, .gid = 0 }, 1));
    try expect(c.mayUnlinkIn(&fs_other, .{ .mode = 0o1777, .uid = 0, .gid = 0 }, 2));
}

test "access asks by the real IDs, with user 0's capabilities only for a real user 0 (access(2))" {
    // A set-user-ID program of user 0 run by user 1000: its effective
    // user 0 can read anything, access(2) by the real user cannot.
    const root: c.Cred = .{};
    var setuid = c.withUids(&root, .{ 1000, 0, 0, 0 });
    setuid.gid = .{ 100, 100, 100, 100 };
    const by = c.forAccess(&setuid);
    try expectEqual(@as(u32, 1000), by.uid[F]);
    try expectEqual(@as(u32, 100), by.gid[F]);
    try expectEqual(@as(c.Caps, 0), by.effective);
    try expect(c.permission(.{ .cred = &setuid, .groups = &.{} }, .{ .mode = 0o600, .uid = 0, .gid = 0 }, c.MAY_READ, false));
    try expect(!c.permission(.{ .cred = &by, .groups = &.{} }, .{ .mode = 0o600, .uid = 0, .gid = 0 }, c.MAY_READ, false));
    try expect(c.permission(.{ .cred = &by, .groups = &.{} }, .{ .mode = 0o600, .uid = 1000, .gid = 0 }, c.MAY_READ, false));
    // The other way: a real user 0 that took another effective user has
    // user 0's permitted capabilities back for the asking.
    var down = c.withUids(&root, .{ 0, 1000, 0, 1000 });
    try expectEqual(@as(c.Caps, 0), down.effective);
    const up = c.forAccess(&down);
    try expectEqual(@as(u32, 0), up.uid[F]);
    try expectEqual(down.permitted, up.effective);
    // With `SECURE_NO_SETUID_FIXUP` the capabilities stay as they are.
    down.securebits = c.SECURE.NO_SETUID_FIXUP;
    down.effective = c.bit(.chown);
    try expectEqual(c.bit(.chown), c.forAccess(&down).effective);
    // An ordinary user: the same.
    const u = user(1000, 100);
    const unchanged = c.forAccess(&u);
    try expect(std.meta.eql(u, unchanged));
}

test "a file's times: named only by its owner or with CAP_FOWNER" {
    const u = user(1000, 100);
    try expect(c.ownerOrCapable(&u, 1000));
    try expect(!c.ownerOrCapable(&u, 1001));
    var fowner = u;
    fowner.effective = c.bit(.fowner);
    try expect(c.ownerOrCapable(&fowner, 1001));
    const root: c.Cred = .{};
    try expect(c.ownerOrCapable(&root, 1001));
}

/// A hard link with `fs.protected_hardlinks` 1, from proc(5): "hardlinks
/// cannot be created by users if they do not already own the source
/// file, or do not have read/write access to it"; and from Linux's
/// `may_linkat` and `safe_hardlink_source`, where proc(5) is silent: the
/// owner is the filesystem user, `CAP_FOWNER` counts as owning it, and a
/// source that is not a regular file, is set-user-ID, or is set-group-ID
/// and runnable by its group is never safe.
fn modelLink(cr: *const c.Cred, groups: []const u32, a: c.Attrs, regular: bool) bool {
    if (cr.uid[F] == a.uid or c.capable(cr, .fowner)) return true;
    if (!regular or a.mode & 0o4000 != 0 or a.mode & 0o2010 == 0o2010) return false;
    return modelPermission(cr, groups, a, c.MAY_READ | c.MAY_WRITE, false);
}

test "a hard link to another's file as fs.protected_hardlinks has it (proc(5), exhaustive over the bits)" {
    const caps = [_]c.Cap{ .fowner, .dac_override, .dac_read_search };
    const group_lists = [_][]const u32{ &.{}, &.{2} };
    var cases: usize = 0;
    for (0..3) |fuid| for (0..3) |fgid| for (0..3) |me| for (0..3) |my_group| for (group_lists) |groups| for (0..8) |cap_set| {
        var cr = who(.{ 5, 5, 5, @intCast(me) }, .{ 5, 5, 5, @intCast(my_group) });
        cr.effective = spread(cap_set, &caps);
        for (0..0o10000) |mode| for ([_]bool{ false, true }) |regular| {
            const a: c.Attrs = .{ .mode = @intCast(mode), .uid = @intCast(fuid), .gid = @intCast(fgid) };
            const got = c.mayLink(.{ .cred = &cr, .groups = groups }, a, regular);
            if (got != modelLink(&cr, groups, a, regular)) {
                std.debug.print("mode {o} owner {d}:{d} caller {d}:{d} groups {any} caps {b} regular {}: {}\n", .{ mode, fuid, fgid, me, my_group, groups, cr.effective, regular, got });
                return error.TestUnexpectedResult;
            }
            cases += 1;
        };
    };
    try expect(cases > 1_000_000);
}

test "hard links, written out: one's own anything, another's only if read and written, never a set-ID program" {
    const u = user(1000, 100);
    const me: c.Who = .{ .cred = &u, .groups = &.{} };
    // Its own, whatever the bits.
    try expect(c.mayLink(me, .{ .mode = 0, .uid = 1000, .gid = 1 }, true));
    try expect(c.mayLink(me, .{ .mode = 0o4755, .uid = 1000, .gid = 1 }, false));
    // Another's: read and written by the caller.
    try expect(c.mayLink(me, .{ .mode = 0o666, .uid = 0, .gid = 0 }, true));
    try expect(!c.mayLink(me, .{ .mode = 0o644, .uid = 0, .gid = 0 }, true)); // `/etc/passwd`
    try expect(!c.mayLink(me, .{ .mode = 0o646, .uid = 0, .gid = 0 }, false)); // a FIFO, a device
    // A set-user-ID program, and a set-group-ID one its group runs, never;
    // set-group-ID without the group's execute bit (mandatory locking) is
    // a plain file.
    try expect(!c.mayLink(me, .{ .mode = 0o4666, .uid = 0, .gid = 0 }, true));
    try expect(!c.mayLink(me, .{ .mode = 0o2676, .uid = 0, .gid = 0 }, true));
    try expect(c.mayLink(me, .{ .mode = 0o2666, .uid = 0, .gid = 0 }, true));
    // `CAP_FOWNER` owns everything; `CAP_DAC_OVERRIDE` reads and writes
    // everything, but a set-user-ID program is still not safe.
    var fowner = u;
    fowner.effective = c.bit(.fowner);
    try expect(c.mayLink(.{ .cred = &fowner, .groups = &.{} }, .{ .mode = 0o4755, .uid = 0, .gid = 0 }, true));
    var dac = u;
    dac.effective = c.bit(.dac_override);
    try expect(c.mayLink(.{ .cred = &dac, .groups = &.{} }, .{ .mode = 0o600, .uid = 0, .gid = 0 }, true));
    try expect(!c.mayLink(.{ .cred = &dac, .groups = &.{} }, .{ .mode = 0o4755, .uid = 0, .gid = 0 }, true));
    // User 0 with its capabilities: anything.
    const root: c.Cred = .{};
    try expect(c.mayLink(.{ .cred = &root, .groups = &.{} }, .{ .mode = 0o4755, .uid = 1, .gid = 1 }, false));
}

test "a link at a path's end in a sticky directory others write, as fs.protected_symlinks has it (proc(5), exhaustive)" {
    for (0..4) |me| for (0..4) |dir_owner| for (0..4) |link_owner| for ([_]bool{ false, true }) |caps| for (0..0o10000) |mode| {
        var cr = user(@intCast(me), 7);
        cr.effective = if (caps) ALL else 0;
        const dir: c.Attrs = .{ .mode = @intCast(mode), .uid = @intCast(dir_owner), .gid = 7 };
        // proc(5): "symlinks are permitted to be followed only when
        // outside a sticky world-writable directory, or when the uid of
        // the symlink and follower match, or when the directory owner
        // matches the symlink's owner". No capability is named, and Linux
        // asks none (`may_follow_link`); the follower is its filesystem
        // user.
        const sticky_world_writable = mode & 0o1000 != 0 and mode & 0o002 != 0;
        const want = !sticky_world_writable or me == link_owner or dir_owner == link_owner;
        try expectEqual(want, c.mayFollowLink(&cr, dir, @intCast(link_owner)));
        // The owner is asked only where it can matter.
        try expectEqual(sticky_world_writable, c.linkOwnerAsked(@intCast(mode)));
    };
    // The filesystem user decides, not the effective one.
    const fs_other = who(.{ 1, 1, 1, 2 }, .{ 1, 1, 1, 1 });
    try expect(!c.mayFollowLink(&fs_other, .{ .mode = 0o1777, .uid = 0, .gid = 0 }, 1));
    try expect(c.mayFollowLink(&fs_other, .{ .mode = 0o1777, .uid = 0, .gid = 0 }, 2));
    // User 0 is refused another's link in `/tmp`.
    const root: c.Cred = .{};
    try expect(!c.mayFollowLink(&root, .{ .mode = 0o1777, .uid = 0, .gid = 0 }, 1000));
}

/// ptrace(2), "Ptrace access mode checking", for
/// `PTRACE_MODE_READ_FSCREDS`: (1) the same thread group is always
/// allowed; (2) with `FSCREDS` the caller's filesystem user and group are
/// used; (3) "deny access if neither of the following is true: the real,
/// effective, and saved-set user IDs of the target match the caller's
/// user ID, and the real, effective, and saved-set group IDs of the
/// target match the caller's group ID; the caller has the
/// CAP_SYS_PTRACE capability"; (4) "deny access if the target process
/// "dumpable" attribute has a value other than 1 (SUID_DUMP_USER), and
/// the caller does not have the CAP_SYS_PTRACE capability". (No LSM.)
fn modelTrace(caller: *const c.Cred, target: *const c.Cred, same_group: bool, dumpable: bool) bool {
    if (same_group) return true;
    const t = target;
    const uids = t.uid[R] == caller.uid[F] and t.uid[E] == caller.uid[F] and t.uid[S] == caller.uid[F];
    const gids = t.gid[R] == caller.gid[F] and t.gid[E] == caller.gid[F] and t.gid[S] == caller.gid[F];
    const cap = c.capable(caller, .sys_ptrace);
    if (!(uids and gids) and !cap) return false;
    if (!dumpable and !cap) return false;
    return true;
}

test "who may read what /proc shows only to a tracer is ptrace(2)'s READ_FSCREDS check (exhaustive over small IDs)" {
    var cases: usize = 0;
    for (0..27) |tu| for (0..8) |tg| for (0..3) |fsuid| for (0..2) |fsgid| for (0..2) |cap| for (0..2) |same_group| for (0..2) |dumpable| {
        const target = who(.{ @intCast(tu % 3), @intCast(tu / 3 % 3), @intCast(tu / 9), 0 }, .{ @intCast(tg & 1), @intCast(tg >> 1 & 1), @intCast(tg >> 2), 0 });
        // The caller's real, effective and saved IDs are not asked: 2
        // and 1, which never match alone.
        var caller = who(.{ 2, 2, 2, @intCast(fsuid) }, .{ 1, 1, 1, @intCast(fsgid) });
        caller.effective = if (cap == 1) c.bit(.sys_ptrace) else 0;
        const got = c.mayTraceRead(&caller, &target, same_group == 1, dumpable == 1);
        if (got != modelTrace(&caller, &target, same_group == 1, dumpable == 1)) {
            std.debug.print("target {any}/{any} caller fs {d}:{d} cap {d} same_group {d} dumpable {d}: {}\n", .{ target.uid, target.gid, fsuid, fsgid, cap, same_group, dumpable, got });
            return error.TestUnexpectedResult;
        }
        cases += 1;
    };
    try expect(cases == 27 * 8 * 3 * 2 * 2 * 2 * 2);
    // Written out: a user reads its own processes' and not another's; a
    // set-user-ID program it runs (saved user 0) not; nothing not
    // dumpable; user 0 everything.
    const u = user(1000, 100);
    const mine = user(1000, 100);
    try expect(c.mayTraceRead(&u, &mine, false, true));
    try expect(!c.mayTraceRead(&u, &mine, false, false));
    try expect(c.mayTraceRead(&u, &mine, true, false));
    try expect(!c.mayTraceRead(&u, &user(1001, 100), false, true));
    try expect(!c.mayTraceRead(&u, &who(.{ 1000, 0, 0, 0 }, .{ 100, 100, 100, 100 }), false, true));
    const root: c.Cred = .{};
    try expect(c.mayTraceRead(&root, &u, false, false));
    // User 0 without `CAP_SYS_PTRACE` is a user like any other.
    var bare = root;
    bare.effective = ALL & ~c.bit(.sys_ptrace);
    try expect(!c.mayTraceRead(&bare, &u, false, true));
    try expect(c.mayTraceRead(&bare, &root, false, true));
}
