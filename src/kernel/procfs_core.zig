//! What a path inside a mount of `/proc` is, by its shape, and the handles
//! `fs/proc.zig` and `fs/sysfs.zig` give what they hold: no kernel
//! dependencies, tested on the host (`tests/host/procfs_test.zig`).
//!
//! A handle is also the thing's inode number, the same for `stat`, a
//! listing and `fstat`: below 2^56 and never 0, as every inode number
//! here is (`syscall.pathIno`). Its low 5 bits say what kind of thing it
//! is, the next 7 which generated file (`procfs.File`), and the 44 above
//! them a process's ID (22 bits) and a thread's ID or a descriptor (22
//! bits), or for what is the same for everyone a hash of its path. A
//! process or thread ID of 2^22 or more (Linux's `PID_MAX_LIMIT`, which
//! Linux's IDs never reach; MyOS's count up without wrapping) is not
//! shown.

const std = @import("std");

/// What a handle is of.
pub const Kind = enum(u5) {
    /// `/proc` itself (a mount's root).
    root = 1,
    /// `/proc/self`: a link to the caller's directory, `<pid>`.
    self_link,
    /// A file directly in `/proc` (`meminfo`), or one in `/proc/sys` and
    /// `/proc/net` (`procfs.findProc`).
    top_file,
    /// A directory of `/proc/sys` or `/proc/net`.
    top_dir,
    /// `/proc/<pid>`, a file in it, and its `exe`.
    pid_dir,
    pid_file,
    exe,
    /// `/proc/<pid>/task`, a thread's directory in it, a file in that.
    task_dir,
    tid_dir,
    tid_file,
    /// `/proc/<pid>/fd`, and a descriptor's link in it.
    fd_dir,
    fd_link,
    /// A file and a directory of sysfs, and of the control groups'.
    sys_file,
    sys_dir,
    cg_file,
    cg_dir,
    /// `/proc/<pid>/cwd` and `root`: links to the process's working
    /// directory and to its root.
    cwd_link,
    root_link,
};

/// The highest process or thread ID a handle holds.
pub const MAX_ID: u64 = (1 << 22) - 1;

pub const Handle = struct {
    kind: Kind,
    /// The generated file (`procfs.File`), for a kind that has one.
    file: u7 = 0,
    /// A process's ID; or, for what is the same for everyone, the low
    /// bits of a hash of its path (`sys_*`: with the file's argument in
    /// its low 8 bits).
    pid: u64 = 0,
    /// A thread's ID, or a descriptor.
    sub: u64 = 0,

    /// The handle, or null for an ID too large to be held.
    pub fn encode(h: Handle) ?u64 {
        if (h.pid > MAX_ID or h.sub > MAX_ID) return null;
        return @as(u64, @backingInt(h.kind)) | @as(u64, h.file) << 5 | h.pid << 12 | h.sub << 34;
    }

    /// What `encode` made; null for what it never makes.
    pub fn decode(v: u64) ?Handle {
        if (v >> 56 != 0) return null;
        const k = std.enums.fromInt(Kind, @as(u5, @truncate(v))) orelse return null;
        return .{ .kind = k, .file = @truncate(v >> 5), .pid = (v >> 12) & MAX_ID, .sub = (v >> 34) & MAX_ID };
    }
};

/// A handle for what is the same for everyone (`top_dir`, `sys_*`): of
/// kind `kind`, file `file` and argument `arg`, and its path, whose hash
/// tells it from others of the same file (`online` and `possible`).
pub fn fixedHandle(kind: Kind, file: u7, arg: u8, path: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325; // FNV-1a
    for (path) |c| h = (h ^ c) *% 0x100000001b3;
    const bits = (h >> 20) & ((1 << 36) - 1);
    const both = arg | bits << 8; // 44 bits
    return @as(u64, @backingInt(kind)) | @as(u64, file) << 5 | both << 12;
}

/// The shape of a path inside a mount of `/proc` (`"/"`, `"/self"`,
/// `"/12/task/14/comm"`), before anything is looked up.
pub const Shape = union(enum) {
    /// Nothing that can be there.
    none,
    root,
    self,
    /// `/<name>`, or deeper in a directory not of a process (`/sys/...`):
    /// the whole path, for the tables (`procfs.find`, `findProc`).
    top: []const u8,
    /// Of the process `pid`.
    pid: struct { pid: u64, in: In },

    pub const In = union(enum) {
        dir,
        /// `/<pid>/<name>`.
        name: []const u8,
        task,
        tid: u64,
        tid_name: struct { tid: u64, name: []const u8 },
        fd,
        fd_n: u64,
    };
};

