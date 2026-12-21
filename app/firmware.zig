//! The device firmware MyOS fetches for the hardware a machine has, as
//! Debian's installer installs the firmware packages of the devices it
//! finds: what `firmware` (`app/bin/firmware.zig`) does, kept apart from
//! the program so the host's tests run it (`tests/host/firmware_test.zig`).
//!
//! **The table** (`app/firmware.list`, built into the program;
//! another with `--table FILE`) is text, a line each:
//!
//!   commit <hex>           the commit of linux-firmware every file is at
//!   source <address>       where the files are fetched from, tried in
//!                          order: `{path}` stands for a file's path in
//!                          linux-firmware, `{commit}` for the commit
//!   package <name>         a set of files, for the devices below it
//!   match <vvvv>:<dddd>    a PCI device it is for: vendor and device ids
//!                          in hexadecimal, `*` for any device of the
//!                          vendor, and `class <cc>` or `class <ccss>`
//!                          after it for a class (and subclass) as well
//!   file <path> <dest> <sha256>
//!                          a file of the package: its path in
//!                          linux-firmware, where it goes below the
//!                          firmware directory, its SHA-256
//!   licence <path> <dest> <sha256>
//!                          the same, for the licence the files are
//!                          given under, which goes beside them
//!
//! `#` begins a comment. So a package is the unit a package manager would
//! have, and one of MyOS's own later takes this table's place.
//!
//! **A fetch** of a file: kept where it is there already with the right
//! SHA-256; else from each source in turn until one gives it whole with
//! the SHA-256 the table says. What comes is written to a temporary file
//! in the firmware directory itself (`TEMP`), its SHA-256 taken as it
//! comes, and only once it is right is it synced and renamed into its
//! place (the directories on the way made then): a failed or wrong
//! download leaves nothing, and a file in place is always whole.

const std = @import("std");
const linux = std.os.linux;
const http = @import("http_get");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const MAX_SOURCES = 4;
pub const MAX_PACKAGES = 32;
pub const MAX_MATCHES = 64;
pub const MAX_FILES = 128;
/// The largest file fetched: NVIDIA's GSP image is 61 MiB.
pub const FILE_MAX: u64 = 256 << 20;
/// Where the files go: Linux's directory of firmware that comes before
/// the system's own, which the kernel mounts from MyOS's state volume
/// under every userland (`src/kernel/fs/sysdisk.zig`).
pub const DIR = "/usr/lib/firmware/updates";
/// The temporary file a download is written to, in the firmware
/// directory.
pub const TEMP = ".firmware.part";

/// A PCI device as the table matches it.
pub const Device = struct {
    vendor: u16,
    device: u16,
    /// Class and subclass (the high two bytes of `class` in `/sys`).
    class: u8 = 0,
    subclass: u8 = 0,
};

pub const Match = struct {
    vendor: u16,
    /// Null: any device of the vendor.
    device: ?u16,
    /// Null: any class.
    class: ?u8 = null,
    subclass: ?u8 = null,

    pub fn matches(m: Match, d: Device) bool {
        if (d.vendor != m.vendor) return false;
        if (m.device) |id| if (d.device != id) return false;
        if (m.class) |c| if (d.class != c) return false;
        if (m.subclass) |s| if (d.subclass != s) return false;
        return true;
    }
};

pub const File = struct {
    /// Its path in linux-firmware.
    path: []const u8,
    /// Where it goes, below the firmware directory.
    dest: []const u8,
    sha256: [32]u8,
    licence: bool,
};

pub const Package = struct {
    name: []const u8,
    /// Its matches and files: ranges of the table's.
    match_start: usize,
    match_end: usize,
    file_start: usize,
    file_end: usize,
};

pub const ParseError = error{
    /// A line that is not one of the table's, or one out of place.
    BadLine,
    /// More than the table holds.
    TooMany,
    /// No commit, no source, or a package without a match or a file.
    Incomplete,
};

