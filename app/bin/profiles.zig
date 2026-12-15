//! `profiles`: the loader of the kernel's table of profiles
//! (`docs/decisions.md`, "Profiles come before the first desktop"). It
//! reads the profile files of `/usr/share/myos/profiles` (what packages
//! bring) and `/etc/myos/profiles` (the machine's own, which win), and
//! gives the kernel the whole table at once (`myos_profiles`): `init`
//! runs it at boot, and user 0 runs it again when a file changed.
//!
//! - `profiles` or `profiles load`: read both directories and load.
//! - `profiles status`: how many programs the table loaded has.
//! - `profiles check FILE...`: read files as profiles and say what is
//!   wrong, loading nothing.
//! - `profiles off`: load a table with nothing in it.
//!
//! A profile file for a program is where the program's path is below the
//! directory (`usr/bin/curl` for `/usr/bin/curl`, the path the kernel
//! runs, links followed); a file at the top of the directory is a ready
//! profile, named by its file name, which `use` builds on. A file that is
//! wrong (a line, a `use` of a ready profile there is none of or that is
//! wrong itself) is said and left out; the others load. With the table go
//! the homes of `/etc/passwd`'s users and the entries of `/` but `/home`,
//! `/root` and `/lost+found`: the default of a person's program with no
//! profile (the system's tree to read, its home to change).

const std = @import("std");
const u = @import("util");
const text = @import("profile_text");
const table = @import("profile_table");

const SHARE = "/usr/share/myos/profiles";
const ETC = "/etc/myos/profiles";
const SYS_PROFILES = 1031;

/// The files read: their text in `texts`, the program's path for a
/// program's profile (empty for a ready one), the name for a ready one.
const File = struct {
    where: []const u8,
    program: []const u8,
    name: []const u8,
    body: []const u8,
    machine: bool,
};

const MAX_FILES = 2048;
var files: [MAX_FILES]File = undefined;
var nfiles: usize = 0;
var texts: [2 << 20]u8 = undefined;
var used: usize = 0;
var out_buf: [table.MAX_BYTES]u8 = undefined;
var refused: usize = 0;

fn keep(s: []const u8) ?[]const u8 {
    if (s.len > texts.len - used) return null;
    @memcpy(texts[used..][0..s.len], s);
    const k = texts[used..][0..s.len];
    used += s.len;
    return k;
}

/// The whole file at `path` (NUL-terminated in `zpath`) into `texts`.
fn readFile(zpath: [*:0]const u8) ?[]const u8 {
    const fd = u.open(zpath, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        u.complain("profiles", u.span(zpath), fd);
        return null;
    }
    defer u.close(fd);
    const start = used;
    while (true) {
        if (used == texts.len) {
            u.print(2, "profiles: {s}: no room left to read it; left out\n", .{u.span(zpath)});
            used = start;
            return null;
        }
        const n = u.read(fd, texts[used..]);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            u.complain("profiles", u.span(zpath), n);
            used = start;
            return null;
        }
        if (n == 0) break;
        used += n;
    }
    return texts[start..used];
}

const DT_DIR = 4;
const DT_REG = 8;
const DT_LNK = 10;
const DT_UNKNOWN = 0;

/// Every file below `dir` (`path[0..len]`, the directory's path, with
/// `base` the length of the profiles directory's), recursively.
fn walk(path: *[4096]u8, len: usize, base: usize, machine: bool) void {
    path[len] = 0;
    const fd = u.open(@ptrCast(path), u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        if (u.errnoOf(fd) != 2 or len != base) u.complain("profiles", path[0..len], fd);
        return;
    }
    defer u.close(fd);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = u.sys3(.getdents64, fd, @intFromPtr(&buf), buf.len);
        if (u.isErr(n) or n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            var kind = buf[at + 18];
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            if (name.len == 0 or name[0] == '.') continue;
            if (len + 1 + name.len + 1 > path.len) continue;
            path[len] = '/';
            @memcpy(path[len + 1 ..][0..name.len], name);
            const sub = len + 1 + name.len;
            path[sub] = 0;
            if (kind == DT_UNKNOWN or kind == DT_LNK) {
                var st: u.Stat = undefined;
                if (u.isErr(u.stat(@ptrCast(path), &st))) continue;
                kind = if (u.isDir(st.mode)) DT_DIR else DT_REG;
            }
            if (kind == DT_DIR) {
                walk(path, sub, base, machine);
            } else if (kind == DT_REG) {
                found(path[0..sub], path[base + 1 .. sub], machine);
            }
        }
    }
}

