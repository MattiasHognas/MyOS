//! Views: the part of the filesystem a process can name.
//!
//! A view is a set of paths (prefixes): what is under one of them is there
//! for the process, and so is each directory on the way to one (`/`,
//! `/usr` for `/usr/lib`), to walk through and list; nothing else is, not
//! even to know it exists (`ENOENT`). A process with no view (`null`) sees
//! everything. A child gets its parent's view, `execve` keeps it, and a
//! process can only narrow its own (`narrow`): never see more than it did
//! (`docs/decisions.md`, "Security by design"; Plan 9's namespaces).
//!
//! A view can also have a root: a directory it shows as `/` (`root`, the
//! path it is in the one tree of mounts), as `chroot` and `pivot_root`
//! make one, and a launcher's `myos_view_move`. A process in it names
//! paths from that directory; the kernel keeps the paths they are (a
//! working directory, an open directory's path, a view's paths) and
//! shows them back from the root (`shownOf`). The root only says what a
//! name means: what a process reaches is still the view's paths, made
//! from the old view's (`keptUnder`), so a view with a root never
//! reaches more than the one it was made from. A view narrowed from one
//! with a root has that root, and its paths are given from it
//! (`syscall.zig` makes them the paths they are). What is shown at other
//! places below the root is mounted there (`vfs.bind`), in the view's
//! own mount table.
//!
//! Every path a process gives is looked at after `..` is resolved, at
//! every symbolic link on the way and at its end (`syscall.Path`,
//! `vfs.walk`), so neither `..` nor a link leads out. A directory
//! open already is a capability, as in Capsicum: what is beneath it can be
//! opened relative to it, wherever it is.
//!
//! A view also says which users and groups a process in it may take
//! (`viewids.zig`; any, unless narrowed with `narrowIds`), decides which
//! abstract Unix-domain names it reaches (`reaches`), and says which it
//! may bind (`allowsName`; any, unless narrowed with `narrowNames`).
//!
//! A view can also have a write limit (`writes`): the paths below which
//! its processes may change anything; elsewhere a change is refused as on
//! a read-only mount (`EROFS`, `mayChange`, through `vfs`'s write-limit
//! hook). Only a profile sets one (`applied`, `profile_apply.zig`), and
//! a view made from one with a limit keeps it.
//!
//! A view also says which mount table its processes see
//! (`mounttable.zig`): the one of the view it was made from (an ancestor,
//! `owner`), or the machine's, until a process in it mounts or unmounts
//! something; then a copy of its own (`ownTable`), which views made from
//! it later see too, and which goes with it (`vfs.dropTable`). The
//! view's paths stay the outer limit of what any mount in it shows: the
//! walk asks them of every name whatever is mounted there.
//!
//! A view is never changed once made, but for that: which table it sees,
//! and the table's members (and `stacked`, which one `umount2` after
//! `pivot_root(".", ".")` takes). A narrower one keeps the one it narrowed
//! (`parent`), so that a thread still looking at the old one in the
//! middle of a system call is safe without a lock (and so is a table an
//! ancestor owns): views go when the process does.
//!
//! So a root is never changed in a view either: `pivot_root`, which on
//! Linux gives every process of the mount namespace the new root, changes
//! the caller's table where it is (a table that is a view's own; the
//! machine's is never pivoted: the caller gets a copy first) and gives
//! each process and thread that sees that table, and had the old root, a
//! view made from its own with the new one (`pivoted`,
//! `process.pivotBegin`). Such a view is in the table as the one it was
//! made from was (`View.member`): what its processes mount later is the
//! table's, seen by the others.
//!
//! What gives a process a view made from the one it had, and what copies
//! a table, is one at a time with a `pivot_root` (`gate`): a pivot makes
//! the views of all the table's processes first, then changes the table,
//! then puts them in, and nothing it has not seen may come between.

const std = @import("std");