/// A table read from its text, which it points into.
pub const Table = struct {
    commit: []const u8 = "",
    sources: [MAX_SOURCES][]const u8 = undefined,
    n_sources: usize = 0,
    packages: [MAX_PACKAGES]Package = undefined,
    n_packages: usize = 0,
    matches: [MAX_MATCHES]Match = undefined,
    n_matches: usize = 0,
    files: [MAX_FILES]File = undefined,
    n_files: usize = 0,
    /// The line a `ParseError` is about (from 1).
    bad_line: usize = 0,

    pub fn sourceList(t: *const Table) []const []const u8 {
        return t.sources[0..t.n_sources];
    }
    pub fn packageList(t: *const Table) []const Package {
        return t.packages[0..t.n_packages];
    }
    pub fn matchesOf(t: *const Table, p: Package) []const Match {
        return t.matches[p.match_start..p.match_end];
    }
    pub fn filesOf(t: *const Table, p: Package) []const File {
        return t.files[p.file_start..p.file_end];
    }

    /// Whether the package `p` is for one of `devices`.
    pub fn wanted(t: *const Table, p: Package, devices: []const Device) bool {
        for (t.matchesOf(p)) |m| for (devices) |d| if (m.matches(d)) return true;
        return false;
    }
};

/// The table of `text` into `t`.
pub fn parse(text: []const u8, t: *Table) ParseError!void {
    t.* = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        t.bad_line = number;
        const line = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, raw, '#')) |h| raw[0..h] else raw, " \t\r");
        if (line.len == 0) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const key = words.next().?;
        if (std.mem.eql(u8, key, "commit")) {
            const c = words.next() orelse return error.BadLine;
            if (t.commit.len != 0 or !isHex(c) or c.len < 7 or c.len > 64) return error.BadLine;
            t.commit = c;
        } else if (std.mem.eql(u8, key, "source")) {
            const s = words.next() orelse return error.BadLine;
            if (!std.mem.startsWith(u8, s, "https://") and !std.mem.startsWith(u8, s, "http://")) return error.BadLine;
            if (std.mem.indexOf(u8, s, "{path}") == null) return error.BadLine;
            if (t.n_sources == MAX_SOURCES) return error.TooMany;
            t.sources[t.n_sources] = s;
            t.n_sources += 1;
        } else if (std.mem.eql(u8, key, "package")) {
            const name = words.next() orelse return error.BadLine;
            if (t.n_packages != 0) try closePackage(t);
            if (t.n_packages == MAX_PACKAGES) return error.TooMany;
            t.packages[t.n_packages] = .{ .name = name, .match_start = t.n_matches, .match_end = t.n_matches, .file_start = t.n_files, .file_end = t.n_files };
            t.n_packages += 1;
        } else if (std.mem.eql(u8, key, "match")) {
            if (t.n_packages == 0) return error.BadLine;
            const m = parseMatch(words.next() orelse return error.BadLine, words.next(), words.next()) orelse return error.BadLine;
            if (t.n_matches == MAX_MATCHES) return error.TooMany;
            t.matches[t.n_matches] = m;
            t.n_matches += 1;
            t.packages[t.n_packages - 1].match_end = t.n_matches;
        } else if (std.mem.eql(u8, key, "file") or std.mem.eql(u8, key, "licence")) {
            if (t.n_packages == 0) return error.BadLine;
            const path = words.next() orelse return error.BadLine;
            const dest = words.next() orelse return error.BadLine;
            const hex = words.next() orelse return error.BadLine;
            if (!safePath(path) or !safePath(dest)) return error.BadLine;
            const sum = parseSha256(hex) orelse return error.BadLine;
            if (t.n_files == MAX_FILES) return error.TooMany;
            t.files[t.n_files] = .{ .path = path, .dest = dest, .sha256 = sum, .licence = key[0] == 'l' };
            t.n_files += 1;
            t.packages[t.n_packages - 1].file_end = t.n_files;
        } else return error.BadLine;
        if (words.next() != null) return error.BadLine;
    }
    t.bad_line = number;
    if (t.commit.len == 0 or t.n_sources == 0) return error.Incomplete;
    if (t.n_packages != 0) try closePackage(t);
    t.bad_line = 0;
}

