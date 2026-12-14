//! The permission checks of the system calls: who may read, write, run
//! and search a file or directory, and make and remove names in a
//! directory, by the calling thread's credentials, as Linux decides it
//! (`cred.permission`, its `generic_permission`; `cred.mayUnlinkIn`, its
//! `check_sticky`). Views and rights are asked besides, and can only
//! refuse more (`docs/decisions.md`, "Two layers").
//!
//! Each kind of call is checked in one place, on the object the walk of
//! its path came to: the walk itself checks the search permission of
//! every directory it goes through (`vfs.Checks`, given to the VFS by
//! `init`); `open` the file or directory it opens and, for one it makes,
//! the directory it is made in; `execve` the program and its interpreter
//! (`mayRun`); the calls that make, remove and rename names the
//! directories they change (`mayMakeIn`, `mayRemoveFrom`).
//!
//! Besides the bits: what only an owner may do (`O_NOATIME`:
//! `mayNoatime`), Debian's `fs.protected_hardlinks` and
//! `protected_symlinks`, always on (`mayLink`; the walk asks `mayFollow`
//! of a link at a path's end in a sticky directory others may write),
//! and who may read what `/proc` shows only to a tracer
//! (`mayTraceRead`, ptrace(2)'s access mode check).
//!
//! A thread whose capabilities allow a check whatever the file's bits
//! (user 0 with its capabilities: `cred.allowedAnyway`) is asked nothing
//! of the file: no metadata is read for it, and its walks check nothing
//! but a link at a path's end in such a sticky directory, which Linux
//! refuses user 0 too. A kernel thread is never checked.
//!
//! The checks go by the thread's credentials, or by those it checks by
//! for the rest of a system call (`Thread.checks_by`: `access` asks by
//! its real IDs, `cred.forAccess`).

const std = @import("std");
const cred = @import("cred.zig");
const thread = @import("thread.zig");
const vfs = @import("vfs.zig");

pub const MAY_EXEC = cred.MAY_EXEC;
pub const MAY_WRITE = cred.MAY_WRITE;
pub const MAY_READ = cred.MAY_READ;

/// The walks check the directories they go through from now on. Once,
/// at boot.
pub fn init() void {
    vfs.useChecks(.{ .needed = walkChecked, .may_search = maySearch, .may_follow = mayFollow });
}

/// The credentials the calling thread's permission checks go by.
pub fn credNow() *const cred.Cred {
    const me = thread.current();
    return me.checks_by orelse &me.cred;
}

/// The calling thread as its permission checks see it.
pub fn whoNow() cred.Who {
    const me = thread.current();
    return .{ .cred = me.checks_by orelse &me.cred, .groups = if (me.groups) |g| g.ids else &.{} };
}

/// Whether the calling thread is checked at all: a kernel thread is not.
fn checked() bool {
    return thread.current().process != null;
}

/// `vfs.Checks.needed`: whether a walk is to check the directories it
/// goes through for the calling thread.
fn walkChecked() bool {
    return checked() and !cred.allowedAnyway(credNow(), MAY_EXEC, true);
}

/// `vfs.Checks.may_search`.
fn maySearch(a: vfs.Attrs) bool {
    return cred.permission(whoNow(), attrs(a), MAY_EXEC, true);
}

fn attrs(a: vfs.Attrs) cred.Attrs {
    return .{ .mode = a.mode, .uid = a.uid, .gid = a.gid };
}

/// Whether the calling thread may do `mask` to what has `a`, a directory
/// if `dir`.
pub fn may(a: vfs.Attrs, mask: u32, dir: bool) bool {
    return cred.permission(whoNow(), attrs(a), mask, dir);
}

/// Whether the calling thread may do `mask` to anything, a directory if
/// `dir`, whatever its bits: nothing of it need be read.
pub fn mayAnyway(mask: u32, dir: bool) bool {
    return !checked() or cred.allowedAnyway(credNow(), mask, dir);
}

/// Whether the calling thread may do `mask` to the file `node`.
pub fn mayFile(node: *const vfs.Node, mask: u32) bool {
    if (mayAnyway(mask, false)) return true;
    return may(vfs.attrsOfNode(node), mask, false);
}

/// Whether the calling thread may run the file `node` (`execve`, and
/// the interpreters it reads): an execute bit for it, and with
/// `CAP_DAC_OVERRIDE` any of the three, as Linux's, user 0 too. A file
/// whose filesystem keeps no modes may be run.
pub fn mayRun(node: *const vfs.Node) bool {
    if (!checked()) return true;
    if (vfs.modeOfNode(node) == null) return true;
    return may(vfs.attrsOfNode(node), MAY_EXEC, false);
}

