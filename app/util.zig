//! What MyOS's own programs share: system calls by number, output, and
//! Linux's error messages. The programs are ordinary Linux programs built
//! with Zig's standard library (`x86_64-linux`); this module only keeps
//! them short. It calls the kernel directly rather than through the
//! standard library's wrappers, whose shapes change between Zig versions.

const std = @import("std");
const linux = std.os.linux;

pub const SYS = linux.SYS;

/// A system call with no arguments; its raw result.
pub fn sys0(n: SYS) usize {
    return linux.syscall0(n);
}
/// A system call with one argument; its raw result.
pub fn sys1(n: SYS, a: usize) usize {
    return linux.syscall1(n, a);
}
/// A system call with two arguments; its raw result.
pub fn sys2(n: SYS, a: usize, b: usize) usize {
    return linux.syscall2(n, a, b);
}
/// A system call with three arguments; its raw result.
pub fn sys3(n: SYS, a: usize, b: usize, c: usize) usize {
    return linux.syscall3(n, a, b, c);
}
/// A system call with four arguments; its raw result.
pub fn sys4(n: SYS, a: usize, b: usize, c: usize, d: usize) usize {
    return linux.syscall4(n, a, b, c, d);
}

/// Whether a system call's result is an error, and which.
pub fn isErr(rc: usize) bool {
    return rc > std.math.maxInt(usize) - 4095;
}
/// The error number of a result `isErr` says is an error.
pub fn errnoOf(rc: usize) u16 {
    return @intCast(0 -% rc);
}

/// Linux's message for error number `e`, as `strerror` gives it.
pub fn message(e: u16) []const u8 {
    return switch (e) {
        1 => "Operation not permitted",
        2 => "No such file or directory",
        3 => "No such process",
        4 => "Interrupted system call",
        7 => "Argument list too long",
        8 => "Exec format error",
        9 => "Bad file descriptor",
        10 => "No child processes",
        11 => "Resource temporarily unavailable",
        12 => "Cannot allocate memory",
        13 => "Permission denied",
        14 => "Bad address",
        17 => "File exists",
        18 => "Invalid cross-device link",
        20 => "Not a directory",
        21 => "Is a directory",
        22 => "Invalid argument",
        24 => "Too many open files",
        25 => "Inappropriate ioctl for device",
        27 => "File too large",
        28 => "No space left on device",
        29 => "Illegal seek",
        30 => "Read-only file system",
        32 => "Broken pipe",
        36 => "File name too long",
        38 => "Function not implemented",
        39 => "Directory not empty",
        40 => "Too many levels of symbolic links",
        88 => "Socket operation on non-socket",
        97 => "Address family not supported by protocol",
        98 => "Address already in use",
        99 => "Cannot assign requested address",
        101 => "Network is unreachable",
        104 => "Connection reset by peer",
        106 => "Transport endpoint is already connected",
        107 => "Transport endpoint is not connected",
        110 => "Connection timed out",
        111 => "Connection refused",
        113 => "No route to host",
        else => "Unknown error",
    };
}

pub const AT_FDCWD: usize = @bitCast(@as(isize, -100));
pub const AT_SYMLINK_NOFOLLOW: usize = 0x100;

/// `open` flags.
pub const O = struct {
    pub const RDONLY = 0;
    pub const WRONLY = 1;
    pub const RDWR = 2;
    pub const CREAT = 0o100;
    pub const EXCL = 0o200;
    pub const TRUNC = 0o1000;
    pub const APPEND = 0o2000;
    pub const DIRECTORY = 0o200000;
    pub const CLOEXEC = 0o2000000;
};

/// `openat(AT_FDCWD, path, flags, mode)`.
pub fn open(path: [*:0]const u8, flags: usize, mode: usize) usize {
    return sys4(.openat, AT_FDCWD, @intFromPtr(path), flags, mode);
}

/// `close(fd)`, its result ignored.
pub fn close(fd: usize) void {
    _ = sys1(.close, fd);
}

/// `read(fd, buf)`; the raw result.
pub fn read(fd: usize, buf: []u8) usize {
    return sys3(.read, fd, @intFromPtr(buf.ptr), buf.len);
}

/// Write all of `bytes` to `fd`; false if it could not.
pub fn writeAll(fd: usize, bytes: []const u8) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = sys3(.write, fd, @intFromPtr(bytes.ptr + done), bytes.len - done);
        if (isErr(n)) {
            if (errnoOf(n) == 4) continue; // EINTR
            return false;
        }
        if (n == 0) return false;
        done += n;
    }
    return true;
}

// The network: TCP over IPv4.