fn closePackage(t: *Table) ParseError!void {
    const p = t.packages[t.n_packages - 1];
    if (p.match_end == p.match_start or p.file_end == p.file_start) return error.Incomplete;
}

/// `vvvv:dddd` (`dddd` may be `*`), then `class cc[ss]` or nothing.
fn parseMatch(ids: []const u8, word: ?[]const u8, class: ?[]const u8) ?Match {
    if (ids.len < 6 or ids[4] != ':') return null;
    var m: Match = .{ .vendor = parseHex16(ids[0..4]) orelse return null, .device = null };
    if (!std.mem.eql(u8, ids[5..], "*")) m.device = parseHex16(ids[5..]) orelse return null;
    if (word) |w| {
        if (!std.mem.eql(u8, w, "class")) return null;
        const c = class orelse return null;
        if (!isHex(c) or (c.len != 2 and c.len != 4)) return null;
        m.class = std.fmt.parseInt(u8, c[0..2], 16) catch return null;
        if (c.len == 4) m.subclass = std.fmt.parseInt(u8, c[2..4], 16) catch return null;
    }
    return m;
}

fn parseHex16(s: []const u8) ?u16 {
    if (s.len != 4 or !isHex(s)) return null;
    return std.fmt.parseInt(u16, s, 16) catch null;
}

fn isHex(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return s.len != 0;
}