/// An ID as a directory's name: decimal, no leading zero, not 0, no
/// larger than a handle holds.
pub fn idOf(name: []const u8) ?u64 {
    if (name.len == 0 or name[0] == '0') return null;
    const n = std.fmt.parseInt(u64, name, 10) catch return null;
    return if (n > MAX_ID) null else n;
}

/// A descriptor's number as a name: decimal, "0" itself, no leading zero.
fn fdOf(name: []const u8) ?u64 {
    if (name.len > 1 and name[0] == '0') return null;
    const n = std.fmt.parseInt(u64, name, 10) catch return null;
    return if (n > MAX_ID) null else n;
}

/// The shape of `path` ("/" or "/a/b", no trailing slash, no "." or "..").
pub fn parse(path: []const u8) Shape {
    if (path.len == 0 or path[0] != '/') return .none;
    if (path.len == 1) return .root;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    const first = it.next().?;
    if (std.mem.eql(u8, first, "self")) return if (it.next() == null) .self else .none;
    const pid = idOf(first) orelse return .{ .top = path };
    const second = it.next() orelse return .{ .pid = .{ .pid = pid, .in = .dir } };
    const third = it.next();
    if (std.mem.eql(u8, second, "task")) {
        const t = third orelse return .{ .pid = .{ .pid = pid, .in = .task } };
        const tid = idOf(t) orelse return .none;
        const leaf = it.next() orelse return .{ .pid = .{ .pid = pid, .in = .{ .tid = tid } } };
        if (it.next() != null) return .none;
        return .{ .pid = .{ .pid = pid, .in = .{ .tid_name = .{ .tid = tid, .name = leaf } } } };
    }
    if (std.mem.eql(u8, second, "fd")) {
        const f = third orelse return .{ .pid = .{ .pid = pid, .in = .fd } };
        if (it.next() != null) return .none;
        return .{ .pid = .{ .pid = pid, .in = .{ .fd_n = fdOf(f) orelse return .none } } };
    }
    if (third != null) return .none;
    return .{ .pid = .{ .pid = pid, .in = .{ .name = second } } };
}

/// The entries of a process's directory, in the order a listing gives
/// them; `fd`, `exe`, `cwd` and `root` only in the caller's own
/// (`own`).
pub const pid_entries = [_]struct { name: []const u8, kind: enum { file, dir, link } }{
    .{ .name = "stat", .kind = .file },
    .{ .name = "cmdline", .kind = .file },
    .{ .name = "comm", .kind = .file },
    .{ .name = "mountinfo", .kind = .file },
    .{ .name = "cgroup", .kind = .file },
    .{ .name = "schedstat", .kind = .file },
    .{ .name = "status", .kind = .file },
    .{ .name = "statm", .kind = .file },
    .{ .name = "mounts", .kind = .file },
    .{ .name = "timers", .kind = .file },
    .{ .name = "loginuid", .kind = .file },
    .{ .name = "sessionid", .kind = .file },
    .{ .name = "task", .kind = .dir },
    .{ .name = "maps", .kind = .file },
    .{ .name = "exe", .kind = .link },
    .{ .name = "fd", .kind = .dir },
    .{ .name = "cwd", .kind = .link },
    .{ .name = "root", .kind = .link },
};

/// How many of `pid_entries` another process's directory has (its `maps`
/// read only by who may trace it: `fs/proc.zig`).
pub const OTHERS_ENTRIES = 14;

/// The entries of `/proc` itself before the processes', in a listing's
/// order (`self` a link, `sys` and `net` directories, the rest files).
pub const root_entries = [_][]const u8{ "self", "stat", "meminfo", "uptime", "loadavg", "version", "cpuinfo", "syscalls", "lockstat", "mounts", "cmdline", "interrupts", "sys", "net" };

/// Where a listing of `/proc` starts on the processes: its cookies below
/// are places in `root_entries`, those from here on a process's ID past it.
pub const PIDS_COOKIE = 64;