/// `struct sockaddr_in`.
const SockaddrIn = extern struct {
    family: u16 = 2, // AF_INET
    port: [2]u8 = .{ 0, 0 }, // in network order
    addr: [4]u8 = .{ 0, 0, 0, 0 },
    zero: [8]u8 = @splat(0),
};

fn sockaddr(addr: [4]u8, port: u16) SockaddrIn {
    var a: SockaddrIn = .{ .addr = addr };
    std.mem.writeInt(u16, &a.port, port, .big);
    return a;
}

/// A TCP socket (`socket(AF_INET, SOCK_STREAM, 0)`).
pub fn tcpSocket() usize {
    return sys3(.socket, 2, 1, 0);
}

/// Connect `fd` to `addr`:`port`, waiting until it is, or has failed.
pub fn connectTcp(fd: usize, addr: [4]u8, port: u16) usize {
    const a = sockaddr(addr, port);
    while (true) {
        const rc = sys3(.connect, fd, @intFromPtr(&a), @sizeOf(SockaddrIn));
        if (isErr(rc) and errnoOf(rc) == 4) continue; // EINTR
        return rc;
    }
}

/// Bind `fd` to `addr`:`port`, with `SO_REUSEADDR` as servers have it (a
/// port can be taken again right after its last user).
pub fn bindTcp(fd: usize, addr: [4]u8, port: u16) usize {
    const one: u32 = 1;
    _ = linux.syscall5(.setsockopt, fd, 1, 2, @intFromPtr(&one), 4); // SOL_SOCKET, SO_REUSEADDR
    const a = sockaddr(addr, port);
    return sys3(.bind, fd, @intFromPtr(&a), @sizeOf(SockaddrIn));
}

/// `listen(fd, backlog)`; the raw result.
pub fn listen(fd: usize, backlog: usize) usize {
    return sys2(.listen, fd, backlog);
}

/// The next connection made to the listening socket `fd`.
pub fn accept(fd: usize) usize {
    return sys3(.accept, fd, 0, 0);
}

pub const SHUT_WR = 1;

/// `shutdown(fd, how)`; the raw result.
pub fn shutdown(fd: usize, how: usize) usize {
    return sys2(.shutdown, fd, how);
}

/// Send all of `bytes` on the socket `fd`; false if it could not. (As
/// `writeAll`, but a closed connection is an error here, not a signal
/// that ends the program without a word.)
pub fn sendAll(fd: usize, bytes: []const u8) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = linux.syscall6(.sendto, fd, @intFromPtr(bytes.ptr + done), bytes.len - done, 0x4000, 0, 0); // MSG_NOSIGNAL
        if (isErr(n)) {
            if (errnoOf(n) == 4) continue; // EINTR
            return false;
        }
        done += n;
    }
    return true;
}

/// A socket for ICMP echo (`socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)`):
/// echo requests out and their replies in, with no privilege.
pub fn icmpSocket() usize {
    return sys3(.socket, 2, 2, 1);
}

/// Send `bytes` as one datagram on `fd` to the IPv4 address `addr`.
pub fn sendToIp4(fd: usize, bytes: []const u8, addr: [4]u8) usize {
    const a = sockaddr(addr, 0);
    return linux.syscall6(.sendto, fd, @intFromPtr(bytes.ptr), bytes.len, 0, @intFromPtr(&a), @sizeOf(SockaddrIn));
}

/// The next datagram on `fd` into `buf`, and the IPv4 address it came
/// from into `from`; its length, or an error.
pub fn recvFromIp4(fd: usize, buf: []u8, from: *[4]u8) usize {
    var a: SockaddrIn = .{};
    var len: u32 = @sizeOf(SockaddrIn);
    const n = linux.syscall6(.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, 0, @intFromPtr(&a), @intFromPtr(&len));
    from.* = a.addr;
    return n;
}

// Names: what the C libraries' resolvers do, in small. An address as it
// is; else `/etc/hosts`; else the name server of `/etc/resolv.conf`,
// asked over UDP.

const dns = @import("dns_text");

/// What looking up a host name gave: an address, or why there is none.
pub const Resolved = union(enum) {
    address: [4]u8,
    /// There is no such name (or it has no IPv4 address).
    no_such_name,
    /// Nobody could be asked, or nobody answered in time.
    no_answer,
};

/// As much of the file at `path` as `buf` holds; null if it cannot be read.
fn readFile(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = open(path, O.RDONLY, 0);
    if (isErr(fd)) return null;
    defer close(fd);
    var have: usize = 0;
    while (have < buf.len) {
        const n = read(fd, buf[have..]);
        if (isErr(n)) {
            if (errnoOf(n) == 4) continue; // EINTR
            return null;
        }
        if (n == 0) break;
        have += n;
    }
    return buf[0..have];
}

fn parseIp4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&out) |*byte| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        for (part) |c| if (c < '0' or c > '9') return null;
        byte.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return out;
}

