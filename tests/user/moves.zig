//! `/test/moves`: views that move (`viewmoves.zig`). Under a directory of
//! `/tmp` a small tree is made; then children of this program see it as
//! `/`: by `chroot`, by `pivot_root` (`put_old` below the new root, and
//! the new root as its own `put_old`, each taken away with `umount2`), and
//! by `myos_view_move`, which shows `/test` as `/bin` and `/proc` beside
//! it, and runs this program again from there. In each, every call that
//! takes or gives back a path keeps to the new root: `..` at it stays,
//! links are read from it, what is outside is not there, `getcwd` and
//! `/proc/self/exe` say paths as the view shows them, a file made shows
//! in the tree outside. `chroot` and `pivot_root` need an effective user
//! 0 (`EPERM`), `myos_view_move` anyone, and it never shows more than was
//! seen. The parent is not touched. Exits with 0, or with the number of
//! the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const AT_FDCWD: u64 = @bitCast(@as(i64, -100));
const AT_EXECFN = 31;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn stat(path: [*:0]const u8) u64 {
    var st: abi.Stat = undefined;
    return lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0);
}

fn openAt(dir: u64, path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.openat, dir, @intFromPtr(path), flags, 0o644, 0, 0);
}

fn wait(pid: u64) u64 {
    var status: u32 = 0xffff;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    // The exit code, or 255 for a child that did not exit.
    return if (status & 0x7f == 0) (status >> 8) & 0xff else 255;
}

/// Run `f` in a child; its exit code.
fn inChild(f: *const fn () noreturn) u64 {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) f();
    return wait(child);
}

/// The first bytes of the file at `path`, or null.
fn contents(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = openAt(AT_FDCWD, path, abi.O.RDONLY);
    if (lib.isError(fd)) return null;
    defer _ = lib.close(fd);
    const n = lib.read(fd, buf);
    if (lib.isError(n)) return null;
    return buf[0..n];
}

fn getcwd(buf: []u8) ?[]const u8 {
    const n = lib.syscall(Sys.getcwd, @intFromPtr(buf.ptr), buf.len, 0);
    if (lib.isError(n)) return null;
    return buf[0 .. n - 1];
}

fn readlink(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(buf.ptr), buf.len);
    if (lib.isError(n)) return null;
    return buf[0..n];
}

fn z(out: []u8, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const t = std.fmt.bufPrint(out[0 .. out.len - 1], fmt, args) catch unreachable;
    out[t.len] = 0;
    return @ptrCast(out.ptr);
}

fn mkdir(path: [*:0]const u8) bool {
    return lib.syscall(Sys.mkdir, @intFromPtr(path), 0o755, 0) == 0;
}