/// The file at `where`, `rel` below its profiles directory.
fn found(where: []const u8, rel: []const u8, machine: bool) void {
    var zbuf: [4097]u8 = undefined;
    @memcpy(zbuf[0..where.len], where);
    zbuf[where.len] = 0;
    var program_buf: [4096]u8 = undefined;
    const program = text.programOf(rel, &program_buf);
    if (program == null and std.mem.indexOfScalar(u8, rel, '/') != null) {
        u.print(2, "profiles: {s}: not the path of a program; left out\n", .{where});
        refused += 1;
        return;
    }
    if (program == null and !text.isReadyName(rel)) {
        u.print(2, "profiles: {s}: not a ready profile's name; left out\n", .{where});
        refused += 1;
        return;
    }
    if (nfiles == MAX_FILES) {
        u.print(2, "profiles: {s}: more than {d} files; left out\n", .{ where, MAX_FILES });
        return;
    }
    const body = readFile(@ptrCast(&zbuf)) orelse {
        refused += 1;
        return;
    };
    const kept_where = keep(where) orelse return;
    const kept_program = keep(program orelse "") orelse return;
    const kept_name = keep(if (program == null) rel else "") orelse return;
    files[nfiles] = .{ .where = kept_where, .program = kept_program, .name = kept_name, .body = body, .machine = machine };
    nfiles += 1;
}

/// The file of the ready profile `name`: the machine's if it has one.
fn readyFile(name: []const u8) ?*const File {
    var best: ?*const File = null;
    for (files[0..nfiles]) |*f| {
        if (f.program.len != 0 or !std.mem.eql(u8, f.name, name)) continue;
        if (best == null or f.machine) best = f;
    }
    return best;
}

/// The profile of `f`, built on the ready profiles it uses; null, said,
/// where something is wrong.
fn build(f: *const File, depth: usize) ?text.Profile {
    const own = switch (text.parse(f.body)) {
        .ok => |p| p,
        .wrong => |w| {
            u.print(2, "profiles: {s}: line {d}: {s}; left out\n", .{ f.where, w.line, w.problem.text() });
            return null;
        },
    };
    const name = own.use orelse return own;
    if (depth == text.MAX_USE_DEPTH) {
        u.print(2, "profiles: {s}: use goes deeper than {d}; left out\n", .{ f.where, text.MAX_USE_DEPTH });
        return null;
    }
    const ready = readyFile(name) orelse {
        u.print(2, "profiles: {s}: uses {s}, which is no ready profile; left out\n", .{ f.where, name });
        return null;
    };
    const base = build(ready, depth + 1) orelse {
        u.print(2, "profiles: {s}: uses {s}, which is wrong; left out\n", .{ f.where, name });
        return null;
    };
    return text.merge(&base, &own) orelse {
        u.print(2, "profiles: {s}: with {s}, more paths, names or targets than a profile has; left out\n", .{ f.where, name });
        return null;
    };
}

/// The homes of `/etc/passwd` and the entries of `/`, into `w`.
fn defaults(w: *table.Writer) void {
    if (readFile("/etc/passwd")) |passwd| {
        var lines = std.mem.splitScalar(u8, passwd, '\n');
        var homes: usize = 0;
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, ':');
            _ = fields.next() orelse continue;
            _ = fields.next() orelse continue;
            const uid = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
            _ = fields.next() orelse continue;
            _ = fields.next() orelse continue;
            const home = fields.next() orelse continue;
            if (!table.isPlain(home) or homes == table.MAX_HOMES) continue;
            w.home(uid, home) catch return;
            homes += 1;
        }
    }
    const fd = u.open("/", u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) return;
    defer u.close(fd);
    var buf: [4096]u8 align(8) = undefined;
    var system: usize = 0;
    while (true) {
        const n = u.sys3(.getdents64, fd, @intFromPtr(&buf), buf.len);
        if (u.isErr(n) or n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (std.mem.eql(u8, name, "home") or std.mem.eql(u8, name, "root") or std.mem.eql(u8, name, "lost+found")) continue;
            if (system == table.MAX_SYSTEM) continue;
            var p: [256]u8 = undefined;
            p[0] = '/';
            @memcpy(p[1..][0..name.len], name);
            w.system(p[0 .. name.len + 1]) catch return;
            system += 1;
        }
    }
}