const heap = @import("heap.zig");
const vfs = @import("vfs.zig");
const mounttable = vfs.mounttable;
const viewids = @import("viewids.zig");
const Mutex = @import("sync/mutex.zig").Mutex;

/// Held by a `pivot_root` from before it looks at the views of its
/// table's processes until each has its new one, and by whatever would
/// change what it looked at: a process given a view made from the one it
/// had (a narrowing, `chroot`: `process.swapView`, `process.narrowAll`),
/// and a table copied (`unshared`, `ownTable`). May be slept on: taken
/// with no other lock held, before the process tree's.
pub var gate: Mutex = .{};

/// A pair of `myos_view_move`: a path shown, and the path it is.
pub const Move = struct {
    shown: []const u8,
    real: []const u8,
};

/// The most pairs `myos_view_move` takes.
pub const MOVES_MAX = 16;

/// What a process may name: the paths it sees and the abstract socket
/// names, narrowed from its parent's view.
pub const View = struct {
    refs: std.atomic.Value(u32) = .init(1),
    /// Normalized absolute paths, none ending in `/` (but `/` itself),
    /// as the paths they are (not from the view's root).
    prefixes: []const []const u8,
    /// The directory it shows as `/`, as the path it is; empty: the
    /// tree's own. A view narrowed from this one has it too, kept by
    /// `parent` or its own (`root_storage`).
    root: []const u8 = "",
    root_storage: []u8 = &.{},
    /// Of the view whose table it is (`owner`): the root a `pivot_root`
    /// of the table took the place of is still mounted on top of the
    /// new one, at the same place (`pivot_root(".", ".")`), until an
    /// `umount2` by one of the table's processes that got that root
    /// (`under_old`) takes it away (`takeStacked`). Nothing is seen of
    /// it: a walk from the root does not go into what is mounted on the
    /// root itself, as on Linux.
    stacked: std.atomic.Value(bool) = .init(false),
    /// Its root is one a `pivot_root(".", ".")` of the table it sees
    /// gave it (`pivoted`): the root `stacked` is about.
    under_old: bool = false,
    /// It is in the table it sees as the view it was made from was, which
    /// was the table's own or in it so (`pivoted`): what its processes
    /// mount, unmount and pivot changes that table, with no copy made
    /// (`ownTable`).
    member: bool = false,
    /// The view it narrowed, kept while this one is (see the top).
    parent: ?*View = null,
    /// What `prefixes` is kept in; empty for a view that has its
    /// parent's paths (`narrowIds`).
    storage: []u8,
    list: [][]const u8,
    /// The users and groups a process in it may take.
    ids: viewids.Ids = .{},
    /// The abstract Unix-domain names a process in it may bind: any
    /// (`null`), or those that begin with one of these (`narrowNames`;
    /// none: it may bind none). A view narrowed from this one has these
    /// too, kept by `parent` or its own (`names_storage`).
    names: ?[]const []const u8 = null,
    names_storage: []u8 = &.{},
    names_list: [][]const u8 = &.{},
    /// Set-user-ID and set-group-ID bits count for nothing in a process
    /// with it, as under a mount with `MS_NOSUID` (`process.execCred`):
    /// it, or a view it was made from, was narrowed or moved by a caller
    /// without the privilege Linux asks for such a change (`markNosuid`).
    /// A view made from this one has it too.
    nosuid: bool = false,
    /// The view whose mount table a process in it sees (`mounttable.zig`):
    /// itself, once one of its processes mounted or unmounted something
    /// (`ownTable`); else the one the view it was made from saw (an
    /// ancestor, kept by `parent`), or none: the machine's.
    owner: std.atomic.Value(?*View) = .init(null),
    /// Its own table, once it has one (`owner` is itself).
    table: mounttable.Table = .{},
    /// It differs from the view it was made from (`parent`; none:
    /// everything) by its mount table alone (`unshared`): a mount
    /// namespace of Linux's, which confines nothing. What is asked of a
    /// view's limits is asked of the nearest one above that is not such.
    plain: bool = false,
    /// What of what it shows a process in it may change: what is under
    /// one of these paths (the paths they are), or anything (`null`). A
    /// profile's (`applied`): elsewhere the tree is to it as a read-only
    /// mount (`mayChange`, `vfs.useWriteLimit`). A view made from this one
    /// has these too, kept by `parent` or its own (`writes_storage`).
    writes: ?[]const []const u8 = null,
    writes_storage: []u8 = &.{},
    writes_list: [][]const u8 = &.{},
    /// Which application of a profile made it (`applied`; 0: none): the
    /// table's generation and the profile, so that the same one applied
    /// again (a program that runs itself, a person's shell starting a
    /// command) makes no view more.
    key: u64 = 0,
};

