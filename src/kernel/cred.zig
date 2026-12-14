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
//! IDs on the way. A privilege is asked for by its capability (`Cap`),
//! which a thread has when it is in its effective set (`capable`).
//!
//! The capabilities are Linux's five sets of each thread (capabilities(7)):
//! permitted, effective, inheritable, bounding and ambient, and the
//! secure bits; changed by the `set*id` calls (`withUids`, `withFsuid`),
//! by `execve` (`exec`), by `capset` and by `prctl` (`dropBound`,
//! `setSecurebits`, `setKeepcaps`, `changeAmbient`), each by
//! `security/commoncap.c`'s rule. User 0 starts with every capability;
//! a program a process of user 0 runs gets the bounding set again
//! (`exec`), and one of another user gets only its ambient set. Files
//! carry no capabilities yet (`security.capability`); their
//! set-user-ID and set-group-ID bits give the program their owner and
//! group (`exec`, Linux's `bprm_fill_uid`), and a write or a `chown`
//! clears them (`privsRemovedByWrite`, `privsRemovedByChown`).
//!
//! Who may read, write, run and search a file or directory is Linux's
//! `generic_permission` (`permission`): the owner's, the group's or the
//! others' bits, by the filesystem user and group and the supplementary
//! groups, and `CAP_DAC_OVERRIDE` and `CAP_DAC_READ_SEARCH`; who may
//! remove a name from a sticky directory is `mayUnlinkIn`; `access`
//! asks by the real IDs (`forAccess`). Debian's protected links are
//! `mayLink` and `mayFollowLink`; who may read what `/proc` shows only to
//! a tracer is `mayTraceRead`.
//!
//! Only the logic is here, with no kernel dependencies (tested on the
//! host, exhaustively over small sets of IDs and capabilities against
//! models written from the man pages, `tests/host/cred_test.zig`);
//! `process.zig` keeps a process's credentials and `syscall.zig` asks.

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

/// A set of capabilities: bit `n` is capability `n` (`Cap`), as Linux's
/// `kernel_cap_t`.
pub const Caps = u64;

/// The highest capability Linux 6.1 knows (`CAP_LAST_CAP`,
/// `/proc/sys/kernel/cap_last_cap`).
pub const LAST_CAP = 40;

/// Every capability (`CAP_FULL_SET`, `CAP_VALID_MASK`).
pub const ALL_CAPS: Caps = (@as(Caps, 1) << (LAST_CAP + 1)) - 1;

/// The secure bits (`include/uapi/linux/securebits.h`): each with a bit
/// above it that locks it.
pub const SECURE = struct {
    /// User 0 gets no capabilities from `execve` for being user 0.
    pub const NOROOT: u32 = 1 << 0;
    pub const NOROOT_LOCKED: u32 = 1 << 1;
    /// The `set*id` calls leave the capabilities alone.
    pub const NO_SETUID_FIXUP: u32 = 1 << 2;
    pub const NO_SETUID_FIXUP_LOCKED: u32 = 1 << 3;
    /// The permitted set kept when no ID is 0 any more
    /// (`PR_SET_KEEPCAPS`); cleared by `execve`.
    pub const KEEP_CAPS: u32 = 1 << 4;
    pub const KEEP_CAPS_LOCKED: u32 = 1 << 5;
    /// No capability raised into the ambient set.
    pub const NO_CAP_AMBIENT_RAISE: u32 = 1 << 6;
    pub const NO_CAP_AMBIENT_RAISE_LOCKED: u32 = 1 << 7;
    pub const ALL_BITS: u32 = 0x55;
    pub const ALL_LOCKS: u32 = 0xAA;
};