fn write(path: [*:0]const u8, text: []const u8) bool {
    const fd = openAt(AT_FDCWD, path, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    return lib.syscall(Sys.write, fd, @intFromPtr(text.ptr), text.len) == text.len;
}

fn symlink(target: [*:0]const u8, path: [*:0]const u8) bool {
    return lib.syscall(Sys.symlink, @intFromPtr(target), @intFromPtr(path), 0) == 0;
}

var top_buf: [48]u8 = undefined;
var root_buf: [64]u8 = undefined;
var path_buf: [96]u8 = undefined;

/// The tree's root, as the path it is.
var root: [*:0]const u8 = undefined;
var top: [*:0]const u8 = undefined;

/// What every view of the tree as `/` shows the same way.
fn checkRooted(base: u64) void {
    var buf: [64]u8 = undefined;
    // Inside, at the new root.
    expect(std.mem.eql(u8, contents("/etc/motd", &buf) orelse "", "inside\n"), base + 1);
    // `..` at the root stays there.
    expect(std.mem.eql(u8, contents("/../../etc/motd", &buf) orelse "", "inside\n"), base + 2);
    // An absolute link is read from the new root, a relative one cannot
    // climb out of it.
    expect(std.mem.eql(u8, contents("/abs", &buf) orelse "", "inside\n"), base + 3);
    expect(std.mem.eql(u8, contents("/sub/up", &buf) orelse "", "inside\n"), base + 4);
    // Outside: not there.
    expect(stat("/test/moves") == lib.err(.NOENT) and stat("/outside") == lib.err(.NOENT), base + 5);
    // A directory listed, and made: there in the tree outside too.
    expect(mkdir("/made"), base + 6);
    expect(stat("/made") == 0, base + 7);
    // `getcwd` in its terms.
    expect(lib.syscall(Sys.chdir, @intFromPtr("/sub"), 0, 0) == 0, base + 8);
    expect(std.mem.eql(u8, getcwd(&buf) orelse "", "/sub"), base + 9);
    expect(std.mem.eql(u8, contents("../etc/motd", &buf) orelse "", "inside\n"), base + 10);
    expect(lib.syscall(Sys.chdir, @intFromPtr("/.."), 0, 0) == 0 and std.mem.eql(u8, getcwd(&buf) orelse "", "/"), base + 11);
}

fn byChroot() noreturn {
    var buf: [64]u8 = undefined;
    // The working directory in the tree: it stays, shown from the root.
    expect(lib.syscall(Sys.chdir, @intFromPtr(z(&path_buf, "{s}/sub", .{std.mem.span(root)})), 0, 0) == 0, 20);
    expect(lib.syscall(Sys.chroot, @intFromPtr(root), 0, 0) == 0, 21);
    expect(std.mem.eql(u8, getcwd(&buf) orelse "", "/sub"), 22);
    checkRooted(22);
    // Again, deeper: a view that moves moves again.
    expect(lib.syscall(Sys.chroot, @intFromPtr("/sub"), 0, 0) == 0, 40);
    // (`up` now leads to `/etc/motd` of this root, which has none.)
    expect(stat("/etc") == lib.err(.NOENT) and stat("/up") == lib.err(.NOENT) and stat("/") == 0, 41);
    lib.exit(0);
}

fn byPivot() noreturn {
    var buf: [64]u8 = undefined;
    expect(lib.syscall(Sys.pivot_root, @intFromPtr(root), @intFromPtr(z(&path_buf, "{s}/old", .{std.mem.span(root)})), 0) == 0, 50);
    // The old root at `put_old`, until taken away.
    expect(stat("/old/test/moves") == 0, 51);
    expect(std.mem.eql(u8, contents("/etc/motd", &buf) orelse "", "inside\n"), 52);
    expect(lib.syscall(Sys.umount2, @intFromPtr("/old"), abi.UMOUNT.DETACH, 0) == 0, 53);
    expect(stat("/old/test/moves") == lib.err(.NOENT) and stat("/old") == 0, 54);
    expect(lib.syscall(Sys.umount2, @intFromPtr("/old"), 0, 0) == lib.err(.PERM), 55); // no move there now: a mount, which a view may not
    checkRooted(55);
    lib.exit(0);
}

fn byPivotOnItself() noreturn {
    var buf: [64]u8 = undefined;
    // As container runtimes do: `pivot_root(".", ".")`, then the old root,
    // stacked on top, detached.
    expect(lib.syscall(Sys.chdir, @intFromPtr(root), 0, 0) == 0, 70);
    expect(lib.syscall(Sys.pivot_root, @intFromPtr("."), @intFromPtr("."), 0) == 0, 71);
    expect(stat("/test/moves") == 0, 72); // the old root, on top
    expect(lib.syscall(Sys.umount2, @intFromPtr("."), abi.UMOUNT.DETACH, 0) == 0, 73);
    expect(stat("/test/moves") == lib.err(.NOENT), 74);
    expect(std.mem.eql(u8, getcwd(&buf) orelse "", "/"), 75);
    // The last root is not taken away.
    expect(lib.syscall(Sys.umount2, @intFromPtr("/"), abi.UMOUNT.DETACH, 0) == lib.err(.BUSY), 76);
    checkRooted(76);
    lib.exit(0);
}

fn notRoot() noreturn {
    expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 100);
    expect(lib.syscall(Sys.chroot, @intFromPtr(root), 0, 0) == lib.err(.PERM), 101);
    expect(lib.syscall(Sys.pivot_root, @intFromPtr(root), @intFromPtr(root), 0) == lib.err(.PERM), 102);
    // Its own call narrows for anyone.
    const moves = [_]abi.ViewMove{.{ .shown = @intFromPtr("/"), .path = @intFromPtr(root) }};
    expect(lib.syscall(Sys.myos_view_move, @intFromPtr(&moves), moves.len, 0) == 0, 103);
    expect(stat("/etc/motd") == 0 and stat("/test") == lib.err(.NOENT), 104);
    lib.exit(0);
}

