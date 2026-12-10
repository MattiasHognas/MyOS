//! Who a process is, as Linux has it (credentials(7)): a real, an
//! effective, a saved and a filesystem user, the same four of the group,
//! and supplementary groups; and the rules by which the `set*id` calls,
//! `setgroups` and `execve` change them, and by which one process may
//! signal another. Linux's model whole, enforced; views and rights are a
//! layer around it that can only refuse more (`docs/decisions.md`, "Two
//! layers").
//!
//! Each rule is Linux's, from `kernel/sys.c`, `kernel/signal.c` and
//! `security/commoncap.c`: what an unprivileged caller may change, what
//! the privileged one may, and what happens to the saved and filesystem
//! IDs on the way. A privilege is asked for by its capability (`Cap`).
//! There are no capability sets yet (VIEW-17): a process has every
//! capability Linux gives user 0, by the rule Linux keeps them by when
//! the IDs change (`capable`).
//!
//! Only the logic is here, with no kernel dependencies (tested on the
//! host, exhaustively over small sets of IDs against a table written
//! from the man pages, `tests/host/cred_test.zig`); `process.zig` keeps a
//! process's credentials and `syscall.zig` asks.

const std = @import("std");

/// The indexes of the four IDs of a kind.
pub const REAL = Cred.REAL;
pub const EFFECTIVE = Cred.EFFECTIVE;
pub const SAVED = Cred.SAVED;
pub const FS = Cred.FS;

/// -1 as an ID: "leave it" to the calls that take it so, and an ID no
/// process can have (`EINVAL` where one is asked for).
pub const NONE: u32 = 0xFFFF_FFFF;

/// The most supplementary groups a process may have (`NGROUPS_MAX`).
pub const NGROUPS_MAX = 65536;

/// The four users (or groups) of a process: real, effective, saved and
/// filesystem.
pub const Ids = [4]u32;

/// A process's users and groups. Its supplementary groups are kept apart
/// (`Groups`), shared by the processes that have the same.
pub const Cred = struct {
    uid: Ids = .{ 0, 0, 0, 0 },
    gid: Ids = .{ 0, 0, 0, 0 },

    pub const REAL = 0;
    pub const EFFECTIVE = 1;
    pub const SAVED = 2;
    pub const FS = 3;
};

pub const Error = error{
    /// -1 where an ID is needed (`EINVAL`).
    Invalid,
    /// A change the caller's privilege does not allow (`EPERM`).
    NotPermitted,
};

/// Linux's privileges that decide something here. Those of the files
/// (`FS_CAPS`) follow the filesystem user; the others the effective one.
pub const Cap = enum {
    chown,
    dac_override,
    dac_read_search,
    fowner,
    fsetid,
    kill,
    setgid,
    setuid,
    mknod,
    linux_immutable,
};

/// The capabilities Linux takes from a process when its filesystem user
/// stops being 0 and gives back when it is 0 again (`CAP_FS_MASK`).
fn isFsCap(cap: Cap) bool {
    return switch (cap) {
        .chown, .dac_override, .dac_read_search, .fowner, .fsetid, .mknod, .linux_immutable => true,
        .kill, .setgid, .setuid => false,
    };
}

/// Whether a process with `c` has `cap`. With no capability sets of its
/// own (VIEW-17) a process has what Linux leaves user 0 when the
/// `set*id` calls change its IDs (capabilities(7), "Effect of user ID
/// changes on capabilities"): every capability while its effective user
/// is 0, and those of the files while its filesystem user is 0. That is
/// exact for a process that has not used `capset`, `PR_SET_KEEPCAPS` or
/// the secure bits: its permitted set is whole while one of its real,
/// effective and saved users is 0, the effective set is the permitted
/// one while the effective user is 0 and empty when it is not, and a
/// filesystem user that is 0 can only be had with a permitted set that
/// is whole, whose file capabilities `setfsuid(0)` makes effective.
pub fn capable(c: *const Cred, cap: Cap) bool {
    return if (isFsCap(cap)) c.uid[FS] == 0 else c.uid[EFFECTIVE] == 0;
}

/// Whether `id` is one of `old`'s real, effective or saved IDs.
fn held(old: Ids, id: u32) bool {
    return id == old[REAL] or id == old[EFFECTIVE] or id == old[SAVED];
}