/// The paths a view made from `old` may change: `old`'s.
fn writesOf(old: ?*const View) ?[]const []const u8 {
    const o = old orelse return null;
    return o.writes;
}

/// Whether a process with view `v` may change what is at `path` (plain,
/// absolute, the path it is): under one of its write paths, or anywhere
/// in a view that has none.
pub fn mayChange(v: ?*const View, path: []const u8) bool {
    const view = v orelse return true;
    const list = view.writes orelse return true;
    for (list) |w| {
        if (within(path, w)) return true;
    }
    return false;
}

/// A copy of `items` in memory of its own: the bytes and the slices.
fn copyList(items: []const []const u8) error{OutOfMemory}!struct { storage: []u8, list: [][]const u8 } {
    var bytes: usize = 0;
    for (items) |p| bytes += p.len;
    const storage = try heap.allocator.alloc(u8, bytes);
    errdefer heap.allocator.free(storage);
    const list = try heap.allocator.alloc([]const u8, items.len);
    var at: usize = 0;
    for (items, 0..) |p, i| {
        @memcpy(storage[at..][0..p.len], p);
        list[i] = storage[at..][0..p.len];
        at += p.len;
    }
    return .{ .storage = storage, .list = list };
}

/// The view a profile gives a process at `execve` (`profiles.zig`),
/// made from `old` (null: everything) by the kernel: it shows `paths`,
/// lets change only what is under `writes`, and lets bind the abstract
/// names `names` (null: those of `old`). The caller has made each of
/// them no wider than `old`'s (an intersection), so it only narrows.
/// Not marked as a narrowing of the process's own (`markNosuid`): the
/// machine's profile made it. A view of its own (for `reaches`), keeps
/// `old`, sees the table `old` sees; `key` says which profile made it.
pub fn applied(old: ?*View, paths: []const []const u8, writes: []const []const u8, names: ?[]const []const u8, key: u64) error{OutOfMemory}!*View {
    const p = try copyList(paths);
    errdefer {
        heap.allocator.free(p.storage);
        heap.allocator.free(p.list);
    }
    const w = try copyList(writes);
    errdefer {
        heap.allocator.free(w.storage);
        heap.allocator.free(w.list);
    }
    const n = try copyList(names orelse &.{});
    errdefer {
        heap.allocator.free(n.storage);
        heap.allocator.free(n.list);
    }
    const v = try heap.allocator.create(View);
    if (old) |o| retain(o);
    v.* = .{
        .prefixes = p.list,
        .parent = old,
        .storage = p.storage,
        .list = p.list,
        .ids = if (old) |o| o.ids else .{},
        .root = if (old) |o| o.root else "",
        .names = if (names != null) n.list else if (old) |o| o.names else null,
        .names_storage = n.storage,
        .names_list = n.list,
        .nosuid = noSuid(old),
        .writes = w.list,
        .writes_storage = w.storage,
        .writes_list = w.list,
        .key = key,
    };
    v.owner = .init(ownerOf(old));
    return v;
}

/// The most prefixes a view's abstract names are given as, and the
/// longest of them (`sun_path` after the NUL an abstract name begins with).
pub const NAMES_MAX = 16;
pub const NAME_MAX = 107;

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
    // (A view that is only a mount table of its own reaches what the
    // one it was made from does.)
    const outer = limitOf(from) orelse return true;
    var at = made;
    while (at) |v| : (at = v.parent) {
        if (v == outer) return true;
    }
    return false;
}

