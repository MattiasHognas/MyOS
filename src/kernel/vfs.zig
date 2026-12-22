//! Virtual filesystem layer.
//!
//! Filesystems are mounted at paths: one at "/", others below it (`mount`).
//! A path goes to the filesystem mounted at its longest matching prefix,
//! which is asked with the rest of the path. Filesystems turn paths into
//! `Node`s for files, say which paths are directories, and list them. All
//! paths here are absolute and normalized (`normalize`): no "." or "..",
//! no doubled or trailing slashes.
//!
//! **A path is walked once a system call** (`walkGiven`; Linux's
//! `path_walk` with its `nameidata`). The path a program gave is gone
//! through a name after another, as it was given, with where the walk is
//! kept in a `Walk`: the mount it is in (held once, for as long as the
//! walk is in it), the directory it stands in (its entry in the cache of
//! names) and what the name it last looked at is. Each name is asked of
//! the caller's view first (`Allowed`), then looked for among the mount
//! points (the walk goes into the mount there), then in the cache, in
//! the directory the walk stands in: one look a name. The text is where
//! the system call copied it to, once (`Given`): a name walked is put
//! behind the path walked so far, in the same memory, so the path the
//! walk comes to is absolute and plain with no pass that makes it so,
//! and a path with no `.`, `..` or doubled slash in it moves no byte.
//! `.` is passed over and `..` takes the last name off the path walked
//! so far, both only in a directory the caller may search; a symbolic
//! link's target is put before the text not yet read and walked from the
//! directory the link is in (at most `MAX_LINKS` times), so `..` after a
//! link goes up from where the link led, as `path_resolution(7)` says.
//!
//! The walk of a path made plain first (`walk`, with `normalize`) is
//! the older one, kept for a view with a root of its own, for the files
//! `execve` loads and for the kernel's own calls by a path: a link is
//! replaced by its target in the path and the walk starts again from the
//! root, and `..` is taken out of the text before anything is looked up.
//! In a view with a root of its own (`chroot`, `pivot_root`), the path
//! given is from that root, made the path it is before each pass, and a
//! link's target is read from that root (`Allowed.root`). What a walk
//! came to (the path with
//! no link left in it, and what its last name is: `Walked`) is the
//! caller's for the rest of the call: `kindOfWalked`, `statFile` and
//! `lookupWalked` take it and walk nothing.
//!
//! **Each directory the walk goes through is searched by permission**
//! (Linux's `may_lookup`), after the view allowed the name in it: the
//! hook `useChecks` gives says whether the caller is checked at all,
//! once a walk (user 0 with its capabilities is not, nor the kernel's
//! own work), and whether it may search a directory of these bits and
//! owner (`permission.zig`). A refusal is `error.AccessDenied`. The
//! bits and owner are read where the walk already is: with the entry of
//! the cache of names the walk found the directory by (`Walk.kept`
//! decides there, in the look it makes anyway), or, for a mount's own
//! directory and for the held one a walk began at, in a cell of its own
//! (`searchable`). A held one's cell is its object's, and the walk has
//! no pointer to it: it is made after its caller let the directory go,
//! when the object may be no more. Its start takes the two words
//! along, read while the caller had the object (`From.of`), and what
//! the walk asked is kept in the object once the caller has the
//! directory again (`From.fresh`, `From.keep`).
//! They are right while no directory's bits or owner
//! were changed since they were read (`dirattrs.zig`: one count for the
//! machine, put up by `attrsChange` before such a change is asked of a
//! filesystem, so it reaches every mount the directory is seen
//! through); where they are not, or none are kept, the walk asks the
//! filesystem (`attrsIn`: by the directory's handle if it has one,
//! `Fs.meta_at`, else by its path) and keeps the answer. Nothing is kept
//! of a filesystem whose names are not kept (`Fs.uncached`). The
//! directory a `..` leads to (`Above`), which a walk comes to by no name
//! either, has an entry in the cache of names like any other, under the
//! directory above it: the walk looks there for its words, and keeps
//! there what it asked (`aboveWords`, `From.under`). What the walk read of the
//! directory the last name is in goes out with its answer, the two
//! words with their stamp (`Walked.dir_attrs`, `Walk.atLast`): the call
//! that makes or removes that name is checked by them while the count
//! is the stamp (`parentAttrs`), and asks the filesystem only if a
//! directory's bits or owner were changed since the walk read them, or
//! the walk handed none out (it was not checked, or asked beside such
//! a change). A link at the path's end is
//! followed only if the hook allows its owner (Linux's
//! `may_follow_link`, asked of every caller: `followable`), and only a
//! link in a sticky directory others may write is asked so.
//!
//! **A change acts on what the walk found** (Linux's `LOOKUP_PARENT`).
//! The walk also hands out the directory the last name is in, as the
//! cache of names knows it (`Walked.parent`), and the calls that change
//! or read a name by a walk's answer (`unlinkWalked`, `rmdirWalked`,
//! `renameWalked`, `linkWalked`, `mkdirWalked`, `symlinkWalked`,
//! `makeFifoWalked`, `createWalked`, `setModeWalked`, `setOwnerWalked`,
//! `setTimesWalked`, `truncateWalked`, `readLinkWalked`) take the mount
//! by its id and what the path names from it: no mount is found again
//! and no name looked up again. A call that acts on what is there
//! (removes, renames, links, changes the metadata of it) is made only if
//! the last name still names what the walk found, and is refused
//! (`error.Stale`) if it does not: the system call walks again and looks
//! again. A change of another name refuses nothing. The entry the change
//! makes wrong goes by that directory too, one removal (`forgetOf`).
//!
//! **A filesystem is given the directory and the last name** (`Name`),
//! never a path to walk: every filesystem that can be changed goes by
//! directories (`Fs.root` not 0: its handles are never another thing's
//! while it is mounted, and a directory's lasts, `Fs.dirs_last`). The
//! directory is the one the walk found the name in (`Walked.dir`),
//! whatever changed in the mount since the walk: the filesystem acts in
//! that directory wherever it has been renamed to by then (and finds
//! nothing in one removed), as Linux acts in the directory its walk
//! holds, and looks itself, under what makes its changes take turns,
//! whether the name is what the walk found (`Name.was`): a change of the
//! same name that got there first is seen. The cache of names keeps the
//! names of such a directory by its handle (`dirId`), so the entry the
//! change makes wrong is the one it forgets, wherever the directory is.
//! The calls with no walk's answer (`unlink`, `mkdir`, ...: the kernel's
//! own, and tests) take a path that was walked (no links left in it) and
//! find its mount (`resolve`), what it names (`whatAt`, a walk inside the
//! one mount) and the directory of its last name (`dirAt`) by it.
//!
//! **Mounts** are a table of `MAX_MOUNTS` slots, and come and go while
//! paths are walked on other CPUs, with no lock. Whether a path is a
//! mount point is said by one cache line for the whole table (`points`,
//! `mountpoints.zig`: a filter of the mount points' keys, and a tag for
//! each slot), so a walk reads no slot for a name nothing is mounted at,
//! and one slot for a name something is. A walk finds a mount by
//! reading only (`sees`): each slot has its mount's path (its length and
//! first bytes) and id beside its state, on a cache line nothing writes
//! but `mount` and `unmount`, and what a reader read is known to be one
//! mount's by the id, read first and found again last. A call that uses
//! a mount (asks its filesystem, reads its path) holds it meanwhile
//! (`pin`): a count up, on a line of the CPU's own (`Pins`), so that
//! walks on different CPUs write nothing they share; the count goes up
//! before the slot's state is looked at again, and `unmount` closes the
//! slot before it looks at every CPU's count, each in an order all CPUs
//! agree on (sequentially consistent), so either the walk sees the slot
//! closed and lets go, or `unmount` sees the hold and says `Busy`: a
//! mount held, its path and its filesystem stay as they are
//! (`tests/models/mount_pin.zig`).
//!
//! **A mount table for each view** (`mounttable.zig`). The slots are the
//! machine's mounts; which of them a process sees is its table's: the
//! machine's, or one a view made its own when a process in it first
//! mounted or unmounted (`view.ownTable`, a copy of the one it saw).
//! `mount` puts a mount in the caller's table (`mountOwned`), and the
//! walk, `resolve`, `isMountPoint`, `unmount` and `/proc/self/mounts`
//! (`eachMountIn`) go by the caller's table: a slot is looked at only if
//! its mount is in the table, asked once it is held (`inTable`), by one
//! word for the mounts every table holds and the caller's table for the
//! rest. A mount out of the caller's table stays where other tables
//! hold it (`unmountFrom`); one no table holds any more (its last view
//! went: `dropTable`) is taken apart once nothing holds it (`reapGone`,
//! with its mounter's `Release`), by a thread of the kernel's that is
//! told at once (`useReaper`), and again when the last directory or file
//! of it held is let go of. Each mount has flags of its own
//! (`MountFlags`: read-only, `nodev`, `noexec`, `nosuid`), looked at by
//! the system calls that change, open or run what is in it, not by the
//! walk. Whether a directory with a mount on it
//! may be removed or renamed is asked of every table's mounts
//! (`holdsMount`): its path is in the slot.
//!
//! **The cache of names** (`names_core.zig`, whose top says what is kept
//! and when it goes; the kernel's cache is `names.zig`'s, given here with
//! `useNames`) is asked about each name in turn (`Walk.stepIn`), and the
//! filesystem (`Fs.what`, by the path up to that name) only about a name
//! the cache does not have. What a path names, whether it is a link (and
//! where to), a directory or a FIFO, and that it names nothing, are
//! answered from the cache; a file's node is asked of its filesystem by
//! the handle kept (`Fs.node_of`), or by the path. Every change of a
//! name (`create`, `mkdir`, `unlink`, `rmdir`, `rename`, `link`,
//! `symlink`, `makeFifo`, and a file of a read-only layer copied up
//! before it is changed: `prepareWrite`) is counted in its mount while it
//! is made (`beginChange`) and removes the entries of the names it
//! changed (`endChange`). Mounts come before the cache: a path goes to the
//! filesystem mounted at its longest prefix first, and each mount has
//! names of its own (`Slot.instance`).
//!
//! **Device numbers.** Each mount is a device of its own to `stat`: the
//! anonymous number (major 0, as Linux gives a filesystem with no device
//! of its own) of its slot (`devOfSlot`), which the VFS writes into what it
//! hands out (`Node.dev`, `Meta.dev`), so that a file of one mount and one
//! of another never have the same device and inode number, and a mount
//! point's device differs from its parent's (`find -xdev`, `mountpoint`).
//!
//! This module has no kernel dependencies, so it is also tested natively
//! on the host.

const std = @import("std");
pub const names_core = @import("names_core.zig");
pub const mountpoints = @import("mountpoints.zig");
pub const mounttable = @import("mounttable.zig");
/// The directories held (an open one, a working directory): `dirs.zig`.
pub const dirs = @import("dirs.zig");
pub const Dir = dirs.Dir;
/// The permission bits and owners of directories, kept: `dirattrs.zig`.
pub const dirattrs = @import("dirattrs.zig");

/// What can go wrong with a path or a file. `syscall.zig` gives each its
/// Linux error number.
pub const Error = error{
    /// Nothing has that name.
    NotFound,
    /// A part of the path that has to be a directory is not one.
    NotDirectory,
    /// A directory where a file is needed.
    IsDirectory,
    /// The path or one of its parts is too long.
    NameTooLong,
    /// Something has that name already.
    Exists,
    /// A directory that still holds something.
    NotEmpty,
    /// The filesystem is full, or there is no memory for it.
    NoSpace,
    /// The filesystem cannot be changed.
    ReadOnly,
    /// What cannot be done to this file or directory at all: a directory
    /// moved into itself, the root removed.
    Invalid,
    /// Larger than a file can be.
    TooLarge,
    /// A mount point, or what leads to one, cannot be removed or renamed.
    Busy,
    /// A rename from one filesystem to another.
    CrossDevice,
    /// Forbidden for this file (a sealed memory object: `memfd.zig`).
    NotPermitted,
    /// The device failed, or what is on it is damaged (a filesystem on a
    /// disk: `fs/fatfs.zig`), or a write-back or flush of the file did
    /// not succeed (`fsync`, `docs/persistence.md`).
    Io,
    /// A file has as many names as its filesystem allows.
    TooManyLinks,
    /// The caller's permissions do not allow it: a directory on the way
    /// it may not search (`Checks`), or what the system call asks of a
    /// file or directory (Linux's `EACCES`).
    AccessDenied,
};

/// Longest name of one file or directory, as on Linux.
pub const NAME_MAX = 255;

const Mount = struct {
    /// Where it is mounted: "/" or a normalized path. Not copied.
    path: []const u8,
    fs: Fs,
    flags: MountFlags = .{},
    /// What takes the mount apart once no table holds it and the VFS
    /// empties its slot itself (`reapGone`). Null: nothing to do.
    release: ?*const Release = null,
};

/// The mounter's part in taking a mount apart that no table holds any
/// more (`reapGone`): its filesystem is not the caller's of `unmount`.
pub const Release = struct {
    /// Before the slot is looked at: let go of what holds the filesystem
    /// only to have it at hand (cached pages that hold its files).
    prepare: ?*const fn (fs: *const Fs) void = null,
    /// It was found in use, and stays: what `prepare` stopped goes on.
    kept: ?*const fn (fs: *const Fs) void = null,
    /// Out of the VFS, its slot empty: take it apart. `path` is the one
    /// it was mounted with.
    free: *const fn (path: []const u8, fs: *const Fs) void,
};

/// What of `mount`'s flags is kept with a mount, beyond what its
/// filesystem keeps: each mount of a filesystem (in one table or in
/// several) has its own, as Linux's `mnt_flags`. Looked at by the system
/// calls, as Linux's `mnt_want_write`, `may_open_dev` and `path_noexec`
/// are by its callers of the walk, not by the walk: the calls that change
/// something (`isWritableWalked`, `nameMountFlagsWalked`), `open` of a
/// device's node, `execve` and `mmap` (`mountFlagsWalked`, `mountFlagsOf`).
/// A byte, read whole (`@atomicLoad`), so that a remount may change it
/// under readers.
pub const MountFlags = packed struct(u8) {
    /// `MS_NOSUID`: the set-user-ID and set-group-ID bits of its files
    /// count for nothing (`nosuidAt`).
    nosuid: bool = false,
    /// `MS_RDONLY`: nothing is changed through it (`EROFS`), whether or
    /// not its filesystem could be.
    read_only: bool = false,
    /// `MS_NODEV`: a device's node in it does not open (`EACCES`).
    nodev: bool = false,
    /// `MS_NOEXEC`: no program of it runs (`EACCES`), and no file of it
    /// is mapped to be run (`EPERM`).
    noexec: bool = false,
    _: u4 = 0,
};

/// What a boot from the disk mounts (10), a Debian tree with `/proc`,
/// `/sys`, `/dev`, `/dev/pts` and `/dev/shm` mounted in it for its `dpkg`
/// (5), and room for volumes and the mounts of views' own tables
/// (`tables`), twenty in one view beside the boot's. A walk does not pay
/// for the size: it reads a slot only where `points` says a mount may be.
pub const MAX_MOUNTS = 32;

comptime {
    std.debug.assert(MAX_MOUNTS <= 32); // a bit each in `Changing.held`
    std.debug.assert(MAX_STRIPES <= 256); // a byte each in `Changing.stripes`
}

/// The bytes of a mount's path kept in its slot (`Slot.head`).
const HEAD = 40;

/// A place in the mount table. Mounts come and go while other CPUs walk
/// paths through the table, without a lock (see the top, "Mounts"): a
/// walk finds its mount by reading (`sees`), and holds it with a count of
/// its own CPU's (`pin`).
const Slot = struct {
    /// `EMPTY`, `FILLING` or `LIVE`. On a line that is written only when
    /// a mount comes or goes: every path walk on every CPU reads it.
    state: std.atomic.Value(u32) align(64) = .init(EMPTY),
    /// The length of the mount's path, and its first `HEAD` bytes: what a
    /// walk compares a path with, with nothing held. The path itself
    /// (`mount.path`) is the mounter's memory, which may go once the
    /// mount is gone, so it is read only by a caller that holds the mount.
    len: std.atomic.Value(u32) = .init(0),
    /// The mount's id: in the cache of names the parent of its root's
    /// names, a new one for every mount, so nothing kept of another
    /// filesystem is found under it; and what tells a reader that what it
    /// read of the slot was one mount's (written last when the slot is
    /// filled, read first and again last by a reader: `sees`).
    instance: std.atomic.Value(u64) = .init(0),
    head: [HEAD]u8 = @splat(0),
    mount: Mount = undefined,
    /// Changes of names begun in the mount, and those not yet ended
    /// (`beginChange`): a walk keeps what it found only if the first has
    /// not moved, and keeps nothing while the second is not 0. On a line
    /// of their own: every change of a name writes them.
    gen: std.atomic.Value(u64) align(64) = .init(0),
    changing: std.atomic.Value(u32) = .init(0),
};

/// For each slot, the directories of its mount that are held (`holdDir`:
/// an open one, a working directory): it is not unmounted while there is
/// one (`unmount`, `error.Busy`), as on Linux. Written when a directory
/// is opened or let go of, read by `unmount`. Not a field of `Slot`,
/// whose fields the compiler lays out by their alignment: a field there
/// with a line of its own was put between `gen` and what follows it, so
/// every walk read a line more of the slot (`native_stat` 12 ns slower,
/// 2026-12-09), and without one it shares a line with `changing`, which
/// every walk reads.
const Held = struct { n: std.atomic.Value(u32) align(64) = .init(0) };
var held_dirs: [MAX_MOUNTS]Held = @splat(.{});

fn heldOf(s: *const Slot) *std.atomic.Value(u32) {
    return &held_dirs[slotIndex(s)].n;
}

/// For each slot, the permission bits and owner of its mount's own
/// directory as a checked walk last read them (`dirattrs.zig`: a walk
/// comes to that directory by no name, so no entry of the cache of names
/// keeps them). Beside `Slot` as `held_dirs` is, a line each: read by
/// the checked walks into the mount, written when a change of a
/// directory's bits made what was kept wrong.
const RootAttrs = struct { cell: dirattrs.Cell align(64) = .{} };
var root_attrs: [MAX_MOUNTS]RootAttrs = @splat(.{});

fn rootAttrsOf(s: *const Slot) *dirattrs.Cell {
    return &root_attrs[slotIndex(s)].cell;
}

/// The cache's id of the names in the directory with the handle `handle`
/// in the mount in `s`, whose id is `instance`, for a filesystem whose
/// directory handles last (`Fs.dirs_last`): made of the two, so it is the
/// same whenever the directory is looked up, and is known without a
/// look. Apart from the cache's own ids (which count from 1) and the
/// mounts' (the top bit). 0: no such id (the handle does not last, or
/// one of the two does not fit: 2^22 mounts since boot, handles below
/// 2^40), and the directory's entry gets an id of the cache's. Of a
/// filesystem nothing is kept of (`Fs.uncached`: `/proc`, `/sys`), whose
/// handles may be larger, the mount's own: no name is kept under it, and
/// it only says that a walk can start at the directory (`From`).
fn dirId(s: *const Slot, instance: u64, handle: u64) u64 {
    if (!s.mount.fs.dirs_last) return 0;
    if (s.mount.fs.uncached) return if (handle == 0) 0 else instance;
    return dirIdOf(instance, handle);
}

/// `dirId` in a mount whose filesystem's directory handles last.
fn dirIdOf(instance: u64, handle: u64) u64 {
    if (handle == 0 or handle >> DIR_ID_HANDLE_BITS != 0) return 0;
    const n = instance & ~@as(u64, 1 << 63);
    if (n >> DIR_ID_MOUNT_BITS != 0) return 0;
    return 1 << 62 | n << DIR_ID_HANDLE_BITS | handle;
}

/// What tells `fs` apart from every other filesystem in the tree of held
/// directories (`Fs.ident`, `dirs.Key`): a part of another is the other.
pub fn identOf(fs: *const Fs) usize {
    return @intFromPtr(fs.ident orelse fs.ctx);
}

/// How `dirIdOf` lays an id out: bit 63 clear (that is a mount's own id),
/// bit 62 set (apart from the cache's own ids, which count from 1), the
/// mount's id without its top bit in the 22 bits below, and the
/// filesystem's handle of the directory in the low 40. An overlay's
/// handle fits those 40: its layer's index above the layer's own handle
/// of 38 bits (`overlay.HANDLE_SHIFT`).
const DIR_ID_HANDLE_BITS = 40;
const DIR_ID_MOUNT_BITS = 22;

/// The ids of mounts, apart from the cache's own (which count from 1).
var next_instance: std.atomic.Value(u64) = .init(1 << 63);

fn newInstance() u64 {
    return next_instance.fetchAdd(1, .monotonic);
}

/// The cache of names, once there is one (`useNames`).
var names: ?names_core.Interface = null;

/// Walk paths through `cache` from now on (null: ask the filesystems
/// every time). Set once at boot, and by tests.
pub fn useNames(cache: ?names_core.Interface) void {
    names = cache;
}

/// Where the walks keep directories' permission bits with the entries
/// of the cache of names (`useKeeper`); null: with none.
var keeper: ?names_core.Keeper = null;

/// Keep what a checked walk asked of a directory's permission bits with
/// its entry in the cache of names, by `k` (the cache's, `useNames`;
/// null: not kept). Set once at boot, and by tests.
pub fn useKeeper(k: ?names_core.Keeper) void {
    keeper = k;
}

/// What a walk asks about the caller's permissions (`useChecks`).
pub const Checks = struct {
    /// Whether the directories a walk goes through are to be checked
    /// for the calling thread: false for one whose capabilities let it
    /// search everywhere, which is asked nothing more. Asked once a walk.
    needed: *const fn () bool,
    /// Whether the calling thread may search a directory of `a`.
    may_search: *const fn (a: Attrs) bool,
    /// Whether the calling thread may follow a link owned by
    /// `link_owner` that is the last name of a path, in a directory of
    /// `dir`: asked of everyone, user 0 too, but only where the
    /// directory is sticky and others may write it (`cred.linkOwnerAsked`).
    may_follow: *const fn (dir: Attrs, link_owner: u32) bool,
};

/// The permission checks of the walks, once there are any (`useChecks`).
var checks: ?Checks = null;

/// Check the search permission of every directory a walk goes through,
/// by `c` (null: nothing is checked). Set once at boot (by the calling
/// thread's credentials, `cred.permission`), and by tests.
pub fn useChecks(c: ?Checks) void {
    checks = c;
}

/// The permission bits, owner and group of a directory or file of `fs`,
/// asked by its handle `handle` where the filesystem's directories'
/// handles last (`Fs.meta_at`), else by `rest`, its path in the mount;
/// what `stat` says of one whose filesystem keeps none (a directory
/// `0o555`, a file `0o644`, or `0o555` where it cannot be written, user
/// 0's).
fn attrsIn(fs: *const Fs, handle: u64, rest: []const u8, dir: bool) Attrs {
    var a: Attrs = undefined;
    return if (attrsAt(fs, handle, &a)) a else attrsOfPath(fs, rest, dir);
}

/// `attrsIn` by the path alone.
noinline fn attrsOfPath(fs: *const Fs, rest: []const u8, dir: bool) Attrs {
    var m: Meta = undefined;
    if (fs.meta_of) |f| if (f(fs.ctx, rest, &m)) return .{ .mode = m.mode, .uid = m.uid, .gid = m.gid };
    const fallback: u16 = if (dir or fs.create == null) 0o555 else 0o644;
    const mode: u16 = if (fs.mode_of) |f| f(fs.ctx, rest) orelse fallback else fallback;
    const owner: [2]u32 = if (fs.owner_of) |f| f(fs.ctx, rest) orelse .{ 0, 0 } else .{ 0, 0 };
    return .{ .mode = mode & 0o7777, .uid = owner[0], .gid = owner[1] };
}

/// `attrsIn` by the handle alone, into `out`: false where the handle
/// does not answer (`attrsOfPath` then). What it says is that
/// directory's, whatever its path names by now. (The two are functions
/// of their own for `searchable`, whose walk is deep already: one small
/// frame is under the filesystem's, not that of both ways.)
noinline fn attrsAt(fs: *const Fs, handle: u64, out: *Attrs) bool {
    if (handle == 0 or !fs.dirs_last) return false;
    const f = fs.meta_at orelse return false;
    var m: Meta = undefined;
    if (!f(fs.ctx, handle, &m)) return false;
    out.* = .{ .mode = m.mode, .uid = m.uid, .gid = m.gid };
    return true;
}

/// The permission bits, owner and group of what `path` names (a walk's
/// answer: no link left in it), a directory if `dir`, as `attrsIn` asks
/// them; with `walked` (the path's, from `walk`) a directory by the
/// handle it found where that lasts. (A file's are its node's,
/// `attrsOfNode`: a file's handle may be another's after a change,
/// `nodeByHandle`.) Null if its mount is gone.
pub fn attrsWalked(path: []const u8, walked: ?*const Walked, dir: bool) ?Attrs {
    var w = walked;
    const at = atFor(path, &w) orelse return null;
    defer at.done();
    const handle: u64 = if (w) |found| (if (found.kind == .directory) found.handle else 0) else 0;
    return attrsIn(at.fs(), handle, at.rest, dir);
}

/// The permission bits, owner and group of the directory the last name
/// of `path` is in: as the walk of `path` read them where it searched
/// that directory, if it handed them out and no directory's bits or
/// owner were changed since (`Walked.dir_attrs`, with `walked`: no
/// filesystem is asked then); else asked by the handle that walk found
/// the directory by (`Walked.dir`), else by its path. Null if its mount
/// is gone.
pub fn parentAttrs(path: []const u8, walked: ?*const Walked) ?Attrs {
    var a: Attrs = undefined;
    if (!parentRead(walked, &a)) {
        const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
        var w = walked;
        const at = atFor(if (cut == 0) "/" else path[0..cut], &w) orelse return null;
        defer at.done();
        a = attrsIn(at.fs(), if (w) |found| found.dir else 0, at.rest, true);
    }
    return a;
}

/// For `parentAttrs`: what the walk read of that directory where it
/// searched it (`Walked.dir_attrs`), into `out`, if no directory's bits
/// or owner were changed since (`dirattrs.current`); false if the walk
/// handed none out or one was. (A function of its own: its temporaries
/// are not in `parentAttrs`'s frame, which is under the filesystem's
/// when that is asked.)
noinline fn parentRead(walked: ?*const Walked, out: *Attrs) bool {
    const found = walked orelse return false;
    const a = dirattrs.current(found.dir_attrs, found.dir_owners) orelse return false;
    out.* = .{ .mode = a.mode, .uid = a.uid, .gid = a.gid };
    return true;
}

/// The permission bits, owner and group of the file `node` (`attrsIn`'s
/// for one whose filesystem keeps none).
pub fn attrsOfNode(node: *const Node) Attrs {
    if (metaOf(node)) |m| return .{ .mode = m.mode, .uid = m.uid, .gid = m.gid };
    const mode: u16 = modeOfNode(node) orelse if (isWritable(node)) 0o644 else 0o555;
    return .{ .mode = mode & 0o7777, .uid = 0, .gid = 0 };
}

/// The slot holds no mount.
const EMPTY: u32 = 0;
/// The slot is being filled, or emptied: it holds no mount to a reader.
const FILLING: u32 = 1;
/// The slot holds a mount.
const LIVE: u32 = 2;

var slots: [MAX_MOUNTS]Slot = @splat(.{});

/// Which paths are mount points, and which slots are in use, on one
/// cache line (`mountpoints.zig`). A slot is in it from before it is
/// `LIVE` (`mount`) until after it stopped being (`unmount`, while the
/// slot is `FILLING`), so it never says less than the table holds.
var points: mountpoints.Index(MAX_MOUNTS) = .{};

/// The slots that may hold a mount, one at a time: for going over the
/// table without reading its empty slots.
const LiveSlots = struct {
    left: u32,

    fn next(it: *LiveSlots) ?*Slot {
        if (it.left == 0) return null;
        const s = &slots[@ctz(it.left)];
        it.left &= it.left - 1;
        return s;
    }
};

fn liveSlots() LiveSlots {
    return .{ .left = points.live() };
}

/// Which mounts each view's table holds (`mounttable.zig`): a walk goes
/// only into a mount of its caller's table (`inTable`).
var tables: mounttable.Tables(MAX_MOUNTS) = .{};

/// The caller's table (the kernel's: its process's view's, or the
/// machine's), set once at boot; null: the machine's, for everyone.
var table_of: ?*const fn () *mounttable.Table = null;

/// Ask `f` for the caller's mount table from now on (`callerTable`).
pub fn useTables(f: ?*const fn () *mounttable.Table) void {
    table_of = f;
}

/// Around each change of which slots are mount points and of what the
/// tables hold, from now on: nothing puts the caller aside between
/// `quiet` and `wake` (the kernel's: interrupts off, and back as they
/// were; `mountpoints.Index.quiet`, `mounttable.Tables.quiet`). Once, at
/// boot, before threads run.
pub fn useQuiet(quiet: ?*const fn () u64, wake: ?*const fn (token: u64) void) void {
    points.quiet = quiet;
    points.wake = wake;
    tables.quiet = quiet;
    tables.wake = wake;
}

/// Whether the caller may change what is at a path (absolute, plain, the
/// path it is), set once at boot (`useWriteLimit`); null: anywhere.
var write_limit: ?*const fn (path: []const u8) bool = null;

/// Ask `f` from now on whether the caller may change what is at a path:
/// its view's write limit (`view.mayChange`, a profile's). Where it may
/// not, the path is to it as in a read-only mount: every call that asks
/// a mount's `MS_RDONLY` (`mountFlagsAt` and the rest) is told so, and
/// says `EROFS`, as a program in a read-only bind on Linux is told.
pub fn useWriteLimit(f: ?*const fn (path: []const u8) bool) void {
    write_limit = f;
}

/// Whether the caller may change what is at `path` (`useWriteLimit`).
pub fn mayChange(path: []const u8) bool {
    const f = write_limit orelse return true;
    return f(path);
}

/// Whether the caller may make or remove the name `path`: change the
/// directory it is in (`mayChange` of it).
pub fn mayChangeName(path: []const u8) bool {
    const f = write_limit orelse return true;
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return f(path);
    return f(if (cut == 0) "/" else path[0..cut]);
}

/// `flags` as the caller is to see them at `path`: read-only where it
/// may not change what is there (`mayChange`).
fn limited(flags: MountFlags, path: []const u8) MountFlags {
    var f = flags;
    if (!f.read_only and !mayChange(path)) f.read_only = true;
    return f;
}

/// The machine's table: a process with no view, the kernel's threads.
pub fn machineTable() *mounttable.Table {
    return &tables.machine;
}

/// The table of whoever calls.
pub fn callerTable() *mounttable.Table {
    return if (table_of) |f| f() else &tables.machine;
}

/// Whether the caller's table holds the mount in slot `i`: asked once it
/// is held, so that a slot given to another table's mount since the
/// caller first looked is not taken for the one it saw.
inline fn inTable(i: usize) bool {
    return tables.sees(i, callerTable);
}

/// The slots of the caller's table that may hold a mount.
fn tableSlots() LiveSlots {
    return .{ .left = tables.within(points.live(), callerTable) };
}

/// The most CPUs that count their holds of mounts apart (as many as the
/// kernel has CPUs at most, `percpu.MAX_CPUS`); a CPU beyond shares a
/// count with another.
pub const MAX_STRIPES = 256;

/// One CPU's counts of the holds it took of each mount, on a line of its
/// own: a hold is a write to the holder's line, not to one all CPUs
/// share. A count is never below 0: a hold is let go on the count it was
/// taken on (`Pinned.stripe`), whichever CPU its thread is on by then.
const Pins = struct {
    n: [MAX_MOUNTS]std.atomic.Value(u32) align(64) = @splat(.init(0)),
};

var pins: [MAX_STRIPES]Pins = @splat(.{});

/// Which count the caller's holds go on: its CPU's number (`useStripes`).
var stripe_of: ?*const fn () usize = null;

/// Count holds of mounts on the count `f` says (the number of the CPU the
/// caller is on, which may be another by the time it is used: any count
/// is right). Set once at boot, and by tests; null: one count for all.
pub fn useStripes(f: ?*const fn () usize) void {
    stripe_of = f;
}

fn slotIndex(s: *const Slot) usize {
    return (@intFromPtr(s) - @intFromPtr(&slots)) / @sizeOf(Slot);
}

/// A mount held: it, its path and its filesystem stay until `done`.
const Pinned = struct {
    slot: *Slot,
    stripe: u32,

    fn mount(p: *const Pinned) *const Mount {
        return &p.slot.mount;
    }

    fn done(p: *const Pinned) void {
        unpin(p.slot, p.stripe);
    }
};

/// The mount in `s`, held, or null if it holds none. The count goes up
/// first and the slot's state is looked at after, both sequentially
/// consistent (a `lock xadd`, then the load), and `unmount` closes the
/// slot first and looks at the counts after: one of the two sees the
/// other, so a mount is never taken apart under a hold
/// (`tests/models/mount_pin.zig`).
fn pin(s: *Slot) ?Pinned {
    if (s.state.load(.acquire) != LIVE) return null;
    const stripe: u32 = if (stripe_of) |f| @intCast(f() % MAX_STRIPES) else 0;
    const n = &pins[stripe].n[slotIndex(s)];
    _ = n.fetchAdd(1, .seq_cst);
    if (s.state.load(.seq_cst) == LIVE) return .{ .slot = s, .stripe = stripe };
    _ = n.fetchSub(1, .seq_cst);
    return null;
}

/// `pin`, if the mount in `s` is the one with the id `instance` (the one
/// a reader saw, `sees`).
fn pinAs(s: *Slot, instance: u64) ?Pinned {
    const p = pin(s) orelse return null;
    if (s.instance.load(.acquire) == instance) return p;
    p.done();
    return null;
}

fn unpin(s: *Slot, stripe: u32) void {
    _ = pins[stripe].n[slotIndex(s)].fetchSub(1, .release);
}

/// Whether any hold of `s` is out: for `unmount`, after it closed the
/// slot (no new hold succeeds from then on).
fn pinned(s: *const Slot) bool {
    const i = slotIndex(s);
    for (&pins) |*p| {
        if (p.n[i].load(.seq_cst) != 0) return true;
    }
    return false;
}

/// How a mount's path stands to a path asked about.
const Rel = enum {
    /// The mount is at the path.
    at,
    /// The path is at the mount or below it (the mount is above).
    above,
    /// The mount is below the path, not at it.
    below,
    /// The mount is at the path or below it, and is not the root.
    at_or_below,
};

fn holds(rel: Rel, mount_path: []const u8, path: []const u8) bool {
    return switch (rel) {
        .at => std.mem.eql(u8, mount_path, path),
        .above => within(path, mount_path),
        .below => mount_path.len > path.len and within(mount_path, path),
        .at_or_below => mount_path.len > 1 and within(mount_path, path),
    };
}

/// What `sees` saw: the mount's id and its path's length.
const Hit = struct { instance: u64, len: usize };

/// Whether `s` holds a mount whose path stands to `path` as `rel` says,
/// found out by reading only: nothing is written, nothing is held. The
/// answer was true of the mount with the id returned at some moment
/// during the call; to use the mount, hold it by that id (`pinAs`), which
/// fails if it has gone since.
///
/// What is read is one mount's: `fill` writes the path's bytes and
/// length before the id and the id before `LIVE`, a slot is filled again
/// only after its mount went (not `LIVE`), and ids are never used twice;
/// so the id read first, and after the bytes the slot `LIVE` and then the id again, means
/// the bytes read between were that mount's, whole. A path longer than
/// `HEAD` is compared in the mounter's memory, with the mount held.
fn sees(s: *Slot, rel: Rel, path: []const u8) ?Hit {
    if (s.state.load(.acquire) != LIVE) return null;
    const instance = s.instance.load(.acquire);
    const len: usize = s.len.load(.acquire);
    // By the lengths first: most slots are told apart by them alone.
    switch (rel) {
        .at => if (len != path.len) return null,
        .above => if (len > path.len) return null,
        .below => if (len <= path.len) return null,
        .at_or_below => if (len < path.len) return null,
    }
    if (len <= HEAD) {
        if (!holds(rel, s.head[0..len], path)) return null;
    } else {
        // The two share what the shorter has, whichever way they stand.
        const common = @min(HEAD, path.len);
        if (!std.mem.eql(u8, s.head[0..common], path[0..common])) return null;
    }
    // The state first, the id after: a slot being filled again has its
    // new bytes before its new id, and is not `LIVE` until both are in,
    // so `LIVE` and then the same id means no filling touched the bytes
    // read. (The id first would let a filling end between the two looks:
    // the old id, then `LIVE`, with the new mount's bytes read.)
    if (s.state.load(.acquire) != LIVE or s.instance.load(.acquire) != instance) return null;
    if (len > HEAD) {
        const p = pinAs(s, instance) orelse return null;
        defer p.done();
        if (!holds(rel, p.mount().path, path)) return null;
    }
    return .{ .instance = instance, .len = len };
}

/// The mount at `path` itself, held; null if there is none. Asked of
/// every name a walk comes to (`Walk.crossed`), and nearly always
/// answered by one word of `points`: no slot is read unless the path's
/// key is a mount point's, and then only a slot with the key's tag.
fn mountAt(path: []const u8) ?Pinned {
    const key = mountpoints.keyOf(path);
    if (!points.mayHold(key)) return null;
    var at = points.next(key, 0);
    while (at) |i| : (at = points.next(key, i + 1)) {
        const s = &slots[i];
        const hit = sees(s, .at, path) orelse continue;
        if (pinInTable(s, i, hit.instance)) |p| return p;
    }
    return null;
}

/// `pinAs`, if the caller's table holds the mount (`inTable`, asked once
/// it is held).
inline fn pinInTable(s: *Slot, i: usize, instance: u64) ?Pinned {
    const p = pinAs(s, instance) orelse return null;
    if (inTable(i)) return p;
    p.done();
    return null;
}

/// The root's mount, held: `mountAt("/")`, looked for first where the
/// first mount of a boot is (the first slot).
fn rootMount() ?Pinned {
    if (sees(&slots[0], .at, "/")) |hit| {
        if (pinInTable(&slots[0], 0, hit.instance)) |p| return p;
    }
    return mountAt("/");
}

/// What is in a directory, one entry at a time.
pub const DirEntry = struct {
    /// In the buffer the caller gave.
    name: []const u8,
    kind: enum { file, directory, symlink, fifo },
    /// Its inode number, for a filesystem that has numbers that stay the
    /// same (one on a disk); 0: none given.
    ino: u64 = 0,
};

/// What a listing's entries are handed to, as many as it takes at a time
/// (`Fs.list`, `list`): `getdents64`'s records for one call.
pub const List = struct {
    ctx: *anyopaque,
    /// Take `e` (its name is copied before this returns), the cookie past
    /// which is `after`; false: no room for it, and it is not taken.
    /// Called with none of the filesystem's locks held; it calls no
    /// filesystem itself.
    take: *const fn (ctx: *anyopaque, e: *const DirEntry, after: u64) bool,
    /// Room for an entry's name (`NAME_MAX` at least), the filesystem's.
    name_buf: []u8,
    /// Room a filesystem may gather entries in under its own lock before
    /// it hands them over (`Gathered`, `listGathered`); shorter than
    /// `Gathered.MIN` (none given): such a filesystem lists by `next`.
    stage: []u8 = &.{},
    /// `take` said no: the listing stopped short of its end.
    full: bool = false,

    /// `take`, noting a no.
    pub fn put(l: *List, e: *const DirEntry, after: u64) bool {
        if (l.take(l.ctx, e, after)) return true;
        l.full = true;
        return false;
    }
};

/// Entries a filesystem read under its own lock, kept in `List.stage` to
/// be handed over once it let go of the lock: a `List.take` may ask a
/// filesystem again (the overlay's asks the layers above about each
/// name), so none is called under a filesystem's lock. Each entry: the
/// cookie past it, its number, its kind, its name's length, its name.
pub const Gathered = struct {
    buf: []u8,
    used: usize = 0,

    const HEADER = 8 + 8 + 1 + 1;
    /// The room that holds an entry of the longest name: a stage shorter
    /// than that is none.
    pub const MIN = HEADER + NAME_MAX;

    /// `e` kept, `after` the cookie past it; false if there is no room
    /// for it (nothing kept).
    pub fn add(g: *Gathered, e: *const DirEntry, after: u64) bool {
        if (e.name.len > NAME_MAX) return false;
        const size = HEADER + e.name.len;
        if (size > g.buf.len - g.used) return false;
        const r = g.buf[g.used..][0..size];
        std.mem.writeInt(u64, r[0..8], after, .little);
        std.mem.writeInt(u64, r[8..16], e.ino, .little);
        r[16] = @backingInt(e.kind);
        r[17] = @intCast(e.name.len);
        @memcpy(r[HEADER..], e.name);
        g.used += size;
        return true;
    }

    /// Each entry kept handed to `to` in order, `cookie` moved past each
    /// one taken; false when `to` took no more (`List.full`).
    ///
    /// (An entry is read out of the stage by `entryAt`, which has returned
    /// when it is handed on: an overlay asks its other layers about each
    /// one from under this frame.)
    pub fn handOver(g: *const Gathered, to: *List, cookie: *u64) bool {
        var at: usize = 0;
        while (at < g.used) {
            var e: DirEntry = undefined;
            var after: u64 = undefined;
            at = g.entryAt(at, &e, &after);
            if (!to.put(&e, after)) return false;
            cookie.* = after;
        }
        return true;
    }

    /// For `handOver`: the entry kept at `at` into `e`, the cookie after
    /// it into `after`; where the next one is.
    fn entryAt(g: *const Gathered, at: usize, e: *DirEntry, after: *u64) usize {
        const r = g.buf[at..];
        const len = r[17];
        e.* = .{
            .name = r[HEADER..][0..len],
            .kind = @fromBackingInt(@intCast(r[16])),
            .ino = std.mem.readInt(u64, r[8..16], .little),
        };
        after.* = std.mem.readInt(u64, r[0..8], .little);
        return at + HEADER + len;
    }
};

/// What a filesystem's `gather` (`listGathered`) says of a stage it
/// filled.
pub const Gather = enum {
    /// The stage is full: the directory goes on.
    more,
    /// The directory ended: the cookie is where `next` leaves it there.
    end,
    /// No such directory, or it could not be read: nothing more.
    failed,
};

/// `Fs.list` of a filesystem whose entries are read under a lock of its
/// own: `gather` finds the directory once and fills a stage from `at` on
/// under that lock (`Gathered`; `at` moved past the last entry kept, or
/// past what it passed over), which is then handed to `to` with the lock
/// let go of; again until `to` takes no more or the directory ends. With
/// no stage (`List.stage`), by `next` an entry at a time.
pub fn listGathered(
    ctx: *anyopaque,
    gather: *const fn (ctx: *anyopaque, dir: []const u8, at: *u64, g: *Gathered, name_buf: []u8) Gather,
    next_fn: *const fn (ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?DirEntry,
    dir: []const u8,
    cookie: *u64,
    to: *List,
) void {
    if (to.stage.len < Gathered.MIN) return listByNext(ctx, next_fn, dir, cookie, to);
    while (true) {
        var g: Gathered = .{ .buf = to.stage };
        var at = cookie.*;
        const said = gather(ctx, dir, &at, &g, to.name_buf);
        if (said == .failed) return;
        if (!g.handOver(to, cookie)) return;
        // All taken: on from past what it read (whiteouts passed over).
        cookie.* = at;
        if (said == .end) return;
    }
}

/// A listing by `next`, an entry at a time (`listIn`, `listGathered`).
fn listByNext(
    ctx: *anyopaque,
    next_fn: *const fn (ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?DirEntry,
    dir: []const u8,
    cookie: *u64,
    to: *List,
) void {
    var at = cookie.*;
    while (next_fn(ctx, dir, &at, to.name_buf)) |e| {
        if (!to.put(&e, at)) return;
        cookie.* = at;
    }
    cookie.* = at;
}

/// A file as the rest of the kernel sees it.
pub const Node = struct {
    /// File size in bytes.
    size: u64,
    /// Filesystem-specific data (e.g. a pointer to the file contents).
    ctx: usize,
    /// Operations implemented by the node's filesystem.
    ops: *const Ops,
    /// Its inode number: the same each time the file is looked up and for
    /// every name of it, for as long as it is. Given by its filesystem: one
    /// on a disk has its own; one in memory gives them out in order
    /// (`tmpfs.zig`, `nextIno`) or makes one of where the file is in its
    /// medium (the image's: `tar.inoOf`), never of where it is in the
    /// kernel's memory, which `stat` would tell every program. 0 only for
    /// a node `stat` never sees (one the kernel makes for itself).
    ino: u64 = 0,
    /// The device number of the mount it was found in (`devOfSlot`),
    /// written by the VFS as it hands the node out; 0: a file of no mount
    /// (a memory file's).
    dev: u32 = 0,
};

/// The file's inode number: what tells it from every other file of its
/// mount (`Node.ino`). Never `Node.ctx`, which may be an address of the
/// kernel's: a node without a number says 0, which `/test/inodes` looks
/// for, not where the kernel is.
pub fn inoOf(node: *const Node) u64 {
    return node.ino;
}

/// The next inode number for a file of no mount (a memory file's, on the
/// anonymous device 0:1 `stat` gives them): given out in order, as
/// Linux's `get_next_ino`, once when the file is made; never 0. One
/// atomic add, on any CPU.
pub fn nextIno() u64 {
    return next_ino.fetchAdd(1, .monotonic);
}

var next_ino: std.atomic.Value(u64) = .init(1);

/// The first minor of the anonymous device numbers the mounts are, a slot
/// each (`devOfSlot`); those below are the kernel's own filesystems',
/// the same wherever they are mounted (`Fs.dev`: `/proc`, `/sys`, `/dev`).
pub const FIRST_MOUNT_MINOR = 32;

/// The device number `stat` gives every file of the mount in slot `i`: an
/// anonymous one (major 0), as Linux's for a filesystem on no device of
/// its own. Encoded as Linux's `new_encode_dev`, which for major 0 and a
/// minor below 256 is the minor.
pub fn devOfSlot(i: usize) u32 {
    return @intCast(FIRST_MOUNT_MINOR + i);
}

/// The device number of the mount `m` in slot `i`: its filesystem's own
/// where it has one (`Fs.dev`), else its slot's.
fn devOfMount(m: *const Mount, i: usize) u32 {
    return if (m.fs.dev != 0) m.fs.dev else devOfSlot(i);
}

/// The device number of the mount `path` is in; 0 if it is in none.
pub fn devAt(path: []const u8) u32 {
    const at = resolve(path) orelse return 0;
    defer at.done();
    return at.dev();
}

/// `devAt` of the mount the walk of `path` ended in (`walked`), found
/// again by its id; the path's mount else.
pub fn devAtWalked(path: []const u8, walked: ?*const Walked) u32 {
    if (walked) |w| if (atWalked(path, w)) |at| {
        defer at.done();
        return at.dev();
    };
    return devAt(path);
}

/// Operations a filesystem implements for its nodes.
pub const Ops = struct {
    /// Copy up to `buf.len` bytes starting at `offset` into `buf`. Returns the
    /// number of bytes copied, or 0 at or past the end of the file.
    read: *const fn (node: *const Node, offset: u64, buf: []u8) usize,
    /// `read` for a file whose reads can fail (one on a disk): the error
    /// instead of a short count. `read` is then what it gives, with 0 for
    /// an error, for callers that cannot tell one.
    read_checked: ?*const fn (node: *const Node, offset: u64, buf: []u8) Error!usize = null,
    /// `read_checked` straight into user memory at `addr`, for a file whose
    /// pages the page cache has (`pagecache.readUser`): no buffer of the
    /// kernel's between, and a page of user memory that would fault stops
    /// it (`UserRead.stopped`; the caller moves that part through a
    /// buffer, where the fault can be handled). Null: through a buffer
    /// only (`readUser` says stopped at 0).
    read_user: ?*const fn (node: *const Node, offset: u64, addr: u64, len: usize) Error!UserRead = null,
    /// Write `data` at `offset`, growing the file as needed, and return
    /// the bytes written. Null for a file that cannot be written.
    write: ?*const fn (node: *const Node, offset: u64, data: []const u8) Error!usize = null,
    /// Make the file exactly `size` bytes.
    truncate: ?*const fn (node: *const Node, size: u64) Error!void = null,
    /// The file's size now, for a file whose size changes (`Node.size`
    /// is what it was when the node was made).
    size: ?*const fn (node: *const Node) u64 = null,
    /// For a file a shared mapping can map (`MAP_SHARED`): the page at
    /// `offset`, with one more owner taken for the mapping's entry
    /// (`pmm.share`); `error.PastEnd` beyond the file. Called with the
    /// address-space lock held: takes no lock that sleeps.
    map_page: ?*const fn (node: *const Node, offset: u64) MapError!u64 = null,
    /// A region of a mapping of it comes (`take`) or goes: it holds the
    /// file meanwhile. `may_write`: a shared mapping that may write.
    hold_map: ?*const fn (node: *const Node, take: bool, may_write: bool) void = null,
    /// For a device's memory that a shared mapping maps (a region of
    /// kind `.device`, whose pages are never the process's): the page at
    /// `offset` (of the node's `ctx`), null past its end or once the
    /// device took it back. Called with the address-space lock held:
    /// takes no lock that sleeps. `device_path` is what
    /// `/proc/<pid>/maps` names it by.
    device_page: ?*const fn (ctx: u64, offset: u64) ?DevicePage = null,
    device_path: ?*const fn (ctx: u64) []const u8 = null,
    /// For a file on a disk that a shared mapping maps through the page
    /// cache (`filemap.zig`): the node of the file's object, which the
    /// mapping maps, made on the first use and held once for the caller.
    /// Sleeps.
    map_object: ?*const fn (node: *const Node) Error!Node = null,
    /// `map_object` for a caller that does not map the object: a writer of
    /// the file counted (`filemap.writerOf`). Null: the file has no object
    /// to count its writers by.
    file_object: ?*const fn (node: *const Node) Error!Node = null,
    /// A file on a disk, whose reads may wait for it: a page fault of a
    /// private mapping of it reads the page with the address-space lock let
    /// go (`user_memory.handleFault`); and `read` and `write` move its data
    /// in pieces of up to 64 KiB, not 256 bytes, since each call into its
    /// filesystem costs more than a copy.
    on_disk: bool = false,
    /// Its times and number of names, for `stat`; null for a file whose
    /// times are not kept (those of the image: the boot time is given).
    meta: ?*const fn (node: *const Node) Meta = null,
    /// Its permission bits, for a filesystem that keeps them but no other
    /// metadata (the image's tar headers).
    mode: ?*const fn (node: *const Node) u16 = null,
    /// Set its access and modification times (null: leave it; nanoseconds
    /// since 1970); the change time becomes now.
    set_times: ?*const fn (node: *const Node, atime: ?i64, mtime: ?i64) Error!void = null,
    /// Set its permission bits (`fchmod`).
    set_mode: ?*const fn (node: *const Node, mode: u16) Error!void = null,
    /// Give it an owner and group (`fchown`; null: unchanged), and with
    /// `clear_setid` clear its set-ID bits in the same change
    /// (`withoutSetid`, for what is not a directory).
    set_owner: ?*const fn (node: *const Node, uid: ?u32, gid: ?u32, clear_setid: bool) Error!void = null,
    /// A file that can go away while someone uses it is counted: every
    /// node `Fs.lookup` or `Fs.create` hands out holds the file until it
    /// is given to `release`; `retain` makes a second holder of one. Null
    /// where files stay for good.
    retain: ?*const fn (node: *const Node) void = null,
    release: ?*const fn (node: *const Node) void = null,
    /// Put what was written to the file on the medium (`fsync`; with
    /// `data_only`, `fdatasync`: its size and data, not its times), and
    /// return `error.Io` if that failed or ever failed since the file was
    /// last rewritten or truncated. Null for a file kept in memory only:
    /// there is nothing to put anywhere.
    sync: ?*const fn (node: *const Node, data_only: bool) Error!void = null,
    /// A descriptor of it is closed (`close`): an error its filesystem met
    /// writing back what was written through this node, since the node
    /// last told one, is told now, once (Linux's `errseq`; the file's
    /// writes are in its pages only until write-back). Null: none can be.
    flush: ?*const fn (node: *const Node) Error!void = null,
    /// For a node that stands for a file which can be replaced under it (a
    /// file of a read-only layer of a filesystem laid over others, which
    /// follows its copy: `fs/overlay.zig`): the node of the file it stands
    /// for now, held once for the caller. What a mapping maps
    /// (`nodeNow`), so that it stays on the file it was made on.
    now: ?*const fn (node: *const Node) Node = null,
};

/// The node of the file `node` stands for now (`Ops.now`), or `node`
/// itself, held once more either way: what a mapping of it is made on.
pub fn nodeNow(node: *const Node) Node {
    if (node.ops.now) |f| return f(node);
    retain(node);
    return node.*;
}

/// `Ops.flush` of `node`, if it has one.
pub fn flush(node: *const Node) Error!void {
    if (node.ops.flush) |f| return f(node);
}

pub const MapError = error{ PastEnd, OutOfMemory };

/// A page of a device's memory (`Ops.device_page`): its physical address
/// and the bits of a page-table entry that choose its memory type
/// (PCD, PWT, PAT).
pub const DevicePage = struct { phys: u64, cache: u64 };

/// Whether a shared mapping can map the file's pages themselves.
pub fn canMapShared(node: *const Node) bool {
    return node.ops.map_page != null;
}

/// What `stat` tells about a file besides its size.
/// `ino`: an inode number that stays the same (as `Node.ino`), or 0.
/// `dev`: the mount's device number, written by the VFS (`metaAt`,
/// `statFile`), not by the filesystem.
pub const Meta = struct { atime: i64, mtime: i64, ctime: i64, nlink: u32, mode: u16, uid: u32 = 0, gid: u32 = 0, ino: u64 = 0, dev: u32 = 0 };

/// What `stat` tells about a file, by its handle (`Fs.file_meta`).
pub const FileMeta = struct { size: u64, meta: Meta };

/// The file's times and names, if its filesystem keeps them.
pub fn metaOf(node: *const Node) ?Meta {
    return if (node.ops.meta) |f| f(node) else null;
}

/// A file's permission bits, where its filesystem keeps them.
pub fn modeOfNode(node: *const Node) ?u16 {
    if (node.ops.meta) |f| return f(node).mode;
    if (node.ops.mode) |f| return f(node);
    return null;
}

/// Set the file's times (`utimensat`). `error.ReadOnly` for a file whose
/// times are not kept.
pub fn setTimes(node: *const Node, atime: ?i64, mtime: ?i64) Error!void {
    const f = node.ops.set_times orelse return error.ReadOnly;
    return f(node, atime, mtime);
}

/// A mounted filesystem: turns paths into nodes.
pub const Fs = struct {
    /// Filesystem-specific state passed back to `lookup`.
    ctx: *anyopaque,
    /// Return the node for `path`, or null if it doesn't exist.
    lookup: *const fn (ctx: *anyopaque, path: []const u8) ?Node,
    /// Whether `path` is a directory. A filesystem without the function
    /// has none but its root.
    is_dir: ?*const fn (ctx: *anyopaque, path: []const u8) bool = null,
    /// The next entry of the directory `dir` after the place `cookie`
    /// stands for (0: the first), with its name in `name_buf`; null at the
    /// end. `cookie` is moved past the entry returned; what it means is
    /// the filesystem's business, as long as it stays below 2^63. A
    /// filesystem without the function has only empty directories.
    next: ?*const fn (ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?DirEntry = null,
    /// What the symbolic link `path` points to, as it was stored (absolute,
    /// or relative to the directory the link is in), copied into `buf` as
    /// far as it fits; its whole length is returned. Null if `path` is not
    /// a link. A filesystem without the function has none. Copied, not
    /// lent: a link of a filesystem that changes can go meanwhile.
    readlink: ?*const fn (ctx: *anyopaque, path: []const u8, buf: []u8) ?usize = null,
    /// The handle of the filesystem's own directory (its root): the calls
    /// that change a name or what it names find it by `Name.dir` and
    /// `Name.name`, and never read a path. Its handles then name the same
    /// thing for as long as it is mounted, or nothing: one is never given
    /// to another file or directory (myfs's inode numbers, the filesystem
    /// in memory's entry numbers, FAT32's numbers for its directories and
    /// places of its files' entries counted with their reuse). Every
    /// filesystem that can be changed has one. 0: one that cannot be.
    root: u64 = 0,
    /// A directory's handle (`What.handle`) lasts: it is that directory's
    /// for as long as the filesystem is mounted, wherever it is renamed
    /// to, its only one, and never another's after it (myfs's inode
    /// numbers, the filesystem in memory's entry numbers, EROFS's places
    /// on a volume that does not change, and of a filesystem laid over
    /// such ones the handle of the topmost read-only layer that has the
    /// directory, or the top's own: `fs/overlay.zig`). The cache of names then keeps
    /// the names in a directory under an id made of the mount's and that
    /// handle (`dirId`), the same one whenever the directory is looked up
    /// again, and a walk from a held directory starts at it (`From`),
    /// with no walk to it. So too the filesystems the kernel makes up,
    /// `/proc`, `/sys` and `/dev/pts`, whose handles say what a directory
    /// is (a process's, a thread's, the place of one in `/sys`), and whose
    /// `what_in` finds the name by that (`fs/proc.zig`); and FAT32, which
    /// numbers its directories itself (`fs/fatfs.zig`), and the archive in
    /// memory, whose names never change (`fs/tarfs.zig`). False: a
    /// directory is known by where a walk from the root finds it, and one
    /// held is walked to by its path: an archive in memory read without
    /// an index.
    dirs_last: bool = false,
    /// The filesystem whose handles this one's are, where it is a part of
    /// another (a directory of one as a filesystem of its own:
    /// `fs/subtree.zig`); null: its own (`ctx`). A directory seen through
    /// two mounts, such a part and the whole, is one in the tree of held
    /// directories (`dirs.Key`, `identOf`), so a `rename` through either
    /// is told to what is held through the other.
    ident: ?*anyopaque = null,
    /// The functions that change the filesystem; all null for one that
    /// cannot be changed. Each is given the name it changes as the
    /// directory it is in and the name there (`Name`), and says
    /// `error.Stale` if the name is not what the caller found it to be
    /// (`Name.was`) by the time it acts, under whatever it takes its
    /// changes in turn with. `create` makes an empty file and returns its
    /// node (to be released, like one from `lookup`).
    create: ?*const fn (ctx: *anyopaque, at: *const Name) ChangeError!Node = null,
    /// `create` of a file with its mode and owner (`Made`), in the same
    /// change, as Linux makes an inode: setting them after would be one
    /// or two changes more. Null: `createAs` makes the file, then sets them
    /// through its node.
    create_as: ?*const fn (ctx: *anyopaque, at: *const Name, as: *const Made) ChangeError!Node = null,
    /// A file's handle (`What.handle`) is its inode number (`Node.ino`):
    /// the name `create` made is kept in the cache of names at once, as
    /// the file its node is (Linux's `d_instantiate`), and the first walk
    /// to it asks the filesystem nothing (myfs).
    ino_handles: bool = false,
    /// `mkdir` makes the directory with its permission bits `mode` and
    /// its owner and group `uid` and `gid`, in the same change, as Linux
    /// makes an inode with them; a filesystem that cannot keep a mode of
    /// its own applies its rules (FAT's mount umask).
    mkdir: ?*const fn (ctx: *anyopaque, at: *const Name, mode: u16, uid: u32, gid: u32) ChangeError!void = null,
    unlink: ?*const fn (ctx: *anyopaque, at: *const Name) ChangeError!void = null,
    rmdir: ?*const fn (ctx: *anyopaque, at: *const Name) ChangeError!void = null,
    rename: ?*const fn (ctx: *anyopaque, old: *const Name, new: *const Name) ChangeError!void = null,
    /// Special files: FIFOs (named pipes), sockets' names and device nodes,
    /// a name and a word each (`devices.Special`): the word of the one at
    /// `path`, null if that is none; and making one of word `id` at `at`
    /// with its permission bits `mode` and its owner and group `uid` and
    /// `gid`, in the same change, as Linux makes an inode with them.
    /// A FIFO's pipe and a socket are the kernel's (`fifo.zig`,
    /// `unix.zig`), a node opens the device of its number (`devices.zig`).
    /// A filesystem that cannot hold one answers `error.NotPermitted`
    /// (FAT, as Linux's).
    fifo_at: ?*const fn (ctx: *anyopaque, path: []const u8) ?u64 = null,
    mkfifo: ?*const fn (ctx: *anyopaque, at: *const Name, id: u64, mode: u16, uid: u32, gid: u32) ChangeError!void = null,
    /// A symbolic link at `at` to `target`, owned by `uid` and `gid` from
    /// the start; a second name `new` for the file at `old` (a hard link:
    /// `error.Invalid` for what is not a file).
    symlink: ?*const fn (ctx: *anyopaque, at: *const Name, target: []const u8, uid: u32, gid: u32) ChangeError!void = null,
    /// The permission bits of what `path` names (its root included); and
    /// giving what `at` names others (`chmod`). Null where they are not
    /// kept.
    mode_of: ?*const fn (ctx: *anyopaque, path: []const u8) ?u16 = null,
    set_mode: ?*const fn (ctx: *anyopaque, at: *const Name, mode: u16) ChangeError!void = null,
    /// The owner and group of what `path` names, and giving what `at`
    /// names others (`chown`, `lchown`: links not followed here; null:
    /// unchanged).
    owner_of: ?*const fn (ctx: *anyopaque, path: []const u8) ?[2]u32 = null,
    /// What `stat` says of what `path` names besides its type and size,
    /// into `out`, for a filesystem that keeps it for directories too (an
    /// image on a disk); false if there is nothing there. Null: not kept.
    meta_of: ?*const fn (ctx: *anyopaque, path: []const u8, out: *Meta) bool = null,
    /// With `clear_setid`, the set-ID bits of what is not a directory
    /// are cleared in the same change as the owner (`withoutSetid`):
    /// never a moment with the new owner and the bits.
    set_owner: ?*const fn (ctx: *anyopaque, at: *const Name, uid: ?u32, gid: ?u32, clear_setid: bool) ChangeError!void = null,
    link: ?*const fn (ctx: *anyopaque, old: *const Name, new: *const Name) ChangeError!void = null,
    /// Whether something of the filesystem is in use (a file of it open),
    /// so that it cannot be unmounted. Null: it never is.
    busy: ?*const fn (ctx: *anyopaque) bool = null,
    /// Put everything changed in the filesystem on the medium (`syncfs`,
    /// `sync`, and `fsync` of a directory), with `error.Io` if that failed
    /// or ever failed since it was mounted. Null: kept in memory only.
    sync: ?*const fn (ctx: *anyopaque) Error!void = null,
    /// How large it is and how full, for `statfs`. Null: in memory.
    statfs: ?*const fn (ctx: *anyopaque, out: *Space) void = null,
    /// What `path` names, in one call, for the cache of names: into
    /// `out`, a link's target copied into `target` as far as it fits.
    /// `.unknown` if that could not be found out (a read failed), which
    /// is not kept. Null: the VFS asks `readlink`, `is_dir`, `fifo_at`
    /// and `lookup` in turn.
    what: ?*const fn (ctx: *anyopaque, path: []const u8, out: *What, target: []u8) void = null,
    /// The node of the file whose handle `what` gave (`What.handle`),
    /// as `lookup` would give it, with no path walked; null if it is not
    /// a file (any more), and the VFS then asks `lookup`. `in`: of a
    /// file the filesystem said is a read-only layer's (`What.lower`),
    /// the directory it was found in and its name there (`Name.dir` 0:
    /// not known), for a filesystem that keeps where an open file is (one
    /// laid over others, which copies the file up there: null without
    /// the directory); of any other file they need not be given. Null:
    /// `lookup` is asked.
    node_of: ?*const fn (ctx: *anyopaque, handle: u64, in: *const Name) ?Node = null,
    /// What `stat` says of the file whose handle `what` gave, into `out`,
    /// with no node made (nothing held, nothing listed): false if it is
    /// not a file (any more) or could not be read, and the VFS then makes
    /// its node. Null: the node is made.
    file_meta: ?*const fn (ctx: *anyopaque, handle: u64, out: *FileMeta) bool = null,
    /// What `stat` says of the directory, link or FIFO whose handle `what`
    /// gave, into `out`, by the handle with no path walked; false if it is
    /// none of those any more or could not be read, and the VFS then asks
    /// by the path (`meta_of`). Null: asked by the path. Only of a
    /// filesystem whose directories' handles last (`dirs_last`), whose
    /// handles name the same thing for as long as it is mounted.
    meta_at: ?*const fn (ctx: *anyopaque, handle: u64, out: *Meta) bool = null,
    /// The target of the symbolic link whose handle `what` gave, copied
    /// into `buf` as far as it fits, its whole length returned
    /// (`readlink` of what a walk found, with no walk of its path); null
    /// if it is not a link (any more). Null: `what` or `readlink` is
    /// asked, by the path.
    link_of: ?*const fn (ctx: *anyopaque, handle: u64, buf: []u8) ?usize = null,
    /// Names are found without regard to the case of ASCII letters (FAT32):
    /// the cache of names keeps one entry for every spelling.
    fold_case: bool = false,
    /// Nothing of it is kept in the cache of names: what its names are
    /// changes without a change through the VFS, and with who asks
    /// (`/proc`: processes come and go, `self` is the caller's). Every
    /// walk in it asks `what`, a name at a time.
    uncached: bool = false,
    /// Its files are texts the kernel makes when one is opened, by the
    /// handle `what` gave (`fs/proc.zig`, `fs/sysfs.zig`): the system
    /// call layer makes and opens them (`Kind.generated`); `lookup` has
    /// none.
    generated: bool = false,
    /// Its type, as `/proc/mounts` names it (Linux's name for it where
    /// Linux has one: "erofs", "vfat", "tmpfs", "overlay"); and the block
    /// device it is on (`blk.Device.name`; "": none, the type is its
    /// source). Set by the filesystem, and the device by whatever mounts
    /// a volume (`blockfs.zig`).
    kind: []const u8 = "none",
    device: []const u8 = "",
    /// The device number `stat` gives everything of it, wherever it is
    /// mounted, for a filesystem that has one of its own (the kernel's
    /// `/dev` and `/dev/pts`: `fs/devtmpfs.zig`, `fs/devpts.zig`); 0:
    /// its mount's (`devOfSlot`).
    dev: u32 = 0,

    /// What a filesystem that can be the writable layer under a filesystem
    /// laid over others (an overlay) offers it: each call one operation,
    /// whole or not there after a crash. Null for every other filesystem;
    /// the VFS itself calls none of them.
    ///
    /// A whiteout at `at` (a name taken away from the layers below), in
    /// place of what is there: a name of anything but a directory, or a
    /// directory holding nothing but whiteouts (`error.NotEmpty` for one
    /// with anything else).
    whiteout: ?*const fn (ctx: *anyopaque, at: *const Name) ChangeError!void = null,
    /// `rename`, leaving a whiteout at `old`.
    rename_whiteout: ?*const fn (ctx: *anyopaque, old: *const Name, new: *const Name) ChangeError!void = null,
    /// `rmdir` of a directory empty but for whiteouts (which go with it),
    /// leaving a whiteout at `at`.
    rmdir_whiteout: ?*const fn (ctx: *anyopaque, at: *const Name) ChangeError!void = null,
    /// `mkdir` over a whiteout (or where nothing is), the directory opaque
    /// (`What.opaque_dir`): the layers below are not looked into under it.
    /// Made with its mode and owner and group, as `mkdir`.
    mkdir_opaque: ?*const fn (ctx: *anyopaque, at: *const Name, mode: u16, uid: u32, gid: u32) ChangeError!void = null,
    /// A file with no name, of mode `mode`, owner `uid` and group `gid`:
    /// its node (to be released), read and written as any file's. Freed
    /// when it is let go of, or by a crash, unless `link_unnamed` names it
    /// first.
    create_unnamed: ?*const fn (ctx: *anyopaque, mode: u16, uid: u32, gid: u32) Error!Node = null,
    /// The file of `node` (made by `create_unnamed`) named `at`, over a
    /// whiteout there or where nothing is; with `whiteout_at`, a whiteout
    /// put there too (as `whiteout` puts one), in the same operation.
    link_unnamed: ?*const fn (ctx: *anyopaque, node: *const Node, at: *const Name, whiteout_at: ?*const Name) ChangeError!void = null,
    /// A copy of a lower layer's directory at `at`, or of its symbolic
    /// link to `target`: made with the mode (a directory's), owner and
    /// times `copy` gives, where nothing is; the directory it is made in
    /// keeps its times (what is seen there did not change).
    mkdir_as: ?*const fn (ctx: *anyopaque, at: *const Name, copy: *const CopyOf) ChangeError!void = null,
    symlink_as: ?*const fn (ctx: *anyopaque, at: *const Name, target: []const u8, copy: *const CopyOf) ChangeError!void = null,
    /// For a filesystem laid over others: what `at` names copied from
    /// the read-only layer that has it to the writable one, before it is
    /// changed (`prepareWrite`): a file with its data (without, if
    /// `keep_data` is false: it is to be emptied), mode, owner and times.
    /// Nothing if it is on the writable layer already. The VFS calls it for
    /// a file its walk found marked `What.lower`, as a change of the name.
    copy_up: ?*const fn (ctx: *anyopaque, at: *const Name, keep_data: bool) ChangeError!void = null,
    /// Set the access and modification times (null: leave it; nanoseconds
    /// since 1970) of what `at` names, without following a link there:
    /// a directory's and a link's too (`utimensat`). Null: by a file's
    /// node only (`Ops.set_times`).
    set_times: ?*const fn (ctx: *anyopaque, at: *const Name, atime: ?i64, mtime: ?i64) ChangeError!void = null,
    /// The entries of `dir` from `cookie` on, each handed to `to`
    /// (`List.put`) until it takes no more or the directory ends: `next`
    /// for as many entries as are taken, with the directory found once.
    /// `cookie` is moved past the last entry taken (at the end, where
    /// `next` leaves it). A filesystem without it is asked by `next`, an
    /// entry at a time (`listIn`).
    list: ?*const fn (ctx: *anyopaque, dir: []const u8, cookie: *u64, to: *List) void = null,
    /// `what` of the name `name` in the directory whose handle is `dir`
    /// (as `what` gave it): the directory found by its handle, not walked
    /// to by its path (Linux's `->lookup` of a directory's inode). Only
    /// for a filesystem whose directories' handles last (`dirs_last`).
    /// Null: `what` of the path.
    what_in: ?*const fn (ctx: *anyopaque, dir: u64, name: []const u8, out: *What, target: []u8) void = null,
};

/// A name in a directory of a filesystem: what a call that changes the
/// name, or what it names, is given (Linux's parent `dentry` and `qstr`).
pub const Name = struct {
    /// The directory the name is in: its handle, as the filesystem's
    /// `what` gave it (`Fs.root` for a name in the mount's own directory).
    /// 0 for the mount's own directory itself (then `name` is empty, and
    /// `was` is `Fs.root`).
    dir: u64 = 0,
    /// The name in it.
    name: []const u8 = "",
    /// The handle of what the caller found the name to be, which its
    /// change is of: the filesystem refuses (`error.Stale`) if the name
    /// is another's, or nobody's, by the time it acts. 0: nothing is
    /// expected (nothing was found there, or there was no walk's answer).
    was: u64 = 0,
};

/// The name at `path` (inside `fs`) as `fs` is given it, into `out`, with
/// `was` for it to find there (0: nothing expected): the directory asked
/// of `fs` by the path, now. For a caller that has a filesystem and no
/// walk of a mount of it: a filesystem laid over others, of its writable
/// layer, under what its changes take turns at; and tests.
/// `error.NotFound` or `error.NotDirectory` if the directory is none;
/// `error.ReadOnly` for a filesystem that cannot be changed (`Fs.root` 0).
pub fn nameIn(fs: *const Fs, path: []const u8, was: u64, out: *Name) Error!void {
    out.* = .{ .name = lastName(path), .was = was };
    if (fs.root == 0) return error.ReadOnly;
    if (path.len == 1) {
        out.name = "";
        out.was = fs.root;
        return;
    }
    const cut = std.mem.lastIndexOfScalar(u8, path, '/').?;
    if (cut == 0) {
        out.dir = fs.root;
        return;
    }
    var w: What = .{};
    whatIn(fs, path[0..cut], &w, &.{});
    if (w.kind == .directory and w.handle != 0) {
        out.dir = w.handle;
        return;
    }
    return switch (w.kind) {
        .unknown, .directory => error.Io,
        .none => error.NotFound,
        else => error.NotDirectory,
    };
}

/// What a copy of a lower layer's directory or link is made with
/// (`Fs.mkdir_as`, `Fs.symlink_as`): the lower one's mode, owner and
/// times (null: now).
pub const CopyOf = struct { mode: u16 = 0o755, uid: u32 = 0, gid: u32 = 0, atime: ?i64 = null, mtime: ?i64 = null };

/// The filesystem laid over others (`fs/overlay.zig`), reached through
/// here by the host's tests, whose `vfs` module is this file.
pub const overlay = @import("fs/overlay.zig");
/// A directory of a filesystem as one of its own (`fs/subtree.zig`), for
/// the same tests.
pub const subtree = @import("fs/subtree.zig");

/// What a name is, as a filesystem says it (`Fs.what`).
pub const What = struct {
    kind: names_core.Kind = .unknown,
    /// The filesystem's own for it, for `Fs.node_of` (0: none).
    handle: u64 = 0,
    /// A special file's word (`Fs.fifo_at`, `devices.Special`).
    fifo: u64 = 0,
    /// A link's whole target length.
    target_len: usize = 0,
    /// For a filesystem laid over others, which asks its layers: the name
    /// is a whiteout, and the layers below are not asked about it; to
    /// that filesystem, nothing is there. `kind` says what it is to a
    /// program of a filesystem mounted alone, and is all the VFS goes by
    /// (myfs: `.other`, a character device 0/0 as Linux shows overlayfs's
    /// whiteouts in an upper directory, which the VFS has no node for).
    whiteout: bool = false,
    /// With `kind` `.directory`: the directory is opaque, and the layers
    /// below are not looked into under it. To the VFS, a directory.
    opaque_dir: bool = false,
    /// With `kind` `.file`, from a filesystem laid over others: the file
    /// is a read-only layer's, which a change copies first
    /// (`Fs.copy_up`, `prepareWrite`). Kept in the cache of names, so that
    /// a file of the writable layer opened for writing costs no more.
    lower: bool = false,
    /// With `kind` `.symlink`: the link leads to an object, not to a path
    /// (Linux's "magic links": `/proc/<pid>/fd/<n>`, `cwd`): its target
    /// is a text for `readlink`, and for a walk that goes on through it;
    /// a walk that ends at it, for a caller that acts on the object
    /// (`walk`'s `objects`), stops there, and the caller finds the object
    /// by `handle`. Only of a filesystem nothing is kept of
    /// (`Fs.uncached`).
    magic: bool = false,
    /// With `kind` `.symlink`: the caller may not read the link nor
    /// follow it (`error.AccessDenied`; `readlink` `EACCES`): another
    /// process's `/proc/<pid>/cwd` and the like to who may not trace
    /// it, as Linux's `proc_fd_access_allowed`. Its target is not told
    /// (`target_len` 0). Only of a filesystem nothing is kept of.
    refused: bool = false,
};

/// `fs.what` of `path`, or what the other calls of `fs` say if it has
/// none. For a filesystem made of others (`fs/overlay.zig`) too.
pub fn whatIn(fs: *const Fs, path: []const u8, out: *What, target: []u8) void {
    if (fs.what) |f| return f(fs.ctx, path, out, target);
    whatByCalls(fs, path, out, target);
}

/// `fs.list` of `dir`, or `fs.next` an entry at a time if it has none
/// (`Fs.list`). For a filesystem made of others (`fs/overlay.zig`) too.
pub fn listIn(fs: *const Fs, dir: []const u8, cookie: *u64, to: *List) void {
    if (fs.list) |f| return f(fs.ctx, dir, cookie, to);
    listByNext(fs.ctx, fs.next orelse return, dir, cookie, to);
}

/// `whatIn` of a filesystem without `what`, in a frame of its own (under
/// a walk, `whatIn`'s is under the filesystem's).
noinline fn whatByCalls(fs: *const Fs, path: []const u8, out: *What, target: []u8) void {
    out.* = .{ .kind = .none };
    if (path.len == 1) {
        out.kind = .directory;
        return;
    }
    if (fs.readlink) |f| if (f(fs.ctx, path, target)) |n| {
        out.* = .{ .kind = .symlink, .target_len = n };
        return;
    };
    // (In the order `syscall.named` asked them before there was a cache.)
    if (fs.fifo_at) |f| if (f(fs.ctx, path)) |id| {
        out.* = .{ .kind = .fifo, .fifo = id };
        return;
    };
    if (fs.lookup(fs.ctx, path)) |node| {
        release(&node);
        out.kind = .file;
        return;
    }
    if (fs.is_dir) |f| if (f(fs.ctx, path)) {
        out.kind = .directory;
    };
}

/// What `statfs` says of a filesystem on a disk.
pub const Space = struct {
    /// Its `f_type` (a magic number of its own).
    magic: i64,
    block_size: u32,
    blocks: u64,
    free: u64,
    /// Free for anyone (`f_bavail`).
    available: u64,
    files: u64,
    free_files: u64,
    read_only: bool,
};

/// `Fs.sync` of the filesystem `path` is on; nothing for one in memory.
pub fn syncAt(path: []const u8) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().sync orelse return;
    return f(at.fs().ctx);
}

/// `fsync` of the held directory `d`: its filesystem's `Fs.sync`, of the
/// mount it was held in (`dirs.Place`), wherever it has been renamed to,
/// and removed or not, as Linux syncs the filesystem of the inode. One
/// with no mount known is synced where its path is (`syncAt`); nothing
/// if that mount has gone.
pub fn syncHeld(d: *const Dir, path: []const u8) Error!void {
    const place = &d.place;
    if (place.instance == 0) return if (dirs.isGone(d)) {} else syncAt(path);
    const p = pinAs(&slots[place.slot], place.instance) orelse return;
    defer p.done();
    const m = p.mount();
    const f = m.fs.sync orelse return;
    return f(m.fs.ctx);
}

/// `Fs.sync` of every filesystem mounted (`sync`). False if one failed.
pub fn syncAll() bool {
    var ok = true;
    for (&slots) |*s| {
        const p = pin(s) orelse continue;
        defer p.done();
        const m = p.mount();
        const f = m.fs.sync orelse continue;
        f(m.fs.ctx) catch {
            ok = false;
        };
    }
    return ok;
}

/// What `statfs` says of the filesystem `path` is on, into `out`; false
/// for one kept in memory.
pub fn spaceAt(path: []const u8, out: *Space) bool {
    const at = resolve(path) orelse return false;
    defer at.done();
    const f = at.fs().statfs orelse return false;
    f(at.fs().ctx, out);
    return true;
}

/// `spaceAt` of the filesystem the walk of `path` found it in: in the
/// mount the walk ended in, nothing resolved again (`atFor`).
pub fn spaceWalked(path: []const u8, walked: ?*const Walked, out: *Space) bool {
    var w = walked;
    const at = atFor(path, &w) orelse return false;
    defer at.done();
    const f = at.fs().statfs orelse return false;
    f(at.fs().ctx, out);
    return true;
}

/// The permission bits of what `path` names, where its filesystem keeps
/// them (null elsewhere).
pub fn modeOf(path: []const u8) ?u16 {
    const at = resolve(path) orelse return null;
    defer at.done();
    const f = at.fs().mode_of orelse return null;
    return f(at.fs().ctx, at.rest);
}

/// `modeOf` of what the walk of `path` found (`walked`): by the handle
/// (`Fs.meta_at`) for as long as that handle lasts, else by the path in
/// the mount the walk ended in. Nothing is walked again.
pub fn modeOfWalked(path: []const u8, walked: ?*const Walked) ?u16 {
    var w = walked;
    const at = atFor(path, &w) orelse return null;
    defer at.done();
    var m: Meta = undefined;
    if (metaAtFound(&at, w, &m)) return m.mode;
    const f = at.fs().mode_of orelse return null;
    return f(at.fs().ctx, at.rest);
}

/// Give what `path` names the permission bits `mode`. `error.ReadOnly`
/// where they are not kept.
pub fn setMode(path: []const u8, mode: u16) Error!void {
    return byPath(setModeWalked(path, null, mode));
}

/// `setMode` of what the walk of `path` found (`walked`; null: by the
/// path alone): `error.Stale` if the path names something else now
/// (`OfObject`).
pub fn setModeWalked(path: []const u8, walked: ?*const Walked, mode: u16) ChangeError!void {
    return settle(setModeOnce, .{ path, walked, mode }, walked == null);
}

fn setModeOnce(path: []const u8, walked: ?*const Walked, mode: u16) ChangeError!void {
    var c: OfObject = undefined;
    try c.begin(path, walked);
    defer c.end();
    const f = c.at.fs().set_mode orelse return error.ReadOnly;
    const kept = attrsChange(&c);
    defer if (kept) dirattrs.changeEnd();
    return f(c.at.fs().ctx, &c.name, mode) catch |e| refused(e);
}

/// A change of the permission bits or owner of what `c` names is about
/// to be asked of its filesystem: counted, if that is or may be a
/// directory, so that what is kept of directories' bits is wrong from now
/// (`dirattrs.changeBegin`; the caller ends it, `dirattrs.changeEnd`).
/// Not counted only for what the walk found to be no directory by a
/// handle its filesystem holds the change to (`Name.was`): a file's bits
/// are not kept, and its changes (a set-ID bit cleared by a write) leave
/// the directories' alone.
fn attrsChange(c: *const OfObject) bool {
    if (c.at.fs().root != 0) if (c.w) |w| if (w.handle != 0) switch (w.kind) {
        .file, .symlink, .fifo, .other => return false,
        .directory, .none, .unknown => {},
    };
    dirattrs.changeBegin();
    return true;
}

/// A file's permission bits (the type's left out), owner and group, which
/// a permission check, a `chmod` or a `chown` is decided by.
pub const Attrs = struct { mode: u16, uid: u32, gid: u32 };

/// What a `chmod` sets, decided by what the object has now: the bits, or
/// the error (`error.NotPermitted`).
pub const ModeDecision = struct {
    ctx: *const anyopaque,
    f: *const fn (ctx: *const anyopaque, now: Attrs) Error!u16,
};

/// What a `chown` sets (null: unchanged), decided the same way.
pub const OwnerDecision = struct {
    ctx: *const anyopaque,
    f: *const fn (ctx: *const anyopaque, now: Attrs) Error![2]?u32,
};

/// `setModeWalked` with the bits `decide` gives from the mode, owner and
/// group of the very object changed (Linux decides under the inode's
/// lock): read of the object the walk found (or, without a walk's
/// answer, the path names now), and the change refused (`error.Stale`)
/// if the name names another by the time its filesystem acts, so that a
/// rename between the two never has one object decide for another.
pub fn setModeChecked(path: []const u8, walked: ?*const Walked, decide: ModeDecision) ChangeError!void {
    return settle(setModeCheckedOnce, .{ path, walked, decide }, walked == null);
}

fn setModeCheckedOnce(path: []const u8, walked: ?*const Walked, decide: ModeDecision) ChangeError!void {
    var c: OfObject = undefined;
    var seen: AttrsSeen = .{};
    try c.beginSeen(path, walked, &seen);
    defer c.end();
    const f = c.at.fs().set_mode orelse return error.ReadOnly;
    const mode = try decide.f(decide.ctx, seen.attrs);
    const kept = attrsChange(&c);
    defer if (kept) dirattrs.changeEnd();
    return f(c.at.fs().ctx, &c.name, mode) catch |e| refused(e);
}

/// `setOwnerWalked` with the owner and group `decide` gives, as
/// `setModeChecked`.
pub fn setOwnerChecked(path: []const u8, walked: ?*const Walked, clear_setid: bool, decide: OwnerDecision) ChangeError!void {
    return settle(setOwnerCheckedOnce, .{ path, walked, clear_setid, decide }, walked == null);
}

fn setOwnerCheckedOnce(path: []const u8, walked: ?*const Walked, clear_setid: bool, decide: OwnerDecision) ChangeError!void {
    var c: OfObject = undefined;
    var seen: AttrsSeen = .{};
    try c.beginSeen(path, walked, &seen);
    defer c.end();
    const f = c.at.fs().set_owner orelse return error.ReadOnly;
    const owner = try decide.f(decide.ctx, seen.attrs);
    const kept = attrsChange(&c);
    defer if (kept) dirattrs.changeEnd();
    return f(c.at.fs().ctx, &c.name, owner[0], owner[1], clear_setid) catch |e| refused(e);
}

/// The mode and owner of what a name names, as `attrsSeen` read them,
/// with what ties them to the change after: the object's handle (`was`)
/// for a filesystem that goes by directories, or the mount's change count
/// they were read at (`gen`) for one that goes by the path.
const AttrsSeen = struct {
    attrs: Attrs = .{ .mode = 0, .uid = 0, .gid = 0 },
    was: u64 = 0,
    /// The mount's change count they were read at, for a filesystem that
    /// goes by the path; null: read beside a change of a name, by the
    /// path alone (`attrsSeen`), and not tied to the count.
    gen: ?u64 = null,
};

/// The mode and owner of what `at.rest` names (what the walk `w` found,
/// if given), into `out`. By the handle, where its filesystem says what
/// it keeps of one (`Fs.meta_at`); else by the path, with no change of a
/// name begun or in progress in the mount around the reading, and the
/// handle the name had then. The filesystem then refuses the change if
/// the name names another by the time it acts (`Name.was`); one that
/// goes by the path is changed only if no change of a name began in the
/// mount since (`OfObject.beginSeen`).
///
/// Read beside a change of a name: `error.Stale` for a call by a walk's
/// answer, which is walked again. A call by the path alone is not turned
/// back for that, so that changes of other names in the mount never make
/// it fail: the name must name the same handle before and after the
/// reading (a name taken away and given back to that object meanwhile is
/// not seen).
noinline fn attrsSeen(at: *const At, w: ?*const Walked, out: *AttrsSeen) ChangeError!void {
    const fs = at.fs();
    var handle: u64 = 0;
    if (w) |found| if (found.kind != .unknown) {
        handle = found.handle;
    };
    if (fs.root != 0 and at.rest.len == 1) handle = fs.root;
    // (By the path alone: the handle the name has now, where the
    // filesystem reads by one.)
    if (fs.root != 0 and handle == 0 and fs.meta_at != null) handle = try handleNow(at, w, 0);
    if (fs.root != 0 and handle != 0) if (fs.meta_at) |f| {
        var m: Meta = undefined;
        if (f(fs.ctx, handle, &m)) {
            out.* = .{ .attrs = .{ .mode = m.mode, .uid = m.uid, .gid = m.gid }, .was = handle };
            return;
        }
    };
    const gen = at.slot.gen.load(.seq_cst);
    const quiet_before = at.slot.changing.load(.seq_cst) == 0;
    if (!quiet_before and w != null) return stale();
    if (fs.root != 0 and at.rest.len != 1) {
        handle = try handleNow(at, w, handle);
    }
    // What `stat` says of it, where the filesystem keeps that (one laid
    // over others says it of a lower layer's too, which the change then
    // copies); else its mode and owner by themselves.
    const attrs: Attrs = read: {
        if (fs.meta_of) |f| {
            var m: Meta = undefined;
            if (f(fs.ctx, at.rest, &m)) break :read .{ .mode = m.mode, .uid = m.uid, .gid = m.gid };
        }
        const mode_of = fs.mode_of orelse return error.ReadOnly;
        const mode = mode_of(fs.ctx, at.rest) orelse {
            // There, with no mode kept (a directory of an image in
            // memory, under a filesystem laid over it): root's, as
            // `stat` says it and as its copy is made.
            var now: What = .{};
            whatIn(fs, at.rest, &now, &.{});
            if (now.kind == .directory) break :read .{ .mode = 0o755, .uid = 0, .gid = 0 };
            return if (w != null) stale() else error.NotFound;
        };
        const owner: [2]u32 = if (fs.owner_of) |f| f(fs.ctx, at.rest) orelse .{ 0, 0 } else .{ 0, 0 };
        break :read .{ .mode = mode, .uid = owner[0], .gid = owner[1] };
    };
    out.* = .{ .attrs = attrs, .was = handle, .gen = gen };
    if (quiet_before and at.slot.changing.load(.seq_cst) == 0 and at.slot.gen.load(.seq_cst) == gen) return;
    if (w != null) return stale();
    out.gen = null;
    if (fs.root != 0 and at.rest.len != 1 and try handleNow(at, null, handle) != handle) return stale();
}

/// The handle `at.rest` names now, which must be `handle` if that is not
/// 0 (else `error.Stale`).
fn handleNow(at: *const At, w: ?*const Walked, handle: u64) ChangeError!u64 {
    var now: What = .{};
    whatIn(at.fs(), at.rest, &now, &.{});
    if (now.kind == .unknown) return error.Io;
    if (now.kind == .none) return if (w != null or handle != 0) stale() else error.NotFound;
    if (handle != 0 and now.handle != handle) return stale();
    return now.handle;
}

/// A change of what a name names (its mode, owner or times), begun: its
/// mount held and the name made ready for its filesystem (`Name`).
///
/// A filesystem that goes by directories is given the directory, the
/// name and what the walk found there, and looks itself whether that is
/// still so (`error.Stale`); a file of a read-only layer under it is
/// copied by the same call (the filesystem's: one laid over others looks,
/// copies and changes in one turn), which is then counted as a change of
/// the name, as the copy gives the name another handle. A filesystem
/// that cannot be changed by a name (`Fs.root` 0: what is changed of its
/// files is changed by their nodes) is looked at here first
/// (`stillFound`).
const OfObject = struct {
    at: At,
    w: ?*const Walked,
    name: Name,
    counted: bool,
    gen: u64,

    noinline fn begin(c: *OfObject, path: []const u8, walked: ?*const Walked) ChangeError!void {
        return c.beginSeen(path, walked, null);
    }

    /// `begin`, with the mode and owner of what the name names read
    /// first into `seen` (if given, `attrsSeen`), and the change then
    /// made only if the name still names that object: what is decided by
    /// them is decided by the object it changes.
    fn beginSeen(c: *OfObject, path: []const u8, walked: ?*const Walked, seen: ?*AttrsSeen) ChangeError!void {
        var w = walked;
        const at = atFor(path, &w) orelse return error.NotFound;
        errdefer at.done();
        if (walked != null and w == null) return stale();
        if (seen) |s| try attrsSeen(&at, w, s);
        c.* = .{ .at = at, .w = w, .name = .{}, .counted = false, .gen = at.slot.gen.load(.seq_cst) };
        if (at.fs().root == 0) {
            // (Read by the path: no change of a name may have begun since.)
            if (seen) |s| if (s.gen) |g| if (g != c.gen) return stale();
            if (!stillFoundBy(&at, w, c.gen)) return stale();
            return prepareWrite(path, w, true);
        }
        if (at.fs().copy_up != null and isLower(&at, w)) {
            c.gen = beginChange(&at);
            c.counted = true;
        }
        errdefer if (c.counted) abandon(&at);
        try named(&at, w, &c.name);
        if (seen) |s| {
            if (c.name.was == 0) c.name.was = s.was else if (c.name.was != s.was) return stale();
        }
    }

    fn end(c: *const OfObject) void {
        if (c.counted) endChangeOf(&c.at, c.w, c.gen);
        c.at.done();
    }
};

/// Whether what `at.rest` names is a file of a read-only layer
/// (`What.lower`), or could be: by what the walk `w` found, else asked.
noinline fn isLower(at: *const At, w: ?*const Walked) bool {
    if (w) |found| if (found.kind != .unknown) return found.lower;
    var a: Answer = undefined;
    whatAt(at, &.{}, &a);
    return a.w.lower or a.w.kind == .unknown;
}

/// How often a call with no walk's answer is made again at once when its
/// filesystem refuses it (`error.Stale`: the directory its path named
/// when the call began is another by the time the filesystem acts, which
/// a filesystem laid over others says); as often again after waiting for
/// the move of a directory in progress, if any (`dirs.awaitMoves`).
const BY_PATH_TRIES = 8;

/// `f(args)`; with `by_path` (a call with no walk's answer, which nobody
/// walks again for) made again while it is refused (`error.Stale`), so
/// that such a call is never `Stale`. The name is there all the while: a
/// refusal is never taken for a name that is not (`error.NotFound`). One
/// refused every time, with the moves waited for, is `error.Io`: a
/// directory moved without end beside it, or a filesystem that refuses
/// what it is given.
inline fn settle(comptime f: anytype, args: anytype, by_path: bool) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    var tries: u8 = 0;
    while (true) : (tries += 1) {
        return @call(.auto, f, args) catch |e| {
            if (e != error.Stale or !by_path) return e;
            if (tries >= 2 * BY_PATH_TRIES) return error.Io;
            if (tries >= BY_PATH_TRIES) dirs.awaitMoves();
            continue;
        };
    }
}

/// The name `at.rest` as its filesystem is given it (`Name`), by what the
/// walk `w` found (null: by the path). `error.ReadOnly` for a filesystem
/// that cannot be changed by a name (`Fs.root` 0).
///
/// The directory: the one the walk found the name in (`Walked.dir`),
/// whatever changed in the mount since the walk. The filesystem acts in
/// that directory wherever it is by then, nothing in one removed, and
/// only if the name there is still what the walk found (`Name.was`); its
/// handle is that directory's for as long as the filesystem is mounted
/// (`Fs.dirs_last`), so one put at the path since is never taken for it.
/// Without a walk's answer (or one that knew no directory), the one the
/// path names now (`dirAt`).
noinline fn named(at: *const At, w: ?*const Walked, out: *Name) ChangeError!void {
    out.* = .{ .name = lastName(at.rest) };
    if (w) |found| if (found.kind != .unknown) {
        out.was = found.handle;
    };
    const root = at.fs().root;
    if (root == 0) return error.ReadOnly;
    if (at.rest.len == 1) {
        // The mount's own directory: no name in any directory of it.
        out.name = "";
        out.was = root;
        return;
    }
    if (w) |found| if (found.dir != 0) {
        out.dir = found.dir;
        return;
    };
    out.dir = try dirAt(at, out.was != 0);
}

/// The handle of the directory the last name of `at.rest` is in, as its
/// filesystem says it now, by the path: for a call with no walk's answer,
/// and for a file asked for by the path after a walk (`dirStill`). If it
/// is no directory: `error.Stale` for a call of something a walk found
/// (`walked`: it was in a directory then, and the call is walked again),
/// else what the path is, which is what the call says of a name that
/// names nothing.
noinline fn dirAt(at: *const At, walked: bool) ChangeError!u64 {
    const cut = std.mem.lastIndexOfScalar(u8, at.rest, '/').?;
    if (cut == 0) return at.fs().root;
    var w: What = .{};
    whatIn(at.fs(), at.rest[0..cut], &w, &.{});
    if (w.kind == .directory and w.handle != 0) return w.handle;
    if (w.kind == .unknown or w.kind == .directory) return error.Io;
    if (walked) return stale();
    return if (w.kind == .none) error.NotFound else error.NotDirectory;
}

/// `named`, after a look whether the name is still what the walk found
/// for a filesystem that cannot be changed by a name (`stillFound`, for
/// what is changed of its files by their nodes; one that can looks
/// itself).
fn namedStill(at: *const At, w: ?*const Walked, gen: u64, out: *Name) ChangeError!void {
    if (at.fs().root == 0 and !stillFoundBy(at, w, gen)) return stale();
    return named(at, w, out);
}

/// What `stat` says of what `path` names, where its filesystem keeps it
/// (`Fs.meta_of`), into `out`; false elsewhere.
pub fn metaAt(path: []const u8, out: *Meta) bool {
    const at = resolve(path) orelse return false;
    defer at.done();
    const f = at.fs().meta_of orelse return false;
    if (!f(at.fs().ctx, at.rest, out)) return false;
    out.dev = at.dev();
    return true;
}

/// `metaAt` of what the walk of `path` found (`walked`): by the handle
/// its filesystem gave (`Fs.meta_at`), for as long as that handle lasts,
/// else by the path in the mount the walk ended in. Nothing is walked
/// again.
pub fn metaAtWalked(path: []const u8, walked: ?*const Walked, out: *Meta) bool {
    var w = walked;
    const at = atFor(path, &w) orelse return false;
    defer at.done();
    if (metaAtFound(&at, w, out)) return true;
    const f = at.fs().meta_of orelse return false;
    if (!f(at.fs().ctx, at.rest, out)) return false;
    out.dev = at.dev();
    return true;
}

/// The meta the walk `w` found, asked of its filesystem by the handle it
/// gave (`Fs.meta_at`), with no path walked; false if the filesystem
/// cannot say so, the handle is not one of its own, or -- of a filesystem
/// whose handles are used again -- a change of a name began since the
/// walk and the handle may be another's by now.
noinline fn metaAtFound(at: *const At, w: ?*const Walked, out: *Meta) bool {
    const lw = w orelse return false;
    const f = at.fs().meta_at orelse return false;
    if (lw.handle == 0) return false;
    if (!f(at.fs().ctx, lw.handle, out)) return false;
    out.dev = at.dev();
    if (at.fs().root != 0) return true;
    const seen = lw.seenAt() orelse return false;
    return at.slot.changing.load(.acquire) == 0 and at.slot.gen.load(.acquire) == seen;
}

/// The owner and group of what `path` names, where its filesystem keeps
/// them (null elsewhere: the image's files are root's).
pub fn ownerOf(path: []const u8) ?[2]u32 {
    return ownerOfWalked(path, null);
}

/// `ownerOf` in the mount the walk of `path` ended in (`walked`), found
/// again by its id.
pub fn ownerOfWalked(path: []const u8, walked: ?*const Walked) ?[2]u32 {
    var w = walked;
    const at = atFor(path, &w) orelse return null;
    defer at.done();
    var m: Meta = undefined;
    if (metaAtFound(&at, w, &m)) return .{ m.uid, m.gid };
    const f = at.fs().owner_of orelse return null;
    return f(at.fs().ctx, at.rest);
}

/// Give what `path` names an owner and group. `error.ReadOnly` where they
/// are not kept.
pub fn setOwner(path: []const u8, uid: ?u32, gid: ?u32) Error!void {
    return byPath(setOwnerWalked(path, null, uid, gid, false));
}

/// `setOwner` of what the walk of `path` found (`walked`), as
/// `setModeWalked`; with `clear_setid` as `chown` makes it (`Fs.set_owner`).
pub fn setOwnerWalked(path: []const u8, walked: ?*const Walked, uid: ?u32, gid: ?u32, clear_setid: bool) ChangeError!void {
    return settle(setOwnerOnce, .{ path, walked, uid, gid, clear_setid }, walked == null);
}

fn setOwnerOnce(path: []const u8, walked: ?*const Walked, uid: ?u32, gid: ?u32, clear_setid: bool) ChangeError!void {
    var c: OfObject = undefined;
    try c.begin(path, walked);
    defer c.end();
    const f = c.at.fs().set_owner orelse return error.ReadOnly;
    const kept = attrsChange(&c);
    defer if (kept) dirattrs.changeEnd();
    return f(c.at.fs().ctx, &c.name, uid, gid, clear_setid) catch |e| refused(e);
}

/// The same through a file's node (`fchown`).
pub fn setNodeOwner(node: *const Node, uid: ?u32, gid: ?u32, clear_setid: bool) Error!void {
    const f = node.ops.set_owner orelse return error.ReadOnly;
    return f(node, uid, gid, clear_setid);
}

/// `mode` (permission bits) without what a `chown` clears (Linux's
/// `chown_common` and `notify_change`): the set-user-ID bit, and the
/// set-group-ID bit where the group's execute bit is set (without it,
/// the bit marks mandatory locking and stays). For what is not a
/// directory: each filesystem applies it in the same change as the new
/// owner (`Fs.set_owner`).
pub fn withoutSetid(mode: u16) u16 {
    var kill: u16 = mode & 0o4000;
    if (mode & 0o2010 == 0o2010) kill |= 0o2000;
    return mode & ~kill;
}

/// Set a file's permission bits through its node (`fchmod`).
pub fn setNodeMode(node: *const Node, mode: u16) Error!void {
    const f = node.ops.set_mode orelse return error.ReadOnly;
    return f(node, mode);
}

/// Make a symbolic link at `path` to `target` (stored as given), user 0's.
pub fn symlink(path: []const u8, target: []const u8) Error!void {
    return byPath(symlinkWalked(path, null, target, 0, 0));
}

/// `symlink` where the walk of `path` found nothing (`walked`), owned by
/// `uid` and `gid`: in its mount, and its entry in the cache of names
/// removed by the directory the walk found it in (`endChangeOf`). What is
/// there now is the filesystem's to say (`error.Exists`): nothing is
/// looked at again. `error.Stale` if the directory the walk found is not
/// the one the path names by then (`namedNew`): the caller walks again.
pub fn symlinkWalked(path: []const u8, walked: ?*const Walked, target: []const u8, uid: u32, gid: u32) ChangeError!void {
    return settle(symlinkOnce, .{ path, walked, target, uid, gid }, walked == null);
}

fn symlinkOnce(path: []const u8, walked: ?*const Walked, target: []const u8, uid: u32, gid: u32) ChangeError!void {
    var w = walked;
    const at = atFor(path, &w) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().symlink orelse return error.ReadOnly;
    const gen = beginChange(&at);
    defer endChangeOf(&at, w, gen);
    var n: Name = undefined;
    try namedNew(&at, w, &n);
    return f(at.fs().ctx, &n, target, uid, gid);
}

/// `named` for a call that makes a name where the walk found nothing:
/// nothing is expected there (what is there now is the filesystem's to
/// say, `error.Exists`), and the directory is the walk's (wherever it is
/// now: one removed since is the filesystem's to refuse) or the path's,
/// which, if it is none, is what the path is (`error.NotFound`,
/// `error.NotDirectory`).
fn namedNew(at: *const At, w: ?*const Walked, out: *Name) ChangeError!void {
    try named(at, w, out);
    out.was = 0;
}

/// Give the file at `old` the second name `new`, in the same filesystem.
/// A file of a read-only layer is copied first (`prepareWrite`), which
/// changes what `old` names too.
pub fn link(old: []const u8, new: []const u8) Error!void {
    return byPath(linkWalked(old, null, new, null));
}

/// `link` by what the walks of `old` and `new` found: `error.Stale` if
/// either names something else now (`stillFound`).
pub fn linkWalked(old: []const u8, old_walked: ?*const Walked, new: []const u8, new_walked: ?*const Walked) ChangeError!void {
    return settle(linkOnce, .{ old, old_walked, new, new_walked }, old_walked == null and new_walked == null);
}

fn linkOnce(old: []const u8, old_walked: ?*const Walked, new: []const u8, new_walked: ?*const Walked) ChangeError!void {
    var ow = old_walked;
    var nw = new_walked;
    const from = atFor(old, &ow) orelse return error.NotFound;
    defer from.done();
    const to = atFor(new, &nw) orelse return error.NotFound;
    defer to.done();
    if (ow == null and old_walked != null or nw == null and new_walked != null) return stale();
    if (from.fs().ctx != to.fs().ctx or from.skipped() != to.skipped()) return error.CrossDevice;
    const f = from.fs().link orelse return error.ReadOnly;
    const gen = beginChange(&to);
    const gen_from = if (from.slot == to.slot) gen else from.slot.gen.load(.seq_cst);
    var pair: [2]Name = undefined;
    twoNamed(&from, ow, gen_from, &to, nw, gen, &pair) catch |e| {
        abandon(&to);
        return e;
    };
    defer endChangeOf(&to, nw, gen);
    if (from.fs().root != 0) {
        // A file of a read-only layer is copied by the call itself, and
        // has another handle after: what is kept of the old name goes.
        defer if (from.slot == to.slot) forgetOfAll(&from, ow, gen_from);
        return f(from.fs().ctx, &pair[0], &pair[1]) catch |e| refused(e);
    }
    try prepareWrite(old, ow, true);
    return f(from.fs().ctx, &pair[0], &pair[1]) catch |e| refused(e);
}

/// `namedStill` of the two names of a `link` or a `rename`, into `out`
/// (the old one first). A function of its own: its temporaries are not
/// in the frame the filesystem is called from.
noinline fn twoNamed(from: *const At, ow: ?*const Walked, gen_from: u64, to: *const At, nw: ?*const Walked, gen_to: u64, out: *[2]Name) ChangeError!void {
    try namedStill(from, ow, gen_from, &out[0]);
    return namedStill(to, nw, gen_to, &out[1]);
}

/// Before what `path` names is changed (written, truncated, given a mode,
/// an owner or times, linked to): a file of a read-only layer of a
/// filesystem laid over others copied to its writable layer
/// (`Fs.copy_up`; without its data unless `keep_data`), as a change of
/// the name, so that the cache of names lets go of the old file's handle.
/// Nothing for any other file, and only a look in the cache: by what the
/// walk of `path` found, if `walked` is given and still its mount's.
/// By a walk's answer, the filesystem is given the directory the walk
/// found and what it found there (`named`), and copies only that, looked
/// at under its own lock: `error.Stale` if the name names another by
/// then, or the walk's directory is not where the path is (the caller
/// walks again). Without, whatever the path names is copied, and a
/// refusal is made again (`settle`).
pub fn prepareWrite(path: []const u8, walked: ?*const Walked, keep_data: bool) ChangeError!void {
    return settle(prepareWriteOnce, .{ path, walked, keep_data }, walked == null);
}

fn prepareWriteOnce(path: []const u8, walked: ?*const Walked, keep_data: bool) ChangeError!void {
    var a: Answer = undefined;
    var answered = false;
    const at = heldFor(path, walked, &a, &answered) orelse return;
    defer at.done();
    const f = at.fs().copy_up orelse return;
    // (Its mount gone since the walk: the path is another's now.)
    if (walked != null and !answered) return stale();
    if (!answered) whatAt(&at, &.{}, &a);
    // (A file not in the cache, or with no cache, is asked of the
    // filesystem by `whatAt`; one it could not say is copied if it is to
    // be: `copy_up` finds out again.)
    if (!a.w.lower and a.w.kind != .unknown) return;
    _ = beginChange(&at);
    var n: Name = undefined;
    named(&at, if (answered) walked else null, &n) catch |e| {
        abandon(&at);
        return e;
    };
    defer endChange(&at);
    // The caller then asks for the copy's node by the path (the data's
    // way, which goes by the object with the calls through a
    // descriptor).
    return f(at.fs().ctx, &n, keep_data) catch |e| refused(e);
}

/// A change of the name `rest` that the filesystem whose context is `ctx`
/// makes of itself (the overlay copying a file up for a descriptor open
/// on it, `fs/overlay.zig`): counted in every mount of it, as a change
/// the VFS makes is, from `changeBy` until `Changing.end`.
pub const Changing = struct {
    /// The mounts held, a bit each (their places in the table).
    held: u32 = 0,
    /// The count each hold is on (`Pinned.stripe`), a byte each.
    stripes: [MAX_MOUNTS]u8 = undefined,
    rest: []const u8 = "/",

    pub fn end(c: *const Changing) void {
        var left = c.held;
        while (left != 0) : (left &= left - 1) {
            const i = @ctz(left);
            const at: At = .{ .slot = &slots[i], .stripe = c.stripes[i], .rest = c.rest };
            endChange(&at);
            at.done();
        }
    }
};

/// `Changing` begun: the mounts of the filesystem whose context is `ctx`
/// held, each counted as changing `rest` (a path in it, which must stay
/// until the end).
pub fn changeBy(ctx: *const anyopaque, rest: []const u8) Changing {
    var c: Changing = .{ .rest = rest };
    var live = liveSlots();
    while (live.next()) |s| {
        const p = pin(s) orelse continue;
        if (p.mount().fs.ctx != ctx) {
            p.done();
            continue;
        }
        const i = slotIndex(s);
        c.held |= @as(@TypeOf(c.held), 1) << @intCast(i);
        c.stripes[i] = @intCast(p.stripe);
        _ = beginChange(&.{ .slot = s, .stripe = p.stripe, .rest = rest });
    }
    return c;
}

/// Set the access and modification times of what `path` names (links in
/// it followed already; one at its end is not): by the filesystem's
/// `set_times` where it has one (a directory's and a link's too), else by
/// a file's node. `error.ReadOnly` where they are not kept.
pub fn setTimesAt(path: []const u8, atime: ?i64, mtime: ?i64) Error!void {
    return byPath(setTimesWalked(path, null, atime, mtime));
}

/// `setTimesAt` of what the walk of `path` found (`walked`), as
/// `setModeWalked`; a file's node by what the walk found too.
pub fn setTimesWalked(path: []const u8, walked: ?*const Walked, atime: ?i64, mtime: ?i64) ChangeError!void {
    return settle(setTimesOnce, .{ path, walked, atime, mtime }, walked == null);
}

fn setTimesOnce(path: []const u8, walked: ?*const Walked, atime: ?i64, mtime: ?i64) ChangeError!void {
    var c: OfObject = undefined;
    try c.begin(path, walked);
    defer c.end();
    if (c.at.fs().set_times) |f| return f(c.at.fs().ctx, &c.name, atime, mtime) catch |e| refused(e);
    return setTimesOfNode(path, c.w, atime, mtime);
}

/// For `setTimesOnce`, on a filesystem that keeps times by a file's node
/// alone: the file's. A function of its own: the node is not in the
/// frame that is under the filesystem's `set_times` (an overlay that
/// copies a file up, into a filesystem on a disk).
noinline fn setTimesOfNode(path: []const u8, w: ?*const Walked, atime: ?i64, mtime: ?i64) ChangeError!void {
    const node = (if (w) |found| try fileWalked(path, found) else lookup(path)) orelse return error.ReadOnly;
    defer release(&node);
    return setTimes(&node, atime, mtime);
}

/// Make the file `path` names, which its walk found (`walked`), exactly
/// `size` bytes (`truncate`): a file of a read-only layer copied first
/// (without its data if it is to be emptied, `prepareWrite`), then the
/// file the walk found cut, by its node (`fileWalked`), wherever its name
/// is by then. `error.Stale` if what the walk found is not there to be
/// cut (the caller walks again); `error.NotFound` if it is no file.
pub fn truncateWalked(path: []const u8, walked: ?*const Walked, size: u64) ChangeError!void {
    var w = walked;
    {
        const at = atFor(path, &w) orelse return error.NotFound;
        defer at.done();
        if (walked != null and w == null) return stale();
        // A filesystem that goes by the path, whose handles are used
        // again: the name is looked at here, as its changes are.
        if (at.fs().root == 0 and !stillFoundBy(&at, w, at.slot.gen.load(.seq_cst))) return stale();
    }
    try prepareWrite(path, w, size != 0);
    // (A file copied from a read-only layer just now: its copy is what
    // the path names, asked for by it.)
    if (w) |found| if (found.lower) {
        w = null;
    };
    const node = (if (w) |found| try fileWalked(path, found) else lookup(path)) orelse return error.NotFound;
    defer release(&node);
    return truncate(&node, size);
}

/// The node of the file the walk of `path` found (`walked`), to act on
/// it: by its handle wherever the filesystem's handles name one thing
/// for as long as it is mounted (`Fs.root` not 0), whatever changed
/// since the walk, as Linux acts on the inode its walk found; the name
/// may have been renamed or a directory above it moved meanwhile. A file
/// that has no handle there any more (removed) is `error.Stale`, and the
/// caller walks again. Elsewhere (a filesystem whose handles are used
/// again, a file of a read-only layer, a walk that could not say) as
/// `lookupStill`.
pub fn fileWalked(path: []const u8, walked: *const Walked) error{Stale}!?Node {
    // (Whether or not a change of a name was in progress beside the walk:
    // the handle it found names that file, or nothing, all the same.)
    if (walked.kind == .file and !walked.generated and walked.handle != 0) {
        var node: Node = undefined;
        switch (nodeWalked(path, walked, &node)) {
            .got => return node,
            .gone => return stale(),
            .by_path => {},
        }
    }
    return lookupStill(path, walked);
}

/// For `fileWalked`: the file the walk of `path` found, by its handle,
/// into `node`: `.got`; `.gone` if its filesystem has nothing by that
/// handle any more; `.by_path` where the handle does not say (a mount
/// that went, a filesystem whose handles are used again). A read-only
/// layer's file is given with where the walk found it (`Fs.node_of`),
/// and is the walk's only while no name changed in the mount since (the
/// name may be another layer's file by now): else `.by_path`. (A
/// function of its own: what it works with is off the stack before the
/// file is asked for by the path.)
noinline fn nodeWalked(path: []const u8, walked: *const Walked, node: *Node) enum { got, gone, by_path } {
    const at = atWalked(path, walked) orelse return .by_path;
    defer at.done();
    const fs = at.fs();
    if (fs.root == 0) return .by_path;
    const f = fs.node_of orelse return .by_path;
    node.* = f(fs.ctx, walked.handle, &.{ .dir = walked.dir, .name = lastName(at.rest) }) orelse return if (walked.lower) .by_path else .gone;
    if (walked.lower) {
        const seen = walked.seenAt() orelse 0;
        if (walked.seenAt() == null or at.slot.changing.load(.acquire) != 0 or at.slot.gen.load(.acquire) != seen) {
            release(node);
            return .by_path;
        }
    }
    node.dev = at.dev();
    return .got;
}

/// Whether the filesystem the walk of `path` ended in can be changed
/// (`isWritablePath`), in the mount found again by its id.
pub fn isWritableWalked(path: []const u8, walked: ?*const Walked) bool {
    var w = walked;
    const at = atFor(path, &w) orelse return false;
    defer at.done();
    return writableAt(&at) and mayChange(path);
}

/// The flags of the mount the last name of `path` is in (`walked`: its
/// walk's answer; null: by the path): for a mount point, the one it is
/// mounted on, as Linux's `unlink`, `rmdir` and `rename` ask the mount of
/// the directory the name is in (a mount point is `Busy` to them after
/// that).
pub fn nameMountFlagsWalked(path: []const u8, walked: ?*const Walked) MountFlags {
    var w = walked;
    const at = atFor(path, &w) orelse return .{};
    if (at.rest.len == 1 and path.len > 1) {
        at.done();
        const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return .{};
        return mountFlagsAt(if (cut == 0) "/" else path[0..cut]);
    }
    defer at.done();
    var f = flagsOfSlot(at.slot);
    // (The name is changed in the directory it is in: that is asked.)
    if (!f.read_only and !mayChangeName(path)) f.read_only = true;
    return f;
}

/// The number of the FIFO at `path` (normalized, absolute), or null if
/// there is none.
pub fn fifoAt(path: []const u8) ?u64 {
    const at = resolve(path) orelse return null;
    defer at.done();
    if (names == null or at.fs().what == null and at.fs().fifo_at == null) {
        const f = at.fs().fifo_at orelse return null;
        return f(at.fs().ctx, at.rest);
    }
    var a: Answer = undefined;
    whatAt(&at, &.{}, &a);
    return if (a.w.kind == .fifo) a.w.fifo else null;
}

/// Make a FIFO at `path`, known as `id`, root's and `0o644`. `error.ReadOnly`
/// on a filesystem that cannot have one.
pub fn makeFifo(path: []const u8, id: u64) Error!void {
    return byPath(makeFifoWalked(path, null, id, 0o644, 0, 0));
}

/// `makeFifo` where the walk of `path` found nothing, as `symlinkWalked`:
/// the special file is made with its mode and owner and group, in the same
/// change.
pub fn makeFifoWalked(path: []const u8, walked: ?*const Walked, id: u64, mode: u16, uid: u32, gid: u32) ChangeError!void {
    return settle(makeFifoOnce, .{ path, walked, id, mode, uid, gid }, walked == null);
}

fn makeFifoOnce(path: []const u8, walked: ?*const Walked, id: u64, mode: u16, uid: u32, gid: u32) ChangeError!void {
    var w = walked;
    const at = atFor(path, &w) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().mkfifo orelse return error.ReadOnly;
    const gen = beginChange(&at);
    defer endChangeOf(&at, w, gen);
    var n: Name = undefined;
    try namedNew(&at, w, &n);
    return f(at.fs().ctx, &n, id, mode, uid, gid);
}

/// Mount `fs` as the root filesystem, replacing any previous one. The
/// kernel calls this during boot, and tests do, with nothing else using
/// the root meanwhile (it waits until nothing does).
pub fn mountRoot(fs: Fs) void {
    for (&slots) |*s| {
        if (sees(s, .at, "/") == null) continue;
        while (s.state.cmpxchgWeak(LIVE, FILLING, .seq_cst, .seq_cst) != null) std.atomic.spinLoopHint();
        while (pinned(s)) std.atomic.spinLoopHint();
        fill(s, "/", fs, .{}, null);
        return;
    }
    mount("/", fs) catch unreachable; // the first mount
}

/// The mount of `fs` at `path` with `flags` put in `s`, which is
/// `FILLING`: in the order `sees` relies on, the id after what it vouches
/// for, and `LIVE` last.
fn fill(s: *Slot, path: []const u8, fs: Fs, flags: MountFlags, release_fn: ?*const Release) void {
    const n = @min(path.len, HEAD);
    @memcpy(s.head[0..n], path[0..n]);
    s.len.store(@intCast(path.len), .release);
    s.mount = .{ .path = path, .fs = fs, .flags = flags, .release = release_fn };
    heldOf(s).store(0, .release);
    rootAttrsOf(s).reset();
    // The count of held directories is told of a last holder by `dirs`
    // (`dirLeft`): set before any directory of a mount can be held.
    dirs.on_last = dirLeft;
    s.instance.store(newInstance(), .release);
    // (Before it is shown: `noteBelow`.)
    mountMade(s);
    s.state.store(LIVE, .seq_cst);
}

/// Mount `fs` at `path`, which must be normalized and stay valid until it
/// is unmounted. Paths at and below it go to `fs` from now on, whatever
/// was there before.
pub fn mount(path: []const u8, fs: Fs) error{TooManyMounts}!void {
    return mountWith(path, fs, .{});
}

/// `mount` with `flags` (`mount`'s flags kept with the mount), in place
/// before any walk can find it.
pub fn mountWith(path: []const u8, fs: Fs, flags: MountFlags) error{TooManyMounts}!void {
    return mountOwned(path, fs, flags, null);
}

/// `mountWith` into the caller's table (`callerTable`: a view's own, if
/// the caller is in one that has one; the machine's else), with what
/// takes the mount apart if the VFS empties its slot itself once no
/// table holds it (`Mount.release`, `reapGone`).
pub fn mountOwned(path: []const u8, fs: Fs, flags: MountFlags, release_fn: ?*const Release) error{TooManyMounts}!void {
    for (&slots, 0..) |*s, i| {
        if (s.state.cmpxchgStrong(EMPTY, FILLING, .seq_cst, .seq_cst) != null) continue;
        // Known as a mount point before the slot says it holds one: a
        // walk that begins once this has returned finds it.
        points.add(i, mountpoints.keyOf(path));
        fill(s, path, fs, flags, release_fn);
        // In the table last: a walk that finds the slot before it is
        // there passes it by, as if it came before the mount.
        tables.add(callerTable(), i);
        return;
    }
    return error.TooManyMounts;
}

/// Mounts no table holds any more that are not yet taken apart
/// (`dropTable`, `unmountFrom`): a bit each. A walk does not find them
/// (`inTable`); `reapGone` empties their slots once nothing holds them.
var gone_slots: std.atomic.Value(u32) = .init(0);

/// `reapGone` is at work: one at a time, each mount taken apart once.
var reaping: std.atomic.Value(bool) = .init(false);

/// Who takes apart the mounts no table holds (`useReaper`): told when one
/// is no table's any more, and again when one that was held is let go
/// of. Null: nobody; they wait for a caller of `reapGone`.
var reaper: ?*const fn () void = null;

/// Tell `f` from now on when a mount no table holds waits to be taken
/// apart (`reapGone`): it is called where nothing may sleep (a view goes
/// with its last process, from the scheduler), so it only wakes whoever
/// does it. Set once, by the kernel's thread that does it; null for tests.
pub fn useReaper(f: ?*const fn () void) void {
    reaper = f;
}

/// The mounts of `gone` (a bit each) are no table's: the reaper told.
fn noteGone(gone: u32) void {
    _ = gone_slots.fetchOr(gone, .seq_cst);
    if (reaper) |f| f();
}

/// Whether a mount no table holds waits to be taken apart: for a holder
/// that lets go of the last of a filesystem's files (`blockfs`), which
/// then tells the reaper (`reapGone` found it busy).
pub fn goneWaiting() bool {
    return gone_slots.load(.seq_cst) != 0;
}

/// The table `t` (a view's own) is no more: the mounts only it held are
/// gone, and the reaper is told (`useReaper`). Takes nothing that sleeps.
pub fn dropTable(t: *mounttable.Table) void {
    const gone = tables.drop(t);
    if (gone != 0) noteGone(gone);
}

/// Copy the table `from` into `to` (a view's, not yet a table) and count
/// it: false if it is one already (`mounttable.Tables.copy`).
pub fn copyTable(from: *const mounttable.Table, to: *mounttable.Table) bool {
    return tables.copy(from, to);
}

/// Whether a change of the tables of mounts or of the mount points is
/// being made right now (`mounttable.Tables.busy`,
/// `mountpoints.Index.busy`): for tests, which look whether a thread
/// that is not running was left in the middle of one.
pub fn writersBusy() bool {
    return tables.busy.load(.seq_cst) or points.busy.load(.seq_cst);
}

/// How many tables hold the mount in slot `i`: for tests.
pub fn holdersOf(i: usize) u16 {
    return tables.holdersOf(i);
}

/// The mounts no table holds, taken apart where nothing holds them any
/// more (no call in them, no directory of them held, their filesystem
/// not busy): each slot emptied and its `Mount.release` called. One that
/// is still held stays for a later call, which the last directory of it
/// let go of asks for (`dirLeft`), as its filesystem's last file does
/// (`goneWaiting`). By the reaper (`useReaper`: a thread of the
/// kernel's, where sleeping is allowed and the mounters' own locks are
/// not held), and by tests; one caller at a time (another returns at
/// once, with what is waiting counted). How many are left.
pub fn reapGone() usize {
    if (reaping.swap(true, .acquire)) return @popCount(gone_slots.load(.seq_cst));
    defer reaping.store(false, .release);
    var left: usize = 0;
    var todo = gone_slots.load(.seq_cst);
    while (todo != 0) : (todo &= todo - 1) {
        const i: usize = @ctz(todo);
        // (One a bind is made of waits for the bind to go.)
        if (shares[i].load(.seq_cst) != 0) {
            left += 1;
            continue;
        }
        const s = &slots[i];
        // The mount's own way out (it stays meanwhile: no table holds
        // it, so only this empties its slot).
        const how = s.mount.release;
        if (how) |r| if (r.prepare) |f| f(&s.mount.fs);
        if (closeIdle(s)) {
            const path = s.mount.path;
            const fs = &s.mount.fs;
            points.remove(i);
            unbound(i);
            // Given back before the slot is empty: a new mount may take
            // it then and write over what `free` is given.
            if (how) |r| r.free(path, fs);
            _ = gone_slots.fetchAnd(~(@as(u32, 1) << @intCast(i)), .seq_cst);
            s.state.store(EMPTY, .seq_cst);
        } else {
            if (how) |r| if (r.kept) |f| f(&s.mount.fs);
            left += 1;
        }
    }
    return left;
}

/// The slot `s` closed (`FILLING`) if no call is in it, no directory of
/// it is held and its filesystem is not busy, for the caller to empty;
/// false, and the slot `LIVE` as it was, else.
fn closeIdle(s: *Slot) bool {
    // Closed first, the holds looked for after (`pin`): no call is inside
    // the filesystem, and none can start.
    if (s.state.cmpxchgStrong(LIVE, FILLING, .seq_cst, .seq_cst) != null) return false;
    // A call inside it now (a walk through it, another process reading
    // the table of mounts, which holds every mount: `eachMount`) ends
    // soon, and none can start: waited for, a moment at most, so that a
    // mount no one uses is not `Busy` because the table was being read.
    // (Linux's `umount` waits for those readers, `namespace_sem`.)
    var spins: u32 = 0;
    while (pinned(s) and spins < UNMOUNT_SPINS) : (spins += 1) std.atomic.spinLoopHint();
    // A directory of it held (an open one, a working directory): counted
    // with the mount held, so one being opened now is seen by one of the
    // two looks; after the calls above, so one that was being opened is
    // counted by now.
    // (The directories binds of it hold are not holders, but a bind
    // made of it keeps it; a bind takes nothing apart, so its
    // filesystem is not asked.)
    const i = slotIndex(s);
    if (pinned(s) or heldOf(s).load(.seq_cst) != dir_shares[i].load(.seq_cst) or shares[i].load(.seq_cst) != 0 or (boundOf(i) == null and fsBusy(&s.mount.fs))) {
        s.state.store(LIVE, .seq_cst);
        return false;
    }
    return true;
}

/// Whether the filesystem says it is in use (`Fs.busy`).
fn fsBusy(fs: *const Fs) bool {
    const busy = fs.busy orelse return false;
    return busy(fs.ctx);
}

/// Whether the file at `path` (absolute, normalized, as walked) is in a
/// mount with `MS_NOSUID`: its set-user-ID and set-group-ID bits count
/// for nothing (`execve`). Of the mount the path is in now: a file
/// already open is asked by the path it was walked by.
pub fn nosuidAt(path: []const u8) bool {
    return mountFlagsAt(path).nosuid;
}

/// The flags of the mount in `s`, read whole: a remount may change them
/// while others read.
fn flagsOfSlot(s: *const Slot) MountFlags {
    return @atomicLoad(MountFlags, &s.mount.flags, .acquire);
}

/// A mount, by its place in the table and its id (`Walked.slot`,
/// `Walked.instance`): what an open file keeps of the mount it was opened
/// in (Linux's `f_path.mnt`), for its flags when it is changed or mapped
/// later (`mountFlagsOf`). It holds nothing.
pub const MountRef = struct {
    slot: u8 = 0,
    /// 0: none.
    instance: u64 = 0,
};

/// The mount the walk of `path` came to (`walked`; null: by the path).
pub fn mountRefWalked(path: []const u8, walked: ?*const Walked) MountRef {
    if (walked) |w| if (w.instance != 0) return .{ .slot = w.slot, .instance = w.instance };
    const at = resolve(path) orelse return .{};
    defer at.done();
    return .{ .slot = @intCast(slotIndex(at.slot)), .instance = at.slot.instance.load(.acquire) };
}

/// The flags of the mount `ref`, read with nothing held; null if it is
/// gone. As `sees` reads a slot: the id, what it vouches for, then the
/// state and the id again (a slot filled again has another id).
fn flagsIf(ref: MountRef) ?MountFlags {
    if (ref.instance == 0) return null;
    const s = &slots[ref.slot];
    if (s.instance.load(.acquire) != ref.instance) return null;
    const f = flagsOfSlot(s);
    if (s.state.load(.acquire) != LIVE or s.instance.load(.acquire) != ref.instance) return null;
    return f;
}

/// The flags of the mount `ref` (none for one gone).
pub fn mountFlagsOf(ref: MountRef) MountFlags {
    return flagsIf(ref) orelse .{};
}

/// The flags of the mount the walk of `path` came to (`walked`, read
/// with nothing held), or of the one `path` is in now if that is gone
/// or there is no walk's answer.
pub fn mountFlagsWalked(path: []const u8, walked: ?*const Walked) MountFlags {
    if (walked) |w| if (flagsIf(.{ .slot = w.slot, .instance = w.instance })) |f| return limited(f, path);
    return mountFlagsAt(path);
}

/// The flags of the mount `path` (absolute, normalized, as walked) is in
/// now, in the caller's table; read-only where the caller may not change
/// what is there (`mayChange`).
pub fn mountFlagsAt(path: []const u8) MountFlags {
    return limited(mountFlagsAtRaw(path), path);
}

/// `mountFlagsAt` as the mount has them, whatever the caller may change:
/// for what the kernel's own texts allow by their own rules (`/proc`).
pub fn mountFlagsAtRaw(path: []const u8) MountFlags {
    const at = resolve(path) orelse return .{};
    defer at.done();
    return flagsOfSlot(at.slot);
}

/// Whether what is in the mount `at` is in can be changed through it:
/// its filesystem can be, and the mount is not read-only.
fn writableAt(at: *const At) bool {
    return at.fs().create != null and !flagsOfSlot(at.slot).read_only;
}

pub const UnmountError = error{
    /// Nothing is mounted at the path.
    NotMounted,
    /// A call is using the filesystem right now, the filesystem says it
    /// is in use (`Fs.busy`: a file of it is open), or another filesystem
    /// is mounted below it.
    Busy,
};

/// How long `unmount` waits for the calls inside a mount to end, in
/// spins: well past a walk's or a reading of the table of mounts, short
/// enough that a mount truly in use is `Busy` at once to a person.
const UNMOUNT_SPINS = 1 << 20;

/// What `unmountFrom` took out of the caller's table: the mount's path
/// (the mounter's memory: what a mounter knows its mount by) and its
/// filesystem's context, and whether it was the last table that held it
/// (then its slot is empty and the caller takes the filesystem apart;
/// else it stays where other tables hold it, or is taken apart by
/// `reapGone` with its `Mount.release` once nothing holds it).
pub const Unmounted = struct {
    path: []const u8,
    ctx: *anyopaque,
    last: bool,
};

/// Remove the mount at `path` (normalized) from the caller's table, and
/// return its filesystem for the caller to take apart: nothing reaches
/// it through the table any more. `error.Busy` also for a mount another
/// table holds too (`unmountFrom` takes it out of the caller's alone).
/// Calls to `mount` and `unmount` must not be made at once (the kernel's
/// mount call holds a lock); calls walking paths may be. While an
/// unmount that turns out to be `Busy` looks for holds of the mount and
/// asks the filesystem, paths below the mount point go to the filesystem
/// it is on, for that moment.
pub fn unmount(path: []const u8) UnmountError!Fs {
    var fs: Fs = undefined;
    _ = try unmountIn(path, .alone, &fs);
    return fs;
}

/// `unmount` of a mount of the caller's table, whether or not other
/// tables hold it, as Linux's `umount` in a namespace of its own: one
/// other tables hold too goes out of the caller's only, if no directory
/// of it is held and its filesystem is not busy anywhere (`Busy` else:
/// which table's process holds it is not known here).
pub fn unmountFrom(path: []const u8) UnmountError!Unmounted {
    return unmountIn(path, .any, null);
}

/// `unmountFrom` of a mount other tables hold too, and only of such a
/// one (`NotMounted` for one only the caller's table holds): a mount a
/// view did not make, out of its table alone, never taken apart.
pub fn unmountShared(path: []const u8) UnmountError!void {
    _ = try unmountIn(path, .shared, null);
}

/// Which mounts `unmountIn` takes out of the caller's table: one no other
/// table holds (`unmount`), any (`unmountFrom`), or one others hold too
/// (`unmountShared`).
const Holders = enum { alone, any, shared };

/// `unmount` (`.alone`: `Busy` for a mount another table holds too, and
/// its filesystem into `fs`), `unmountFrom` and `unmountShared`.
noinline fn unmountIn(path: []const u8, which: Holders, fs: ?*Fs) UnmountError!Unmounted {
    var found: ?*Slot = null;
    var live = tableSlots();
    while (live.next()) |s| {
        if (sees(s, .at, path) != null) {
            found = s;
        } else if (sees(s, .below, path) != null) return error.Busy;
    }
    const s = found orelse return error.NotMounted;
    const i = slotIndex(s);
    const t = callerTable();
    // (A mount binds are made of is kept as one held elsewhere is.)
    if (tables.holdersOf(i) > 1 or (which == .any and shares[i].load(.seq_cst) != 0)) {
        if (which == .alone) return error.Busy;
        // Held elsewhere: out of this table, the slot as it is.
        const p = pin(s) orelse return error.Busy;
        defer p.done();
        if (heldOf(s).load(.seq_cst) != dir_shares[i].load(.seq_cst) or (boundOf(i) == null and fsBusy(&s.mount.fs))) return error.Busy;
        // (The other tables gone meanwhile: the last, taken apart later.)
        if (tables.remove(t, i)) noteGone(@as(u32, 1) << @intCast(i));
        return .{ .path = s.mount.path, .ctx = s.mount.fs.ctx, .last = false };
    }
    if (which == .shared) return error.NotMounted;
    if (!closeIdle(s)) return error.Busy;
    const out: Unmounted = .{ .path = s.mount.path, .ctx = s.mount.fs.ctx, .last = true };
    if (!tables.remove(t, i)) {
        // Copied into a view's table meanwhile: it stays there.
        s.state.store(LIVE, .seq_cst);
        if (which == .alone) return error.Busy;
        return .{ .path = out.path, .ctx = out.ctx, .last = false };
    }
    if (fs) |f| f.* = s.mount.fs;
    unbound(i);
    // Out of the mount points while the slot is closed: once it is
    // empty, a new mount may take it and put its own key there.
    points.remove(i);
    s.state.store(EMPTY, .seq_cst);
    return out;
}

/// What a mount made of another mount's filesystem keeps (`bind`): a
/// bind, a mount moved to another place, and a table's own mount in
/// place of one it shared with another table (`remountFlags`).
///
/// Such a mount is a slot as any other, with the filesystem of the mount
/// it was made of (its origin): the same one for the whole of it, or one
/// of its directories as a filesystem of its own (`fs/subtree.zig`),
/// which follows the directory where it is renamed to: the bind holds it
/// as an open directory is held (`dirs.zig`), through the origin. The
/// origin is not taken apart while a mount is made of it (`shares`): out
/// of its last table, it waits as a mount no table holds does
/// (`reapGone`). So a walk reads a bind as it reads any mount, and none
/// of this is on its way.
///
/// The mounts of one filesystem keep names apart (each slot has its
/// own in the cache), so a change of a name through one is told to the
/// others (`kin`): each is counted as changing meanwhile, and the entry
/// of the name goes in each that shows it (`kinEnd`).
const Bound = struct {
    gpa: std.mem.Allocator,
    /// Where it is mounted: the slot's path.
    path: []u8,
    /// The slot of the mount it is made of.
    origin: u8,
    /// The directory of the origin it shows, held through it; null: all
    /// of it.
    dir: ?*Dir = null,
    /// How much of `dir`'s path is the origin's mount point.
    skip: u32 = 0,
    /// The origin's filesystem, as the directory's own is made of it.
    inner: Fs,
    /// What its slot is filled with: `inner`, or a directory of it.
    fs: Fs,
    /// Its filesystem is a directory's (`subtree.make`).
    sub: bool = false,
    /// The origin was moved here: it is in no table, and the mount's
    /// flags are written to it too (files opened before the move ask it).
    moved: bool = false,
};

/// The bind in each slot, if it holds one. Written with the slot closed.
var bounds: [MAX_MOUNTS]?*Bound = @splat(null);

fn boundOf(i: usize) ?*Bound {
    return @atomicLoad(?*Bound, &bounds[i], .seq_cst);
}

/// How many mounts are made of the mount in each slot, and how many of
/// those hold a directory of it (which does not keep it from leaving its
/// table: `closeIdle`).
var shares: [MAX_MOUNTS]std.atomic.Value(u16) = @splat(.init(0));
var dir_shares: [MAX_MOUNTS]std.atomic.Value(u16) = @splat(.init(0));

/// For each slot, the other slots that hold a mount of its filesystem
/// (a bit each): a change of a name in one is counted in all
/// (`kinBegin`). Changed only while no change is under way in any of
/// them (`closeKin`), so a change ends with the mounts it began with.
var kin: [MAX_MOUNTS]std.atomic.Value(u32) align(64) = @splat(.init(0));

/// One change of `kin` at a time.
var kin_busy: std.atomic.Value(bool) = .init(false);

/// The mounts whose filesystem keeps no names because a bind was made of
/// it (its handles are used again, so two mounts of it cannot each keep
/// names): a bit each, under `kin_busy`.
var bind_uncached: u32 = 0;

/// In `Slot.changing`: no change of a name may begin in the mount, while
/// the mounts of its filesystem are counted again (`closeKin`).
const CLOSED: u32 = 1 << 31;

fn slotBit(i: usize) u32 {
    return @as(u32, 1) << @intCast(i);
}

/// The mounts in `members` closed to changes of names, once none is
/// under way in any of them: a change that begins meanwhile waits
/// (`kinBegin`). A moment, while `kin` is written.
fn closeKin(members: u32) void {
    while (true) {
        var done: u32 = 0;
        var left = members;
        while (left != 0) : (left &= left - 1) {
            const i: usize = @ctz(left);
            if (slots[i].changing.cmpxchgStrong(0, CLOSED, .seq_cst, .seq_cst) != null) break;
            done |= slotBit(i);
        }
        if (done == members) return;
        openKin(done);
        std.atomic.spinLoopHint();
    }
}

fn openKin(members: u32) void {
    var left = members;
    while (left != 0) : (left &= left - 1) _ = slots[@ctz(left)].changing.fetchAnd(~CLOSED, .seq_cst);
}

fn lockKin() void {
    while (kin_busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

/// The mount in slot `i` (being filled) is one more of the filesystem
/// of the mount in slot `o`; `reused`: a filesystem whose handles are
/// used again, which keeps no names from now on.
fn joinKin(o: usize, i: usize, reused: bool) void {
    lockKin();
    defer kin_busy.store(false, .release);
    const group = kin[o].load(.seq_cst) | slotBit(o) | slotBit(i);
    closeKin(group);
    var left = group;
    while (left != 0) : (left &= left - 1) {
        const m: usize = @ctz(left);
        kin[m].store(group & ~slotBit(m), .seq_cst);
        if (reused and m != i and !slots[m].mount.fs.uncached) {
            @atomicStore(bool, &slots[m].mount.fs.uncached, true, .seq_cst);
            bind_uncached |= slotBit(m);
        }
    }
    openKin(group);
}

/// The mount in slot `i` (closed) is no more.
fn leaveKin(i: usize) void {
    lockKin();
    defer kin_busy.store(false, .release);
    const others = kin[i].load(.seq_cst);
    const group = others | slotBit(i);
    closeKin(group);
    const alone = @popCount(others) == 1;
    var left = others;
    while (left != 0) : (left &= left - 1) {
        const m: usize = @ctz(left);
        kin[m].store(if (alone) 0 else others & ~slotBit(m), .seq_cst);
        if (alone and bind_uncached & slotBit(m) != 0) {
            bind_uncached &= ~slotBit(m);
            @atomicStore(bool, &slots[m].mount.fs.uncached, false, .seq_cst);
        }
    }
    kin[i].store(0, .seq_cst);
    bind_uncached &= ~slotBit(i);
    openKin(group);
}

/// `beginChange` in a mount that has kin, or is closed: the caller's
/// count taken once the mount is open, then one in each of its kin.
noinline fn kinBegin(s: *Slot) void {
    while (s.changing.load(.seq_cst) & CLOSED != 0) {
        _ = s.changing.fetchSub(1, .seq_cst);
        while (s.changing.load(.seq_cst) & CLOSED != 0) std.atomic.spinLoopHint();
        _ = s.changing.fetchAdd(1, .seq_cst);
    }
    // (With the caller's count taken, the kin stay the same until it is
    // given back.)
    var left = kin[slotIndex(s)].load(.seq_cst);
    while (left != 0) : (left &= left - 1) {
        const o = &slots[@ctz(left)];
        while (o.changing.fetchAdd(1, .seq_cst) & CLOSED != 0) {
            _ = o.changing.fetchSub(1, .seq_cst);
            while (o.changing.load(.seq_cst) & CLOSED != 0) std.atomic.spinLoopHint();
        }
        _ = o.gen.fetchAdd(1, .seq_cst);
    }
}

fn hasKin(s: *const Slot) bool {
    return kin[slotIndex(s)].load(.seq_cst) != 0;
}

/// The change of `at.rest` in the mount of `at` ends in its kin: with
/// `changed`, the name's entry goes in each that shows it; then each is
/// counted as changing no more.
noinline fn kinEnd(at: *const At, changed: bool) void {
    const mask = kin[slotIndex(at.slot)].load(.seq_cst);
    if (changed and names != null and at.rest.len > 1) kinForget(at, mask);
    var left = mask;
    while (left != 0) : (left &= left - 1) _ = slots[@ctz(left)].changing.fetchSub(1, .seq_cst);
}

/// The longest path of a mount's own directory in its filesystem, and of
/// a name below it.
const ROOT_MAX = 4096;

/// The entry of the name `at.rest` of the mount of `at` removed in each
/// mount of `mask` that shows the name: found by where each mount's own
/// directory is in the filesystem they share (`rootIn`). Without memory
/// for the paths, those mounts keep no names from then on.
fn kinForget(at: *const At, mask: u32) void {
    const gpa = dirs.allocator();
    const buf: ?[]u8 = if (gpa) |g| g.alloc(u8, 3 * ROOT_MAX) catch null else null;
    defer if (buf) |b| gpa.?.free(b);
    const b = buf orelse {
        var left = mask;
        while (left != 0) : (left &= left - 1) @atomicStore(bool, &slots[@ctz(left)].mount.fs.uncached, true, .seq_cst);
        return;
    };
    // The name as the filesystem has it: after the mount's own directory.
    const own = rootIn(slotIndex(at.slot), b[0..ROOT_MAX]) orelse return;
    var len = if (own.len == 1) 0 else own.len;
    if (at.rest.len > 2 * ROOT_MAX - len) return;
    @memcpy(b[len..][0..at.rest.len], at.rest);
    len += at.rest.len;
    const full = b[0..len];
    var left = mask;
    while (left != 0) : (left &= left - 1) {
        const k: usize = @ctz(left);
        const root = rootIn(k, b[2 * ROOT_MAX ..]) orelse continue;
        if (!within(full, root)) continue;
        const rest = full[if (root.len == 1) 0 else root.len..];
        if (rest.len <= 1) continue;
        const p = pin(&slots[k]) orelse continue;
        defer p.done();
        forget(&.{ .slot = p.slot, .stripe = p.stripe, .rest = rest }, rest);
    }
}

/// Where the own directory of the mount in slot `i` is in its
/// filesystem, into `buf`: `/` for a mount that is no bind; for a bind,
/// the directory it shows, after its origin's own. Null if a directory on
/// the way was removed (the mount shows nothing), or `buf` is too short.
/// For a caller that keeps the mount: it holds it, or a change in it or
/// its kin is under way.
fn rootIn(i: usize, buf: []u8) ?[]const u8 {
    var chain: [MAX_MOUNTS]u8 = undefined;
    var n: usize = 0;
    var at = i;
    while (boundOf(at)) |b| {
        if (n == chain.len) return null;
        chain[n] = @intCast(at);
        n += 1;
        at = b.origin;
    }
    var len: usize = 0;
    while (n > 0) {
        n -= 1;
        const b = boundOf(chain[n]) orelse return null;
        const d = b.dir orelse continue;
        const c = dirs.copy(d, buf[len..]) orelse return null;
        if (c.gone or c.text.len <= b.skip) return null;
        const rel = c.text[b.skip..];
        std.mem.copyForwards(u8, buf[len..][0..rel.len], rel);
        len += rel.len;
    }
    if (len != 0) return buf[0..len];
    if (buf.len == 0) return null;
    buf[0] = '/';
    return buf[0..1];
}

/// `subtree.Where` of a bind's directory: where it is now in the origin's
/// filesystem, by the path of the object held of it, with `rest` after.
fn boundWhere(ctx: *anyopaque, gpa: std.mem.Allocator, rest: []const u8) ?[]u8 {
    const b: *const Bound = @ptrCast(@alignCast(ctx));
    const d = b.dir.?;
    while (true) {
        const s = dirs.seen();
        const text = dirs.textOf(d);
        const lost = dirs.isGone(d) or dirs.isOutside(d) or text.len <= b.skip;
        if (lost) {
            if (dirs.still(s)) return null;
            continue;
        }
        const rel = text.len - b.skip;
        const out = gpa.alloc(u8, rel + rest.len) catch return null;
        @memcpy(out[0..rel], text[b.skip..]);
        if (!dirs.still(s)) {
            gpa.free(out);
            continue;
        }
        @memcpy(out[rel..], rest);
        return out;
    }
}

pub const BindError = error{
    /// No mount has the source.
    NotFound,
    /// The target is a mount point already, or the source's mount changed
    /// under the call.
    Busy,
    OutOfMemory,
    TooManyMounts,
};

/// A mount of what the source `at` names (held by the caller: a mount,
/// and a directory in it, which `source` is the path of) at `target`, in
/// the caller's table, with `flags` (null: the source's mount's). Its
/// slot.
fn bindAt(gpa: std.mem.Allocator, at: *const At, source: []const u8, target: []const u8, flags: ?MountFlags) BindError!usize {
    const o = slotIndex(at.slot);
    const b = try newBound(gpa, at, source, target);
    // Handles that are used again: neither mount can keep names the
    // other's changes would have to find.
    const reused = b.inner.root == 0 and !b.inner.uncached;
    if (reused) b.fs.uncached = true;
    const i = for (&slots, 0..) |*s, k| {
        if (s.state.cmpxchgStrong(EMPTY, FILLING, .seq_cst, .seq_cst) == null) break k;
    } else {
        freeBound(b);
        return error.TooManyMounts;
    };
    _ = shares[o].fetchAdd(1, .seq_cst);
    if (b.dir != null) _ = dir_shares[o].fetchAdd(1, .seq_cst);
    // Kin before a walk can find it: no change began in the filesystem
    // that does not count it.
    joinKin(o, i, reused);
    @atomicStore(?*Bound, &bounds[i], b, .seq_cst);
    points.add(i, mountpoints.keyOf(b.path));
    fill(&slots[i], b.path, b.fs, flags orelse flagsOfSlot(at.slot), null);
    tables.add(callerTable(), i);
    return i;
}

/// What a bind of the source `at` at `target` keeps (`bindAt`), made:
/// its path, the directory held, and its filesystem. In a frame of its
/// own, which is gone when the mount is made.
noinline fn newBound(gpa: std.mem.Allocator, at: *const At, source: []const u8, target: []const u8) BindError!*Bound {
    const o = slotIndex(at.slot);
    const src = &at.slot.mount;
    const b = gpa.create(Bound) catch return error.OutOfMemory;
    errdefer gpa.destroy(b);
    const path = gpa.dupe(u8, target) catch return error.OutOfMemory;
    errdefer gpa.free(path);
    b.gpa = gpa;
    b.path = path;
    b.origin = @intCast(o);
    b.dir = null;
    b.skip = 0;
    b.sub = false;
    b.moved = false;
    b.inner = src.fs;
    b.fs = src.fs;
    if (at.rest.len > 1) {
        const d = holdDirAt(source) orelse return error.OutOfMemory;
        errdefer dirs.release(d);
        if (d.place.slot != o or d.place.instance != at.slot.instance.load(.acquire)) return error.Busy;
        if (!subtree.make(gpa, &b.inner, at.rest, &b.fs)) return error.OutOfMemory;
        b.dir = d;
        b.skip = @intCast(at.skipped());
        subtree.follow(&b.fs, b, boundWhere);
        b.sub = true;
    }
    // One device to `stat`, wherever the filesystem is mounted.
    if (b.fs.dev == 0) b.fs.dev = devOfMount(src, o);
    return b;
}

/// A bind's own memory given back, and what it held; its slot, if it
/// had one, is the caller's.
fn freeBound(b: *Bound) void {
    if (b.dir) |d| dirs.release(d);
    if (b.sub) subtree.destroy(b.fs);
    b.gpa.free(b.path);
    b.gpa.destroy(b);
}

/// The bind in slot `i`, which is closed and out of every table, is no
/// more: what it kept is given back, and its origin told (one no table
/// holds can be taken apart once its last bind went).
fn unbound(i: usize) void {
    const b = boundOf(i) orelse return;
    leaveKin(i);
    @atomicStore(?*Bound, &bounds[i], null, .seq_cst);
    const o: usize = b.origin;
    if (b.dir != null) _ = dir_shares[o].fetchSub(1, .seq_cst);
    freeBound(b);
    if (shares[o].fetchSub(1, .seq_cst) == 1 and gone_slots.load(.seq_cst) & slotBit(o) != 0) {
        if (reaper) |f| f();
    }
}

/// The bind in slot `i`, made a moment ago by the caller, taken away
/// again (a call that made several and failed at one).
fn dropBind(i: usize) void {
    const s = &slots[i];
    if (!tables.remove(callerTable(), i)) return;
    if (!closeIdle(s)) return noteGone(slotBit(i));
    unbound(i);
    points.remove(i);
    s.state.store(EMPTY, .seq_cst);
}

/// `mount` with `MS_BIND`: the directory `source` (absolute, normalized,
/// as walked: no link left in it) is at `target` too, in the caller's
/// table, as a mount of its own with the flags of the mount `source` is
/// in (Linux's `clone_mnt`: the flags of the call are not looked at; a
/// second call changes them, `remountFlags`). The whole of a mount where
/// `source` is its mount point, else that directory of it, wherever it
/// is renamed to from then on; nothing, once it is removed. With
/// `recursive` (`MS_REC`), every mount of the caller's table below
/// `source` is mounted below `target` at the same place too; without, a
/// directory a mount is on shows what is under the mount. `gpa` keeps
/// what the mounts need until they go. `error.Busy` for a `target` that
/// is a mount point already: mounts are not laid over each other.
pub fn bind(gpa: std.mem.Allocator, source: []const u8, target: []const u8, recursive: bool) BindError!void {
    if (isMountPoint(target)) return error.Busy;
    const at = resolve(source) orelse return error.NotFound;
    defer at.done();
    // The mounts below the source, as they are before the first is made
    // (one made here may be below it).
    const below: u32 = if (recursive) slotsBelow(source) else 0;
    const first = try bindAt(gpa, &at, source, target, null);
    if (below != 0) try bindBelow(gpa, below, source, target, first);
}

/// The mounts of the caller's table below `path`, a bit each.
noinline fn slotsBelow(path: []const u8) u32 {
    var below: u32 = 0;
    var live = tableSlots();
    while (live.next()) |s| {
        if (sees(s, .below, path) != null) below |= slotBit(slotIndex(s));
    }
    return below;
}

/// `bind` with `recursive`, after the first mount (in slot `first`):
/// each mount of `mask` below `source` mounted below `target`. With an
/// error, none of them stays, nor the first.
noinline fn bindBelow(gpa: std.mem.Allocator, mask: u32, source: []const u8, target: []const u8, first: usize) BindError!void {
    var below = mask;
    var made: u32 = slotBit(first);
    errdefer {
        var left = made;
        while (left != 0) : (left &= left - 1) dropBind(@ctz(left));
    }
    const skip = if (source.len == 1) 0 else source.len;
    // The least deep first: a mount is made before those below it.
    while (below != 0) {
        const p = shallowest(&below) orelse break;
        defer p.done();
        const from = p.mount().path;
        if (from.len <= skip or !inTable(slotIndex(p.slot))) continue;
        const to = std.mem.concat(gpa, u8, &.{ if (target.len == 1) "" else target, from[skip..] }) catch return error.OutOfMemory;
        defer gpa.free(to);
        if (isMountPoint(to)) continue;
        made |= slotBit(try bindWhole(gpa, &p, from, to));
    }
}

/// The mount of `mask` with the shortest way from the root, held, and
/// taken out of `mask` with those that are no more.
noinline fn shallowest(mask: *u32) ?Pinned {
    var best: ?Pinned = null;
    var left = mask.*;
    while (left != 0) : (left &= left - 1) {
        const p = pin(&slots[@ctz(left)]) orelse {
            mask.* &= ~slotBit(@ctz(left));
            continue;
        };
        if (best == null or depth(p.mount().path) < depth(best.?.mount().path)) {
            if (best) |old| old.done();
            best = p;
        } else p.done();
    }
    if (best) |p| mask.* &= ~slotBit(slotIndex(p.slot));
    return best;
}

/// `bindAt` of all of the mount `p` holds, mounted at `from`.
noinline fn bindWhole(gpa: std.mem.Allocator, p: *const Pinned, from: []const u8, to: []const u8) BindError!usize {
    const at: At = .{ .slot = p.slot, .stripe = p.stripe, .rest = "/" };
    return bindAt(gpa, &at, from, to, null);
}

/// Whether the mount at `path` in the caller's table is one `bind`,
/// `moveMount` or `remountFlags` made (`unbind` takes it away).
pub fn isBind(path: []const u8) bool {
    const p = mountAt(path) orelse return false;
    defer p.done();
    return boundOf(slotIndex(p.slot)) != null;
}

/// `umount2` of a mount `bind` made (or `moveMount`, `remountFlags`) at
/// `path`, out of the caller's table: `error.NotMounted` if the mount
/// there is none such. `error.Busy` while a directory of it is held, a
/// call is in it, or another is mounted below it in the caller's table.
/// With `detach` (`MNT_DETACH`), now out of the table whatever holds it,
/// with the mounts below it (each a bind, one its mounter gave a
/// `Release` for, which is then detached itself as a bind is, or one
/// another table holds too: `error.Busy` else), and taken apart once nothing holds it
/// (`reapGone`). A file open through it does not keep it: its
/// filesystem stays while the mount it was made of does.
pub fn unbind(path: []const u8, detach: bool) UnmountError!void {
    if (!isBind(path) and !(detach and releasedAt(path))) return error.NotMounted;
    if (!detach) {
        _ = try unmountIn(path, .any, null);
        return;
    }
    const t = callerTable();
    var all: u32 = 0;
    var live = tableSlots();
    while (live.next()) |s| {
        if (sees(s, .at_or_below, path) == null) continue;
        const i = slotIndex(s);
        if (boundOf(i) == null and s.mount.release == null and tables.holdersOf(i) < 2) return error.Busy;
        all |= slotBit(i);
    }
    var gone: u32 = 0;
    while (all != 0) : (all &= all - 1) {
        if (tables.remove(t, @ctz(all))) gone |= slotBit(@ctz(all));
    }
    if (gone != 0) noteGone(gone);
}

/// Whether the mount at `path` in the caller's table can be taken apart
/// by the VFS once no table holds it (its mounter gave a `Release`): one
/// `unbind` detaches as it does a bind.
fn releasedAt(path: []const u8) bool {
    const p = mountAt(path) orelse return false;
    defer p.done();
    return p.mount().release != null;
}

pub const PivotError = error{
    /// The new root or `put_old` is in the mount the root is in now, or
    /// `put_old` is a mount point already (below the new root).
    Busy,
    /// The root now or the new one is no mount point, `put_old` is not at
    /// or below the new root, or the new root not below the root now.
    Invalid,
    OutOfMemory,
    TooManyMounts,
};

/// `pivot_root`, on the caller's table, whose processes have the
/// directory `root` as their `/` now (`/`, or a view's root): the mount
/// at `new` is where their root is from now on (the caller gives its
/// view that root), and the mount `root` is in, with every mount of the
/// table at or below it that is not at or below `new`, is at `put_old`
/// instead (each a mount made of it, `bindAt`), as Linux moves the old
/// root's tree there. Every mount that is not at or below `new` then
/// leaves the table: the old root is reached at `put_old` alone, and an
/// `umount2` of that with `MNT_DETACH` (`unbind`) leaves the table with
/// the new root and what is mounted in it. With `put_old` the new root
/// itself (`pivot_root(".", ".")`), the old root would be mounted on top
/// of the new one, where no walk from the root goes into it: nothing is
/// made, and the caller keeps that it is to be taken away
/// (`view.View.stacked`).
///
/// With `outside`, a process of the table has a root that is not at or
/// below `root` (the caller's root is a directory below another's): the
/// mounts that are not at or below `root` stay in the table, for that
/// process, and only the old root's leave.
///
/// Linux's rules, in its order: `error.Busy` for `new` or `put_old` in
/// the mount `root` is in; `error.Invalid` for a `root` or a `new` that
/// is not its mount's own directory, and for a `put_old` not at or below
/// `new`. All paths as walked (absolute, no link left). With an error
/// nothing has changed.
///
/// In two halves, between which the caller gives the table's processes
/// their new root: what is made (`pivotBind`, which may fail) only adds
/// to what a process with the old root sees, and what leaves
/// (`pivotLeave`, which cannot) is out of the reach of one with the new
/// root already. So a walk beside a pivot is in the old root's tree
/// whole or in the new one's, but for one that began with the old root
/// and comes to the table after the second half: it finds nothing, and
/// is walked again by the root its process has then (`syscall.zig`).
pub fn pivot(gpa: std.mem.Allocator, root: []const u8, new: []const u8, put_old: []const u8, outside: bool) PivotError!void {
    try pivotBind(gpa, root, new, put_old);
    pivotLeave(root, new, outside);
}

/// The first half of `pivot`: its rules, and the old root mounted at
/// `put_old`.
pub fn pivotBind(gpa: std.mem.Allocator, root: []const u8, new: []const u8, put_old: []const u8) PivotError!void {
    try pivotChecked(root, new, put_old);
    if (put_old.len != new.len) {
        // (Mounts are not laid over each other.)
        if (isMountPoint(put_old)) return error.Busy;
        try bindOldRoot(gpa, root, new, put_old);
    }
}

/// The second half of `pivot`: the mounts that are not at or below `new`
/// leave the table.
pub fn pivotLeave(root: []const u8, new: []const u8, outside: bool) void {
    leaveAllBut(new, if (outside) root else null);
}

/// `pivot`'s rules, asked of the caller's table as it is.
pub noinline fn pivotChecked(root: []const u8, new: []const u8, put_old: []const u8) PivotError!void {
    const r = resolve(root) orelse return error.Invalid;
    defer r.done();
    const n = resolve(new) orelse return error.Invalid;
    defer n.done();
    const o = resolve(put_old) orelse return error.Invalid;
    defer o.done();
    if (n.slot == r.slot or o.slot == r.slot) return error.Busy;
    if (r.rest.len != 1 or n.rest.len != 1) return error.Invalid;
    if (!within(put_old, new) or !within(new, root)) return error.Invalid;
}

/// Whether the mount in `s` is at `path` or below it (the root's too,
/// which `Rel.at_or_below` leaves out).
fn atOrBelow(s: *Slot, path: []const u8) bool {
    return sees(s, .at, path) != null or sees(s, .below, path) != null;
}

/// For `pivot`: the mount `root` is in and every mount of the caller's
/// table at or below it, but those at or below `new`, mounted at
/// `put_old` and below it at the same places, the least deep first. With
/// an error none of them stays.
noinline fn bindOldRoot(gpa: std.mem.Allocator, root: []const u8, new: []const u8, put_old: []const u8) PivotError!void {
    var old: u32 = 0;
    var live = tableSlots();
    while (live.next()) |s| {
        if (atOrBelow(s, root) and !atOrBelow(s, new)) old |= slotBit(slotIndex(s));
    }
    var made: u32 = 0;
    errdefer {
        var left = made;
        while (left != 0) : (left &= left - 1) dropBind(@ctz(left));
    }
    const skip = if (root.len == 1) 0 else root.len;
    while (old != 0) {
        const p = shallowest(&old) orelse break;
        defer p.done();
        const from = p.mount().path;
        if (!inTable(slotIndex(p.slot))) continue;
        const to = std.mem.concat(gpa, u8, &.{ put_old, from[@min(skip, from.len)..] }) catch return error.OutOfMemory;
        defer gpa.free(to);
        const plain = if (to.len > 1 and to[to.len - 1] == '/') to[0 .. to.len - 1] else to;
        if (isMountPoint(plain)) continue;
        made |= slotBit(bindWhole(gpa, &p, from, plain) catch |e| return switch (e) {
            error.TooManyMounts => error.TooManyMounts,
            else => error.OutOfMemory,
        });
    }
}

/// For `pivot`: every mount of the caller's table that is not at or
/// below `new` leaves it (with `only`, of those at or below that alone);
/// one that was in no other table is taken apart once nothing holds it
/// (`reapGone`). A mount nothing could take apart then (no bind, no
/// `Release`, in no other table) stays.
noinline fn leaveAllBut(new: []const u8, only: ?[]const u8) void {
    const t = callerTable();
    var gone: u32 = 0;
    var live = tableSlots();
    while (live.next()) |s| {
        if (atOrBelow(s, new)) continue;
        if (only) |top| if (!atOrBelow(s, top)) continue;
        const i = slotIndex(s);
        if (boundOf(i) == null and s.mount.release == null and tables.holdersOf(i) < 2) continue;
        if (tables.remove(t, i)) gone |= slotBit(i);
    }
    if (gone != 0) noteGone(gone);
}

/// The mounts of the caller's table, a bit each by slot: for tests.
pub fn tableMembers() u32 {
    return tables.within(points.live(), callerTable);
}

/// Tell whoever takes apart the mounts no table holds (`useReaper`) to
/// look again: for a filesystem whose last open file was let go of while
/// its mount waited for that (`goneWaiting`).
pub fn askReap() void {
    if (gone_slots.load(.seq_cst) == 0) return;
    if (reaper) |f| f();
}

/// Whether the filesystem mounted at `path` itself (in the caller's
/// table) takes changes at all: it makes names. Null: nothing is mounted
/// there.
pub fn takesChangesAt(path: []const u8) ?bool {
    const p = mountAt(path) orelse return null;
    defer p.done();
    const fs = &p.mount().fs;
    return fs.create != null or fs.mkdir != null;
}

pub const RemountError = error{ NotMounted, OutOfMemory, TooManyMounts };

/// `mount` with `MS_REMOUNT | MS_BIND`: the mount at `path` (a mount
/// point of the caller's table) has the flags `flags` from now on, in
/// the caller's table alone, read at once by everything that asks
/// (`flagsOfSlot`), files open through it too (`mountFlagsOf`). A mount
/// another table holds as well is not written to: the caller's table
/// gets a mount of its own of the same filesystem at the same place, in
/// its stead (files and directories held through the old one stay with
/// that, and its flags).
pub fn remountFlags(gpa: std.mem.Allocator, path: []const u8, flags: MountFlags) RemountError!void {
    const p = mountAt(path) orelse return error.NotMounted;
    defer p.done();
    const i = slotIndex(p.slot);
    if (tables.holdersOf(i) < 2) return setFlags(i, flags);
    const at: At = .{ .slot = p.slot, .stripe = p.stripe, .rest = "/" };
    _ = bindAt(gpa, &at, path, path, flags) catch |e| return switch (e) {
        error.TooManyMounts => error.TooManyMounts,
        else => error.OutOfMemory,
    };
    if (tables.remove(callerTable(), i)) noteGone(slotBit(i));
}

/// The flags of the mount in slot `i` written, and those of the mount it
/// was moved from, which files opened before the move ask.
fn setFlags(i: usize, flags: MountFlags) void {
    var at = i;
    while (true) {
        @atomicStore(MountFlags, &slots[at].mount.flags, flags, .release);
        const b = boundOf(at) orelse return;
        if (!b.moved) return;
        at = b.origin;
    }
}

pub const MoveError = error{
    /// Nothing is mounted at the source, or it is the root.
    NotMounted,
    /// The target is at or below the source.
    Loop,
    /// The target is a mount point already.
    Busy,
    OutOfMemory,
    TooManyMounts,
};

/// `mount` with `MS_MOVE`: the mount at `from` in the caller's table is
/// at `to` from now on, and those below it below `to`; a directory held
/// through one of them (an open one, a working directory) is at its new
/// path, and stays held (`dirs.rehomed`). Each is a mount made of the one
/// moved (`bindAt`), which leaves the caller's table and is kept, out of
/// sight, for as long as the new one is. A mount another table holds too
/// stays there as it is: what is held through it stays with it.
pub fn moveMount(gpa: std.mem.Allocator, from: []const u8, to: []const u8) MoveError!void {
    if (from.len == 1) return error.NotMounted;
    if (within(to, from)) return error.Loop;
    if (isMountPoint(to)) return error.Busy;
    // The mounts moved, the least deep first, each held meanwhile.
    const order = gpa.alloc(Pinned, MAX_MOUNTS) catch return error.OutOfMemory;
    defer gpa.free(order);
    var open: usize = 0;
    const n = moving(from, order) orelse return error.NotMounted;
    defer for (order[open..n]) |p| p.done();
    var made: [MAX_MOUNTS]u8 = undefined;
    var m: usize = 0;
    errdefer for (made[0..m]) |j| dropBind(j);
    for (order[0..n]) |*p| {
        const was = p.mount().path;
        const new = std.mem.concat(gpa, u8, &.{ to, was[from.len..] }) catch return error.OutOfMemory;
        defer gpa.free(new);
        made[m] = @intCast(bindWhole(gpa, p, was, new) catch |e| return switch (e) {
            error.TooManyMounts => error.TooManyMounts,
            else => error.OutOfMemory,
        });
        m += 1;
    }
    // Each old one out of the table; where no other table holds it, what
    // is held through it goes over to the new one.
    const t = callerTable();
    for (order[0..n], made[0..n]) |p, j| {
        const a = slotIndex(p.slot);
        p.done();
        open += 1;
        if (!tables.remove(t, a)) continue;
        boundOf(j).?.moved = true;
        rehome(a, j);
        noteGone(slotBit(a));
    }
}

/// The mounts of the caller's table at and below `from`, each held, into
/// `order`, the least deep first: how many. Null, and none held, if none
/// is at `from`.
noinline fn moving(from: []const u8, order: []Pinned) ?usize {
    var n: usize = 0;
    var at_from = false;
    var live = tableSlots();
    while (live.next()) |s| {
        const hit = sees(s, .at_or_below, from) orelse continue;
        const p = pinInTable(s, slotIndex(s), hit.instance) orelse continue;
        if (hit.len == from.len) at_from = true;
        var j = n;
        while (j > 0 and depth(order[j - 1].mount().path) > depth(p.mount().path)) : (j -= 1) order[j] = order[j - 1];
        order[j] = p;
        n += 1;
    }
    if (at_from) return n;
    for (order[0..n]) |p| p.done();
    return null;
}

/// The directories held through the mount in slot `a`, which left its
/// last table, are held through the mount made of it in slot `j`
/// (`moveMount`), but those the binds of it hold.
fn rehome(a: usize, j: usize) void {
    const old = &slots[a];
    const new = &slots[j];
    // The calls still in the old one (walks that began before it left
    // the table) end first: one of them may be holding a directory.
    var spins: u32 = 0;
    while (pinned(old) and spins < UNMOUNT_SPINS) : (spins += 1) std.atomic.spinLoopHint();
    var keep: [MAX_MOUNTS]*const Dir = undefined;
    var n: usize = 0;
    for (0..MAX_MOUNTS) |k| {
        const b = boundOf(k) orelse continue;
        if (b.origin != a) continue;
        if (b.dir) |d| {
            keep[n] = d;
            n += 1;
        }
    }
    const moved = dirs.rehomed(
        .{ .slot = @intCast(a), .instance = old.instance.load(.acquire) },
        .{ .slot = @intCast(j), .instance = new.instance.load(.acquire) },
        old.mount.path,
        new.mount.path,
        keep[0..n],
        dirIdOf,
    );
    _ = heldOf(new).fetchAdd(@intCast(moved), .seq_cst);
    _ = heldOf(old).fetchSub(@intCast(moved), .seq_cst);
}

/// Remove every mount: for tests.
pub fn unmountAll() void {
    for (&bounds) |*b| if (b.*) |one| {
        if (one.dir) |d| if (dirs.allocator() != null) dirs.release(d);
        if (one.sub) subtree.destroy(one.fs);
        one.gpa.free(one.path);
        one.gpa.destroy(one);
        b.* = null;
    };
    shares = @splat(.init(0));
    dir_shares = @splat(.init(0));
    kin = @splat(.init(0));
    bind_uncached = 0;
    slots = @splat(.{});
    held_dirs = @splat(.{});
    points = .{};
    pins = @splat(.{});
    tables = .{};
    gone_slots.store(0, .seq_cst);
    reaping.store(false, .seq_cst);
}

/// Remove every mount for a reboot or a power-off, after the syncs: each
/// filesystem is out of every table, so nothing reaches it while the
/// firmware ends the machine. The deepest first, the root last. A mount a
/// caller still holds stays where it is (its data is synced by the syncs)
/// and is counted in the answer. The filesystems are not taken apart:
/// there is nothing left to flush, and the machine is going down.
pub fn unmountForShutdown() usize {
    var order: [MAX_MOUNTS]u8 = undefined;
    var depths: [MAX_MOUNTS]usize = undefined;
    var n: usize = 0;
    for (&slots, 0..) |*s, k| {
        if (pin(s)) |p| {
            order[n] = @intCast(k);
            depths[n] = depth(p.mount().path);
            n += 1;
            p.done();
        }
    }
    // The deepest first: a parent is never unmounted below a child.
    var i: usize = 1;
    while (i < n) : (i += 1) {
        var j = i;
        while (j > 0 and depths[j] > depths[j - 1]) : (j -= 1) {
            std.mem.swap(u8, &order[j], &order[j - 1]);
            std.mem.swap(usize, &depths[j], &depths[j - 1]);
        }
    }
    // Twice: a mount that binds were made of goes once they are gone,
    // which may be after its turn.
    var left: usize = 0;
    for (0..2) |_| {
        left = 0;
        for (order[0..n]) |k| {
            const s = &slots[k];
            if (s.state.load(.seq_cst) == EMPTY) continue;
            if (!closeIdle(s)) {
                left += 1;
                continue;
            }
            unbound(k);
            points.remove(k);
            s.state.store(EMPTY, .seq_cst);
        }
    }
    return left;
}

/// How deep a path is: its names, the root included.
fn depth(path: []const u8) usize {
    var d: usize = 0;
    for (path) |c| {
        if (c == '/') d += 1;
    }
    return d;
}

/// Whether `path` is `dir` or below it. Both normalized.
fn within(path: []const u8, dir: []const u8) bool {
    if (dir.len == 1) return true; // everything is below "/"
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// Where a path is: the mount (held until `done`) and the path inside
/// its filesystem (which starts with a slash; the mount point itself is
/// "/"). Small, since every call that takes a path keeps one in its frame.
const At = struct {
    slot: *Slot,
    /// The count the hold is on (`Pinned.stripe`).
    stripe: u32,
    rest: []const u8,

    fn fs(at: *const At) *const Fs {
        return &at.slot.mount.fs;
    }

    /// How much of a path the mount point takes: nothing for the root.
    fn skipped(at: *const At) usize {
        const p = at.slot.mount.path;
        return if (p.len == 1) 0 else p.len;
    }

    fn done(at: *const At) void {
        unpin(at.slot, at.stripe);
    }

    /// The mount's device number: its filesystem's own (`Fs.dev`), or its
    /// slot's (`devOfSlot`).
    fn dev(at: *const At) u32 {
        return devOfMount(&at.slot.mount, slotIndex(at.slot));
    }

    /// `path`, which is at the mount `p` or below it, inside it.
    fn of(p: Pinned, path: []const u8) At {
        const mount_path = p.mount().path;
        const rest = path[if (mount_path.len == 1) 0 else mount_path.len..];
        return .{ .slot = p.slot, .stripe = p.stripe, .rest = if (rest.len == 0) "/" else rest };
    }
};

/// The filesystem `path` belongs to: the one mounted at its longest
/// matching prefix, found by reading the table (`sees`) and then held.
fn resolve(path: []const u8) ?At {
    if (path.len == 0 or path[0] != '/') return null;
    while (true) {
        var best: ?*Slot = null;
        var best_hit: Hit = undefined;
        var live = tableSlots();
        while (live.next()) |s| {
            const hit = sees(s, .above, path) orelse continue;
            if (best == null or hit.len > best_hit.len) {
                best = s;
                best_hit = hit;
            }
        }
        const s = best orelse return null;
        // (Gone since it was seen, or out of the caller's table: the
        // table is looked at again.)
        const p = pinInTable(s, slotIndex(s), best_hit.instance) orelse continue;
        return At.of(p, path);
    }
}

/// What `whatAt` found.
const Answer = struct {
    w: What = .{},
    /// The mount's change count when the walk began, if no change was in
    /// progress then: a handle in `w` may be used if it has not moved
    /// since (`lookup`).
    seen: ?u64 = null,
};

/// Where a walk of a path is, a name after another (Linux's `nameidata`):
/// the mount it is in, the directory it stands in as the cache of names
/// knows it, and what the name it last looked at is. One of these is all
/// a path walk keeps, whatever the path's length; the path itself is the
/// caller's.
///
/// Everything a walk needs to know where it is, is here, and it comes to
/// be here in three places only: `begin` (where a walk starts, and starts
/// again after a link: the root), `enter` (into the mount at the path
/// walked so far, `crossed`) and `stepIn` (a name further in the mount). A view
/// with a root of its own (`Allowed.root`) does not change those: `walk`
/// makes the path given the path it is before each pass (`underRoot`),
/// so the walk goes through the names of the root's path as through any. A mount is gone into only if the caller's
/// table holds it (`mountAt`, `inTable`: one word for a mount every
/// table holds). Whether a path is a mount point does not depend on the
/// table's size (`points`).
const Walk = struct {
    /// The mount the walk is in, held (`leave`); null: in none.
    slot: ?*Slot = null,
    /// (`Pinned.stripe`. It and `skipped` in few bits, and `seen` a count
    /// with no optional about it: the two words `dir_attrs` and
    /// `dir_owners` are so no more in the frame of whoever walks.)
    stripe: u16 = 0,
    /// How the next name in the mount is found: in the cache, under
    /// `parent`; from the filesystem, by the path, since the cache cannot
    /// say (there is none, a change of a name is in progress, or what led
    /// here is not kept in it); or not at all, since a name before it is
    /// nothing, and so is everything below.
    mode: enum(u8) { cached, asked, nothing } = .nothing,
    /// How much of the path the mount point takes (`At.skipped`: a
    /// path's length).
    skipped: u16 = 0,
    /// The directory the walk stands in: its entry's id in the cache.
    parent: u64 = 0,
    /// The mount's change count when the walk went into it, if no change
    /// was in progress then (`Answer.seen`); else `Walked.NEVER`.
    seen: u64 = Walked.NEVER,
    /// What the name last looked at is.
    w: What = .{ .kind = .none },
    /// The directory the last name of the path was looked for in, as
    /// `parent` was then (`Walked.parent`); 0: not known. On the way, the
    /// directory the one the walk stands in was found in (`took`: the
    /// same thing a name earlier), by which a checked walk keeps what it
    /// asked of that one's bits (`search`, `keepAttrs`).
    last_parent: u64 = 0,
    /// Its handle, as the filesystem gave it (`Walked.dir`).
    last_dir: u64 = 0,
    /// The cache's count of directories' entries gone other than by a
    /// change, when the pass began (`Walked.dropped`).
    dropped: u64 = 0,
    /// A name on the way was looked at and is not a directory (`Walked.notdir`):
    /// the error of a path that names nothing below it is `ENOTDIR`, not
    /// `ENOENT` (`syscall.missing`). Set when the name is found to be one
    /// (so a walk with no cache of names, which does not look at the
    /// names above the last, leaves it false).
    notdir: bool = false,
    /// The directories the walk goes through are checked for the
    /// caller's search permission (`Checks`).
    checked: bool = false,
    /// Of a checked walk: whether the caller may search the directory the
    /// walk stands in. Said by what the cache of names keeps of its bits
    /// and owner, if that is right (`kept`): yes or no, with no
    /// filesystem asked. Else to be asked (`searchable`), and what the
    /// filesystem says kept: with the directory's entry, which is under
    /// `last_parent` (`ask_kept`), or, where the walk came to it by no
    /// name it found in the cache, in the cell of its mount or of the
    /// held directory, or with the entry of the directory a `..` led
    /// to, if it is one of those (`ask`).
    search: enum(u8) { ask, ask_kept, yes, no } = .ask,
    /// With `search` `.yes`: the two words that said so (`dirattrs.word`,
    /// `dirattrs.owners`), which were right when they were read: the
    /// entry's, the cell's, or what the directory's handle answered,
    /// stamped (0 where it was asked by its path, or beside a change of a
    /// directory's bits). For the call the walk is made for, if the last
    /// name is looked for in this directory (`Walked.dir_attrs`).
    dir_attrs: u64 = 0,
    dir_owners: u64 = 0,

    /// Where a walk of `path` starts, and starts again once a link was
    /// replaced by its target: at the root.
    fn begin(st: *Walk, path: []const u8) void {
        st.leave();
        st.mode = .nothing;
        st.skipped = 0;
        st.w = .{ .kind = .none };
        st.last_parent = 0;
        st.last_dir = 0;
        st.dropped = droppedNow() orelse 0;
        st.notdir = false;
        if (path.len == 0 or path[0] != '/') return;
        if (rootMount()) |p| st.enter(p.slot, p.stripe, 0);
    }

    /// Where a walk of a path at or below a held directory starts: at
    /// that directory (`from`), in its mount, with no name above it
    /// looked at. False if its mount is no longer that one, or it has no
    /// place to start at, or a directory was renamed or removed since its
    /// path was read (the walk begins at the root then, `begin`).
    ///
    /// (That last look comes after `enter` noted the mount's change
    /// count. The path walked is the text read then, and what the walk
    /// does not find in the cache it asks the filesystem by that text,
    /// keeping the answer under the directory's id, which a rename does
    /// not change, if no change of a name began in the mount since
    /// `enter`. A rename that ended before `enter` is not seen by that
    /// count, and the text may be the path the directory had before it:
    /// what is there now, or nothing, would be kept as the directory's
    /// own name. Such a rename moved `dirs`' count before it ended
    /// (`dirs.moved` comes before `endChange`), and one that had not
    /// ended by `enter` is seen by the mount's count. From the root,
    /// every name of the text is looked up by the name before it: what
    /// is kept is right for the text, whatever it is.)
    noinline fn beginFrom(st: *Walk, from: *const From) bool {
        if (from.id == 0 or from.instance == 0) return false;
        const p = pinAs(&slots[from.slot], from.instance) orelse return false;
        st.leave();
        st.last_parent = 0;
        st.last_dir = 0;
        st.dropped = droppedNow() orelse 0;
        st.notdir = false;
        const mount_path = p.mount().path;
        st.enter(p.slot, p.stripe, if (mount_path.len == 1) 0 else mount_path.len);
        if (!dirs.still(from.seen)) {
            st.leave();
            return false;
        }
        // Not the mount's own directory: the one held.
        st.parent = from.id;
        st.w.handle = from.handle;
        return true;
    }

    /// Out of the mount the walk is in: its hold let go.
    fn leave(st: *Walk) void {
        if (st.slot) |s| unpin(s, st.stripe);
        st.slot = null;
    }

    /// The walk stands at the root of the mount in `s`, held on the count
    /// `stripe`, whose mount point takes `skipped` bytes of the path.
    noinline fn enter(st: *Walk, s: *Slot, stripe: u32, skipped: usize) void {
        st.slot = s;
        st.stripe = @intCast(stripe);
        st.skipped = @intCast(skipped);
        const seen = s.gen.load(.acquire);
        const cached = names != null and !s.mount.fs.uncached and s.changing.load(.acquire) == 0;
        st.seen = if (cached) seen else Walked.NEVER;
        st.mode = if (cached) .cached else .asked;
        st.parent = s.instance.load(.monotonic);
        st.w = .{ .kind = .directory, .handle = s.mount.fs.root };
        st.search = .ask;
    }

    /// Whether a filesystem is mounted at `path`, the path walked so far:
    /// the walk goes into it then, and stands at its root. (A path's
    /// mount is the one at its longest prefix: a path a name longer has
    /// another mount only if one is mounted at it.)
    noinline fn crossed(st: *Walk, path: []const u8) bool {
        const p = mountAt(path) orelse return false;
        st.leave();
        st.enter(p.slot, p.stripe, path.len);
        return true;
    }

    /// A name further in the mount the walk is in: `name`, and `rest`, the
    /// path inside the mount up to and with it. What it is,
    /// is in `st.w` after (`whole`: and is wanted whatever it costs; else
    /// only whether it is a link has to be right). A link's target is
    /// copied into `target` as far as it fits, and its whole length
    /// returned; null for what is no link.
    ///
    /// (Its frame is under the filesystem's when it is asked, the deepest
    /// place a path walk goes: it is kept small, what comes before and
    /// after the asking in functions of their own. Those are not
    /// `noinline`: a Debug build inlines nothing, and a release build,
    /// whose frames are small, inlines them, as it does `Walker.begin`
    /// and `Walker.next`; not inlined, they made a tree walk 14% slower,
    /// 2026-12-08.)
    noinline fn stepIn(st: *Walk, rest: []const u8, name: []const u8, target: []u8, whole: bool) ?usize {
        const fs = &(st.slot orelse return null).mount.fs;
        switch (st.beforeAsking(name, target, whole)) {
            .link => return st.w.target_len,
            .other => return null,
            // Only whether it is a link, in the one call that says so.
            .link_only => return fs.readlink.?(fs.ctx, rest, target),
            .what => {},
        }
        // Asked of the directory the walk stands in, by its handle, where
        // the filesystem can (`Fs.what_in`): not walked to from its root.
        const dir = st.w.handle;
        if (fs.what_in != null and fs.dirs_last and st.w.kind == .directory and dir != 0) {
            fs.what_in.?(fs.ctx, dir, name, &st.w, target);
        } else whatIn(fs, rest, &st.w, target);
        return st.afterAsking(name, target);
    }

    /// `stepIn` before it asks the filesystem about the name: the answer
    /// from the cache, if it has the name (a link, `st.w`, or other); else
    /// what to ask. (No answer carried in what it returns: a `?usize`
    /// handed through made the release build copy its padding, with
    /// stores that overlap, for each name.)
    fn beforeAsking(st: *Walk, name: []const u8, target: []u8, whole: bool) enum { what, link_only, link, other } {
        const s = st.slot.?;
        const fs = &s.mount.fs;
        switch (st.mode) {
            .nothing => return .other,
            .cached => switch (st.kept(s, name, target)) {
                .link => return .link,
                .other => return .other,
                .miss => {},
            },
            .asked => if (!whole and (names == null or fs.what == null)) {
                // Not looked at: the walk stands in no directory it has a
                // handle of (a checked one asks by the path, `searchable`).
                st.w.handle = 0;
                return if (fs.readlink == null) .other else .link_only;
            },
        }
        return .what;
    }

    /// `stepIn` once the filesystem said what the name is (`st.w`).
    fn afterAsking(st: *Walk, name: []const u8, target: []u8) ?usize {
        // Nothing kept in the cache (a change of a name is in progress,
        // or the filesystem does not keep): the walk still goes on by
        // what the filesystem said, and `took` is called with no id, so
        // a name on the way that is not a directory is noted for the
        // error of a path that names nothing below it (`Walked.notdir`),
        // as it is when the name is kept.
        if (st.mode == .asked) return st.took(null);
        // Not in the cache: what the filesystem says of the path up to
        // the name is kept.
        return st.took(st.keep(st.slot.?, name, target));
    }

    /// `stepIn` from the cache: `name` in the directory the walk stands
    /// in, if the cache has it. Then `st.w` says what it is, and the walk
    /// stands past it.
    noinline fn kept(st: *Walk, s: *const Slot, name: []const u8, target: []u8) enum { miss, link, other } {
        const nc = names.?;
        const info = nc.find(nc.ctx, st.parent, name, s.mount.fs.fold_case, target) orelse return .miss;
        // A link kept without its target, which is wanted now: asked
        // again, and kept with it.
        if (info.kind == .symlink and info.target_len == null and target.len != 0) return .miss;
        st.w = .{ .kind = info.kind, .handle = info.handle, .fifo = info.fifo, .lower = info.lower, .target_len = info.target_len orelse 0 };
        if (st.took(info.id) != null) return .link;
        // A directory whose bits and owner are kept with its entry, and
        // right: whether a checked walk may search it is said here, and
        // the words that say so go with the walk (`dir_attrs`).
        if (st.checked and info.kind == .directory) if (dirattrs.current(info.attrs, info.owners)) |a| {
            st.search = if (checks.?.may_search(.{ .mode = a.mode, .uid = a.uid, .gid = a.gid })) .yes else .no;
            st.dir_attrs = info.attrs;
            st.dir_owners = info.owners;
        };
        return .other;
    }

    /// The name looked at is what `st.w` says, and its entry in the cache
    /// has the id `id` (null: it has none): where the walk stands now.
    fn took(st: *Walk, id: ?u64) ?usize {
        switch (st.w.kind) {
            .symlink => return st.w.target_len,
            .directory => if (id) |i| {
                st.last_parent = st.parent;
                st.parent = i;
                st.search = .ask_kept;
            } else {
                st.mode = .asked;
                st.search = .ask;
            },
            // Nothing on the way: nothing at the end.
            .none => st.mode = .nothing,
            // A file on the way, or what could not be read: the
            // filesystem says what is below (`ENOTDIR` is the caller's).
            // It is noted, for the error of a path that names nothing
            // below (`Walked.notdir`).
            else => {
                st.mode = .asked;
                st.notdir = true;
            },
        }
        return null;
    }

    /// What the filesystem said of `name` in the directory the walk
    /// stands in (`st.w`), kept in the cache; its entry's id, or null.
    noinline fn keep(st: *const Walk, s: *Slot, name: []const u8, target: []u8) ?u64 {
        const nc = names.?;
        const w = &st.w;
        const whole = w.kind == .symlink and target.len != 0 and w.target_len <= target.len;
        // A directory with a handle that lasts is kept under an id made
        // of it: the names in it are found again whenever it is looked
        // up, and from a held directory (`dirId`).
        const id = if (w.kind == .directory) dirId(s, s.instance.load(.monotonic), w.handle) else 0;
        const found: names_core.Found = .{ .kind = w.kind, .handle = w.handle, .fifo = w.fifo, .lower = w.lower, .target = if (whole) target[0..w.target_len] else null, .id = id };
        return nc.insert(nc.ctx, st.parent, name, s.mount.fs.fold_case, &found, &s.gen, st.seen);
    }

    /// The last name of the path is looked for next: the directory it is
    /// looked for in is noted (`Walked.parent`, `Walked.dir`), if the
    /// cache knows it and the name is no mount point (`into_mount`: it
    /// is one, and the walk stands in that mount); and with it, for the
    /// call a checked walk is made for (`walked`), the words its search
    /// went by (`Walked.dir_attrs`), put there now, since the walk has
    /// room for those of one directory only. (No function of its own in
    /// a release build; in a Debug build its temporaries are not in the
    /// frame of the walker's `next`, which is under a filesystem's.)
    fn atLast(st: *Walk, into_mount: bool, walked: ?*Walked) void {
        const known = !into_mount and st.mode == .cached;
        st.last_parent = if (known) st.parent else 0;
        st.last_dir = if (known) st.w.handle else 0;
        if (!st.checked) return;
        const w = walked orelse return;
        w.dir_attrs = if (known and st.search == .yes) st.dir_attrs else 0;
        w.dir_owners = st.dir_owners;
    }

    /// What the walk came to, for the calls after it (`Walked`). What
    /// `atLast` put there stays, if the walk ends where it was put: a
    /// link taken after it leaves no directory noted (`last_dir`) until
    /// the next last name.
    noinline fn tell(st: *const Walk, out: *Walked) void {
        const s = st.slot orelse {
            out.dir_attrs = 0;
            return;
        };
        out.* = .{ .instance = s.instance.load(.monotonic), .slot = @intCast(slotIndex(s)), .kind = st.w.kind, .handle = st.w.handle, .fifo = st.w.fifo, .lower = st.w.lower, .refused = st.w.refused, .generated = st.w.kind == .file and s.mount.fs.generated, .seen = st.seen, .parent = st.last_parent, .dir = st.last_dir, .dropped = st.dropped, .notdir = st.notdir, .dir_attrs = if (st.last_dir != 0) out.dir_attrs else 0, .dir_owners = out.dir_owners };
    }
};

/// Where the name that starts at `start` in `path` ends: at the next
/// slash, or at the path's end. (A function of its own, and a plain loop:
/// names are short, and a walk's frames are under a filesystem's.)
noinline fn nameEnd(path: []const u8, start: usize) usize {
    var end = start;
    while (end < path.len and path[end] != '/') end += 1;
    return end;
}

/// For `walk`: whether the caller may search the directory the walk `st`
/// stands in, whose path is `dir` (`Checks.may_search`): as what the
/// cache of names keeps of its entry said when the walk found it
/// (`Walk.search`), and where that did not say: by the
/// cell of a mount's own directory, or by the words the walk's start
/// has of the held directory it began at (`from`), if they are right
/// (`cellSays`); else its permission bits
/// asked by its handle where they can be (`attrsAt`, else
/// `attrsOfPath`), and kept for the next walk (`keepAttrs`,
/// `dirattrs.zig`). Where the answer is yes, the words that said so stay
/// with the walk while it stands there (`Walk.dir_attrs`). A function of
/// its own: its frame is not in the walk's while a filesystem is asked
/// about a name.
/// (And small: it is under the filesystem's when the bits are asked, so
/// what comes before and after the asking is in functions of their own.)
noinline fn searchable(st: *Walk, dir: []const u8, from: ?*From) bool {
    switch (st.search) {
        .yes => return true,
        .no => return false,
        .ask, .ask_kept => {},
    }
    const s = st.slot orelse return true;
    switch (cellSays(st, s, dir, from)) {
        .yes => return true,
        .no => return false,
        .ask => {},
    }
    const stamp = dirattrs.stampNow();
    var a: Attrs = undefined;
    const by_handle = attrsAt(&s.mount.fs, st.w.handle, &a);
    if (!by_handle) a = attrsOfPath(&s.mount.fs, restOf(st, dir), true);
    st.dir_attrs = 0;
    if (stamp != 0) keepAttrs(st, s, dir, from, &a, stamp, by_handle);
    if (!checks.?.may_search(a)) return false;
    // Said once for where the walk stands, if it has the words; only
    // where each name it takes says where it stands anew (`took`: a
    // walk that asks by the path does not look at the names on the way).
    if (st.dir_attrs != 0 and st.mode == .cached) st.search = .yes;
    return true;
}

/// For `searchable`: the path in its mount of the directory the walk
/// `st` stands in, whose path is `dir`.
noinline fn restOf(st: *const Walk, dir: []const u8) []const u8 {
    const rest = dir[@min(st.skipped, dir.len)..];
    return if (rest.len == 0) "/" else rest;
}

/// For `searchable`: the cell that keeps the bits of the directory the
/// walk `st` stands in, in the mount in `s`, whose path is `dir`: the
/// mount's, at its own directory; null for any other. (Nothing is kept
/// of a filesystem whose names are not kept either.)
fn cellOf(st: *const Walk, s: *const Slot, dir: []const u8) ?*dirattrs.Cell {
    if (st.search != .ask or s.mount.fs.uncached) return null;
    return if (dir.len <= st.skipped) rootAttrsOf(s) else null;
}

/// For `searchable`: whether the walk `st` stands in the held directory
/// it began at (`from`), in the mount in `s`, whose bits the start has
/// as the directory's object kept them (`From.cell`).
fn atHeld(st: *const Walk, s: *const Slot, from: ?*const From) bool {
    if (st.search != .ask or s.mount.fs.uncached) return false;
    // (By the mount's id in the directory's and by its handle, which is
    // no other directory's in that mount: a walk that has gone on with
    // nothing kept still has the first.)
    const f = from orelse return false;
    return f.cell and f.id != 0 and f.id == st.parent and f.handle == st.w.handle;
}

/// For `searchable`: the start of the walk `st` (`from`), if it is the
/// directory a `..` led to and the walk stands in it, in the mount in
/// `s`: one the walk came to by no name, which has an entry in the cache
/// of names all the same, under the directory above it (`From.under`) by
/// the last name of its path. Null for any other. (Told as `atHeld`
/// tells a held directory.)
fn aboveOf(st: *const Walk, s: *const Slot, from: ?*const From) ?*const From {
    if (st.search != .ask or s.mount.fs.uncached) return null;
    const f = from orelse return null;
    return if (!f.cell and f.under != 0 and f.id == st.parent and f.handle == st.w.handle) f else null;
}

/// For `searchable`: the words kept with the entry of the directory a
/// `..` led to (`aboveOf`), whose path is `dir`, if they are right now:
/// one look in the cache, as a walk that came to the directory by its
/// name would have made. The entry is that directory's if it has its id
/// and its handle, whatever the text says (an id is made of the handle,
/// `dirId`): one that is not, or none, and the filesystem is asked, as
/// for a directory nothing is kept of.
noinline fn aboveWords(st: *const Walk, s: *const Slot, dir: []const u8, from: ?*const From) ?dirattrs.Words {
    const f = aboveOf(st, s, from) orelse return null;
    if (st.mode != .cached) return null;
    const nc = names orelse return null;
    const info = nc.find(nc.ctx, f.under, lastName(dir), s.mount.fs.fold_case, &.{}) orelse return null;
    if (info.kind != .directory or info.id != f.id or info.handle != f.handle) return null;
    if (dirattrs.current(info.attrs, info.owners) == null) return null;
    return .{ .w = info.attrs, .o = info.owners };
}

/// For `searchable`: what the directory's cell (`cellOf`) says, if it
/// has one that is right, or the words a start at a held directory has
/// of it (`atHeld`), or its entry in the cache of names where a
/// `..` led to it (`aboveWords`); a yes with the words that say it
/// (`Walk.dir_attrs`).
noinline fn cellSays(st: *Walk, s: *const Slot, dir: []const u8, from: ?*const From) enum(u8) { ask, yes, no } {
    const x = (if (cellOf(st, s, dir)) |c| c.words() else if (atHeld(st, s, from)) from.?.words() else aboveWords(st, s, dir, from)) orelse return .ask;
    const a = dirattrs.of(x.w, x.o);
    if (!checks.?.may_search(.{ .mode = a.mode, .uid = a.uid, .gid = a.gid })) return .no;
    // (As `searchable` when it has asked.)
    if (st.mode == .cached) {
        st.dir_attrs = x.w;
        st.dir_owners = x.o;
        st.search = .yes;
    }
    return .yes;
}

/// For `searchable`: what the filesystem said of the directory the walk
/// stands in (`a`, asked at the stamp `stamp`) kept: with its entry in
/// the cache of names, which the walk found under `last_parent` by the
/// last name of `dir`, if no change of a name began in the mount since
/// the walk went into it; or in its cell (`cellOf`: the mount's own
/// directory); or, of the held directory the walk began at (`atHeld`),
/// with the walk's start, for the caller to keep in the directory's
/// object once it has it again (`From.fresh`, `From.keep`: the walk
/// has no pointer to it), and
/// only what its handle answered (`by_handle`) or its path while that
/// was its path: no directory renamed or removed since the path was
/// read (`From.seen`), and none being so now (`dirs.steady`). The
/// directory a `..` led to (`aboveOf`) has its entry too, under the
/// directory above it, and what was asked is kept there on the same
/// terms as with a held directory's start (the cache keeps it only with an
/// entry that has the handle asked). And with the walk
/// (`Walk.dir_attrs`), for the call it is made for.
noinline fn keepAttrs(st: *Walk, s: *Slot, dir: []const u8, from: ?*From, a: *const Attrs, stamp: u64, by_handle: bool) void {
    const w = dirattrs.word(a.mode, stamp);
    const o = dirattrs.owners(a.uid, a.gid);
    // With the walk too, where they are surely this directory's: its
    // handle answered, or it is its mount's own.
    if (by_handle or dir.len <= st.skipped) {
        st.dir_attrs = w;
        st.dir_owners = o;
    }
    if (cellOf(st, s, dir)) |c| {
        c.write(w, o);
        return;
    }
    if (atHeld(st, s, from)) {
        const f = from.?;
        if (by_handle or dirs.steady(f.seen)) {
            f.w = w;
            f.under = o;
            f.fresh = true;
        }
        return;
    }
    var under = st.last_parent;
    if (st.search != .ask_kept) {
        const f = aboveOf(st, s, from) orelse return;
        if (!by_handle and !dirs.steady(f.seen)) return;
        under = f.under;
    }
    if (st.mode != .cached) return;
    const k = keeper orelse return;
    k.set_attrs(k.ctx, under, lastName(dir), s.mount.fs.fold_case, st.w.handle, w, o, &s.gen, if (st.seen == Walked.NEVER) return else st.seen);
}

/// For `walk`: whether the link the walker `wk` just found (`out` up to
/// and with it) may be followed, if it is the last name of the path
/// (`Checks.may_follow`, Linux's `may_follow_link`): the
/// directory it is in is asked for its bits (by the handle the walk found
/// it by, where it can be), and only if that is sticky and others may
/// write it, the link for its owner (`linkFollowable`). A function of its
/// own, as `searchable`, and as small: its frame is under a filesystem's
/// when the walk is deep in an `execve`.
noinline fn followable(wk: *const Walker) bool {
    if (checks == null or wk.end != wk.len) return true;
    const s = wk.st.slot orelse return true;
    const dir = attrsIn(&s.mount.fs, wk.st.last_dir, linkDir(wk), true);
    if (dir.mode & 0o1002 != 0o1002) return true;
    return linkFollowable(wk, dir);
}

/// For `followable`: the path in its mount of the directory the link
/// `wk` found is in ("/" for the mount's root).
noinline fn linkDir(wk: *const Walker) []const u8 {
    const at = wk.out[0..wk.end];
    const cut = std.mem.lastIndexOfScalar(u8, at, '/') orelse 0;
    const start = @min(wk.st.skipped, cut);
    return if (start == cut) "/" else at[start..cut];
}

/// For `followable`: whether the link `wk` found, in a directory of
/// `dir`, may be followed, by its owner (`Checks.may_follow`).
noinline fn linkFollowable(wk: *const Walker, dir: Attrs) bool {
    const s = wk.st.slot orelse return true;
    const rest = wk.out[@min(wk.st.skipped, wk.end)..wk.end];
    return checks.?.may_follow(dir, attrsIn(&s.mount.fs, 0, rest, false).uid);
}

/// For `walk`: whether the caller's walks are checked (`Checks.needed`).
noinline fn walkChecked() bool {
    return if (checks) |c| c.needed() else false;
}

/// What `at.rest` names: from the cache of names as far as it has the
/// path, a name at a time, and from the filesystem for the rest (what it
/// says is kept, unless a change of a name began meanwhile). A link's
/// target is copied into `target` as far as it fits (its whole length in
/// `out.w.target_len`). Links on the way are not followed, and the walk
/// stays in the mount of `at`: for a path whose links were followed
/// already (`walk`).
fn whatAt(at: *const At, target: []u8, out: *Answer) void {
    out.* = .{};
    if (at.rest.len == 1) {
        out.w.kind = .directory; // the filesystem's root
        return;
    }
    // (The hold is the caller's: the walk does not `leave`.)
    var st: Walk = .{};
    st.enter(at.slot, at.stripe, 0);
    out.seen = if (st.seen == Walked.NEVER) null else st.seen;
    const rest = at.rest;
    var start: usize = 1;
    while (st.mode == .cached) {
        const end = nameEnd(rest, start);
        const last = end == rest.len;
        const is_link = st.stepIn(rest[0..end], rest[start..end], if (last) target else target[0..0], last);
        if (last) {
            out.w = st.w;
            return;
        }
        // A link on the way: the filesystem says what the whole path is.
        if (is_link != null) break;
        start = end + 1;
    }
    if (st.mode == .nothing) {
        out.w = .{ .kind = .none };
        return;
    }
    whatIn(at.fs(), rest, &out.w, target);
}

/// What `path` names, for a caller that would otherwise ask whether it is
/// a link, a FIFO, a file and a directory in turn (`syscall.named`): the
/// kind (a mount point, and what leads to one, are directories) and a
/// FIFO's number.
pub const Kind = struct {
    kind: names_core.Kind,
    fifo: u64 = 0,
    /// A mount lies below it: it is a directory if it is nothing else.
    /// Asked only of what the filesystem has as nothing else
    /// (`mountsCount`); false for a file, a directory, a link or a
    /// special file.
    mount_below: bool = false,
    /// A file of a filesystem whose files the kernel makes when one is
    /// opened (`Fs.generated`), and its handle there, which says which.
    generated: bool = false,
    handle: u64 = 0,
};

pub fn kindOf(path: []const u8) Kind {
    const at = resolve(path) orelse return .{ .kind = .none };
    defer at.done();
    var a: Answer = undefined;
    whatAt(&at, &.{}, &a);
    const made = a.w.kind == .file and at.fs().generated;
    return .{ .kind = a.w.kind, .fifo = a.w.fifo, .mount_below = mountsCount(a.w.kind) and mountBelow(path), .generated = made, .handle = if (made) a.w.handle else 0 };
}

/// `kindOf` of the path `walked` is of (`walk`), by what the walk found:
/// nothing is walked again.
pub fn kindOfWalked(path: []const u8, walked: *const Walked) Kind {
    if (walked.instance == 0) return kindOf(path);
    return .{ .kind = walked.kind, .fifo = walked.fifo, .mount_below = mountsCount(walked.kind) and mountBelow(path), .generated = walked.generated, .handle = if (walked.generated) walked.handle else 0 };
}

/// Whether a mount below a name of the kind `k` makes it a directory
/// (`Kind.mount_below`): only where the filesystem has nothing there (or
/// what it cannot say); what it has is what the name is. The table of
/// mounts is not read for every `stat` of a file.
fn mountsCount(k: names_core.Kind) bool {
    return switch (k) {
        .file, .directory, .symlink, .fifo => false,
        else => true,
    };
}

/// Look up the file at `path`. Returns null if there is none (or it is a
/// directory, or nothing is mounted). The node holds the file until it is
/// given to `release`.
pub fn lookup(path: []const u8) ?Node {
    return switch (lookupFile(path, null, null)) {
        .node => |n| n,
        else => null,
    };
}

/// `lookup` of the path `walked` is of (`walk`), by what the walk found.
pub fn lookupWalked(path: []const u8, walked: *const Walked) ?Node {
    return lookupStill(path, walked) catch null;
}

/// `lookupWalked`, and `error.Stale` where the directory the walk found
/// the file in is not the one its path names by the time the file is
/// asked for by the path (`FileFound.stale`): the caller walks again.
pub fn lookupStill(path: []const u8, walked: *const Walked) error{Stale}!?Node {
    return switch (lookupFile(path, null, walked)) {
        .node => |n| n,
        .stale => error.Stale,
        else => null,
    };
}

/// What `statFile` found.
pub const FileFound = union(enum) {
    /// Nothing, or not a file.
    none,
    /// Its metadata, in the caller's `FileMeta`.
    meta,
    /// Its node, to be released.
    node: Node,
    /// Nothing that can be said: the file was asked for by the path, and
    /// the directory the walk found it in is not the one the path names
    /// now (renamed or removed since, another put at its path), so what
    /// the path names is not what the walk was of (`lookupFile`). The
    /// caller walks again.
    stale,
};

/// What `stat` needs of the file at `path`: its metadata by the handle
/// the cache of names kept, from its filesystem with no node made
/// (`Fs.file_meta`), into `out`; else its node, as `lookup` gives it.
/// With `walked` (the path's, from `walk`) nothing is walked: the handle
/// is the one the walk found; without, in one walk.
pub fn statFile(path: []const u8, walked: ?*const Walked, out: *FileMeta) FileFound {
    return lookupFile(path, out, walked);
}

/// The mount the walk of `path` ended in, held, if it is still there; null
/// if it has gone (and for a path that is not in it: not the path walked).
fn atWalked(path: []const u8, walked: *const Walked) ?At {
    if (walked.instance == 0) return null;
    const p = pinAs(&slots[walked.slot], walked.instance) orelse return null;
    if (!within(path, p.mount().path)) {
        p.done();
        return null;
    }
    return At.of(p, path);
}

/// For `lookupFile`: where `path` is, and what it names if `walked` says
/// (then `a` is filled in and `answered` set). A function of its own: its
/// temporaries are not in `lookupFile`'s frame, which is under the
/// filesystem's.
noinline fn heldFor(path: []const u8, walked: ?*const Walked, a: *Answer, answered: *bool) ?At {
    if (walked) |w| if (atWalked(path, w)) |at| {
        a.* = .{ .w = .{ .kind = w.kind, .handle = w.handle, .fifo = w.fifo, .lower = w.lower }, .seen = w.seenAt() };
        answered.* = true;
        return at;
    };
    return resolve(path);
}

/// `lookup`, or with `meta` `statFile`; with `walked`, by what the walk
/// of `path` found, as long as its mount is there. A file asked for by
/// the path after the walk (its handle could not be used: a change of a
/// name began in the mount since) is the walk's only if the directory
/// the walk found it in is still the one the path names once it was
/// asked (`dirStill`); else `.stale`, so that a file of another
/// directory made at the old path is never opened for it.
fn lookupFile(path: []const u8, meta: ?*FileMeta, walked: ?*const Walked) FileFound {
    var a: Answer = undefined;
    var answered = false;
    const at = heldFor(path, walked, &a, &answered) orelse return .none;
    defer at.done();
    // (One place asks the filesystem by the path, and what the answer
    // gives is looked at in `foundBy`: this frame is on the stack under
    // the walk and under the filesystem's lookup, and each way out of it
    // was a node, an optional of one and a `FileFound` in it.)
    var found: FileFound = .none;
    if (names != null) {
        if (!answered) whatAt(&at, &.{}, &a);
        if (foundBy(&at, &a, meta, &found)) return found;
    }
    nodeFound(&at, at.fs().lookup(at.fs().ctx, at.rest), &found);
    if (answered) dirStill(&at, walked.?, &found);
    return found;
}

/// For `lookupFile`, once the file was asked for by the path: `found`
/// made `.stale` (its node let go of) if the directory the walk `w` found
/// it in is not the one the path names now (`dirAt`). Nothing to look at
/// if no change of a name began in the mount since the walk (the path
/// names what it named then), where the walk did not say which directory
/// that was, or where the filesystem cannot be changed by a name.
noinline fn dirStill(at: *const At, w: *const Walked, found: *FileFound) void {
    if (w.dir == 0 or at.fs().root == 0 or at.rest.len == 1) return;
    if (w.seenAt()) |seen| if (at.slot.changing.load(.acquire) == 0 and at.slot.gen.load(.acquire) == seen) return;
    const now = dirAt(at, false) catch 0;
    if (now == w.dir) return;
    switch (found.*) {
        .node => |*n| release(n),
        else => {},
    }
    found.* = .stale;
}

/// For `lookupFile`: what the answer `a` gives without asking the
/// filesystem by the path, into `found`: nothing there, the file's
/// metadata (into `meta`) or its node by its handle. False if the
/// filesystem is to be asked.
fn foundBy(at: *const At, a: *const Answer, meta: ?*FileMeta, found: *FileFound) bool {
    switch (a.w.kind) {
        .file => {},
        .unknown => return false,
        else => return true, // (`found` is `.none`)
    }
    if (a.w.handle == 0 or a.seen == null) return false;
    if (meta) |out| if (at.fs().file_meta) |f| {
        // (As `nodeByHandle`: the handle may be another file's after
        // a change.)
        if (f(at.fs().ctx, a.w.handle, out) and at.slot.changing.load(.acquire) == 0 and at.slot.gen.load(.acquire) == a.seen.?) {
            out.meta.dev = at.dev();
            found.* = .meta;
            return true;
        }
    };
    if (at.fs().node_of == null) return false;
    const node = nodeByHandle(at, a) orelse return false;
    found.* = .{ .node = node };
    return true;
}

/// A node the mount of `at` gave, with the mount's device number.
fn nodeFound(at: *const At, n: ?Node, found: *FileFound) void {
    var node = n orelse return;
    node.dev = at.dev();
    found.* = .{ .node = node };
}

/// The node of the file `a` found, by its handle; null if it is not a file
/// any more, or a change of a name began since the walk did (the handle
/// may be another file's after one).
noinline fn nodeByHandle(at: *const At, a: *const Answer) ?Node {
    // (With no directory: a read-only layer's file is not given so, and
    // is asked for by the path. `fileWalked` gives the walk's.)
    var node = at.fs().node_of.?(at.fs().ctx, a.w.handle, &.{}) orelse return null;
    node.dev = at.dev();
    if (at.slot.changing.load(.acquire) == 0 and at.slot.gen.load(.acquire) == a.seen.?) return node;
    release(&node);
    return null;
}

/// Whether a mount of the caller's table lies below `path` (not at it).
fn mountBelow(path: []const u8) bool {
    var live = tableSlots();
    while (live.next()) |s| {
        if (sees(s, .below, path) != null) return true;
    }
    return false;
}

/// A change of names in the mount of `at` begins: walks keep nothing
/// they find from now until it ends, and what they found before is not
/// kept either. The mount's change count before it (for `endChangeOf`).
fn beginChange(at: *const At) u64 {
    // (A mount of a filesystem that has others is counted in each,
    // `kinBegin`.)
    if (at.slot.changing.fetchAdd(1, .seq_cst) & CLOSED != 0 or hasKin(at.slot)) kinBegin(at.slot);
    return at.slot.gen.fetchAdd(1, .seq_cst);
}

/// The change ends: the entry of `at.rest`, whose name it changed, is
/// removed (and with a directory's, everything below it).
fn endChange(at: *const At) void {
    forget(at, at.rest);
    if (hasKin(at.slot)) kinEnd(at, true);
    _ = at.slot.changing.fetchSub(1, .seq_cst);
}

/// `endChange` of a change by what the walk `w` found (null: by the
/// path), begun when the mount's change count was `gen`: the entry goes
/// by the directory the walk found the name in (`forgetOf`).
fn endChangeOf(at: *const At, w: ?*const Walked, gen: u64) void {
    forgetOf(at, w, gen);
    if (hasKin(at.slot)) kinEnd(at, true);
    _ = at.slot.changing.fetchSub(1, .seq_cst);
}

/// A change begun and given up before the filesystem was asked (what the
/// walk found is not there any more: `error.Stale`): nothing changed, so
/// nothing is removed.
fn abandon(at: *const At) void {
    if (hasKin(at.slot)) kinEnd(at, false);
    _ = at.slot.changing.fetchSub(1, .seq_cst);
}

/// The entry kept for `at.rest`, which a change begun when the mount's
/// change count was `gen` changed, removed: by the directory the walk
/// `w` found the name in, one removal, if that directory's id is still
/// the one walks find (`parentKept`); else by that directory's handle,
/// where the names are kept by it (`forgetIn`); else found by its path
/// (`forget`).
///
/// The change acted in the directory the walk found (`named`), wherever
/// it is by then: where the names of a directory are kept by its handle,
/// the name's entry there goes by it too, whatever moved since the walk,
/// and nothing is looked up for it (a look by the path asks the
/// filesystem for each directory on the way the cache has not kept).
fn forgetOf(at: *const At, w: ?*const Walked, gen: u64) void {
    if (w) |found| if (parentKept(found, gen)) {
        const nc = names.?;
        return nc.remove(nc.ctx, found.parent, lastName(at.rest), at.fs().fold_case);
    };
    if (w) |found| if (forgetIn(at, found.dir)) return;
    forget(at, at.rest);
}

/// `forgetOf` of a second name of a change under way, in the mount and
/// in the other mounts of its filesystem (`kin`).
fn forgetOfAll(at: *const At, w: ?*const Walked, gen: u64) void {
    forgetOf(at, w, gen);
    if (hasKin(at.slot) and names != null and at.rest.len > 1) kinForget(at, kin[slotIndex(at.slot)].load(.seq_cst));
}

/// For `forgetOf`: the entry of the last name of `at.rest` in the
/// directory of handle `dir` gone, where the names of the filesystem's
/// directories are kept by their handles: the one entry the change
/// changed, wherever that directory is now (what its path names now was
/// not changed). False where they are not (the mount's own directory's
/// are found by the path): the caller finds it by the path.
fn forgetIn(at: *const At, dir: u64) bool {
    const nc = names orelse return true;
    const fs = at.fs();
    if (dir == 0 or dir == fs.root or !fs.dirs_last or fs.uncached) return false;
    const id = dirIdOf(at.slot.instance.load(.monotonic), dir);
    if (id == 0) return false;
    nc.remove(nc.ctx, id, lastName(at.rest), fs.fold_case);
    return true;
}

/// The last name of `rest` (a path with at least one name).
fn lastName(rest: []const u8) []const u8 {
    const cut = std.mem.lastIndexOfScalar(u8, rest, '/') orelse return rest;
    return rest[cut + 1 ..];
}

/// `names_core.Interface.dropped` now; null without a cache that counts.
fn droppedNow() ?u64 {
    const nc = names orelse return null;
    const f = nc.dropped orelse return null;
    return f(nc.ctx);
}

/// Whether the directory the walk `w` found its last name in
/// (`Walked.parent`) is still the entry walks find by its names, so that
/// the name's entry can be found and removed by it: no change of a name
/// began in the mount between the walk and `gen` (the change count
/// before the caller's own change, or now), and no directory's entry went
/// other than by a change (`names_core.Interface.dropped`). With a change
/// of the caller's own begun, nothing can be kept in the mount until it
/// ends, so what is true at its beginning stays true.
fn parentKept(w: *const Walked, gen: u64) bool {
    const seen = w.seenAt() orelse return false;
    return gen == seen and parentFound(w);
}

/// Whether the entry of the directory the walk `w` found its last name in
/// is still the cache's (not evicted or replaced since: the names below
/// it are found by its id), so that the name can be looked for in it.
/// It may have been taken out by a change since (a rename of a directory
/// above), which only `parentKept` says.
fn parentFound(w: *const Walked) bool {
    if (w.parent == 0) return false;
    const now = droppedNow() orelse return false;
    return now == w.dropped;
}

/// How often a call by a walk's answer was refused (`error.Stale`), and
/// how often a system call refused so was made by the path at last
/// (`noteByPath`): what tells that what a walk found is rarely changed
/// before the call acts on it. Read by tests.
pub var stale_count: std.atomic.Value(u64) = .init(0);
pub var by_path_count: std.atomic.Value(u64) = .init(0);

fn stale() error{Stale} {
    _ = stale_count.fetchAdd(1, .monotonic);
    return error.Stale;
}

/// What a filesystem said of a change, its refusals (`error.Stale`: the
/// name was not what its caller found) counted with the VFS's own.
fn refused(e: ChangeError) ChangeError {
    return if (e == error.Stale) stale() else e;
}

/// A system call refused (`error.Stale`) as many times as it tries is
/// made by the path, as before it had a walk's answer: counted.
pub fn noteByPath() void {
    _ = by_path_count.fetchAdd(1, .monotonic);
}

/// What can go wrong with a call by a walk's answer: `Error`, or
/// `Stale`: the path names something else now than the walk found (a
/// change of that name came between), and the caller walks it again and
/// looks again (Linux's `ESTALE` and `LOOKUP_REVAL` within the kernel).
pub const ChangeError = Error || error{Stale};

/// A call by the path alone, which is never `Stale`.
fn byPath(r: ChangeError!void) Error!void {
    r catch |e| switch (e) {
        error.Stale => unreachable,
        else => |other| return other,
    };
}

/// The mount the walk of `path` ended in, held, found again by its id;
/// or, without a walk's answer (`walked` null) or if that mount has gone
/// (then `walked` is made null), the mount `path` is in now (`resolve`).
fn atFor(path: []const u8, walked: *?*const Walked) ?At {
    if (walked.*) |w| if (atWalked(path, w)) |at| return at;
    walked.* = null;
    return resolve(path);
}

/// `stillFound`, and true without a walk's answer.
fn stillFoundBy(at: *const At, w: ?*const Walked, gen: u64) bool {
    const found = w orelse return true;
    return stillFound(at, found, gen);
}

/// Whether the last name of `at.rest` names what the walk `w` found: the
/// same kind, handle and FIFO number. The mount's change count was `gen`
/// (before the caller's own change, if it began one, which keeps anything
/// from being kept meanwhile). Nothing is looked at if no change of a name
/// began in the mount since the walk (`parentKept`); else the entry of the
/// name in the directory the walk found it in, if the cache has it, and
/// the filesystem (by `rest`) if not. Only a change of that name makes it
/// false: changes of other names in the mount do not.
///
/// What it does not see, while the filesystem is given `rest` (until the
/// filesystem is given the directory): a directory above the name
/// renamed between the walk and the filesystem's own walk of `rest` (the
/// name's entry moved with it, and says the same), and a change of the
/// name already in progress when the caller's began (its entry is
/// removed when it ends).
noinline fn stillFound(at: *const At, w: *const Walked, gen: u64) bool {
    const nc = names orelse return true;
    if (w.kind == .unknown or parentKept(w, gen)) return true;
    var now: What = .{};
    if (parentFound(w)) {
        if (nc.find(nc.ctx, w.parent, lastName(at.rest), at.fs().fold_case, &.{})) |info| {
            now = .{ .kind = info.kind, .handle = info.handle, .fifo = info.fifo };
        }
    }
    if (now.kind == .unknown) {
        if (at.rest.len == 1) return w.kind == .directory;
        whatIn(at.fs(), at.rest, &now, &.{});
    }
    return now.kind == w.kind and now.handle == w.handle and now.fifo == w.fifo;
}

/// The entry kept for `rest` (a path in the filesystem of `at`), if the
/// cache has it: found by the names before it, as a walk finds it; if
/// one of them is not kept, neither is it.
fn forget(at: *const At, rest: []const u8) void {
    const nc = names orelse return;
    if (rest.len <= 1) return;
    var parent = at.slot.instance.load(.monotonic);
    var start: usize = 1;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, rest, start, '/') orelse rest.len;
        const name = rest[start..end];
        if (end == rest.len) return nc.remove(nc.ctx, parent, name, at.fs().fold_case);
        if (nc.find(nc.ctx, parent, name, at.fs().fold_case, &.{})) |info| {
            if (info.kind != .directory) return;
            parent = info.id;
        } else {
            // A directory on the way that is not kept: the names below
            // it are still found if its id is made of its handle (by a
            // walk that looks it up again, and from one held), so its
            // filesystem is asked for it. Else nothing finds them.
            parent = idAsked(at, rest[0..end]);
            if (parent == 0) return;
        }
        start = end + 1;
    }
}

/// For `forget`: the id the names in the directory `dir` (a path in the
/// filesystem of `at`) are kept under, where it is made of the
/// directory's handle (`dirId`), asked of the filesystem; 0 if it is not
/// (or `dir` is no directory).
noinline fn idAsked(at: *const At, dir: []const u8) u64 {
    if (!at.fs().dirs_last) return 0;
    var w: What = .{};
    whatIn(at.fs(), dir, &w, &.{});
    if (w.kind != .directory) return 0;
    return dirId(at.slot, at.slot.instance.load(.monotonic), w.handle);
}

/// Let go of a node from `lookup` or `create`.
pub fn release(node: *const Node) void {
    if (node.ops.release) |f| f(node);
}

/// A second holder of the file behind `node`, to be released as well.
pub fn retain(node: *const Node) void {
    if (node.ops.retain) |f| f(node);
}

/// Whether the file can go away while it is in use (and so is counted).
pub fn isCounted(node: *const Node) bool {
    return node.ops.release != null;
}

/// The size of the file now.
pub fn sizeOf(node: *const Node) u64 {
    return if (node.ops.size) |f| f(node) else node.size;
}

/// Whether the node's filesystem can write it.
pub fn isWritable(node: *const Node) bool {
    return node.ops.write != null;
}

/// Write `data` to the file at `offset`: see `Ops.write`.
pub fn write(node: *const Node, offset: u64, data: []const u8) Error!usize {
    const f = node.ops.write orelse return error.ReadOnly;
    return f(node, offset, data);
}

/// `fsync` and `fdatasync` of a file: see `Ops.sync`.
pub fn sync(node: *const Node, data_only: bool) Error!void {
    const f = node.ops.sync orelse return;
    return f(node, data_only);
}

/// Make the file exactly `size` bytes.
pub fn truncate(node: *const Node, size: u64) Error!void {
    const f = node.ops.truncate orelse return error.ReadOnly;
    return f(node, size);
}

/// Whether `path` is a mount point or has one below it: such a directory
/// stays where and what it is.
fn holdsMount(path: []const u8) bool {
    // (But one no table holds any more, kept until its binds go.)
    var live: LiveSlots = .{ .left = points.live() & ~gone_slots.load(.acquire) };
    while (live.next()) |s| {
        if (sees(s, .at_or_below, path) != null) return true;
    }
    return false;
}

/// Whether a filesystem is mounted at `path` itself, in the caller's
/// table.
pub fn isMountPoint(path: []const u8) bool {
    var live = tableSlots();
    while (live.next()) |s| {
        if (sees(s, .at, path) != null) return true;
    }
    return false;
}

/// Whether the filesystem `path` belongs to can be changed, through the
/// mount it is in (`MountFlags.read_only`).
pub fn isWritablePath(path: []const u8) bool {
    const at = resolve(path) orelse return false;
    defer at.done();
    return writableAt(&at) and mayChange(path);
}

/// Make an empty file at `path`; `error.Exists` if anything is there.
/// The node is to be released like one from `lookup`.
pub fn create(path: []const u8) Error!Node {
    return createWalked(path, null) catch |e| switch (e) {
        error.Stale => unreachable,
        else => |other| other,
    };
}

/// `create` where the walk of `path` found nothing, as `symlinkWalked`.
pub fn createWalked(path: []const u8, walked: ?*const Walked) ChangeError!Node {
    var as_given = false;
    var node: Node = undefined;
    try settle(createOnce, .{ path, walked, null, &as_given, &node }, walked == null);
    return node;
}

/// The mode and owner a new file is made with (`createAs`).
pub const Made = struct {
    /// Permission bits, the creator's umask taken off.
    mode: u16,
    uid: u32,
    gid: u32,
};

/// `createWalked` of a file made with mode and owner `as`: in one change
/// where the filesystem can (`create_as`); else made, then given them
/// through its node (an owner of 0:0 is what every filesystem here gives
/// a new file). Never applied to a file that was there already
/// (`error.Exists`). `error.Stale` as `createWalked`.
pub fn createAs(path: []const u8, walked: ?*const Walked, as: Made) ChangeError!Node {
    var node: Node = undefined;
    try createAsInto(path, walked, &as, &node);
    return node;
}

/// `createAs`, the new file's node into `out`: the node is written once,
/// where it is kept, and is in no frame on the way that is on the stack
/// while the filesystem makes the file (`open` with `O_CREAT`).
pub fn createAsInto(path: []const u8, walked: ?*const Walked, as: *const Made, out: *Node) ChangeError!void {
    var as_given = false;
    try settle(createOnce, .{ path, walked, as, &as_given, out }, walked == null);
    if (!as_given) madeAs(out, as);
}

/// For `createAs`: the new file `node` given its mode and owner after it
/// was made, both through the node, as `fchmod` and `fchown` give them:
/// no path is walked a second time, and the change is a file's, so what
/// is kept of directories' bits stays right (`dirattrs.zig`; by its path
/// it would count as one that may be a directory's, `attrsChange`). A
/// frame of its own, not on the stack while the file is made.
noinline fn madeAs(node: *const Node, as: *const Made) void {
    setNodeMode(node, as.mode) catch {};
    if (as.uid != 0 or as.gid != 0) setNodeOwner(node, as.uid, as.gid, false) catch {};
}

/// One try of `createWalked` or `createAs`: with `as`, and the
/// filesystem's `create_as`, the file is made with them
/// (`as_given.*` true).
fn createOnce(path: []const u8, walked: ?*const Walked, as: ?*const Made, as_given: *bool, out: *Node) ChangeError!void {
    var w = walked;
    const at = atFor(path, &w) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().create orelse return error.ReadOnly;
    if (at.rest.len == 1) return error.Exists; // a mount point is a directory
    const gen = beginChange(&at);
    var made: ?u64 = null;
    defer endChangeMade(&at, w, gen, made);
    var n: Name = undefined;
    try namedNew(&at, w, &n);
    const with = if (as != null) at.fs().create_as else null;
    out.* = if (with) |g| try g(at.fs().ctx, &n, as.?) else try f(at.fs().ctx, &n);
    as_given.* = with != null;
    out.dev = at.dev();
    if (at.fs().ino_handles and out.ino != 0) made = out.ino;
}

/// `endChangeOf` of a `create`, which made the file of handle `made`
/// (null: none, or not known): the name kept in the cache of names as
/// that file at once, in place of its entry (a negative one, where a walk
/// found nothing), where nothing else can have changed it. That is so if
/// the walk found the directory in the cache and no change of a name
/// began in the mount between the walk and this one (`parentKept`: none
/// was in progress either, or the walk would have kept nothing), and
/// none has begun since this one did (the cache's `insert` looks, under
/// its lock, that the change count is still this one's). Else the entry
/// goes, as for any change.
fn endChangeMade(at: *const At, w: ?*const Walked, gen: u64, made: ?u64) void {
    if (made) |handle| if (w) |found| if (parentKept(found, gen)) {
        const nc = names.?;
        const kept: names_core.Found = .{ .kind = .file, .handle = handle };
        if (nc.insert(nc.ctx, found.parent, lastName(at.rest), at.fs().fold_case, &kept, &at.slot.gen, gen + 1) != null) {
            if (hasKin(at.slot)) kinEnd(at, true);
            _ = at.slot.changing.fetchSub(1, .seq_cst);
            return;
        }
    };
    endChangeOf(at, w, gen);
}

/// Make the directory `path` with its mode `mode` and owner and group
/// `uid` and `gid`, in the filesystem it falls in.
pub fn mkdir(path: []const u8) Error!void {
    return byPath(mkdirWalked(path, null, 0o755, 0, 0));
}

/// `mkdir` where the walk of `path` found nothing, as `symlinkWalked`:
/// the directory is made with its mode and owner and group, in the same
/// change.
pub fn mkdirWalked(path: []const u8, walked: ?*const Walked, mode: u16, uid: u32, gid: u32) ChangeError!void {
    return settle(mkdirOnce, .{ path, walked, mode, uid, gid }, walked == null);
}

fn mkdirOnce(path: []const u8, walked: ?*const Walked, mode: u16, uid: u32, gid: u32) ChangeError!void {
    var w = walked;
    const at = atFor(path, &w) orelse return error.NotFound;
    defer at.done();
    const is_dir = if (w != null and w.?.kind != .unknown) kindBy(path, w) == .directory else isDirectory(path);
    if (at.rest.len == 1 or is_dir) return error.Exists;
    const f = at.fs().mkdir orelse return error.ReadOnly;
    const gen = beginChange(&at);
    defer endChangeOf(&at, w, gen);
    var n: Name = undefined;
    try namedNew(&at, w, &n);
    return f(at.fs().ctx, &n, mode, uid, gid);
}

/// Remove the file at `path`.
pub fn unlink(path: []const u8) Error!void {
    return byPath(unlinkWalked(path, null));
}

/// `unlink` of what the walk of `path` found (`walked`; null: by the
/// path): in its mount, and refused (`error.Stale`) if the name names
/// something else once the change has begun (`stillFound`). Its entry in
/// the cache of names goes by the directory the walk found it in.
pub fn unlinkWalked(path: []const u8, walked: ?*const Walked) ChangeError!void {
    return settle(unlinkOnce, .{ path, walked }, walked == null);
}

fn unlinkOnce(path: []const u8, walked: ?*const Walked) ChangeError!void {
    var w = walked;
    const at = atFor(path, &w) orelse return error.NotFound;
    defer at.done();
    if (w == null and walked != null) return stale();
    if (holdsMount(path)) return error.IsDirectory;
    const f = at.fs().unlink orelse return switch (kindBy(path, w)) {
        .file, .symlink => error.ReadOnly,
        .directory => error.IsDirectory,
        else => error.NotFound,
    };
    const gen = beginChange(&at);
    var n: Name = undefined;
    namedStill(&at, w, gen, &n) catch |e| {
        abandon(&at);
        return e;
    };
    defer endChangeOf(&at, w, gen);
    return f(at.fs().ctx, &n) catch |e| refused(e);
}

/// Remove the empty directory at `path`.
pub fn rmdir(path: []const u8) Error!void {
    return byPath(rmdirWalked(path, null));
}

/// `rmdir` of what the walk of `path` found, as `unlinkWalked`.
pub fn rmdirWalked(path: []const u8, walked: ?*const Walked) ChangeError!void {
    return settle(rmdirOnce, .{ path, walked }, walked == null);
}

fn rmdirOnce(path: []const u8, walked: ?*const Walked) ChangeError!void {
    var w = walked;
    const at = atFor(path, &w) orelse return error.NotFound;
    defer at.done();
    if (w == null and walked != null) return stale();
    if (holdsMount(path)) return error.Busy;
    const f = at.fs().rmdir orelse return switch (kindBy(path, w)) {
        .directory => error.ReadOnly,
        .file => error.NotDirectory,
        else => error.NotFound,
    };
    // Announced before the filesystem is asked, until the held
    // directories know (`dirs.zig`): nobody asks a filesystem by the
    // path of one meanwhile.
    dirs.moveBegin();
    defer dirs.moveEnd();
    // Its objects in the tree of held directories, held through whichever
    // mount, are found by its handle.
    const key = treeKey(&at, w);
    const gen = beginChange(&at);
    var n: Name = undefined;
    namedStill(&at, w, gen, &n) catch |e| {
        abandon(&at);
        return e;
    };
    defer endChangeOf(&at, w, gen);
    const fold = at.fs().fold_case;
    // What `stat` says of it now is kept by whoever holds it.
    if (last_stat) |note| dirs.noteLast(path, fold, key, note);
    f(at.fs().ctx, &n) catch |e| return refused(e);
    // A descriptor of it, and a working directory there, are of a
    // directory that is no more.
    dirs.removedAs(path, fold);
    if (key) |k| dirs.removedNode(k);
}

/// What `stat` says of the directory at a path, in the form its holders
/// keep it in (`dirs.Dir.last`): asked just before a held directory is
/// removed. Set by the system call layer, whose record it is; null: not
/// kept.
pub var last_stat: ?*const fn (path: []const u8, out: *[dirs.LAST]u8) bool = null;

/// Give what is at `old` the name `new`, within one filesystem.
pub fn rename(old: []const u8, new: []const u8) Error!void {
    return byPath(renameWalked(old, null, new, null));
}

/// `rename` by what the walks of `old` and `new` found, as
/// `unlinkWalked`: `error.Stale` if either names something else once the
/// change has begun.
pub fn renameWalked(old: []const u8, old_walked: ?*const Walked, new: []const u8, new_walked: ?*const Walked) ChangeError!void {
    return settle(renameOnce, .{ old, old_walked, new, new_walked }, old_walked == null and new_walked == null);
}

fn renameOnce(old: []const u8, old_walked: ?*const Walked, new: []const u8, new_walked: ?*const Walked) ChangeError!void {
    var ow = old_walked;
    var nw = new_walked;
    const from = atFor(old, &ow) orelse return error.NotFound;
    defer from.done();
    const to = atFor(new, &nw) orelse return error.NotFound;
    defer to.done();
    if (ow == null and old_walked != null or nw == null and new_walked != null) return stale();
    if (holdsMount(old) or holdsMount(new)) return error.Busy;
    if (from.fs().ctx != to.fs().ctx or from.skipped() != to.skipped()) return error.CrossDevice;
    const f = from.fs().rename orelse return switch (kindBy(old, ow)) {
        .file, .directory, .symlink => error.ReadOnly,
        else => error.NotFound,
    };
    const two = to.slot != from.slot;
    // What may be a directory: its move is announced before the
    // filesystem is asked, until the directories held at it and below it
    // know (`dirs.zig`). Nothing is held at or below a file.
    const dir = ow == null or ow.?.kind == .directory or ow.?.kind == .unknown;
    // A directory moved below itself, in one mount: refused before the
    // filesystem is asked, as Linux's (`EINVAL`). A filesystem given a
    // directory by its handle may not know where that is (one laid over
    // others).
    if (!two and dir and belowItself(old, new) and kindBy(old, ow) == .directory) return error.Invalid;
    if (dir) dirs.moveBegin();
    defer if (dir) dirs.moveEnd();
    // Its objects in the tree of held directories, held through whichever
    // mount, are found by its handle, and put where `new` is.
    var tree: TreeMove = .{};
    defer tree.deinit();
    if (dir) tree.prepare(&from, ow, &to, nw);
    const gen = beginChange(&from);
    const gen_to = if (two) beginChange(&to) else gen;
    var pair: [2]Name = undefined;
    twoNamed(&from, ow, gen, &to, nw, gen_to, &pair) catch |e| {
        abandon(&from);
        if (two) abandon(&to);
        return e;
    };
    defer endChangeOf(&from, ow, gen);
    defer if (two) endChangeOf(&to, nw, gen_to) else forgetOfAll(&to, nw, gen_to);
    const fold = from.fs().fold_case;
    // (An empty directory at `new` goes: what `stat` says of it is kept
    // by whoever holds it.)
    if (dir) if (last_stat) |note| dirs.noteLast(new, fold, tree.overKey(), note);
    f(from.fs().ctx, &pair[0], &pair[1]) catch |e| return refused(e);
    // The directories held at `old` and below it are at `new` from now.
    if (dir) dirs.movedAs(old, new, fold);
    tree.tell(lastName(new));
}

/// The key in the tree of held directories (`dirs.Key`) of the directory
/// at `at`, which the walk `w` found (null: asked here), for a change of
/// it; null if the tree has nothing of its filesystem, whose handles of
/// directories do not last, or if it is no directory with a handle.
/// Asked with the move announced (`dirs.moveBegin`), before the change.
fn treeKey(at: *const At, w: ?*const Walked) ?dirs.Key {
    if (!dirs.anyNodes()) return null;
    const fs = at.fs();
    if (!fs.dirs_last or fs.root == 0) return null;
    const h = handleOfDir(at, w);
    return if (h == 0) null else .{ .ident = identOf(fs), .handle = h };
}

/// The handle of the directory at `at`, as the walk `w` found it or as
/// asked here; 0 for what is no directory, or has no handle.
fn handleOfDir(at: *const At, w: ?*const Walked) u64 {
    if (w) |found| switch (found.kind) {
        .directory => if (found.handle != 0) return found.handle,
        .unknown => {},
        else => return 0,
    };
    var a: Answer = undefined;
    whatAt(at, &.{}, &a);
    return if (a.w.kind == .directory) a.w.handle else 0;
}

/// How many handles the way to the directory `rest` has (`chainAt`).
fn wayLen(rest: []const u8) usize {
    return if (rest.len == 1) 1 else std.mem.count(u8, rest, "/") + 1;
}

/// What a `rename` of a directory tells the tree of held directories
/// (`dirs.movedNode`), found before the change: the handle of what is
/// moved and of what it replaces, and the way to the directory it is
/// moved into, in the mount the new name is in. Nothing if the tree has
/// neither.
const TreeMove = struct {
    moved: u64 = 0,
    over: u64 = 0,
    chain: dirs.Chain = .{ .ident = 0, .base = "/", .root = 0, .names = "/", .handles = &.{} },
    handles: []u64 = &.{},

    fn prepare(t: *TreeMove, from: *const At, ow: ?*const Walked, to: *const At, nw: ?*const Walked) void {
        const old = treeKey(from, ow) orelse return;
        const new_handle = handleOfDir(to, nw);
        if (!dirs.hasNode(old) and !dirs.hasNode(.{ .ident = old.ident, .handle = new_handle })) return;
        t.moved = old.handle;
        t.over = new_handle;
        const cut = std.mem.lastIndexOfScalar(u8, to.rest, '/') orelse return;
        const rest = if (cut == 0) "/" else to.rest[0..cut];
        const fs = to.fs();
        t.chain = .{ .ident = old.ident, .base = to.slot.mount.path, .root = fs.root, .names = rest, .handles = &.{} };
        const gpa = dirs.allocator() orelse return;
        t.handles = gpa.alloc(u64, wayLen(rest)) catch return;
        const where: At = .{ .slot = to.slot, .stripe = to.stripe, .rest = rest };
        // (A way not found leaves the chain empty: what is moved is lost
        // to the tree, and its objects say they are gone.)
        if (chainAt(&where, t.handles)) t.chain.handles = t.handles;
    }

    /// The key of what is replaced, for `dirs.noteLast`.
    fn overKey(t: *const TreeMove) ?dirs.Key {
        return if (t.over == 0) null else .{ .ident = t.chain.ident, .handle = t.over };
    }

    /// Told, once the filesystem made the change, under the new `name`.
    fn tell(t: *const TreeMove, name: []const u8) void {
        if (t.moved == 0 and t.over == 0) return;
        dirs.movedNode(t.moved, &t.chain, name, t.over);
    }

    fn deinit(t: *TreeMove) void {
        if (t.handles.len != 0) if (dirs.allocator()) |gpa| gpa.free(t.handles);
    }
};

/// What `path` names, as a change by the walk `w` checks it before it
/// asks its filesystem: what the walk found, if it could say; else asked
/// (by the path: `lookupExists`, `isLink`, `isDirectory`, as these calls
/// asked before there was a walk's answer). Only for the choice of an
/// error and for `mkdir`'s `error.Exists`: a mount point, and what leads
/// to one, are directories.
/// Whether `new` is a path below `old` (both walked: absolute, no links).
fn belowItself(old: []const u8, new: []const u8) bool {
    if (old.len == 1) return new.len > 1;
    return new.len > old.len and std.mem.startsWith(u8, new, old) and new[old.len] == '/';
}

fn kindBy(path: []const u8, w: ?*const Walked) names_core.Kind {
    if (w) |found| if (found.kind != .unknown) {
        if (found.kind == .none and mountBelow(path)) return .directory;
        return found.kind;
    };
    if (lookupExists(path)) return .file;
    if (isLink(path)) return .symlink;
    if (isDirectory(path)) return .directory;
    return .none;
}

fn lookupExists(path: []const u8) bool {
    const node = lookup(path) orelse return false;
    release(&node);
    return true;
}

/// Whether `path` is a directory: a mount point, something a mount point
/// is below, or what its filesystem says is one.
pub fn isDirectory(path: []const u8) bool {
    const at = resolve(path) orelse return false;
    defer at.done();
    if (at.rest.len == 1) return true; // the root of a filesystem
    if (mountBelow(path)) return true;
    if (names == null) {
        const is_dir = at.fs().is_dir orelse return false;
        return is_dir(at.fs().ctx, at.rest);
    }
    var a: Answer = undefined;
    whatAt(&at, &.{}, &a);
    return a.w.kind == .directory;
}

/// The name mount `m` (pinned) puts into the directory `dir`: the part of
/// its path right after `dir`, whether the mount point is that or lies
/// further down. Null if it is not below `dir`.
fn mountNameIn(m: *const Mount, dir: []const u8) ?[]const u8 {
    if (m.path.len <= dir.len or !within(m.path, dir)) return null;
    const rest = m.path[(if (dir.len == 1) 1 else dir.len + 1)..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
}

/// Set in a listing's cookie once the filesystem's own entries are done
/// and the mount points directly in the directory follow.
const MOUNTS_PHASE: u64 = 1 << 63;

/// The next entry of the directory `dir`: see `Fs.next`. After the
/// filesystem's own entries come the directories that mounts put into
/// `dir` (a mount point, or the way to one) and that the filesystem does
/// not have itself. Start with `cookie` 0.
pub fn next(dir: []const u8, cookie: *u64, name_buf: []u8) ?DirEntry {
    const at = resolve(dir) orelse return null;
    defer at.done();
    if (cookie.* & MOUNTS_PHASE == 0) {
        if (at.fs().next) |next_fn| {
            if (next_fn(at.fs().ctx, at.rest, cookie, name_buf)) |entry| return entry;
        }
        cookie.* = MOUNTS_PHASE;
    }
    return nextMount(&at, dir, cookie, name_buf);
}

/// The entries of the directory `dir` that `next` gives, from `cookie`
/// on, handed to `to` until it takes no more (`List`): the directory
/// found once, and its filesystem asked for a batch (`listIn`). `cookie`
/// is moved past the last entry taken.
pub fn list(dir: []const u8, cookie: *u64, to: *List) void {
    const at = resolve(dir) orelse return;
    defer at.done();
    if (cookie.* & MOUNTS_PHASE == 0) {
        listIn(at.fs(), at.rest, cookie, to);
        if (to.full) return;
        cookie.* = MOUNTS_PHASE;
    }
    listMounts(&at, dir, cookie, to);
}

/// `list` once the filesystem's own entries are done: the mount points
/// (`nextMount`).
noinline fn listMounts(at: *const At, dir: []const u8, cookie: *u64, to: *List) void {
    var c = cookie.*;
    while (nextMount(at, dir, &c, to.name_buf)) |e| {
        if (!to.put(&e, c)) return;
        cookie.* = c;
    }
    cookie.* = c;
}

/// `next` once the filesystem's own entries are done: the mount points.
/// A function of its own, so that its frame is not under the
/// filesystem's (which can be deep: one on a disk reads it).
noinline fn nextMount(at: *const At, dir: []const u8, cookie: *u64, name_buf: []u8) ?DirEntry {
    var index: usize = @intCast(cookie.* & ~MOUNTS_PHASE);
    // The mounts of the caller's table only: another view's are not seen.
    const mine = tableSlots().left;
    while (index < slots.len) : (index += 1) {
        const s = &slots[index];
        if (mine >> @intCast(index) & 1 == 0) continue; // not its line, or not its table
        const held = pin(s) orelse continue;
        defer held.done();
        const m = held.mount();
        const name = mountNameIn(m, dir) orelse continue;
        if (name.len > name_buf.len) continue;
        // Once only: not if a mount earlier in the table gives the same
        // name, nor if the filesystem has listed a directory of that name.
        var seen = false;
        for (slots[0..index], 0..) |*e, k| {
            if (mine >> @intCast(k) & 1 == 0) continue;
            const other = pin(e) orelse continue;
            defer other.done();
            if (mountNameIn(other.mount(), dir)) |n| seen = seen or std.mem.eql(u8, n, name);
        }
        if (seen) continue;
        if (at.fs().is_dir) |is_dir| {
            const end = @intFromPtr(name.ptr) + name.len - @intFromPtr(m.path.ptr);
            if (is_dir(at.fs().ctx, m.path[at.skipped()..end])) continue;
        }
        @memcpy(name_buf[0..name.len], name);
        cookie.* = MOUNTS_PHASE | (index + 1);
        return .{ .name = name_buf[0..name.len], .kind = .directory };
    }
    cookie.* = MOUNTS_PHASE | slots.len;
    return null;
}

/// What the symbolic link at `path` (normalized; links before its last
/// part already followed) points to, or null if it is not one.
pub fn readLink(path: []const u8, buf: []u8) ?usize {
    const at = resolve(path) orelse return null;
    defer at.done();
    if (at.rest.len == 1) return null; // a mount point is a directory
    if (names == null or at.fs().what == null and at.fs().readlink == null) {
        const f = at.fs().readlink orelse return null;
        return f(at.fs().ctx, at.rest, buf);
    }
    // With no room for the target, still room for a byte: the cache may
    // keep a link without its target (a walk that did not follow it put
    // it so), and its length is known only with the target
    // (`Walk.kept`): asked of the filesystem then.
    var one: [1]u8 = undefined;
    var a: Answer = undefined;
    whatAt(&at, if (buf.len == 0) &one else buf, &a);
    return if (a.w.kind == .symlink) a.w.target_len else null;
}

/// `readLink` of the link the walk of `path` found (`walked`): its target
/// from its entry in the directory the walk found it in, if the cache
/// keeps it there and that directory is still the one walks find; else
/// from the filesystem, by the path in the mount the walk ended in.
/// Nothing is walked again.
pub fn readLinkWalked(path: []const u8, walked: ?*const Walked, buf: []u8) ?usize {
    const found = walked orelse return readLink(path, buf);
    var w = walked;
    const at = atFor(path, &w) orelse return null;
    defer at.done();
    if (at.rest.len == 1) return null; // a mount point is a directory
    if (w != null and parentFound(found)) {
        const nc = names.?;
        if (nc.find(nc.ctx, found.parent, lastName(at.rest), at.fs().fold_case, buf)) |info| {
            if (info.kind != .symlink) return null;
            if (info.target_len) |n| return n;
        }
    }
    const n = (if (w != null) linkOfFound(&at, found, buf) else null) orelse linkTarget(&at, buf) orelse return null;
    if (w != null) keepTarget(&at, found, buf[0..@min(n, buf.len)], n);
    return n;
}

/// The target of the link the walk `w` found, asked of its filesystem by
/// the link's handle (`Fs.link_of`), with no walk of its path; null if
/// the filesystem cannot say so, or the handle may be another's by now
/// (a filesystem whose handles are used again, and a change of a name
/// since the walk).
noinline fn linkOfFound(at: *const At, w: *const Walked, buf: []u8) ?usize {
    const f = at.fs().link_of orelse return null;
    if (w.kind != .symlink or w.handle == 0) return null;
    const n = f(at.fs().ctx, w.handle, buf) orelse return null;
    if (at.fs().root != 0) return n;
    const seen = w.seenAt() orelse return null;
    return if (at.slot.changing.load(.acquire) == 0 and at.slot.gen.load(.acquire) == seen) n else null;
}

/// The link `at.rest`, which the walk `w` found, kept in the cache with its
/// target (`target`, of the whole length `len`), as a walk that follows it
/// keeps it: by the directory the walk found it in, and only if no change
/// of a name began in the mount since the walk (`names_core` `insert`).
noinline fn keepTarget(at: *const At, w: *const Walked, target: []const u8, len: usize) void {
    const seen = w.seenAt() orelse return;
    if (!parentFound(w) or target.len != len) return;
    const nc = names.?;
    const found: names_core.Found = .{ .kind = .symlink, .handle = w.handle, .fifo = w.fifo, .lower = w.lower, .target = target };
    _ = nc.insert(nc.ctx, w.parent, lastName(at.rest), at.fs().fold_case, &found, &at.slot.gen, seen);
}

/// The target of the link `at.rest`, asked of its filesystem; null if it
/// is no link.
noinline fn linkTarget(at: *const At, buf: []u8) ?usize {
    const fs = at.fs();
    if (fs.what) |f| {
        var w: What = .{};
        f(fs.ctx, at.rest, &w, buf);
        return if (w.kind == .symlink) w.target_len else null;
    }
    const f = fs.readlink orelse return null;
    return f(fs.ctx, at.rest, buf);
}

/// Whether `path` is a symbolic link.
pub fn isLink(path: []const u8) bool {
    return readLink(path, &.{}) != null;
}

/// Most links one path may go through, as on Linux (`ELOOP` beyond).
pub const MAX_LINKS = 40;

/// Follow the symbolic links in the normalized path `path`, in every part
/// of it, the last too unless `follow_last` is false. The result, also
/// normalized, is in `out`; `scratch` is space of the same size to work
/// in. A link's target is taken relative to the directory the link is
/// in, unless it is absolute.
///
/// Paths are made plain before links are followed (`normalize`), so ".."
/// after a link goes back to where the link is, not up from where it
/// points: Linux does the latter. Programs rarely notice.
///
/// `error.Loop` after `MAX_LINKS` links, `error.NameTooLong` if the result
/// does not fit.
pub fn followLinks(out: []u8, scratch: []u8, path: []const u8, follow_last: bool) (Error || error{Loop})![]const u8 {
    return followLinksChecked(out, scratch, path, follow_last, null);
}

/// What a path walk may go through: `allows(ctx, path)` for each part's
/// path as it is reached, and the path it comes to (a process's view,
/// `view.zig`); `error.NotFound` for one it may not.
pub const Allowed = struct {
    ctx: *const anyopaque,
    allows: *const fn (ctx: *const anyopaque, path: []const u8) bool,
    /// The directory the view shows as `/` (the path it is; `chroot`,
    /// `pivot_root`): the path given is from it, made the path it is
    /// before each pass of the walk, and a link's target is read from
    /// it. Empty: the tree's own. `allows` is asked of the paths they are.
    root: []const u8 = "",
};

/// `followLinks`, asking `allowed` (if given) about every part of the path
/// before it looks at it, the parts a link leads to included.
pub fn followLinksChecked(out: []u8, scratch: []u8, path: []const u8, follow_last: bool, allowed: ?Allowed) (Error || error{Loop})![]const u8 {
    return walk(out, scratch, path, follow_last, allowed, null, false, null);
}

/// What a walk found the path it came to to be (`walk`), for the calls
/// that come next in the same system call (`kindOfWalked`, `statFile`,
/// `lookupWalked`, and the changes by it: `unlinkWalked` and the rest),
/// which then walk nothing. It is what the walk saw: to be used at once,
/// before the caller changes a name itself. It holds nothing: the mount
/// is found again by its id, and if it has gone, the path is walked (or,
/// for a change, the call is `error.Stale`).
pub const Walked = struct {
    /// The id of the mount the path is in; 0: none, nothing is known.
    instance: u64 = 0,
    /// The mount's place in the table.
    slot: u8 = 0,
    /// What the path names (`What`).
    kind: names_core.Kind = .unknown,
    handle: u64 = 0,
    fifo: u64 = 0,
    /// As `What.lower`.
    lower: bool = false,
    /// A file the kernel makes when it is opened (`Fs.generated`), which
    /// `handle` says.
    generated: bool = false,
    /// As `Answer.seen`: whether, and until when, `handle` may be used
    /// (`seenAt`); `NEVER`: not. (A count and no optional, as `moves`:
    /// the two words more a walk hands out, `dir_attrs` and
    /// `dir_owners`, are so no more in the frame of every call that
    /// walks a path.)
    seen: u64 = NEVER,
    /// The directory the last name is in, as the cache of names knows it
    /// (its entry's id; the mount's id for a name at the mount's root),
    /// for a call that changes the name (Linux's `LOOKUP_PARENT`): the
    /// name's entry is looked at and removed by it, with no walk of the
    /// cache again (`stillFound`, `forgetOf`). 0: not known (no cache,
    /// the walk asked the filesystem there, or the last name is a mount
    /// point).
    parent: u64 = 0,
    /// The cache's count of directories' entries gone other than by a
    /// change when the walk began (`names_core.Interface.dropped`):
    /// `parent` is used only while it has not moved.
    dropped: u64 = 0,
    /// The handle of that directory, as its filesystem gave it (`Fs.root`
    /// for the mount's own), noted with `parent`: what a filesystem that
    /// goes by directories is given with the last name (`Name.dir`),
    /// whatever changed since the walk. 0: not known; the directory is
    /// asked for by the path then (`named`).
    dir: u64 = 0,
    /// The walk was asked to stop at a link that leads to an object
    /// (`walk`'s `objects`, `What.magic`), and did: the path it came to
    /// is the link's, `kind` is `.symlink`, and `handle` says which
    /// object (its filesystem's business: `fs/proc.zig`).
    object: bool = false,
    /// What the path names is a link the caller may not read
    /// (`What.refused`).
    refused: bool = false,
    /// A name on the way was looked at and is not a directory: the
    /// error of a path that names nothing below it is `ENOTDIR`, not
    /// `ENOENT` (`syscall.missing`). False for a walk with no cache of
    /// names, which does not look at the names above the last.
    notdir: bool = false,
    /// The count of the moves of directories (`dirs.noteMoves`) when the
    /// walk began: a directory it found is put in the tree of held ones
    /// only if none was renamed or removed since (`holdDir`, by
    /// `movesAt`). `NEVER`: not noted.
    moves: u64 = NEVER,
    /// The permission bits and the owner and group of the directory the
    /// last name is in, as the walk read them where it searched that
    /// directory (`dirattrs.word`, `dirattrs.owners`: with its entry in
    /// the cache of names, in its cell, or from its filesystem by its
    /// handle), stamped: they are that directory's for as long as the
    /// count of `dirattrs.zig` is the stamp, and a call that makes or
    /// removes the name is checked by them with no filesystem asked
    /// (`parentAttrs`). 0: not known (the walk was not checked, a change
    /// of a directory's bits was in progress, or as `parent`).
    dir_attrs: u64 = 0,
    dir_owners: u64 = 0,

    /// What no count comes to: `seen` and `moves` with nothing noted.
    pub const NEVER = std.math.maxInt(u64);

    pub fn seenAt(w: *const Walked) ?u64 {
        return if (w.seen == NEVER) null else w.seen;
    }

    pub fn movesAt(w: *const Walked) ?u64 {
        return if (w.moves == NEVER) null else w.moves;
    }
};

/// Where a walk of a path at or below a held directory starts (`walk`'s
/// `from`): the directory's place (`dirs.Place`), and how many bytes of
/// the path walked are the directory's own path.
pub const From = struct {
    slot: u8,
    instance: u64,
    /// What the cache of names keeps the names in the directory under;
    /// 0: nothing to start from.
    id: u64,
    /// The filesystem's handle of the directory.
    handle: u64,
    /// (A path's length, in few bits: with `under`, a walk's start is as
    /// large as it was without.)
    len: u32,
    /// The count of `dirs` the directory's path was read at
    /// (`dirs.seen`): the walk starts at the directory only if no
    /// directory was renamed or removed since (`Walk.beginFrom`).
    seen: u64,
    /// The start is a held directory, whose permission bits and owner
    /// its object keeps for the checked walks that begin at it
    /// (`dirs.Dir.attrs`): `w` and `under` are that cell's two words
    /// (`dirattrs.word`, `dirattrs.owners`) as it had them when the start
    /// was made, while the caller had the object. The walk has the words
    /// and no pointer to the cell: it is made after the caller let the
    /// directory go, which another thread of the process may then let go
    /// of for the last time (a change of the working directory, a
    /// `close`), and nothing of an object is read or written by then.
    cell: bool = false,
    /// With `cell`: the walk asked the filesystem of the directory and
    /// put what it said in `w` and `under`, for the caller to keep in
    /// the object once it has it again (`keep`).
    fresh: bool = false,
    /// With `cell`: the first word; 0: none kept.
    w: u64 = 0,
    /// Of the directory a `..` led to (`Above`): what the cache of names
    /// keeps the names in the directory above it under, where the
    /// directory's own entry is, by the last name of its path, with its
    /// bits and owner in it (`aboveWords`); 0: none. With `cell`: the
    /// second word (a start is one or the other, and no larger for
    /// having both).
    under: u64 = 0,

    /// A walk from the held directory `d`, whose path, read at the count
    /// `seen`, is the first `len` bytes of the path walked. (Its place
    /// never changes: read with nothing held but the object.) Called
    /// while the caller has `d`: what the object keeps of the
    /// directory's bits is read here, and goes with the start.
    pub fn of(d: *const Dir, len: usize, seen: u64) From {
        const p = &d.place;
        const x = d.attrs.raw();
        return .{ .slot = p.slot, .instance = p.instance, .id = p.id, .handle = p.handle, .len = @intCast(len), .seen = seen, .cell = true, .w = x.w, .under = x.o };
    }

    /// With `cell`: the two words, if they are right now (the count is
    /// read here, after the words: `dirattrs.zig`).
    fn words(f: *const From) ?dirattrs.Words {
        return if (dirattrs.current(f.w, f.under) != null) .{ .w = f.w, .o = f.under } else null;
    }

    /// The walk is over: what it asked of the directory it started at
    /// (`fresh`), kept in the cell of `d`, which the caller has now and
    /// says is that directory's object. It is, and the words are kept,
    /// only if `d` is at the place the start was made of and is not
    /// removed, and no directory was renamed or removed since the start
    /// was made (`dirs.steady`): the object the start was made of may be
    /// gone by now and `d` another, but then one of the same directory
    /// (a handle is another directory's only after a removal, which the
    /// count shows). Otherwise nothing is kept, and the next walk asks.
    pub fn keep(f: *From, d: *const Dir) void {
        if (!f.fresh) return;
        f.fresh = false;
        const p = &d.place;
        if (p.slot != f.slot or p.instance != f.instance or p.id != f.id or p.handle != f.handle) return;
        if (dirs.isGone(d) or !dirs.steady(f.seen)) return;
        @constCast(&d.attrs).write(f.w, f.under);
    }
};

comptime {
    // (One is in the frame of every call that takes a path.)
    std.debug.assert(@sizeOf(From) == 56);
}

/// Where a walk of a path that leaves a held directory by `..` starts:
/// at the directory above it that the path stays in, as the tree of held
/// directories has it (`dirs.handlesOf`): `..` from a held directory is
/// its parent, wherever that is now (Linux's `d_parent`), and the walk
/// from it asks none of the names above it.
pub const Above = struct {
    from: From,
    /// That directory was removed: nothing is found in it.
    gone: bool,

    /// For the held directory `d`, whose path `text` and handles
    /// `handles` were read at the count `seen` (and are used only if
    /// `dirs.still` says so), and the relative path `raw` given from it:
    /// the highest directory on its path that `raw`'s `..` reach, from
    /// which the rest of the path is walked (the names after it looked up
    /// there, as Linux's walk does, not taken from the tree). Null if
    /// `raw` goes up to no directory above `d`, or above the directory of
    /// the mount `d` is held through (the walk starts at the root then),
    /// or `d` is not in the tree.
    pub fn of(d: *const Dir, text: []const u8, handles: []const u64, raw: []const u8, seen: u64) ?Above {
        if (handles.len < 2) return null;
        const own: isize = @intCast(handles.len - 1);
        var at = own;
        var low = own;
        var parts = std.mem.splitScalar(u8, raw, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                at -= 1;
                low = @min(low, at);
            } else at += 1;
        }
        if (low >= own or low < 0) return null;
        const level: usize = @intCast(low);
        var len = text.len;
        for (level..handles.len - 1) |_| {
            const cut = std.mem.lastIndexOfScalar(u8, text[0..len], '/') orelse return null;
            len = if (cut == 0) 1 else cut;
        }
        const handle = handles[level];
        const p = &d.place;
        // (A directory below the mount's own whose id is the mount's is
        // of a filesystem nothing is kept of, `dirId`: so is each above.)
        const id = if (level == 0 or p.id == p.instance) p.instance else dirIdOf(p.instance, handle);
        // The directory above that one, which its entry in the cache of
        // names is under: the mount's own, or one known by its handle.
        // (None for the mount's own directory, which has a cell,
        // `root_attrs`, nor where nothing is kept.)
        const under = if (level == 0 or p.id == p.instance) 0 else if (level == 1) p.instance else dirIdOf(p.instance, handles[level - 1]);
        return .{
            .from = .{ .slot = p.slot, .instance = p.instance, .id = id, .handle = handle, .len = @intCast(len), .seen = seen, .under = if (id == 0) 0 else under },
            .gone = handle == dirs.GONE,
        };
    }
};

pub const HoldError = dirs.HoldError || error{NotFound};

/// The object of the directory at `path` (walked: absolute, no links),
/// held once (`dirs.release`), with its place in its filesystem: its
/// mount, which is not unmounted while it is held, and, where the
/// filesystem's handle of a directory lasts (`Fs.dirs_last`), what a
/// walk from it starts at. By what the walk of `path` found (`walked`;
/// null: asked here, by the path).
///
/// `error.Stale` if a change of a name began in the mount since that
/// walk, or is in progress: the directory may have been renamed, and
/// `path` be another's by now, so the caller walks again and holds what
/// it finds then. With `sure`, held without that look: for a caller that
/// walked with no move of a directory beside it (`dirs.movesLock`).
/// `error.NotFound` if no mount has the path.
pub fn holdDir(path: []const u8, walked: ?*const Walked, sure: bool) HoldError!*Dir {
    // (Before anything is looked up here: what the tree is given is
    // checked against the moves since, `dirs.holdNode`.)
    const moves_now = dirs.noteMoves();
    var a: Answer = undefined;
    var answered = false;
    const at = heldFor(path, walked, &a, &answered) orelse return error.NotFound;
    defer at.done();
    const s = at.slot;
    var place: dirs.Place = undefined;
    var check: dirs.Check = undefined;
    const fixed = try holdPlace(&at, &a, answered, sure, &place, &check);
    const checked: ?*const dirs.Check = if (sure or fixed) null else &check;
    // Counted before it is on the list, with the mount held: `unmount`
    // sees the hold or the count.
    _ = heldOf(s).fetchAdd(1, .seq_cst);
    errdefer _ = heldOf(s).fetchSub(1, .seq_cst);
    // In the tree, where its filesystem's handles of directories last:
    // its text is made from the tree, and a move of it through another
    // mount is told to it.
    const fs = &s.mount.fs;
    if (fs.dirs_last and fs.root != 0 and place.id != 0) {
        const moves: ?u64 = if (sure) null else if (walked) |w| (w.movesAt() orelse moves_now) else moves_now;
        if (try holdInTree(&at, place, if (answered) walked else null, checked, moves)) |d| return d;
    }
    return dirs.holdAt(path, place, fs.fold_case, checked);
}

/// For `holdDir`: the place in its filesystem of the directory at `at`,
/// which the walk answered with `a` (asked here if not `answered`), into
/// `place`, and what a hold of it is checked against into `check`.
/// Whether its filesystem cannot rename it: a path in it is then one
/// directory's for as long as it is mounted (and the mount's own
/// directory is renamed by nobody). A frame of its own, which has
/// returned when the directory is held: what it asks and works out is
/// not on the stack under the tree's walk.
fn holdPlace(at: *const At, a: *Answer, answered: bool, sure: bool, place: *dirs.Place, check: *dirs.Check) HoldError!bool {
    if (!answered) whatAt(at, &.{}, a);
    const s = at.slot;
    const fixed = s.mount.fs.rename == null or at.rest.len == 1;
    var seen = a.seen;
    if (seen == null and !sure and !fixed) seen = try seenNow(at, &a.w);
    const instance = s.instance.load(.monotonic);
    place.* = .{ .slot = @intCast(slotIndex(s)), .instance = instance };
    if (at.rest.len == 1) {
        // The mount's own directory: its names are kept under its id.
        place.id = instance;
        place.handle = s.mount.fs.root;
    } else if (a.w.kind == .directory) {
        place.id = dirId(s, instance, a.w.handle);
        place.handle = a.w.handle;
    }
    check.* = .{ .gen = &s.gen, .changing = &s.changing, .seen = seen orelse 0 };
    return fixed;
}

/// For `holdDir`, where the walk could not say when it looked (no cache
/// of names, or a change was in progress): the path asked about again,
/// with the mount's change count noted first, which is returned if it
/// names what the walk found (`w`); else `error.Stale`. A frame of its
/// own: the answer is not on the stack under the hold.
noinline fn seenNow(at: *const At, w: *const What) HoldError!u64 {
    const s = at.slot;
    const g = s.gen.load(.seq_cst);
    if (s.changing.load(.seq_cst) != 0) return error.Stale;
    var now: Answer = undefined;
    whatAt(at, &.{}, &now);
    if (now.w.kind != w.kind or now.w.handle != w.handle) return error.Stale;
    return g;
}

/// `holdDir` of a directory of a filesystem whose handles of directories
/// last (`dirs.holdNode`): by the directory the walk found it in
/// (`walked.dir`), if the tree has that one already, else by the handles
/// of the directories on its way from the mount's own, looked up (in the
/// cache of names, as `whatAt`). Null where one on the way has no handle
/// (a layer without handles under an overlay): it goes by its text then.
noinline fn holdInTree(at: *const At, place: dirs.Place, walked: ?*const Walked, check: ?*const dirs.Check, moves: ?u64) HoldError!?*Dir {
    if (walked) |w| if (w.dir != 0 and at.rest.len > 1) {
        if (try holdNear(at, place, w.dir, check, moves)) |d| return d;
    };
    const fs = at.fs();
    var chain: dirs.Chain = .{ .ident = identOf(fs), .base = at.slot.mount.path, .root = fs.root, .names = at.rest, .handles = &.{} };
    const gpa = dirs.allocator() orelse return error.OutOfMemory;
    const handles = gpa.alloc(u64, wayLen(at.rest)) catch return error.OutOfMemory;
    defer gpa.free(handles);
    if (!chainAt(at, handles)) return null;
    if (handles[handles.len - 1] != place.handle) return error.Stale;
    chain.handles = handles;
    return dirs.holdNode(place, &chain, check, moves) catch |e| switch (e) {
        error.Partial => unreachable,
        error.Stale => error.Stale,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// For `holdInTree`: by the directory the walk found it in (`dir`), if
/// the tree has that one already; null if not. A frame of its own: its
/// chain is not on the stack under the walk of the whole way.
noinline fn holdNear(at: *const At, place: dirs.Place, dir: u64, check: ?*const dirs.Check, moves: ?u64) HoldError!?*Dir {
    const fs = at.fs();
    const pair = [2]u64{ dir, place.handle };
    const cut = std.mem.lastIndexOfScalar(u8, at.rest, '/').?;
    const near: dirs.Chain = .{ .ident = identOf(fs), .base = at.slot.mount.path, .root = fs.root, .names = at.rest[cut..], .handles = &pair, .from_parent = true };
    return dirs.holdNode(place, &near, check, moves) catch |e| switch (e) {
        error.Partial => null,
        error.Stale => error.Stale,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The handle of each directory `at.rest` goes through, into `out` (one
/// more than its names): the mount's own (`Fs.root`), then each, from the
/// cache of names as far as it has them, from the filesystem after.
/// False if one is not a directory or has no handle. (A path the walk
/// found, with no link left in it.)
fn chainAt(at: *const At, out: []u64) bool {
    const fs = at.fs();
    out[0] = fs.root;
    if (at.rest.len == 1) return out.len == 1;
    // (The hold is the caller's: the walk does not `leave`.)
    var st: Walk = .{};
    st.enter(at.slot, at.stripe, 0);
    const rest = at.rest;
    var none: [0]u8 = .{};
    var start: usize = 1;
    var i: usize = 1;
    while (start < rest.len) : (i += 1) {
        if (i >= out.len) return false;
        const end = nameEnd(rest, start);
        var w: What = .{};
        if (st.mode == .cached) {
            if (st.stepIn(rest[0..end], rest[start..end], &none, true) != null) return false;
            w = st.w;
        } else if (fs.what_in != null and fs.dirs_last) {
            // By the handle of the directory above, as a walk asks: not
            // walked to from the root again for each.
            fs.what_in.?(fs.ctx, out[i - 1], rest[start..end], &w, &none);
        } else whatIn(fs, rest[0..end], &w, &none);
        if (w.kind != .directory or w.handle == 0) return false;
        out[i] = w.handle;
        start = end + 1;
    }
    return i == out.len;
}

/// `holdDir` for a caller with no walk of its own to make again (the
/// kernel's: a new process's working directory): by the path, asked
/// again while it is `Stale`, and at last with no move of a directory
/// beside it. Null without memory, or if no mount has the path.
pub fn holdDirAt(path: []const u8) ?*Dir {
    var tries: u8 = 0;
    while (tries < 4) : (tries += 1) {
        return holdDir(path, null, false) catch |e| switch (e) {
            error.Stale => continue,
            else => return null,
        };
    }
    dirs.movesLock();
    defer dirs.movesUnlock();
    return holdDir(path, null, true) catch null;
}

/// A held directory at `place` is let go of by its last holder
/// (`dirs.on_last`): one less held in its mount, if that is still the
/// mount in the slot (it is, but for a root replaced at boot and tests
/// that empty the table).
fn dirLeft(place: *const dirs.Place) void {
    const s = &slots[place.slot];
    if (s.instance.load(.acquire) != place.instance) return;
    // The last of a mount no table holds: it can be taken apart now.
    if (heldOf(s).fetchSub(1, .seq_cst) == 1 and gone_slots.load(.seq_cst) & @as(u32, 1) << @intCast(place.slot) != 0) {
        if (reaper) |f| f();
    }
}

/// Whether the held directory `d` is of a filesystem the kernel makes up
/// (`Fs.uncached`), which no longer has it: a process's directory in
/// `/proc` once the process has ended, which nothing removed (no `rmdir`
/// tells the object), asked of its filesystem by its handle
/// (`Fs.meta_at`). A listing of it is then `ENOENT`, as Linux's. False
/// for every other directory, and where its filesystem cannot say.
pub fn heldLost(d: *const Dir) bool {
    const place = &d.place;
    if (place.instance == 0 or place.handle == 0) return false;
    // (A directory of one is given the mount's id, `dirId`, as only a
    // mount's own directory is besides: every other has nothing to ask.)
    if (place.id != place.instance) return false;
    const p = pinAs(&slots[place.slot], place.instance) orelse return false;
    defer p.done();
    const fs = &p.mount().fs;
    if (!fs.uncached) return false;
    const f = fs.meta_at orelse return false;
    var m: Meta = undefined;
    return !f(fs.ctx, place.handle, &m);
}

/// How many directories of the mount `path` is in are held: for tests.
pub fn heldIn(path: []const u8) usize {
    const at = resolve(path) orelse return 0;
    defer at.done();
    return heldOf(at.slot).load(.seq_cst);
}

// A walk from a held directory by what is kept, with no text
//
// A path below a held directory needs the directory's own path for two
// things only: a mount point is found by its path (`mountAt`), and a view
// is asked about paths. Where no mount lies below the directory
// (`heldClear`) and the caller has no view, the names a program gave are
// looked up from the directory's object as they stand, in the cache of
// names (`walkHeld`), and what they come to is acted on by its handle
// (`statHeld`, `fileHeld`, `holdHeld`): no path is made, copied or given
// to a filesystem. Whatever such a walk cannot say (a name the cache has
// not, a link, a `..`, a change of a name under way in the mount) is left
// to the walk by the text (`walk`), which keeps what it finds for the
// next one.

/// How many mounts were put in a slot (`fill`): with `dirs`' count of the
/// moves of directories, what a held directory's `below` is good for.
var mounts_made: std.atomic.Value(u64) = .init(0);

/// How many walks from a held directory went by what is kept, with no
/// text (`walkHeld`). Read by tests.
pub var held_walks: std.atomic.Value(u64) = .init(0);

/// What `Dir.below` is while its answer is good, without the answer (the
/// lowest bit): the count the directory's path was read at (`seen`, even)
/// and the mounts made by now.
fn belowStamp(seen: u64) u64 {
    return (seen << 23) +% (mounts_made.load(.seq_cst) << 1);
}

/// Whether no mount lies below the held directory `d`, whose path was
/// read at the count `seen`: as found out by its path before
/// (`noteBelow`), with no directory renamed or removed and no mount made
/// since. A walk from it then comes to no mount point.
pub fn heldClear(d: *const Dir, seen: u64) bool {
    return d.below.load(.acquire) == belowStamp(seen) | 1;
}

/// Whether what `Dir.below` says of the held directory `d` is of now
/// (`noteBelow` has nothing to do), its path read at the count `seen`.
pub inline fn belowNoted(d: *const Dir, seen: u64) bool {
    return d.below.load(.monotonic) | 1 == belowStamp(seen) | 1;
}

/// Whether a mount lies below the held directory `d` found out and kept
/// (`Dir.below`), by its path `text` as read at the count `seen`; nothing
/// if what is kept is of now. A mount of any table counts, and a slot
/// that is changing hands: the answer may say a mount where there is
/// none, never the other way. A mount's count goes up before it is shown
/// (`fill`), with its slot among those looked at here from before that:
/// an answer kept under the count of now has looked at every mount that
/// a walk can have gone into. (A mount that went leaves the answer as it
/// was, a mount below, until another is made or a directory moves.)
pub fn noteBelow(d: *Dir, text: []const u8, seen: u64) void {
    const stamp = belowStamp(seen);
    if (d.below.load(.monotonic) | 1 == stamp | 1) return;
    // (Not of a filesystem that is walked by the text whatever lies
    // below: nothing to look for.)
    if (!byHandles(d)) return d.below.store(stamp, .release);
    var clear = true;
    var live = liveSlots();
    while (live.next()) |s| {
        // (A slot that is not shown as holding its mount, being filled
        // or closed, is taken to hold one below.)
        if (sees(s, .below, text) == null and s.state.load(.seq_cst) == LIVE) continue;
        clear = false;
        break;
    }
    d.below.store(stamp | @intFromBool(clear), .release);
}

/// Which slots hold a mount whose filesystem says all a walk by a held
/// directory's object asks, by handles alone (`saysByHandles`): a bit a
/// slot, set as the mount is put in it (`fill`).
var by_handles: std.atomic.Value(u32) = .init(0);

/// Whether `fs` says what a file and a directory are (`Fs.file_meta`,
/// `Fs.meta_at`) and gives a file's node (`Fs.node_of`) by the handle,
/// of directories whose handles last and are never another's.
/// A mount was put in the slot `s`, which is about to show it: whether
/// its filesystem is walked by objects is noted with the slot, and the
/// mounts made are one more.
noinline fn mountMade(s: *const Slot) void {
    const bit = @as(u32, 1) << @intCast(slotIndex(s));
    _ = if (saysByHandles(&s.mount.fs)) by_handles.fetchOr(bit, .release) else by_handles.fetchAnd(~bit, .release);
    _ = mounts_made.fetchAdd(1, .seq_cst);
}

fn saysByHandles(fs: *const Fs) bool {
    return fs.file_meta != null and fs.meta_at != null and fs.node_of != null and fs.dirs_last and fs.root != 0 and !fs.uncached;
}

/// For `noteBelow`: whether the filesystem the held directory `d` is of
/// is one a walk by its object can be made in (`saysByHandles`), as its
/// slot says while it holds that mount. One that is not is walked by the
/// text, with no walk by the object tried first.
fn byHandles(d: *const Dir) bool {
    const place = &d.place;
    if (place.id == 0 or place.instance == 0) return false;
    const s = &slots[place.slot];
    if (by_handles.load(.acquire) & @as(u32, 1) << @intCast(place.slot) == 0) return false;
    return s.instance.load(.acquire) == place.instance and s.state.load(.acquire) == LIVE;
}

/// The walk of `rel`, a path a program gave relative to a held directory
/// (`from`, whose place the walk starts at), by what the cache of names
/// keeps: each name looked up in the directory before it, from the held
/// one on, with no text made of the directory's path and no filesystem
/// asked. What it came to is in `walked`, as `walk` gives it. For a
/// caller whose view is all there is, of a directory no mount lies below
/// (`heldClear`).
///
/// False, with nothing changed, where it cannot say: the path is not
/// plain names (an empty one, `.`, `..`, a slash at its end), a name is
/// not kept, or is a link, a name before the last is no directory, the
/// caller's permission to search a directory is not kept, or is refused
/// (the walk by the text says how), a change of a name is under way in
/// the mount, or a directory was renamed or removed since the held one
/// was read. The caller then walks by the text (`walk`).
pub fn walkHeld(rel: []const u8, from: *const From, walked: *Walked) bool {
    if (names == null) return false;
    const moves = dirs.noteMoves();
    var st: Walk = .{};
    defer st.leave();
    if (!st.beginFrom(from)) return false;
    if (st.mode != .cached) return false;
    st.checked = walkChecked();
    const s = st.slot.?;
    var start: usize = 0;
    while (true) {
        const end = nameEnd(rel, start);
        const name = rel[start..end];
        if (name.len == 0 or name.len > NAME_MAX) return false;
        if (name[0] == '.' and (name.len == 1 or (name.len == 2 and name[1] == '.'))) return false;
        if (st.checked and !searchKept(&st, from, start == 0)) return false;
        const last = end == rel.len;
        if (last) {
            st.last_parent = st.parent;
            st.last_dir = st.w.handle;
        }
        if (st.kept(s, name, &.{}) != .other) return false;
        if (last) break;
        if (st.w.kind != .directory or st.mode != .cached) return false;
        start = end + 1;
    }
    st.tell(walked);
    walked.moves = moves;
    _ = held_walks.fetchAdd(1, .monotonic);
    return true;
}

/// For `walkHeld`: whether the caller may search the directory the walk
/// `st` stands in, as what is kept says: with its entry in the cache of
/// names (`Walk.search`), or, at the held directory the walk began at
/// (`first`), by the words its start has of it (`From.cell`). False where nothing kept
/// says so, and where it says no.
fn searchKept(st: *const Walk, from: *const From, first: bool) bool {
    switch (st.search) {
        .yes => return true,
        .no, .ask_kept => return false,
        .ask => {},
    }
    if (!first) return false;
    if (!from.cell) return false;
    const x = from.words() orelse return false;
    const a = dirattrs.of(x.w, x.o);
    return checks.?.may_search(.{ .mode = a.mode, .uid = a.uid, .gid = a.gid });
}

/// The mount the walk `w` ended in, held, if it is still there.
fn pinWalked(w: *const Walked) ?Pinned {
    if (w.instance == 0) return null;
    return pinAs(&slots[w.slot], w.instance);
}

/// Whether the handle the walk `w` found may be another thing's by now:
/// of a filesystem that gives a handle again, or of a file of a read-only
/// layer (copied up since, the name is the copy's), once a change of a
/// name began in the mount in `s` since the walk.
fn handleStale(s: *const Slot, w: *const Walked) bool {
    if (s.mount.fs.root != 0 and !w.lower) return false;
    const seen = w.seenAt() orelse return true;
    return s.changing.load(.acquire) != 0 or s.gen.load(.acquire) != seen;
}

/// What `stat` says of the file or directory a walk found (`w`,
/// `walkHeld`'s), asked of its filesystem by the handle alone
/// (`Fs.file_meta`, `Fs.meta_at`), into `out` (a directory's size 0).
/// False where its filesystem does not say so by the handle, it is
/// neither, or its mount is gone: the caller walks by the text.
pub fn statHeld(w: *const Walked, out: *FileMeta) bool {
    if (w.handle == 0 or w.generated) return false;
    const p = pinWalked(w) orelse return false;
    defer p.done();
    const fs = &p.mount().fs;
    switch (w.kind) {
        .file => {
            const f = fs.file_meta orelse return false;
            if (!f(fs.ctx, w.handle, out)) return false;
            // (As `foundBy`: the handle may be another file's after a
            // change.)
            const seen = w.seenAt() orelse return false;
            if (p.slot.changing.load(.acquire) != 0 or p.slot.gen.load(.acquire) != seen) return false;
        },
        .directory => {
            const f = fs.meta_at orelse return false;
            out.size = 0;
            if (!f(fs.ctx, w.handle, &out.meta)) return false;
            if (handleStale(p.slot, w)) return false;
        },
        else => return false,
    }
    out.meta.dev = devOfMount(p.mount(), slotIndex(p.slot));
    return true;
}

/// The node of the file a walk found (`w`, `walkHeld`'s) by the name
/// `name` in the directory it found it in, by its handle (`Fs.node_of`):
/// to be released. Null where its filesystem gives none so, it is no
/// file of a filesystem's own, it is gone, or its mount is: the caller
/// walks by the text.
pub fn fileHeld(w: *const Walked, name: []const u8) ?Node {
    if (w.kind != .file or w.generated or w.handle == 0 or w.dir == 0) return null;
    const p = pinWalked(w) orelse return null;
    defer p.done();
    const fs = &p.mount().fs;
    const f = fs.node_of orelse return null;
    var node = f(fs.ctx, w.handle, &.{ .dir = w.dir, .name = name, .was = w.handle }) orelse return null;
    if (handleStale(p.slot, w)) {
        release(&node);
        return null;
    }
    node.dev = devOfMount(p.mount(), slotIndex(p.slot));
    return node;
}

/// The mount a walk came to (`mountRefWalked`, with no path).
pub fn mountRefHeld(w: *const Walked) MountRef {
    return .{ .slot = w.slot, .instance = w.instance };
}

/// `holdDir` of the directory a walk found (`w`, `walkHeld`'s) by the
/// name `name`, with no path: held once, in the tree of held directories
/// below the directory the walk found it in, which the tree has
/// (`dirs.holdNode`); `name` with the slash before it. Null where it
/// cannot be held so (that directory is not in the tree, or the
/// filesystem's directories are not): the caller holds it by its path.
/// `error.Stale` as `holdDir`'s.
pub noinline fn holdHeld(w: *const Walked, name: []const u8) HoldError!?*Dir {
    if (w.kind != .directory or w.handle == 0 or w.dir == 0) return null;
    const p = pinWalked(w) orelse return null;
    defer p.done();
    const s = p.slot;
    const fs = &s.mount.fs;
    const place: dirs.Place = .{ .slot = w.slot, .instance = w.instance, .id = dirId(s, w.instance, w.handle), .handle = w.handle };
    if (!fs.dirs_last or fs.root == 0 or place.id == 0) return null;
    const check: dirs.Check = .{ .gen = &s.gen, .changing = &s.changing, .seen = w.seenAt() orelse return null };
    const pair = [2]u64{ w.dir, w.handle };
    const near: dirs.Chain = .{ .ident = identOf(fs), .base = s.mount.path, .root = fs.root, .names = name, .handles = &pair, .from_parent = true };
    // (Counted before it is on the list, with the mount held: `holdDir`.)
    _ = heldOf(s).fetchAdd(1, .seq_cst);
    return dirs.holdNode(place, &near, if (fs.rename == null) null else &check, w.moves) catch |e| {
        _ = heldOf(s).fetchSub(1, .seq_cst);
        return switch (e) {
            error.Partial => null,
            error.Stale => error.Stale,
            error.OutOfMemory => error.OutOfMemory,
        };
    };
}

/// `followLinksChecked`, and what the path it comes to names, in
/// `walked` (if given): the one walk of a path a system call makes.
///
/// The path is walked once, a name after another, with where the walk is
/// kept in a `Walk`: each name is one look in the cache of names, in the
/// directory the walk stands in, and the mount is held once for as long
/// as the walk is in it. A link replaced by its target starts the walk
/// again, from the root.
///
/// In a view with a root of its own (`Allowed.root`) `path` is from that
/// root: each pass makes it the path it is first, and walks that; a
/// link's target is read from the root, and what comes back is the path
/// it is.
///
/// (Its frame is on the stack under every call into a filesystem a path
/// walk makes, the deepest the kernel's stack goes: what a walk keeps is
/// in a `Walker`, and what it does between two names in `Walker.next`,
/// which has returned by then in a Debug build; a release build inlines
/// it (`Walk.stepIn`). Where the walk stands and where the pass's path
/// went by are locals of their own, which the walker points to: no
/// pointer into the walker is handed out, so that a release build keeps
/// the rest of it in registers.)
///
/// `objects`: the caller acts on the object a link leads to
/// (`What.magic`) where the path ends at such a link and the link is to
/// be followed: the walk stops at it (`Walked.object`). Without, such a
/// link is followed by its text, as any.
///
/// `from`: the path is at or below a held directory, whose own path is
/// its first `from.len` bytes (of the path it is, in a view with a root):
/// the walk starts at that directory, with none of the names above it
/// looked at, so it costs the same however deep the directory is. A link
/// followed starts the walk again at the root, as ever. Without a place
/// to start at (`From.id` 0, or its mount gone) the walk is from the
/// root, by the text.
pub fn walk(out: []u8, scratch: []u8, path: []const u8, follow_last: bool, allowed: ?Allowed, walked: ?*Walked, objects: bool, from: ?*From) (Error || error{Loop})![]const u8 {
    var st: Walk = .{};
    defer st.leave();
    var wk: Walker = undefined;
    try wk.begin(&st, out, scratch, path, follow_last, allowed, walked, objects);
    wk.from = from;
    while (try wk.next()) {
        wk.found = st.stepIn(wk.rest, wk.name, wk.target, wk.whole);
        // (A link found is taken from this frame, not from `next`'s: a
        // filesystem is asked whether it may be followed.)
        if (!try wk.linkFound()) break;
    }
    return wk.done();
}

/// Where a walk (`walk`) is in the path, and what it found last.
const Walker = struct {
    /// The path, in `out[0..len]`; a link's target is read into `scratch`.
    out: []u8,
    scratch: []u8,
    len: usize,
    follow_last: bool,
    allowed: ?Allowed,
    walked: ?*Walked,
    /// Where the walk stands in its mount.
    st: *Walk,
    /// A pass begins: at the path's first part.
    fresh: bool = true,
    /// The name looked at ends at `end`, a link there followed or not.
    end: usize = 1,
    follow: bool = false,
    hops: usize = 0,
    /// What `next` made ready for `Walk.stepIn`: the path in the mount up
    /// to and with the name, the name, where a link's target goes, and
    /// whether what it is is wanted whole (`stepIn`).
    rest: []const u8 = &.{},
    name: []const u8 = &.{},
    target: []u8 = &.{},
    whole: bool = false,
    /// The name was looked at, and a link of this length found there
    /// (null: no link).
    stepped: bool = false,
    found: ?usize = null,
    /// As `walk`'s `objects`, and `Walked.object`.
    objects: bool = false,
    at_object: bool = false,
    /// As `walk`'s `from`: where the first pass begins (`begun`), and
    /// where a checked walk keeps what it asked of that directory's bits
    /// (`searchable`).
    from: ?*From = null,
    /// `Walked.moves`, noted as the walk begins.
    dir_moves: u64 = 0,

    /// Each directory the walk goes through is checked for the caller's
    /// search permission (`Checks`; `Walk.checked` is the same, for the
    /// looks into the cache).
    checked: bool = false,
    /// The first pass has begun: a later one begins at the root.
    begun: bool = false,

    /// The first pass of the walk of `path` begun at the held directory
    /// `f` (`walk`'s `from`): the walk `st` stands in it, past its path;
    /// where the next name starts then. 0 if it cannot be (the pass
    /// begins at the root). A view is asked about the directory's own
    /// path here: it is asked about each path the walk reaches, and says
    /// the same of every path above one it allows. (Not given the
    /// walker: a pointer to it handed out would keep all of it in
    /// memory, for every walk.)
    noinline fn startAt(st: *Walk, f: *const From, path: []const u8, allowed: ?Allowed) usize {
        const len: usize = f.len;
        if (len == 0 or len > path.len or (len != path.len and len != 1 and path[len] != '/')) return 0;
        if (allowed) |a| if (!a.allows(a.ctx, path[0..len])) return 0;
        if (!st.beginFrom(f)) return 0;
        return if (len == 1) 1 else len + 1;
    }

    /// A walk of `path` set up (`walk`'s arguments, and where it keeps
    /// where it stands, `st`), the
    /// path copied into `out`. (In a Debug build, a function of its own:
    /// the walker is made here, not in `walk`'s frame and copied.)
    fn begin(wk: *Walker, st: *Walk, out: []u8, scratch: []u8, path: []const u8, follow_last: bool, allowed: ?Allowed, walked: ?*Walked, objects: bool) Error!void {
        if (walked) |w| w.* = .{};
        if (out.len < path.len) return error.NameTooLong;
        @memcpy(out[0..path.len], path);
        wk.* = .{ .out = out, .scratch = scratch, .len = path.len, .follow_last = follow_last, .allowed = allowed, .walked = walked, .st = st, .objects = objects, .dir_moves = if (walked != null) dirs.noteMoves() else 0 };
        wk.checked = walkChecked();
        st.checked = wk.checked;
    }

    /// The root of the caller's view (`Allowed.root`); empty: none.
    fn root(wk: *const Walker) []const u8 {
        return if (wk.allowed) |a| a.root else "";
    }

    /// Everything a walk does between two looks into a filesystem: what
    /// the last look found taken (a link replaced by its target, which
    /// starts a pass again from the root), and the next name made ready
    /// for `Walk.stepIn`, which looks for it in the mount the walk is in
    /// and reads a link's target into the start of `scratch`. False once
    /// the walk is done (`done`).
    fn next(wk: *Walker) (Error || error{Loop})!bool {
        // (A link the last look found was taken by `linkFound`.)
        if (wk.stepped) {
            wk.stepped = false;
            if (wk.found == null) wk.end += 1;
        }
        // Each pass looks at the parts of the path from the first on, and
        // starts again after replacing a link with its target.
        while (true) {
            if (wk.fresh) {
                wk.fresh = false;
                if (wk.root().len != 0) wk.len = try underRoot(wk.root(), wk.out, wk.len);
                wk.end = 1;
                // At the root; the first pass of a path from a held
                // directory, at that directory.
                const from = if (wk.begun) null else wk.from;
                wk.begun = true;
                const at = if (from) |f| startAt(wk.st, f, wk.out[0..wk.len], wk.allowed) else 0;
                if (at != 0) wk.end = at else wk.st.begin(wk.out[0..wk.len]);
            }
            if (wk.end >= wk.len) return false;
            // The next part ends at the next slash or at the end.
            const start = wk.end;
            wk.end = nameEnd(wk.out[0..wk.len], start);
            const last = wk.end == wk.len;
            if (wk.allowed) |a| if (!a.allows(a.ctx, wk.out[0..wk.end])) return error.NotFound;
            // The directory the name is looked for in, searched (each
            // one, the mounts' roots too: Linux's `may_lookup`): by what
            // the cache of names keeps of its bits, said when its entry
            // was found; else asked (`searchable`, `Walk.search`).
            if (wk.checked and wk.st.w.kind == .directory and !searchable(wk.st, wk.out[0 .. start - 1], wk.from)) return error.AccessDenied;
            // The last part, if a link is not followed there: looked at
            // only for a caller that wants to know what it is.
            wk.follow = !last or wk.follow_last;
            if (!wk.follow and wk.walked == null) return false;
            // Into the mount at the path so far, if there is one (the
            // name is its root); else the name is looked for in the
            // mount the walk is in. At the last name, the directory it
            // is looked for in is noted (`Walked.parent`), if the cache
            // knows it and the name is no mount point.
            const crossed = wk.st.crossed(wk.out[0..wk.end]);
            if (last) wk.st.atLast(crossed, wk.walked);
            if (!crossed) {
                wk.rest = wk.out[wk.st.skipped..wk.end];
                wk.name = wk.out[start..wk.end];
                wk.target = if (wk.follow) wk.scratch else wk.scratch[0..0];
                wk.whole = last and wk.walked != null;
                wk.stepped = true;
                return true;
            }
            wk.end += 1;
        }
    }

    /// The look `next` made ready found a link, its target the first
    /// `found` bytes of `scratch`: replaced by its target, and the
    /// next pass begins (true); false where the walk ends at the link.
    /// Called by `walk` itself: its frame, not `next`'s, is under the
    /// filesystem asked whether the link may be followed.
    fn linkFound(wk: *Walker) (Error || error{Loop})!bool {
        if (wk.found == null) return true;
        if (!wk.follow) return false;
        // A link the caller may not follow (`What.refused`).
        if (wk.st.w.refused) return error.AccessDenied;
        // A link to an object, at the path's end, for a caller that acts
        // on the object: not followed by its text.
        if (wk.objects and wk.end == wk.len and wk.st.w.magic) {
            wk.at_object = true;
            return false;
        }
        // The last name of the path, in a sticky directory others may
        // write: followed only as `Checks.may_follow` says.
        if (!followable(wk)) return error.AccessDenied;
        wk.hops += 1;
        if (wk.hops > MAX_LINKS) return error.Loop;
        wk.len = try spliceTarget(wk.out, wk.scratch, wk.end, wk.len, wk.found.?, wk.root().len);
        wk.fresh = true;
        return true;
    }

    /// The path the walk came to, and what it names in `walked`.
    fn done(wk: *Walker) []const u8 {
        if (wk.walked) |w| {
            wk.st.tell(w);
            w.object = wk.at_object;
            w.moves = wk.dir_moves;
        }
        return wk.out[0..wk.len];
    }
};
/// A path as a program gave it, for `walkGiven`: the text not yet walked
/// and the path walked so far, in one piece of memory.
///
/// The memory is `buf`: its first `split` bytes are where a link's
/// target is read (so a target, and the path the walk comes to, are at
/// most `split` - 1 bytes: `PATH_MAX` less its NUL), and the rest is
/// the area the path is walked in, which the other numbers count from.
///
/// The path walked so far is `base..base + len` of the area (`len` 0:
/// the root), absolute and plain: where the walk starts, which is the
/// root for a path that begins with a slash, else the directory the path
/// is relative to. The program's text is `pos..end` of the area, with at
/// least one byte between the two for a relative path (`base + len <
/// pos`), which the caller sees to by where it copies them (the
/// directory's path ending a byte before the text); for a path that
/// begins with a slash, `base` is `pos`. A name walked is put after the
/// path walked so far, which is never further on than where the name
/// was read: a path with no `.`, `..` or doubled slash in it is walked
/// where it was copied to, and no byte of it moves.
///
/// (Small: a caller keeps one of these in a frame that is under the
/// whole walk.)
pub const Given = struct {
    buf: []u8,
    split: u32,
    base: u32,
    len: u32,
    pos: u32,
    end: u32,
    /// Said by the walk: it went through a link.
    linked: bool = false,

    /// The area the path is walked in.
    pub fn area(g: *const Given) []u8 {
        return g.buf[g.split..];
    }
};

/// The one walk of a path a system call makes, of the path as the
/// program gave it (`g`): each name is taken from the program's text as
/// the walk comes to it, with no pass over the text before. What the
/// path comes to, absolute and plain with no link left in it, is
/// returned (in `g.area()`), and what it names is in `walked` (if given),
/// as `walk`'s.
///
/// A name is looked for in the directory the walk stands in (`Walk`: one
/// look in the cache of names), after the view allowed it (`allowed`)
/// and the directory was searched by permission (`searchable`). `.`
/// stays where the walk is, `..` goes to the directory above (the root
/// stays the root), and both ask what any name asks of the directory
/// they are in: that it is one (`error.NotDirectory`, or
/// `error.NotFound` where nothing is there) and may be searched. So a
/// path that ends in `/.` names the directory, through a link too, as
/// Linux's does. A link's target is put before the text not yet walked,
/// and the walk goes on from the directory the link is in, or from the
/// root for a target that begins with a slash: `..` after a link is the
/// directory above what the link leads to. At most `MAX_LINKS` links
/// (`error.Loop`); `error.NameTooLong` for a name longer than
/// `NAME_MAX`, where the directory it would be in is there, and for a
/// path walked that comes to `g.split` bytes or more.
///
/// `..` is taken by the text: the last name of the path walked so far is
/// taken off (that path has no link in it, so the directory above is the
/// one it names), and the walk stands there by going through its names
/// again, each a look in the cache: from the held directory it began at
/// while the path is at or below it, else from the root.
///
/// `follow_last`, `objects`, `from` and the errors: as `walk`. A view
/// that moves is not walked here (`Allowed.moves` is not looked at): its
/// paths are made plain first, and walked by `walk`.
pub fn walkGiven(g: *Given, follow_last: bool, allowed: ?Allowed, walked: ?*Walked, objects: bool, from: ?*From) (Error || error{Loop})![]const u8 {
    var st: Walk = .{};
    defer st.leave();
    var wk: GivenWalker = undefined;
    wk.begin(&st, g, follow_last, allowed, walked, objects, from);
    while (try wk.next()) wk.found = st.stepIn(wk.rest, wk.name, wk.target, wk.whole);
    g.linked = wk.hops != 0;
    return wk.done();
}

/// Where a walk of a path as it was given (`walkGiven`) is, and what it
/// found last. As `Walker`, which walks a path made plain.
const GivenWalker = struct {
    area: []u8,
    scratch: []u8,
    most: usize,
    base: usize,
    /// The path walked so far: `area[base..][0..len]`.
    len: usize,
    /// The text is read from here on, up to `end`.
    r: usize,
    end: usize,
    /// The names of the path walked so far are gone through again, up to
    /// `again_to` (`stand`); the text is read on from `text_at` after.
    again: bool = false,
    again_to: usize = 0,
    text_at: usize = 0,
    follow_last: bool,
    allowed: ?Allowed,
    walked: ?*Walked,
    st: *Walk,
    /// The name looked at: a link there is followed; nothing but slashes
    /// comes after it; the path walked had `name_at` bytes before it.
    follow: bool = false,
    last: bool = false,
    name_at: usize = 0,
    hops: usize = 0,
    /// As `Walker`'s.
    rest: []const u8 = &.{},
    name: []const u8 = &.{},
    target: []u8 = &.{},
    whole: bool = false,
    stepped: bool = false,
    found: ?usize = null,
    objects: bool = false,
    at_object: bool = false,
    /// As `walkGiven`'s `from`, for what a checked walk keeps of that
    /// directory's bits (`searchable`); and where the walk can stand
    /// again after a `..` (`start`), while the path walked is at or below
    /// that directory.
    from: ?*From = null,
    start: ?*From = null,
    dir_moves: u64 = 0,
    checked: bool = false,
    /// Where the walk stood before it looked at the name: where it goes
    /// on from if the name is a link.
    in_kind: names_core.Kind = .unknown,
    in_handle: u64 = 0,
    in_parent: u64 = 0,
    in_dir: u64 = 0,

    fn begin(wk: *GivenWalker, st: *Walk, g: *const Given, follow_last: bool, allowed: ?Allowed, walked: ?*Walked, objects: bool, from: ?*From) void {
        if (walked) |w| w.* = .{};
        wk.* = .{ .area = g.area(), .scratch = g.buf[0..g.split], .most = g.split - 1, .base = g.base, .len = g.len, .r = g.pos, .end = g.end, .follow_last = follow_last, .allowed = allowed, .walked = walked, .st = st, .objects = objects, .from = from, .start = from, .dir_moves = if (walked != null) dirs.noteMoves() else 0 };
        wk.checked = walkChecked();
        st.checked = wk.checked;
        if (wk.len == 0) wk.area[wk.base] = '/';
        wk.stand();
    }

    /// The path walked so far ("/" for the root).
    fn text(wk: *const GivenWalker) []const u8 {
        return wk.area[wk.base..][0..@max(wk.len, 1)];
    }

    /// The walk stands in the directory the path walked so far names: at
    /// the held directory it began at (`start`), if the path is that
    /// one's or below it, else at the root, and the names after are gone
    /// through again before the text is read on.
    fn stand(wk: *GivenWalker) void {
        const whole = wk.len;
        const at = if (wk.start) |f| Walker.startAt(wk.st, f, wk.text(), wk.allowed) else 0;
        if (at == 0) {
            wk.st.begin("/");
            wk.len = 0;
        } else if (at <= whole) {
            wk.len = at - 1;
        }
        if (wk.len == whole) return;
        wk.again = true;
        wk.again_to = wk.base + whole;
        wk.text_at = wk.r;
        wk.r = wk.base + wk.len;
    }

    /// Everything the walk does between two looks into a filesystem, as
    /// `Walker.next`: what the last look found taken (a link's target put
    /// before the text not yet walked), and the next name made ready for
    /// `Walk.stepIn`. False once the walk is done (`done`).
    ///
    /// (Its frame is under a filesystem's when a directory's bits are
    /// asked for, `searchable` and `linkAllowed`. What is seldom gone
    /// through is in functions of its own for that; the rest is one
    /// function: cut into its steps it was 2% of a `stat` slower in a
    /// release build, the steps inlined or not.)
    fn next(wk: *GivenWalker) (Error || error{Loop})!bool {
        if (wk.stepped) {
            wk.stepped = false;
            if (wk.found) |target_len| {
                if (!wk.follow) return false;
                if (wk.st.w.refused) return error.AccessDenied;
                if (wk.objects and wk.last and wk.st.w.magic) {
                    wk.at_object = true;
                    return false;
                }
                if (wk.last and !linkAllowed(wk.st, wk.text())) return error.AccessDenied;
                try wk.linkTaken(target_len);
            }
        }
        while (true) {
            const limit = if (wk.again) wk.again_to else wk.end;
            while (wk.r < limit and wk.area[wk.r] == '/') wk.r += 1;
            if (wk.r >= limit) {
                if (!wk.again) return false;
                wk.again = false;
                wk.r = wk.text_at;
                continue;
            }
            const start = wk.r;
            wk.r = nameEnd(wk.area[0..limit], start);
            const n = wk.r - start;
            const dir = wk.area[wk.base..][0..wk.len];
            if (wk.area[start] == '.' and (n == 1 or (n == 2 and wk.area[start + 1] == '.'))) {
                // `.` and `..`: of a directory, searched as for any name.
                if (wk.st.notdir) return error.NotDirectory;
                if (wk.st.mode == .nothing) return error.NotFound;
                if (wk.checked and wk.st.w.kind == .directory and !searchable(wk.st, dir, wk.from)) return error.AccessDenied;
                if (n == 2 and wk.len != 0) try wk.up();
                continue;
            }
            if (!wk.again) {
                if (n > NAME_MAX or wk.len + 1 + n > wk.most) return wk.tooLong(n);
                const to = wk.base + wk.len + 1;
                // (Written only where it is not there: a byte stored
                // just before the words around it are read, by the
                // hashes of the path and of the name, holds those reads
                // up, 2% of a `stat`.)
                if (wk.area[to - 1] != '/') wk.area[to - 1] = '/';
                if (to != start) std.mem.copyForwards(u8, wk.area[to..][0..n], wk.area[start..][0..n]);
            }
            wk.name_at = wk.len;
            wk.len += 1 + n;
            // What comes after the name: nothing (it is the last), only
            // `.` (the last that names something), or more.
            const after: After = if (wk.again) wk.afterAgain(limit) else afterName(wk.area[wk.r..wk.end]);
            wk.last = after == .last;
            const final = wk.last or after == .dots;
            if (wk.allowed) |a| if (!a.allows(a.ctx, wk.text())) return error.NotFound;
            if (wk.checked and wk.st.w.kind == .directory and !searchable(wk.st, dir, wk.from)) return error.AccessDenied;
            wk.follow = !wk.last or wk.follow_last;
            if (!wk.follow and wk.walked == null) return false;
            wk.in_kind = wk.st.w.kind;
            wk.in_handle = wk.st.w.handle;
            wk.in_parent = wk.st.last_parent;
            wk.in_dir = wk.st.last_dir;
            const crossed = wk.st.crossed(wk.text());
            // (A mount's own directory is one, whatever its path went by.)
            if (crossed) wk.st.notdir = false;
            if (final) wk.st.atLast(crossed, wk.walked);
            if (!crossed) {
                wk.rest = wk.area[wk.base + wk.st.skipped .. wk.base + wk.len];
                wk.name = wk.area[wk.base + wk.name_at + 1 .. wk.base + wk.len];
                wk.target = if (wk.follow) wk.scratch else wk.scratch[0..0];
                // (Before `.` and `..`, what the name is is wanted too:
                // they are of a directory.)
                wk.whole = (final and wk.walked != null) or after == .dot;
                wk.stepped = true;
                return true;
            }
        }
    }

    /// For `next`: the error of a name of `n` bytes that is too long, or
    /// makes the path so.
    ///
    /// (Linux's filesystems say so when the name is looked for: in a
    /// directory that is not there, nothing is.)
    noinline fn tooLong(wk: *const GivenWalker, n: usize) Error {
        if (n <= NAME_MAX) return error.NameTooLong;
        return if (wk.st.notdir) error.NotDirectory else if (wk.st.mode == .nothing) error.NotFound else error.NameTooLong;
    }

    /// For `next`: what comes after a name gone through again (`stand`),
    /// the names up to `limit` and then the text not yet read. Never
    /// the path's last: it is followed by the `..` that led back, at
    /// least.
    noinline fn afterAgain(wk: *const GivenWalker, limit: usize) After {
        if (wk.r < limit) return .name;
        return switch (afterName(wk.area[wk.text_at..wk.end])) {
            .last, .dots => .dots,
            else => |a| a,
        };
    }

    /// For `next`: the link just found (its target the first
    /// `target_len` bytes of `scratch`) taken, and the walk standing
    /// where its target is walked from. (A function of its own: seldom
    /// gone through, and its frame not under what `next` asks a
    /// filesystem.)
    noinline fn linkTaken(wk: *GivenWalker, target_len: usize) (Error || error{Loop})!void {
        wk.hops += 1;
        if (wk.hops > MAX_LINKS) return error.Loop;
        // A link where the walk went through a directory a moment ago:
        // its names changed beside the walk.
        if (wk.again) return error.NotFound;
        const put = try putTarget(wk.area, wk.scratch, wk.base, wk.name_at, wk.r, wk.end, target_len);
        wk.r = put.r;
        wk.end = put.end;
        wk.len = put.len;
        if (put.absolute) {
            wk.start = null;
            wk.st.begin("/");
        } else {
            // (A directory: its kind and its handle are all the walk
            // looks at.)
            wk.st.w = .{ .kind = wk.in_kind, .handle = wk.in_handle };
            wk.st.last_parent = wk.in_parent;
            wk.st.last_dir = wk.in_dir;
        }
    }

    /// `..`: the last name of the path walked so far taken off, and the
    /// walk standing in the directory above (`stand`).
    fn up(wk: *GivenWalker) Error!void {
        wk.len = std.mem.lastIndexOfScalar(u8, wk.area[wk.base..][0..wk.len], '/') orelse 0;
        if (wk.allowed) |a| if (!a.allows(a.ctx, wk.text())) return error.NotFound;
        // (No longer at or below the directory the walk began at.)
        if (wk.start) |f| if (f.len != 1 and wk.len < f.len) {
            wk.start = null;
        };
        wk.stand();
    }

    fn done(wk: *GivenWalker) []const u8 {
        if (wk.walked) |w| {
            wk.st.tell(w);
            w.object = wk.at_object;
            w.moves = wk.dir_moves;
        }
        return wk.text();
    }
};

/// For `walkGiven`: what comes after a name in the text `rest`.
const After = enum(u8) {
    /// Nothing, or slashes: the name is the path's last.
    last,
    /// Only `.`: the name is the last that names something.
    dots,
    /// `.` or `..`, and more after.
    dot,
    /// A name.
    name,
};

/// (A function of its own, and a plain loop: mostly a slash and the
/// first byte of the next name are all it reads.)
noinline fn afterName(rest: []const u8) After {
    var i: usize = 0;
    var dots = false;
    while (true) {
        while (i < rest.len and rest[i] == '/') i += 1;
        if (i == rest.len) return if (dots) .dots else .last;
        if (rest[i] != '.') return if (dots) .dot else .name;
        const end = nameEnd(rest, i);
        if (end - i > 2 or (end - i == 2 and rest[i + 1] != '.')) return if (dots) .dot else .name;
        if (end - i == 2) return .dot;
        dots = true;
        i = end;
    }
}

/// What `putTarget` made of the path: where the text is read on, where
/// it ends, and how long the path walked so far is.
const Put = struct { r: usize, end: usize, len: usize, absolute: bool };

/// For `walkGiven`: the target of the link just found (the first
/// `target_len` bytes of `scratch`) put before the text not yet walked
/// (`area[r..end]`), which is moved up if the target does not fit in
/// what was read already; the path walked so far is the directory the
/// link is in (`dir_len` bytes), or the root for a target that begins
/// with a slash. Its own function, not inlined, as `spliceTarget`.
noinline fn putTarget(area: []u8, scratch: []const u8, base: usize, dir_len: usize, r: usize, end: usize, target_len: usize) Error!Put {
    // (A link to nothing leads nowhere, as Linux's.)
    if (target_len == 0) return error.NotFound;
    if (target_len > scratch.len) return error.NameTooLong;
    const absolute = scratch[0] == '/';
    const len = if (absolute) 0 else dir_len;
    // The first place its bytes can be: after the path walked so far
    // and the slash its first name is written behind.
    const least = base + len + @intFromBool(!absolute);
    var at = least;
    var new_end = end;
    if (r >= least + target_len) {
        at = r - target_len;
    } else {
        const by = least + target_len - r;
        if (end + by > area.len) return error.NameTooLong;
        std.mem.copyBackwards(u8, area[r + by .. end + by], area[r..end]);
        new_end = end + by;
    }
    @memcpy(area[at..][0..target_len], scratch[0..target_len]);
    return .{ .r = at, .end = new_end, .len = len, .absolute = absolute };
}

/// For `walkGiven`, as `followable` for `walk`: whether the link at
/// `at`, the path walked so far, which is the last name of the path,
/// may be followed (`Checks.may_follow`).
noinline fn linkAllowed(st: *const Walk, at: []const u8) bool {
    if (checks == null) return true;
    const s = st.slot orelse return true;
    const cut = std.mem.lastIndexOfScalar(u8, at, '/') orelse 0;
    const start = @min(st.skipped, cut);
    const dir = attrsIn(&s.mount.fs, st.last_dir, if (start == cut) "/" else at[start..cut], true);
    if (dir.mode & 0o1002 != 0o1002) return true;
    return linkOwnerAllowed(st, at, dir);
}

/// For `linkAllowed`: by the link's owner.
noinline fn linkOwnerAllowed(st: *const Walk, at: []const u8, dir: Attrs) bool {
    const s = st.slot orelse return true;
    return checks.?.may_follow(dir, attrsIn(&s.mount.fs, 0, at[@min(st.skipped, at.len)..], false).uid);
}

/// For `walk`: the link that is `out[0..end]` of the path
/// `out[0..len]` replaced by its target (the first `target_len` bytes of
/// `scratch`), the rest of the path after it, made plain again in `out`;
/// the new length. Its own function, not inlined: its temporaries stay
/// out of the frame that is on the stack while a link is read, which for
/// a filesystem on a disk is the deepest the kernel's stack goes.
///
/// In a view with a root of its own (`root_len`: the bytes of the path
/// that are the root's; 0: none), the directory the link is in is taken
/// from that root, and so is what comes out: the next pass makes it the
/// path it is (`underRoot`).
noinline fn spliceTarget(out: []u8, scratch: []u8, end: usize, len: usize, target_len: usize, root_len: usize) Error!usize {
    const dir_end = std.mem.lastIndexOfScalar(u8, out[0..end], '/').?;
    // The directory the link is in, from the view's root.
    // (A link in the root's own path, made since the view was: what it
    // points to has no meaning in the view.)
    if (root_len != 0 and end <= root_len) return error.NotFound;
    const tail = out[root_len..dir_end];
    const rest = out[end..len];
    if (target_len + rest.len > scratch.len) return error.NameTooLong;
    const target = scratch[0..target_len];
    @memcpy(scratch[target.len..][0..rest.len], rest);
    const joined = scratch[0 .. target.len + rest.len];
    // `normalize` writes `out` while reading the base from it: the base is
    // copied first, behind the joined path.
    const base_len = tail.len;
    if (joined.len + base_len > scratch.len) return error.NameTooLong;
    const base = scratch[joined.len..][0..base_len];
    @memcpy(base, tail);
    const plain = try normalize(out, if (base_len == 0) "/" else base, if (joined.len == 0) "." else joined);
    return plain.len;
}

/// For `walk` in a view with a root of its own: the path in
/// `out[0..len]`, given from the root `root`, made the path it is (the
/// root's path before it), its new length. A function of its own, out of
/// the walk's frame.
noinline fn underRoot(root: []const u8, out: []u8, len: usize) Error!usize {
    const rest = if (len == 1) 0 else len;
    if (root.len + rest > out.len) return error.NameTooLong;
    std.mem.copyBackwards(u8, out[root.len..][0..rest], out[0..rest]);
    @memcpy(out[0..root.len], root);
    return root.len + rest;
}

/// Make an absolute, normalized path of `path` in `out`: relative to the
/// directory `base` (itself normalized) unless it starts with a slash,
/// with "." and empty parts dropped and ".." taking the part before it
/// away (at the root it does nothing). The result has no slash at its
/// end; the root is "/".
///
/// `error.NotFound` for an empty path, as Linux has it;
/// `error.NameTooLong` if the result does not fit `out` or a part is
/// longer than `NAME_MAX`.
pub fn normalize(out: []u8, base: []const u8, path: []const u8) Error![]const u8 {
    if (path.len == 0) return error.NotFound;
    var len: usize = 0;
    if (path[0] != '/' and base.len > 1) {
        if (base.len > out.len) return error.NameTooLong;
        @memcpy(out[0..base.len], base);
        len = base.len;
    }
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            len = std.mem.lastIndexOfScalar(u8, out[0..len], '/') orelse 0;
            continue;
        }
        if (part.len > NAME_MAX or len + 1 + part.len > out.len) return error.NameTooLong;
        out[len] = '/';
        @memcpy(out[len + 1 ..][0..part.len], part);
        len += 1 + part.len;
    }
    if (len == 0) {
        if (out.len == 0) return error.NameTooLong;
        out[0] = '/';
        len = 1;
    }
    return out[0..len];
}

/// Read up to `buf.len` bytes from `node` starting at `offset`. Returns the
/// number of bytes read, or 0 if `offset` is at or beyond the end of the file.
pub fn read(node: *const Node, offset: u64, buf: []u8) usize {
    return node.ops.read(node, offset, buf);
}

/// `read`, with the error of a file whose reads can fail (`error.Io`).
pub fn readChecked(node: *const Node, offset: u64, buf: []u8) Error!usize {
    const f = node.ops.read_checked orelse return node.ops.read(node, offset, buf);
    return f(node, offset, buf);
}

/// What a read straight into user memory did (`Ops.read_user`).
pub const UserRead = struct { n: usize, stopped: bool = false };

/// `Ops.read_user`: up to `len` bytes from `offset` into user memory at
/// `addr` without a buffer between, stopped at a page that would fault;
/// for a file that cannot, stopped at once.
pub fn readUser(node: *const Node, offset: u64, addr: u64, len: usize) Error!UserRead {
    const f = node.ops.read_user orelse return .{ .n = 0, .stopped = true };
    return f(node, offset, addr, len);
}

/// The root filesystem as it is now, for a caller that lays another over
/// it (`fs/overlay.zig`) and knows it stays: the kernel's own, at boot.
/// Null before there is one.
pub fn rootFs() ?Fs {
    return fsMountedAt("/");
}

/// What `/proc/mounts` and `/proc/self/mountinfo` say of a mount
/// (`eachMount`).
pub const MountLine = struct {
    /// Its id: its slot's place in the table, from 1.
    id: u32,
    /// The id of the mount its mount point is in; 0 for the root's.
    parent: u32,
    /// Its device number (`devOfSlot`).
    dev: u32,
    /// Where it is mounted, and its filesystem's type and device
    /// (`Fs.kind`, `Fs.device`): good for the call only.
    path: []const u8,
    kind: []const u8,
    device: []const u8,
    /// Nothing can be changed through it: its filesystem cannot be, or
    /// the mount is read-only (`flags`).
    read_only: bool,
    /// Its filesystem cannot be changed (Linux's superblock's `ro`).
    fs_read_only: bool,
    /// The mount's own flags (`MountFlags`).
    flags: MountFlags,
    /// Where its own directory is in its filesystem: `/`, but for a
    /// bind of a directory (`bind`). Good for the call only.
    root: []const u8 = "/",
};

/// `f(ctx, line)` for every mount in the caller's table, a mount before
/// those mounted in it (the root first), each held meanwhile.
pub fn eachMount(ctx: anytype, f: fn (@TypeOf(ctx), *const MountLine) error{OutOfMemory}!void) error{OutOfMemory}!void {
    return eachMountIn(callerTable(), ctx, f);
}

/// `eachMount` of the table `table` (a process's, for its
/// `/proc/<pid>/mounts`). What `f` is called under is this frame alone,
/// with the set and a line in it: the mounts are held, each line made and
/// the mounts let go by functions that are not on the stack by then.
pub fn eachMountIn(table: *const mounttable.Table, ctx: anytype, f: fn (@TypeOf(ctx), *const MountLine) error{OutOfMemory}!void) error{OutOfMemory}!void {
    var set: MountSet = .{};
    holdMounts(table, &set);
    defer unholdMounts(&set);
    for (set.order[0..set.n]) |at| {
        // (A bind's own directory, in memory given back after the call.)
        const room = rootRoom(at);
        defer if (room) |r| dirs.allocator().?.free(r);
        var line: MountLine = undefined;
        mountLine(at, set.held, room, &line);
        try f(ctx, &line);
    }
}

/// The mounts `eachMountIn` holds: a bit each, the count each hold is on,
/// and their places in order of depth (small: the frame is the same
/// whatever the table's size brings).
const MountSet = struct {
    held: u32 = 0,
    stripes: [MAX_MOUNTS]u8 = undefined,
    order: [MAX_MOUNTS]u8 = undefined,
    n: usize = 0,
};

/// The mounts of `table` held, into `set`.
noinline fn holdMounts(table: *const mounttable.Table, set: *MountSet) void {
    var live: LiveSlots = .{ .left = points.live() & table.members.load(.acquire) };
    while (live.next()) |s| {
        const p = pin(s) orelse continue;
        const i = slotIndex(s);
        // (Out of the table since it was read: left out.)
        if (table.members.load(.seq_cst) & @as(u32, 1) << @intCast(i) == 0) {
            p.done();
            continue;
        }
        set.held |= @as(u32, 1) << @intCast(i);
        set.stripes[i] = @intCast(p.stripe);
        // In order of depth: a mount point is deeper than the one it is in
        // (the root's, "/", the least deep).
        const d = if (s.mount.path.len == 1) 0 else depth(s.mount.path);
        var j = set.n;
        while (j > 0 and depth(slots[set.order[j - 1]].mount.path) > d) : (j -= 1) set.order[j] = set.order[j - 1];
        set.order[j] = @intCast(i);
        set.n += 1;
    }
}

/// The mounts of `set` let go.
noinline fn unholdMounts(set: *const MountSet) void {
    var left = set.held;
    while (left != 0) : (left &= left - 1) unpin(&slots[@ctz(left)], set.stripes[@ctz(left)]);
}

/// Memory for the own directory of the mount in slot `i`, if it is a
/// bind's (null for any other, and without memory): the caller's to free
/// (`dirs.allocator`).
noinline fn rootRoom(i: usize) ?[]u8 {
    if (boundOf(i) == null) return null;
    const gpa = dirs.allocator() orelse return null;
    return gpa.alloc(u8, ROOT_MAX) catch null;
}

/// What is said of the mount in slot `i`, one of the held ones (`held`),
/// into `line`; its own directory in `room`, if there is any.
noinline fn mountLine(i: usize, held: u32, room: ?[]u8, line: *MountLine) void {
    const m = &slots[i].mount;
    // The mount it is in: the one at the longest path it is within.
    var parent: u32 = 0;
    var parent_len: usize = 0;
    var others = held;
    while (others != 0) : (others &= others - 1) {
        const k: usize = @ctz(others);
        const other = &slots[k].mount;
        if (k == i or !within(m.path, other.path) or other.path.len > m.path.len) continue;
        if (std.mem.eql(u8, other.path, m.path)) continue;
        if (parent == 0 or other.path.len > parent_len) {
            parent = @intCast(k + 1);
            parent_len = other.path.len;
        }
    }
    const fs_read_only = m.fs.create == null and m.fs.mkdir == null;
    const flags = flagsOfSlot(&slots[i]);
    const root = if (room) |r| rootIn(i, r) orelse "/" else "/";
    line.* = .{ .id = @intCast(i + 1), .parent = parent, .dev = devOfMount(m, i), .path = m.path, .kind = m.fs.kind, .device = m.fs.device, .read_only = fs_read_only or flags.read_only, .fs_read_only = fs_read_only, .flags = flags, .root = root };
}

/// The filesystem mounted at `path` itself, for a caller that knows it
/// stays (`rootFs`).
pub fn fsMountedAt(path: []const u8) ?Fs {
    const p = mountAt(path) orelse return null;
    defer p.done();
    return p.mount().fs;
}

/// Where the text of the path the mount at `path` (in the caller's
/// table) was mounted with is: the mounter's memory, by which a mounter
/// tells its own mount from another's at the same path. Only compared.
pub fn mountTextAt(path: []const u8) ?[*]const u8 {
    const p = mountAt(path) orelse return null;
    defer p.done();
    return p.mount().path.ptr;
}

/// How many slots of the table hold a mount, in any table or none: for
/// tests, which count what is left once views end.
pub fn slotsInUse() usize {
    return @popCount(points.live());
}