fn loadTable(bytes: []const u8) bool {
    const rc = myosProfiles(@intFromPtr(bytes.ptr), bytes.len);
    if (u.isErr(rc)) {
        u.print(2, "profiles: the kernel took no table: {s}\n", .{u.message(u.errnoOf(rc))});
        return false;
    }
    u.print(1, "profiles: {d} programs loaded\n", .{rc});
    return true;
}

fn load() u8 {
    var path: [4096]u8 = undefined;
    for ([_]struct { []const u8, bool }{ .{ SHARE, false }, .{ ETC, true } }) |d| {
        @memcpy(path[0..d[0].len], d[0]);
        walk(&path, d[0].len, d[0].len, d[1]);
    }
    var w = table.Writer.init(&out_buf);
    for (files[0..nfiles]) |*f| {
        if (f.program.len == 0) continue;
        // The machine's file for a program wins over a package's.
        if (!f.machine) {
            const theirs = for (files[0..nfiles]) |*g| {
                if (g.machine and std.mem.eql(u8, g.program, f.program)) break true;
            } else false;
            if (theirs) continue;
        }
        const p = build(f, 0) orelse {
            refused += 1;
            continue;
        };
        w.program(f.program, p.readList(), p.writeList(), p.nameList(), p.ruleList(), p.limits) catch {
            u.print(2, "profiles: {s}: the table is full; left out\n", .{f.where});
            refused += 1;
        };
    }
    defaults(&w);
    if (table.validate(w.bytes())) |_| {} else |_| {
        u.print(2, "profiles: the table made is not one (a fault of the loader's)\n", .{});
        return 1;
    }
    if (!loadTable(w.bytes())) return 1;
    if (refused != 0) u.print(2, "profiles: {d} files left out\n", .{refused});
    return if (refused != 0) 2 else 0;
}

fn check(paths: []const [*:0]const u8) u8 {
    var status: u8 = 0;
    for (paths) |zp| {
        const body = readFile(zp) orelse {
            status = 1;
            continue;
        };
        switch (text.parse(body)) {
            .ok => u.print(1, "profiles: {s}: well made\n", .{u.span(zp)}),
            .wrong => |wr| {
                u.print(2, "profiles: {s}: line {d}: {s}\n", .{ u.span(zp), wr.line, wr.problem.text() });
                status = 1;
            },
        }
    }
    return status;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    const word = if (args.len > 1) u.span(args[1]) else "load";
    if (std.mem.eql(u8, word, "load")) return load();
    if (std.mem.eql(u8, word, "status")) {
        const rc = myosProfiles(0, 0);
        if (u.isErr(rc)) {
            u.print(1, "profiles: none loaded\n", .{});
            return 1;
        }
        u.print(1, "profiles: {d} programs in the table loaded\n", .{rc});
        return 0;
    }
    if (std.mem.eql(u8, word, "off")) {
        var w = table.Writer.init(&out_buf);
        return if (loadTable(w.bytes())) 0 else 1;
    }
    if (std.mem.eql(u8, word, "check") and args.len > 2) return check(@ptrCast(args[2..]));
    u.print(2, "profiles: usage: profiles [load | status | off | check FILE...]\n", .{});
    return 2;
}

/// `myos_profiles(table, len)`, MyOS's own call, which the standard
/// library's list of Linux's numbers does not have; its raw result.
fn myosProfiles(ptr: usize, len: usize) usize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> usize),
        : [number] "{rax}" (@as(usize, SYS_PROFILES)),
          [arg1] "{rdi}" (ptr),
          [arg2] "{rsi}" (len),
        : .{ .rcx = true, .r11 = true, .memory = true });
}