/// 64 hexadecimal digits as the 32 bytes they are.
pub fn parseSha256(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

/// Whether `p` is a path below a directory and nowhere else: not empty,
/// not absolute, no `.` or `..` or empty part, of letters, digits and
/// `._-+/` only.
pub fn safePath(p: []const u8) bool {
    if (p.len == 0 or p.len > 255 or p[0] == '/' or p[p.len - 1] == '/') return false;
    for (p) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == '+' or c == '/')) return false;
    var parts = std.mem.splitScalar(u8, p, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// The address of `path` at `source`, its `{path}` and `{commit}` put
/// in, into `buf`.
pub fn urlOf(buf: []u8, source: []const u8, commit: []const u8, path: []const u8) error{NoSpaceLeft}![]const u8 {
    var at: usize = 0;
    var rest = source;
    while (rest.len != 0) {
        const is_path = std.mem.startsWith(u8, rest, "{path}");
        const is_commit = std.mem.startsWith(u8, rest, "{commit}");
        if (is_path or is_commit) {
            const p = if (is_path) path else commit;
            if (at + p.len > buf.len) return error.NoSpaceLeft;
            @memcpy(buf[at..][0..p.len], p);
            at += p.len;
            rest = rest[(if (is_path) "{path}".len else "{commit}".len)..];
        } else {
            if (at == buf.len) return error.NoSpaceLeft;
            buf[at] = rest[0];
            at += 1;
            rest = rest[1..];
        }
    }
    return buf[0..at];
}

/// A device's ids from the files of its directory in `/sys/bus/pci/devices`:
/// the texts of `vendor`, `device` and `class` (`0x10de`, `0x2c05`,
/// `0x030000`).
pub fn deviceOf(vendor: []const u8, device: []const u8, class: []const u8) ?Device {
    const v = hexValue(vendor) orelse return null;
    const d = hexValue(device) orelse return null;
    const c = hexValue(class) orelse return null;
    if (v > 0xffff or d > 0xffff or c > 0xffffff) return null;
    return .{ .vendor = @intCast(v), .device = @intCast(d), .class = @intCast(c >> 16), .subclass = @truncate(c >> 8) };
}

fn hexValue(text: []const u8) ?u32 {
    const t = std.mem.trim(u8, text, " \n");
    const digits = if (std.mem.startsWith(u8, t, "0x")) t[2..] else t;
    if (!isHex(digits) or digits.len > 8) return null;
    return std.fmt.parseInt(u32, digits, 16) catch null;
}

/// A device given on the command line: `vvvv:dddd` or `vvvv:dddd:ccss`.
pub fn parseDevice(text: []const u8) ?Device {
    if (text.len != 9 and text.len != 14) return null;
    if (text[4] != ':') return null;
    var d: Device = .{ .vendor = parseHex16(text[0..4]) orelse return null, .device = parseHex16(text[5..9]) orelse return null };
    if (text.len == 14) {
        if (text[9] != ':') return null;
        const c = parseHex16(text[10..14]) orelse return null;
        d.class = @intCast(c >> 8);
        d.subclass = @truncate(c);
    }
    return d;
}

// Fetching.

/// What came of one file.
pub const Outcome = union(enum) {
    /// It was in place already, right.
    kept,
    /// Fetched from the source of this number.
    fetched: usize,
    /// No source gave it right: the last failure is in the fetcher.
    failed,
};

/// Why one source did not give a file (`Fetcher.last`).
pub const Failure = union(enum) {
    none,
    /// The fetch failed (`http_get`'s error; the status in `status`).
    fetch: struct { err: http.Error, status: u16 },
    /// It came whole, with another SHA-256.
    wrong: [32]u8,
    /// Longer than `FILE_MAX`.
    too_long,
    /// The firmware directory could not be written (an errno).
    local: u16,
};

/// The temporary file a download is written to, its SHA-256 taken as it
/// comes.
pub const Sink = struct {
    fd: i32,
    hash: Sha256 = .init(.{}),
    got: u64 = 0,
    over: bool = false,
    write_errno: u16 = 0,

    pub fn begin(s: *Sink, length: ?u64) bool {
        if (length) |l| if (l > FILE_MAX) {
            s.over = true;
            return false;
        };
        return true;
    }

    pub fn write(s: *Sink, bytes: []const u8) bool {
        s.got += bytes.len;
        if (s.got > FILE_MAX) {
            s.over = true;
            return false;
        }
        s.hash.update(bytes);
        var done: usize = 0;
        while (done < bytes.len) {
            const rc = linux.write(s.fd, bytes[done..].ptr, bytes.len - done);
            if (linux.errno(rc) == .INTR) continue;
            if (linux.errno(rc) != .SUCCESS or rc == 0) {
                s.write_errno = if (rc == 0) @backingInt(linux.E.NOSPC) else @backingInt(linux.errno(rc));
                return false;
            }
            done += rc;
        }
        return true;
    }
};

/// Fetches files of a table into the firmware directory `dir` (an open
/// descriptor) with `getter`: any object with `get(url, sink) http.Error!u64`
/// and a `status` (`http.Client`, or the tests' own).
pub fn Fetcher(comptime Getter: type) type {
    return struct {
        const Self = @This();

        getter: *Getter,
        dir: i32,
        table: *const Table,
        /// Why the last source tried did not give its file.
        last: Failure = .none,
        /// The address last tried.
        url: []const u8 = "",
        url_buf: [http.URL_MAX]u8 = undefined,
        /// Called with each source's failure before the next is tried
        /// (null: none).
        on_failure: ?*const fn (ctx: ?*anyopaque, url: []const u8, f: Failure) void = null,
        ctx: ?*anyopaque = null,

        /// The file `f`: kept if it is right where it goes, else fetched.
        pub fn fetch(self: *Self, f: File) Outcome {
            if (isRight(self.dir, f)) return .kept;
            for (self.table.sourceList(), 0..) |source, i| {
                self.url = urlOf(&self.url_buf, source, self.table.commit, f.path) catch {
                    self.last = .{ .fetch = .{ .err = error.BadUrl, .status = 0 } };
                    continue;
                };
                if (self.fromSource(f)) return .{ .fetched = i };
                if (self.on_failure) |report| report(self.ctx, self.url, self.last);
            }
            return .failed;
        }

        /// `f` from the address `url`, into its place; false with why in
        /// `last`, and nothing left.
        fn fromSource(self: *Self, f: File) bool {
            const fd_rc = linux.openat(self.dir, TEMP, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
            if (linux.errno(fd_rc) != .SUCCESS) {
                self.last = .{ .local = @backingInt(linux.errno(fd_rc)) };
                return false;
            }
            const fd: i32 = @intCast(fd_rc);
            var sink: Sink = .{ .fd = fd };
            const got = self.getter.get(self.url, &sink);
            if (got) |_| {} else |e| {
                _ = linux.close(fd);
                _ = linux.unlinkat(self.dir, TEMP, 0);
                self.last = if (sink.over) .too_long else if (sink.write_errno != 0) .{ .local = sink.write_errno } else .{ .fetch = .{ .err = e, .status = self.getter.status } };
                return false;
            }
            var sum: [32]u8 = undefined;
            sink.hash.final(&sum);
            if (!std.mem.eql(u8, &sum, &f.sha256)) {
                _ = linux.close(fd);
                _ = linux.unlinkat(self.dir, TEMP, 0);
                self.last = .{ .wrong = sum };
                return false;
            }
            const synced = linux.fsync(fd);
            _ = linux.fchmod(fd, 0o644);
            _ = linux.close(fd);
            if (linux.errno(synced) != .SUCCESS) return self.localFailure(linux.errno(synced));
            if (!madeDirsFor(self.dir, f.dest)) return self.localFailure(.NOENT);
            var dest_buf: [256]u8 = undefined;
            const dest = std.fmt.bufPrintSentinel(&dest_buf, "{s}", .{f.dest}, 0) catch return self.localFailure(.NAMETOOLONG);
            const renamed = linux.renameat(self.dir, TEMP, self.dir, dest);
            if (linux.errno(renamed) != .SUCCESS) return self.localFailure(linux.errno(renamed));
            self.last = .none;
            return true;
        }

        fn localFailure(self: *Self, e: linux.E) bool {
            _ = linux.unlinkat(self.dir, TEMP, 0);
            self.last = .{ .local = @backingInt(e) };
            return false;
        }
    };
}

/// Whether the file `f` is where it goes in `dir` with its SHA-256 (a
/// link is never followed, and is not right).
pub fn isRight(dir: i32, f: File) bool {
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{f.dest}, 0) catch return false;
    const rc = linux.openat(dir, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var h: Sha256 = .init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS) return false;
        if (n == 0) break;
        total += n;
        if (total > FILE_MAX) return false;
        h.update(buf[0..n]);
    }
    var sum: [32]u8 = undefined;
    h.final(&sum);
    return std.mem.eql(u8, &sum, &f.sha256);
}