/// Whether everything of `wanted` is in `v` (under one of its paths, not
/// only on the way): what a narrowing may keep.
pub fn covers(v: ?*const View, wanted: []const u8) bool {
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
    v.* = .{ .prefixes = list, .parent = old, .storage = storage, .list = list, .ids = if (old) |o| o.ids else .{}, .names = if (old) |o| o.names else null, .root = if (old) |o| o.root else "", .nosuid = noSuid(old), .writes = writesOf(old) };
    v.owner = .init(ownerOf(old));
    return v;
}

/// Whether a process with view `v` may bind the abstract name `name`
/// (the bytes after its first NUL): any, unless the view lists prefixes
/// (`narrowNames`), and then one that begins with one of them.
pub fn allowsName(v: ?*const View, name: []const u8) bool {
    const view = v orelse return true;
    const list = view.names orelse return true;
    for (list) |p| {
        if (std.mem.startsWith(u8, name, p)) return true;
    }
    return false;
}

/// A view with the same paths, users and groups as `old` (null:
/// everything) whose processes may bind only abstract Unix-domain names
/// that begin with one of `prefixes` (none: no abstract name at all).
/// `error.Wider` for a prefix `old` does not allow all of: one that
/// begins with none of `old`'s. It is a view of its own, narrowed from
/// `old` (for `reaches`), and keeps `old`.
///
/// What it is for: abstract names are one space for every view (a name
/// is no path, so a view's paths cannot hide it), and a process in a view
/// could take a well-known name before the service outside bound it, so
/// that clients connected to it instead. A launcher gives a server the
/// names it is to bind and everything else none; a view that says
/// nothing may bind any, as before.
pub fn narrowNames(old: ?*View, prefixes: []const []const u8) Error!*View {
    if (prefixes.len > NAMES_MAX) return error.Wider;
    var bytes: usize = 0;
    for (prefixes) |p| {
        // Allowed now: all of what begins with `p` is, if `p` itself
        // begins with a prefix `old` has (or `old` allows any).
        if (!allowsName(old, p)) return error.Wider;
        bytes += p.len;
    }
    const storage = try heap.allocator.alloc(u8, bytes);
    errdefer heap.allocator.free(storage);
    const list = try heap.allocator.alloc([]const u8, prefixes.len);
    errdefer heap.allocator.free(list);
    const v = try heap.allocator.create(View);
    var at: usize = 0;
    for (prefixes, 0..) |p, i| {
        @memcpy(storage[at..][0..p.len], p);
        list[i] = storage[at..][0..p.len];
        at += p.len;
    }
    if (old) |o| retain(o);
    // The paths are `old`'s, kept by it while this view keeps it.
    v.* = .{
        .prefixes = if (old) |o| o.prefixes else &everything,
        .parent = old,
        .storage = &.{},
        .list = &.{},
        .ids = if (old) |o| o.ids else .{},
        .root = if (old) |o| o.root else "",
        .names = list,
        .nosuid = noSuid(old),
        .writes = writesOf(old),
        .names_storage = storage,
        .names_list = list,
    };
    v.owner = .init(ownerOf(old));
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
    v.* = .{ .prefixes = if (old) |o| o.prefixes else &everything, .parent = old, .storage = &.{}, .list = &.{}, .ids = ids, .names = if (old) |o| o.names else null, .root = if (old) |o| o.root else "", .nosuid = noSuid(old), .writes = writesOf(old) };
    v.owner = .init(ownerOf(old));
    return v;
}

