//! Identities bound to a view: which users and groups a process in the
//! view may take (`docs/decisions.md`, and decision 1 of
//! `docs/design-beyond-linux.md`: security stays with views and rights,
//! identities are a picture programs expect). A launcher gives a server
//! its one user; then not even an effective user 0, which may take any
//! identity on Linux, can take another: `setuid`, `setgid`, the `re` and
//! `res` forms and `setgroups` fail with `EPERM` for an ID the view does
//! not list, as they would for a user without the privilege.
//!
//! A list is the IDs allowed, or any (a view that says nothing of
//! identities). It is only narrowed, as the view's paths are; and a
//! process never holds an ID its view does not allow: a narrowing must
//! keep every ID it has now (real, effective, saved, filesystem, and its
//! supplementary groups).
//!
//! Only the logic is here, with no kernel dependencies (tested on the
//! host, `tests/host/viewids_test.zig`); `view.zig` keeps the lists in a
//! view, `process.zig` checks a change of identity against them.

const std = @import("std");

/// The most IDs of each kind a view lists.
pub const MAX = 16;

/// IDs a view allows: some, or any.
pub const List = struct {
    /// No list: every ID.
    any: bool = true,
    n: u8 = 0,
    ids: [MAX]u32 = @splat(0),

    /// Whether `id` is allowed.
    pub fn has(l: *const List, id: u32) bool {
        if (l.any) return true;
        return std.mem.indexOfScalar(u32, l.ids[0..l.n], id) != null;
    }

    fn of(ids: []const u32) List {
        var l: List = .{ .any = false, .n = @intCast(ids.len) };
        @memcpy(l.ids[0..ids.len], ids);
        return l;
    }
};

/// The users and groups a view allows.
pub const Ids = struct {
    users: List = .{},
    groups: List = .{},
};

pub const Error = error{
    /// None of a kind, or more than `MAX`.
    Invalid,
    /// An ID the old lists do not allow.
    Wider,
    /// An ID the process holds now that the new lists leave out.
    Held,
};

/// The IDs a process holds: real, effective, saved and filesystem user
/// and group (`cred.zig`), and its supplementary groups.
pub const Held = struct {
    uid: [4]u32,
    gid: [4]u32,
    groups: []const u32,
};

/// Whether every ID of `h` is allowed by `ids`.
pub fn allowsAll(ids: *const Ids, h: Held) bool {
    for (h.uid) |id| if (!ids.users.has(id)) return false;
    for (h.gid) |id| if (!ids.groups.has(id)) return false;
    for (h.groups) |id| if (!ids.groups.has(id)) return false;
    return true;
}

/// The lists `users` and `groups`, made from `old` (the view's now):
/// `error.Wider` if either allows an ID `old` does not, `error.Held` if
/// the process (`now`) holds one they leave out, `error.Invalid` for an
/// empty list or one of more than `MAX`.
pub fn narrow(old: *const Ids, users: []const u32, groups: []const u32, now: Held) Error!Ids {
    if (users.len == 0 or users.len > MAX or groups.len == 0 or groups.len > MAX) return error.Invalid;
    for (users) |id| if (!old.users.has(id)) return error.Wider;
    for (groups) |id| if (!old.groups.has(id)) return error.Wider;
    const new: Ids = .{ .users = .of(users), .groups = .of(groups) };
    if (!allowsAll(&new, now)) return error.Held;
    return new;
}
