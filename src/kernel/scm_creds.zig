//! Who a sender of a Unix-domain message may say it is
//! (`SCM_CREDENTIALS`), by Linux's rule (`scm_check_creds` and
//! `__scm_send` in `net/core/scm.c`, and `include/net/scm.h`): its own
//! process, or any with `CAP_SYS_ADMIN`; one of its real, effective and
//! saved users, or any with `CAP_SETUID`; one of its real, effective and
//! saved groups, or any with `CAP_SETGID`. A user or group of -1 is no
//! user (`EINVAL`), said before the rest; a process that is not there is
//! `ESRCH`, asked only of a sender allowed to say it.
//!
//! Only the logic is here, with no kernel dependencies (tested on the
//! host, `tests/host/scm_creds_test.zig`); `syscall.zig` asks, with the
//! caller's IDs and privileges.

/// -1 as an ID.
pub const NONE: u32 = 0xFFFF_FFFF;

/// What a sender says (`struct ucred`).
pub const Said = struct { pid: i32, uid: u32, gid: u32 };

/// The sender: its process, its users and groups (real, effective, saved
/// and filesystem, as `cred.Ids`), and which of the three privileges it
/// has.
pub const Sender = struct {
    pid: u64,
    uid: [4]u32,
    gid: [4]u32,
    sys_admin: bool,
    setuid: bool,
    setgid: bool,
};

pub const Error = error{
    /// A user or group of -1 (`EINVAL`).
    Invalid,
    /// Another's, without the privilege for it (`EPERM`).
    NotPermitted,
};

fn held(ids: [4]u32, id: u32) bool {
    return id == ids[0] or id == ids[1] or id == ids[2];
}

/// Whether `s` may say it is `said`. On success, whether the process
/// said is another than its own (then the caller looks for it: `ESRCH`
/// if it is not there, process 0 among them).
pub fn check(s: *const Sender, said: Said) Error!bool {
    if (said.uid == NONE or said.gid == NONE) return error.Invalid;
    const own = said.pid > 0 and @as(u64, @intCast(said.pid)) == s.pid;
    if (!own and !s.sys_admin) return error.NotPermitted;
    if (!held(s.uid, said.uid) and !s.setuid) return error.NotPermitted;
    if (!held(s.gid, said.gid) and !s.setgid) return error.NotPermitted;
    return !own;
}
