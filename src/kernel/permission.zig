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
//! A thread whose capabilities allow a check whatever the file's bits
//! (user 0 with its capabilities: `cred.allowedAnyway`) is asked nothing
//! of the file: no metadata is read for it, and its walks check nothing.
//! A kernel thread is never checked.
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
    vfs.useChecks(.{ .needed = walkChecked, .may_search = maySearch });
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