/// The IPv4 address of `name`: an address written out, a name of
/// `/etc/hosts`, or one the name server knows. The name server is asked
/// twice at the most, two seconds each.
pub fn resolve(name: []const u8) Resolved {
    if (parseIp4(name)) |addr| return .{ .address = addr };
    var file: [4096]u8 = undefined;
    if (readFile("/etc/hosts", &file)) |hosts| {
        if (dns.hostsLookup(hosts, name)) |addr| return .{ .address = addr };
    }
    // A number nobody else can guess the answer to (the clock's low bits
    // and the process's ID: no secret, but not a constant either).
    const id: u16 = @truncate(nowNs() ^ (nowNs() >> 16) ^ sys0(.getpid));
    var question: [300]u8 = undefined;
    const len = dns.buildQuery(&question, id, name) orelse return .no_such_name; // no name a server could know
    const server = dns.nameserver(readFile("/etc/resolv.conf", &file) orelse return .no_answer) orelse return .no_answer;
    const sock = sys3(.socket, 2, 2, 0); // AF_INET, SOCK_DGRAM
    if (isErr(sock)) return .no_answer;
    defer close(sock);
    const to = sockaddr(server, 53);
    for (0..2) |_| {
        const sent = linux.syscall6(.sendto, sock, @intFromPtr(&question), len, 0, @intFromPtr(&to), @sizeOf(SockaddrIn));
        if (isErr(sent)) return .no_answer;
        const deadline = nowNs() + 2 * std.time.ns_per_s;
        while (true) {
            const now = nowNs();
            if (now >= deadline) break;
            var fds = [_]PollFd{.{ .fd = @intCast(sock), .events = POLLIN, .revents = 0 }};
            const ready = poll(&fds, @intCast((deadline - now) / std.time.ns_per_ms + 1));
            if (isErr(ready) or ready == 0) continue;
            var answer: [512]u8 = undefined;
            var from: [4]u8 = undefined;
            const n = recvFromIp4(sock, &answer, &from);
            if (isErr(n)) break; // (the server's machine says nobody is there: ask again)
            if (!std.mem.eql(u8, &from, &server)) continue; // not from whom we asked
            switch (dns.parseAnswer(answer[0..n], id)) {
                .address => |addr| return .{ .address = addr },
                .no_such_name => return .no_such_name,
                .try_again => break,
                .not_ours => {},
            }
        }
    }
    return .no_answer;
}

const TimeSpec = extern struct { sec: i64, nsec: i64 };