/// The directories of `dest` (a `safePath`) above its last part, made
/// in `dir` where they are not there (0755).
fn madeDirsFor(dir: i32, dest: []const u8) bool {
    var buf: [256]u8 = undefined;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, dest, at, '/')) |slash| {
        const part = std.fmt.bufPrintSentinel(&buf, "{s}", .{dest[0..slash]}, 0) catch return false;
        const rc = linux.mkdirat(dir, part, 0o755);
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) return false;
        at = slash + 1;
    }
    return true;
}

/// What a fetch's failure is, in words.
pub fn describe(e: http.Error) []const u8 {
    return switch (e) {
        error.BadUrl => "not an address that can be fetched",
        error.NotHttp => "only http:// and https:// are spoken here",
        error.Downgrade => "a redirect from https:// to http://, which is not followed",
        error.NoBundle => "the CA bundle cannot be read, or holds no certificate",
        error.HostMismatch => "the server's certificate is not for this host",
        error.Untrusted => "the server's certificate is not vouched for by the CA bundle",
        error.Tls => "TLS failed",
        error.NoSuchName => "no such host",
        error.NoAnswer => "no name server answered",
        error.Connect => "no connection could be made",
        error.Send => "the request could not be sent",
        error.Timeout => "nothing came for 30 s",
        error.Read => "the connection could not be read",
        error.Truncated => "the connection closed before all of it came",
        error.BadAnswer => "that is no HTTP answer",
        error.Chunked => "an answer in chunks, which was not asked for",
        error.Status => "the server answered with an error",
        error.BadRedirect => "a redirect that goes nowhere, or too many",
        error.Sink => "it could not be written",
    };
}