/// `setuid(id)` (and `setgid`), with `privileged` the caller's
/// `CAP_SETUID` (`CAP_SETGID`): privileged, all four become `id`;
/// otherwise `id` must be the real or the saved one, and becomes the
/// effective and filesystem one. -1 is `error.Invalid`.
pub fn set(old: Ids, privileged: bool, id: u32) Error!Ids {
    if (id == NONE) return error.Invalid;
    if (privileged) return .{ id, id, id, id };
    if (id != old[REAL] and id != old[SAVED]) return error.NotPermitted;
    return .{ old[REAL], id, old[SAVED], id };
}

/// `setreuid(r, e)` (and `setregid`), -1 leaving one as it is. Without
/// the privilege the real one may become the real or effective one, the
/// effective one the real, effective or saved one. The saved one becomes
/// the new effective one when the real one is given, or the effective
/// one is given and is not the old real one; the filesystem one is the
/// new effective one.
pub fn setRe(old: Ids, privileged: bool, r: u32, e: u32) Error!Ids {
    var new = old;
    if (r != NONE) {
        if (!privileged and r != old[REAL] and r != old[EFFECTIVE]) return error.NotPermitted;
        new[REAL] = r;
    }
    if (e != NONE) {
        if (!privileged and !held(old, e)) return error.NotPermitted;
        new[EFFECTIVE] = e;
    }
    if (r != NONE or (e != NONE and e != old[REAL])) new[SAVED] = new[EFFECTIVE];
    new[FS] = new[EFFECTIVE];
    return new;
}

/// `setresuid(r, e, s)` (and `setresgid`), -1 leaving one as it is.
/// Without the privilege each one given must be one of the real,
/// effective and saved ones. The filesystem one is the new effective
/// one, unless nothing changes at all (each given one is what it is now,
/// and an effective one given is the filesystem one too): then nothing
/// is changed, as on Linux, which returns before.
pub fn setRes(old: Ids, privileged: bool, r: u32, e: u32, s: u32) Error!Ids {
    if ((r == NONE or r == old[REAL]) and
        (e == NONE or (e == old[EFFECTIVE] and e == old[FS])) and
        (s == NONE or s == old[SAVED])) return old;
    if (!privileged) {
        for ([_]u32{ r, e, s }) |id| if (id != NONE and !held(old, id)) return error.NotPermitted;
    }
    var new = old;
    if (r != NONE) new[REAL] = r;
    if (e != NONE) new[EFFECTIVE] = e;
    if (s != NONE) new[SAVED] = s;
    new[FS] = new[EFFECTIVE];
    return new;
}

/// `setfsuid(id)` (and `setfsgid`): the filesystem one becomes `id` if
/// it is the real, effective, saved or filesystem one, or with the
/// privilege; otherwise, and for -1, nothing changes. Never an error:
/// the call returns the old filesystem ID either way.
pub fn setFs(old: Ids, privileged: bool, id: u32) Ids {
    if (id == NONE) return old;
    if (!privileged and !held(old, id) and id != old[FS]) return old;
    var new = old;
    new[FS] = id;
    return new;
}

/// Whether a change from `old` to `new` makes the process no longer
/// dumpable (Linux's `commit_creds`: an effective or filesystem user or
/// group that changed).
pub fn identityChanged(old: *const Cred, new: *const Cred) bool {
    return old.uid[EFFECTIVE] != new.uid[EFFECTIVE] or old.gid[EFFECTIVE] != new.gid[EFFECTIVE] or
        old.uid[FS] != new.uid[FS] or old.gid[FS] != new.gid[FS];
}

/// The credentials a program `execve` starts runs under (a file without
/// the set-user-ID and set-group-ID bits, VIEW-16): the saved and
/// filesystem IDs become the effective ones, as Linux's
/// `cap_bprm_creds_from_file` sets them.
pub fn afterExec(c: Cred) Cred {
    var new = c;
    new.uid[SAVED] = c.uid[EFFECTIVE];
    new.uid[FS] = c.uid[EFFECTIVE];
    new.gid[SAVED] = c.gid[EFFECTIVE];
    new.gid[FS] = c.gid[EFFECTIVE];
    return new;
}

/// Whether a program started under `c` is started secure (`AT_SECURE`):
/// its effective user or group is not its real one.
pub fn secureExec(c: *const Cred) bool {
    return c.uid[EFFECTIVE] != c.uid[REAL] or c.gid[EFFECTIVE] != c.gid[REAL];
}