/// Nanoseconds on the clock that only goes forward (`CLOCK_MONOTONIC`).
pub fn nowNs() u64 {
    var ts: TimeSpec = .{ .sec = 0, .nsec = 0 };
    _ = sys2(.clock_gettime, 1, @intFromPtr(&ts));
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Sleep for `ns` nanoseconds (less if a signal comes).
pub fn sleepNs(ns: u64) void {
    const ts: TimeSpec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    _ = sys2(.nanosleep, @intFromPtr(&ts), 0);
}

/// `struct pollfd`.
pub const PollFd = extern struct { fd: i32, events: i16, revents: i16 };
pub const POLLIN = 1;

/// Wait until one of `fds` has what was asked of it, or `timeout_ms`
/// have passed (-1: for ever). How many have, or an error.
pub fn poll(fds: []PollFd, timeout_ms: i32) usize {
    return sys3(.poll, @intFromPtr(fds.ptr), fds.len, @bitCast(@as(isize, timeout_ms)));
}

/// Formatted output to `fd`, in pieces of at most 1 KiB each.
pub fn print(fd: usize, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    _ = writeAll(fd, text);
}

/// `<program>: <what>: <message>` on standard error, as the usual tools
/// say it.
pub fn complain(program: []const u8, what: []const u8, rc: usize) void {
    print(2, "{s}: {s}: {s}\n", .{ program, what, message(errnoOf(rc)) });
}

/// A buffered writer onto a descriptor, for programs that print a lot.
pub const Out = struct {
    fd: usize,
    buf: [4096]u8 = undefined,
    len: usize = 0,

    /// Add `bytes`, writing out what was buffered first if they do not fit.
    pub fn write(self: *Out, bytes: []const u8) void {
        if (bytes.len > self.buf.len - self.len) self.flush();
        if (bytes.len > self.buf.len) {
            _ = writeAll(self.fd, bytes);
            return;
        }
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    /// Add formatted text.
    pub fn print(self: *Out, comptime fmt: []const u8, args: anytype) void {
        var tmp: [512]u8 = undefined;
        self.write(std.fmt.bufPrint(&tmp, fmt, args) catch tmp[0..]);
    }

    /// Write out what is buffered.
    pub fn flush(self: *Out) void {
        _ = writeAll(self.fd, self.buf[0..self.len]);
        self.len = 0;
    }
};

/// Whether two strings are the same.
pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A NUL-terminated string as a slice.
pub fn span(s: [*:0]const u8) []const u8 {
    return std.mem.span(s);
}

/// `struct stat` of x86-64 Linux.
pub const Stat = extern struct {
    dev: u64 = 0,
    ino: u64 = 0,
    nlink: u64 = 0,
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    _pad0: u32 = 0,
    rdev: u64 = 0,
    size: i64 = 0,
    blksize: i64 = 0,
    blocks: i64 = 0,
    atime: [2]i64 = .{ 0, 0 },
    mtime: [2]i64 = .{ 0, 0 },
    ctime: [2]i64 = .{ 0, 0 },
    _unused: [3]i64 = .{ 0, 0, 0 },
};

/// `std.fmt.bufPrint` ending in a NUL, for paths given to the kernel.
pub fn bufZ(buf: []u8, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}

/// What `newfstatat` says of a path.
pub fn stat(path: [*:0]const u8, st: *Stat) usize {
    return sys4(.newfstatat, AT_FDCWD, @intFromPtr(path), @intFromPtr(st), 0);
}

/// Whether a mode is a directory's.
pub fn isDir(mode: u32) bool {
    return mode & 0o170000 == 0o040000;
}

/// The kind of the filesystem at `/` in the text of `/proc/mounts`
/// ("overlay", "erofs", ...): the third word of the last line whose
/// second is `/` (a later mount covers an earlier one). Null if no line
/// names the root.
pub fn rootKind(mounts: []const u8) ?[]const u8 {
    var kind: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        _ = words.next() orelse continue;
        const at = words.next() orelse continue;
        const k = words.next() orelse continue;
        if (eql(at, "/")) kind = k;
    }
    return kind;
}

/// Where a userland's tree has the mark of a removal asked for under it
/// (`userland remove`, `app/bin/userland.zig`), by its path in the tree;
/// and the name a tree has after its own while it is deleted.
pub const USERLAND_REMOVE_MARK = "var/lib/myos/userland.remove";
pub const USERLAND_REMOVING = ".removing";

/// Whether the directory of userland trees `dir` (as `init` sees the
/// state volume, `/var/lib/myos/userlands`) has a removal to finish: a
/// tree under its removal's name (`<name>.removing`, a removal that was
/// cut off) or one with the mark in it. False where `dir` is not there
/// or holds neither: then there is nothing for `userland remove
/// --pending` to do, and `init` does not start it.
pub fn userlandRemovalPending(dir: [*:0]const u8) bool {
    const fd = open(dir, O.RDONLY | O.DIRECTORY | O.CLOEXEC, 0);
    if (isErr(fd)) return false;
    defer close(fd);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = sys3(.getdents64, fd, @intFromPtr(&buf), buf.len);
        if (isErr(n) or n == 0) return false;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            if (eql(name, ".") or eql(name, "..")) continue;
            if (std.mem.endsWith(u8, name, USERLAND_REMOVING)) return true;
            var path_buf: [512]u8 = undefined;
            const mark = bufZ(&path_buf, "{s}/{s}/" ++ USERLAND_REMOVE_MARK, .{ span(dir), name }) catch continue;
            var st: Stat = undefined;
            if (!isErr(sys4(.newfstatat, AT_FDCWD, @intFromPtr(mark.ptr), @intFromPtr(&st), AT_SYMLINK_NOFOLLOW))) return true;
        }
    }
}

/// Whether what is written below `/` is kept: a state volume is laid
/// over the root (the kernel's overlay, `src/kernel/fs/sysdisk.zig`).
/// Without one MyOS runs from memory, as from its ISO: the root is the
/// image alone, and nothing written outlasts the machine's run. True
/// where `/proc/mounts` cannot be read (nothing is known, so nothing is
/// refused).
pub fn rootKept() bool {
    const fd = open("/proc/mounts", O.RDONLY | O.CLOEXEC, 0);
    if (isErr(fd)) return true;
    defer close(fd);
    // (The root is the table's first line; a table longer than this is
    // cut in a line that is not it.)
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = read(fd, buf[len..]);
        if (isErr(n) or n == 0) break;
        len += n;
    }
    const kind = rootKind(buf[0..len]) orelse return true;
    return eql(kind, "overlay");
}

/// `buf` filled from the kernel's random numbers (`getrandom`), which
/// wait for the pool to be ready.
pub fn random(buf: []u8) void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = linux.getrandom(buf[done..].ptr, buf.len - done, 0);
        if (isErr(n)) {
            if (errnoOf(n) == 4) continue;
            break;
        }
        done += n;
    }
}