/// A view made from `old` (null: everything) whose root is the directory
/// `root` (the path it is, links followed; `/`: the tree's own), with
/// the users, groups and abstract names of `old`. What it reaches is
/// what `old` reached of what is at or below the root (`keptUnder`);
/// with `strict`, `error.Wider` if `old` does not reach all of the root
/// (`myos_view_move`; `chroot` and `pivot_root` keep what they can). A
/// view of its own, narrowed from `old` (for `reaches`), and keeps
/// `old`. It sees the table `old` saw.
pub fn rooted(old: ?*View, root: []const u8, strict: bool) Error!*View {
    return rootedAs(old, root, strict, false, false);
}

/// The view a process with the view `old` gets when the table `old` sees
/// is pivoted to `root` and its root was the old one (`pivot_root`):
/// `rooted`, in the table as `old` was (`View.member`); with `stacked`
/// (`pivot_root(".", ".")`), the root it took the place of is still on
/// top of it (`View.under_old`).
pub fn pivoted(old: *View, root: []const u8, stacked: bool) Error!*View {
    return rootedAs(old, root, false, inOwn(old), stacked);
}

fn rootedAs(old: ?*View, root: []const u8, strict: bool, member: bool, under_old: bool) Error!*View {
    if (strict and !covers(old, root)) return error.Wider;
    const old_paths: []const []const u8 = if (old) |o| o.prefixes else &everything;
    // What it reaches, as slices of `old`'s paths and the root first.
    const kept_buf = try heap.allocator.alloc([]const u8, old_paths.len + 1);
    defer heap.allocator.free(kept_buf);
    const kept = kept_buf[0..keptUnder(old_paths, root, kept_buf)];
    var bytes: usize = 0;
    for (kept) |p| bytes += p.len;
    const storage = try heap.allocator.alloc(u8, bytes);
    errdefer heap.allocator.free(storage);
    const list = try heap.allocator.alloc([]const u8, kept.len);
    errdefer heap.allocator.free(list);
    const root_storage = try heap.allocator.dupe(u8, if (root.len == 1) "" else root);
    errdefer heap.allocator.free(root_storage);
    const v = try heap.allocator.create(View);
    var at: usize = 0;
    for (kept, 0..) |p, i| {
        @memcpy(storage[at..][0..p.len], p);
        list[i] = storage[at..][0..p.len];
        at += p.len;
    }
    if (old) |o| retain(o);
    v.* = .{
        .prefixes = list,
        .parent = old,
        .storage = storage,
        .list = list,
        .ids = if (old) |o| o.ids else .{},
        .names = if (old) |o| o.names else null,
        .root = root_storage,
        .root_storage = root_storage,
        .nosuid = noSuid(old),
        .writes = writesOf(old),
        .under_old = under_old,
        .member = member,
    };
    v.owner = .init(ownerOf(old));
    return v;
}

/// The paths a process in a view with the root `root` may reach, made
/// from a view that let it reach `old`: what is under both, so that a
/// view with a root never reaches more than the one it was made from.
/// Into `out`, which has room for one more than `old`; slices of `old`
/// and `root`. Its length.
pub fn keptUnder(old: []const []const u8, root: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    for (old) |p| {
        if (within(p, root)) {
            out[n] = p;
            n += 1;
        }
    }
    for (old) |p| {
        if (!within(root, p)) continue;
        for (out[0..n]) |q| {
            if (std.mem.eql(u8, q, root)) break;
        } else {
            out[n] = root;
            n += 1;
        }
        break;
    }
    return n;
}

/// Whether `v` has a root of its own (`rooted`): the paths its processes
/// give and are given are from it.
pub fn isMoving(v: ?*const View) bool {
    const view = v orelse return false;
    return view.root.len != 0;
}

/// The root of `v`, as the path it is: `/` for a view with none.
pub fn rootOf(v: ?*const View) []const u8 {
    const view = v orelse return "/";
    return if (view.root.len == 0) "/" else view.root;
}

/// The path `real` (a path it is) as a process with view `v` names it:
/// itself in a view with no root, else what follows the root (a part of
/// `real`, or `/`); null if it is not at or below the root. (`out` is
/// not written: what comes back is never longer than `real`.)
pub fn shownOf(v: ?*const View, real: []const u8, out: []u8) ?[]const u8 {
    _ = out;
    const view = v orelse return real;
    if (view.root.len == 0) return real;
    if (!within(real, view.root)) return null;
    return if (real.len == view.root.len) "/" else real[view.root.len..];
}

