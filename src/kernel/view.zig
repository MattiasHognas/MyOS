//! Views: the part of the filesystem a process can name.
//!
//! A view is a set of paths (prefixes): what is under one of them is there
//! for the process, and so is each directory on the way to one (`/`,
//! `/usr` for `/usr/lib`), to walk through and list; nothing else is, not
//! even to know it exists (`ENOENT`). A process with no view (`null`) sees
//! everything. A child gets its parent's view, `execve` keeps it, and a
//! process can only narrow its own (`narrow`): never see more than it did
//! (`docs/design-beyond-linux.md`, decision 1; Plan 9's namespaces). Paths
//! are the same inside a view as outside it: a view hides, it does not
//! move (a directory shown as another, as `chroot` does, is a later step).
//!
//! Every path a process gives is looked at after `..` is resolved, at
//! every symbolic link on the way and at its end (`syscall.Path`,
//! `vfs.followLinks`), so neither `..` nor a link leads out. A directory
//! open already is a capability, as in Capsicum: what is beneath it can be
//! opened relative to it, wherever it is.
//!
//! A view also says which users and groups a process in it may take
//! (`viewids.zig`; any, unless narrowed with `narrowIds`), and decides
//! which abstract Unix-domain names it reaches (`reaches`).
//!
//! A view is never changed once made. A narrower one keeps the one it
//! narrowed (`parent`), so that a thread still looking at the old one in
//! the middle of a system call is safe without a lock: views go when the
//! process does.

const std = @import("std");

const heap = @import("heap.zig");
const viewids = @import("viewids.zig");

pub const View = struct {
    refs: std.atomic.Value(u32) = .init(1),
    /// Normalized absolute paths, none ending in `/` (but `/` itself).
    prefixes: []const []const u8,
    /// The view it narrowed, kept while this one is (see the top).
    parent: ?*View = null,
    /// What `prefixes` is kept in; empty for a view that has its
    /// parent's paths (`narrowIds`).
    storage: []u8,
    list: [][]const u8,
    /// The users and groups a process in it may take.
    ids: viewids.Ids = .{},
};

/// The paths of a view made from no view: everything.
const everything = [_][]const u8{"/"};

/// True if `path` is `prefix` or under it.
pub fn within(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, prefix, "/")) return true;
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

/// Whether a process with view `v` can name `path` (normalized,
/// absolute): under one of its paths, or a directory on the way to one.
pub fn sees(v: ?*const View, path: []const u8) bool {
    const view = v orelse return true;
    for (view.prefixes) |p| {
        if (within(path, p)) return true;
        if (within(p, path)) return true; // on the way to it
    }
    return false;
}

/// Whether a process with view `from` reaches what a process with view
/// `made` made that has no path (a socket's abstract name,
/// `unix.zig`): one with no view reaches everything; one with a view
/// reaches what was made in that same view or in one narrowed from it
/// (directly or further down), never what was made in a wider one, a
/// sibling, or with no view. As Landlock's scope for abstract sockets:
/// each narrowing is a view of its own (`narrow`), so a process that
/// narrows leaves behind what its old view's other processes made.
/// Safe without a lock: a view keeps the one it narrowed.
pub fn reaches(from: ?*const View, made: ?*const View) bool {
    const outer = from orelse return true;
    var at = made;
    while (at) |v| : (at = v.parent) {
        if (v == outer) return true;
    }
    return false;
}

/// Whether everything of `wanted` is in `v` (under one of its paths, not
/// only on the way): what a narrowing may keep.
fn covers(v: ?*const View, wanted: []const u8) bool {
    const view = v orelse return true;
    for (view.prefixes) |p| {
        if (within(wanted, p)) return true;
    }
    return false;
}

pub const Error = error{ OutOfMemory, Wider };

/// A view of `paths` (normalized, absolute), made from `old` (the
/// process's now; null: everything): `error.Wider` if any of them is not
/// all in `old`. The new view keeps `old` (see the top).
pub fn narrow(old: ?*View, paths: []const []const u8) Error!*View {
    var bytes: usize = 0;
    for (paths) |p| {
        if (!covers(old, p)) return error.Wider;
        bytes += p.len;
    }
    const storage = try heap.allocator.alloc(u8, bytes);
    errdefer heap.allocator.free(storage);
    const list = try heap.allocator.alloc([]const u8, paths.len);
    errdefer heap.allocator.free(list);
    const v = try heap.allocator.create(View);
    var at: usize = 0;
    for (paths, 0..) |p, i| {
        @memcpy(storage[at..][0..p.len], p);
        list[i] = storage[at..][0..p.len];
        at += p.len;
    }
    if (old) |o| retain(o);
    v.* = .{ .prefixes = list, .parent = old, .storage = storage, .list = list, .ids = if (old) |o| o.ids else .{} };
    return v;
}

pub const IdsError = viewids.Error || error{OutOfMemory};

/// A view with the same paths as `old` (null: everything) whose users
/// and groups are only `users` and `groups` (`viewids.narrow`: never
/// wider than `old`'s, and holding every ID of `now`). It is a view of
/// its own, narrowed from `old` (for `reaches`), and keeps `old`.
pub fn narrowIds(old: ?*View, users: []const u32, groups: []const u32, now: viewids.Held) IdsError!*View {
    const ids = try viewids.narrow(if (old) |o| &o.ids else &.{}, users, groups, now);
    const v = try heap.allocator.create(View);
    if (old) |o| retain(o);
    // The paths are `old`'s, kept by it while this view keeps it.
    v.* = .{ .prefixes = if (old) |o| o.prefixes else &everything, .parent = old, .storage = &.{}, .list = &.{}, .ids = ids };
    return v;
}

/// Whether a process with view `v` may take the IDs `h`.
pub fn allowsIds(v: ?*const View, h: viewids.Held) bool {
    const view = v orelse return true;
    return viewids.allowsAll(&view.ids, h);
}

pub fn retain(v: *View) void {
    _ = v.refs.fetchAdd(1, .monotonic);
}

pub fn release(v: *View) void {
    var at: ?*View = v;
    while (at) |one| {
        if (one.refs.fetchSub(1, .acq_rel) != 1) return;
        at = one.parent;
        heap.allocator.free(one.storage);
        heap.allocator.free(one.list);
        heap.allocator.destroy(one);
    }
}