/// A thread's users, groups and capabilities. Its supplementary groups
/// are kept apart (`Groups`), shared by the threads that have the same.
/// 80 bytes, copied into each thread (Linux's `struct cred`, shared by
/// reference, is above 150).
pub const Cred = struct {
    uid: Ids = .{ 0, 0, 0, 0 },
    gid: Ids = .{ 0, 0, 0, 0 },
    /// What it may make effective (`CapPrm`).
    permitted: Caps = ALL_CAPS,
    /// What it has now (`CapEff`): what `capable` asks.
    effective: Caps = ALL_CAPS,
    /// What a program it runs may keep (`CapInh`).
    inheritable: Caps = 0,
    /// The most a program it runs gets as user 0 (`CapBnd`).
    bounding: Caps = ALL_CAPS,
    /// What a program it runs gets whoever it is (`CapAmb`): always
    /// within the permitted and the inheritable set.
    ambient: Caps = 0,
    /// `SECURE`'s bits.
    securebits: u32 = 0,
    /// `PR_SET_NO_NEW_PRIVS`: no program it runs gets more than it has.
    /// Linux keeps it with the thread, not the credentials; each thread
    /// has its own here too, kept across `execve` and given to the
    /// threads and children it makes.
    no_new_privs: bool = false,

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

/// Linux's capabilities, by their numbers (`include/uapi/linux/
/// capability.h`).
pub const Cap = enum(u6) {
    chown = 0,
    dac_override = 1,
    dac_read_search = 2,
    fowner = 3,
    fsetid = 4,
    kill = 5,
    setgid = 6,
    setuid = 7,
    setpcap = 8,
    linux_immutable = 9,
    net_bind_service = 10,
    net_broadcast = 11,
    net_admin = 12,
    net_raw = 13,
    ipc_lock = 14,
    ipc_owner = 15,
    sys_module = 16,
    sys_rawio = 17,
    sys_chroot = 18,
    sys_ptrace = 19,
    sys_pacct = 20,
    sys_admin = 21,
    sys_boot = 22,
    sys_nice = 23,
    sys_resource = 24,
    sys_time = 25,
    sys_tty_config = 26,
    mknod = 27,
    lease = 28,
    audit_write = 29,
    audit_control = 30,
    setfcap = 31,
    mac_override = 32,
    mac_admin = 33,
    syslog = 34,
    wake_alarm = 35,
    block_suspend = 36,
    audit_read = 37,
    perfmon = 38,
    bpf = 39,
    checkpoint_restore = 40,
};

/// The set of `cap` alone.
pub fn bit(cap: Cap) Caps {
    return @as(Caps, 1) << @backingInt(cap);
}

/// Whether `n` is a capability's number (`cap_valid`).
pub fn validCap(n: u64) bool {
    return n <= LAST_CAP;
}

/// The capabilities of the files, which Linux takes from the effective
/// set when the filesystem user stops being 0 and gives back from the
/// permitted one when it is 0 again (`CAP_FS_SET`).
pub const FS_CAPS: Caps = bit(.chown) | bit(.mknod) | bit(.dac_override) | bit(.dac_read_search) |
    bit(.fowner) | bit(.fsetid) | bit(.mac_override) | bit(.linux_immutable);

/// Whether a thread with `c` has `cap`: it is in its effective set
/// (Linux's `capable`, in the one user namespace there is).
pub fn capable(c: *const Cred, cap: Cap) bool {
    return c.effective & bit(cap) != 0;
}

/// Whether `a` is within `b`.
fn within(a: Caps, b: Caps) bool {
    return a & ~b == 0;
}

/// `c` with its users `uid`, as `setuid`, `setreuid` and `setresuid`
/// change them, and its capabilities changed with them (capabilities(7),
/// "Effect of user ID changes on capabilities"; Linux's
/// `cap_emulate_setxuid`): when none of the real, effective and saved
/// users is 0 any more, the permitted and effective sets are cleared
/// (not with `SECURE.KEEP_CAPS`) and the ambient one always; an effective
/// user that stops being 0 clears the effective set, one that becomes 0
/// makes it the permitted one. Nothing with `SECURE.NO_SETUID_FIXUP`. The
/// filesystem user is taken as it comes and changes no capability here.
pub fn withUids(old: *const Cred, uid: Ids) Cred {
    var new = old.*;
    new.uid = uid;
    if (old.securebits & SECURE.NO_SETUID_FIXUP != 0) return new;
    if (held(old.uid, 0) and !held(uid, 0)) {
        if (old.securebits & SECURE.KEEP_CAPS == 0) {
            new.permitted = 0;
            new.effective = 0;
        }
        new.ambient = 0;
    }
    if (old.uid[EFFECTIVE] == 0 and uid[EFFECTIVE] != 0) new.effective = 0;
    if (old.uid[EFFECTIVE] != 0 and uid[EFFECTIVE] == 0) new.effective = new.permitted;
    return new;
}

/// `c` with its filesystem user `fsuid` (`setfsuid`): one that stops
/// being 0 takes the files' capabilities from the effective set, one
/// that becomes 0 gives back those of them that are permitted (Linux's
/// `cap_task_fix_setuid`, `LSM_SETID_FS`). Nothing with
/// `SECURE.NO_SETUID_FIXUP`.
pub fn withFsuid(old: *const Cred, fsuid: u32) Cred {
    var new = old.*;
    new.uid[FS] = fsuid;
    if (old.securebits & SECURE.NO_SETUID_FIXUP != 0) return new;
    if (old.uid[FS] == 0 and fsuid != 0) new.effective &= ~FS_CAPS;
    if (old.uid[FS] != 0 and fsuid == 0) new.effective |= new.permitted & FS_CAPS;
    return new;
}

/// `capset` of the calling thread's own sets (Linux's `cap_capset`), the
/// capabilities above `LAST_CAP` dropped first: `error.NotPermitted`
/// for an inheritable set beyond the old inheritable and permitted ones
/// (without `CAP_SETPCAP`) or beyond the old inheritable and bounding
/// ones (with it too), a permitted set beyond the old one, or an
/// effective set beyond the new permitted one. The ambient set keeps
/// what is still both permitted and inheritable.
pub fn capset(old: *const Cred, effective: Caps, permitted: Caps, inheritable: Caps) Error!Cred {
    const e = effective & ALL_CAPS;
    const p = permitted & ALL_CAPS;
    const i = inheritable & ALL_CAPS;
    if (!capable(old, .setpcap) and !within(i, old.inheritable | old.permitted)) return error.NotPermitted;
    if (!within(i, old.inheritable | old.bounding)) return error.NotPermitted;
    if (!within(p, old.permitted)) return error.NotPermitted;
    if (!within(e, p)) return error.NotPermitted;
    var new = old.*;
    new.effective = e;
    new.permitted = p;
    new.inheritable = i;
    new.ambient &= p & i;
    return new;
}

/// `PR_CAPBSET_DROP`: `cap` out of the bounding set, with `CAP_SETPCAP`
/// (`error.NotPermitted`, asked first) and a capability's number
/// (`error.Invalid`).
pub fn dropBound(old: *const Cred, cap: u64) Error!Cred {
    if (!capable(old, .setpcap)) return error.NotPermitted;
    if (!validCap(cap)) return error.Invalid;
    var new = old.*;
    new.bounding &= ~(@as(Caps, 1) << @intCast(cap));
    return new;
}

/// `PR_SET_SECUREBITS`: `error.NotPermitted` for a locked bit changed, a
/// lock taken off, a bit Linux does not know, or a caller without
/// `CAP_SETPCAP` (Linux's `cap_task_prctl`).
pub fn setSecurebits(old: *const Cred, bits: u64) Error!Cred {
    const locks: u64 = old.securebits & SECURE.ALL_LOCKS;
    if ((locks >> 1) & (old.securebits ^ bits) != 0 or
        locks & ~bits != 0 or
        bits & ~@as(u64, SECURE.ALL_LOCKS | SECURE.ALL_BITS) != 0 or
        !capable(old, .setpcap)) return error.NotPermitted;
    var new = old.*;
    new.securebits = @intCast(bits);
    return new;
}

/// `PR_SET_KEEPCAPS`: `SECURE.KEEP_CAPS` set (1) or cleared (0); any
/// other value is `error.Invalid`, a locked bit `error.NotPermitted`.
/// No privilege is needed.
pub fn setKeepcaps(old: *const Cred, on: u64) Error!Cred {
    if (on > 1) return error.Invalid;
    if (old.securebits & SECURE.KEEP_CAPS_LOCKED != 0) return error.NotPermitted;
    var new = old.*;
    if (on == 1) new.securebits |= SECURE.KEEP_CAPS else new.securebits &= ~SECURE.KEEP_CAPS;
    return new;
}

/// `PR_CAP_AMBIENT`'s operations (its second argument).
pub const AMBIENT = struct {
    pub const IS_SET = 1;
    pub const RAISE = 2;
    pub const LOWER = 3;
    pub const CLEAR_ALL = 4;
};

/// What `PR_CAP_AMBIENT` answers: whether a capability is in the ambient
/// set (`IS_SET`), or the credentials it makes.
pub const AmbientResult = union(enum) { is_set: bool, cred: Cred };

/// `PR_CAP_AMBIENT` with `op`, `cap` and the arguments after them
/// (`rest`, which must be 0): `CLEAR_ALL` (with `cap` 0 too) empties the
/// ambient set; `IS_SET` asks; `RAISE` adds a capability both permitted
/// and inheritable (`error.NotPermitted` otherwise, or with
/// `SECURE.NO_CAP_AMBIENT_RAISE`); `LOWER` takes one out.
/// `error.Invalid` for another `op`, a number that is no capability, or
/// arguments left over (Linux's `cap_task_prctl`).
pub fn changeAmbient(old: *const Cred, op: u64, cap: u64, rest: u64) Error!AmbientResult {
    var new = old.*;
    if (op == AMBIENT.CLEAR_ALL) {
        if (cap | rest != 0) return error.Invalid;
        new.ambient = 0;
        return .{ .cred = new };
    }
    if (!validCap(cap) or rest != 0) return error.Invalid;
    const b = @as(Caps, 1) << @intCast(cap);
    switch (op) {
        AMBIENT.IS_SET => return .{ .is_set = old.ambient & b != 0 },
        AMBIENT.RAISE => {
            if (old.permitted & b == 0 or old.inheritable & b == 0 or
                old.securebits & SECURE.NO_CAP_AMBIENT_RAISE != 0) return error.NotPermitted;
            new.ambient |= b;
        },
        AMBIENT.LOWER => new.ambient &= ~b,
        else => return error.Invalid,
    }
    return .{ .cred = new };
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
/// group that changed, or a permitted set that grew).
pub fn identityChanged(old: *const Cred, new: *const Cred) bool {
    return old.uid[EFFECTIVE] != new.uid[EFFECTIVE] or old.gid[EFFECTIVE] != new.gid[EFFECTIVE] or
        old.uid[FS] != new.uid[FS] or old.gid[FS] != new.gid[FS] or
        !within(new.permitted, old.permitted);
}

/// What `execve` makes of a thread's credentials: those the program runs
/// under, and whether it is started secure (`AT_SECURE`).
pub const Exec = struct { cred: Cred, secure: bool };

/// The set-user-ID bit of a file's mode (`S_ISUID`).
pub const S_ISUID: u32 = 0o4000;
/// The set-group-ID bit (`S_ISGID`).
pub const S_ISGID: u32 = 0o2000;
/// Execute by the group (`S_IXGRP`): a set-group-ID file without it is
/// not run as its group (the bit marks mandatory locking there).
pub const S_IXGRP: u32 = 0o0010;

/// What `execve` asks of the file it runs (for a script, its
/// interpreter: Linux's `bprm->file`, which a script's own bits are
/// never asked of): its permission bits with the set-user-ID and
/// set-group-ID ones, its owner and group, and whether its bits count
/// not (`nosuid`: under a mount with `MS_NOSUID`).
pub const File = struct {
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    nosuid: bool = false,
};

/// The credentials a program `execve` starts runs under, `old` the
/// caller's with its sorted supplementary `groups`, run from `file` (a
/// file without capabilities of its own). First Linux's
/// `bprm_fill_uid`: a set-user-ID file's owner becomes the effective
/// user and a set-group-ID file's group the effective group (only with
/// the group's execute bit), not under `nosuid` and not with
/// `no_new_privs`. Then Linux's `cap_bprm_creds_from_file`:
///
/// - The permitted set is the bounding and inheritable ones when the
///   real or effective user is 0 (not with `SECURE.NOROOT`), and the
///   effective set all of it when the effective user is 0; else both
///   are the ambient set. A set-user-ID program of user 0 so has every
///   capability the bounding set leaves, effective.
/// - An effective user other than the caller's, or an effective group
///   the caller is not in (its filesystem group or a supplementary one),
///   is an ID changed: the ambient set is cleared. With `no_new_privs`,
///   an ID changed or a permitted set that grew is taken back: the
///   effective user and group become the real ones, and the permitted
///   set is kept within the old one.
/// - The saved and filesystem IDs become the effective ones;
///   `SECURE.KEEP_CAPS` is cleared.
/// - Secure when an ID changed, the effective user or group is not the
///   caller's real one, or a program of a user other than 0 got
///   capabilities beyond its ambient set.
pub fn exec(old: *const Cred, groups: []const u32, file: File) Exec {
    var new = old.*;
    if (!file.nosuid and !old.no_new_privs) {
        if (file.mode & S_ISUID != 0) new.uid[EFFECTIVE] = file.uid;
        if (file.mode & (S_ISGID | S_IXGRP) == S_ISGID | S_IXGRP) new.gid[EFFECTIVE] = file.gid;
    }
    new.permitted = 0; // no capabilities of the file's (`get_file_caps`)
    var effective = false;
    if (old.securebits & SECURE.NOROOT == 0) {
        if (new.uid[EFFECTIVE] == 0 or new.uid[REAL] == 0) new.permitted = old.bounding | old.inheritable;
        if (new.uid[EFFECTIVE] == 0) effective = true;
    }
    const id_changed = new.uid[EFFECTIVE] != old.uid[EFFECTIVE] or !inGroup(old, groups, new.gid[EFFECTIVE]);
    if ((id_changed or !within(new.permitted, old.permitted)) and old.no_new_privs) {
        new.uid[EFFECTIVE] = new.uid[REAL];
        new.gid[EFFECTIVE] = new.gid[REAL];
        new.permitted &= old.permitted;
    }
    new.uid[SAVED] = new.uid[EFFECTIVE];
    new.uid[FS] = new.uid[EFFECTIVE];
    new.gid[SAVED] = new.gid[EFFECTIVE];
    new.gid[FS] = new.gid[EFFECTIVE];
    if (id_changed) new.ambient = 0;
    new.permitted |= new.ambient;
    new.effective = if (effective) new.permitted else new.ambient;
    new.securebits &= ~SECURE.KEEP_CAPS;
    const secure = id_changed or new.uid[EFFECTIVE] != old.uid[REAL] or new.gid[EFFECTIVE] != old.gid[REAL] or
        (new.uid[REAL] != 0 and (effective or !within(new.permitted, new.ambient)));
    return .{ .cred = new, .secure = secure };
}

/// The credentials a program `execve` starts runs under, for a caller
/// with no supplementary groups, from a file without the set-user-ID and
/// set-group-ID bits (`exec`).
pub fn afterExec(c: Cred) Cred {
    return exec(&c, &.{}, .{}).cred;
}

/// The bits a write to or truncation of a regular file of mode `mode` by
/// a thread with `c` clears from it (Linux's `should_remove_suid`, which
/// `file_remove_privs` asks): set-user-ID always, set-group-ID where the
/// group may run the file (without the group's execute bit it marks
/// mandatory locking and stays), neither for a thread with
/// `CAP_FSETID`. 0: nothing to clear.
pub fn privsRemovedByWrite(c: *const Cred, mode: u32) u32 {
    const kill = privsOf(mode);
    if (kill == 0 or capable(c, .fsetid)) return 0;
    return kill;
}

/// The bits a `chown` of a file of mode `mode` that is not a directory
/// clears, whoever makes it and whatever it changes (Linux's
/// `chown_common`, `ATTR_KILL_SUID` and `ATTR_KILL_SGID`, which
/// `notify_change` applies): as a write's, with no capability that keeps
/// them.
pub fn privsRemovedByChown(mode: u32) u32 {
    return privsOf(mode);
}

/// The set-user-ID bit of `mode`, and the set-group-ID one with the
/// group's execute bit.
fn privsOf(mode: u32) u32 {
    var kill: u32 = mode & S_ISUID;
    if (mode & (S_ISGID | S_IXGRP) == S_ISGID | S_IXGRP) kill |= S_ISGID;
    return kill;
}

/// Whether a program started under `c` is started secure (`AT_SECURE`)
/// for its IDs: its effective user or group is not its real one (`exec`
/// says it for the capabilities too).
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

/// The permission bits a `chmod` to `mode` of a file owned by `owner`
/// (user, group) gives it, or `error.NotPermitted` (Linux's
/// `setattr_prepare`): only the owner (the filesystem user) or a thread
/// with `CAP_FOWNER` may change them (`inode_owner_or_capable`); the
/// set-group-ID bit is dropped unless the caller is in the file's group
/// or has `CAP_FSETID` (`in_group_or_capable`), whatever the file is.
pub fn chmod(c: *const Cred, groups: []const u32, owner: [2]u32, mode: u32) Error!u32 {
    if (c.uid[FS] != owner[0] and !capable(c, .fowner)) return error.NotPermitted;
    var bits = mode & 0o7777;
    if (!inGroup(c, groups, owner[1]) and !capable(c, .fsetid)) bits &= ~S_ISGID;
    return bits;
}

/// The directory a file or directory is made in, as `made` asks it.
pub const Parent = struct { mode: u32, gid: u32 };

/// What a file or directory is made with: its permission bits and group.
pub const Made = struct { mode: u32, gid: u32 };

/// The permission bits and group of a file (`dir` false) or directory
/// made by a thread with `c` and the sorted supplementary `groups` in
/// `parent` (null: not known), asked for with `mode` under `umask`
/// (Linux's `vfs_prepare_mode` and `inode_init_owner`):
///
/// - A file asking for set-group-ID with the group's execute bit, in a
///   set-group-ID directory whose group the caller is not in, without
///   `CAP_FSETID`, loses set-group-ID (`mode_strip_sgid`); then the
///   umask, then a directory keeps only `0o1777` (no set-user-ID or
///   set-group-ID of its own asking: `mkdir`'s `S_IRWXUGO | S_ISVTX`).
/// - In a set-group-ID directory the new one takes the directory's
///   group, and a directory the set-group-ID bit too; elsewhere the
///   group is the caller's filesystem group.
pub fn made(c: *const Cred, groups: []const u32, parent: ?Parent, mode: u32, umask: u32, dir: bool) Made {
    var bits = mode;
    const sgid_parent: ?Parent = if (parent) |d| (if (d.mode & S_ISGID != 0) d else null) else null;
    if (sgid_parent) |d| if (!dir and bits & (S_ISGID | S_IXGRP) == S_ISGID | S_IXGRP and
        !inGroup(c, groups, d.gid) and !capable(c, .fsetid))
    {
        bits &= ~S_ISGID;
    };
    bits &= ~umask;
    bits &= if (dir) @as(u32, 0o1777) else 0o7777;
    var gid = c.gid[FS];
    if (sgid_parent) |d| {
        gid = d.gid;
        if (dir) bits |= S_ISGID;
    }
    return .{ .mode = bits, .gid = gid };
}

/// What a permission check asks for (Linux's `MAY_EXEC`, `MAY_WRITE`,
/// `MAY_READ`, the bits `access` takes as `X_OK`, `W_OK` and `R_OK`):
/// execute, or search for a directory.
pub const MAY_EXEC: u32 = 1;
pub const MAY_WRITE: u32 = 2;
pub const MAY_READ: u32 = 4;

/// What a permission is asked of: a file's or directory's permission
/// bits (the type's left out), owner and group.
pub const Attrs = struct { mode: u32, uid: u32, gid: u32 };

/// Who a permission check is of: a thread's credentials and its sorted
/// supplementary groups, for as long as a system call asks (only the
/// thread itself changes them).
pub const Who = struct {
    cred: *const Cred,
    groups: []const u32,
};

/// Whether `who` may do `mask` (`MAY_*`) to what has `a`, a directory
/// if `dir` (Linux's `generic_permission`, with no ACLs):
///
/// - The owner (the filesystem user) is asked by the owner's bits, a
///   member of the group (its filesystem group or a supplementary one)
///   by the group's, anyone else by the others': all of `mask` must be
///   there, and no other class is asked.
/// - Refused so, a directory may still be read and searched with
///   `CAP_DAC_READ_SEARCH`, and anything done to it with
///   `CAP_DAC_OVERRIDE`; anything else may be read with
///   `CAP_DAC_READ_SEARCH`, read and written with `CAP_DAC_OVERRIDE`,
///   and run with it only if one of its three execute bits is set.
///
/// A filesystem mounted read-only, an immutable file and a view are the
/// caller's to ask besides.
pub fn permission(who: Who, a: Attrs, mask: u32, dir: bool) bool {
    if (classAllows(who, a, mask)) return true;
    return capsAllow(who.cred, a.mode, mask, dir);
}

/// Linux's `acl_permission_check`: the class `who` is in, and its bits.
fn classAllows(who: Who, a: Attrs, mask: u32) bool {
    const want = mask & 7;
    var bits = a.mode & 7;
    if (who.cred.uid[FS] == a.uid) {
        bits = (a.mode >> 6) & 7;
    } else if (inGroup(who.cred, who.groups, a.gid)) bits = (a.mode >> 3) & 7;
    return want & ~bits == 0;
}

/// The capabilities' half of `permission`, once the bits refused.
fn capsAllow(c: *const Cred, mode: u32, mask: u32, dir: bool) bool {
    if (dir) {
        if (mask & MAY_WRITE == 0 and capable(c, .dac_read_search)) return true;
        return capable(c, .dac_override);
    }
    const want = mask & 7;
    if (want == MAY_READ and capable(c, .dac_read_search)) return true;
    if (want & MAY_EXEC == 0 or mode & 0o111 != 0) return capable(c, .dac_override);
    return false;
}

/// Whether `c`'s capabilities allow `mask` to anything that is a
/// directory if `dir`, whatever its bits and owner: a check that can
/// then be left out, with nothing read of the file (`permission` says
/// yes for every mode and owner). Never for running a file, which needs
/// one of its execute bits even with `CAP_DAC_OVERRIDE`.
pub fn allowedAnyway(c: *const Cred, mask: u32, dir: bool) bool {
    if (!dir and mask & MAY_EXEC != 0) return false;
    return capsAllow(c, 0, mask, dir);
}

/// The sticky bit (`S_ISVTX`): in a directory, a name is removed or
/// renamed only by its file's owner or the directory's.
pub const S_ISVTX: u32 = 0o1000;

/// Whether `who`, which may write and search the directory `dir`, may
/// remove or rename away a name in it whose file is owned by `owner`
/// (Linux's `check_sticky`): in a directory without the sticky bit,
/// yes; in one with it, only the file's owner or the directory's (the
/// filesystem user), or with `CAP_FOWNER`.
pub fn mayUnlinkIn(c: *const Cred, dir: Attrs, owner: u32) bool {
    if (dir.mode & S_ISVTX == 0) return true;
    const me = c.uid[FS];
    if (me == owner or me == dir.uid) return true;
    return capable(c, .fowner);
}

/// The credentials `access` and `faccessat` ask by (Linux's
/// `access_override_creds`): the real user and group as the filesystem
/// ones, and the capabilities of user 0 (the permitted set) only for a
/// real user 0, none for any other; with `SECURE.NO_SETUID_FIXUP` the
/// capabilities as they are. The supplementary groups are the same.
pub fn forAccess(c: *const Cred) Cred {
    var new = c.*;
    new.uid[FS] = c.uid[REAL];
    new.gid[FS] = c.gid[REAL];
    if (c.securebits & SECURE.NO_SETUID_FIXUP == 0) {
        new.effective = if (c.uid[REAL] == 0) c.permitted else 0;
    }
    return new;
}

/// Whether `who` may set a file's times to ones it names (`utimensat`
/// with times given, Linux's `inode_owner_or_capable`): its owner, or
/// with `CAP_FOWNER`. To the time now, writing it is enough besides
/// (`permission` with `MAY_WRITE`).
pub fn ownerOrCapable(c: *const Cred, owner: u32) bool {
    return c.uid[FS] == owner or capable(c, .fowner);
}

/// Whether `who` may make a hard link to a file that has `a` and is a
/// regular file if `regular`, with `fs.protected_hardlinks` set to 1 as
/// Debian sets it (proc(5); Linux's `may_linkat`): its owner (the
/// filesystem user) or a thread with `CAP_FOWNER` may link anything;
/// anyone else only a "safe" source (`safe_hardlink_source`): a regular
/// file, not set-user-ID, not set-group-ID with the group's execute bit,
/// that it may both read and write (`permission`).
pub fn mayLink(who: Who, a: Attrs, regular: bool) bool {
    if (ownerOrCapable(who.cred, a.uid)) return true;
    if (!regular or a.mode & S_ISUID != 0) return false;
    if (a.mode & (S_ISGID | S_IXGRP) == S_ISGID | S_IXGRP) return false;
    return permission(who, a, MAY_READ | MAY_WRITE, false);
}

/// Whether a symbolic link that is the last name of a path, owned by
/// `link_owner`, in a directory that has `dir`, may be followed by `c`,
/// with `fs.protected_symlinks` set to 1 as Debian sets it (proc(5);
/// Linux's `may_follow_link`): always, unless the directory is sticky
/// and writable by others (as `/tmp`); then only by the link's owner (the
/// filesystem user), or if the directory's owner owns the link too. No
/// capability passes it: user 0 too is refused another's link in `/tmp`.
/// (`linkOwnerAsked` says whether the owner need be read at all.)
pub fn mayFollowLink(c: *const Cred, dir: Attrs, link_owner: u32) bool {
    if (!linkOwnerAsked(dir.mode)) return true;
    return c.uid[FS] == link_owner or dir.uid == link_owner;
}

/// Whether, in a directory of mode `dir_mode`, a link's owner decides
/// whether it is followed (`mayFollowLink`): the directory is sticky and
/// others may write it.
pub fn linkOwnerAsked(dir_mode: u32) bool {
    return dir_mode & (S_ISVTX | 0o002) == S_ISVTX | 0o002;
}

/// Whether a thread with `c` may read what Linux shows of another
/// process only to who may trace it (`/proc/<pid>/maps`, its descriptors),
/// `target` that process's credentials (its main thread's), `same` true
/// when it is the caller's own process, `dumpable` its `PR_GET_DUMPABLE`
/// being 1 (ptrace(2), "Ptrace access mode checking", with
/// `PTRACE_MODE_READ_FSCREDS`, as `/proc` asks; Linux's
/// `__ptrace_may_access`): the caller's own process always; otherwise the
/// target's real, effective and saved users must all be the caller's
/// filesystem user and its three groups the caller's filesystem group,
/// or the caller has `CAP_SYS_PTRACE`; and a target that is not dumpable
/// only with `CAP_SYS_PTRACE`. (The supplementary groups count for
/// nothing; no security module is asked.)
pub fn mayTraceRead(c: *const Cred, target: *const Cred, same: bool, dumpable: bool) bool {
    if (same) return true;
    const t = target;
    const ids_match = t.uid[REAL] == c.uid[FS] and t.uid[EFFECTIVE] == c.uid[FS] and t.uid[SAVED] == c.uid[FS] and
        t.gid[REAL] == c.gid[FS] and t.gid[EFFECTIVE] == c.gid[FS] and t.gid[SAVED] == c.gid[FS];
    const ptrace = capable(c, .sys_ptrace);
    if (!ids_match and !ptrace) return false;
    return dumpable or ptrace;
}

/// `RLIM_INFINITY`: no limit.
pub const NO_LIMIT: u64 = ~@as(u64, 0);

/// Whether a thread with `c` may change a resource limit whose hard limit
/// is `hard_now` to one with the hard limit `hard_new` (Linux's
/// `do_prlimit`): lowering it, or keeping it, anyone may; raising it
/// needs `CAP_SYS_RESOURCE`. (The soft limit within the new hard one,
/// and a resource's own ceiling such as `nr_open`, are the caller's to
/// check, for anyone.)
pub fn mayRaiseLimit(c: *const Cred, hard_now: u64, hard_new: u64) bool {
    return hard_new <= hard_now or capable(c, .sys_resource);
}

/// Whether a thread with `c` may change the nice value or scheduling of
/// a process whose credentials are `target` (Linux's `set_one_prio_perm`
/// and `check_same_owner`): its effective user is the target's real or
/// effective one, or it has `CAP_SYS_NICE`.
pub fn mayReschedule(c: *const Cred, target: *const Cred) bool {
    const me = c.uid[EFFECTIVE];
    return me == target.uid[REAL] or me == target.uid[EFFECTIVE] or capable(c, .sys_nice);
}

/// Whether a thread with `c` may set the nice value `nice` (-20..19) on
/// a process whose nice value is `now` (Linux's `can_nice`): raising it
/// or keeping it anyone may; lowering it is allowed down to what
/// `RLIMIT_NICE`'s soft limit `limit` allows (a limit of `20 - nice`, so
/// 0, Linux's default, allows nothing lower), or to anything with
/// `CAP_SYS_NICE`.
pub fn mayNice(c: *const Cred, limit: u64, now: i32, nice: i32) bool {
    if (nice >= now) return true;
    const wanted: u64 = @intCast(20 - nice); // 1..40
    return limit >= wanted or capable(c, .sys_nice);
}

/// Whether a thread with `c` may give a thread a real-time policy
/// (`SCHED_FIFO`, `SCHED_RR`) with the priority `priority` (1..99)
/// (Linux's `user_check_sched_setscheduler`): with `CAP_SYS_NICE` any;
/// otherwise a thread with another policy now (`same_policy` false) only
/// if the target's `RLIMIT_RTPRIO` soft limit `limit` is not 0 (Linux's
/// default is 0), and a priority above the one it has (`now`) only up to
/// `limit`.
pub fn mayRealtime(c: *const Cred, limit: u64, same_policy: bool, now: u32, priority: u32) bool {
    if (capable(c, .sys_nice)) return true;
    if (!same_policy and limit == 0) return false;
    return priority <= now or priority <= limit;
}

/// Why `mlock` is refused: `NotPermitted` (`EPERM`) for a caller that may
/// lock nothing at all, `OverLimit` (`ENOMEM`) for more than its limit.
pub const LockError = error{ NotPermitted, OverLimit };

/// Whether a thread with `c` may lock `adding` more bytes of its memory
/// where `locked` are locked already, under `RLIMIT_MEMLOCK`'s soft
/// limit `limit` (Linux's `can_do_mlock` and `do_mlock`, in pages): a
/// limit of 0 allows nothing (`NotPermitted`), past the limit is
/// `OverLimit`; `CAP_IPC_LOCK` has no limit.
pub fn mayLock(c: *const Cred, limit: u64, locked: u64, adding: u64) LockError!void {
    if (capable(c, .ipc_lock)) return;
    if (limit == 0) return error.NotPermitted;
    if (limit == NO_LIMIT) return;
    const page = 4096;
    if ((locked + adding) / page > limit / page) return error.OverLimit;
}

/// Who owns a System V IPC object and may use it (`struct
/// kern_ipc_perm`): its owner and group, its creator's, and its
/// permission bits.
pub const IpcPerm = struct { uid: u32, gid: u32, cuid: u32, cgid: u32, mode: u32 };

/// Whether a thread with `c` and the sorted supplementary `groups` may
/// use an object of `perm` for `access`, a mode's bits (`S_IRUGO`,
/// `S_IWUGO`, ...: any of the three classes counts), as Linux's
/// `ipcperms`: by its effective user, the owner's bits for the owner or
/// the creator, the group's for one in the owner's or the creator's
/// group (by the filesystem group and the supplementary ones,
/// `in_group_p`), else the others'; `CAP_IPC_OWNER` passes anything.
pub fn ipcMay(c: *const Cred, groups: []const u32, perm: IpcPerm, access: u32) bool {
    const requested = (access >> 6) | (access >> 3) | access;
    var granted = perm.mode;
    const me = c.uid[EFFECTIVE];
    if (me == perm.cuid or me == perm.uid) {
        granted >>= 6;
    } else if (inGroup(c, groups, perm.cgid) or inGroup(c, groups, perm.gid)) {
        granted >>= 3;
    }
    return requested & ~granted & 0o7 == 0 or capable(c, .ipc_owner);
}

/// Whether a thread with `c` may remove or change an object of `perm`
/// (`IPC_RMID`, `IPC_SET`), as Linux's `ipcctl_obtain_check`: its
/// effective user is the owner or the creator, or it has
/// `CAP_SYS_ADMIN`.
pub fn ipcOwns(c: *const Cred, perm: IpcPerm) bool {
    const me = c.uid[EFFECTIVE];
    return me == perm.cuid or me == perm.uid or capable(c, .sys_admin);
}