/// The path a process with view `v` names `shown` (absolute, plain) as
/// the path it is, in `out`: itself in a view with no root (not copied);
/// null if it does not fit.
pub fn realOf(v: ?*const View, shown: []const u8, out: []u8) ?[]const u8 {
    const view = v orelse return shown;
    const root = view.root;
    if (root.len == 0) return shown;
    const rest = if (shown.len == 1) "" else shown;
    if (root.len + rest.len > out.len) return null;
    // (`shown` may be in `out`: moved before the root is written.)
    std.mem.copyBackwards(u8, out[root.len..][0..rest.len], rest);
    @memcpy(out[0..root.len], root);
    return out[0 .. root.len + rest.len];
}

/// Whether the root `v` took the place of is still mounted on top of it
/// (`View.stacked`, of the table `v` sees).
pub fn isStacked(v: ?*const View) bool {
    const view = v orelse return false;
    if (!view.under_old) return false;
    const o = view.owner.load(.acquire) orelse return false;
    return o.stacked.load(.acquire);
}

/// That root taken away (`umount2`), for every process of the table:
/// false if another took it first, or there is none.
pub fn takeStacked(v: ?*View) bool {
    const view = v orelse return false;
    if (!view.under_old) return false;
    const o = view.owner.load(.acquire) orelse return false;
    return o.stacked.swap(false, .acq_rel);
}

/// The table of `table` (`tableViewOf`) was pivoted: whether the old
/// root is on top of the new one (`View.stacked`).
pub fn setStacked(table: *View, stacked: bool) void {
    table.stacked.store(stacked, .release);
}

/// Whether `v` changes the table it sees where it is: the table is its
/// own, or it is in a view's as that view is (`View.member`). False for
/// one that sees the machine's table, and for one made from the table's
/// view otherwise (a narrowing, `chroot`), which gets a copy at its
/// first change (`ownTable`).
pub fn inOwn(v: *const View) bool {
    const o = v.owner.load(.acquire) orelse return false;
    return o == v or v.member;
}

/// The view whose table `v` sees (null: the machine's).
pub fn tableViewOf(v: *const View) ?*View {
    return v.owner.load(.acquire);
}

/// Whether set-user-ID and set-group-ID bits count for nothing in a
/// process with view `v` (`View.nosuid`).
pub fn noSuid(v: ?*const View) bool {
    const view = v orelse return false;
    return view.nosuid;
}

/// Mark `v`, made just now and not yet given to any process, as one in
/// which set-ID bits count for nothing (`View.nosuid`): a view a caller
/// narrowed or moved without `CAP_SYS_ADMIN` (`CAP_SYS_CHROOT` for
/// `chroot`). On Linux such a caller can change what it sees only in a
/// user namespace of its own, where a set-user-ID program of another
/// user gives nothing; a view never grants what Linux denies, so a
/// program run inside one never runs as another with what the caller
/// arranged (a moved `/etc`, a hidden configuration, IDs it cannot take
/// back).
pub fn markNosuid(v: *View) void {
    v.nosuid = true;
}

/// Whether a process with view `v` may take the IDs `h`.
pub fn allowsIds(v: ?*const View, h: viewids.Held) bool {
    const view = v orelse return true;
    return viewids.allowsAll(&view.ids, h);
}

/// Whether a process with view `v` may give a file the owner `uid` and
/// the group `gid` (null: the one it has stays): only IDs the view
/// lists, as it may take only those.
pub fn allowsOwner(v: ?*const View, uid: ?u32, gid: ?u32) bool {
    const view = v orelse return true;
    if (uid) |u| if (!view.ids.users.has(u)) return false;
    if (gid) |g| if (!view.ids.groups.has(g)) return false;
    return true;
}