fn notWider() noreturn {
    // Seeing only the tree, nothing else can be shown.
    const paths = [_][*:0]const u8{root};
    expect(lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0) == 0, 110);
    const wider = [_]abi.ViewMove{.{ .shown = @intFromPtr("/"), .path = @intFromPtr(top) }};
    expect(lib.syscall(Sys.myos_view_move, @intFromPtr(&wider), wider.len, 0) == lib.err(.PERM), 111);
    // No pair at `/`.
    const rootless = [_]abi.ViewMove{.{ .shown = @intFromPtr("/x"), .path = @intFromPtr(root) }};
    expect(lib.syscall(Sys.myos_view_move, @intFromPtr(&rootless), rootless.len, 0) == lib.err(.INVAL), 112);
    // `chroot` keeps what it can: only the tree, of a wider root.
    expect(lib.syscall(Sys.chroot, @intFromPtr(top), 0, 0) == 0, 113);
    expect(stat("/root/etc/motd") == 0 and stat("/outside") == lib.err(.NOENT), 114);
    lib.exit(0);
}

fn byLauncher() noreturn {
    const moves = [_]abi.ViewMove{
        .{ .shown = @intFromPtr("/"), .path = @intFromPtr(root) },
        .{ .shown = @intFromPtr("/bin"), .path = @intFromPtr("/test") },
        .{ .shown = @intFromPtr("/proc"), .path = @intFromPtr("/proc") },
    };
    expect(lib.syscall(Sys.myos_view_move, @intFromPtr(&moves), moves.len, 0) == 0, 120);
    expect(stat("/bin/moves") == 0 and stat("/test") == lib.err(.NOENT), 121);
    const argv = [_]?[*:0]const u8{ "moves", "inside", null };
    const envp = [_]?[*:0]const u8{null};
    _ = lib.syscall(Sys.execve, @intFromPtr("/bin/moves"), @intFromPtr(&argv), @intFromPtr(&envp));
    lib.exit(122);
}

/// Run again from `/bin` in the launcher's view.
fn inside() noreturn {
    var buf: [64]u8 = undefined;
    expect(std.mem.eql(u8, readlink("/proc/self/exe", &buf) orelse "", "/bin/moves"), 130);
    const execfn: [*:0]const u8 = @ptrFromInt(lib.auxValue(AT_EXECFN) orelse 0);
    expect(std.mem.eql(u8, std.mem.span(execfn), "/bin/moves"), 131);
    checkRooted(131);
    lib.exit(0);
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len > 1 and std.mem.eql(u8, std.mem.span(args[1]), "inside")) inside();
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    top = z(&top_buf, "/tmp/moves-{d}", .{pid});
    root = z(&root_buf, "/tmp/moves-{d}/root", .{pid});
    var buf: [96]u8 = undefined;
    const r = std.mem.span(root);
    expect(mkdir(top) and mkdir(root), 1);
    expect(mkdir(z(&buf, "{s}/etc", .{r})) and mkdir(z(&buf, "{s}/sub", .{r})) and mkdir(z(&buf, "{s}/old", .{r})), 2);
    expect(write(z(&buf, "{s}/etc/motd", .{r}), "inside\n"), 3);
    expect(write(z(&buf, "{s}/outside", .{std.mem.span(top)}), "outside\n"), 4);
    expect(symlink("/etc/motd", z(&buf, "{s}/abs", .{r})), 5);
    expect(symlink("../../../../etc/motd", z(&buf, "{s}/sub/up", .{r})), 6);

    const tests = [_]*const fn () noreturn{ byChroot, byPivot, byPivotOnItself, notRoot, notWider, byLauncher };
    for (tests) |t| {
        const code = inChild(t);
        if (code != 0) lib.exit(code);
        // What a child made in the tree is there outside, and is removed.
        expect(lib.syscall(Sys.rmdir, @intFromPtr(z(&buf, "{s}/made", .{r})), 0, 0) == 0 or t == notRoot or t == notWider or t == byLauncher, 10);
    }
    // The parent's own paths are as they were.
    var cwd: [64]u8 = undefined;
    expect(stat("/test/moves") == 0 and getcwd(&cwd) != null, 11);
    // Nothing left behind.
    for ([_][]const u8{ "/root/etc/motd", "/root/abs", "/root/sub/up", "/outside" }) |f| {
        expect(lib.syscall(Sys.unlink, @intFromPtr(z(&buf, "{s}{s}", .{ std.mem.span(top), f })), 0, 0) == 0, 12);
    }
    for ([_][]const u8{ "/root/etc", "/root/sub", "/root/old", "/root", "" }) |d| {
        expect(lib.syscall(Sys.rmdir, @intFromPtr(z(&buf, "{s}{s}", .{ std.mem.span(top), d })), 0, 0) == 0, 13);
    }
    lib.exit(0);
}