/// Whether a program started under `c` (old ones before `execve`) stays
/// dumpable: its effective user and group are its real ones (Linux's
/// `begin_new_exec`).
pub fn dumpableAfterExec(c: *const Cred) bool {
    return c.uid[EFFECTIVE] == c.uid[REAL] and c.gid[EFFECTIVE] == c.gid[REAL];
}

/// Whether a process with `sender` may send a signal to one with
/// `target` (Linux's `kill_ok_by_cred`): the sender's real or effective
/// user is the target's real or saved one, or the sender has
/// `CAP_KILL`. (`SIGCONT` within a session is allowed besides; that is
/// the caller's to know.)
pub fn maySignal(sender: *const Cred, target: *const Cred) bool {
    const s = sender.uid;
    const t = target.uid;
    if (s[EFFECTIVE] == t[SAVED] or s[EFFECTIVE] == t[REAL] or s[REAL] == t[SAVED] or s[REAL] == t[REAL]) return true;
    return capable(sender, .kill);
}

/// A list of supplementary groups, shared by the processes that have it:
/// a child gets its parent's, and `setgroups` makes a new one. Sorted, as
/// Linux keeps them (`getgroups` returns them so).
pub const Groups = struct {
    refs: std.atomic.Value(u32) = .init(1),
    ids: []u32,

    /// A list made from `list` (which is sorted in place): `error.Invalid`
    /// for more than `NGROUPS_MAX` or a -1 among them.
    pub fn make(allocator: std.mem.Allocator, list: []u32) (Error || error{OutOfMemory})!*Groups {
        try check(list);
        // Heap sort: in place, in a frame of its own size (a block sort's
        // frames are deep in a Debug build).
        std.sort.heap(u32, list, {}, std.sort.asc(u32));
        const g = try allocator.create(Groups);
        g.* = .{ .ids = list };
        return g;
    }

    /// Take a reference.
    pub fn retain(g: *Groups) void {
        _ = g.refs.fetchAdd(1, .monotonic);
    }

    /// Give a reference up; the last frees the list and its IDs.
    pub fn release(g: *Groups, allocator: std.mem.Allocator) void {
        if (g.refs.fetchSub(1, .acq_rel) != 1) return;
        allocator.free(g.ids);
        allocator.destroy(g);
    }
};

/// `error.Invalid` for a list `setgroups` refuses: more than
/// `NGROUPS_MAX`, or -1 among them.
pub fn check(list: []const u32) Error!void {
    if (list.len > NGROUPS_MAX) return error.Invalid;
    for (list) |id| if (id == NONE) return error.Invalid;
}

/// Whether the sorted `list` holds `id`.
pub fn inList(list: []const u32, id: u32) bool {
    var lo: usize = 0;
    var hi: usize = list.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (list[mid] == id) return true;
        if (list[mid] < id) lo = mid + 1 else hi = mid;
    }
    return false;
}

/// Whether a process with `c` and the sorted supplementary `groups` is
/// in the group `gid` for a file: its filesystem group, or one of its
/// supplementary groups (Linux's `in_group_p`).
pub fn inGroup(c: *const Cred, groups: []const u32, gid: u32) bool {
    return gid == c.gid[FS] or inList(groups, gid);
}

/// What a `chown` of a file owned by `owner` (user, group) to `uid` and
/// `gid` (-1: as it is) changes, or `error.NotPermitted` (Linux's
/// `chown_ok` and `chgrp_ok`): the owner (the filesystem user) may give
/// the group to its filesystem group or one of its supplementary groups
/// and keep the user; with `CAP_CHOWN` anything.
pub fn chown(c: *const Cred, groups: []const u32, owner: [2]u32, uid: u32, gid: u32) Error![2]?u32 {
    const u: ?u32 = if (uid == NONE) null else uid;
    const g: ?u32 = if (gid == NONE) null else gid;
    if (capable(c, .chown)) return .{ u, g };
    const mine = c.uid[FS] == owner[0];
    if (u) |id| if (!mine or id != owner[0]) return error.NotPermitted;
    if (g) |id| if (!mine or (id != owner[1] and !inGroup(c, groups, id))) return error.NotPermitted;
    return .{ u, g };
}