/// The view whose table a view made from `old` (null: everything) sees:
/// the one `old` sees (`View.owner`).
fn ownerOf(old: ?*View) ?*View {
    const o = old orelse return null;
    return o.owner.load(.acquire);
}

/// The mount table a process with view `v` sees: its own, the one of the
/// view it was made from, or the machine's (`vfs.machineTable`). Stays
/// while `v` does (an ancestor's, kept by `parent`).
pub fn tableOf(v: ?*View) *mounttable.Table {
    const view = v orelse return vfs.machineTable();
    const o = view.owner.load(.acquire) orelse return vfs.machineTable();
    return &o.table;
}

/// The nearest view at or above `v` that limits anything: `v` itself,
/// or past the views that are only a mount table of their own
/// (`View.plain`) the one they were made from; null: none does.
pub fn limitOf(v: ?*const View) ?*const View {
    var at = v;
    while (at) |one| : (at = one.parent) {
        if (!one.plain) return one;
    }
    return null;
}

/// A view made from `old` (null: everything) that differs from it by its
/// mount table alone, which is its own from the start, a copy of the one
/// `old` saw: `unshare(CLONE_NEWNS)`. It keeps `old`. What it mounts,
/// unmounts, binds and moves is seen by the processes with it (the
/// caller and the children it makes from then on) and by no other of
/// `old`'s.
pub fn unshared(old: ?*View) error{OutOfMemory}!*View {
    const v = try heap.allocator.create(View);
    if (old) |o| retain(o);
    v.* = .{ .prefixes = if (old) |o| o.prefixes else &everything, .parent = old, .storage = &.{}, .list = &.{}, .ids = if (old) |o| o.ids else .{}, .names = if (old) |o| o.names else null, .root = if (old) |o| o.root else "", .nosuid = noSuid(old), .writes = writesOf(old), .plain = true };
    v.owner = .init(ownerOf(old));
    // (Not beside a `pivot_root` of the table copied: before it or
    // after, and after it whoever gives the view to a process finds that
    // `old` is that process's no more, and makes it again.)
    gate.lock();
    defer gate.unlock();
    copyTable(v);
    return v;
}

/// Give `v` a mount table of its own, a copy of the one it sees now, if
/// it has none and is not in a view's as that view is (`inOwn`): before
/// a process in it mounts or unmounts, so that what it changes is seen in
/// `v` alone (and in views made from `v` after).
pub fn ownTable(v: *View) void {
    if (inOwn(v)) return;
    gate.lock();
    defer gate.unlock();
    copyTable(v);
}

/// `ownTable`'s copy, with `gate` held.
fn copyTable(v: *View) void {
    const from = v.owner.load(.acquire);
    if (from == v) return;
    // (The old root on top of its root is on top of it in the copy.)
    if (from) |o| v.stacked.store(v.under_old and o.stacked.load(.acquire), .release);
    _ = vfs.copyTable(tableOf(v), &v.table);
    v.owner.store(v, .release);
}

/// One more holder.
pub fn retain(v: *View) void {
    _ = v.refs.fetchAdd(1, .monotonic);
}

/// Let go of one hold; the last frees the view, and lets go of its parent.
pub fn release(v: *View) void {
    var at: ?*View = v;
    while (at) |one| {
        if (one.refs.fetchSub(1, .acq_rel) != 1) return;
        at = one.parent;
        // Its own mount table goes with it: the mounts only it held are
        // taken apart by a thread of the kernel's, told now (this may be
        // where nothing sleeps: `vfs.dropTable`).
        if (one.table.counted) vfs.dropTable(&one.table);
        heap.allocator.free(one.storage);
        heap.allocator.free(one.list);
        heap.allocator.free(one.names_storage);
        heap.allocator.free(one.names_list);
        heap.allocator.free(one.root_storage);
        heap.allocator.free(one.writes_storage);
        heap.allocator.free(one.writes_list);
        heap.allocator.destroy(one);
    }
}