/// Whether the calling thread may do `mask` to the directory at `path`
/// (a walk's answer, `walked` its walk's).
pub fn mayDir(path: []const u8, walked: ?*const vfs.Walked, mask: u32) bool {
    if (mayAnyway(mask, true)) return true;
    const a = vfs.attrsWalked(path, walked, true) orelse return true;
    return may(a, mask, true);
}

/// Whether the calling thread may make a name at `path` (a walk's
/// answer, `walked` its walk's) in the directory it is in: write and
/// search it (Linux's `may_create`).
pub fn mayMakeIn(path: []const u8, walked: ?*const vfs.Walked) bool {
    if (mayAnyway(MAY_WRITE | MAY_EXEC, true)) return true;
    const a = vfs.parentAttrs(path, walked) orelse return true;
    return may(a, MAY_WRITE | MAY_EXEC, true);
}

/// Whether the calling thread counts as the owner of anything, for what
/// only an owner may do (`O_NOATIME`, a hard link to any file): with
/// `CAP_FOWNER`, and nothing of the file need be read.
pub fn ownerAnyway() bool {
    return !checked() or cred.capable(credNow(), .fowner);
}

/// Whether the calling thread may open with `O_NOATIME` what `owner`
/// owns (open(2): "the effective UID of the caller", its filesystem one,
/// "did not match the owner of the file and the caller was not
/// privileged", `EPERM`; Linux's `inode_owner_or_capable`).
pub fn mayNoatime(owner: u32) bool {
    return !checked() or cred.ownerOrCapable(credNow(), owner);
}

/// Whether the calling thread may make a hard link to the regular file
/// that has `a` (`fs.protected_hardlinks`, `cred.mayLink`); a caller with
/// `CAP_FOWNER` need not ask (`ownerAnyway`).
pub fn mayLink(a: vfs.Attrs) bool {
    return !checked() or cred.mayLink(whoNow(), attrs(a), true);
}

/// `vfs.Checks.may_follow`: whether the calling thread may follow a link
/// owned by `link_owner` that is the last name of a path, in a directory
/// of `dir` (`fs.protected_symlinks`, `cred.mayFollowLink`). The kernel's
/// own walks follow any.
fn mayFollow(dir: vfs.Attrs, link_owner: u32) bool {
    if (!checked()) return true;
    return cred.mayFollowLink(credNow(), attrs(dir), link_owner);
}

/// Whether the calling thread may read what `/proc` shows of the process
/// whose credentials are `target` only to who may trace it (`same`: its
/// own process; `dumpable`: `PR_GET_DUMPABLE` is 1), as `cred.mayTraceRead`
/// says. The kernel's own threads may.
pub fn mayTraceRead(target: *const cred.Cred, same: bool, dumpable: bool) bool {
    if (!checked()) return true;
    return cred.mayTraceRead(credNow(), target, same, dumpable);
}

/// What a name to be removed or renamed away names, for
/// `mayRemoveFrom`: a directory, or anything else.
pub const Victim = enum { directory, other };

/// What `mayRemoveFrom` says: yes; no, the directory may not be written
/// and searched (Linux's `EACCES`); or no, it is sticky and the caller
/// owns neither it nor the name's file (`EPERM`).
pub const Removal = enum { yes, denied, sticky };

/// Whether the calling thread may remove the name at `path` (a walk's
/// answer, `walked` its walk's), or rename it away, from the directory it
/// is in (Linux's `may_delete`): write and search that directory, and in
/// one with the sticky bit be the owner of what the name names or of the
/// directory, or have `CAP_FOWNER`.
pub fn mayRemoveFrom(path: []const u8, walked: ?*const vfs.Walked, victim: Victim) Removal {
    if (!checked()) return .yes;
    const c = credNow();
    const unchecked = cred.allowedAnyway(c, MAY_WRITE | MAY_EXEC, true);
    // With both, nothing of the directory or the name is read.
    if (unchecked and cred.capable(c, .fowner)) return .yes;
    const dir = vfs.parentAttrs(path, walked) orelse return .yes;
    if (!unchecked and !may(dir, MAY_WRITE | MAY_EXEC, true)) return .denied;
    if (dir.mode & cred.S_ISVTX == 0) return .yes;
    return if (cred.mayUnlinkIn(c, attrs(dir), ownerOf(path, walked, victim))) .yes else .sticky;
}

/// The owner of what `path` names (`mayRemoveFrom`): a file's by its
/// node, the rest by the walk's answer.
fn ownerOf(path: []const u8, walked: ?*const vfs.Walked, victim: Victim) u32 {
    if (victim == .other) if (walked) |w| if (w.kind == .file) {
        const node = vfs.lookupWalked(path, w) orelse return 0;
        defer vfs.release(&node);
        return vfs.attrsOfNode(&node).uid;
    };
    const a = vfs.attrsWalked(path, walked, victim == .directory) orelse return 0;
    return a.uid;
}
